#!/bin/bash
#
# site-mgr.sh — 已部署站點清單與管理（原生 whiptail TUI）
# 用法: sudo site-mgr
#
# 識別 webops 與 legacy 標籤：
#   # [webops-managed]    → 新版部署
#   # [EasyAI-Managed]    → 舊版部署（向前相容）
#   # [webops-protected]  → 人工維護的受保護站（只能檢視，不可刪除）
#
# 系統防呆：拒絕刪除 phpMyAdmin 站、PROTECTED（受保護）站、MANUAL（手動配置）站。
# 刪除後 nginx -t 失敗會把 conf 搬回原位。
#
set -e
set -o pipefail

LIB_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)/lib"
# shellcheck source=lib/common.sh
source "$LIB_DIR/common.sh"
WEBOPS_TUI_TITLE="webops › 站點管理"
# shellcheck source=lib/tui.sh
source "$LIB_DIR/tui.sh"
# shellcheck source=lib/sites.sh
source "$LIB_DIR/sites.sh"

require_root
tui_available || error "需要 whiptail（apt install -y whiptail）"

# .env 存在才載入（site-mgr 原本不需要 .env；這裡只為了讓 WEBOPS_NGINX_CONF_DIR 與 deploy-site 一致）
if [ -f "$(dirname "$(webops_dir)")/.env" ]; then
    load_env
fi
CONF_DIR="${WEBOPS_NGINX_CONF_DIR:-$CONF_DIR}"

BACKUP_DIR="$CONF_DIR/deleted_backups"

# get_tag / is_managed / is_protected / managed_label / detect_status /
# is_phpmyadmin_site / site_delete_guard / site_delete_conf 都在 lib/sites.sh

# === 主迴圈 ===
while true; do
    # 建構選單：每行 site
    declare -a items=()
    while IFS= read -r f; do
        [ -z "$f" ] && continue
        domain=$(basename "$f" .conf)
        label=$(managed_label "$f")
        if [ "$label" != "MANUAL" ] && [ "$label" != "PROTECTED" ]; then
            mode=$(get_tag "$f" "Mode")
            port=$(get_tag "$f" "Port")
            status=$(detect_status "$mode" "$port")
            items+=("$domain" "[$label] $mode${port:+:$port} $status")
        else
            items+=("$domain" "[$label] -")
        fi
    done < <(find "$CONF_DIR" -maxdepth 1 -type f -name '*.conf' 2>/dev/null | sort)

    if [ "${#items[@]}" -eq 0 ]; then
        tui_msg "目前 $CONF_DIR 內沒有 .conf 站點"
        exit 0
    fi

    items+=("__quit__" "離開")

    SEL=$(tui_menu "選擇站點（MANAGED*=舊版 [EasyAI-Managed]）" "${items[@]}") || exit 0
    [ "$SEL" = "__quit__" ] && exit 0

    conf_file="$CONF_DIR/$SEL.conf"

    ACTION=$(tui_menu "$SEL — 選擇動作" \
        "view"   "檢視 conf 內容" \
        "delete" "刪除（移到 deleted_backups）") || continue

    case "$ACTION" in
        view)
            content=$(cat "$conf_file")
            tui_scroll "$SEL" "$content"
            ;;
        delete)
            # 防呆：phpMyAdmin / PROTECTED / MANUAL（判斷在 lib/sites.sh site_delete_guard）
            guard=$(site_delete_guard "$SEL" "$conf_file")
            case "$guard" in
                phpmyadmin)
                    tui_msg "$SEL 看起來是 phpMyAdmin 站\n\nsite-mgr 拒絕刪除（系統防呆）。\n如真要移除，請手動處理 $conf_file"
                    continue ;;
                protected)
                    tui_msg "$SEL 為受保護站（PROTECTED，# [webops-protected]）\n\n這是人工維護的正式站，site-mgr 一律拒絕刪除。\n如確定要移除，請先人工處理 $conf_file"
                    continue ;;
                manual)
                    tui_msg "$SEL 為手動配置（MANUAL）\n\nsite-mgr 不刪除手動站；\n請手動編輯或刪除 $conf_file"
                    continue ;;
                missing)
                    tui_msg "找不到 $conf_file"
                    continue ;;
            esac

            # 二次確認：必須輸入完整網域
            confirm=$(tui_input "確認刪除 $SEL — 請輸入完整網域名稱以確認" "") || continue
            if [ "$confirm" != "$SEL" ]; then
                tui_msg "輸入「$confirm」不符，取消刪除"
                continue
            fi

            rc=0
            site_delete_conf "$SEL" "$conf_file" "$BACKUP_DIR" || rc=$?
            case "$rc" in
                0) tui_msg "✅ $SEL 已移除\n\n備份：$SITE_DELETE_BACKUP" ;;
                1) tui_msg "❌ nginx -t 失敗，已把 conf 搬回原位（未刪除）\n\n$SITE_DELETE_ERR" ;;
                2) tui_msg "$SEL 拒絕刪除（$SITE_DELETE_ERR）" ;;
                3) error "nginx -t 通過但 systemctl reload nginx 失敗；conf 已移到 $SITE_DELETE_BACKUP" ;;
                *) tui_msg "❌ 刪除失敗\n\n$SITE_DELETE_ERR" ;;
            esac
            ;;
    esac
done
