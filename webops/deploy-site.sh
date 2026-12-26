#!/bin/bash
#
# deploy-site.sh — Nginx vhost 部署工具（多模式 + 多主網域）
#
# 用法:
#   sudo deploy-site                                  # TUI 互動模式
#   sudo deploy-site <fqdn> <mode> [port] [user]      # 直接呼叫
#
# mode: php | laravel | hybrid | python | wordpress
# port: hybrid 預設 3000、python 預設 8000、php/laravel/wordpress 不需
# user: 部署目標帳號；省略則用 .env 的 WEBOPS_USERNAME（預設 svc-app）
#       base dir 推導為 /home/<user>/public_html
#       帳號必須由管理員預先建立並設定權限（useradd + groupadd www-data 等）
#
# 設定來源（.env）:
#   WEBOPS_BASE_DIR     預設站點根目錄（/home/svc-app/public_html）
#   WEBOPS_USERNAME     預設站點檔案 owner（svc-app）
#   WEBOPS_SSL_PATH     SSL 憑證路徑（預設 = $SSL_DIR 或 /etc/nginx/ssl）
#   WEBOPS_PHP_FPM_SOCK PHP-FPM socket 完整路徑
#   WEBOPS_PHP_VERSION  PHP 版本（例如 8.3）
#   WEBOPS_PHP_SOCK_DIR socket 目錄（預設 /run/php）
#     socket 優先序：既有 conf 的 fastcgi_pass > WEBOPS_PHP_FPM_SOCK > WEBOPS_PHP_VERSION > 版本號最高者
#   WEBOPS_DB_ENGINE    建庫引擎 mariadb（預設）| postgresql（wordpress 一律 mariadb）
#   WEBOPS_NGINX_CONF_DIR  nginx 站點 conf 目錄（預設 /etc/nginx/conf.d；測試或非標準安裝用）
#   WEBOPS_NGINX_LOG_DIR   產生的 conf 內 access/error log 目錄（預設 /var/log/nginx）
#
# 既有 conf 標籤（檔內 # [...] 行）:
#   # [webops-protected]                  → 一律拒絕部署（含 server_name 完全相同的其他受保護 conf）
#   # [webops-managed] / # [EasyAI-Managed] → 確認後備份並覆寫（非互動直接覆寫）
#   無標籤                                → 互動需輸入完整網域確認；非互動直接中止
#
set -e
set -o pipefail

LIB_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)/lib"
# shellcheck source=lib/common.sh
source "$LIB_DIR/common.sh"
WEBOPS_TUI_TITLE="webops › 部署新站"
# shellcheck source=lib/tui.sh
source "$LIB_DIR/tui.sh"
# shellcheck source=lib/domains.sh
source "$LIB_DIR/domains.sh"
# shellcheck source=lib/db.sh
source "$LIB_DIR/db.sh"
# shellcheck source=lib/sites.sh
source "$LIB_DIR/sites.sh"

require_root
load_env
apply_webops_defaults

# 路徑（預設值見 lib/sites.sh；.env 在 source 之後才載入，所以這裡再套一次）
CONF_DIR="${WEBOPS_NGINX_CONF_DIR:-$CONF_DIR}"
NGINX_LOG_DIR="${WEBOPS_NGINX_LOG_DIR:-/var/log/nginx}"

# 互動 = 有 whiptail 且 stdin 是 TTY
is_interactive() {
    tui_available && [ -t 0 ]
}

INPUT_DOMAIN="${1:-}"
MODE="${2:-}"
PORT_ARG="${3:-}"
USER_ARG="${4:-}"

# === 1. 取得 FQDN ===
if [ -z "$INPUT_DOMAIN" ]; then
    # 互動模式：選主網域 → 輸入子網域
    if ! tui_available; then
        error "需要 whiptail（apt install whiptail）或改用 sudo deploy-site <fqdn> <mode> [port]"
    fi
    domains_require_conf
    MAIN=$(tui_pick_domain) || exit 0
    SUB=$(tui_input "子網域前綴（例如 lab）；留空 = 部署主網域 $MAIN 本身" "") || exit 0
    if [ -z "$SUB" ] || [ "$SUB" = "@" ]; then
        DOMAIN="$MAIN"
    else
        DOMAIN="$SUB.$MAIN"
    fi
else
    DOMAIN="$INPUT_DOMAIN"
fi

# 驗證 FQDN 字元集
if ! [[ "$DOMAIN" =~ ^[a-zA-Z0-9.-]+$ ]]; then
    fatal "網域格式無效：$DOMAIN"
fi

# === 1.5. 保護檢查（必須早於簽憑證、建目錄、chown/chmod、備份）===
PROTECTING_CONF=$(find_protecting_conf "$DOMAIN")
if [ -n "$PROTECTING_CONF" ]; then
    fatal "$DOMAIN 受保護，拒絕部署。\n\n擋下的設定檔：$PROTECTING_CONF\n（含 # [webops-protected] 標籤，為人工維護的站）\n\n如確定要由 webops 接管，請先人工處理該設定檔。"
fi

# === 1.6. 既有 conf 分類（早於任何 mkdir/chown/chmod）===
CONF_FILE="$CONF_DIR/$DOMAIN.conf"
BAK_DIR="$CONF_DIR/.bak"

if [ -e "$CONF_FILE" ] && [ ! -f "$CONF_FILE" ]; then
    fatal "$CONF_FILE 存在但不是一般檔案，拒絕處理"
fi
if [ -f "$CONF_FILE" ]; then
    if is_managed "$CONF_FILE"; then
        if is_interactive; then
            tui_yesno "$CONF_FILE 已存在。\n要備份後覆蓋嗎？\n（舊檔會移到 $BAK_DIR/）" || { info "已取消"; exit 0; }
        else
            warn "$CONF_FILE 已存在，將自動備份後覆蓋"
        fi
    else
        # 無 webops 標籤（手動配置）：互動需輸入完整網域；非互動直接中止
        if ! is_interactive; then
            fatal "$CONF_FILE 已存在且沒有 webops 標籤（手動配置），非互動模式拒絕覆寫。\n請改用互動模式確認，或先人工處理該檔。"
        fi
        CONFIRM_DOMAIN=$(tui_input "$CONF_FILE 已存在且沒有 webops 標籤（手動配置）。\n覆寫會備份舊檔到 $BAK_DIR/。\n\n確定要覆寫，請輸入完整網域 $DOMAIN" "") || { info "已取消"; exit 0; }
        if [ "$CONFIRM_DOMAIN" != "$DOMAIN" ]; then
            fatal "輸入「$CONFIRM_DOMAIN」與 $DOMAIN 不符，已中止（未變更任何檔案）"
        fi
    fi
fi

# === 2. 推導主網域與 SSL 憑證 ===
ROOT_DOMAIN=""
if domains_resolve_main "$DOMAIN" >/dev/null 2>&1; then
    ROOT_DOMAIN=$(domains_resolve_main "$DOMAIN")
else
    # 退而求其次：取最後兩段
    ROOT_DOMAIN=$(echo "$DOMAIN" | awk -F. '{ print $(NF-1)"."$NF }')
    warn "$DOMAIN 對應的主網域未在 domains.conf 註冊；使用 $ROOT_DOMAIN"
fi

CRT="$WEBOPS_SSL_PATH/$ROOT_DOMAIN.crt"
KEY="$WEBOPS_SSL_PATH/$ROOT_DOMAIN.key"

if [ ! -f "$CRT" ] || [ ! -f "$KEY" ]; then
    # 互動環境（TUI + TTY）可直接在此簽發；取消或失敗則走下面的 fatal
    if is_interactive && tui_yesno "找不到 $ROOT_DOMAIN 的憑證，現在簽發？"; then
        # shellcheck source=lib/ssl.sh
        source "$LIB_DIR/ssl.sh"
        ssl_issue_flow "$ROOT_DOMAIN" || true
    fi
fi

if [ ! -f "$CRT" ] || [ ! -f "$KEY" ]; then
    fatal "找不到 $ROOT_DOMAIN 的 SSL 憑證\n\n預期路徑：\n  $CRT\n  $KEY\n\n請先在 CLI 跑：\n  sudo ./install_wildcard_ssl.sh $ROOT_DOMAIN\n\n（或在 TUI 互動模式、進階模式 › SSL 憑證內簽發；acme.sh DNS challenge 約需 1-3 分鐘）"
fi

# === 3. 取得 Mode ===
if [ -z "$MODE" ]; then
    if tui_available; then
        MODE=$(tui_menu "選擇部署模式" \
            "php"     "純 PHP 站點" \
            "laravel" "Laravel（public/ 為根）" \
            "hybrid"  "前後端分離（前端 proxy + /api Laravel）" \
            "python"  "Python（proxy 到後端 port）" \
            "wordpress" "WordPress（WP 專用 nginx 規則）") || exit 0
    else
        error "未指定 mode；請用 sudo deploy-site <fqdn> <mode> [port]"
    fi
fi

case "$MODE" in
    php|laravel|hybrid|python|wordpress) ;;
    *) fatal "無效 mode: $MODE（必須為 php / laravel / hybrid / python / wordpress 之一）" ;;
esac

# === 4. 取得 Port ===
PORT="-"
if [ "$MODE" = "hybrid" ] || [ "$MODE" = "python" ]; then
    local_default=3000
    [ "$MODE" = "python" ] && local_default=8000
    if [ -z "$PORT_ARG" ]; then
        if tui_available; then
            PORT=$(tui_input "後端應用 Port" "$local_default") || exit 0
        else
            PORT="$local_default"
        fi
    else
        PORT="$PORT_ARG"
    fi
    if ! [[ "$PORT" =~ ^[0-9]+$ ]]; then
        fatal "Port 需為數字：$PORT"
    fi
fi

# === 4.2. 決定 PHP-FPM socket（早於任何 mkdir/chown/寫 conf；python 模式不需要）===
# 重新部署沿用既有 conf 的 socket；讀不到才用 apply_webops_defaults 的結果
PHP_SOCK_LINE=""
if [ "$MODE" != "python" ]; then
    PHP_SOCK=""
    PHP_SOCK_WARN=""
    if [ -f "$CONF_FILE" ]; then
        PHP_SOCK=$(conf_fastcgi_sock "$CONF_FILE")
    fi
    if [ -n "$PHP_SOCK" ]; then
        PHP_SOCK_FROM="沿用既有設定"
        if [ ! -e "$PHP_SOCK" ]; then
            PHP_SOCK_WARN="沿用的 socket 不存在：$PHP_SOCK（請確認該版本 PHP-FPM 是否啟動）"
        fi
    else
        case "$WEBOPS_PHP_SOCK_SOURCE" in
            env)     PHP_SOCK_FROM=".env 指定 socket" ;;
            version) PHP_SOCK_FROM=".env 指定版本 $WEBOPS_PHP_VERSION" ;;
            auto)    PHP_SOCK_FROM="自動：最新版" ;;
            version-invalid)
                fatal "WEBOPS_PHP_VERSION 格式無效：$WEBOPS_PHP_VERSION（應為 主版.次版，例如 8.3）" ;;
            version-missing)
                PHP_AVAILABLE=$(webops_php_versions | sort -V | tr '\n' ' ')
                fatal "找不到 PHP $WEBOPS_PHP_VERSION 的 PHP-FPM socket（WEBOPS_PHP_VERSION）\n\n可用版本：${PHP_AVAILABLE:-（無）}" ;;
            *)
                fatal "找不到 PHP-FPM socket，請在 .env 設定 WEBOPS_PHP_VERSION 或 WEBOPS_PHP_FPM_SOCK" ;;
        esac
        PHP_SOCK="$WEBOPS_PHP_FPM_SOCK"
    fi
    PHP_SOCK_LINE="PHP-FPM：$PHP_SOCK（$PHP_SOCK_FROM）"
    info "$PHP_SOCK_LINE"
    if [ -n "$PHP_SOCK_WARN" ]; then
        warn "$PHP_SOCK_WARN"
        PHP_SOCK_LINE="$PHP_SOCK_LINE
⚠ $PHP_SOCK_WARN"
    fi
fi

# === 4.5. 取得目標帳號與 base dir（per-deploy 覆寫）===
# 預設用 .env 的 WEBOPS_USERNAME / WEBOPS_BASE_DIR；可在 TUI 改、或 CLI 第 4 個位置參數指定 user。
# 若指定非預設 user，base dir 自動推導為 /home/<user>/public_html。
TARGET_USER="$WEBOPS_USERNAME"
TARGET_BASE="$WEBOPS_BASE_DIR"

if [ -n "$USER_ARG" ]; then
    TARGET_USER="$USER_ARG"
    TARGET_BASE="/home/$TARGET_USER/public_html"
elif [ -z "$INPUT_DOMAIN" ]; then
    # TUI 模式：詢問是否用預設，或指定其他帳號
    if ! tui_yesno "部署目標：\n  帳號 = $WEBOPS_USERNAME\n  base = $WEBOPS_BASE_DIR\n\n用此預設？\n（選否可指定其他帳號 / base dir）"; then
        TARGET_USER=$(tui_input "部署目標帳號（系統 user）" "$WEBOPS_USERNAME") || exit 0
        [ -z "$TARGET_USER" ] && fatal "未輸入帳號"
        DEFAULT_BASE="/home/$TARGET_USER/public_html"
        TARGET_BASE=$(tui_input "部署目標 base dir" "$DEFAULT_BASE") || exit 0
        [ -z "$TARGET_BASE" ] && TARGET_BASE="$DEFAULT_BASE"
    fi
fi

# 驗證帳號存在（管理員必須先建立）
if ! id -u "$TARGET_USER" >/dev/null 2>&1; then
    fatal "系統帳號 '$TARGET_USER' 不存在。\n\n請先由管理員建立並設定權限：\n\n  sudo useradd -m -s /bin/bash $TARGET_USER\n  sudo usermod -aG www-data $TARGET_USER\n  sudo mkdir -p $TARGET_BASE\n  sudo chown $TARGET_USER:www-data $TARGET_BASE"
fi

# 驗證 base dir 父目錄存在（base dir 本身可由本腳本建立）
TARGET_BASE_PARENT=$(dirname "$TARGET_BASE")
if [ ! -d "$TARGET_BASE_PARENT" ]; then
    fatal "父目錄 '$TARGET_BASE_PARENT' 不存在。\n\n請先由管理員建立並設定 $TARGET_USER 權限：\n\n  sudo mkdir -p $TARGET_BASE_PARENT\n  sudo chown $TARGET_USER:www-data $TARGET_BASE_PARENT"
fi

# 站點目錄安全檢查（任何 chown/chmod 之前）：
# WEB_ROOT 不可為 symlink，且 realpath 必須在 realpath(base) 底下（base 本身是 symlink 不擋）
WEB_ROOT="$TARGET_BASE/$DOMAIN"
if [ -L "$WEB_ROOT" ]; then
    fatal "站點目錄 $WEB_ROOT 是 symlink（→ $(readlink "$WEB_ROOT")），拒絕 chown/chmod。\n請人工確認後再處理。"
fi
REAL_BASE=$(realpath -m -- "$TARGET_BASE")
REAL_WEB_ROOT=$(realpath -m -- "$WEB_ROOT")
if [[ "$REAL_WEB_ROOT" != "$REAL_BASE"/* ]]; then
    fatal "站點目錄 $WEB_ROOT（實際 $REAL_WEB_ROOT）不在 base dir $REAL_BASE 底下，拒絕 chown/chmod。"
fi

# 若 base dir 不存在，建立它（owner = TARGET_USER，這樣後續站點目錄才繼承權限）
if [ ! -d "$TARGET_BASE" ]; then
    info "建立 base dir：$TARGET_BASE（owner=$TARGET_USER:www-data）"
    mkdir -p "$TARGET_BASE"
    chown "$TARGET_USER:www-data" "$TARGET_BASE"
    chmod 755 "$TARGET_BASE"
fi

# === 5. 既有 conf：分類已在 1.6 完成；備份延到 nginx -t 通過後（見 8.）===

# === 6. 建立站點目錄（已存在則跳過 — 向前相容）===
if [ ! -d "$WEB_ROOT" ]; then
    info "建立站點目錄：$WEB_ROOT"
    case "$MODE" in
        hybrid)  mkdir -p "$WEB_ROOT/frontend" "$WEB_ROOT/backend/public" ;;
        laravel) mkdir -p "$WEB_ROOT/public" ;;
        php|python|wordpress) mkdir -p "$WEB_ROOT" ;;
    esac
else
    info "站點目錄已存在：$WEB_ROOT（跳過建立）"
fi
chown -R "$TARGET_USER:www-data" "$WEB_ROOT"
chmod 755 "$WEB_ROOT"

# === 7. 生成 vhost 設定 ===
SAFE_BLOCK="
    server_tokens off;
    client_max_body_size 100M;
    autoindex off;
    add_header X-Frame-Options \"SAMEORIGIN\";
    add_header X-XSS-Protection \"1; mode=block\";
    add_header X-Content-Type-Options \"nosniff\";
    location ~ /\\.(?!well-known).* { deny all; access_log off; log_not_found off; }
    location ~ \\.(bak|config|sql|log|sh|env|swp)\$ { deny all; access_log off; log_not_found off; }"

case "$MODE" in
    hybrid)
        PROJECT_CONFIG="
    index index.php index.html;
    $SAFE_BLOCK
    location / {
        proxy_pass http://127.0.0.1:$PORT;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \"upgrade\";
    }
    location /api {
        alias $WEB_ROOT/backend/public;
        try_files \$uri \$uri/ @laravel;
        location ~ \\.php\$ {
            include fastcgi_params;
            fastcgi_param SCRIPT_FILENAME $WEB_ROOT/backend/public/index.php;
            fastcgi_pass unix:$PHP_SOCK;
        }
    }
    location @laravel { rewrite /api/(.*)\$ /api/index.php?/\$1 last; }"
        ;;
    laravel|php)
        ROOT_PATH="$WEB_ROOT"
        [ "$MODE" = "laravel" ] && ROOT_PATH="$WEB_ROOT/public"
        PROJECT_CONFIG="
    root $ROOT_PATH;
    index index.php index.html;
    $SAFE_BLOCK
    location / { try_files \$uri \$uri/ /index.php?\$args; }
    location ~ \\.php\$ {
        include fastcgi_params;
        fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
        fastcgi_pass unix:$PHP_SOCK;
    }"
        ;;
    wordpress)
        PROJECT_CONFIG="
    root $WEB_ROOT;
    index index.php index.html;
    $SAFE_BLOCK
    location / { try_files \$uri \$uri/ /index.php?\$args; }
    location = /wp-config.php { deny all; }
    location ~* /(?:uploads|files)/.*\\.php\$ { deny all; access_log off; log_not_found off; }
    location ~* \\.(?:css|js|jpg|jpeg|gif|png|svg|ico|webp|woff2?)\$ { expires 30d; access_log off; }
    location ~ \\.php\$ {
        include fastcgi_params;
        fastcgi_param SCRIPT_FILENAME \$document_root\$fastcgi_script_name;
        fastcgi_pass unix:$PHP_SOCK;
    }"
        ;;
    python)
        PROJECT_CONFIG="
    index index.html;
    $SAFE_BLOCK
    location / {
        proxy_pass http://127.0.0.1:$PORT;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto \$scheme;
        proxy_http_version 1.1;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection \"upgrade\";
    }"
        ;;
esac

# 寫 conf 前：舊檔先暫存到 conf 目錄以外；任何失敗都還原，conf 目錄（含 .bak/）維持部署前狀態
CONF_STASH_DIR=$(mktemp -d)
CONF_STASH="$CONF_STASH_DIR/$DOMAIN.conf.old"
HAD_OLD_CONF=0
CONF_PENDING=0
if [ -f "$CONF_FILE" ]; then
    cp -p "$CONF_FILE" "$CONF_STASH"
    HAD_OLD_CONF=1
fi

rollback_conf() {
    if [ "$CONF_PENDING" = "1" ]; then
        if [ "$HAD_OLD_CONF" = "1" ]; then
            cp -p "$CONF_STASH" "$CONF_FILE"
        else
            rm -f "$CONF_FILE"
        fi
        CONF_PENDING=0
    fi
    rm -rf "$CONF_STASH_DIR"
}
trap rollback_conf EXIT

CONF_PENDING=1
cat > "$CONF_FILE" <<EOF
# [webops-managed]
# [Mode: $MODE]
# [Port: $PORT]
# [Date: $(date +%F)]

server {
    listen 80;
    listen [::]:80;
    server_name $DOMAIN;
    return 301 https://\$host\$request_uri;
}

server {
    listen 443 ssl;
    listen [::]:443 ssl;
    server_name $DOMAIN;

    ssl_certificate $CRT;
    ssl_certificate_key $KEY;
    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ciphers HIGH:!aNULL:!MD5;

    $PROJECT_CONFIG

    access_log $NGINX_LOG_DIR/${DOMAIN}_access.log;
    error_log $NGINX_LOG_DIR/${DOMAIN}_error.log;
}
EOF
chmod 644 "$CONF_FILE"

# === 8. 套用 ===
NGINX_TEST_LOG=$(mktemp)
if ! nginx -t >"$NGINX_TEST_LOG" 2>&1; then
    err=$(cat "$NGINX_TEST_LOG")
    rm -f "$NGINX_TEST_LOG"
    # 先還原再顯示訊息（UI 失敗也不影響還原）
    rollback_conf
    trap - EXIT
    if [ "$HAD_OLD_CONF" = "1" ]; then
        restored_msg="已還原原本的 $CONF_FILE"
    else
        restored_msg="已移除新寫入的 $CONF_FILE"
    fi
    echo "$err" >&2
    if tui_available; then
        tui_msg "❌ nginx -t 失敗\n\n$err\n\n$restored_msg，未 reload" || true
    fi
    error "nginx -t 失敗；$restored_msg，未 reload"
fi
rm -f "$NGINX_TEST_LOG"

# nginx -t 通過：才把舊檔放進 .bak/（沿用 <domain>.conf.<時間戳> 命名）
# 備份寫完才解除還原旗標：備份失敗（set -e 結束）時 EXIT trap 會還原舊 conf，避免舊檔遺失
if [ "$HAD_OLD_CONF" = "1" ]; then
    mkdir -p "$BAK_DIR"
    cp -p "$CONF_STASH" "$BAK_DIR/$DOMAIN.conf.$(date +%Y%m%d%H%M%S)"
    info "舊檔已備份到 $BAK_DIR/"
fi
CONF_PENDING=0
rm -rf "$CONF_STASH_DIR"
trap - EXIT

systemctl reload nginx

# 命名規則：mvp_<domain>，把所有非英數字（. -）轉成底線
DB_NAME="mvp_${DOMAIN//[^a-zA-Z0-9]/_}"

# 資料庫引擎：WEBOPS_DB_ENGINE（預設 mariadb；wordpress 一律 mariadb）
db_engine_notices "$MODE"
DB_ENGINE=$(db_engine_for "$MODE")

SUMMARY="✅ 部署完成

網域:      $DOMAIN
模式:      $MODE${PORT:+ (port $PORT)}${PHP_SOCK_LINE:+
$PHP_SOCK_LINE}
Web root:  $WEB_ROOT
Owner:     $TARGET_USER:www-data
Conf:      $CONF_FILE
SSL crt:   $CRT
建議 DB:   $DB_NAME$(db_summary_suffix "$DB_ENGINE")（接下來可選擇是否建立）"

if [ "$MODE" = "wordpress" ]; then
    SUMMARY="$SUMMARY

WordPress 下一步:
  1. 把 WordPress 檔案放到 $WEB_ROOT
  2. chown -R $TARGET_USER:www-data $WEB_ROOT
  3. 建好 DB（建議名 $DB_NAME）後，用瀏覽器開 https://$DOMAIN 跑安裝精靈
  4. wp-content 需讓 www-data 可寫（例如 chmod -R g+w $WEB_ROOT/wp-content）"
fi

if tui_available; then
    # 摘要比 tui_msg 的固定高度長（含 PHP-FPM 行與警告），用較高且可捲動的對話框以免被截掉
    whiptail --backtitle "$WEBOPS_BACKTITLE" --title "$WEBOPS_TUI_TITLE" --scrolltext --msgbox -- "$SUMMARY" 20 76 || true
else
    info "$SUMMARY"
fi

# === 9. 順便詢問是否建立資料庫（預設 MariaDB；WEBOPS_DB_ENGINE=postgresql 可改 PostgreSQL）===
if is_interactive; then
    if tui_yesno "$(db_yesno_text "$DB_NAME" "$DB_ENGINE")"; then
        db_create "$DB_NAME" "$MODE" || true
    fi
fi

# === 10. 順便設 queue / 排程（laravel / hybrid 才有意義）===
if is_interactive && { [ "$MODE" = "laravel" ] || [ "$MODE" = "hybrid" ]; }; then
    if tui_yesno "立刻設定 queue / 排程？\n\n會帶 $DOMAIN 直接進入「啟用 / 更新服務」流程，\n省掉之後到主選單再選一次。"; then
        WEBOPS_PRESET_DOMAIN="$DOMAIN" "$(webops_dir)/laravel-svc.sh" || true
    fi
fi
