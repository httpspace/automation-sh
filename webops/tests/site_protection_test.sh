#!/bin/bash
# site_protection_test.sh — 保護標籤 / 部署與刪除失敗還原 / 站點目錄 symlink 防護 測試
# 用法（需 root，例如 WSL）: bash webops/tests/site_protection_test.sh
# 做法：把 webops 複製到 mktemp 目錄，放假的 .env 與 domains.conf；
#       conf 目錄、base dir、SSL、log 全部指向暫存目錄（WEBOPS_NGINX_CONF_DIR 等）；
#       PATH stub nginx / systemctl / whiptail；chown / chmod 用真的（在暫存目錄裡）。
# 絕不碰真正的 /etc/nginx。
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
OUTSIDE="$WORK/srv/wordpress"
BIN="$WORK/bin"
CALLS="$WORK/calls.log"
QUEUE="$WORK/queue"
OUT="$WORK/run.out"

PASS=0; FAIL=0
ok()  { echo "PASS: $1"; PASS=$((PASS+1)); }
bad() { echo "FAIL: $1"; FAIL=$((FAIL+1)); }
check() { local d="$1"; shift; if "$@"; then ok "$d"; else bad "$d"; fi; }

# --- 安全閘：所有路徑都必須在暫存目錄、不得指向 /etc/nginx ---
case "$CONF" in
    /etc/nginx*) echo "ABORT: conf 目錄指向 /etc/nginx"; exit 2 ;;
esac
check "安全閘：conf 目錄不在 /etc/nginx 底下" [ "${CONF#/etc/nginx}" = "$CONF" ]
REAL_ETC_SNAP=$(ls -la /etc/nginx/conf.d 2>/dev/null | sha256sum)

# --- stub ---
mkdir -p "$BIN"
cat > "$BIN/nginx" <<'STUB'
#!/bin/bash
echo "nginx $*" >> "$STUB_CALLS"
if [ "${1:-}" = "-t" ]; then
    if [ "${NGINX_T_RC:-0}" != "0" ]; then
        echo "nginx: [emerg] stub test failed" >&2
        exit "$NGINX_T_RC"
    fi
    echo "nginx: configuration file test is successful" >&2
fi
exit 0
STUB
cat > "$BIN/systemctl" <<'STUB'
#!/bin/bash
echo "systemctl $*" >> "$STUB_CALLS"
exit 0
STUB
cat > "$BIN/whiptail" <<'STUB'
#!/bin/bash
echo "whiptail $*" >> "$STUB_CALLS"
line=""
if [ -s "$STUB_QUEUE" ]; then line=$(head -n 1 "$STUB_QUEUE"); sed -i '1d' "$STUB_QUEUE"; fi
[ -z "$line" ] && exit 0
rc="${line%%|*}"; out="${line#*|}"
[ -n "$out" ] && printf '%s' "$out" >&2
exit "$rc"
STUB
chmod +x "$BIN"/*
export STUB_CALLS="$CALLS" STUB_QUEUE="$QUEUE"

# --- 暫存 repo ---
mkdir -p "$REPO" "$CONF" "$BASE" "$SSL" "$LOGD" "$OUTSIDE"
cp -r "$SRC_WEBOPS" "$REPO/webops"
rm -f "$REPO/webops/.zone-cache"
printf 'example.com\t\ttest\n' > "$REPO/webops/domains.conf"
cat > "$REPO/.env" <<EOF
WEBOPS_BASE_DIR=$BASE
WEBOPS_USERNAME=www-data
WEBOPS_SSL_PATH=$SSL
WEBOPS_PHP_FPM_SOCK=/run/php/test-fpm.sock
WEBOPS_NGINX_CONF_DIR=$CONF
WEBOPS_NGINX_LOG_DIR=$LOGD
EOF
: > "$SSL/example.com.crt"; : > "$SSL/example.com.key"

# 部署：stdin 非 TTY；清掉可能遮蔽 bug 的外部變數
deploy() {
    : > "$CALLS"
    env -u CONF_DIR -u WEBOPS_NGINX_CONF_DIR -u WEBOPS_NGINX_LOG_DIR -u WEBOPS_BASE_DIR \
        -u WEBOPS_SSL_PATH -u SSL_DIR PATH="$BIN:$PATH" \
        bash "$REPO/webops/deploy-site.sh" "$@" </dev/null >"$OUT" 2>&1
}
sitemgr() {
    : > "$CALLS"
    printf '%s\n' "$@" > "$QUEUE"
    env -u CONF_DIR -u WEBOPS_NGINX_CONF_DIR PATH="$BIN:$PATH" \
        bash "$REPO/webops/site-mgr.sh" </dev/null >"$OUT" 2>&1
}
# conf 目錄快照：類型/權限/擁有者/路徑 + 每個檔案的 sha256（遞迴，含 .bak/）
snap() { ( cd "$1" && find . -printf '%y %m %U:%G %p\n' | sort; find . -type f -exec sha256sum {} + | sort ); }
sha() { sha256sum "$1" | cut -d' ' -f1; }
st()  { stat -c '%U:%G %a' "$1"; }
ls_count() { find "$1" -mindepth 1 2>/dev/null | wc -l; }
reset_conf() { rm -rf "$CONF"; mkdir -p "$CONF"; }
managed_conf() { printf '# [webops-managed]\n# [Mode: php]\n# [Port: -]\n\nserver { server_name %s; }\n' "$2" > "$1"; }

# ============ 單元：find_protecting_conf / managed_label / site_delete_guard ============
(
    error() { echo "$1" >&2; return 1; }
    export CONF_DIR="$WORK/unit"
    mkdir -p "$CONF_DIR"
    # shellcheck source=../lib/sites.sh
    source "$REPO/webops/lib/sites.sh"
    cat > "$CONF_DIR/example.com.conf" <<'EOF'
# [webops-protected]
server {
    listen 443 ssl;
    server_name example.com
                www.example.com;   # trailing comment
}
server {
    # server_name commented.example.com;
    server_name "quoted.example.com" *.example.com .dot.example.com ~^(?<sub>.+)\.example\.com$;
    server_name_in_redirect off;
}
EOF
    printf '# [webops-managed]\nserver { server_name managed-only.example.com; }\n' > "$CONF_DIR/managed.example.com.conf"
    printf '# [webops-managed]\n# [webops-protected]\nserver { server_name both.example.com; }\n' > "$CONF_DIR/both.example.com.conf"
    printf 'server { server_name manual.example.com; }\n' > "$CONF_DIR/manual.example.com.conf"
    printf '# [webops-protected]\nserver { server_name other.test; }\n' > "$CONF_DIR/self.example.com.conf"
    # 引號內的 # 不可被當註解吃掉下一行的 server_name
    printf '# [webops-protected]\nserver {\n    add_header X-Test "a#b";\n    server_name hidden.example.com;\n}\n' > "$CONF_DIR/hash.example.com.conf"
    # symlink 掛進 conf 目錄的受保護 conf
    mkdir -p "$WORK/unit-real"
    printf '# [webops-protected]\nserver { server_name linked.example.com; }\n' > "$WORK/unit-real/real.conf"
    ln -s "$WORK/unit-real/real.conf" "$CONF_DIR/zz-linked.conf"

    t() { local d="$1" want="$2" got; got=$(find_protecting_conf "$d"); [ "$got" = "$want" ] && echo "PASS: $3" || echo "FAIL: $3 (got '$got')"; }
    t example.com            "$CONF_DIR/example.com.conf"       "單元 (a) 自身 conf 有保護標籤"
    t www.example.com        "$CONF_DIR/example.com.conf"       "單元 (b) 跨行 server_name 完全符合"
    t WWW.Example.com        "$CONF_DIR/example.com.conf"       "單元 大小寫不分"
    t quoted.example.com     "$CONF_DIR/example.com.conf"       "單元 第二個 server 區塊、去引號"
    t self.example.com       "$CONF_DIR/self.example.com.conf"  "單元 (a) 檔名即網域（server_name 不同也擋）"
    t new.example.com        ""                                 "單元 *.example.com 不算符合"
    t dot.example.com        ""                                 "單元 .dot.example.com 不算符合"
    t commented.example.com  ""                                 "單元 被註解的 server_name 不算"
    t wwwxexample.com        ""                                 "單元 . 不被當萬用字元"
    t managed-only.example.com ""                               "單元 managed（無保護）不擋"
    t manual.example.com     ""                                 "單元 無標籤不擋"
    t off                    ""                                 "單元 server_name_in_redirect 不被誤認"
    t both.example.com       "$CONF_DIR/both.example.com.conf"  "單元 managed+protected 視為受保護"
    t hidden.example.com     "$CONF_DIR/hash.example.com.conf"  "單元 引號內的 # 不當註解"
    t linked.example.com     "$CONF_DIR/zz-linked.conf"         "單元 symlink 形式的受保護 conf 也擋"

    [ "$(managed_label "$CONF_DIR/both.example.com.conf")" = "PROTECTED" ] && echo "PASS: 單元 managed+protected → PROTECTED" || echo "FAIL: 單元 managed+protected label"
    [ "$(managed_label "$CONF_DIR/example.com.conf")" = "PROTECTED" ] && echo "PASS: 單元 protected → PROTECTED" || echo "FAIL: 單元 protected label"
    [ "$(managed_label "$CONF_DIR/manual.example.com.conf")" = "MANUAL" ] && echo "PASS: 單元 無標籤 → MANUAL" || echo "FAIL: 單元 MANUAL label"
    [ "$(site_delete_guard both.example.com "$CONF_DIR/both.example.com.conf")" = "protected" ] && echo "PASS: 單元 guard protected 優先於 managed" || echo "FAIL: 單元 guard both"
    [ "$(site_delete_guard manual.example.com "$CONF_DIR/manual.example.com.conf")" = "manual" ] && echo "PASS: 單元 guard manual" || echo "FAIL: 單元 guard manual"
    [ -z "$(site_delete_guard managed.example.com "$CONF_DIR/managed.example.com.conf")" ] && echo "PASS: 單元 guard managed 可刪" || echo "FAIL: 單元 guard managed"
) > "$WORK/unit.out" 2>&1
while IFS= read -r l; do
    case "$l" in PASS:*) ok "${l#PASS: }" ;; FAIL:*) bad "${l#FAIL: }" ;; esac
done < "$WORK/unit.out"

# sites.sh 的 CONF_DIR 優先序：CONF_DIR > WEBOPS_NGINX_CONF_DIR > 預設
r=$(env -u CONF_DIR -u WEBOPS_NGINX_CONF_DIR bash -c "source '$REPO/webops/lib/sites.sh'; echo \$CONF_DIR")
check "sites.sh 預設 CONF_DIR 不變" [ "$r" = "/etc/nginx/conf.d" ]
r=$(env -u CONF_DIR WEBOPS_NGINX_CONF_DIR=/x/y bash -c "source '$REPO/webops/lib/sites.sh'; echo \$CONF_DIR")
check "sites.sh 尊重 WEBOPS_NGINX_CONF_DIR" [ "$r" = "/x/y" ]
r=$(CONF_DIR=/a/b WEBOPS_NGINX_CONF_DIR=/x/y bash -c "source '$REPO/webops/lib/sites.sh'; echo \$CONF_DIR")
check "sites.sh 原有 CONF_DIR 覆寫仍可用" [ "$r" = "/a/b" ]

# ============ A. 受保護網域 → 拒絕，什麼都不動 ============
reset_conf
printf '# [webops-protected]\nserver {\n    server_name example.com\n        www.example.com;\n}\n' > "$CONF/example.com.conf"
mkdir -p "$BASE/example.com"; chown root:root "$BASE/example.com"; chmod 700 "$BASE/example.com"
mkdir -p "$CONF/.bak"; printf 'old\n' > "$CONF/.bak/keep.conf.1"
SHA0=$(sha "$CONF/example.com.conf"); ST0=$(st "$BASE/example.com"); BAK0=$(ls_count "$CONF/.bak"); SSL0=$(ls "$SSL" | sha256sum)
deploy example.com php; rc=$?
check "A 非 0 結束"                    [ "$rc" -ne 0 ]
check "A 訊息指出擋下的 conf"          grep -q "$CONF/example.com.conf" "$OUT"
check "A conf sha256 不變"             [ "$(sha "$CONF/example.com.conf")" = "$SHA0" ]
check "A 網站目錄擁有者/權限不變"      [ "$(st "$BASE/example.com")" = "$ST0" ]
check "A .bak/ 沒有新檔"               [ "$(ls_count "$CONF/.bak")" = "$BAK0" ]
check "A SSL 路徑沒有新檔"             [ "$(ls "$SSL" | sha256sum)" = "$SSL0" ]
check "A 未呼叫 nginx / systemctl"     bash -c "! grep -qE '^(nginx|systemctl) ' '$CALLS'"

# A2. 不放憑證、base dir 不存在：錯誤應是保護 conf（不是 SSL），且 base dir 不被建立
reset_conf
printf '# [webops-protected]\nserver { server_name protected.test; }\n' > "$CONF/protected.test.conf"
mv "$BASE" "$BASE.off"
deploy protected.test php; rc=$?
check "A2 非 0 結束"                   [ "$rc" -ne 0 ]
check "A2 錯誤為保護 conf 而非 SSL"    bash -c "grep -q '受保護' '$OUT' && ! grep -q 'SSL 憑證' '$OUT'"
check "A2 base dir 未被建立"           [ ! -e "$BASE" ]
mv "$BASE.off" "$BASE"

# ============ B. server_name 跨檔保護 / 萬用字元不擋 ============
reset_conf
printf '# [webops-protected]\nserver {\n    server_name example.com\n                www.example.com;\n}\nserver { server_name *.example.com; }\n' > "$CONF/example.com.conf"
deploy www.example.com php; rc=$?
check "B1 www.example.com（只在受保護 conf 的 server_name）被拒" [ "$rc" -ne 0 ]
check "B1 未產生 www.example.com.conf"  [ ! -e "$CONF/www.example.com.conf" ]
check "B1 未建立網站目錄"               [ ! -e "$BASE/www.example.com" ]
deploy new.example.com php; rc=$?
check "B2 *.example.com 不擋 new.example.com（成功）" [ "$rc" -eq 0 ]
check "B2 產生 managed conf"            grep -q '^# \[webops-managed\]' "$CONF/new.example.com.conf"
check "B2 log 路徑指向 WEBOPS_NGINX_LOG_DIR" grep -q "access_log $LOGD/new.example.com_access.log;" "$CONF/new.example.com.conf"
check "B2 有 reload"                    grep -q '^systemctl reload nginx' "$CALLS"
check "B2 新站目錄 owner=www-data"      [ "$(stat -c '%U:%G %a' "$BASE/new.example.com")" = "www-data:www-data 755" ]
[ "$rc" -ne 0 ] && sed -n '1,15p' "$OUT"

# ============ 成功路徑：覆寫 managed → .bak/ 恰好一個檔且等於舊檔 ============
reset_conf
managed_conf "$CONF/site.example.com.conf" site.example.com
OLD_SHA=$(sha "$CONF/site.example.com.conf")
deploy site.example.com php; rc=$?
check "覆寫 managed 成功"               [ "$rc" -eq 0 ]
check "覆寫成功：.bak/ 恰好一個檔"      [ "$(ls_count "$CONF/.bak")" = "1" ]
check "覆寫成功：備份 = 舊檔"           [ "$(sha "$(find "$CONF/.bak" -type f | head -n1)")" = "$OLD_SHA" ]
check "覆寫成功：conf 已換新"           [ "$(sha "$CONF/site.example.com.conf")" != "$OLD_SHA" ]

# 備份寫入失敗（.bak 是檔案）→ 非 0，舊 conf 不可遺失
reset_conf
managed_conf "$CONF/site.example.com.conf" site.example.com
: > "$CONF/.bak"
S0=$(snap "$CONF")
deploy site.example.com php; rc=$?
check "備份失敗：非 0"                  [ "$rc" -ne 0 ]
check "備份失敗：conf 目錄維持原狀"     [ "$(snap "$CONF")" = "$S0" ]

# ============ D. nginx -t 失敗 → conf 目錄完全不變 ============
reset_conf
managed_conf "$CONF/site.example.com.conf" site.example.com
mkdir -p "$CONF/.bak"; printf 'older\n' > "$CONF/.bak/site.example.com.conf.20000101000000"
S0=$(snap "$CONF")
NGINX_T_RC=1 deploy site.example.com php; rc=$?
check "D1 覆寫 managed + nginx -t 失敗：非 0" [ "$rc" -ne 0 ]
check "D1 conf 目錄（含 .bak/）完全相同" [ "$(snap "$CONF")" = "$S0" ]
check "D1 未 reload"                    bash -c "! grep -q '^systemctl reload' '$CALLS'"
check "D1 顯示 nginx -t 錯誤"           grep -q 'stub test failed' "$OUT"

reset_conf
managed_conf "$CONF/other.example.com.conf" other.example.com
S0=$(snap "$CONF")
NGINX_T_RC=1 deploy fresh.example.com php; rc=$?
check "D2 全新網域 + nginx -t 失敗：非 0" [ "$rc" -ne 0 ]
check "D2 conf 目錄完全相同（無新檔、無 .bak/）" [ "$(snap "$CONF")" = "$S0" ]
check "D2 確實走到 nginx -t（顯示錯誤）"  grep -q 'stub test failed' "$OUT"

# ============ E. 無標籤既有 conf，非互動 → 中止 ============
reset_conf
printf 'server { server_name manual.example.com; }\n' > "$CONF/manual.example.com.conf"
S0=$(snap "$CONF"); [ -e "$BASE/manual.example.com" ] && rm -rf "$BASE/manual.example.com"
deploy manual.example.com php; rc=$?
check "E 非 0 結束"                     [ "$rc" -ne 0 ]
check "E conf 目錄不變"                 [ "$(snap "$CONF")" = "$S0" ]
check "E 未建立網站目錄"                [ ! -e "$BASE/manual.example.com" ]

# ============ F. 網站目錄是 symlink 指向 base 外 → 中止 ============
reset_conf
mkdir -p "$OUTSIDE/linked.example.com"; printf 'x\n' > "$OUTSIDE/linked.example.com/index.php"
chown root:root "$OUTSIDE/linked.example.com" "$OUTSIDE/linked.example.com/index.php"
chmod 700 "$OUTSIDE/linked.example.com"; chmod 600 "$OUTSIDE/linked.example.com/index.php"
ln -s "$OUTSIDE/linked.example.com" "$BASE/linked.example.com"
STD=$(st "$OUTSIDE/linked.example.com"); STF=$(st "$OUTSIDE/linked.example.com/index.php")
S0=$(snap "$CONF")
deploy linked.example.com php; rc=$?
check "F 非 0 結束"                     [ "$rc" -ne 0 ]
check "F symlink 目標目錄擁有者/權限不變" [ "$(st "$OUTSIDE/linked.example.com")" = "$STD" ]
check "F symlink 目標檔案擁有者/權限不變" [ "$(st "$OUTSIDE/linked.example.com/index.php")" = "$STF" ]
check "F conf 目錄不變"                 [ "$(snap "$CONF")" = "$S0" ]

# F2. base 本身是 symlink（指向實體目錄）不應誤擋
reset_conf
mkdir -p "$WORK/realbase"; ln -s "$WORK/realbase" "$WORK/home/linkbase"
sed -i "s#^WEBOPS_BASE_DIR=.*#WEBOPS_BASE_DIR=$WORK/home/linkbase#" "$REPO/.env"
deploy viabase.example.com php; rc=$?
check "F2 base 為 symlink 時可正常部署" [ "$rc" -eq 0 ]
check "F2 站點建在實體 base 內"         [ -d "$WORK/realbase/viabase.example.com" ]
sed -i "s#^WEBOPS_BASE_DIR=.*#WEBOPS_BASE_DIR=$BASE#" "$REPO/.env"

# ============ C. site-mgr 刪除受保護站 → 拒絕 ============
reset_conf
printf '# [webops-managed]\n# [webops-protected]\nserver { server_name keep.example.com; }\n' > "$CONF/keep.example.com.conf"
SHA0=$(sha "$CONF/keep.example.com.conf")
# 佇列：選站 → delete → 拒絕 msgbox → 主選單取消
sitemgr '0|keep.example.com' '0|delete' '0|' '1|'; rc=$?
check "C site-mgr 正常結束"             [ "$rc" -eq 0 ]
check "C conf 仍在原位且不變"           [ "$(sha "$CONF/keep.example.com.conf")" = "$SHA0" ]
check "C deleted_backups 沒新檔"        [ "$(ls_count "$CONF/deleted_backups")" = "0" ]
check "C 顯示受保護訊息"                grep -q '受保護站' "$CALLS"
check "C 清單顯示 [PROTECTED]"          grep -q '\[PROTECTED\]' "$CALLS"
check "C 未呼叫 nginx -t"               bash -c "! grep -q '^nginx ' '$CALLS'"

# ============ G. site-mgr 刪除 managed 站 + nginx -t 失敗 → 搬回原位 ============
reset_conf
managed_conf "$CONF/gone.example.com.conf" gone.example.com
SHA0=$(sha "$CONF/gone.example.com.conf")
export NGINX_T_RC=1
sitemgr '0|gone.example.com' '0|delete' '0|gone.example.com' '0|' '1|'; rc=$?
unset NGINX_T_RC
check "G site-mgr 正常結束"             [ "$rc" -eq 0 ]
check "G 有跑 nginx -t"                 grep -q '^nginx -t' "$CALLS"
check "G conf 回到原位且內容不變"       [ "$(sha "$CONF/gone.example.com.conf")" = "$SHA0" ]
check "G deleted_backups 無殘留"        [ "$(ls_count "$CONF/deleted_backups")" = "0" ]
check "G 未 reload"                     bash -c "! grep -q '^systemctl reload' '$CALLS'"

# G2. 同樣流程 nginx -t 成功 → 移到 deleted_backups 並 reload
sitemgr '0|gone.example.com' '0|delete' '0|gone.example.com' '0|' '1|'; rc=$?
check "G2 刪除成功：conf 已移走"        [ ! -e "$CONF/gone.example.com.conf" ]
check "G2 deleted_backups 一個檔且等於原檔" [ "$(sha "$(find "$CONF/deleted_backups" -type f | head -n1)")" = "$SHA0" ]
check "G2 有 reload"                    grep -q '^systemctl reload nginx' "$CALLS"

# --- 結尾安全閘：真正的 /etc/nginx/conf.d 未被動過 ---
check "真正的 /etc/nginx/conf.d 未變動" [ "$(ls -la /etc/nginx/conf.d 2>/dev/null | sha256sum)" = "$REAL_ETC_SNAP" ]
check "真正的 /etc/nginx/conf.d 無測試網域 conf" bash -c "! ls /etc/nginx/conf.d 2>/dev/null | grep -q 'example\.com'"

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
