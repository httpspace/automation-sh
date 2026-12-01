#!/bin/bash
# agents_docs_test.sh — lib/agents_docs.sh 測試（假 base dir，非 root 執行）
# 用法: bash webops/tests/agents_docs_test.sh
set -u

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WEBOPS="$(cd "$HERE/.." && pwd)"
TPL="$WEBOPS/templates/public_html"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

PASS=0; FAIL=0
ok()   { echo "PASS: $1"; PASS=$((PASS+1)); }
bad()  { echo "FAIL: $1"; FAIL=$((FAIL+1)); }
check() { local d="$1"; shift; if "$@"; then ok "$d"; else bad "$d"; fi; }

# shellcheck source=../lib/common.sh
source "$WEBOPS/lib/common.sh"
# shellcheck source=../lib/agents_docs.sh
source "$WEBOPS/lib/agents_docs.sh"

export WEBOPS_BASE_DIR="$WORK/home/public_html"
export WEBOPS_USERNAME="testuser"
mkdir -p "$WEBOPS_BASE_DIR/site-a"
echo data > "$WEBOPS_BASE_DIR/site-a/index.php"
BK="$(agents_docs_backup_dir)"

# 備份目錄預設在 base dir 之外
check "預設備份目錄在 base dir 之外" bash -c '[[ "$1" != "$2"/* ]]' _ "$BK" "$WEBOPS_BASE_DIR"

# 首次安裝
for n in AGENTS.md CLAUDE.md; do
    r="$WORK/r.$n"
    agents_docs_render "$(agents_docs_template_dir)/$n.tpl" "$r"
    check "$n 初始 status=missing" test "$(agents_docs_status "$n" "$r")" = missing
    agents_docs_install "$n" "$r"
done
check "AGENTS.md 已建立" test -f "$WEBOPS_BASE_DIR/AGENTS.md"
check "CLAUDE.md 已建立" test -f "$WEBOPS_BASE_DIR/CLAUDE.md"
check "AGENTS.md 佔位符已替換" bash -c '! grep -q "{{" "$1"' _ "$WEBOPS_BASE_DIR/AGENTS.md"
check "AGENTS.md 含 base dir 路徑" grep -qF "$WEBOPS_BASE_DIR" "$WEBOPS_BASE_DIR/AGENTS.md"
check "AGENTS.md 含 username" grep -qF "$WEBOPS_USERNAME" "$WEBOPS_BASE_DIR/AGENTS.md"
check "CLAUDE.md 與 tpl 完全一致" cmp -s "$TPL/CLAUDE.md.tpl" "$WEBOPS_BASE_DIR/CLAUDE.md"
check "CLAUDE.md 第一行為 @AGENTS.md" test "$(head -n1 "$WEBOPS_BASE_DIR/CLAUDE.md")" = "@AGENTS.md"

# 再跑 → same
for n in AGENTS.md CLAUDE.md; do
    agents_docs_render "$TPL/$n.tpl" "$WORK/r.$n"
    check "$n 再跑 status=same" test "$(agents_docs_status "$n" "$WORK/r.$n")" = same
done

# 修改後 → differs；備份 + 覆蓋
echo "local edit" >> "$WEBOPS_BASE_DIR/AGENTS.md"
check "修改後 status=differs" test "$(agents_docs_status AGENTS.md "$WORK/r.AGENTS.md")" = differs
bak="$(agents_docs_backup AGENTS.md)"
check "備份檔存在" test -f "$bak"
check "備份內容為修改版" grep -qx "local edit" "$bak"
check "備份檔在 base dir 之外" bash -c '[[ "$1" != "$2"/* ]]' _ "$bak" "$WEBOPS_BASE_DIR"
if [ "$(stat -c %a "$WORK")" = 700 ]; then check "備份目錄 mode 700" test "$(stat -c %a "$(dirname "$bak")")" = 700; else echo "SKIP: 備份目錄 mode 700（檔案系統不支援 chmod）"; fi
bak2="$(agents_docs_backup AGENTS.md)"
check "同分鐘重複備份不覆蓋" test "$bak" != "$bak2" -a -f "$bak" -a -f "$bak2"
agents_docs_install AGENTS.md "$WORK/r.AGENTS.md"
check "覆蓋後內容回到範本" cmp -s "$WORK/r.AGENTS.md" "$WEBOPS_BASE_DIR/AGENTS.md"
check "覆蓋後 status=same" test "$(agents_docs_status AGENTS.md "$WORK/r.AGENTS.md")" = same
check "檔案 mode 0644" test "$(stat -c %a "$WEBOPS_BASE_DIR/AGENTS.md")" = 644

# 特殊字元：base dir / username 含 & 與 /（bash 5.2 patsub_replacement 回歸）
SAVE_B="$WEBOPS_BASE_DIR"; SAVE_U="$WEBOPS_USERNAME"
WEBOPS_BASE_DIR="$WORK/a&b/c"; WEBOPS_USERNAME='u&/x'
agents_docs_render "$TPL/AGENTS.md.tpl" "$WORK/r.special"
check "特殊字元：base dir 含 & 正確替換" grep -qF "$WEBOPS_BASE_DIR" "$WORK/r.special"
check "特殊字元：username 含 & 正確替換" grep -qF "$WEBOPS_USERNAME" "$WORK/r.special"
check "特殊字元：無殘留佔位符" bash -c '! grep -q "{{" "$1"' _ "$WORK/r.special"
WEBOPS_BASE_DIR="$SAVE_B"; WEBOPS_USERNAME="$SAVE_U"

# 權限檢查
agents_docs_render "$TPL/AGENTS.md.tpl" "$WORK/r.AGENTS.md"
agents_docs_install AGENTS.md "$WORK/r.AGENTS.md"
check "perm_ok：0644 為真" agents_docs_perm_ok AGENTS.md
chmod 600 "$WEBOPS_BASE_DIR/AGENTS.md"
if [ "$(stat -c %a "$WEBOPS_BASE_DIR/AGENTS.md")" = 600 ]; then
    check "perm_ok：0600 為假" bash -c '! agents_docs_perm_ok AGENTS.md' 2>/dev/null || ! agents_docs_perm_ok AGENTS.md
    agents_docs_install AGENTS.md "$WORK/r.AGENTS.md"
    check "install 後權限修正為 644" agents_docs_perm_ok AGENTS.md
else
    echo "SKIP: 權限測試（檔案系統不支援 chmod）"
fi

# base dir 無多餘檔案
extra="$(cd "$WEBOPS_BASE_DIR" && find . -mindepth 1 -not -path './site-a' -not -path './site-a/*' -not -path './AGENTS.md' -not -path './CLAUDE.md')"
check "base dir 無多餘檔案" test -z "$extra"

# invalid：目錄 / symlink
rm -f "$WEBOPS_BASE_DIR/CLAUDE.md"; mkdir "$WEBOPS_BASE_DIR/CLAUDE.md"
check "目標是目錄 → invalid" test "$(agents_docs_status CLAUDE.md "$WORK/r.CLAUDE.md")" = invalid
rmdir "$WEBOPS_BASE_DIR/CLAUDE.md"; ln -s "$WORK/r.CLAUDE.md" "$WEBOPS_BASE_DIR/CLAUDE.md"
if [ -L "$WEBOPS_BASE_DIR/CLAUDE.md" ]; then check "目標是 symlink → invalid" test "$(agents_docs_status CLAUDE.md "$WORK/r.CLAUDE.md")" = invalid; else echo "SKIP: symlink（平台不支援）"; fi

# 範本衛生
for n in AGENTS.md CLAUDE.md; do
    check "$n.tpl 不含 easyai" bash -c '! grep -qi easyai "$1"' _ "$TPL/$n.tpl"
    check "$n.tpl 無以 ~ 開頭的行" bash -c '! grep -q "^~" "$1"' _ "$TPL/$n.tpl"
done

echo "---"
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
