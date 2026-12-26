#!/bin/bash
# webops/lib/sites.sh — nginx 站點 conf 解析、狀態偵測、總覽渲染
# 此檔案僅供 source；假設 lib/common.sh 與 lib/domains.sh 已被 source。

# nginx 站點 conf 目錄。優先序：呼叫前已設的 CONF_DIR（既有覆寫方式）> WEBOPS_NGINX_CONF_DIR > 預設。
# 注意：本檔若在 load_env 之前被 source，.env 內的 WEBOPS_NGINX_CONF_DIR 此時尚未載入；
# 呼叫端在 load_env 後應以 CONF_DIR="${WEBOPS_NGINX_CONF_DIR:-$CONF_DIR}" 重新套用。
CONF_DIR="${CONF_DIR:-${WEBOPS_NGINX_CONF_DIR:-/etc/nginx/conf.d}}"

# === 標頭 / 標籤判讀 ===

# 從 conf 標頭取值（# [Key: value]）
# 找不到 tag 時輸出空字串並 return 0：呼叫端多在 set -e + pipefail 下做 var=$(get_tag ...)，
# 若沿用 grep 的非零退出碼，任何缺 tag 的 conf（例如外部工具產生、標頭不完整）會讓整支腳本無聲閃退。
get_tag() {
    local conf="$1" key="$2"
    { grep -m1 "^# \[$key: " "$conf" 2>/dev/null || true; } | sed -E "s/^# \[$key: (.*)\]$/\1/"
}

# 是否為 webops（新）或 [EasyAI-Managed]（舊）標籤管理
is_managed() {
    grep -qE '^# \[(webops-managed|EasyAI-Managed)\]' "$1" 2>/dev/null
}

# 是否為人工維護、受保護的站（# [webops-protected]）；只用在 if / && 條件中
is_protected() {
    grep -qE '^# \[webops-protected\]' "$1" 2>/dev/null
}

# 顯示用標籤：PROTECTED（受保護）/ MANAGED（新）/ MANAGED*（舊版相容）/ MANUAL（手動配置）
# 同時有 managed 與 protected 標籤時以 PROTECTED 為準。
managed_label() {
    local conf="$1"
    if is_protected "$conf"; then
        echo "PROTECTED"
    elif grep -q '^# \[webops-managed\]' "$conf" 2>/dev/null; then
        echo "MANAGED"
    elif grep -q '^# \[EasyAI-Managed\]' "$conf" 2>/dev/null; then
        echo "MANAGED*"
    else
        echo "MANUAL"
    fi
}

# conf 的 server_name 是否含與 domain 完全相同的名稱（大小寫不分）。
# 忽略 # 註解；指令可跨多行、可有多個 server 區塊。萬用字元（*.x / .x）與 regex（~ 開頭）不算符合。
# 注意：一律用字串 == 比對，不用 regex（避免 . 被當萬用字元）。
conf_server_name_has() {
    local conf="$1" domain="$2"
    awk -v d="$domain" -v q="'" '
        BEGIN { d = tolower(d); found = 0 }
        {
            # 去掉 # 註解，但引號內的 # 不算（例如 add_header X "a#b";），否則分號被吃掉、下一個指令會黏進來
            line = $0; out = ""; inq = ""
            for (k = 1; k <= length(line); k++) {
                ch = substr(line, k, 1)
                if (inq != "") { if (ch == inq) inq = ""; out = out ch; continue }
                if (ch == "\"" || ch == q) { inq = ch; out = out ch; continue }
                if (ch == "#") break
                out = out ch
            }
            buf = buf " " out
        }
        END {
            gsub(/[\t\r]/, " ", buf)
            n = split(buf, stmts, /[;{}]/)
            for (i = 1; i <= n && !found; i++) {
                m = split(stmts[i], tok, / +/)
                first = 0
                for (j = 1; j <= m; j++) {
                    if (tok[j] == "") continue
                    if (!first) { first = 1; if (tok[j] != "server_name") break; continue }
                    t = tok[j]
                    if (substr(t, 1, 1) == "\"" || substr(t, 1, 1) == q) t = substr(t, 2)
                    c = substr(t, length(t), 1)
                    if (c == "\"" || c == q) t = substr(t, 1, length(t) - 1)
                    if (substr(t, 1, 1) == "~" || substr(t, 1, 1) == "." || index(t, "*") > 0) continue
                    if (tolower(t) == d) { found = 1; break }
                }
            }
            exit found ? 0 : 1
        }
    ' "$conf" 2>/dev/null
}

# 回傳保護 domain 的 conf 路徑（stdout；沒有則輸出空字串）。一律 return 0，呼叫端用 [ -n "$p" ] 判斷。
# 條件：(a) $CONF_DIR/<domain>.conf 帶 # [webops-protected]；或
#       (b) 任一帶保護標籤的 conf，其 server_name 有與 domain 完全相同的名稱。
find_protecting_conf() {
    local domain="$1" self f
    self="$CONF_DIR/$domain.conf"
    if [ -f "$self" ] && is_protected "$self"; then
        printf '%s\n' "$self"
        return 0
    fi
    while IFS= read -r f; do
        [ -z "$f" ] && continue
        if is_protected "$f" && conf_server_name_has "$f" "$domain"; then
            printf '%s\n' "$f"
            return 0
        fi
    # 含 symlink：nginx 的 include 會讀 symlink 掛進來的 conf，保護也要涵蓋
    done < <(find "$CONF_DIR" -maxdepth 1 -name '*.conf' \( -type f -o -type l \) 2>/dev/null | sort)
    return 0
}

# 輸出 conf 內第一個非註解 `fastcgi_pass unix:<路徑>;` 的路徑（供重新部署沿用）。
# 讀不到，或路徑不是單純的絕對路徑（含空白、引號、變數）→ 輸出空字串。一律 return 0。
conf_fastcgi_sock() {
    local sock
    sock=$(awk '
        {
            line = $0
            if (match(line, /(^|[ \t;{}])#/)) line = substr(line, 1, RSTART + RLENGTH - 2)
            if (match(line, /(^|[ \t;{}])fastcgi_pass[ \t]+unix:[^;]*;/)) {
                s = substr(line, RSTART, RLENGTH)
                sub(/^.*unix:/, "", s)
                sub(/[ \t]*;$/, "", s)
                print s
                exit
            }
        }
    ' "$1" 2>/dev/null) || true
    if [[ "$sock" =~ ^/[^[:space:]\$\"\']+$ ]]; then
        printf '%s\n' "$sock"
    fi
    return 0
}

# === 刪除（site-mgr 用；抽出來以便測試） ===

is_phpmyadmin_site() {
    local domain="$1" conf="$2"
    echo "$domain" | grep -qiE 'phpmyadmin' \
        || grep -qE '/var/www/html/phpmyadmin' "$conf" 2>/dev/null
}

# 刪除守門：輸出拒絕原因 phpmyadmin / protected / manual / missing，可刪則輸出空字串。一律 return 0。
# 順序：PROTECTED 必須早於 MANUAL（受保護站可能同時帶 managed 標籤）。
site_delete_guard() {
    local domain="$1" conf="$2"
    if [ ! -f "$conf" ]; then echo "missing"
    elif is_phpmyadmin_site "$domain" "$conf"; then echo "phpmyadmin"
    elif is_protected "$conf"; then echo "protected"
    elif ! is_managed "$conf"; then echo "manual"
    fi
    return 0
}

# 把 conf 移到 backup_dir，nginx -t 成功才 reload；失敗把 conf 搬回原位。
# 用法: site_delete_conf <domain> <conf> <backup_dir>
# 回傳: 0 成功（SITE_DELETE_BACKUP=備份路徑）
#       1 nginx -t 失敗，conf 已搬回原位（SITE_DELETE_ERR=nginx -t 輸出）
#       2 守門拒絕（SITE_DELETE_ERR=原因代碼），什麼都沒動
#       3 nginx -t 通過但 reload 失敗（conf 已移到備份）
#       4 搬移或還原失敗（SITE_DELETE_ERR 說明）
site_delete_conf() {
    local domain="$1" conf="$2" backup_dir="$3" reason log bak
    SITE_DELETE_BACKUP=""; SITE_DELETE_ERR=""
    reason=$(site_delete_guard "$domain" "$conf")
    if [ -n "$reason" ]; then
        SITE_DELETE_ERR="$reason"
        return 2
    fi
    mkdir -p "$backup_dir" || { SITE_DELETE_ERR="無法建立 $backup_dir"; return 4; }
    bak="$backup_dir/$domain.conf.bak.$(date +%Y%m%d%H%M%S)"
    mv "$conf" "$bak" || { SITE_DELETE_ERR="無法移動 $conf"; return 4; }

    log=$(mktemp) || { mv "$bak" "$conf"; SITE_DELETE_ERR="mktemp 失敗，已還原"; return 4; }
    if nginx -t >"$log" 2>&1; then
        rm -f "$log"
        SITE_DELETE_BACKUP="$bak"
        systemctl reload nginx || return 3
        return 0
    fi
    SITE_DELETE_ERR=$(cat "$log")
    rm -f "$log"
    if ! mv "$bak" "$conf"; then
        SITE_DELETE_ERR="$SITE_DELETE_ERR

（還原失敗：請手動把 $bak 搬回 $conf）"
        return 4
    fi
    return 1
}

# 站點 runtime 狀態判讀（heuristic）
detect_status() {
    local mode="$1" port="$2"
    if [ -n "$port" ] && [ "$port" != "-" ]; then
        if ss -tuln 2>/dev/null | grep -q ":$port "; then
            echo "Online($port)"
        else
            echo "Down($port)"
        fi
    elif [ "$mode" = "laravel" ]; then
        echo "Laravel"
    elif [ "$mode" = "php" ]; then
        echo "PHP"
    elif [ "$mode" = "wordpress" ]; then
        echo "WordPress"
    else
        echo "-"
    fi
}

# === 站點列表 ===

# 列出某主網域的所有子網域 conf（含 main 自身）
# 輸出格式: <domain>\t<conf-path>
list_subdomains_for() {
    local main="$1"
    find "$CONF_DIR" -maxdepth 1 -type f -name '*.conf' 2>/dev/null \
        | while IFS= read -r f; do
            local d
            d=$(basename "$f" .conf)
            if [ "$d" = "$main" ] || [[ "$d" == *".$main" ]]; then
                printf '%s\t%s\n' "$d" "$f"
            fi
        done
}

# 列出所有 nginx confs 全路徑
list_all_confs() {
    find "$CONF_DIR" -maxdepth 1 -type f -name '*.conf' 2>/dev/null | sort
}

# === 網站一覽渲染（給 webops 主選單 overview 用） ===
render_overview() {
    local out=""
    local registered_mains
    registered_mains=$(domains_list_names)

    if [ -z "$registered_mains" ]; then
        echo -e "尚未註冊任何主網域。\n請到「進階模式 › Cloudflare / 網域 › 加主網域」加入第一筆。"
        return
    fi

    declare -A claimed_confs=()

    while IFS= read -r main; do
        [ -z "$main" ] && continue
        local zid zid_short
        # 主動 resolve（含 cache → API auto-discover），結果寫回 cache 後續無延遲
        zid=$(domains_resolve_zone_id "$main" 2>/dev/null || true)
        if [ -n "$zid" ]; then
            zid_short="${zid:0:4}..${zid: -1}"
        else
            zid_short="? (token 缺 Zone:Read 或網路失敗)"
        fi

        out+="🌐 $main  (zone: $zid_short)\n"

        local subs
        subs=$(list_subdomains_for "$main")
        if [ -z "$subs" ]; then
            out+="   └─ （尚無子網域 nginx 設定）\n"
        else
            local lines
            lines=$(echo "$subs" | wc -l)
            local n=0
            while IFS=$'\t' read -r d f; do
                [ -z "$d" ] && continue
                claimed_confs["$f"]=1
                n=$((n+1))
                local prefix="├─"
                [ "$n" = "$lines" ] && prefix="└─"

                local label mode port status
                label=$(managed_label "$f")
                if [ "$label" != "MANUAL" ] && [ "$label" != "PROTECTED" ]; then
                    mode=$(get_tag "$f" "Mode")
                    port=$(get_tag "$f" "Port")
                    status=$(detect_status "$mode" "$port")
                    out+="   $prefix $d   [$label]  $mode${port:+:$port}   $status\n"
                else
                    out+="   $prefix $d   [$label]  -\n"
                fi
            done <<< "$subs"
        fi
        out+="\n"
    done <<< "$registered_mains"

    local unreg=""
    while IFS= read -r f; do
        [ -z "$f" ] && continue
        if [ -z "${claimed_confs[$f]:-}" ]; then
            local d label
            d=$(basename "$f" .conf)
            label=$(managed_label "$f")
            unreg+="   └─ $d   [$label]\n"
        fi
    done < <(list_all_confs)

    if [ -n "$unreg" ]; then
        out+="⚠️  未註冊（在 nginx 但不在 domains.conf）\n$unreg"
    fi

    echo -e "$out"
}
