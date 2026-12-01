#!/bin/bash
#
# agents_docs.sh — public_html 共用層 AI 代理規範（AGENTS.md / CLAUDE.md）部署邏輯
# 只供 source；不含任何 whiptail / tui_* 呼叫（TUI 流程在 advanced.sh）。
# 需先 source: common.sh（webops_dir）並呼叫 apply_webops_defaults（WEBOPS_BASE_DIR / WEBOPS_USERNAME）。
# 注意：呼叫端多為 set -e + pipefail；diff/cmp 一律放在 if 或 || true 內。
#

AGENTS_DOCS_NAMES=("AGENTS.md" "CLAUDE.md")

# 範本目錄（env WEBOPS_AGENTS_TPL_DIR 可覆寫，供測試）
agents_docs_template_dir() {
    echo "${WEBOPS_AGENTS_TPL_DIR:-$(webops_dir)/templates/public_html}"
}

# 備份目錄（位於 base dir 之外；env WEBOPS_AGENTS_BACKUP_DIR 可覆寫）
agents_docs_backup_dir() {
    echo "${WEBOPS_AGENTS_BACKUP_DIR:-$(dirname "$WEBOPS_BASE_DIR")/ops-backups/public_html}"
}

# agents_docs_render <tpl> <out>
# 以 bash 字串替換（避開 sed 分隔符 / & 問題）；結尾換行原樣保留。
agents_docs_render() {
    local tpl="$1" out="$2" content
    [ -f "$tpl" ] || { echo "找不到範本：$tpl" >&2; return 1; }
    content="$(cat "$tpl"; printf x)"
    content="${content%x}"
    local b="$WEBOPS_BASE_DIR" u="$WEBOPS_USERNAME" pb='{{BASE_DIR}}' pu='{{USERNAME}}'
    # 替換值與樣式都加引號：避免 bash 5.2 patsub_replacement 把 & 展開成匹配文字
    content="${content//"$pb"/"$b"}"
    content="${content//"$pu"/"$u"}"
    printf '%s' "$content" > "$out"
}

# agents_docs_status <name> [rendered]  → missing / same / differs / invalid
# 有給 rendered 才比對內容；未給時存在的一般檔視為 differs。
agents_docs_status() {
    local name="$1" rendered="${2:-}" target="$WEBOPS_BASE_DIR/$1"
    if [ -L "$target" ]; then echo invalid; return 0; fi
    if [ ! -e "$target" ]; then echo missing; return 0; fi
    if [ ! -f "$target" ]; then echo invalid; return 0; fi
    if [ -n "$rendered" ] && cmp -s "$target" "$rendered"; then
        echo same
    else
        echo differs
    fi
}

# agents_docs_backup <name> → 印出備份路徑
agents_docs_backup() {
    local name="$1" src="$WEBOPS_BASE_DIR/$1" dir dest ts n=1
    dir="$(agents_docs_backup_dir)"
    mkdir -p "$dir"
    chmod 700 "$dir"
    ts="$(date +%Y%m%d%H%M)"
    dest="$dir/$name.bak.$ts"
    while [ -e "$dest" ]; do
        dest="$dir/$name.bak.$ts-$(date +%S)-$n"
        n=$((n + 1))
    done
    cp -p -- "$src" "$dest"
    echo "$dest"
}

# agents_docs_install <name> <rendered>
# root：owner root:root（共用層規範由 root 管，代理以 svc-app 身分唯讀）；非 root（測試）不帶 -o/-g
agents_docs_install() {
    local name="$1" rendered="$2" target="$WEBOPS_BASE_DIR/$1"
    if [ "$(id -u)" -eq 0 ]; then
        install -m 0644 -o root -g root -- "$rendered" "$target"
    else
        install -m 0644 -- "$rendered" "$target"
    fi
}

# agents_docs_perm_ok <name> → 0 表示 mode 為 644（且 root 執行時 owner 為 root:root）
agents_docs_perm_ok() {
    local target="$WEBOPS_BASE_DIR/$1" info
    info="$(stat -c '%a %U:%G' "$target" 2>/dev/null)" || return 1
    [ "${info%% *}" = 644 ] || return 1
    if [ "$(id -u)" -eq 0 ]; then
        [ "${info#* }" = "root:root" ] || return 1
    fi
    return 0
}
