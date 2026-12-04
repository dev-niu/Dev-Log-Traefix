#!/usr/bin/env bash
# =============================================================================
# traefik.sh — dev-log-traefik 快速啟動 / 管理（fzf 選單）
#
#   ./traefik.sh              # fzf 選單（右側預覽目前狀態）
#   ./traefik.sh start        # 啟動前檢查 → docker compose up -d → 等 healthy
#   ./traefik.sh stop | restart | update | status | logs | errors | dashboard | shell | check
#   ./traefik.sh sites        # 網域 / 憑證管理 → 交給 traefik-site.sh
#
# start 前會自動檢查（有問題會停下來告訴你）：
#   docker 是否在跑、siem-edge 網路、.env、acme.json 權限、憑證、
#   80/443/Dashboard port 是否被別的容器或程式佔用（例如 dev-mon-nginx-proxy）
# =============================================================================
set -euo pipefail

BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$BASE_DIR"
[ -f .env ] || { [ -f .env.example ] && cp .env.example .env; }
set -a; . ./.env; set +a

CONTAINER=dev-log-traefik
EDGE_NET="${EDGE_NET:-siem-edge}"
HTTP_PORT="${HTTP_PORT:-80}"
HTTPS_PORT="${HTTPS_PORT:-443}"
DASHBOARD_PORT="${DASHBOARD_PORT:-8090}"
DASH_URL="http://127.0.0.1:$DASHBOARD_PORT/dashboard/"
API="http://127.0.0.1:$DASHBOARD_PORT/api"
CERT=config/traefik/certs/fullchain.pem

if [ -t 1 ]; then R=$'\e[31m' G=$'\e[32m' Y=$'\e[33m' B=$'\e[1m' N=$'\e[0m'; else R= G= Y= B= N=; fi
ok()   { echo "  ${G}✔${N} $*"; }
warn() { echo "  ${Y}!${N} $*"; }
bad()  { echo "  ${R}✘${N} $*"; }
die()  { echo "${R}[錯誤]${N} $*" >&2; exit 1; }
confirm() { local v=""; read -r -p "$1 [y/N]: " v </dev/tty || return 1; [[ $v =~ ^[Yy]$ ]]; }

compose() { docker compose --project-directory "$BASE_DIR" "$@"; }
running() { docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null | grep -q true; }
health()  { docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}-{{end}}' "$CONTAINER" 2>/dev/null || echo "不存在"; }

port_holder() {   # port_holder <port>：誰佔用了這個 port（不含自己）；沒人佔用則空字串
  local p=$1 c
  c=$(docker ps --format '{{.Names}}\t{{.Ports}}' | grep -E "(0\.0\.0\.0|\[::\]|127\.0\.0\.1):$p->" | cut -f1 | grep -vx "$CONTAINER" | head -1 || true)
  if [ -n "$c" ]; then echo "容器 $c"; return; fi
  if running && docker port "$CONTAINER" 2>/dev/null | grep -qE ":$p\$"; then return; fi
  if command -v ss >/dev/null 2>&1; then
    ss -Hltnp "sport = :$p" 2>/dev/null | head -1 | sed -E 's/.*users:\(\("([^"]+)".*/程式 \1/'
  elif command -v lsof >/dev/null 2>&1; then
    lsof -nP -iTCP:"$p" -sTCP:LISTEN 2>/dev/null | awk 'NR==2{print "程式 "$1" (pid "$2")"}'
  fi
}

# ---------------------------------------------------------------------------
# 啟動前檢查：回傳 0 = 可以啟動
# ---------------------------------------------------------------------------
cmd_check() {
  local fail=0 p who
  echo "${B}啟動前檢查${N}"
  docker info >/dev/null 2>&1 && ok "docker 在跑" || { bad "docker 沒在跑"; return 1; }

  if docker network inspect "$EDGE_NET" >/dev/null 2>&1; then ok "網路 $EDGE_NET"
  else warn "沒有 $EDGE_NET 網路 → 自動建立"; ./traefik-site.sh init >/dev/null && ok "已執行 init"; fi

  mkdir -p data; [ -f data/acme.json ] || : > data/acme.json; chmod 600 data/acme.json
  ok "data/acme.json（600）"

  [ -f config/traefik/dynamic/tls.yml ] || { ./traefik-site.sh init >/dev/null; }
  if [ -f "$CERT" ]; then
    if openssl x509 -in "$CERT" -noout -checkend 0 >/dev/null 2>&1; then
      ok "憑證：$(openssl x509 -in "$CERT" -noout -subject | sed 's/^subject=//')，到期 $(openssl x509 -in "$CERT" -noout -enddate | cut -d= -f2)"
    else bad "憑證已過期：$CERT"; fail=1; fi
    openssl x509 -in "$CERT" -noout -issuer | grep -q 'DEV SELF-SIGNED' && warn "目前是自簽測試憑證（正式請 ./traefik-site.sh cert install）"
  else
    warn "沒有 $CERT：HTTPS 會用 Traefik 內建自簽憑證（./traefik-site.sh cert install 或 cert selfsign）"
  fi

  local n; n=$(ls config/traefik/dynamic/site-*.yml 2>/dev/null | wc -l | tr -d ' ')
  [ "$n" -gt 0 ] && ok "網域設定 $n 個" || warn "還沒有任何網域（./traefik-site.sh add）"

  for p in "$HTTP_PORT" "$HTTPS_PORT" "$DASHBOARD_PORT"; do
    who=$(port_holder "$p")
    if [ -z "$who" ]; then ok "port $p 可用"
    else
      bad "port $p 被 $who 佔用"
      [[ $who == *dev-mon-nginx-proxy* ]] && echo "      nginx 版 proxy 還在跑：正式切換請先停它；並存測試請在 .env 改 HTTPS_PORT=8443"
      fail=1
    fi
  done
  return $fail
}

# ---------------------------------------------------------------------------
cmd_start() {
  if running; then ok "$CONTAINER 已在執行（$(health)）"; cmd_status; return; fi
  if ! cmd_check; then
    echo
    [ "${FORCE:-0}" = 1 ] || die "檢查沒過，未啟動（解決後再跑，或 FORCE=1 ./traefik.sh start 強制）"
    warn "FORCE=1，忽略檢查結果繼續啟動"
  fi
  echo; echo "${B}啟動${N}"
  compose up -d
  wait_healthy
  cmd_status
}

wait_healthy() {
  local i h
  printf '  等待 healthy'
  for i in $(seq 1 30); do
    h=$(health)
    [ "$h" = healthy ] && { echo; ok "healthy"; return 0; }
    [ "$h" = unhealthy ] && break
    printf '.'; sleep 1
  done
  echo; bad "狀態：$h"; docker logs --tail 20 "$CONTAINER" 2>&1 | sed 's/^/      /'; return 1
}

cmd_stop() {
  running || { warn "$CONTAINER 沒在跑"; return 0; }
  [ "${1:-}" = -y ] || confirm "停止 $CONTAINER？（所有網域會斷線）" || return 0
  compose down
}

cmd_restart() {
  running || { cmd_start; return; }
  [ "${1:-}" = -y ] || confirm "重啟 $CONTAINER？（會中斷連線數秒；改網域/憑證不需要重啟）" || return 0
  compose up -d --force-recreate
  wait_healthy
}

cmd_update() {
  echo "${B}拉取映像${N}（compose 指定的版本：$(sed -n 's/^ *image: *//p' docker-compose.yml)）"
  compose pull
  if running; then
    confirm "套用新映像？（重建容器，中斷數秒）" || return 0
    compose up -d
    wait_healthy
  fi
}

cmd_status() {
  echo "${B}容器${N}"
  if running; then
    ok "$CONTAINER：$(docker inspect -f '{{.State.Status}}，啟動於 {{.State.StartedAt}}' "$CONTAINER" | cut -c1-40)，health=$(health)"
    docker port "$CONTAINER" | sed 's/^/      /'
  else
    bad "$CONTAINER 沒在跑（$(health)）"
    return 0
  fi
  echo "${B}路由${N}"
  if command -v jq >/dev/null && curl -fsS -m 3 "$API/http/routers" >/dev/null 2>&1; then
    curl -fsS -m 3 "$API/http/routers" | jq -r '.[] | select(.provider=="file") |
      "\(if .status=="enabled" then "  ✔" else "  ✘" end) \(.rule | capture("Host\\(`(?<h>[^`]+)`").h // .rule)\t\(.status)"' | column -t -s $'\t'
    curl -fsS -m 3 "$API/http/services" | jq -r '.[] | select(.provider=="file") | select(.serverStatus) |
      .serverStatus | to_entries[] | select(.value!="UP") | "  ✘ 後端 \(.key) \(.value)"'
  else
    warn "API 讀不到（沒有 jq 或 Dashboard port 不通）"
  fi
  echo "${B}Dashboard${N}  $DASH_URL"
}

cmd_logs() {   # logs [all|errors|access]
  case ${1:-all} in
    errors) docker logs --since 24h "$CONTAINER" 2>&1 | grep -E ' (ERR|WRN) |level=(error|warn)' | tail -50 ;;
    access) docker logs -f --tail 50 "$CONTAINER" 2>&1 | grep --line-buffered -E '"(GET|POST|PUT|DELETE|HEAD|OPTIONS|PATCH) ' ;;
    *)      docker logs -f --tail 100 "$CONTAINER" ;;
  esac
}

cmd_dashboard() {
  running || die "$CONTAINER 沒在跑"
  echo "$DASH_URL"
  if command -v open >/dev/null 2>&1; then open "$DASH_URL"
  elif command -v xdg-open >/dev/null 2>&1 && [ -n "${DISPLAY:-}" ]; then xdg-open "$DASH_URL"
  else echo "遠端主機：在你自己電腦執行  ssh -L $DASHBOARD_PORT:127.0.0.1:$DASHBOARD_PORT <主機>  再開上面網址"; fi
}

# ---------------------------------------------------------------------------
# fzf 選單（右側即時預覽狀態）
# ---------------------------------------------------------------------------
menu() {
  local c
  command -v fzf >/dev/null 2>&1 || die "需要 fzf（brew install fzf / sudo apt install fzf），或直接用 ./traefik.sh <指令>"
  while true; do
    c=$(printf '%s\n' \
        "start      啟動（先做檢查，等到 healthy）" \
        "status     狀態：容器、各網域路由、後端健康" \
        "sites      網域 / 憑證管理（traefik-site.sh）" \
        "logs       即時 log（Ctrl-C 返回）" \
        "access     只看存取 log（Ctrl-C 返回）" \
        "errors     最近 24 小時的錯誤 / 警告" \
        "dashboard  開啟 Dashboard" \
        "restart    重啟容器" \
        "update     拉新映像並套用" \
        "check      只做啟動前檢查" \
        "shell      進容器 sh" \
        "stop       停止" \
        "quit       離開" \
      | fzf --prompt="traefik> " --height=60% --reverse --no-multi \
            --header="dev-log-traefik｜$(running && echo "執行中 ($(health))" || echo 已停止)｜Dashboard :$DASHBOARD_PORT" \
            --preview="$BASE_DIR/traefik.sh _preview {1}" --preview-window=right,60%,wrap) || return 0
    echo
    case ${c%% *} in
      start)     ( cmd_start ) || true ;;
      status)    ( cmd_status ) || true ;;
      sites)     "$BASE_DIR/traefik-site.sh" || true ;;
      logs)      ( trap 'exit 0' INT; cmd_logs all ) || true ;;
      access)    ( trap 'exit 0' INT; cmd_logs access ) || true ;;
      errors)    ( cmd_logs errors ) || true ;;
      dashboard) ( cmd_dashboard ) || true ;;
      restart)   ( cmd_restart ) || true ;;
      update)    ( cmd_update ) || true ;;
      check)     ( cmd_check ) || true ;;
      shell)     docker exec -it "$CONTAINER" sh || true ;;
      stop)      ( cmd_stop ) || true ;;
      quit)      return 0 ;;
    esac
    echo; read -r -p "（Enter 回選單）" _ </dev/tty || true
  done
}

preview() {   # fzf 預覽窗：依目前反白的項目顯示對應資訊
  case $1 in
    start|check)    cmd_check 2>&1 || true ;;
    status|restart|stop|dashboard) cmd_status 2>&1 || true ;;
    sites)          ./traefik-site.sh list 2>&1 ;;
    logs|access)    docker logs --tail 30 "$CONTAINER" 2>&1 || echo "（容器不存在）" ;;
    errors)         cmd_logs errors 2>&1 | tail -30; true ;;
    update)         docker image ls traefik --format '{{.Repository}}:{{.Tag}}  {{.CreatedSince}}  {{.Size}}' ;;
    *)              true ;;
  esac
}

case ${1:-menu} in
  menu)            menu ;;
  _preview)        preview "${2:-}" ;;
  start|up)        cmd_start ;;
  stop|down)       shift; cmd_stop "$@" ;;
  restart)         shift; cmd_restart "$@" ;;
  update)          cmd_update ;;
  status|ps)       cmd_status ;;
  check)           cmd_check ;;
  logs)            cmd_logs all ;;
  access)          cmd_logs access ;;
  errors)          cmd_logs errors ;;
  dashboard|dash)  cmd_dashboard ;;
  shell|sh)        docker exec -it "$CONTAINER" sh ;;
  sites|site)      shift; exec "$BASE_DIR/traefik-site.sh" "$@" ;;
  -h|--help|help)  sed -n '2,/^# =====/p' "$0" | sed 's/^# \{0,1\}//' ;;
  *)               die "不認得的指令：$1（./traefik.sh help）" ;;
esac
