#!/bin/bash
# php_sock_test.sh — PHP-FPM socket 選擇規則 測試
# 用法（需 root，例如 WSL）: bash webops/tests/php_sock_test.sh
# 做法：把 webops 複製到 mktemp 目錄，放假的 .env 與 domains.conf；
#       socket 目錄、conf 目錄、base dir、SSL、log 全部指向暫存目錄；
#       socket 用一般檔案代替；PATH stub nginx / systemctl / whiptail。
# 絕不碰真正的 /etc/nginx 與 /run/php。
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC_WEBOPS="$(cd "$HERE/.." && pwd)"

if [ "$(id -u)" -ne 0 ]; then
    echo "需要 root（chown / deploy-site 的 require_root）"; exit 2
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

REPO="$WORK/repo"
CONF="$WORK/nginx/conf.d"
BASE="$WORK/home/public_html"
SSL="$WORK/ssl"
LOGD="$WORK/log"
SOCKS="$WORK/run/php"
BIN="$WORK/bin"
CALLS="$WORK/calls.log"
OUT="$WORK/run.out"

PASS=0; FAIL=0
ok()  { echo "PASS: $1"; PASS=$((PASS+1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL+1)); }
check() { local d="$1"; shift; if "$@"; then ok "$d"; else bad "$d"; fi; }

# --- 安全閘 ---
case "$CONF"  in /etc/nginx*) echo "ABORT: conf 目錄指向 /etc/nginx"; exit 2 ;; esac
case "$SOCKS" in /run/php*|/var/run/php*) echo "ABORT: socket 目錄指向 /run/php"; exit 2 ;; esac
check "安全閘：conf 目錄不在 /etc/nginx 底下" [ "${CONF#/etc/nginx}" = "$CONF" ]
check "安全閘：socket 目錄不在 /run/php 底下" [ "${SOCKS#/run/php}" = "$SOCKS" ]
real_snap() { ls -la --time-style=full-iso /etc/nginx/conf.d /run/php 2>/dev/null | sha256sum; }
REAL_SNAP=$(real_snap)

# --- stub ---
mkdir -p "$BIN"
for c in nginx systemctl whiptail; do
    printf '#!/bin/bash\necho "%s $*" >> "$STUB_CALLS"\nexit 0\n' "$c" > "$BIN/$c"
done
chmod +x "$BIN"/*
export STUB_CALLS="$CALLS"

# --- 暫存 repo ---
mkdir -p "$REPO" "$CONF" "$BASE" "$SSL" "$LOGD" "$SOCKS"
cp -r "$SRC_WEBOPS" "$REPO/webops"
rm -f "$REPO/webops/.zone-cache"
printf 'example.com\t\ttest\n' > "$REPO/webops/domains.conf"
: > "$SSL/example.com.crt"; : > "$SSL/example.com.key"

# 重寫 .env；參數為額外的行
write_env() {
    cat > "$REPO/.env" <<EOT
WEBOPS_BASE_DIR=$BASE
WEBOPS_USERNAME=www-data
WEBOPS_SSL_PATH=$SSL
WEBOPS_NGINX_CONF_DIR=$CONF
WEBOPS_NGINX_LOG_DIR=$LOGD
WEBOPS_PHP_SOCK_DIR=$SOCKS
EOT
    if [ "$#" -gt 0 ]; then printf '%s\n' "$@" >> "$REPO/.env"; fi
}

CLEAN_ENV=(env -u CONF_DIR -u WEBOPS_NGINX_CONF_DIR -u WEBOPS_NGINX_LOG_DIR -u WEBOPS_BASE_DIR
    -u WEBOPS_SSL_PATH -u SSL_DIR -u WEBOPS_PHP_FPM_SOCK -u WEBOPS_PHP_VERSION -u WEBOPS_PHP_SOCK_DIR
    -u WEBOPS_PHP_SOCK_SOURCE -u _WEBOPS_PHP_SOCK_FILLED)

deploy() {
    : > "$CALLS"
    "${CLEAN_ENV[@]}" PATH="$BIN:$PATH" bash "$REPO/webops/deploy-site.sh" "$@" </dev/null >"$OUT" 2>&1
}
snap() { ( cd "$1" && find . -printf '%y %m %U:%G %p\n' | sort; find . -type f -exec sha256sum {} + | sort ); }
reset_conf()  { rm -rf "$CONF"; mkdir -p "$CONF"; }
reset_socks() { rm -rf "$SOCKS"; mkdir -p "$SOCKS"; }
add_sock() { local n; for n in "$@"; do : > "$SOCKS/$n"; done; }
# conf 內所有 fastcgi_pass 都等於指定 socket（且至少一個）
pass_is() {
    local got
    got=$(grep -E '^[[:space:]]*fastcgi_pass ' "$1" 2>/dev/null | sed -E 's/^[[:space:]]*//' | sort -u)
    [ "$got" = "fastcgi_pass unix:$2;" ]
}
# 輸出（stdout 與摘要對話框）都含 socket 與來源
shows() { grep -qF "PHP-FPM：$1（$2）" "$OUT" && grep -qF "PHP-FPM：$1（$2）" "$CALLS"; }
old_conf() { printf '# [webops-managed]\n# [Mode: php]\n# [Port: -]\n\nserver {\n    server_name %s;\n%b\n}\n' "$2" "$3" > "$1"; }

# 在 set -euo pipefail 下呼叫 apply_webops_defaults；參數為 VAR=值
apply() {
    "${CLEAN_ENV[@]}" "$@" bash -c 'set -euo pipefail
        source "$0"
        apply_webops_defaults
        echo "$WEBOPS_PHP_SOCK_SOURCE|$WEBOPS_PHP_FPM_SOCK"
        apply_webops_defaults
        echo "$WEBOPS_PHP_SOCK_SOURCE|$WEBOPS_PHP_FPM_SOCK"
        bash -c "set -euo pipefail; source \"$0\"; apply_webops_defaults; echo \"\$WEBOPS_PHP_SOCK_SOURCE|\$WEBOPS_PHP_FPM_SOCK\""
    ' "$REPO/webops/lib/common.sh"
}
# 三次（首次 / 同 shell 再呼叫 / 子行程）結果都相同且 rc=0
apply_is() {
    local want="$1" got; shift
    got=$(apply "$@") || { echo "  apply rc=$?"; return 1; }
    [ "$got" = "$want"$'\n'"$want"$'\n'"$want" ] || { echo "  got: $got"; return 1; }
}

# ============ 單元：apply_webops_defaults ============
reset_socks
D="WEBOPS_PHP_SOCK_DIR=$SOCKS"
check "空目錄：回傳 0、none"                 apply_is "none|" "$D"
check "目錄不存在：回傳 0、none"             apply_is "none|" "WEBOPS_PHP_SOCK_DIR=$WORK/nodir"
check "空目錄 + VERSION=abc：回傳 0"         apply_is "version-invalid|" "$D" WEBOPS_PHP_VERSION=abc
check "不存在的目錄 + VERSION=abc：回傳 0"   apply_is "version-invalid|" "WEBOPS_PHP_SOCK_DIR=$WORK/nodir" WEBOPS_PHP_VERSION=abc
check "空目錄 + VERSION=8.3：回傳 0"         apply_is "version-missing|" "$D" WEBOPS_PHP_VERSION=8.3
add_sock php8.3-fpm.sock
check "重複呼叫 / 子行程：仍判為 auto"       apply_is "auto|$SOCKS/php8.3-fpm.sock" "$D"
check "使用者設的 SOCK 一直判為 env"         apply_is "env|/x/custom.sock" "$D" WEBOPS_PHP_FPM_SOCK=/x/custom.sock

# ============ 解析既有 conf ============
parse() { bash -c 'set -euo pipefail; source "$0"; conf_fastcgi_sock "$1"' "$REPO/webops/lib/sites.sh" "$1"; }
printf '# fastcgi_pass unix:/a.sock;\n  #fastcgi_pass unix:/b.sock;\n location x { include y; fastcgi_pass unix:/c.sock;# fastcgi_pass unix:/d.sock;\n }\n fastcgi_pass unix:/e.sock;\n' > "$WORK/p1"
check "解析：略過註解、取第一個（同行多指令）" [ "$(parse "$WORK/p1")" = "/c.sock" ]
printf 'server { include snippets/php.conf; fastcgi_pass 127.0.0.1:9000; }\n' > "$WORK/p2"
check "解析：沒有 unix socket → 空、回傳 0"   [ -z "$(parse "$WORK/p2")" ]
printf 'fastcgi_pass unix:/run/php/$pool.sock;\n' > "$WORK/p3"
check "解析：變數路徑不採用"                  [ -z "$(parse "$WORK/p3")" ]

# ============ 新站自動偵測 ============
write_env
reset_socks; reset_conf
add_sock php7.4-fpm.sock php8.3-fpm.sock php8.4-fpm.sock
touch -d '2030-01-01' "$SOCKS/php7.4-fpm.sock"
touch -d '2001-01-01' "$SOCKS/php8.3-fpm.sock" "$SOCKS/php8.4-fpm.sock"
deploy a.example.com php; rc=$?
check "7.4 mtime 最新：部署成功"             [ "$rc" -eq 0 ]
check "7.4 mtime 最新：仍選 8.4"             pass_is "$CONF/a.example.com.conf" "$SOCKS/php8.4-fpm.sock"
check "自動：輸出含路徑與來源"               shows "$SOCKS/php8.4-fpm.sock" "自動：最新版"

reset_socks; reset_conf
add_sock php8.9-fpm.sock php8.10-fpm.sock
touch -d '2030-01-01' "$SOCKS/php8.9-fpm.sock"
deploy b.example.com laravel; rc=$?
check "8.9 與 8.10：選 8.10（laravel）"      pass_is "$CONF/b.example.com.conf" "$SOCKS/php8.10-fpm.sock"

reset_socks; reset_conf
add_sock php8.3-fpm.sock php8.3-pool.sock php8.3-pooluser.sock php9.8-x-fpm.sock
ln -s "$SOCKS/missing" "$SOCKS/php-fpm.sock"
ln -s "$SOCKS/missing" "$SOCKS/php9.9-fpm.sock"
deploy c.example.com wordpress; rc=$?
check "失效捷徑 / pool socket 不被選（wordpress）" pass_is "$CONF/c.example.com.conf" "$SOCKS/php8.3-fpm.sock"
deploy h.example.com hybrid 3000; rc=$?
check "hybrid 同樣使用選中的 socket"         pass_is "$CONF/h.example.com.conf" "$SOCKS/php8.3-fpm.sock"

# ============ WEBOPS_PHP_VERSION / WEBOPS_PHP_FPM_SOCK ============
reset_socks; reset_conf
add_sock php8.3-fpm.sock php8.4-fpm.sock
write_env WEBOPS_PHP_VERSION=8.3
deploy d.example.com php; rc=$?
check "VERSION=8.3 → 選 8.3"                 pass_is "$CONF/d.example.com.conf" "$SOCKS/php8.3-fpm.sock"
check "VERSION：輸出含路徑與來源"            shows "$SOCKS/php8.3-fpm.sock" ".env 指定版本 8.3"

for v in 8.1 abc; do
    reset_conf
    write_env "WEBOPS_PHP_VERSION=$v"
    S0=$(snap "$CONF")
    deploy "bad.example.com" php; rc=$?
    check "VERSION=$v：非 0"                 [ "$rc" -ne 0 ]
    check "VERSION=$v：conf 目錄不變"        [ "$(snap "$CONF")" = "$S0" ]
    check "VERSION=$v：未建立網站目錄"       [ ! -e "$BASE/bad.example.com" ]
    check "VERSION=$v：錯誤訊息提到變數"     grep -q 'WEBOPS_PHP_VERSION' "$OUT"
    [ "$v" = "8.1" ] && check "VERSION=8.1：列出可用版本" grep -q '8\.3 8\.4' "$OUT"
done

reset_conf
write_env "WEBOPS_PHP_FPM_SOCK=$SOCKS/custom.sock" WEBOPS_PHP_VERSION=8.3
deploy e.example.com php; rc=$?
check "FPM_SOCK 優先於 VERSION 與自動"       pass_is "$CONF/e.example.com.conf" "$SOCKS/custom.sock"
check "FPM_SOCK：輸出含路徑與來源"           shows "$SOCKS/custom.sock" ".env 指定 socket"

# ============ 重新部署沿用既有 ============
reset_conf
write_env WEBOPS_PHP_VERSION=8.4
old_conf "$CONF/f.example.com.conf" f.example.com "    location ~ \\\\.php\$ { fastcgi_pass unix:$SOCKS/php8.3-fpm.sock; }"
deploy f.example.com php; rc=$?
check "重新部署：成功"                       [ "$rc" -eq 0 ]
check "重新部署：沿用 8.3（非 .env 的 8.4）" pass_is "$CONF/f.example.com.conf" "$SOCKS/php8.3-fpm.sock"
check "重新部署：輸出含路徑與來源"           shows "$SOCKS/php8.3-fpm.sock" "沿用既有設定"
check "重新部署：socket 存在時無警告"        bash -c "! grep -q '沿用的 socket 不存在' '$OUT'"

reset_conf
write_env "WEBOPS_PHP_FPM_SOCK=$SOCKS/custom.sock"
old_conf "$CONF/f.example.com.conf" f.example.com "    fastcgi_pass unix:$SOCKS/php7.0-fpm.sock;"
deploy f.example.com php; rc=$?
check "沿用優先於 FPM_SOCK（socket 已不存在仍照用）" pass_is "$CONF/f.example.com.conf" "$SOCKS/php7.0-fpm.sock"
check "不存在的沿用 socket：stdout 有警告"   grep -q "沿用的 socket 不存在：$SOCKS/php7.0-fpm.sock" "$OUT"
check "不存在的沿用 socket：摘要有警告"      grep -q "⚠ 沿用的 socket 不存在" "$CALLS"

reset_conf
write_env
old_conf "$CONF/g.example.com.conf" g.example.com "    # fastcgi_pass unix:$SOCKS/php8.3-fpm.sock;"
deploy g.example.com php; rc=$?
check "被註解的 fastcgi_pass 不採用"         pass_is "$CONF/g.example.com.conf" "$SOCKS/php8.4-fpm.sock"

# ============ 沒有任何 socket ============
reset_socks; reset_conf
write_env
S0=$(snap "$CONF")
deploy n.example.com php; rc=$?
check "無 socket php：非 0"                  [ "$rc" -ne 0 ]
check "無 socket php：conf 目錄不變"         [ "$(snap "$CONF")" = "$S0" ]
check "無 socket php：未建立網站目錄"        [ ! -e "$BASE/n.example.com" ]
check "無 socket php：提示訊息"              grep -q '找不到 PHP-FPM socket，請在 .env 設定 WEBOPS_PHP_VERSION 或 WEBOPS_PHP_FPM_SOCK' "$OUT"
deploy py.example.com python 8000; rc=$?
check "無 socket python：部署成功"           [ "$rc" -eq 0 ]
check "無 socket python：產生 conf"          [ -f "$CONF/py.example.com.conf" ]
check "python：不顯示 PHP-FPM"               bash -c "! grep -q 'PHP-FPM' '$OUT' '$CALLS'"
write_env WEBOPS_PHP_VERSION=abc
deploy py2.example.com python 8000; rc=$?
check "VERSION=abc 不影響 python 模式"       [ "$rc" -eq 0 ]

check "真正的 /etc/nginx/conf.d 與 /run/php 未變動" [ "$(real_snap)" = "$REAL_SNAP" ]

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
