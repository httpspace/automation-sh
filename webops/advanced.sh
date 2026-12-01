#!/bin/bash
#
# advanced.sh — webops 進階模式（whiptail TUI）
# 依類別分組：Cloudflare/網域、Nginx/站點、SSL 憑證、資料庫、GitHub Deploy Key。
# 用法: sudo advanced（透過 webops 主選單「進階模式 ▸」，或直接 CLI 呼叫）
# 每個子選單最後一項固定為 back（‹ 返回進階模式）；動作做完回到該子選單，不直接跳回頂層。
#
set -e
set -o pipefail

LIB_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)/lib"
# shellcheck source=lib/common.sh
source "$LIB_DIR/common.sh"
WEBOPS_TUI_TITLE="webops › 進階模式"
# shellcheck source=lib/tui.sh
source "$LIB_DIR/tui.sh"
# shellcheck source=lib/domains.sh
source "$LIB_DIR/domains.sh"
# shellcheck source=lib/cf.sh
source "$LIB_DIR/cf.sh"
# shellcheck source=lib/ssl.sh
source "$LIB_DIR/ssl.sh"
# shellcheck source=lib/flows.sh
source "$LIB_DIR/flows.sh"
# shellcheck source=lib/agents_docs.sh
source "$LIB_DIR/agents_docs.sh"

require_root
load_env
apply_webops_defaults
tui_available || error "需要 whiptail（apt install -y whiptail）"

WEBOPS_DIR="$(webops_dir)"
REPO_DIR="$(dirname "$WEBOPS_DIR")"

# 把 CF DNS records JSON 轉成 tui_checklist 用的 (id, label, OFF) 三元組陣列
# 用法: mapfile 風格 → while IFS=$'\t' read -r rid rlabel rstate; do items+=(...); done < <(build_rm_items "$json")
build_rm_items() {
    local json="$1"
    echo "$json" | jq -r '.result[] | "\(.id)\t\(.name) (\(.type) → \(.content))\tOFF"'
}

# === ☁ Cloudflare / 網域 ===
menu_cf() {
    while true; do
        CHOICE=$(tui_nav_menu "進階模式 › Cloudflare / 網域" "返回" "主網域與 DNS 管理" \
            "add-main"  "加主網域" \
            "rm-main"   "移除主網域註冊" \
            "show-conf" "顯示 domains.conf" \
            "add-sub"   "加子網域（並部署）" \
            "rm-sub"    "刪除子網域 (CF DNS)" \
            "list-zone" "列 CF zone DNS 記錄" \
            "back"      "‹ 返回進階模式") || return 0

        case "$CHOICE" in
            add-main)
                DOMAIN=$(tui_input "主網域（例如 example.com）") || continue
                [ -z "$DOMAIN" ] && continue
                if domains_exists "$DOMAIN"; then
                    tui_msg "$DOMAIN 已存在於 domains.conf"
                    continue
                fi
                ZID=$(tui_input "Cloudflare zone_id（可留空 → 用 .env 的 CF_Token 自動探查；token 需有 Zone:Zone:Read）" "") || continue
                NOTE=$(tui_input "備註（用途，可留空）" "") || continue

                domains_add "$DOMAIN" "$ZID" "$NOTE"

                if [ -z "$ZID" ]; then
                    if discovered=$(domains_resolve_zone_id "$DOMAIN" 2>/dev/null); then
                        tui_msg "✅ 已加入 $DOMAIN\n\nzone_id auto-discover 成功：${discovered:0:8}..（已快取）\n來源：.env 的 CF_Token"
                    else
                        tui_msg "✅ 已加入 $DOMAIN（zone_id 留空）\n\n⚠️  Auto-discover 失敗 — 請確認 .env 的 CF_Token 有 Zone:Zone:Read 權限，或手動編輯 domains.conf 補上 zone_id"
                    fi
                else
                    tui_msg "✅ 已加入 $DOMAIN"
                fi
                ;;

            rm-main)
                domains_require_conf
                MAIN=$(tui_pick_domain) || continue
                tui_yesno "從 domains.conf 移除 $MAIN？\n\n（不會影響 Cloudflare 上的資料；只是 webops 不再認識這個主網域）" || continue
                domains_remove "$MAIN"
                tui_msg "✅ 已從 domains.conf 移除 $MAIN"
                ;;

            show-conf)
                f=$(domains_conf_path)
                if [ -f "$f" ]; then
                    content=$(cat "$f")
                    tui_scroll "domains.conf" "$content"
                else
                    tui_msg "尚未建立 domains.conf"
                fi
                ;;

            add-sub)
                flow_add_sub
                ;;

            rm-sub)
                domains_require_conf
                MAIN=$(tui_pick_domain) || continue
                ZID=$(domains_resolve_zone_id "$MAIN") || {
                    tui_msg "❌ 找不到 $MAIN 的 zone_id\n（domains.conf 未填且 auto-discover 失敗）"
                    continue
                }

                command -v jq >/dev/null 2>&1 || { tui_msg "需要 jq（apt install -y jq）"; continue; }

                resp=$(cf_list_records "$ZID" 2>/dev/null) || {
                    tui_msg "❌ Cloudflare API 連線失敗"
                    continue
                }

                if [ "$(echo "$resp" | jq -r '.success')" != "true" ]; then
                    tui_msg "❌ Cloudflare 查詢失敗"
                    continue
                fi

                total=$(cf_records_count "$resp")
                if [ "$total" = "0" ]; then
                    tui_msg "$MAIN zone 內沒有 DNS 記錄。"
                    continue
                fi

                mapfile -t ips < <(webops_server_ips)
                show_all=0
                filtered="$resp"
                title="全部記錄（$total 筆）"
                if [ "${#ips[@]}" -eq 0 ]; then
                    tui_msg "⚠️ 無法取得本機 IP，改為顯示全部記錄。"
                    show_all=1
                elif ! filtered=$(cf_filter_host_records "$resp" "${ips[@]}"); then
                    tui_msg "⚠️ 過濾失敗，顯示全部記錄。"
                    show_all=1
                    filtered="$resp"
                else
                    shown=$(cf_records_count "$filtered")
                    title="僅顯示指向本機 ${ips[*]} 的記錄（$shown / $total）"
                fi

                declare -a items=()
                while IFS=$'\t' read -r rid rlabel rstate; do
                    [ -z "$rid" ] && continue
                    items+=("$rid" "$rlabel" "$rstate")
                done < <(build_rm_items "$filtered")

                if [ "$show_all" -eq 0 ]; then
                    hidden=$((total - shown))
                    items+=("__SHOW_ALL__" "⋯ 顯示全部 $total 筆（含其他主機 $hidden 筆）" "OFF")
                fi

                SELECTED=$(tui_checklist "$title" "${items[@]}") || continue
                [ -z "$SELECTED" ] && continue

                # whiptail checklist 回傳是同一行、空白分隔的 "id1" "id2" ...；
                # 先轉每行一個 token 再比對，避免與其他勾選同時出現時漏判。
                if printf '%s\n' "$SELECTED" | tr -d '"' | tr ' ' '\n' | grep -qx "__SHOW_ALL__"; then
                    declare -a items=()
                    while IFS=$'\t' read -r rid rlabel rstate; do
                        [ -z "$rid" ] && continue
                        items+=("$rid" "$rlabel" "$rstate")
                    done < <(build_rm_items "$resp")
                    SELECTED=$(tui_checklist "全部記錄（$total 筆）" "${items[@]}") || continue
                    [ -z "$SELECTED" ] && continue
                fi

                # 刪除迴圈前防呆：即便 __SHOW_ALL__ 混在勾選裡也濾掉，不當成記錄 id 處理
                SELECTED=$(printf '%s\n' "$SELECTED" | tr -d '"' | tr ' ' '\n' | grep -v '^__SHOW_ALL__$' | grep -v '^$' || true)
                [ -z "$SELECTED" ] && continue

                # id → label 對照，確認框顯示 name (type → content) 而非只列 id
                declare -A id_label=()
                while IFS=$'\t' read -r rid rlabel rstate; do
                    [ -z "$rid" ] && continue
                    id_label["$rid"]="$rlabel"
                done < <(build_rm_items "$resp")

                confirm_list=""
                for rid in $SELECTED; do
                    confirm_list+="${id_label[$rid]:-$rid}"$'\n'
                done
                tui_yesno "確認刪除以下記錄？\n\n$confirm_list" || continue

                ok_cnt=0; fail_cnt=0; fail_list=""
                for rid in $SELECTED; do
                    del_resp=$(cf_delete_record "$ZID" "$rid" 2>/dev/null || true)
                    if [ "$(echo "$del_resp" | jq -r '.success' 2>/dev/null || true)" = "true" ]; then
                        ok_cnt=$((ok_cnt + 1))
                    else
                        fail_cnt=$((fail_cnt + 1))
                        fail_list+="${id_label[$rid]:-$rid} (id=$rid)"$'\n'
                    fi
                done
                if [ "$fail_cnt" -eq 0 ]; then
                    tui_msg "✅ 成功 $ok_cnt 筆、失敗 0 筆"
                else
                    tui_msg "⚠️ 成功 $ok_cnt 筆、失敗 $fail_cnt 筆\n\n失敗清單：\n$fail_list"
                fi
                ;;

            list-zone)
                domains_require_conf
                MAIN=$(tui_pick_domain) || continue
                content=$("$WEBOPS_DIR/cf-dns.sh" ls "$MAIN" 2>&1 || true)
                tui_scroll "$MAIN — DNS 記錄" "$content"
                ;;

            back) return 0 ;;
        esac
    done
}

# AI 代理規範：把範本部署到 $WEBOPS_BASE_DIR（先備份、看 diff、確認後覆蓋）
flow_agents_docs() {
    local tmp_dir rc=0
    [ -d "$WEBOPS_BASE_DIR" ] || { tui_msg "❌ 找不到 base dir：$WEBOPS_BASE_DIR"; return 0; }
    tmp_dir="$(mktemp -d)"
    _flow_agents_docs_inner "$tmp_dir" || rc=$?
    rm -rf "$tmp_dir"
    return "$rc"
}
_flow_agents_docs_inner() {
    local tmp_dir="$1" name rendered st diff_out bak
    local tpl_dir
    tpl_dir="$(agents_docs_template_dir)"
    declare -A rendered_of=() action_of=()
    local todo=""

    for name in "${AGENTS_DOCS_NAMES[@]}"; do
        rendered="$tmp_dir/$name"
        if ! agents_docs_render "$tpl_dir/$name.tpl" "$rendered"; then
            tui_msg "❌ 無法產生 $name（範本缺失？）"
            return 0
        fi
        rendered_of[$name]="$rendered"
        st="$(agents_docs_status "$name" "$rendered")"
        case "$st" in
            missing)
                action_of[$name]="new"
                todo+="  新建  $WEBOPS_BASE_DIR/$name"$'\n'
                ;;
            same)
                if agents_docs_perm_ok "$name"; then
                    action_of[$name]="same"
                else
                    action_of[$name]="fixperm"
                    todo+="  修正權限（內容相同）  $WEBOPS_BASE_DIR/$name"$'\n'
                fi
                ;;
            differs)
                diff_out="$(diff -u "$WEBOPS_BASE_DIR/$name" "$rendered" || true)"
                tui_scroll "$name 差異（- 現有 / + 新版）" "$diff_out"
                if tui_yesno "$name 與新版不同。\n\n是否先備份再覆蓋？"; then
                    action_of[$name]="overwrite"
                    todo+="  覆蓋（先備份）  $WEBOPS_BASE_DIR/$name"$'\n'
                else
                    action_of[$name]="skip"
                fi
                ;;
            *)
                action_of[$name]="invalid"
                tui_msg "❌ $WEBOPS_BASE_DIR/$name 不是一般檔案（目錄或 symlink），拒絕處理，請手動檢查。"
                ;;
        esac
    done

    if [ -z "$todo" ]; then
        local summary="沒有需要變更的檔案：\n"
        for name in "${AGENTS_DOCS_NAMES[@]}"; do
            summary+="\n  $name：${action_of[$name]}"
        done
        tui_msg "$summary"
        return 0
    fi

    if ! tui_yesno "將執行以下動作：\n\n$todo\n檔案 owner 為 root、mode 0644。確定？"; then
        return 0
    fi

    local summary=""
    for name in "${AGENTS_DOCS_NAMES[@]}"; do
        case "${action_of[$name]}" in
            new)
                if agents_docs_install "$name" "${rendered_of[$name]}"; then
                    summary+="✅ $name：已新建\n"
                else
                    summary+="❌ $name：失敗（安裝失敗）\n"
                fi
                ;;
            overwrite)
                if ! bak="$(agents_docs_backup "$name")"; then
                    summary+="❌ $name：失敗（備份失敗，未覆蓋）\n"
                elif agents_docs_install "$name" "${rendered_of[$name]}"; then
                    summary+="✅ $name：已覆蓋，備份 $bak\n"
                else
                    summary+="❌ $name：失敗（覆蓋失敗，原檔未動；備份 $bak）\n"
                fi
                ;;
            fixperm)
                if agents_docs_install "$name" "${rendered_of[$name]}"; then
                    summary+="✅ $name：權限已修正（內容相同，未備份）\n"
                else
                    summary+="❌ $name：失敗（權限修正失敗）\n"
                fi
                ;;
            same)    summary+="⏭ $name：已是最新\n" ;;
            skip)    summary+="⏭ $name：略過（未覆蓋）\n" ;;
            invalid) summary+="❌ $name：略過（非一般檔案）\n" ;;
        esac
    done
    summary+="\n還原：cp <備份路徑> $WEBOPS_BASE_DIR/<檔名>"
    tui_msg "$summary"
}

# === 🌐 Nginx / 站點 ===
menu_nginx() {
    while true; do
        CHOICE=$(tui_nav_menu "進階模式 › Nginx / 站點" "返回" "站點與 Nginx 控制" \
            "site"    "站點管理 (檢視 / 刪除)" \
            "test"    "Test（nginx -t）" \
            "reload"  "Reload（軟重載）" \
            "restart" "Restart（硬重啟）" \
            "agents"  "AI 代理規範（public_html 的 AGENTS.md / CLAUDE.md）" \
            "back"    "‹ 返回進階模式") || return 0

        case "$CHOICE" in
            site)
                "$WEBOPS_DIR/site-mgr.sh"
                ;;

            agents)
                flow_agents_docs
                ;;

            test|reload|restart)
                tui_run_with_log "Nginx $CHOICE" "$WEBOPS_DIR/nginx-ctl.sh" "$CHOICE"
                ;;

            back) return 0 ;;
        esac
    done
}

# === 🔒 SSL 憑證 ===
menu_ssl() {
    while true; do
        CHOICE=$(tui_nav_menu "進階模式 › SSL 憑證" "返回" "wildcard 憑證與 acme.sh" \
            "ssl"  "簽發 / 更新 wildcard SSL 憑證" \
            "acme" "重設 acme.sh / 刷新 CF token" \
            "back" "‹ 返回進階模式") || return 0

        case "$CHOICE" in
            ssl)
                # 清單頂端固定一項「輸入新主網域」，不必先到「加主網域」註冊才能簽
                declare -a ssl_items=("__new__" "✚ 輸入新主網域（尚未註冊）")
                while IFS= read -r d; do
                    [ -z "$d" ] && continue
                    ssl_items+=("$d" "$(domains_get_note "$d")")
                done < <(domains_list_names)

                MAIN=$(tui_menu "選擇要簽發 wildcard SSL 的主網域" "${ssl_items[@]}") || continue

                if [ "$MAIN" = "__new__" ]; then
                    MAIN=$(tui_input "新主網域（例如 example.com；會簽 example.com 與 *.example.com）" "") || continue
                    MAIN="${MAIN,,}"
                    if ! [[ "$MAIN" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]]; then
                        tui_msg "❌ 主網域格式無效：$MAIN"
                        continue
                    fi
                    if domains_exists "$MAIN"; then
                        tui_msg "$MAIN 其實已在 domains.conf 註冊，直接進入簽發流程。"
                    elif tui_yesno "同時把 $MAIN 註冊到 domains.conf？\n\n（建議是；之後加子網域、部署站點都要用到。\nzone_id 留空由 CF_Token 自動探查）"; then
                        NOTE=$(tui_input "備註（用途，可留空）" "") || NOTE=""
                        domains_add "$MAIN" "" "$NOTE"
                    fi
                fi

                ssl_issue_flow "$MAIN" || true
                ;;

            acme)
                tui_yesno "重跑 install_acme.sh？\n\n會用 .env 的 CF_Token 同步到 /root/.acme.sh/account.conf。\nacme.sh 已裝會跳過 curl 安裝，只更新 token。" \
                    && tui_run_with_log "重設 acme.sh / 刷新 CF token" "$REPO_DIR/install_acme.sh"
                ;;

            back) return 0 ;;
        esac
    done
}

# === 🗄 資料庫 ===
menu_db() {
    while true; do
        CHOICE=$(tui_nav_menu "進階模式 › 資料庫" "返回" "資料庫備份" \
            "backup" "立刻執行資料庫備份" \
            "back"   "‹ 返回進階模式") || return 0

        case "$CHOICE" in
            backup)
                tui_yesno "立刻執行 backup_databases.sh？\n\n會依 .env 的 BACKUP_DBS 設定備份到 BACKUP_DIR。" \
                    && tui_run_with_log "資料庫備份" "$REPO_DIR/backup_databases.sh"
                ;;

            back) return 0 ;;
        esac
    done
}

# === 頂層 ===
if [ -n "${WEBOPS_NAV:-}" ]; then
    TOP_BACK_LABEL="‹ 回主選單"; TOP_CANCEL="返回"
else
    # 直接以 CLI（advanced）執行：沒有上一層，顯示「離開」
    TOP_BACK_LABEL="✕ 離開"; TOP_CANCEL="離開"
fi
while true; do
    CHOICE=$(tui_nav_menu "進階模式" "$TOP_CANCEL" "選擇類別" \
        "cf"       "☁ Cloudflare / 網域 ▸" \
        "nginx"    "🌐 Nginx / 站點 ▸" \
        "ssl"      "🔒 SSL 憑證 ▸" \
        "db"       "🗄 資料庫 ▸" \
        "repo-key" "🔑 GitHub Deploy Key ▸" \
        "back"     "$TOP_BACK_LABEL") || exit 0

    case "$CHOICE" in
        cf)       menu_cf ;;
        nginx)    menu_nginx ;;
        ssl)      menu_ssl ;;
        db)       menu_db ;;
        repo-key)
            "$WEBOPS_DIR/repo-key.sh"
            ;;
        back) exit 0 ;;
    esac
done
