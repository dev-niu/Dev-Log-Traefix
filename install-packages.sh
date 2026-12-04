#!/usr/bin/env bash
# =============================================================================
# install-packages.sh — 安裝 dev-log-traefik 腳本需要的主機工具（Ubuntu / Debian）
#
#   sudo ./install-packages.sh            # 安裝 / 升級
#   ./install-packages.sh --check         # 只檢查，不安裝
#
# 一般工具（curl、openssl、dig、ss、column…）用 apt 裝，跟著系統的安全更新走。
# apache2-utils 提供 htpasswd：./traefik.sh user 產生對外 Dashboard 帳號的 bcrypt 密碼用。
# fzf 與 jq 改從官方 GitHub release 安裝固定版本到 /usr/local/bin，原因：
#   fzf  腳本用到 accept-or-print-query，需要 ≥ 0.45（Ubuntu 22.04 套件庫只有 0.29）；
#        ≤ 0.74.4 有 CVE-2026-121716 / CVE-2026-121717（2026-10，0.74.5 修正）
#   jq   ≤ 1.8.1 近一年有 20 則安全公告（含 heap overflow，如 CVE-2026-32316、
#        CVE-2026-49839），1.8.2 全部修正；Ubuntu 套件庫是 1.7.x
# 下載檔一律比對下方寫死的 SHA-256（2026-12-04 由官方 release 的 checksum 檔取得），
# 不符就中止，不會安裝。
#
# 升級 fzf / jq：先查新版本的安全公告，再更新下方的版本與 SHA-256。
# Docker 不在這裡安裝（影響太大），只檢查版本；沒有請依官方文件安裝：
#   https://docs.docker.com/engine/install/ubuntu/
# =============================================================================
set -euo pipefail

FZF_VERSION=0.75.0
FZF_MIN=0.75.0                 # 低於這版就重裝（功能需要 0.45，安全需要 0.74.5）
declare -A FZF_SHA256=(
  [amd64]=0d6640f83582d991cf429754baad64b07e3a4e439a6019670f4b91da1314141c
  [arm64]=bd0717badb6a5620387e014bb94209aac4d9eab6ab77b5348eabb0833aeb4d59
)
JQ_VERSION=1.8.2
JQ_MIN=1.8.2
declare -A JQ_SHA256=(
  [amd64]=b1c22172dd303f3be49e935aa56aa48a8b7a46e0bc838b4997d3bb451495870f
  [arm64]=8b85c817833814ddca00a144c33705546355afccf0cf39b188f3cdb48b852309
)
PREFIX=/usr/local/bin

if [ -t 1 ]; then R=$'\e[31m' G=$'\e[32m' Y=$'\e[33m' B=$'\e[1m' N=$'\e[0m'; else R= G= Y= B= N=; fi
ok()   { echo "  ${G}✔${N} $*"; }
warn() { echo "  ${Y}!${N} $*"; }
bad()  { echo "  ${R}✘${N} $*"; }
step() { echo "${B}[$1]${N} $2"; }
die()  { echo "${R}[錯誤]${N} $*" >&2; exit 1; }

CHECK_ONLY=false
[ "${1:-}" = --check ] && CHECK_ONLY=true

ver_ge() { [ "$(printf '%s\n%s\n' "$2" "$1" | sort -V | head -1)" = "$2" ]; }   # ver_ge <a> <b>：a ≥ b
fzf_ver() { command -v fzf >/dev/null 2>&1 && fzf --version 2>/dev/null | awk '{print $1}' || true; }
jq_ver()  { command -v jq  >/dev/null 2>&1 && jq --version 2>/dev/null | sed 's/^jq-//' || true; }

# ---------------------------------------------------------------------------
case "$(uname -s)" in
  Darwin)
    # 開發機：Homebrew 通常是最新版，直接用
    command -v brew >/dev/null || die "macOS 請先安裝 Homebrew"
    $CHECK_ONLY || brew install fzf jq
    echo "fzf $(fzf_ver)  jq $(jq_ver)"
    ver_ge "$(fzf_ver)" "$FZF_MIN" || warn "fzf 低於 $FZF_MIN：brew upgrade fzf"
    ver_ge "$(jq_ver)"  "$JQ_MIN"  || warn "jq 低於 $JQ_MIN：brew upgrade jq"
    exit 0 ;;
  Linux) ;;
  *) die "不支援的系統：$(uname -s)" ;;
esac

command -v apt-get >/dev/null || die "目前只支援 Ubuntu / Debian（apt）"
if ! $CHECK_ONLY && [ "$(id -u)" -ne 0 ]; then die "請用 sudo 執行（或加 --check 只檢查）"; fi

case "$(uname -m)" in
  x86_64|amd64)  ARCH=amd64 ;;
  aarch64|arm64) ARCH=arm64 ;;
  *) die "不支援的 CPU 架構：$(uname -m)" ;;
esac
. /etc/os-release
echo "${B}$PRETTY_NAME（$ARCH）${N}"
echo

# ---------------------------------------------------------------------------
step 1/4 "系統套件（apt）"
# column 在 Ubuntu 22.04+ / Debian 12+ 屬 bsdextrautils，較舊的系統在 bsdmainutils
COLUMN_PKG=bsdextrautils
apt-cache show bsdextrautils >/dev/null 2>&1 || COLUMN_PKG=bsdmainutils
APT_PKGS=(ca-certificates curl openssl git dnsutils iproute2 coreutils tar apache2-utils "$COLUMN_PKG")
if $CHECK_ONLY; then
  for p in "${APT_PKGS[@]}"; do
    if dpkg -s "$p" >/dev/null 2>&1; then ok "$p"; else bad "$p 未安裝"; fi
  done
else
  apt-get update -qq
  # 已安裝的也一併升到套件庫最新（含安全修補）
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "${APT_PKGS[@]}" >/dev/null
  ok "${APT_PKGS[*]}"
fi

# ---------------------------------------------------------------------------
install_from_github() {   # install_from_github <名稱> <url> <sha256> <解壓方式 tar|bin>
  local name=$1 url=$2 sha=$3 kind=$4 tmp
  tmp=$(mktemp -d); trap 'rm -rf "$tmp"' RETURN
  curl -fsSL --proto '=https' --tlsv1.2 -m 120 -o "$tmp/dl" "$url" || die "下載失敗：$url"
  echo "$sha  $tmp/dl" | sha256sum -c --quiet - >/dev/null 2>&1 \
    || die "$name SHA-256 不符，已中止（檔案可能被竄改或版本號錯誤）：$url"
  ok "SHA-256 驗證通過"
  if [ "$kind" = tar ]; then
    tar -xzf "$tmp/dl" -C "$tmp" "$name"
    install -m 755 "$tmp/$name" "$PREFIX/$name"
  else
    install -m 755 "$tmp/dl" "$PREFIX/$name"
  fi
  hash -r
}

step 2/4 "fzf（需要 ≥ $FZF_MIN）"
cur=$(fzf_ver)
if [ -n "$cur" ] && ver_ge "$cur" "$FZF_MIN"; then
  ok "fzf $cur（$(command -v fzf)）"
elif $CHECK_ONLY; then
  bad "fzf ${cur:-未安裝}：需要 ≥ $FZF_MIN"
else
  [ -n "$cur" ] && warn "目前 fzf $cur（$(command -v fzf)）太舊，安裝 $FZF_VERSION 到 $PREFIX"
  install_from_github fzf \
    "https://github.com/junegunn/fzf/releases/download/v$FZF_VERSION/fzf-$FZF_VERSION-linux_$ARCH.tar.gz" \
    "${FZF_SHA256[$ARCH]}" tar
  ok "fzf $("$PREFIX/fzf" --version | awk '{print $1}') → $PREFIX/fzf"
fi

step 3/4 "jq（需要 ≥ $JQ_MIN）"
cur=$(jq_ver)
if [ -n "$cur" ] && ver_ge "$cur" "$JQ_MIN"; then
  ok "jq $cur（$(command -v jq)）"
elif $CHECK_ONLY; then
  bad "jq ${cur:-未安裝}：需要 ≥ $JQ_MIN"
else
  [ -n "$cur" ] && warn "目前 jq $cur（$(command -v jq)）有已知漏洞，安裝 $JQ_VERSION 到 $PREFIX"
  install_from_github jq \
    "https://github.com/jqlang/jq/releases/download/jq-$JQ_VERSION/jq-linux-$ARCH" \
    "${JQ_SHA256[$ARCH]}" bin
  ok "jq $("$PREFIX/jq" --version | sed 's/^jq-//') → $PREFIX/jq"
fi

# /usr/local/bin 必須排在 /usr/bin 前面，否則仍會用到 apt 的舊版
for t in fzf jq; do
  if [ -x "$PREFIX/$t" ] && [ "$(command -v $t)" != "$PREFIX/$t" ]; then
    warn "PATH 中的 $t 是 $(command -v $t)，不是 $PREFIX/$t：請確認 PATH 裡 $PREFIX 在 /usr/bin 前面"
  fi
done

# ---------------------------------------------------------------------------
step 4/4 "Docker（只檢查，不安裝）"
if command -v docker >/dev/null 2>&1; then
  ok "docker $(docker version --format '{{.Server.Version}}' 2>/dev/null || echo '?（daemon 沒在跑或沒有權限）')"
  if docker compose version >/dev/null 2>&1; then ok "$(docker compose version)"
  else bad "沒有 docker compose v2 外掛：apt install docker-compose-plugin（Docker 官方套件庫）"; fi
else
  bad "沒有 docker，請依官方文件安裝：https://docs.docker.com/engine/install/ubuntu/"
fi

echo
if $CHECK_ONLY; then echo "（只檢查模式，未變更任何東西）"
else echo "${B}完成。${N}下一步：./traefik-site.sh init"; fi
