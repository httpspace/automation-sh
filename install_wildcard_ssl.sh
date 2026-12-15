#!/bin/bash
#
# install_wildcard_ssl.sh — 簽發並安裝萬用字元 SSL 憑證
# 用法: sudo ./install_wildcard_ssl.sh <yourdomain.com> [--rsa|--ecc] [--force] [--ca letsencrypt|buypass|letsencrypt_test]
#

set -e

# === 顏色設定 ===
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

info()  { echo -e "${GREEN}[INFO]${NC} $1"; }
warn()  { echo -e "${YELLOW}[WARN]${NC} $1"; }
error() { echo -e "${RED}[ERROR]${NC} $1"; exit 1; }

# === 檢查 Root 權限 ===
if [ "$EUID" -ne 0 ]; then
  error "請使用 sudo 或 root 執行此腳本"
fi

# === 1. 處理網域參數 ===
DOMAIN=$1

if [ -z "$DOMAIN" ]; then
    echo -e "${YELLOW}用法:${NC} sudo $0 <yourdomain.com> [--rsa|--ecc] [--force] [--ca letsencrypt|buypass|letsencrypt_test]"
    error "未提供網域參數！請重新輸入。"
fi

# === 1b. 處理選擇性旗標 (--rsa / --ecc / --force / --ca) ===
KEY_TYPE="ecc"          # 預設 ECC，維持向下相容
FORCE_FLAG=""
CA="letsencrypt"        # 預設 Let's Encrypt（明確指定，避免吃到 account.conf 殘留的 ZeroSSL 預設值）
shift                   # 移除已處理的 $1 (domain)
while [ $# -gt 0 ]; do
    case "$1" in
        --rsa)    KEY_TYPE="rsa" ;;
        --ecc)    KEY_TYPE="ecc" ;;
        --force)  FORCE_FLAG="--force" ;;
        # 先確認還有後續參數再 shift，否則 set -e 下對空參數 shift 會讓腳本中止
        --ca)     [ $# -lt 2 ] && error "--ca 需指定憑證商（letsencrypt / buypass / letsencrypt_test）"; shift; CA="$1" ;;
        --ca=*)   CA="${1#*=}" ;;
        *)        error "未知參數: $1（支援 --rsa / --ecc / --force / --ca <provider>）" ;;
    esac
    shift
done

# 驗證憑證商（僅支援免 EAB 的 CA；ZeroSSL/Google/SSL.com 需 EAB，不在此清單）
case "$CA" in
    letsencrypt|letsencrypt_test|buypass) ;;
    *) error "不支援的憑證商: '$CA'（支援 letsencrypt / buypass / letsencrypt_test）" ;;
esac

# 對映 acme.sh --keylength 值
if [ "$KEY_TYPE" = "rsa" ]; then
    KEYLENGTH="2048"
    INSTALL_ECC_FLAG=""        # RSA 走預設目錄 $DOMAIN/
else
    KEYLENGTH="ec-384"         # 新版 acme.sh 拒簽 ec-256（除非 --force）
    INSTALL_ECC_FLAG="--ecc"   # ECC 必須加 --ecc 告訴 install-cert 走 $DOMAIN_ecc/
fi

# === 2. 載入環境變數 ===
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ENV_FILE="$SCRIPT_DIR/.env"

if [ -f "$ENV_FILE" ]; then
    info "正在從 .env 載入設定..."
    export $(grep -v '^#' "$ENV_FILE" | xargs)
else
    error "找不到 .env 檔案！請確保已根據 .env.example 建立並填寫 CF_Token。"
fi

# 憑證路徑 (優先讀取 .env，否則預設 /etc/nginx/ssl)
SSL_DIR=${SSL_DIR:-"/etc/nginx/ssl"}

# === 3. 檢查 acme.sh 是否存在 ===
export HOME=/root
ACME="$HOME/.acme.sh/acme.sh"

if [ ! -f "$ACME" ]; then
  error "找不到 acme.sh，請先執行 ./install_acme.sh"
fi

# === 4. 準備目錄 ===
mkdir -p "$SSL_DIR"

# === 5. 簽發萬用字元憑證 (DNS 驗證) ===
info "開始為 ${YELLOW}$DOMAIN${NC} 簽發萬用字元憑證 (*.$DOMAIN) [${KEY_TYPE^^}] 憑證商: ${YELLOW}$CA${NC}..."
[ -n "$FORCE_FLAG" ] && warn "已啟用 --force，將強制重簽即使憑證仍有效。"
# acme.sh 在憑證仍有效而略過簽發時回傳 2；視為正常，繼續往下安裝（可藉此更新 reloadcmd）
ISSUE_RC=0
"$ACME" --issue --dns dns_cf \
  -d "$DOMAIN" \
  -d "*.$DOMAIN" \
  --keylength "$KEYLENGTH" \
  --server "$CA" \
  $FORCE_FLAG || ISSUE_RC=$?

if [ "$ISSUE_RC" -eq 2 ]; then
    warn "憑證仍在有效期內，略過簽發，直接重新安裝（如需強制重簽請加 --force）。"
elif [ "$ISSUE_RC" -ne 0 ]; then
    error "憑證簽發失敗（acme.sh 回傳 $ISSUE_RC）"
fi

# === 6. 安裝憑證至 $SSL_DIR ===
KEY_FILE="$SSL_DIR/$DOMAIN.key"
CERT_FILE="$SSL_DIR/$DOMAIN.crt"

# reloadcmd 會被 acme.sh 存進網域設定，於每次自動續期時執行，因此在「執行當下」偵測 nginx：
# - nginx 運行中 → reload
# - 未安裝或未運行 → 只印訊息並回傳 0，不讓安裝/續期判定為失敗（之後裝了 nginx 也會自動生效）
RELOAD_CMD='if command -v systemctl >/dev/null 2>&1 && systemctl is-active --quiet nginx; then systemctl reload nginx; elif command -v nginx >/dev/null 2>&1 && pgrep -x nginx >/dev/null 2>&1; then nginx -s reload; else echo "nginx 未安裝或未運行，略過 reload"; fi'

if ! command -v nginx >/dev/null 2>&1; then
    warn "未偵測到 nginx，憑證仍會安裝至 $SSL_DIR，但不會執行 reload（續期時亦同）。"
fi

info "正在安裝憑證檔案至 $SSL_DIR ..."
"$ACME" --install-cert -d "$DOMAIN" $INSTALL_ECC_FLAG \
  --key-file       "$KEY_FILE" \
  --fullchain-file "$CERT_FILE" \
  --reloadcmd      "$RELOAD_CMD"

# === 7. 顯示完成資訊 ===
echo -e "\n${GREEN}========================================${NC}"
info "🎉 憑證安裝完成！"
echo ""
echo -e "  ${YELLOW}主網域:${NC} $DOMAIN"
echo -e "  ${YELLOW}憑證商:${NC} $CA"
echo -e "  ${YELLOW}金鑰類型:${NC} ${KEY_TYPE^^} ($KEYLENGTH)"
echo -e "  ${YELLOW}憑證路徑:${NC} $CERT_FILE"
echo -e "  ${YELLOW}私鑰路徑:${NC} $KEY_FILE"
echo ""
echo -e "請在 Web Server（如 Nginx）設定檔中引用以上路徑。"
info "acme.sh 已自動設定 cron 定期更新，無需手動維護。"
echo -e "${GREEN}========================================${NC}\n"