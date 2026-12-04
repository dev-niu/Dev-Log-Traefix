# dev-log-traefik

![Traefik](https://img.shields.io/badge/Traefik-v3.8.0-24A1C1?logo=traefikproxy&logoColor=white)
![Docker](https://img.shields.io/badge/Docker-Compose-2496ED?logo=docker&logoColor=white)
![TLS](https://img.shields.io/badge/TLS-%E2%89%A5%201.2-success)
![Cert](https://img.shields.io/badge/Cert-TWCA%20*.niu.edu.tw-orange)

共用前置 proxy（Traefik 版）。主機的 443 由這個容器獨佔，依 Host / SNI 把流量分給 `siem-edge` 網路上各服務的後端。

```mermaid
flowchart LR
    C["👤 用戶端<br/>DNS → 203.145.203.92"] -->|HTTPS| W["🛡️ WAF"]
    W -->|":443"| T

    subgraph HOST["🖥️ 主機 /opt/Dev-Log-Traefix"]
        T["🚦 dev-log-traefik<br/>依 Host / SNI 分流"]
        subgraph EDGE["Docker 網路 siem-edge (172.30.0.0/24)"]
            L1["loki-nginx:80"]
            L2["loki-nginx-net:80"]
            L3["loki-nginx-sys:80"]
            P1["prometheus:9090"]
            P2["prometheus_sys:9090"]
        end
        T -->|loki-net.niu.edu.tw| L1
        T -->|loki-net-udp-sflow.niu.edu.tw| L2
        T -->|loki-sys.niu.edu.tw| L3
        T -->|prom-net.niu.edu.tw| P1
        T -->|prom-sys.niu.edu.tw| P2
    end

    classDef proxy fill:#24A1C1,color:#fff,stroke:#1b7f99
    classDef loki fill:#F2CC0C,color:#000,stroke:#b39500
    classDef prom fill:#E6522C,color:#fff,stroke:#a83a1f
    class T proxy
    class L1,L2,L3 loki
    class P1,P2 prom
```

| 網域 | 後端（siem-edge） | 健康檢查 |
|---|---|---|
| `loki-net.niu.edu.tw` | `loki-nginx:80` | `/ready` |
| `loki-net-udp-sflow.niu.edu.tw` | `loki-nginx-net:80` | `/ready` |
| `loki-sys.niu.edu.tw` | `loki-nginx-sys:80` | `/ready` |
| `prom-net.niu.edu.tw` | `prometheus:9090` | `/-/ready` |
| `prom-sys.niu.edu.tw` | `prometheus_sys:9090` | `/-/ready` |

部署位置：`/opt/Dev-Log-Traefix`。架構圖請看 [architecture.html](architecture.html)。

## 設計重點

```mermaid
flowchart TB
    subgraph PORTS["對外 port"]
        P80[":80 web<br/>一律轉 HTTPS"]
        P443[":443 websecure<br/>服務流量"]
        P18090[":18090 dashboard<br/>對外 Dashboard"]
        P8090["127.0.0.1:8090<br/>API / ping / 本機 Dashboard"]
    end
    subgraph FILES["設定來源（唯讀掛載）"]
        DYN["📂 config/traefik/dynamic/<br/>改檔即生效"]
        CERTS["🔐 config/traefik/certs/"]
        ACME["📄 data/acme.json"]
    end
    T["🚦 Traefik"]
    PORTS --> T
    DYN -.file provider 監看.-> T
    CERTS -.-> T
    ACME -.-> T
    X["🚫 docker.sock<br/>不掛載"] -. 不連接 .- T
```

- **不掛 `docker.sock`**：路由只由 `config/traefik/dynamic/` 的檔案決定。proxy 被打穿也拿不到主機的 Docker 權限。
- **改檔即生效**：Traefik 監看 `dynamic/`，新增網域或換憑證都不需要重啟、不會中斷連線。
- **版本固定**：Traefik 版本固定到 patch 版（`.env` 的 `TRAEFIK_VERSION`）。映像檔 = 官方映像檔 + `apk upgrade`（見 [Dockerfile](Dockerfile)），每次重建都會套用 Alpine 最新的安全修補。
- **憑證**：預設使用 TWCA `*.niu.edu.tw` 萬用憑證，由 `ssl-pull.sh` 每天向中央主機拉取。個別網域也可以改用 Let's Encrypt。
- **逾時放寬**：Loki push、Prometheus remote write 與長查詢的讀寫逾時都是 300s（Traefik v3 預設 60s 會切斷連線）。

## 目錄結構

```
.
├── docker-compose.yml        靜態設定（全部用 CLI 參數，才能讀 .env）
├── Dockerfile                官方 traefik + apk upgrade
├── .env.example              port、版本、ACME 設定範本
├── traefik.sh                日常操作：啟動 / 停止 / 狀態 / log / 升級 / CVE / Dashboard 帳號
├── traefik-site.sh           網域與憑證：init / add / remove / test / cert
├── ssl-pull.sh               向中央主機拉 TWCA 最新憑證並套用（cron 每天跑）
├── install-packages.sh       安裝主機工具（fzf、jq、htpasswd…）
├── scripts/
│   ├── test-endpoints.sh     測試五個服務的 IP 直連與網域入口
│   └── attach-loki-backends.sh  把三個 loki nginx 接上 siem-edge（一次性）
├── config/traefik/
│   ├── certs/                fullchain.pem + privkey.pem（不進 git）
│   ├── auth/                 Dashboard 帳號 htpasswd（不進 git）
│   └── dynamic/              Traefik file provider 監看的目錄
│       ├── tls.yml           預設憑證與 TLS 最低版本（1.2）
│       ├── dashboard.yml     對外 Dashboard 路由、IP 白名單、速率限制
│       └── site-<domain>.yml 一個網域一個檔，由 traefik-site.sh 產生
└── data/acme.json            Let's Encrypt 憑證（chmod 600，不進 git）
```

## 需求

- Ubuntu / Debian 主機，已安裝 Docker 與 Docker Compose plugin
- 主機工具：`sudo ./install-packages.sh` 會安裝 curl、openssl、dig、htpasswd，並從官方 release 安裝固定版本的 fzf 與 jq（比對 SHA-256）。只想檢查、不安裝：`./install-packages.sh --check`

## 首次部署

```mermaid
flowchart LR
    A["① install-packages.sh<br/>主機工具"] --> B["② traefik-site.sh init<br/>網路 / .env / acme.json"]
    B --> C["③ 編輯 .env"]
    C --> D["④ 放入憑證"]
    D --> E["⑤ traefik.sh user add<br/>Dashboard 帳號"]
    E --> F["⑥ traefik.sh start<br/>檢查 → 啟動 → healthy"]
    F --> G["⑦ traefik-site.sh test ✅"]
```

```bash
cd /opt/Dev-Log-Traefix

sudo ./install-packages.sh          # 1. 安裝主機工具
./traefik-site.sh init              # 2. 建立 siem-edge 網路、.env、acme.json、tls.yml
vi .env                             # 3. 確認 port、ACME_EMAIL 等設定

# 4. 放入憑證（擇一）
./ssl-pull.sh --apply                                            # 從中央主機拉 TWCA 憑證
./traefik-site.sh cert install <fullchain.pem> <privkey.pem>     # 手動安裝
./traefik-site.sh cert selfsign                                  # 本機開發用自簽憑證

./traefik.sh user add <帳號>        # 5. 建立對外 Dashboard 帳號
./traefik.sh start                  # 6. 啟動前檢查 → 啟動 → 等 healthy
./traefik-site.sh test              # 7. 測試所有網域
```

`traefik.sh start` 會先檢查 Docker、網路、`acme.json` 權限、憑證效期，以及 80/443/Dashboard port 有沒有被其他容器佔用（例如 `dev-mon-nginx-proxy`）。檢查沒過就不啟動；確定要強制啟動時用 `FORCE=1 ./traefik.sh start`。

### 與 dev-mon-nginx-proxy 並存測試

同一台主機的 443 只能給一個容器用。並存測試時把 `.env` 的 `HTTPS_PORT` 改成 `8443`，正式切換時先停掉 nginx 版，再改回 `443`。

## 日常操作

兩支腳本不帶參數執行時都會開 fzf 選單，右側會預覽目前狀態。沒有 fzf 時會改用編號選單。

### traefik.sh：容器管理

| 指令 | 說明 |
|---|---|
| `./traefik.sh start` / `stop` / `restart` | 啟動 / 停止 / 重啟（改網域、換憑證都不需要重啟） |
| `./traefik.sh status` | 容器狀態與已載入的路由 |
| `./traefik.sh logs` / `access` / `errors` | 全部 log / 只看 access log / 近 24 小時的錯誤與警告 |
| `./traefik.sh check` | 只跑啟動前檢查 |
| `./traefik.sh update` | 重建映像檔（重新拉官方映像 + `apk upgrade`）並套用 |
| `./traefik.sh cve [--scan] [版本]` | 查 Traefik 官方安全公告；加 `--scan` 會再用 Trivy 掃映像檔 |
| `./traefik.sh user add\|passwd\|del\|list <帳號>` | 管理對外 Dashboard 帳號，改完即時生效 |
| `./traefik.sh dashboard` / `shell` | 開 Dashboard / 進容器 |

### traefik-site.sh：網域與憑證

| 指令 | 說明 |
|---|---|
| `./traefik-site.sh add <domain> <host:port> [健康檢查路徑] [file\|letsencrypt]` | 新增或修改網域 |
| `./traefik-site.sh list` | 列出所有網域 |
| `./traefik-site.sh test [domain]` | 從本機（不經 WAF）測試網域，不指定 domain 就測全部 |
| `./traefik-site.sh remove <domain> [-y]` | 移除網域（舊設定會備份到 `data/`） |
| `./traefik-site.sh cert` | 目前憑證資訊與涵蓋的網域 |
| `./traefik-site.sh cert pull [--apply]` | 等同 `ssl-pull.sh` |
| `./traefik-site.sh cert install <fullchain> <privkey>` | 手動安裝憑證 |
| `./traefik-site.sh cert reload` | 手動替換 `certs/` 檔案後，讓 Traefik 重讀 |

## 新增網域

```bash
./traefik-site.sh add loki-sys.niu.edu.tw loki-nginx-sys:80
./traefik-site.sh add prom-sys.niu.edu.tw prometheus_sys:9090 "" file
```

後端容器必須在 `siem-edge` 網路上。`add` 依序執行以下檢查，任一項失敗就停止，不會動到線上設定：

```mermaid
flowchart TD
    S(["traefik-site.sh add"]) --> V1{"網域格式？"}
    V1 -->|✘| X(["停止，線上設定不變"])
    V1 -->|✔| V2{"憑證涵蓋？<br/>(file 模式)"}
    V2 -->|✘| X
    V2 -->|✔| V3{"後端格式？"}
    V3 -->|✘| X
    V3 -->|✔| V4{"siem-edge 內<br/>連得到後端？"}
    V4 -->|✘| X
    V4 -->|✔| W["寫暫存檔 → mv<br/>site-{domain}.yml"]
    W --> V5{"API：router<br/>enabled？"}
    V5 -->|✘| R["自動還原"] --> X
    V5 -->|✔| OK(["跑 test ✅"])
```

1. 網域格式
2. 憑證是否涵蓋這個網域（`file` 模式）
3. 後端格式（容器名稱或 IP + port）
4. 從 `siem-edge` 網路內實際連線到後端
5. 先寫暫存檔再 `mv` 成 `dynamic/site-<domain>.yml`，Traefik 不會讀到寫一半的檔案
6. 透過 Traefik API 確認 router 狀態為 enabled（失敗會自動還原），再跑 `test`

`site-*.yml` 由腳本產生，手動修改會在下次 `add` 時被覆蓋。要修改請重跑 `add`。

### 憑證模式（每個網域各自選）

| 模式 | 說明 |
|---|---|
| `file`（預設） | TWCA `*.niu.edu.tw` 萬用憑證。前面有 WAF 時用這個。 |
| `letsencrypt` | Traefik 自動申請與續約（HTTP-01），外部要能經 80 port 連到本機。測試期間建議先把 `ACME_CA_SERVER` 設成 staging，以免撞到速率限制。 |

## 憑證更新（ssl-pull.sh）

```bash
./ssl-pull.sh            # 只檢查中央主機有沒有比本機新的憑證，不改任何檔案
./ssl-pull.sh --apply    # 有新憑證就套用
```

```mermaid
sequenceDiagram
    autonumber
    participant Cron as ⏰ cron 03:17
    participant SP as ssl-pull.sh
    participant CH as 中央主機
    participant FS as certs/ + tls.yml
    participant TK as Traefik :443

    Cron->>SP: --apply
    SP->>CH: ssh 取 order.json
    CH-->>SP: cert + chain + key
    SP->>SP: 比對序號（相同就結束）
    SP->>SP: 驗證：私鑰配對 / 效期 / 中繼鏈 / 涵蓋網域
    SP->>FS: 備份舊檔 → 安裝新檔 → 重寫 tls.yml
    FS-->>TK: file provider 偵測變更，重讀憑證
    SP->>TK: 逐一以 SNI 連線檢查序號
    alt 全部不符
        SP->>FS: 自動還原舊憑證
    end
```

套用流程：拉取 `order.json` → 比對序號 → 驗證（私鑰配對、未過期、有中繼鏈、涵蓋所有網域）→ 備份舊檔並安裝 → 重寫 `tls.yml` 讓 Traefik 重讀 → 以 SNI 連本機 443 逐一確認新序號，全部不符就自動還原。

排程（用部署目錄的擁有者執行，不需要 root）：

```cron
17 3 * * * /opt/Dev-Log-Traefix/ssl-pull.sh --apply >/dev/null 2>&1
```

log 寫在 `~/twca-cert-logs/`。可用環境變數或 `.env` 覆寫 `CENTRAL_HOST_SSH`、`CENTRAL_PULL_KEY`、`KEEP_BACKUPS`（預設保留 10 份）等。

## Dashboard

| 入口 | 網址 | 存取方式 |
|---|---|---|
| 本機 | `http://127.0.0.1:8090/dashboard/` | 只綁 127.0.0.1，免密碼。遠端請用 `ssh -L 8090:127.0.0.1:8090 <主機>` |
| 對外 | `https://<主機>:18090/dashboard/` | 來源 IP 白名單 → 速率限制 → 帳號密碼 |

```mermaid
flowchart LR
    U["👤 https://主機:18090/"] --> A{"dashboard-allow<br/>來源 IP 白名單"}
    A -->|不在名單| F1["403"]
    A -->|✔| B{"dashboard-ratelimit<br/>20 req/s, burst 100"}
    B -->|超過| F2["429"]
    B -->|✔| C{"dashboard-auth<br/>帳號密碼 (bcrypt)"}
    C -->|✘| F3["401"]
    C -->|✔| D["dashboard-root<br/>/ → /dashboard/"] --> E["📊 api@internal"]
```

- 來源 IP 白名單在 [config/traefik/dynamic/dashboard.yml](config/traefik/dynamic/dashboard.yml) 的 `dashboard-allow`，存檔即時生效。
- 帳號用 `./traefik.sh user add <帳號>` 建立，密碼以 bcrypt 儲存。沒有任何帳號時，對外 Dashboard 預設拒絕存取。
- 主機防火牆也要開放 18090。

## 升級 Traefik

```bash
./traefik.sh cve v3.8.1      # 1. 先查候選版本有沒有未修補的安全公告
vi .env                      # 2. 修改 TRAEFIK_VERSION
./traefik.sh update          # 3. 重建映像並套用（中斷數秒）
./traefik.sh cve --scan      # 4. 用 Trivy 掃新映像
```

即使版本不變，也建議定期執行 `./traefik.sh update`，套用 Alpine 套件的安全修補。

## 測試與排錯

```bash
./traefik-site.sh test                       # 在主機上測所有網域（連本機，不經 WAF）
./scripts/test-endpoints.sh                  # 測五個服務的 IP 直連與網域入口
./scripts/test-endpoints.sh --local          # 在伺服器上跑：網域入口改連本機 Traefik
./scripts/test-endpoints.sh --auth           # 帶帳密驗證，並確認兩個入口連到同一個後端
./traefik.sh errors                          # 近 24 小時的錯誤 log
```

```mermaid
flowchart LR
    subgraph 你的電腦
        T1["test-endpoints.sh"]
    end
    subgraph 伺服器
        T2["test-endpoints.sh --local"]
        TK["Traefik"] --> NG["nginx / 後端"]
    end
    T1 -->|校園網路 + WAF| TK
    T2 -->|127.0.0.1| TK
```

在自己電腦和伺服器上（`--local`）各跑一次 `test-endpoints.sh`。兩邊結果不同，代表問題出在主機前面的網路設備（WAF、防火牆），不在主機上。

## 已知事項

- **X-Forwarded-For 目前信任所有來源**（`forwardedHeaders.trustedIPs=0.0.0.0/0`），這是 WAF 回源 IP 還沒確定前的暫時設定。在改回只信任 WAF 之前，log 裡的來源 IP 可以被偽造，不要拿 XFF 做 IP 白名單。確認 WAF IP 後，請修改 [docker-compose.yml](docker-compose.yml) 的這一行。
- 不要逐檔掛載 `dynamic/` 或 `certs/` 裡的檔案：逐檔掛載綁定的是 inode，換檔後容器會一直讀到舊檔。請掛整個目錄。
