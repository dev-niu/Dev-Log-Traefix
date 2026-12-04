#!/usr/bin/env bash
# =============================================================================
# test-endpoints.sh — 一次測試五個服務的兩個入口：IP 直連（http://IP:port）與網域（https://domain）
#
#   ./scripts/test-endpoints.sh                 # 只測連線與狀態碼（不需要帳密）
#   ./scripts/test-endpoints.sh --auth          # 逐一詢問帳密（不顯示、不存檔），再驗證：
#                                               #   ① 帶帳密是否 200  ② 兩個入口是不是同一個後端
#   ./scripts/test-endpoints.sh --local         # 只能在伺服器上用：網域入口改連本機的 Traefik（繞過前面的 WAF）
#   ./scripts/test-endpoints.sh loki-net prom-net   # 只測指定的服務（可和其他參數混用）
#   ./scripts/test-endpoints.sh --pick          # 用 fzf 勾選要測哪些（Tab 多選）
#   ./scripts/test-endpoints.sh --via=127.0.0.1:8443   # 網域入口改連指定位址（從你的電腦經 SSH 通道測 Traefik）：
#       先另開視窗：ssh -L 8443:127.0.0.1:443 root@203.145.203.92
#   服務名稱：loki-net  loki-net-udp-sflow  loki-sys  prom-net  prom-sys
#
# 在哪裡跑：
#   你的電腦   → 看到的是「用戶端實際的路徑」（經過校園網路 / WAF）
#   伺服器上   → 加 --local，確認主機這邊（Traefik → nginx → 後端）是通的
#   兩邊結果不同 = 問題在主機前面的網路設備，不在主機
#
# 帳密也可用環境變數給（適合重複跑）：AUTH_LOKI_NET='user:pass' AUTH_PROM_NET='user:pass' …
# 帳密經 curl -K -（stdin）傳入，不會出現在 ps 的指令列。
# =============================================================================
set -uo pipefail

HOST_IP="${HOST_IP:-203.145.203.92}"
TIMEOUT="${TIMEOUT:-6}"

# 名稱  IP-port  網域  健康檢查路徑
SERVICES=(
  "loki-net           3101  loki-net.niu.edu.tw            /ready"
  "loki-net-udp-sflow 3102  loki-net-udp-sflow.niu.edu.tw  /ready"
  "loki-sys           3112  loki-sys.niu.edu.tw            /ready"
  "prom-net           9090  prom-net.niu.edu.tw            /-/ready"
  "prom-sys           9091  prom-sys.niu.edu.tw            /-/ready"
)

if [ -t 1 ]; then R=$'\e[31m' G=$'\e[32m' Y=$'\e[33m' B=$'\e[1m' D=$'\e[2m' N=$'\e[0m'; else R= G= Y= B= D= N=; fi

AUTH=false LOCAL=false PICK=false VIA="" ONLY=()
for a in "$@"; do
  case $a in
    --auth)  AUTH=true ;;
    --local) LOCAL=true ;;
    --pick)  PICK=true ;;
    --via=*) VIA=${a#--via=} ;;
    -h|--help) sed -n '2,/^# =====/p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    -*) echo "不認得的參數：$a" >&2; exit 2 ;;
    *) ONLY+=("$a") ;;
  esac
done

# curl：帳密走 stdin 設定檔，不放在指令列
req() {   # req <cred 或空> <curl 參數…>  → 印出 http_code（000 = 連不上）
  local cred=$1; shift
  if [ -n "$cred" ]; then
    printf 'user = "%s"\n' "$cred" | curl -K - -s -m "$TIMEOUT" --connect-timeout "$TIMEOUT" "$@" 2>/dev/null
  else
    curl -s -m "$TIMEOUT" --connect-timeout "$TIMEOUT" "$@" 2>/dev/null
  fi
}

# 判斷同一個後端，依序嘗試（後端 nginx 不一定開放 /metrics）：
#   1. /metrics 的 process_start_time_seconds   —— 每個程序都不同（強）
#   2. Prometheus /api/v1/status/runtimeinfo 的 startTime —— 每個程序都不同（強）
#   3. Loki /loki/api/v1/status/buildinfo 的版本與 revision —— 只能分辨不同版本（弱）
# 印出「種類|值」
fingerprint() {   # fingerprint <cred> <url> [curl 參數…]
  local cred=$1 url=$2 v; shift 2
  # 啟動時間 + 服務種類與版本：同一次開機一起啟動的容器，啟動時間可能剛好同一秒
  v=$(req "$cred" "$@" "$url/metrics" | awk '
        /^process_start_time_seconds /{ t=sprintf("%.0f", $2) }
        /^(loki|prometheus)_build_info\{/{ split($0,a,"{"); k=a[1]; sub(/_build_info/,"",k)
          if (match($0,/[{,]version="[^"]*"/)) k=k" "substr($0,RSTART+10,RLENGTH-11) }   # 不要抓到 goversion
        END{ if (t!="") print t (k!="" ? " " k : "") }')
  [ -n "$v" ] && { echo "start|$v"; return; }
  v=$(req "$cred" "$@" "$url/api/v1/status/runtimeinfo" | sed -n 's/.*"startTime":"\([^"]*\)".*/\1/p')
  [ -n "$v" ] && { echo "start|$v"; return; }
  v=$(req "$cred" "$@" "$url/loki/api/v1/status/buildinfo" \
      | sed -n 's/.*"version":"\([^"]*\)".*"revision":"\([^"]*\)".*/\1 (\2)/p')
  [ -n "$v" ] && { echo "version|$v"; return; }
}

show_code() {     # show_code <code> <是否帶帳密>
  local c=$1 authed=$2
  case $c in
    000) echo "${R}連不上${N}" ;;
    200|204) echo "${G}$c${N}" ;;
    401) if $authed; then echo "${R}401 帳密錯誤${N}"; else echo "${G}401${N}${D}（到後端了，等帳密）${N}"; fi ;;
    404) echo "${R}404${N}${D}（Traefik 沒有這個網域）${N}" ;;
    502|503|504) echo "${R}$c${N}${D}（連不到後端）${N}" ;;
    *) echo "${Y}$c${N}" ;;
  esac
}

ALL_NAMES=$(for l in "${SERVICES[@]}"; do echo "${l%% *}"; done)
if $PICK; then
  command -v fzf >/dev/null || { echo "--pick 需要 fzf" >&2; exit 2; }
  mapfile -t ONLY < <(printf '%s\n' "${SERVICES[@]}" | awk '{printf "%-20s IP :%s   https://%s\n", $1, $2, $3}' \
    | fzf -m --prompt="要測哪些> " --height=40% --reverse --header="Tab 勾選多個，Enter 確定（不勾 = 目前反白那個）" \
    | awk '{print $1}')
  [ ${#ONLY[@]} -gt 0 ] || exit 0
fi
for n in "${ONLY[@]}"; do
  echo "$ALL_NAMES" | grep -qx "$n" || { echo "沒有這個服務：$n（可用：$(echo $ALL_NAMES)）" >&2; exit 2; }
done

if $LOCAL && ! docker inspect -f '{{.State.Running}}' dev-log-traefik 2>/dev/null | grep -q true; then
  echo "${R}--local 要在伺服器上執行${N}（這台機器上沒有在跑的 dev-log-traefik，127.0.0.1:443 不是 Traefik）" >&2
  echo "在你的電腦上：" >&2
  echo "  實際路徑（用戶端看到的）：./scripts/test-endpoints.sh --auth" >&2
  echo "  經 SSH 通道測 Traefik：  先另開視窗 ssh -L 8443:127.0.0.1:443 root@$HOST_IP" >&2
  echo "                          再執行 ./scripts/test-endpoints.sh --via=127.0.0.1:8443 --auth" >&2
  exit 2
fi

auth_var() { echo "AUTH_$(echo "$1" | tr 'a-z-' 'A-Z_')"; }   # loki-net → AUTH_LOKI_NET

if [ -n "$VIA" ]; then
  [[ $VIA =~ ^[^:]+:[0-9]+$ ]] || { echo "--via 格式：主機:port，例如 --via=127.0.0.1:8443" >&2; exit 2; }
  if ! curl -sk -o /dev/null -m 3 "https://${VIA}/" 2>/dev/null; then
    echo "${R}連不到 $VIA${N}：SSH 通道開了嗎？另開視窗執行：ssh -L ${VIA##*:}:127.0.0.1:443 root@$HOST_IP" >&2; exit 2
  fi
  MODE="經 $VIA（SSH 通道到伺服器的 Traefik，繞過前面的網路設備）"
elif $LOCAL; then MODE="連本機 127.0.0.1（--local，繞過前面的網路設備）"
else MODE="走實際 DNS（用戶端真正的路徑）"; fi
echo "${B}主機 $HOST_IP${N}　網域入口：$MODE"
echo

FAILS=0
for line in "${SERVICES[@]}"; do
  read -r name port domain health <<<"$line"
  if [ ${#ONLY[@]} -gt 0 ] && [[ ! " ${ONLY[*]} " == *" $name "* ]]; then continue; fi

  ip_url="http://$HOST_IP:$port"
  dom_url="https://$domain"
  dom_args=()
  $LOCAL && dom_args=(--resolve "$domain:443:127.0.0.1")
  if [ -n "$VIA" ]; then
    # 憑證仍以網域驗證（SNI / Host 都是網域），只是 TCP 連到 VIA
    dom_url="https://$domain:${VIA##*:}"
    dom_args=(--resolve "$domain:${VIA##*:}:${VIA%:*}")
  fi

  echo "${B}$name${N}"

  # --- 1. 不帶帳密：連線 + 狀態碼 ---
  ip_code=$(req "" -o /dev/null -w '%{http_code}' "$ip_url$health"); ip_code=${ip_code:-000}
  echo "  IP     $ip_url$health  → $(show_code "$ip_code" false)"
  [[ $ip_code == 401 || $ip_code == 200 ]] || FAILS=$((FAILS+1))

  dom_code=$(req "" -o /dev/null -w '%{http_code}' "${dom_args[@]}" "$dom_url$health"); dom_code=${dom_code:-000}
  tls_note=""
  if [ "$dom_code" = 000 ]; then
    # 再用 -k 試一次：分辨「連不上」與「憑證驗證失敗」
    k_code=$(req "" -k -o /dev/null -w '%{http_code}' "${dom_args[@]}" "$dom_url$health"); k_code=${k_code:-000}
    if [ "$k_code" != 000 ]; then dom_code=$k_code; tls_note="  ${R}憑證驗證失敗${N}"; fi
  fi
  echo "  網域   $dom_url$health  → $(show_code "$dom_code" false)$tls_note"
  if [ "$dom_code" = 000 ] && ! $LOCAL; then
    echo "         ${D}連不上：若在伺服器上加 --local 是通的，代表問題在主機前面的網路設備（WAF / 防火牆）${N}"
  fi
  [[ ( $dom_code == 401 || $dom_code == 200 ) && -z $tls_note ]] || FAILS=$((FAILS+1))

  # --- 2. 帶帳密：200 + 是否同一個後端 ---
  if $AUTH; then
    var=$(auth_var "$name"); cred="${!var:-}"
    if [ -z "$cred" ]; then
      read -r -p "  $name 帳號（${Y}會顯示在畫面上${N}，Enter 略過）: " u </dev/tty || u=""
      if [ -n "$u" ]; then read -r -s -p "  $name 密碼: " p </dev/tty || p=""; echo; cred="$u:$p"; fi
    fi
    if [ -n "$cred" ]; then
      ip_a=$(req "$cred" -o /dev/null -w '%{http_code}' "$ip_url$health"); ip_a=${ip_a:-000}
      dom_a=$(req "$cred" -k -o /dev/null -w '%{http_code}' "${dom_args[@]}" "$dom_url$health"); dom_a=${dom_a:-000}
      echo "  帶帳密  IP → $(show_code "$ip_a" true)　網域 → $(show_code "$dom_a" true)"
      [[ $ip_a == 200 && $dom_a == 200 ]] || FAILS=$((FAILS+1))
      fp_ip=$(fingerprint "$cred" "$ip_url")
      fp_dom=$(fingerprint "$cred" "$dom_url" -k "${dom_args[@]}")
      if [ -z "$fp_ip" ] || [ -z "$fp_dom" ]; then
        echo "  同一後端？${Y}無法判斷${N}${D}（讀不到 /metrics、runtimeinfo、buildinfo：IP=${fp_ip:-無} 網域=${fp_dom:-無}）${N}"
      elif [ "$fp_ip" = "$fp_dom" ]; then
        if [ "${fp_ip%%|*}" = start ]; then
          echo "  同一後端？${G}是${N}${D}（兩邊的程序啟動時間相同：${fp_ip#*|}）${N}"
        else
          echo "  同一後端？${G}大概是${N}${D}（版本相同：${fp_ip#*|}；只能排除「接到不同版本的 Loki」）${N}"
        fi
      else
        echo "  同一後端？${R}否 —— 網域接到別的服務了！${N}${D}（IP=${fp_ip#*|} 網域=${fp_dom#*|}）${N}"; FAILS=$((FAILS+1))
      fi
      unset cred p
    fi
  fi
  echo
done

if [ "$FAILS" -eq 0 ]; then echo "${G}${B}全部通過${N}"; else echo "${R}${B}$FAILS 項未通過${N}"; fi
exit $(( FAILS > 0 ))
