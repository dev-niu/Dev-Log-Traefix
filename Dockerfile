# dev-log-traefik 映像檔 = 官方 Traefik + Alpine 套件安全更新
#
# 為什麼不直接用官方映像檔：官方映像檔只在 Traefik 發版時重建，兩次發版之間
# Alpine 基底（openssl、busybox、zlib）出的 CVE 要等下一版才會修。
# 這一層 apk upgrade 讓 ./traefik.sh update 每次重建都吃到最新的套件修補。
#
# TRAEFIK_VERSION 由 docker-compose.yml 傳入（來源是 .env），升級 Traefik 只改 .env。
ARG TRAEFIK_VERSION=v3.8.0
FROM traefik:${TRAEFIK_VERSION}
RUN apk upgrade --no-cache
