#!/usr/bin/env bash
# renew-and-push-cert.sh — 在能访问 ACME CA 的机器上运行（如家庭内网机器）：
# 本地续签证书 → 证书有变化时推送到远端服务器 → 远端同步 NPM 并重载服务
#
# 适用场景：服务部署在无国际出口的国内 VPS（连不上 CA API），
# 本机网络可达 CA（家庭宽带）。
#
# Required values in .env:
#   DOMAIN ALI_KEY ALI_SECRET
#   CERT_PUSH_TARGET  SSH 别名（如 cloud-vm，需免密 + 远端免密 sudo）
#   CERT_PUSH_DIR     远端项目目录（如 /home/hzcheng/nginx-deploy）
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/lib/acme-common.sh"

main() {
  require_env_file
  load_env
  CERT_PUSH_TARGET=$(read_env_var "CERT_PUSH_TARGET" || true)
  CERT_PUSH_DIR=$(read_env_var "CERT_PUSH_DIR" || true)
  require_values DOMAIN ALI_KEY ALI_SECRET CERT_PUSH_TARGET CERT_PUSH_DIR

  local remote_cert="${CERT_PUSH_DIR}/certbot/conf/live/${DOMAIN}/fullchain.pem"

  echo "[$(date '+%F %T')] 续签检查..."
  mkdir -p "${ACME_HOME_HOST}" "${CERT_ROOT_HOST}/live/${DOMAIN}"
  run_acme --cron
  run_acme \
    --install-cert \
    -d "*.${DOMAIN}" \
    --ecc \
    --fullchain-file "/output/live/${DOMAIN}/fullchain.pem" \
    --key-file "/output/live/${DOMAIN}/privkey.pem"

  # 比较本地与远端证书指纹，未续签则跳过推送
  LOCAL_FP=$(sudo -n openssl x509 -noout -fingerprint -sha256 -in "${CERT_ROOT_HOST}/live/${DOMAIN}/fullchain.pem" 2>/dev/null \
    || openssl x509 -noout -fingerprint -sha256 -in "${CERT_ROOT_HOST}/live/${DOMAIN}/fullchain.pem")
  REMOTE_FP=$(ssh -o BatchMode=yes -o ConnectTimeout=10 "${CERT_PUSH_TARGET}" \
    "sudo -n openssl x509 -noout -fingerprint -sha256 -in ${remote_cert} 2>/dev/null \
     || openssl x509 -noout -fingerprint -sha256 -in ${remote_cert}")

  if [[ "${LOCAL_FP}" == "${REMOTE_FP}" ]]; then
    echo "证书未变化，无需推送。"
    exit 0
  fi

  echo "证书已更新，推送到 ${CERT_PUSH_TARGET}..."
  # certbot/ 下文件由 acme 容器以 root 写入，两端都需免密 sudo
  sudo -n tar -cf - certbot | ssh -o BatchMode=yes "${CERT_PUSH_TARGET}" \
    "sudo -n tar -C '${CERT_PUSH_DIR}' -xf - && sudo -n chown -R \$(id -u):\$(id -g) '${CERT_PUSH_DIR}/certbot'"

  echo "远端同步 NPM 并重载服务..."
  ssh -o BatchMode=yes "${CERT_PUSH_TARGET}" "
    cd '${CERT_PUSH_DIR}'
    sudo -n chown -R \$(id -u):\$(id -g) npm/data 2>/dev/null || true
    ./scripts/sync-cert-to-npm.sh
    docker compose exec npm nginx -s reload
    docker compose restart headscale
  "
  echo "[$(date '+%F %T')] 推送完成。"
}

main "$@"
