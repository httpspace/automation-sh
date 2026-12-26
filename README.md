# automation-sh

Shell scripts for issuing and installing wildcard SSL certificates using [acme.sh](https://github.com/acmesh-official/acme.sh) with Cloudflare DNS validation.

## Prerequisites

- Debian/Ubuntu Linux server
- Root or sudo access
- nginx installed
- A Cloudflare account managing your domain's DNS
- A Cloudflare API token with **Zone: DNS: Edit** permission (scoped to your zone)
  - Optionally also **Zone: Zone: Read** if you want webops to auto-discover `zone_id` (see [webops](#webops--多主網域部署框架tui) section)

## Setup

1. Clone this repository onto your server.
2. Copy the example env file and fill in your credentials:

```bash
cp .env.example .env
nano .env
```

`.env` variables:

| Variable    | Required | Description                                      |
|-------------|----------|--------------------------------------------------|
| `ACME_EMAIL`| Yes      | Email for Let's Encrypt account registration     |
| `CF_Token`  | Yes      | Cloudflare API token (DNS Edit permission)       |
| `SSL_DIR`   | No       | Certificate install path (default: `/etc/nginx/ssl`) |
| `DB_USER`   | for backup | MariaDB user used by `backup_databases.sh`     |
| `DB_PASS`   | for backup | MariaDB password (avoid spaces / `# " ' $`)    |
| `DB_HOST`   | No       | MariaDB host (default: `localhost`)              |
| `BACKUP_DIR` | for backup | Where `.sql.gz` dumps are written              |
| `BACKUP_LOG_DIR` | for backup | Log directory                              |
| `BACKUP_MOUNT_POINT` | for backup | Required mount point (script aborts if not mounted) |
| `BACKUP_DBS` | for backup | Backup targets, space-separated. Each item is `db` or `db:table1,table2` |
| `BACKUP_PG_DBS` | No | Optional PostgreSQL targets (same syntax as `BACKUP_DBS`); dumped with `pg_dump` via `postgres` peer auth, files prefixed `pg_`. At least one of `BACKUP_DBS` / `BACKUP_PG_DBS` is required; `DB_USER`/`DB_PASS` are only required when `BACKUP_DBS` is set |
| `WEBOPS_DB_ENGINE` | No | webops DB engine for the optional "create database" step: `mariadb` (default) or `postgresql` (aliases `pgsql`, `postgres`). `wordpress` mode always uses MariaDB |
| `WEBOPS_PG_DB_OWNER` | No | PostgreSQL only: when set, `deploy-site` creates the database with `createdb -O <role>` so the new DB is owned by that role (the role must already exist, otherwise no DB is created; names must match `^[a-z_][a-z0-9_]*$`, max 63). Empty/unset keeps `postgres` as owner. Existing databases are never altered; MariaDB path is unaffected |
| `BACKUP_RETENTION_DAYS` | No | Days to keep old dumps (default: `30`)      |

> **Warning:** Never commit `.env` to version control. It is already gitignored.

## Usage

### Step 1 — Install acme.sh

Run once per server:

```bash
chmod +x install_acme.sh
sudo ./install_acme.sh
```

This installs acme.sh to `/root/.acme.sh`, sets Let's Encrypt as the default CA, stores your Cloudflare token, and configures automatic renewal via cron.

### Step 2 — Issue and install a wildcard certificate

```bash
# Default: ECC (recommended, modern, fastest TLS handshake)
sudo ./install_wildcard_ssl.sh yourdomain.com

# RSA 2048 — required by Azure CDN and some legacy platforms
sudo ./install_wildcard_ssl.sh yourdomain.com --rsa

# Force re-issue — use when switching algorithm or testing renewal
sudo ./install_wildcard_ssl.sh yourdomain.com --rsa --force

# Switch CA — defaults to Let's Encrypt; e.g. use Buypass instead
sudo ./install_wildcard_ssl.sh yourdomain.com --ca buypass
```

This issues a certificate for `yourdomain.com` and `*.yourdomain.com` via Cloudflare DNS challenge, then installs it to `$SSL_DIR` and reloads nginx. The CA is passed explicitly to acme.sh (`--server`), so it never silently inherits a stale ZeroSSL default from `account.conf` (a common source of the `retryafter=86400` failure).

**Flags:**

| Flag | Default | Description |
|------|---------|-------------|
| `--ecc` | ✓ | EC P-256 (private key: `-----BEGIN EC PRIVATE KEY-----`) |
| `--rsa` |   | RSA 2048 (private key: `-----BEGIN RSA PRIVATE KEY-----`); needed for Azure CDN |
| `--force` |   | Re-issue even if existing cert is still valid |
| `--ca <provider>` | `letsencrypt` | Certificate Authority. EAB-free options: `letsencrypt`, `buypass`, `letsencrypt_test` (staging) |

**Output files:**

| File | Description |
|------|-------------|
| `$SSL_DIR/yourdomain.com.crt` | Full-chain certificate |
| `$SSL_DIR/yourdomain.com.key` | Private key |

### Step 3 — Configure nginx

Reference the installed certificate in your nginx server block:

```nginx
ssl_certificate     /etc/nginx/ssl/yourdomain.com.crt;
ssl_certificate_key /etc/nginx/ssl/yourdomain.com.key;
```

### backup_databases.sh — Scheduled MariaDB backups

```bash
chmod +x backup_databases.sh
sudo ./backup_databases.sh
```

Backs up the targets listed in `BACKUP_DBS` using `mariadb-dump --single-transaction` (no table locks), gzips them to `BACKUP_DIR`, writes a log to `BACKUP_LOG_DIR`, and prunes dumps older than `BACKUP_RETENTION_DAYS`.

#### `BACKUP_DBS` syntax

Each space-separated entry can be a whole database **or** a subset of tables:

| Entry                          | Effect                                            | Output filename                              |
|--------------------------------|---------------------------------------------------|----------------------------------------------|
| `voxy`                         | Dump the whole `voxy` database                    | `voxy_YYYYMMDD_HHMM.sql.gz`                  |
| `voxy:users`                   | Dump only the `users` table from `voxy`           | `voxy_users_YYYYMMDD_HHMM.sql.gz`            |
| `voxy:users,lessons,orders`    | Dump these three tables from `voxy` (one file)    | `voxy_users-lessons-orders_YYYYMMDD_HHMM.sql.gz` |

You can mix entries and even repeat the same DB to split tables into separate files:

```bash
# Whole DB + selected tables from another DB
BACKUP_DBS="voxy global_voxy:users,sessions"

# Same DB, two separate dump files (e.g. hot tables vs reference tables)
BACKUP_DBS="voxy:orders,payments voxy:countries,currencies"
```

Notes:
- Table names use commas (no spaces). Spaces only separate top-level entries.
- A failed dump (missing table, wrong credentials, etc.) is moved to `*.sql.gz.bad` and the loop continues with the next entry.
- Per-table dumps still use `--single-transaction`, so InnoDB tables are consistent within each entry but not across entries.

#### Optional PostgreSQL (`BACKUP_PG_DBS`)

Same entry syntax as `BACKUP_DBS` (`db` or `db:t1,t2`; table names are passed verbatim to `pg_dump -t`, so use `schema.table` for non-public schemas). Dumps run as `runuser -u postgres -- pg_dump --no-owner` (peer authentication, no password file) and are written as `pg_<db>_..._TS.sql.gz`, sharing the same `.bad` handling and retention cleanup. A failing `pg_dump` is often a client older than the server.

#### Safety features

- Aborts if `BACKUP_MOUNT_POINT` is not mounted (protects the system disk).
- Lock file at `/tmp/backup_databases.lock` prevents concurrent runs.
- Credentials passed to `mariadb-dump` via a `chmod 600` temp file (not visible in `ps`).
- Runs at lowest CPU/IO priority (`nice -n19`, `ionice -c3`).

Recommended cron entry (daily at 03:30):

```cron
30 3 * * * /path/to/backup_databases.sh >/dev/null 2>&1
```

### webops — 多主網域部署框架（TUI）

`webops/` 是給開發者直接使用的部署工具集（非維運取向）：以 whiptail TUI 操作 Cloudflare DNS、Nginx vhost、Laravel queue/scheduler、站點生命週期。安裝後可在 server 上以 `sudo webops` 進入主選單，或直接用各別 CLI 子命令。

#### 安裝

```bash
chmod +x install_webops.sh
sudo ./install_webops.sh
```

安裝動作：

1. `apt-get install -y whiptail jq curl`
2. 設定 `webops/*.sh` 執行權限
3. 在 `/usr/local/bin/` 建立 symlink（`webops`, `easy`, `advanced`, `cf-dns`, `deploy-site`, `site-mgr`, `laravel-svc`, `nginx-ctl`, `repo-key`）
4. 若 `webops/domains.conf` 不存在，引導加入第一個主網域

#### 主網域註冊表 `webops/domains.conf`

格式（TAB 分隔，gitignore）。`zone_id` 欄位**選填**：

```
# domain          zone_id                 note
example.com                               主站（zone_id 留空 → auto-discover）
client-a.example  <cloudflare_zone_id>    客戶 A（顯式 zone_id）
```

| zone_id 欄位 | 行為 | Token 需求 |
|------|------|-----------|
| 留空 | webops 呼叫 `GET /zones?name=<domain>` 自動取得，快取到 `webops/.zone-cache`（gitignore） | `Zone:DNS:Edit` + **`Zone:Zone:Read`** |
| 填入 | 直接使用顯式值，零 API 探查 | `Zone:DNS:Edit` |

兩種混用 OK：可一筆填一筆空，看你 token 權限。範本 `webops/domains.conf.example` 提供兩種 placeholder。維護方式：執行 `sudo advanced`（或主選單「進階模式」）→「Cloudflare / 網域」→「加主網域」（zone_id 欄位可直接 Enter 跳過）。

#### `.env` 變數

| 變數 | 預設 | 說明 |
|------|------|------|
| `CF_Token` | （重用上方）| 需對 `domains.conf` 內所有 zone 有 `Zone:DNS:Edit`；zone_id 留空時還需 `Zone:Zone:Read` |
| `WEBOPS_BASE_DIR` | `/home/svc-app/public_html` | 站點根目錄 |
| `WEBOPS_USERNAME` | `svc-app` | 站點檔案 owner |
| `WEBOPS_SSL_PATH` | `$SSL_DIR` (`/etc/nginx/ssl`) | SSL 憑證路徑 |
| `WEBOPS_PHP_FPM_SOCK` | （未設） | PHP-FPM socket 完整路徑 |
| `WEBOPS_PHP_VERSION` | （未設，自動取版本號最高者） | PHP 版本（例如 `8.3`），使用 `<socket 目錄>/php<版本>-fpm.sock`；格式錯誤或 socket 不存在時部署中止 |
| `WEBOPS_PHP_SOCK_DIR` | `/run/php` | PHP-FPM socket 目錄，一般不需設 |
| `WEBOPS_SERVER_IP` | 自動偵測（`ipv4.icanhazip.com`） | 本機公網 IP，逗號分隔可多筆；`cf-dns ls` / 進階模式「Cloudflare / 網域 › 刪除子網域」用來只列指向本機的記錄（`--all` 看全部），也是 `cf-dns add` 未指定 IP 時的預設值 |

PHP-FPM socket 優先序（`deploy-site` 的 php / laravel / hybrid / wordpress）：重新部署時沿用既有 conf 的 `fastcgi_pass` > `WEBOPS_PHP_FPM_SOCK` > `WEBOPS_PHP_VERSION` > 自動取版本號最高的 `php<版本>-fpm.sock`。部署摘要會顯示所用 socket 與來源。

#### 使用

主入口：

```bash
sudo webops          # whiptail 主選單（簡易模式：日常操作 + 進階模式入口）
sudo easy            # webops 的別名，等同上一行
```

**簡易模式（主選單）** 只放日常操作：

| 主選單項 | 用途 |
|---------|------|
| 網站一覽 | 看本機所有主+子網域與站點狀態 |
| 加子網域（並部署）| Cloudflare DNS A record（`@` 表示 apex），建立後可直接接部署 |
| 部署新站 | Nginx vhost；子網域留空 = 部署主網域本身 |
| Laravel 服務 | Laravel queue / scheduler / Reverb via supervisor |
| 進階模式 ▸ | 進入前會先確認（含高風險操作） |
| ✕ 離開 webops | 結束 webops（取消鈕「離開」同效） |

**進階模式**（`sudo advanced` 亦可直入）依類別分組，每個子選單最後一項都是「‹ 返回進階模式」，做完動作回到該子選單。
導覽型選單的標題是麵包屑（例如 `webops › 進階模式 › SSL 憑證`），返回項前有分隔線（不可選），取消按鈕文字標明去向：
主選單為「離開」；進階頂層（`‹ 回主選單`）與各子選單、Laravel 服務（`‹ 返回主選單`）、GitHub Deploy Key（`‹ 返回進階模式`）為「返回」。
由 webops 進入時（`WEBOPS_NAV=1`）才顯示「返回」；直接以 CLI 執行 `advanced` / `laravel-svc` / `repo-key` 時改為「✕ 離開」。

| 類別 | 項目 |
|------|------|
| ☁ Cloudflare / 網域 | 加主網域、移除主網域註冊、顯示 domains.conf、加子網域、刪除子網域、列 zone DNS 記錄 |
| 🌐 Nginx / 站點 | 站點管理（檢視 / 刪除）、Test（nginx -t）、Reload、Restart、AI 代理規範（部署 AGENTS.md / CLAUDE.md） |
| 🔒 SSL 憑證 | 簽發 / 更新 wildcard 憑證、重設 acme.sh / 刷新 CF token |
| 🗄 資料庫 | 立刻執行資料庫備份 |
| 🔑 GitHub Deploy Key | 直接進入 `repo-key` TUI |

**AI 代理規範**（進階模式 › Nginx / 站點 › AI 代理規範）：把 `webops/templates/public_html/` 的範本部署成 `$WEBOPS_BASE_DIR`（預設 `/home/svc-app/public_html`）下的 `AGENTS.md` 與 `CLAUDE.md`，owner root、mode 0644（代理以 svc-app 身分只能讀、不能改）。已存在且內容不同時會顯示 diff，確認後才覆蓋，覆蓋前先備份到 base dir 之外的 `<base dir 上一層>/ops-backups/public_html/<檔名>.bak.<YYYYMMDDHHMM>`（還原：把備份 `cp` 回去）；目標是目錄或 symlink 時拒絕處理。範本更新後重跑即可安全覆蓋。

進階模式內的「SSL 憑證 › 簽發 / 更新 wildcard SSL 憑證」可直接為主網域簽發 Let's Encrypt wildcard 憑證（ECC 或 RSA 2048，背後呼叫 `install_wildcard_ssl.sh`）；部署新站時若找不到憑證，互動模式也會詢問是否現場簽發。簽發前會先檢查 `CF_Token` 是否有效、是否已授權該 zone 的 DNS 權限，未授權時只會提醒、不會動手簽。

子命令直呼：

```bash
# CF DNS
sudo cf-dns add <prefix> <main-domain>       # 新增子網域；prefix 留空或 @ 為 apex
sudo cf-dns rm  <fqdn>                       # 刪除
sudo cf-dns ls  <main-domain>                # 列 zone DNS 記錄
sudo cf-dns check <fqdn>                     # 查詢記錄

# 站點部署 / 管理
sudo deploy-site                                  # TUI 互動（主+子網域均可）
sudo deploy-site example.com php                  # 直接部署主網域
sudo deploy-site sub.example.com hybrid 3000      # 直接部署子網域（svc-app）
sudo deploy-site blog.example.com wordpress       # WordPress 站
sudo deploy-site sub.example.com hybrid 3000 foo  # 部署到 /home/foo/public_html/
sudo site-mgr                                     # 站點清單與刪除

# 服務 / 進階
sudo laravel-svc                             # Laravel queue/sched 管理
sudo nginx-ctl reload | restart | test       # Nginx 控制
sudo advanced                                # 進階模式（CLI 直入，分類子選單）
```

支援的部署模式：`php`、`laravel`、`hybrid`（前端 proxy + `/api` Laravel）、`python`（proxy 到後端 port）、`wordpress`（WordPress 專用 nginx 規則，擋 `wp-config.php` 與 uploads 內 PHP 執行）。

#### 多帳號部署（per-deploy 帳號 / base dir 覆寫）

預設部署到 `WEBOPS_USERNAME` 的 `WEBOPS_BASE_DIR`。每次部署可指定其他帳號：

- **TUI**：`sudo deploy-site` 進入後會詢問「用預設帳號嗎？」選否可指定其他系統帳號與 base dir。
- **CLI**：第 4 個位置參數帶帳號名稱，例如 `sudo deploy-site lab.example.com hybrid 3000 foo` 會部署到 `/home/foo/public_html/lab.example.com/` 並 `chown foo:www-data`。

**前提**：目標帳號必須由管理員預先建立並設定權限，否則部署會中止：

```bash
sudo useradd -m -s /bin/bash foo
sudo usermod -aG www-data foo
# base dir 父目錄需存在，可由 deploy-site 自動建立 base dir 本身
```

`laravel-svc` 會自動偵測 `/home/*/public_html/<domain>` 找出 Laravel app 路徑，找不到時會詢問。

#### 站點標籤與保護（`[webops-managed]` / `[webops-protected]` / 無標籤）

`deploy-site`、`site-mgr` 與「網域總覽」依 nginx conf（`/etc/nginx/conf.d/<網域>.conf`）內的標籤行決定能做什麼：

| 標籤 | 顯示 | `deploy-site` 遇到既有 conf | `site-mgr` 刪除 |
|---|---|---|---|
| `# [webops-managed]`（新版）／`# [EasyAI-Managed]`（舊版，顯示 `MANAGED*`） | `MANAGED` | 互動時確認後覆寫；非互動直接覆寫 | 輸入完整網域確認後移到 `deleted_backups/` |
| `# [webops-protected]`（人工維護的正式站） | `PROTECTED` | **一律拒絕**，在簽憑證、建目錄、chown/chmod 之前就中止，不提供強制選項 | **一律拒絕**（可檢視） |
| 無標籤（手動配置） | `MANUAL` | 互動時須輸入完整網域才覆寫；非互動直接中止 | 拒絕 |

- 保護範圍：`example.com.conf` 帶 `# [webops-protected]` 時，除了 `example.com` 本身，該檔 `server_name` 中**完全相同**的名稱（例如 `www.example.com`）也受保護；萬用字元（`*.example.com`、`.example.com`）與 regex 名稱不算，所以 `new.example.com` 仍可部署。同時有 managed 與 protected 標籤時以 protected 為準。
- 站點目錄防護：`<base dir>/<網域>` 若是 symlink，或實際路徑不在 base dir 底下，`deploy-site` 拒絕 chown/chmod 並中止（base dir 本身是 symlink 不受影響）。
- 失敗還原：`deploy-site` 寫入新 conf 後若 `nginx -t` 失敗，會還原舊檔（全新網域則刪除新檔），conf 目錄與 `.bak/` 維持部署前狀態；`nginx -t` 通過後才把舊檔放進 `.bak/<網域>.conf.<時間戳>` 並 reload。`site-mgr` 刪除後 `nginx -t` 失敗會把 conf 從 `deleted_backups/` 搬回原位。
- 「互動」指有 whiptail 且 stdin 是 TTY。
- 路徑覆寫（一般不需設定，測試或非標準安裝用）：`WEBOPS_NGINX_CONF_DIR`（預設 `/etc/nginx/conf.d`）、`WEBOPS_NGINX_LOG_DIR`（預設 `/var/log/nginx`，產生的 conf 的 access/error log 位置）。

#### 向前相容

新版 `site-mgr` 與「網域總覽」同時識別兩種 webops 部署標籤：

- `# [webops-managed]` — 新版部署
- `# [EasyAI-Managed]` — 舊版部署（顯示為 `MANAGED*`，刪除流程相同）

既有站點目錄、supervisor confs 不需重建，新框架直接接管。

#### repo-key.sh — GitHub Deploy Key 管理

管理 GitHub 版控專案的 Deploy Key：統一命名、維護登記清單、手動貼上模式（不需 `GITHUB_PAT`、不動 `.env`）。

命名慣例：

```
金鑰檔    /home/<ssh_user>/.ssh/keys/<alias>_ed25519（.pub 同目錄）
SSH alias Host gh-<alias>（寫入 /home/<ssh_user>/.ssh/config）
```

用法：

```bash
sudo repo-key add https://github.com/example-org/myapp        # 問 alias、ssh_user（預設 WEBOPS_USERNAME）
sudo repo-key list                                             # 列出本機登記（非 GitHub 即時狀態）
sudo repo-key test   myapp                                     # 驗證連線（比對輸出含 successfully authenticated）
sudo repo-key rotate myapp                                     # 換鑰：新鑰測試通過才換掉舊鑰（不開天窗）
sudo repo-key revoke myapp                                     # 撤銷：刪本機鑰/config/登記，並提醒手動到 GitHub 移除
sudo repo-key                                                  # 無參數 + whiptail 可用 → TUI 主選單
```

**手動貼 key 步驟**：`add`（或 `rotate`）跑完後會印出 public key；請自行到 `https://github.com/<owner>/<repo>/settings/keys/new` 貼上、勾選 read-only、儲存。完成後執行 `sudo repo-key test <alias>` 確認連線成功。

`add` / `rotate` 成功後會印出可直接複製貼上的 git 指令：

```bash
# 情境 A：全新 clone 到專案路徑
sudo -u svc-app git clone gh-myapp:example-org/myapp.git <目標路徑>

# 情境 B：既有專案切換 remote（改用此 deploy key）
sudo -u svc-app git -C <專案路徑> remote set-url origin gh-myapp:example-org/myapp.git
```

登記表 `webops/repo-keys.conf`（TAB 分隔，gitignore；`webops/repo-keys.conf.example` 為範本）欄位：`alias  owner/repo  ssh_user  key_path  created`。一般不需手動編輯，`add` / `rotate` / `revoke` 會自動維護。

### install_phpmyadmin.sh — Install phpMyAdmin

```bash
chmod +x install_phpmyadmin.sh
sudo ./install_phpmyadmin.sh
```

This fetches the latest phpMyAdmin release from GitHub, installs it to `/var/www/html/phpmyadmin`, generates a random `blowfish_secret`, and sets correct ownership for `www-data`. No `.env` required.

**After installation**, configure an Nginx server block pointing to `/var/www/html/phpmyadmin` and restrict access by IP.

### install_ssh_hardening.sh — SSH config for Cloudflare Browser Terminal

```bash
chmod +x install_ssh_hardening.sh
sudo ./install_ssh_hardening.sh
```

Drops a managed file at `/etc/ssh/sshd_config.d/10-cloudflare-ssh-keepalive.conf` that:

- 開啟 keep-alive（30s × 10 = 5 分鐘無心跳才斷）— 解掉 Cloudflare Zero Trust Browser Terminal 的 idle disconnect
- 限縮 KexAlgorithms / Ciphers / MACs 為 Cloudflare 與現代 OpenSSH 共通集合 — 解 rekey handshake 失敗
- `RekeyLimit 1G 1h` — 減少 long session rekey 斷線
- `UseDNS no` / `GSSAPIAuthentication no` — 縮短登入時間

**安全性**：
- 純 drop-in，不動主 `/etc/ssh/sshd_config`
- `sshd -t` 失敗自動 rollback（rm conf）
- 套用走 `systemctl reload ssh`，**既有 SSH 連線不會中斷**
- 移除：`sudo rm /etc/ssh/sshd_config.d/10-cloudflare-ssh-keepalive.conf && sudo systemctl reload ssh`

**第一次跑請保留現有 SSH session**，另開一個 terminal 測新登入確認沒鎖門。

---

## Auto-renewal

acme.sh automatically installs a cron job that renews certificates before expiry and reloads nginx. No manual intervention needed.

## Security Notes

- Keep `CF_Token` scoped to **DNS Edit only** on the target zone — do not use a global API key.
- The `.env` file is gitignored. Never add real credentials to `.env.example` or any tracked file.
- Certificate files (`.pem`, `.key`) are also gitignored.
