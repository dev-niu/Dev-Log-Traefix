#!/usr/bin/env bash
# =============================================================================
# traefik-site.sh — dev-log-traefik 的管理選單（Traefik 版的 proxy-site.sh）
#
#   ./traefik-site.sh                                   # fzf 選單
#   ./traefik-site.sh init                              # 首次：建網路、.env、acme.json、檢查憑證
#   ./traefik-site.sh up | down | status | logs
#   ./traefik-site.sh add  <domain> <host:port> [健康檢查路徑] [file|letsencrypt]
#   ./traefik-site.sh list
#   ./traefik-site.sh test [domain]                     # 不給 domain = 全部
#   ./traefik-site.sh remove <domain> [-y]
#   ./traefik-site.sh cert                              # 憑證資訊、涵蓋哪些網域
#   ./traefik-site.sh cert pull [--apply]               # 向中央主機拉 TWCA 最新憑證（ssl-pull.sh）
#   ./traefik-site.sh cert install <fullchain.pem> <privkey.pem>
#   ./traefik-site.sh cert selfsign                     # 本機開發用自簽 *.niu.edu.tw
#   ./traefik-site.sh cert reload                       # 換了 certs/ 檔案後讓 Traefik 重讀
#
# 例：
#   ./traefik-site.sh add loki-sys.niu.edu.tw loki-nginx-sys:80
#   ./traefik-site.sh add prom-sys.niu.edu.tw prom-nginx-sys:80 "" file
#
# 憑證兩種模式（每個網域各自選）：
#   file         TWCA *.niu.edu.tw 萬用憑證（config/traefik/certs/），預設。前面有 WAF 時用這個。
#   letsencrypt  Traefik 自動申請 / 續約（HTTP-01，需外部能經 80 port 連到本機）。
#
# 新增網域時依序檢查，任一關失敗就停，不會動到線上設定：
#   1. 網域格式
#   2. 憑證涵蓋（file 模式）：openssl -checkhost
#   3. 後端格式（容器名或 IP + port）
#   4. 從 EDGE_NET 網路內實際連後端
#   5. 寫入 dynamic/site-<domain>.yml（先寫暫存檔再 mv，Traefik 不會讀到半個檔）
#   6. 向 Traefik API 確認 router 狀態 enabled（有錯自動還原）→ 跑 test
#
# Traefik 監看 dynamic/，改檔即生效，不需要 reload。
# 沒裝 fzf 也能用（退回編號選單）；Ubuntu：sudo apt install fzf jq
# =============================================================================
set -euo pipefail

BASE_DIR="${BASE_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
cd "$BASE_DIR"
[ -f .env ] && { set -a; . ./.env; set +a; }

TK_DIR="$BASE_DIR/config/traefik"
DYN_DIR="$TK_DIR/dynamic"
CERT_DIR="$TK_DIR/certs"
CERT="${CERT:-$CERT_DIR/fullchain.pem}"
KEY="${KEY:-$CERT_DIR/privkey.pem}"
ACME_JSON="$BASE_DIR/data/acme.json"
CONTAINER="${CONTAINER:-dev-log-traefik}"
EDGE_NET="${EDGE_NET:-siem-edge}"
EDGE_SUBNET="${EDGE_SUBNET:-172.30.0.0/24}"
IMAGE="${IMAGE:-traefik:${TRAEFIK_VERSION:-v3.8.0}}"
API="http://127.0.0.1:${DASHBOARD_PORT:-8090}/api"
TEST_ADDR="${TEST_ADDR:-127.0.0.1}"     # test 時連本機，不經 WAF
TEST_PORT="${TEST_PORT:-${HTTPS_PORT:-443}}"
PUBLIC_IP="${PUBLIC_IP:-203.145.203.92}"

# 選單裡預先列出的網域（ip_domain_names.txt），也可以直接打新的
KNOWN_DOMAINS=(
  prom-net.niu.edu.tw
  prom-sys.niu.edu.tw
  loki-net.niu.edu.tw
  loki-sys.niu.edu.tw
  loki-net-udp-sflow.niu.edu.tw
)

if [ -t 1 ]; then R=$'\e[31m' G=$'\e[32m' Y=$'\e[33m' B=$'\e[1m' D=$'\e[2m' N=$'\e[0m'; else R= G= Y= B= D= N=; fi
ok()   { echo "  ${G}✔${N} $*"; }
warn() { echo "  ${Y}!${N} $*"; }
bad()  { echo "  ${R}✘${N} $*"; }
step() { echo "${B}[$1]${N} $2"; }
die()  { echo "${R}[錯誤]${N} $*" >&2; exit 1; }

ask() {   # ask <提示> [預設值]
  local v
  read -r -p "$1${2:+ [$2]}: " v </dev/tty
  echo "${v:-${2:-}}"
}
ASSUME_YES=false
confirm() { $ASSUME_YES && return 0; local v=""; read -r -p "$1 [y/N]: " v </dev/tty || return 1; [[ $v =~ ^[Yy]$ ]]; }

have_fzf() { command -v fzf >/dev/null 2>&1; }

pick() {  # pick <提示>：從 stdin 選一行
  local prompt=$1 lines x
  mapfile -t lines
  [ ${#lines[@]} -gt 0 ] || return 1
  if have_fzf; then
    printf '%s\n' "${lines[@]}" | fzf --prompt="$prompt> " --height=40% --reverse --no-multi
  else
    PS3="$prompt（輸入編號）: "
    select x in "${lines[@]}"; do [ -n "${x:-}" ] && { echo "$x"; return 0; }; done </dev/tty
    return 1
  fi
}

pick_or_type() {  # pick_or_type <提示> [預設]：從 stdin 選，或直接打新值（fzf --print-query）
  local prompt=$1 def=${2:-} out
  if have_fzf; then
    # Enter：有符合的就選它、沒有就用打的字；Alt-Enter：一律用打的字（打的值剛好模糊比對到別的項目時）
    out=$(fzf --prompt="$prompt> " --height=40% --reverse --no-multi --print-query \
              --bind 'enter:accept-or-print-query,alt-enter:print-query' \
              --header="↑↓ 選擇，或直接輸入新值（Alt-Enter = 一律用輸入的文字）" --query="$def") || true
    # 有選中 → 第 2 行；沒選中 → 第 1 行（打的字）
    out=$(echo "$out" | sed '/^$/d' | tail -1)
    out=${out%%[[:space:]]*}
    [ -n "$out" ] || return 1
    echo "$out"
  else
    cat >/dev/null
    ask "$prompt" "$def"
  fi
}

# ---------------------------------------------------------------------------
# 小工具
# ---------------------------------------------------------------------------
slug()       { echo "$1" | tr '.' '-'; }                 # loki-net.niu.edu.tw → loki-net-niu-edu-tw
site_file()  { echo "$DYN_DIR/site-$1.yml"; }
site_meta()  { sed -n "s/^# $2: *//p" "$1" | head -1; }  # site_meta <file> backend|health|tls

valid_domain()  { [[ $1 =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]]; }
valid_backend() { [[ $1 =~ ^[A-Za-z0-9._-]+:[0-9]{1,5}$ ]] && (( 10#${1##*:} >= 1 && 10#${1##*:} <= 65535 )); }
valid_path()    { [[ -z $1 || $1 =~ ^/[A-Za-z0-9._/-]*$ ]]; }

cert_covers()   { [ -f "$CERT" ] && openssl x509 -in "$CERT" -noout -checkhost "$1" 2>/dev/null | grep -q 'does match'; }
cert_serial()   { openssl x509 -in "$CERT" -noout -serial 2>/dev/null | cut -d= -f2; }

container_running() { docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null | grep -q true; }
api() { curl -fsS -m 5 "$API/$1" 2>/dev/null; }

domains() {
  local f
  shopt -s nullglob
  for f in "$DYN_DIR"/site-*.yml; do f=$(basename "$f" .yml); echo "${f#site-}"; done
}

rows() {
  local d f
  for d in $(domains); do
    f=$(site_file "$d")
    printf '%-32s → %-24s %-12s %s\n' "$d" "$(site_meta "$f" backend)" "$(site_meta "$f" tls)" "$(site_meta "$f" health)"
  done
}

pick_domain() { rows | pick "$1" | awk '{print $1}'; }

edge_containers() {   # 列出 EDGE_NET 上的容器，給選後端用
  docker network inspect "$EDGE_NET" -f '{{range .Containers}}{{.Name}}{{"\n"}}{{end}}' 2>/dev/null \
    | sed '/^$/d' | grep -vx "$CONTAINER" | sort || true
}

probe() {   # probe <url> → 印出 HTTP 狀態碼（000 = 連不上）；從 EDGE_NET 網路內打
  local url=$1 out
  if container_running; then
    out=$(docker exec "$CONTAINER" wget -S -q -O /dev/null -T 5 "$url" 2>&1 || true)
  else
    out=$(docker run --rm --network "$EDGE_NET" --entrypoint wget "$IMAGE" -S -q -O /dev/null -T 5 "$url" 2>&1 || true)
  fi
  out=$(echo "$out" | grep -oE 'HTTP/[0-9.]+ [0-9]{3}' | tail -1 | awk '{print $2}')
  echo "${out:-000}"
}

days_left() {   # 憑證剩幾天（GNU / BSD date 都可）
  local end e
  end=$(openssl x509 -in "$CERT" -noout -enddate | cut -d= -f2)
  e=$(date -d "$end" +%s 2>/dev/null || date -j -f '%b %e %T %Y %Z' "$end" +%s 2>/dev/null || echo 0)
  echo $(( (e - $(date +%s)) / 86400 ))
}

# ---------------------------------------------------------------------------
# 設定檔產生
# ---------------------------------------------------------------------------
render_tls() {
  cat <<EOF
# 由 traefik-site.sh 產生。預設憑證 = TWCA *.niu.edu.tw 萬用憑證。
# 換憑證後執行 ./traefik-site.sh cert reload：會重寫這個檔（更新下面時間戳），
# Traefik 偵測到變更就會重新讀取憑證內容，不需重啟、不中斷連線。
# updated: $(date '+%F %T')
tls:
  options:
    default:
      minVersion: VersionTLS12
  stores:
    default:
      # SNI 對不上任何憑證（或沒帶 SNI）時用這張，而不是 Traefik 內建的自簽憑證
      defaultCertificate:
        certFile: /etc/traefik/certs/fullchain.pem
        keyFile: /etc/traefik/certs/privkey.pem
  certificates:
    - certFile: /etc/traefik/certs/fullchain.pem
      keyFile: /etc/traefik/certs/privkey.pem
EOF
}

render_site() {  # render_site <domain> <backend> <health> <tls>
  local d=$1 be=$2 health=$3 tls=$4 n
  n=$(slug "$d")
  cat <<EOF
# 由 traefik-site.sh 產生。要改請重跑 ./traefik-site.sh add，手動修改會被覆蓋。
# domain: $d
# backend: $be
# health: $health
# tls: $tls
# updated: $(date '+%F %T') by ${SUDO_USER:-${USER:-unknown}}
http:
  routers:
    $n:
      rule: "Host(\`$d\`)"
      entryPoints: [websecure]
      service: $n
EOF
  if [ "$tls" = letsencrypt ]; then
    printf '      tls:\n        certResolver: letsencrypt\n'
  else
    printf '      tls: {}            # 用 tls.yml 的萬用憑證\n'
  fi
  cat <<EOF
  services:
    $n:
      loadBalancer:
        passHostHeader: true     # 後端 nginx 收到原本的 Host（= nginx 版的 proxy_set_header Host \$host）
        servers:
          - url: "http://$be"
EOF
  if [ -n "$health" ]; then
    cat <<EOF
        # 主動健康檢查：非 2xx/3xx 會把後端標為不健康 → 此網域全部回 503
        healthCheck:
          path: $health
          interval: 15s
          timeout: 5s
EOF
  fi
}

write_atomic() {  # write_atomic <目的檔>，內容從 stdin；暫存檔副檔名非 .yml，Traefik 不會讀
  local dst=$1 tmp
  tmp=$(mktemp "$DYN_DIR/.tmp.XXXXXX")
  cat > "$tmp"
  chmod 644 "$tmp"
  mv -f "$tmp" "$dst"
}

wait_router() {  # wait_router <domain>：等 Traefik 載入，印出狀態；enabled 回 0
  local n st i
  n="$(slug "$1")@file"
  for i in 1 2 3 4 5 6 7 8 9 10; do
    st=$(api "http/routers/$n" | jq -r '.status // empty' 2>/dev/null || true)
    [ "$st" = enabled ] && return 0
    [ "$st" = disabled ] && break
    sleep 0.5
  done
  api "http/routers/$n" | jq -r '.error[]? // empty' 2>/dev/null | sed 's/^/      /' || true
  [ -n "$st" ] || echo "      （API 查不到 router $n；docker logs $CONTAINER 看 file provider 錯誤）"
  return 1
}

# ---------------------------------------------------------------------------
# init / up / down / status / logs
# ---------------------------------------------------------------------------
cmd_init() {
  command -v docker >/dev/null || die "沒有 docker"
  command -v jq >/dev/null || warn "沒有 jq（add 的 API 驗證會用到）：sudo apt install jq"
  have_fzf || warn "沒有 fzf，會退回編號選單：sudo apt install fzf"

  step 1/4 "Docker 網路 $EDGE_NET"
  if docker network inspect "$EDGE_NET" >/dev/null 2>&1; then ok "已存在"
  else docker network create --subnet "$EDGE_SUBNET" "$EDGE_NET" >/dev/null && ok "已建立（$EDGE_SUBNET）"; fi

  step 2/4 ".env"
  if [ -f .env ]; then ok "已存在"; else cp .env.example .env && ok "由 .env.example 建立，請檢查 port / ACME 設定"; fi

  step 3/4 "data/acme.json"
  mkdir -p data; [ -f "$ACME_JSON" ] || : > "$ACME_JSON"; chmod 600 "$ACME_JSON"
  ok "chmod 600（權限太寬 Traefik 會拒絕使用）"

  step 4/4 "憑證 + tls.yml"
  mkdir -p "$DYN_DIR" "$CERT_DIR"
  [ -f "$DYN_DIR/tls.yml" ] || render_tls | write_atomic "$DYN_DIR/tls.yml"
  ok "dynamic/tls.yml"
  if [ -f "$CERT" ] && [ -f "$KEY" ]; then ok "憑證已就位：$(openssl x509 -in "$CERT" -noout -subject)"
  else
    warn "還沒有 certs/fullchain.pem + privkey.pem"
    echo "      正式：./traefik-site.sh cert install <fullchain.pem> <privkey.pem>（或 ssl-pull.sh 直接放進 certs/）"
    echo "      本機測試：./traefik-site.sh cert selfsign"
  fi
}

compose() { docker compose --project-directory "$BASE_DIR" "$@"; }

cmd_up() {
  docker network inspect "$EDGE_NET" >/dev/null 2>&1 || die "沒有 $EDGE_NET 網路，先跑 ./traefik-site.sh init"
  [ -f "$ACME_JSON" ] || { mkdir -p data; : > "$ACME_JSON"; }
  chmod 600 "$ACME_JSON"
  [ -f "$DYN_DIR/tls.yml" ] || render_tls | write_atomic "$DYN_DIR/tls.yml"
  [ -f "$CERT" ] || warn "沒有 $CERT，HTTPS 會用 Traefik 內建自簽憑證"
  compose up -d
  cmd_status
}

cmd_status() {
  compose ps
  echo
  if api overview >/dev/null; then
    api overview | jq -r '"routers: \(.http.routers.total)（錯誤 \(.http.routers.errors)、警告 \(.http.routers.warnings)）  services: \(.http.services.total)（錯誤 \(.http.services.errors)）"'
    echo "Dashboard: http://127.0.0.1:${DASHBOARD_PORT:-8090}/dashboard/   （遠端：ssh -L ${DASHBOARD_PORT:-8090}:127.0.0.1:${DASHBOARD_PORT:-8090} <主機>）"
  else
    warn "API 連不上（容器沒跑？）"
  fi
}

# ---------------------------------------------------------------------------
# add
# ---------------------------------------------------------------------------
cmd_add() {
  local d=${1:-} be=${2:-} health="" tls=${4:-} f bak="" code hcode hint
  local interactive=false
  [ -z "$d" ] && interactive=true
  mkdir -p "$DYN_DIR"

  # 1. 網域
  if [ -z "$d" ]; then
    d=$( { for x in "${KNOWN_DOMAINS[@]}"; do
             if [ -f "$(site_file "$x")" ]; then echo "$x  (已設定 → $(site_meta "$(site_file "$x")" backend))"
             else echo "$x  (未設定)"; fi
           done; } | pick_or_type "網域") || exit 0
  fi
  d=$(echo "$d" | tr '[:upper:]' '[:lower:]' | sed 's#^https\{0,1\}://##; s#/.*$##')
  step 1/6 "網域格式：$d"
  valid_domain "$d" || die "網域格式不對：$d"
  ok "格式正確"

  f=$(site_file "$d")
  if [ -f "$f" ]; then
    warn "$d 已存在 → $(site_meta "$f" backend)（$(site_meta "$f" tls)），繼續會覆蓋"
    if $interactive; then confirm "覆蓋？" || exit 0; fi
  fi

  # 憑證模式
  if [ -z "$tls" ]; then
    if $interactive; then
      tls=$(printf '%s\n' \
        "file         TWCA *.niu.edu.tw 萬用憑證（前面有 WAF 時用這個）" \
        "letsencrypt  Let's Encrypt 自動申請（外部需能經 80 port 直連本機）" \
        | pick "憑證") || exit 0
      tls=${tls%% *}
    else
      tls=file
    fi
  fi
  [[ $tls == file || $tls == letsencrypt ]] || die "憑證模式只能是 file 或 letsencrypt：$tls"

  # 2. 憑證涵蓋
  step 2/6 "憑證（$tls）"
  if [ "$tls" = file ]; then
    [ -f "$CERT" ] || die "找不到 $CERT（cert install 或 cert selfsign）"
    if cert_covers "$d"; then ok "$(openssl x509 -in "$CERT" -noout -checkhost "$d")"
    else
      bad "憑證不涵蓋 $d"
      openssl x509 -in "$CERT" -noout -ext subjectAltName 2>/dev/null | sed 's/^/      /' || true
      die "*.niu.edu.tw 只涵蓋一層子網域（a.b.niu.edu.tw 不行）；請換網域或改用 letsencrypt"
    fi
  else
    ok "由 Traefik 向 Let's Encrypt 申請（${ACME_CA_SERVER:-正式站}）"
    warn "前提：$d 的 DNS 指向本機，且外部 80 port 能直接連進來（WAF 要放行 /.well-known/acme-challenge/）"
  fi

  # 3. 後端
  if [ -z "$be" ]; then
    be=$( { edge_containers | sed 's/$/:80/'; } | pick_or_type "後端 host:port（$EDGE_NET 上的容器，或直接打 IP:port）" \
          "$( [ -f "$f" ] && site_meta "$f" backend)") || exit 0
  fi
  step 3/6 "後端格式：$be"
  valid_backend "$be" || die "後端格式要是 host:port，例如 loki-nginx:80 或 172.30.0.5:80"
  ok "格式正確"

  # 4. 實際連後端
  step 4/6 "從 $EDGE_NET 內連 http://$be/"
  code=$(probe "http://$be/")
  case $code in
    000) bad "連不上（容器名解析不到、沒接上 $EDGE_NET、或 port 錯）"
         if $interactive; then confirm "仍要加入？（Traefik 會回 502 直到後端起來）" || exit 1
         else die "後端連不上，中止"; fi ;;
    *)   ok "HTTP $code（401/403/404 也算通：代表有連到後端的 nginx）" ;;
  esac

  # 健康檢查（選用）
  if [ $# -ge 3 ]; then
    health=$3
  elif $interactive; then
    case $d in loki-*) hint=/ready ;; prom-*) hint=/-/ready ;; *) hint="" ;; esac
    [ -f "$f" ] && hint=$(site_meta "$f" health)
    echo "  ${D}健康檢查：Traefik 定期打這個路徑，非 2xx/3xx 就把後端摘掉（整個網域回 503）。"
    echo "  後端 nginx 若對這路徑要求帳密（401），請留空不設。${N}"
    health=$(ask "  健康檢查路徑（Loki=/ready、Prometheus=/-/ready，留空=不設）" "$hint")
  fi
  valid_path "$health" || die "健康檢查路徑要以 / 開頭：$health"
  if [ -n "$health" ]; then
    hcode=$(probe "http://$be$health")
    if [[ $hcode =~ ^[23] ]]; then ok "健康檢查 $health → HTTP $hcode"
    else
      bad "健康檢查 $health → HTTP $hcode：設下去這個網域會整個 503"
      if $interactive && confirm "改成不設健康檢查？"; then health=""
      else die "健康檢查路徑不通，中止（改路徑或留空）"; fi
    fi
  fi

  # 5. 寫檔
  step 5/6 "寫入 ${f#"$BASE_DIR"/}"
  if [ -f "$f" ]; then bak=$(mktemp); cp -p "$f" "$bak"; fi
  render_site "$d" "$be" "$health" "$tls" | write_atomic "$f"
  ok "已寫入（Traefik 監看目錄，自動載入）"

  # 6. 向 API 確認
  step 6/6 "Traefik 載入狀態"
  if container_running && command -v jq >/dev/null; then
    if wait_router "$d"; then
      ok "router $(slug "$d")@file：enabled"
      [ -n "$bak" ] && rm -f "$bak"
    else
      bad "router 載入失敗，還原："
      if [ -n "$bak" ]; then mv "$bak" "$f"; else rm -f "$f"; fi
      exit 1
    fi
    echo; sleep 1; cmd_test "$d"
  else
    [ -n "$bak" ] && rm -f "$bak"
    warn "容器沒在跑（或沒有 jq），略過驗證；./traefik-site.sh up 後再 test"
  fi
}

# ---------------------------------------------------------------------------
# remove / list
# ---------------------------------------------------------------------------
cmd_remove() {
  local d="" f a
  for a in "$@"; do case $a in -y|--yes) ASSUME_YES=true ;; *) d=$a ;; esac; done
  [ -z "$d" ] && { d=$(pick_domain "要移除的網域") || exit 0; }
  f=$(site_file "$d")
  [ -f "$f" ] || die "沒有這個網域：$d"
  echo "$d → $(site_meta "$f" backend)"
  confirm "確定移除？" || exit 0
  mkdir -p "$BASE_DIR/data/removed"
  mv "$f" "$BASE_DIR/data/removed/site-$d.yml.$(date +%Y%m%d%H%M%S)"
  ok "已移除 $d（備份在 data/removed/），Traefik 自動生效"
}

cmd_list() {
  local r; r=$(rows)
  if [ -z "$r" ]; then echo "（還沒有任何網域，用 ./traefik-site.sh add 新增）"; return; fi
  printf "${B}%-32s   %-24s %-12s %s${N}\n" "網域" "後端" "憑證" "健康檢查"
  echo "$r"
}

# ---------------------------------------------------------------------------
# test：DNS → 憑證涵蓋 → 本機 443 回的憑證 → 實際送請求看分流
# ---------------------------------------------------------------------------
cmd_test() {
  local list=("$@") d f tls serial live hdr code dns st
  [ ${#list[@]} -eq 0 ] && mapfile -t list < <(domains)
  [ ${#list[@]} -gt 0 ] || { echo "（沒有網域可測）"; return; }
  serial=$(cert_serial || true)

  for d in "${list[@]}"; do
    f=$(site_file "$d")
    tls=$( [ -f "$f" ] && site_meta "$f" tls || echo "?")
    echo "${B}$d${N}  → $( [ -f "$f" ] && site_meta "$f" backend || echo '（未設定）')  [$tls]"

    dns=$( (dig +short "$d" 2>/dev/null || true) | tail -1)
    if   [ -z "$dns" ];             then warn "DNS 還查不到（測試仍直連 $TEST_ADDR）"
    elif [ "$dns" = "$PUBLIC_IP" ]; then ok "DNS → $dns"
    else                                 warn "DNS → $dns（不是 $PUBLIC_IP；若經 WAF 這是 WAF 的 IP，正常）"; fi

    if command -v jq >/dev/null && container_running; then
      st=$(api "http/routers/$(slug "$d")@file" | jq -r '.status // "不存在"' 2>/dev/null || echo "?")
      if [ "$st" = enabled ]; then ok "router enabled"; else bad "router 狀態：$st"; fi
    fi

    if [ "$tls" = file ]; then
      if cert_covers "$d"; then ok "萬用憑證涵蓋"; else bad "萬用憑證不涵蓋"; fi
    fi

    live=$(echo | openssl s_client -connect "$TEST_ADDR:$TEST_PORT" -servername "$d" 2>/dev/null \
           | openssl x509 -noout -serial -issuer 2>/dev/null || true)
    if [ -z "$live" ]; then
      bad "連不上 $TEST_ADDR:$TEST_PORT"
    elif [ "$tls" = file ]; then
      if [ "$(echo "$live" | sed -n 's/^serial=//p')" = "$serial" ]; then ok "$TEST_PORT 回應的是 certs/ 這張（序號 $serial）"
      elif echo "$live" | grep -q 'TRAEFIK DEFAULT CERT'; then bad "$TEST_PORT 回應 Traefik 內建自簽憑證（certs/ 沒讀到？docker logs $CONTAINER）"
      else bad "$TEST_PORT 回應序號 $(echo "$live" | sed -n 's/^serial=//p') ≠ 檔案 $serial（換了憑證沒 cert reload？）"; fi
    else
      ok "$TEST_PORT 回應憑證：$(echo "$live" | sed -n 's/^issuer=//p')"
    fi

    local curl_args=(-s -o /dev/null -D - -m 10 --resolve "$d:$TEST_PORT:$TEST_ADDR" "https://$d:$TEST_PORT/")
    hdr=$(curl "${curl_args[@]}" 2>/dev/null || true)
    if [ -z "$hdr" ] && hdr=$(curl -k "${curl_args[@]}" 2>/dev/null) && [ -n "$hdr" ]; then
      bad "憑證驗證失敗（自簽 / 不信任 / 鏈不完整）：正式用戶端會被拒；以下用 -k 繼續看分流"
    fi
    code=$(echo "$hdr" | awk 'NR==1{print $2}')
    case ${code:-000} in
      000)     bad "HTTPS 請求失敗（curl -v --resolve $d:$TEST_PORT:$TEST_ADDR https://$d:$TEST_PORT/ 看細節）" ;;
      404)     if [ "$(echo "$hdr" | tr -d '\r' | grep -ci '^content-length: 19$')" = 1 ]; then
                 bad "HTTP 404 page not found：Traefik 沒有這個網域的 router"
               else ok "HTTP 404（後端回的）"; fi ;;
      502|504) bad "HTTP $code：Traefik 連不到後端" ;;
      503)     bad "HTTP 503：後端被健康檢查摘掉（或沒有可用後端）" ;;
      *)       ok "HTTP $code（401 = 已到後端、等帳密，正常）" ;;
    esac
    echo
  done
}

# ---------------------------------------------------------------------------
# cert
# ---------------------------------------------------------------------------
cmd_cert_info() {
  local days d f
  [ -f "$CERT" ] || die "找不到 $CERT（cert install 或 cert selfsign）"
  echo "${B}$CERT${N}"
  openssl x509 -in "$CERT" -noout -subject -issuer -serial | sed 's/^/  /'
  openssl x509 -in "$CERT" -noout -ext subjectAltName 2>/dev/null | sed 's/^/  /' || true
  days=$(days_left)
  if (( days < 14 )); then bad "到期：$(openssl x509 -in "$CERT" -noout -enddate | cut -d= -f2)（剩 $days 天）"
  else ok "到期：$(openssl x509 -in "$CERT" -noout -enddate | cut -d= -f2)（剩 $days 天）"; fi
  echo "  鏈：$(grep -c 'BEGIN CERTIFICATE' "$CERT") 張$( [ "$(grep -c 'BEGIN CERTIFICATE' "$CERT")" -lt 2 ] && echo "  ${Y}（只有 leaf，沒有中繼鏈：部分用戶端會驗證失敗）${N}")"
  echo
  echo "${B}已設定的網域：${N}"
  for d in $(domains); do
    f=$(site_file "$d")
    if [ "$(site_meta "$f" tls)" = letsencrypt ]; then echo "  ${D}-${N} $d（letsencrypt）"
    elif cert_covers "$d"; then ok "$d"; else bad "$d（不涵蓋）"; fi
  done
  if [ -s "$ACME_JSON" ] && command -v jq >/dev/null; then
    echo; echo "${B}Let's Encrypt 已取得：${N}"
    jq -r '.[]?.Certificates[]?.domain.main' "$ACME_JSON" 2>/dev/null | sed 's/^/  /' || true
  fi
}

cmd_cert_reload() {
  render_tls | write_atomic "$DYN_DIR/tls.yml"
  ok "已重寫 dynamic/tls.yml，Traefik 會重讀憑證"
  if container_running; then sleep 2; echo; cmd_test; fi
}

cmd_cert_install() {
  local src_cert=${1:-} src_key=${2:-} stamp
  [ -z "$src_cert" ] && src_cert=$(ask "fullchain.pem 路徑（leaf + 中繼鏈）")
  [ -z "$src_key" ]  && src_key=$(ask "privkey.pem 路徑")
  [ -f "$src_cert" ] && [ -f "$src_key" ] || die "檔案不存在"
  step 1/3 "驗證"
  openssl x509 -in "$src_cert" -noout >/dev/null 2>&1 || die "$src_cert 不是 PEM 憑證"
  [ "$(openssl x509 -in "$src_cert" -noout -pubkey | openssl sha256)" = \
    "$(openssl pkey -in "$src_key" -pubout 2>/dev/null | openssl sha256)" ] || die "憑證與私鑰不配對"
  ok "憑證與私鑰配對；$(openssl x509 -in "$src_cert" -noout -subject)"
  step 2/3 "備份並安裝到 certs/"
  stamp=$(date +%Y%m%d%H%M%S)
  [ -f "$CERT" ] && cp -p "$CERT" "$CERT.$stamp"
  [ -f "$KEY" ]  && cp -p "$KEY"  "$KEY.$stamp"
  install -m 644 "$src_cert" "$CERT"
  install -m 600 "$src_key"  "$KEY"
  ok "已安裝（舊檔備份為 *.$stamp）"
  step 3/3 "讓 Traefik 重讀"
  cmd_cert_reload
}

cmd_cert_selfsign() {
  [ -f "$CERT" ] && ! openssl x509 -in "$CERT" -noout -issuer | grep -q 'DEV SELF-SIGNED' \
    && { warn "certs/ 裡已有正式憑證：$(openssl x509 -in "$CERT" -noout -subject)"; confirm "仍要覆蓋成自簽？" || exit 0; }
  mkdir -p "$CERT_DIR"
  local tmp; tmp=$(mktemp -d)
  openssl req -x509 -newkey rsa:2048 -nodes -days 90 \
    -subj "/O=DEV SELF-SIGNED/CN=*.niu.edu.tw" \
    -addext "subjectAltName=DNS:*.niu.edu.tw,DNS:niu.edu.tw" \
    -keyout "$tmp/privkey.pem" -out "$tmp/fullchain.pem" 2>/dev/null
  install -m 644 "$tmp/fullchain.pem" "$CERT"
  install -m 600 "$tmp/privkey.pem"   "$KEY"
  rm -rf "$tmp"
  ok "已產生自簽 *.niu.edu.tw（90 天，僅供本機測試；test 會顯示「憑證驗證失敗」是正常的）"
  cmd_cert_reload
}

cmd_cert() {
  case ${1:-info} in
    info)     cmd_cert_info ;;
    install)  shift; cmd_cert_install "$@" ;;
    selfsign) cmd_cert_selfsign ;;
    reload)   cmd_cert_reload ;;
    touch)    render_tls | write_atomic "$DYN_DIR/tls.yml" ;;   # 只讓 Traefik 重讀憑證，不跑 test（給 ssl-pull.sh 用）
    pull)     shift; "$BASE_DIR/ssl-pull.sh" "$@" ;;
    *)        die "cert 子指令：info | pull | install | selfsign | reload" ;;
  esac
}

cmd_cert_menu() {
  local c
  c=$(printf '%s\n' \
      "info      憑證資訊、涵蓋哪些網域、到期日" \
      "check     向中央主機查詢是否有新憑證（ssl-pull.sh，只檢查不套用）" \
      "pull      向中央主機拉取最新憑證並套用（ssl-pull.sh --apply）" \
      "install   安裝新憑證（fullchain + privkey，自動驗證配對、備份、套用）" \
      "reload    certs/ 檔案已被換掉（例如 ssl-pull.sh），讓 Traefik 重讀" \
      "selfsign  產生自簽 *.niu.edu.tw（本機開發用）" | pick "憑證") || return 0
  case ${c%% *} in
    check) "$BASE_DIR/ssl-pull.sh" ;;
    pull)  "$BASE_DIR/ssl-pull.sh" --apply ;;
    *)     cmd_cert "${c%% *}" ;;
  esac
}

# ---------------------------------------------------------------------------
# 選單
# ---------------------------------------------------------------------------
menu() {
  local c d
  while true; do
    echo
    c=$(printf '%s\n' \
        "add      新增 / 修改：網域 → 後端（含憑證模式）" \
        "list     列出目前的對應" \
        "test     測試網域（DNS + 憑證 + 分流）" \
        "remove   移除網域" \
        "cert     憑證：資訊 / 安裝 / 重讀 / 自簽" \
        "status   容器與 Traefik 狀態、Dashboard 網址" \
        "up       啟動（docker compose up -d）" \
        "down     停止" \
        "logs     看 log（Ctrl-C 離開）" \
        "init     首次設定：網路、.env、acme.json" \
        "quit     離開" | pick "動作") || return 0
    case ${c%% *} in
      add)    ( cmd_add ) || true ;;
      list)   cmd_list ;;
      test)   d=$( { echo "（全部）"; rows; } | pick "測哪個" | awk '{print $1}') || continue
              if [ "$d" = "（全部）" ]; then ( cmd_test ) || true; else ( cmd_test "$d" ) || true; fi ;;
      remove) ( cmd_remove ) || true ;;
      cert)   ( cmd_cert_menu ) || true ;;
      status) ( cmd_status ) || true ;;
      up)     ( cmd_up ) || true ;;
      down)   confirm "停止 $CONTAINER？（所有網域會斷線）" && compose down || true ;;
      logs)   compose logs -f --tail=100 || true ;;
      init)   ( cmd_init ) || true ;;
      quit)   return 0 ;;
    esac
  done
}

case ${1:-menu} in
  menu)           menu ;;
  init)           cmd_init ;;
  up)             cmd_up ;;
  down)           compose down ;;
  status|ps)      cmd_status ;;
  logs)           compose logs -f --tail=100 ;;
  add)            shift; cmd_add "$@" ;;
  rm|remove|del)  shift; cmd_remove "$@" ;;
  ls|list)        cmd_list ;;
  test)           shift; cmd_test "$@" ;;
  cert)           shift; cmd_cert "$@" ;;
  -h|--help|help) sed -n '2,/^# =====/p' "$0" | sed 's/^# \{0,1\}//' ;;
  *)              die "不認得的指令：$1（./traefik-site.sh help）" ;;
esac
