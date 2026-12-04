#!/usr/bin/env bash
# =============================================================================
# ssl-pull.sh — 向中央主機拉取最新 TWCA *.niu.edu.tw 憑證，套用到 dev-log-traefik
# （原作：dev-mon-nginx-proxy/ssl-pull.sh；本版把 nginx -t / reload 換成 Traefik 的做法）
#
#   ./ssl-pull.sh             # 只檢查：中央是否有比本機新的憑證，不改任何檔
#   ./ssl-pull.sh --apply     # 有新憑證就套用
#   ./traefik-site.sh cert pull [--apply]    # 同上，也在 fzf 選單「cert」裡
#
# 流程：
#   [1/6] ssh 向中央主機拉 order.json（certificatePem + chainPem + privateKeyPem）
#   [2/6] 與本機 certs/fullchain.pem 比對序號，相同就結束
#   [3/6] 驗證新憑證：私鑰配對、未過期、有中繼鏈、涵蓋 VERIFY_NAMES 每個網域
#         （Traefik 沒有 nginx -t，所以套用前把能驗的都先驗完；任一項不過就不動線上檔案）
#   [4/6] 備份舊檔 → 安裝新檔
#   [5/6] 重寫 dynamic/tls.yml 讓 Traefik 重讀憑證（不重啟、不中斷連線）
#   [6/6] 逐一以 SNI 連本機 443，確認每個網域回應的都是新序號；全部不符就自動還原
#
# 排程（每天 03:17 檢查並套用；用部署目錄的擁有者跑，不需要 root）：
#   17 3 * * * /opt/Dev-Log-Traefix/ssl-pull.sh --apply >/dev/null 2>&1
#
# 可用環境變數或 .env 覆寫：CENTRAL_HOST_SSH、CENTRAL_PULL_KEY、CERTS_DIR、LOG_DIR、
#   KEEP_BACKUPS（保留幾份舊憑證，預設 10）、ORDER_JSON（改讀本機檔，離線 / 測試用）
# =============================================================================
set -euo pipefail

BASE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[ -f "$BASE_DIR/.env" ] && { set -a; . "$BASE_DIR/.env"; set +a; }

CENTRAL_HOST_SSH="${CENTRAL_HOST_SSH:-devai@120.101.0.63}"
CENTRAL_PULL_KEY="${CENTRAL_PULL_KEY:-$HOME/.ssh/twca_pull}"
CERTS_DIR="${CERTS_DIR:-$BASE_DIR/config/traefik/certs}"
CONTAINER="${CONTAINER:-dev-log-traefik}"
VERIFY_ADDR="${VERIFY_ADDR:-127.0.0.1}"
VERIFY_PORT="${VERIFY_PORT:-${HTTPS_PORT:-443}}"
KEEP_BACKUPS="${KEEP_BACKUPS:-10}"
VERIFY_NAMES=(
  "prom-net.niu.edu.tw"
  "prom-sys.niu.edu.tw"
  "loki-net.niu.edu.tw"
  "loki-sys.niu.edu.tw"
  "loki-net-udp-sflow.niu.edu.tw"
)

LOG_DIR="${LOG_DIR:-$HOME/twca-cert-logs}"
mkdir -p "$LOG_DIR"
LOG_FILE="$LOG_DIR/cert-pull_$(date +%Y%m%d_%H%M%S).log"
log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*" | tee -a "$LOG_FILE"; }
fail() { log "[錯誤] $*"; exit 1; }

for c in jq openssl; do command -v "$c" >/dev/null || fail "缺少 $c"; done
pubkey_hash() { openssl sha256 | awk '{print $NF}'; }   # 取代 sha256sum（macOS 沒有）

# 同時只跑一份（cron 與手動撞在一起時）；mkdir 是原子操作，Linux / macOS 都可用
LOCK_DIR="$BASE_DIR/data/.ssl-pull.lock"
mkdir -p "$BASE_DIR/data"
mkdir "$LOCK_DIR" 2>/dev/null || fail "另一個 ssl-pull.sh 正在執行（若確定沒有，刪除 $LOCK_DIR）"

WORK_DIR="$(mktemp -d)"; chmod 700 "$WORK_DIR"
cleanup() {
  shred -u "$WORK_DIR"/* 2>/dev/null || rm -f "$WORK_DIR"/* 2>/dev/null || true
  rm -rf "$WORK_DIR" "$LOCK_DIR"
}
trap cleanup EXIT

APPLY=false
[ "${1:-}" = "--apply" ] && APPLY=true
log "=== 開始（$([ "$APPLY" = true ] && echo 套用模式 || echo 只檢查模式)）→ $CERTS_DIR ==="

# [1/6] 向中央主機拉取最新憑證
if [ -n "${ORDER_JSON:-}" ]; then
  cp "$ORDER_JSON" "$WORK_DIR/order.json"
  log "[1/6] 讀取本機 $ORDER_JSON（未連中央主機）"
else
  # -T：不要求終端機（否則互動執行時會多一行 PTY allocation request failed）
  ssh -T -i "$CENTRAL_PULL_KEY" -o ConnectTimeout=10 -o BatchMode=yes "$CENTRAL_HOST_SSH" \
    > "$WORK_DIR/order.json" || fail "無法連線中央主機 $CENTRAL_HOST_SSH（金鑰 $CENTRAL_PULL_KEY）"
fi
jq -e '.certificatePem and .privateKeyPem' "$WORK_DIR/order.json" >/dev/null 2>&1 \
  || fail "中央回傳的不是預期的 JSON（缺 certificatePem / privateKeyPem）"
jq -r '.certificatePem + (.chainPem // "")' "$WORK_DIR/order.json" > "$WORK_DIR/fullchain.pem"
( umask 077; jq -r '.privateKeyPem' "$WORK_DIR/order.json" > "$WORK_DIR/privkey.pem" )
NEW_SERIAL=$(openssl x509 -in "$WORK_DIR/fullchain.pem" -noout -serial | cut -d= -f2)
log "[1/6] 中央最新憑證序號 $NEW_SERIAL，到期 $(jq -r '.expiresAt // "?"' "$WORK_DIR/order.json")"

# [2/6] 跟本機現有憑證比對序號
CUR_SERIAL=$(openssl x509 -in "$CERTS_DIR/fullchain.pem" -noout -serial 2>/dev/null | cut -d= -f2 || echo none)
log "[2/6] 本機目前序號 $CUR_SERIAL"
if [ "$CUR_SERIAL" = "$NEW_SERIAL" ]; then
  if ! openssl x509 -in "$CERTS_DIR/fullchain.pem" -noout -checkend $((14*86400)) >/dev/null; then
    log "[警告] 已是最新，但 14 天內到期，中央主機可能還沒續約：$(openssl x509 -in "$CERTS_DIR/fullchain.pem" -noout -enddate | cut -d= -f2)"
  fi
  log "[完成] 已是最新，不需更新"; exit 0
fi

# [3/6] 驗證新憑證（只檢查模式也做，提早發現中央給了有問題的憑證）
[ "$(openssl x509 -in "$WORK_DIR/fullchain.pem" -noout -pubkey | pubkey_hash)" = \
  "$(openssl pkey -in "$WORK_DIR/privkey.pem" -pubout | pubkey_hash)" ] || fail "新憑證與私鑰不配對，中止"
openssl x509 -in "$WORK_DIR/fullchain.pem" -noout -checkend 0 >/dev/null || fail "新憑證已過期，中止"
[ "$(grep -c 'BEGIN CERTIFICATE' "$WORK_DIR/fullchain.pem")" -ge 2 ] \
  || log "[警告] 新憑證沒有中繼鏈（chainPem 為空），部分用戶端會驗證失敗"
for DOMAIN in "${VERIFY_NAMES[@]}"; do
  openssl x509 -in "$WORK_DIR/fullchain.pem" -noout -checkhost "$DOMAIN" 2>/dev/null | grep -q 'does match' \
    || fail "新憑證不涵蓋 $DOMAIN，中止"
done
log "[3/6] 驗證通過：私鑰配對、未過期、涵蓋全部 ${#VERIFY_NAMES[@]} 個網域"

if [ "$APPLY" != true ]; then
  log "[完成] 需要更新；目前是只檢查模式，未套用（加 --apply 正式套用）"; exit 0
fi

# [4/6] 備份現有檔案 → 套用新檔
mkdir -p "$CERTS_DIR"
STAMP=$(date +%Y%m%d_%H%M%S)
HAVE_BACKUP=false
if [ -f "$CERTS_DIR/fullchain.pem" ] && [ -f "$CERTS_DIR/privkey.pem" ]; then
  cp -p "$CERTS_DIR/fullchain.pem" "$CERTS_DIR/fullchain.pem.$STAMP"
  cp -p "$CERTS_DIR/privkey.pem"   "$CERTS_DIR/privkey.pem.$STAMP"
  HAVE_BACKUP=true
fi
install -m 644 "$WORK_DIR/fullchain.pem" "$CERTS_DIR/fullchain.pem"
install -m 600 "$WORK_DIR/privkey.pem"   "$CERTS_DIR/privkey.pem"
log "[4/6] 已安裝新憑證$([ "$HAVE_BACKUP" = true ] && echo "（舊檔備份為 *.$STAMP）")"

# 只保留最近 KEEP_BACKUPS 份備份
for f in fullchain privkey; do
  # 第一次安裝時沒有任何備份：ls 找不到檔會回非 0，在 pipefail 下會讓整支腳本靜默結束，所以要 || true
  { ls -1t "$CERTS_DIR/$f.pem."* 2>/dev/null || true; } | tail -n +$((KEEP_BACKUPS + 1)) | while read -r old; do rm -f "$old"; done
done

# [5/6] 讓 Traefik 重讀（重寫 dynamic/tls.yml → file provider 偵測變更 → 重新載入憑證內容）
"$BASE_DIR/traefik-site.sh" cert touch
RUNNING=false
docker inspect -f '{{.State.Running}}' "$CONTAINER" 2>/dev/null | grep -q true && RUNNING=true
if [ "$RUNNING" != true ]; then
  log "[5/6] $CONTAINER 沒在跑：新憑證已就位，下次啟動生效（./traefik.sh start）"
  log "=== 更新完成（未驗證 443）==="; exit 0
fi
log "[5/6] 已通知 Traefik 重讀憑證"

# [6/6] 逐一驗證所有網域：實際對 443 連線，確認每個 SNI 回應的序號皆正確
served() {
  echo | openssl s_client -connect "$VERIFY_ADDR:$VERIFY_PORT" -servername "$1" 2>/dev/null \
    | openssl x509 -noout -serial 2>/dev/null | cut -d= -f2 || true
}
OK_COUNT=0
for i in 1 2 3 4 5; do   # Traefik 重載通常 1~2 秒，最多等 10 秒
  sleep 2
  [ "$(served "${VERIFY_NAMES[0]}")" = "$NEW_SERIAL" ] && break
done
for DOMAIN in "${VERIFY_NAMES[@]}"; do
  GOT=$(served "$DOMAIN")
  if [ "$GOT" = "$NEW_SERIAL" ]; then
    log "[6/6] $VERIFY_PORT 驗證 OK：$DOMAIN（序號相符）"; OK_COUNT=$((OK_COUNT + 1))
  else
    log "[6/6] 注意：$DOMAIN $VERIFY_PORT 回應序號為「${GOT:-連線失敗}」，請人工確認"
  fi
done

if [ "$OK_COUNT" -eq 0 ] && [ "$HAVE_BACKUP" = true ]; then
  # 一個都不對 = Traefik 沒吃到新檔，還原舊憑證，避免檔案與線上不一致
  cp -p "$CERTS_DIR/fullchain.pem.$STAMP" "$CERTS_DIR/fullchain.pem"
  cp -p "$CERTS_DIR/privkey.pem.$STAMP"   "$CERTS_DIR/privkey.pem"
  "$BASE_DIR/traefik-site.sh" cert touch
  fail "所有網域都沒拿到新憑證，已還原舊檔（docker logs $CONTAINER 查原因）"
fi
[ "$OK_COUNT" -eq "${#VERIFY_NAMES[@]}" ] || exit 1

log ""
log "=== 更新完成 ==="
