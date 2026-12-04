#!/usr/bin/env bash
# =============================================================================
# traefik.sh — dev-log-traefik 快速啟動 / 管理（fzf 選單）
#
#   ./traefik.sh              # fzf 選單（右側預覽目前狀態）
#   ./traefik.sh start        # 啟動前檢查 → docker compose up -d → 等 healthy
#   ./traefik.sh stop | restart | update | status | logs | errors | dashboard | shell | check
#   ./traefik.sh cve [--scan] [版本]  # 有沒有官方安全公告；--scan 再用 Trivy 掃映像檔；給版本 = 升級前先查
#   ./traefik.sh sites        # 網域 / 憑證管理 → 交給 traefik-site.sh
#   ./traefik.sh user add <帳號> | passwd <帳號> | del <帳號> | list
#                             # 對外 Dashboard（:18090）的帳號密碼，改完即時生效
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
DASHBOARD_PUBLIC_PORT="${DASHBOARD_PUBLIC_PORT:-18090}"
DASH_URL="http://127.0.0.1:$DASHBOARD_PORT/dashboard/"
HTPASSWD_FILE=config/traefik/auth/dashboard.htpasswd
DASH_AUTH_YML=config/traefik/dynamic/dashboard-auth.yml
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

  if [ -s "$HTPASSWD_FILE" ]; then ok "對外 Dashboard 帳號 $(grep -c . "$HTPASSWD_FILE") 個"
  else warn "對外 Dashboard（:$DASHBOARD_PUBLIC_PORT）還沒有帳號，打不開（./traefik.sh user add <帳號>）"; fi

  for p in "$HTTP_PORT" "$HTTPS_PORT" "$DASHBOARD_PORT" "$DASHBOARD_PUBLIC_PORT"; do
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
  # 重建映像：重新拉官方 traefik:<版本>（同版本也可能有重建）＋ apk upgrade 吃最新的 Alpine 修補
  echo "${B}重建映像${N} traefik:$TRAEFIK_VERSION + apk upgrade"
  compose build --pull --no-cache
  if running; then
    confirm "套用新映像？（重建容器，中斷數秒）" || return 0
    compose up -d
    wait_healthy
  fi
}

# ---------------------------------------------------------------------------
# cve：① GitHub 上 Traefik 官方安全公告，比對 .env 的版本；② 選用：Trivy 掃映像檔
# ---------------------------------------------------------------------------
TRAEFIK_VERSION="${TRAEFIK_VERSION:-v3.8.0}"
TRIVY_IMAGE="${TRIVY_IMAGE:-aquasec/trivy:0.76.2}"   # 固定版本；0.69.4~0.69.6 是 2026-03 被植入惡意程式的版本
CVE_DAYS="${CVE_DAYS:-365}"

# jq：把 v3.8.0-rc.3 轉成可比較的陣列；正式版 > 同號的 rc > ea
JQ_VER='def key: ltrimstr("v") | capture("^(?<a>[0-9]+)\\.(?<b>[0-9]+)\\.(?<c>[0-9]+)(-(?<k>[a-z]+)\\.?(?<n>[0-9]*))?")
          | [(.a|tonumber),(.b|tonumber),(.c|tonumber),
             (if .k == null then 2 elif .k == "rc" then 1 else 0 end), ((.n // "0") | if . == "" then 0 else tonumber end)];
        def inrange($v): split(",") | map(gsub("^\\s+|\\s+$";"")) | map(select(. != ""))
          | length > 0 and all(capture("^(?<op>[<>=]+)\\s*(?<ver>\\S+)$") as $m
              | ($v|key) as $x | ($m.ver|key) as $r
              | if $m.op == ">=" then $x >= $r elif $m.op == "<=" then $x <= $r
                elif $m.op == "<" then $x < $r elif $m.op == ">" then $x > $r else $x == $r end);'

cmd_cve() {   # cve [--scan] [版本]：不給版本 = .env 的 TRAEFIK_VERSION；給版本 = 升級前先查候選版
  local mode="" ver=$TRAEFIK_VERSION a tmp page n hit since latest
  for a in "$@"; do case $a in --scan) mode=--scan ;; v[0-9]*|[0-9]*) ver=v${a#v} ;; *) die "cve 參數：[--scan] [版本，例 v3.8.1]" ;; esac; done
  local TRAEFIK_VERSION=$ver
  command -v jq >/dev/null || die "需要 jq"
  tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
  since=$(date -u -d "-$CVE_DAYS days" +%F 2>/dev/null || date -u -v-"$CVE_DAYS"d +%F)

  echo "${B}① Traefik 官方安全公告${N}（目前版本 $TRAEFIK_VERSION；GitHub traefik/traefik）"
  : > "$tmp/all.json"
  for page in 1 2 3 4 5; do
    curl -fsS -m 15 -H 'Accept: application/vnd.github+json' \
      "https://api.github.com/repos/traefik/traefik/security-advisories?per_page=100&page=$page" > "$tmp/p.json" \
      || { bad "無法連到 GitHub API（網路或速率限制）"; return 1; }
    n=$(jq length "$tmp/p.json"); [ "$n" -gt 0 ] || break
    jq -c '.[]' "$tmp/p.json" >> "$tmp/all.json"
    [ "$n" -lt 100 ] && break
  done
  ok "取得 $(wc -l < "$tmp/all.json" | tr -d ' ') 則公告，其中近 $CVE_DAYS 天：$(jq -s --arg s "$since" '[.[]|select(.published_at >= $s)]|length' "$tmp/all.json") 則"

  hit=$(jq -rs --arg v "$TRAEFIK_VERSION" "$JQ_VER"'
    .[] | . as $a
    | [.vulnerabilities[]? | select(.package.name | test("traefik/traefik"))
       | select((.vulnerable_version_range // "") | inrange($v))] as $m
    | select($m | length > 0)
    | "\($a.severity | ascii_upcase)\t\($a.cve_id // $a.ghsa_id)\t\($a.published_at[0:10])\t修正：\($m | map(.patched_versions // "無") | unique | join(","))\t\($a.summary)"' "$tmp/all.json")
  if [ -z "$hit" ]; then
    ok "沒有任何公告影響 $TRAEFIK_VERSION"
  else
    bad "$TRAEFIK_VERSION 受以下公告影響："
    echo "$hit" | sort | sed 's/^/      /'
    echo "      → 把 .env 的 TRAEFIK_VERSION 改成上面「修正」的版本，再 ./traefik.sh update"
  fi
  latest=$(curl -fsS -m 10 https://api.github.com/repos/traefik/traefik/releases/latest | jq -r .tag_name 2>/dev/null || true)
  [ -n "$latest" ] && { [ "$latest" = "$TRAEFIK_VERSION" ] && ok "已是最新正式版 $latest" || warn "最新正式版 $latest（目前 $TRAEFIK_VERSION）：升級前先改 .env 再跑一次 cve"; }

  echo
  echo "${B}② 映像檔掃描${N}（Trivy：Alpine 套件 + traefik 執行檔的 Go 相依）"
  if [ "$mode" != --scan ]; then
    echo "  略過；要掃請執行 ./traefik.sh cve --scan（第一次會下載 Trivy 與漏洞資料庫，約 1 分鐘）"
    return 0
  fi
  local img="dev-log-traefik:$TRAEFIK_VERSION"
  docker image inspect "$img" >/dev/null 2>&1 || { warn "還沒有 $img，先建置"; compose build --pull; }
  # 匯出成 tar 唯讀交給 Trivy，不掛 docker.sock：掃描器本身被入侵也碰不到 Docker
  docker save "$img" -o "$tmp/img.tar"
  docker run --rm -v "$tmp/img.tar:/in/img.tar:ro" -v dev-log-trivy-cache:/root/.cache "$TRIVY_IMAGE" \
    image --quiet --scanners vuln --format json --input /in/img.tar > "$tmp/scan.json" 2>/dev/null \
    || { bad "Trivy 執行失敗"; return 1; }
  jq -r '.Results[] | "  \(if ((.Vulnerabilities // []) | length) == 0 then "✔" else "✘" end) \(.Target | sub("^/in/img.tar ";"作業系統 ")): \((.Vulnerabilities // []) | length) 個"' "$tmp/scan.json"
  jq -r '[.Results[].Vulnerabilities[]?] | group_by(.PkgName)[]
         | "      \(.[0].PkgName) \(.[0].InstalledVersion) → \([.[].FixedVersion // "未修"] | unique | join(",")) ｜ "
           + ([.[].Severity] | group_by(.) | map("\(.[0])×\(length)") | join(" "))' "$tmp/scan.json"
  if jq -e '[.Results[].Vulnerabilities[]? | select(.FixedVersion != null and .FixedVersion != "")] | length > 0' "$tmp/scan.json" >/dev/null; then
    echo "      → 有已修正的套件：./traefik.sh update 重建映像即可吃到修補"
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
  echo "對外（要帳號密碼）：https://<主機 IP 或名稱>:$DASHBOARD_PUBLIC_PORT/dashboard/"
}

# ---------------------------------------------------------------------------
# 對外 Dashboard 帳號：bcrypt 存在 $HTPASSWD_FILE，每次改完由它產生 $DASH_AUTH_YML
# （帳號寫在設定裡，Traefik 才會因內容變更而即時重讀；沒有帳號就刪掉 → router 不生效）
# ---------------------------------------------------------------------------
dash_reload() {
  local tmp line
  if [ ! -s "$HTPASSWD_FILE" ]; then rm -f "$DASH_AUTH_YML"; return; fi
  tmp=$(mktemp "$DASH_AUTH_YML.XXXXXX")
  {
    echo "# 由 ./traefik.sh user 產生，不要手改、不進 git。來源：$HTPASSWD_FILE"
    echo "http:"
    echo "  middlewares:"
    echo "    dashboard-auth:"
    echo "      basicAuth:"
    echo "        realm: dev-log-traefik"
    echo "        removeHeader: true"
    echo "        users:"
    while IFS= read -r line; do [ -n "$line" ] && echo "          - '$line'"; done < "$HTPASSWD_FILE"
  } > "$tmp"
  # 檔名不是 .yml/.yaml 結尾時 Traefik 不會讀到寫一半的暫存檔；換上去是原子的 rename
  chmod 644 "$tmp"; mv "$tmp" "$DASH_AUTH_YML"
}

valid_user() { [[ ${1:-} =~ ^[A-Za-z0-9._-]{1,32}$ ]] || die "帳號只能用英數字與 . _ -（1~32 字）"; }

set_password() {   # set_password <帳號>：互動輸入密碼兩次，寫入 / 覆蓋
  local u=$1 p1 p2 hash tmp
  command -v htpasswd >/dev/null 2>&1 || die "需要 htpasswd：sudo apt install apache2-utils"
  read -r -s -p "密碼（至少 12 字）: " p1 </dev/tty; echo
  read -r -s -p "再輸入一次: " p2 </dev/tty; echo
  [ "$p1" = "$p2" ] || die "兩次密碼不一樣"
  [ ${#p1} -ge 12 ] || die "密碼太短（至少 12 字）"
  # -i：密碼從 stdin 讀，不會出現在 ps / shell history；-B -C 12：bcrypt cost 12
  hash=$(printf '%s' "$p1" | htpasswd -niBC 12 "$u") || die "htpasswd 失敗"
  mkdir -p "$(dirname "$HTPASSWD_FILE")"
  tmp=$(mktemp "$HTPASSWD_FILE.XXXXXX")
  { [ -f "$HTPASSWD_FILE" ] && grep -v "^$u:" "$HTPASSWD_FILE" || true; echo "$hash"; } | grep . > "$tmp"
  chmod 600 "$tmp"; mv "$tmp" "$HTPASSWD_FILE"
}

cmd_user() {
  local action=${1:-list} u=${2:-}
  touch "$HTPASSWD_FILE" 2>/dev/null || true
  case $action in
    list|ls)
      if [ -s "$HTPASSWD_FILE" ]; then cut -d: -f1 "$HTPASSWD_FILE"; else echo "（還沒有帳號）"; fi ;;
    add)
      valid_user "$u"
      grep -q "^$u:" "$HTPASSWD_FILE" && die "$u 已存在（改密碼用 ./traefik.sh user passwd $u）"
      set_password "$u"; dash_reload; ok "已新增 $u" ;;
    passwd)
      valid_user "$u"
      grep -q "^$u:" "$HTPASSWD_FILE" || die "沒有 $u"
      set_password "$u"; dash_reload; ok "已更新 $u 的密碼" ;;
    del|rm)
      valid_user "$u"
      grep -q "^$u:" "$HTPASSWD_FILE" || die "沒有 $u"
      local tmp; tmp=$(mktemp "$HTPASSWD_FILE.XXXXXX")
      grep -v "^$u:" "$HTPASSWD_FILE" > "$tmp" || true
      chmod 600 "$tmp"; mv "$tmp" "$HTPASSWD_FILE"
      dash_reload; ok "已刪除 $u"
      [ -s "$HTPASSWD_FILE" ] || warn "已經沒有帳號：對外 Dashboard 現在打不開" ;;
    *) die "用法：./traefik.sh user add|passwd|del <帳號>  或  ./traefik.sh user list" ;;
  esac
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
        "user       對外 Dashboard 帳號（列出 / 新增 / 改密碼 / 刪除）" \
        "restart    重啟容器" \
        "update     重建映像（官方版 + Alpine 安全更新）並套用" \
        "cve        安全公告：目前版本受不受影響（--scan 另掃映像檔）" \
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
      user)      ( user_menu ) || true ;;
      restart)   ( cmd_restart ) || true ;;
      update)    ( cmd_update ) || true ;;
      cve)       ( cmd_cve --scan ) || true ;;
      check)     ( cmd_check ) || true ;;
      shell)     docker exec -it "$CONTAINER" sh || true ;;
      stop)      ( cmd_stop ) || true ;;
      quit)      return 0 ;;
    esac
    echo; read -r -p "（Enter 回選單）" _ </dev/tty || true
  done
}

user_menu() {
  local a u
  a=$(printf '%s\n' list add passwd del | fzf --prompt="user> " --height=30% --reverse \
        --preview="$BASE_DIR/traefik.sh user list") || return 0
  [ "$a" = list ] && { cmd_user list; return; }
  read -r -p "帳號: " u </dev/tty
  cmd_user "$a" "$u"
}

preview() {   # fzf 預覽窗：依目前反白的項目顯示對應資訊
  case $1 in
    start|check)    cmd_check 2>&1 || true ;;
    status|restart|stop|dashboard) cmd_status 2>&1 || true ;;
    sites)          ./traefik-site.sh list 2>&1 ;;
    user)           echo "對外 Dashboard  https://<主機>:$DASHBOARD_PUBLIC_PORT/dashboard/"; echo; cmd_user list 2>&1 ;;
    logs|access)    docker logs --tail 30 "$CONTAINER" 2>&1 || echo "（容器不存在）" ;;
    errors)         cmd_logs errors 2>&1 | tail -30; true ;;
    update)         docker image ls dev-log-traefik --format '{{.Repository}}:{{.Tag}}  建於 {{.CreatedSince}}  {{.Size}}' ;;
    cve)            echo "目前版本 $TRAEFIK_VERSION（.env）"; echo "Enter 執行：查官方安全公告 + Trivy 掃映像檔" ;;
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
  cve)             shift; cmd_cve "$@" ;;
  status|ps)       cmd_status ;;
  check)           cmd_check ;;
  logs)            cmd_logs all ;;
  access)          cmd_logs access ;;
  errors)          cmd_logs errors ;;
  dashboard|dash)  cmd_dashboard ;;
  user|users)      shift; cmd_user "$@" ;;
  shell|sh)        docker exec -it "$CONTAINER" sh ;;
  sites|site)      shift; exec "$BASE_DIR/traefik-site.sh" "$@" ;;
  -h|--help|help)  sed -n '2,/^# =====/p' "$0" | sed 's/^# \{0,1\}//' ;;
  *)               die "不認得的指令：$1（./traefik.sh help）" ;;
esac
