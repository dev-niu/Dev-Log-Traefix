#!/usr/bin/env bash
# =============================================================================
# attach-loki-backends.sh — 把三個 loki nginx 正式接上 siem-edge（一次性）
#
#   sudo ./scripts/attach-loki-backends.sh           # 先檢查，全部通過才問要不要套用
#
# 對 /opt/siem、/opt/siem_services/loki_net、/opt/siem_services/loki_sys 各做：
#   1. 備份 docker-compose.yml 與 config/nginx/nginx.conf（*.bak-<時間>）
#   2. compose：nginx 服務加上 networks [default, siem-edge]（保留 default 才連得到 loki）
#   3. nginx.conf：信任 siem-edge（172.30.0.0/24）送來的 X-Forwarded-For，log 才記得到用戶端 IP
#   4. 驗證：docker compose config + 用「新設定」起一個臨時 nginx 跑 nginx -t
#      （不發佈 port、不影響線上容器）
# 三個都驗證通過才套用：docker compose up -d nginx —— 只重建 nginx，loki 不動。
# 每個 nginx 重建約中斷 1~3 秒（Traefik 期間回 502，用戶端會重送）。
# 任何一個驗證失敗：三個全部還原成備份，不套用。
#
# ROOT=/某目錄 可改到別處測試（預設 /）。
# =============================================================================
set -euo pipefail

ROOT="${ROOT:-}"
EDGE_CIDR="${EDGE_CIDR:-172.30.0.0/24}"
STAMP=$(date +%Y%m%d_%H%M%S)
DIRS=("$ROOT/opt/siem" "$ROOT/opt/siem_services/loki_net" "$ROOT/opt/siem_services/loki_sys")

if [ -t 1 ]; then R=$'\e[31m' G=$'\e[32m' Y=$'\e[33m' B=$'\e[1m' N=$'\e[0m'; else R= G= Y= B= N=; fi
ok()   { echo "  ${G}✔${N} $*"; }
warn() { echo "  ${Y}!${N} $*"; }
bad()  { echo "  ${R}✘${N} $*"; }

docker network inspect siem-edge >/dev/null 2>&1 || { bad "沒有 siem-edge 網路"; exit 1; }

# --- compose：在 nginx 服務加 networks，檔尾加 external 網路 ------------------
patch_compose() {   # patch_compose <檔案>
  local f=$1
  if grep -q 'siem-edge' "$f"; then warn "$(basename "$(dirname "$f")")/docker-compose.yml 已有 siem-edge，略過"; return; fi
  # 不用 awk -v 傳多行字串（BWK awk / mawk 不接受換行），改在 awk 裡逐行印
  awk '
    function net() {
      print "    networks:"
      print "      - default        # 保留：nginx 要經這個網路連到 loki"
      print "      - siem-edge      # dev-log-traefik 經這裡轉進來"
      done = 1
    }
    /^  nginx:[[:space:]]*$/ { in_nginx = 1; print; next }
    in_nginx && /^  [A-Za-z0-9_-]+:[[:space:]]*$/ { if (!done) net(); in_nginx = 0 }
    in_nginx && !done && /^    volumes:/ { net() }
    { print }
    END {
      if (in_nginx && !done) net()
      print ""
      print "networks:"
      print "  siem-edge:"
      print "    external: true      # dev-log-traefik（/opt/Dev-Log-Traefix）從這個網路連進 nginx:80"
    }
  ' "$f" > "$f.new" || { rm -f "$f.new"; bad "compose 修改失敗"; return 1; }
  mv "$f.new" "$f"
  ok "compose：nginx 加上 networks [default, siem-edge]"
}

# --- nginx.conf：信任 siem-edge 的 X-Forwarded-For -----------------------------
patch_nginx() {     # patch_nginx <檔案>
  local f=$1
  if grep -q "$EDGE_CIDR" "$f"; then warn "nginx.conf 已信任 $EDGE_CIDR，略過"; return; fi
  if grep -qE '^[[:space:]]*set_real_ip_from' "$f"; then
    # 已有 real_ip 設定（/opt/siem）：在第一個 set_real_ip_from 後面多加一行
    awk -v c="$EDGE_CIDR" '{ print } !d && /^[[:space:]]*set_real_ip_from/ {
      match($0,/^[[:space:]]*/); printf "%sset_real_ip_from  %s;   # siem-edge：dev-log-traefik\n", substr($0,1,RLENGTH), c; d=1 }' "$f" > "$f.new"
  else
    # 沒有任何 real_ip 設定（loki_net / loki_sys）：在 http { 後面加整組
    awk -v c="$EDGE_CIDR" '{ print } !d && /^[[:space:]]*http[[:space:]]*\{/ {
      print "    # 經 dev-log-traefik（siem-edge）轉進來的請求：從 X-Forwarded-For 還原用戶端 IP"
      print "    # IP 直連（3102 / 3112）不是從這個網段來，不受影響"
      printf "    set_real_ip_from  %s;\n", c
      print "    real_ip_header    X-Forwarded-For;"
      print "    real_ip_recursive on;"
      d=1 }' "$f" > "$f.new"
  fi
  grep -q "$EDGE_CIDR" "$f.new" || { rm -f "$f.new"; bad "nginx.conf 找不到插入位置（沒有 http { 或 set_real_ip_from）"; return 1; }
  cat "$f.new" > "$f"; rm -f "$f.new"    # 用 cat > 保留 inode（單檔掛載）
  ok "nginx.conf：信任 $EDGE_CIDR 的 X-Forwarded-For"
}

restore_all() {
  local d
  for d in "${DIRS[@]}"; do
    [ -f "$d/docker-compose.yml.bak-$STAMP" ] && cp -p "$d/docker-compose.yml.bak-$STAMP" "$d/docker-compose.yml"
    [ -f "$d/config/nginx/nginx.conf.bak-$STAMP" ] && cat "$d/config/nginx/nginx.conf.bak-$STAMP" > "$d/config/nginx/nginx.conf"
  done
  echo "${Y}已全部還原成修改前的檔案，線上容器沒有被動到。${N}"
}

# --- 1. 修改 + 驗證 ---------------------------------------------------------
FAIL=0
for d in "${DIRS[@]}"; do
  echo "${B}$d${N}"
  [ -f "$d/docker-compose.yml" ] && [ -f "$d/config/nginx/nginx.conf" ] || { bad "找不到 compose 或 nginx.conf"; FAIL=1; continue; }
  cp -p "$d/docker-compose.yml" "$d/docker-compose.yml.bak-$STAMP"
  cp -p "$d/config/nginx/nginx.conf" "$d/config/nginx/nginx.conf.bak-$STAMP"
  ok "備份 *.bak-$STAMP"

  patch_compose "$d/docker-compose.yml" || FAIL=1
  patch_nginx "$d/config/nginx/nginx.conf" || FAIL=1

  if out=$(cd "$d" && docker compose config -q </dev/null 2>&1); then ok "docker compose config 通過"
  else bad "compose 格式錯誤："; echo "$out" | sed 's/^/      /'; FAIL=1; continue; fi

  # 用新的 compose + 新的 nginx.conf 起臨時容器跑 nginx -t（不發佈 port、不啟動 loki、不動線上容器）
  if out=$(cd "$d" && docker compose run --rm --no-deps -T nginx nginx -t </dev/null 2>&1); then ok "nginx -t 通過"
  else bad "nginx -t 失敗："; echo "$out" | tail -5 | sed 's/^/      /'; FAIL=1; fi
  echo
done

if [ "$FAIL" -ne 0 ]; then restore_all; exit 1; fi

echo "${B}差異：${N}"
for d in "${DIRS[@]}"; do
  # diff 有差異時回 1，在 pipefail 下會讓腳本結束，所以 || true
  { diff -u "$d/docker-compose.yml.bak-$STAMP" "$d/docker-compose.yml" || true; } | sed -n '3,$p' | sed "s#^#  [$(basename "$d")] #"
  { diff -u "$d/config/nginx/nginx.conf.bak-$STAMP" "$d/config/nginx/nginx.conf" || true; } | sed -n '3,$p' | sed "s#^#  [$(basename "$d")] #"
done
echo

# --- 2. 套用 ------------------------------------------------------------------
if [ "${ASSUME_YES:-0}" = 1 ]; then a=y
else read -r -p "全部驗證通過。要套用嗎？（三個 nginx 依序重建，各中斷約 1~3 秒）[y/N]: " a </dev/tty || a=""; fi
if [[ ! $a =~ ^[Yy]$ ]]; then restore_all; exit 0; fi

for d in "${DIRS[@]}"; do
  echo "${B}套用 $d${N}"
  (cd "$d" && docker compose up -d nginx </dev/null 2>&1 | tail -2 | sed 's/^/  /')
  sleep 2
done

echo; echo "${B}驗證${N}"
for c in loki-nginx loki-nginx-net loki-nginx-sys; do
  nets=$(docker inspect "$c" -f '{{range $k,$v := .NetworkSettings.Networks}}{{$k}} {{end}}' 2>/dev/null || echo "（容器不存在）")
  if echo "$nets" | grep -q siem-edge; then ok "$c：$nets"; else bad "$c：$nets（沒有 siem-edge）"; fi
done
echo "備份檔留在各目錄的 *.bak-$STAMP；確認穩定後可刪除。"
