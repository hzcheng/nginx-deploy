#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENV_FILE="${ROOT_DIR}/.env"

cd "${ROOT_DIR}"

# ------------------------------------------------------------------------------
# 辅助函数：从 .env 安全读取变量（不导出到全局环境）
# ------------------------------------------------------------------------------
read_env_var() {
  local var_name="$1"
  local file="${2:-${ENV_FILE}}"
  awk -F= -v key="$var_name" '
    BEGIN { found=0 }
    $1 ~ "^[ \t]*" key "[ \t]*$" {
      val = substr($0, index($0, "=") + 1)
      sub(/^[ \t]+/, "", val)
      sub(/[ \t]+$/, "", val)
      gsub(/^["\047]/, "", val)
      gsub(/["\047]$/, "", val)
      print val
      found=1
      exit
    }
    END { if (!found) exit 1 }
  ' "$file"
}

# ------------------------------------------------------------------------------
# 等待 URL 就绪：wait_for_url <url> <超时秒数>
# ------------------------------------------------------------------------------
wait_for_url() {
  local url="$1" timeout="$2" elapsed=0
  while (( elapsed < timeout )); do
    curl -sfk --max-time 5 "${url}" &>/dev/null && return 0
    sleep 5
    elapsed=$((elapsed + 5))
  done
  return 1
}

# ------------------------------------------------------------------------------
# 检查前置条件
# ------------------------------------------------------------------------------

if [[ ! -f "${ENV_FILE}" ]]; then
  echo "❌ .env not found. Copy .env.example to .env and fill in your values."
  exit 1
fi

# 检查 Python 3
if ! command -v python3 &>/dev/null; then
  echo "❌ Python 3 not found. Please install Python 3 first."
  exit 1
fi

# 检查 Docker
if ! command -v docker &>/dev/null; then
  echo "❌ Docker not found. Please install Docker first:"
  echo "   curl -fsSL https://get.docker.com | sh"
  exit 1
fi

if ! docker compose version &>/dev/null; then
  echo "❌ Docker Compose plugin not found."
  exit 1
fi

# 安全加载 .env 变量（不导出到环境）
DOMAIN=$(read_env_var "DOMAIN")
LETSENCRYPT_EMAIL=$(read_env_var "LETSENCRYPT_EMAIL")
ALI_KEY=$(read_env_var "ALI_KEY")
ALI_SECRET=$(read_env_var "ALI_SECRET")
HEADSCALE_URL=$(read_env_var "HEADSCALE_URL")
HEADSCALE_PORT=$(read_env_var "HEADSCALE_PORT" || echo "8443")
HEADSCALE_USER=$(read_env_var "HEADSCALE_USER" || echo "cloud")
TAILSCALE_HOSTNAME=$(read_env_var "TAILSCALE_HOSTNAME" || echo "cloud-server")
NPM_IMAGE_TAG=$(read_env_var "NPM_IMAGE_TAG" || echo "latest")
ENABLE_DERPER=$(read_env_var "ENABLE_DERPER" || echo "false")
DERP_DOMAIN=$(read_env_var "DERP_DOMAIN" || echo "derper.${DOMAIN}")
DERP_STUN_PORT=$(read_env_var "DERP_STUN_PORT" || echo "3478")
NPM_PUBLIC_PORT=$(read_env_var "NPM_PUBLIC_PORT" || echo "6443")
# NPM 启动时会拉取 AWS IP Ranges，国内机器连接超时拖慢启动约 2 分钟
NPM_STARTUP_TIMEOUT=$(read_env_var "NPM_STARTUP_TIMEOUT" || echo "300")
RENEW_MODE=$(read_env_var "RENEW_MODE" || echo "local")
TS_AUTHKEY_OLD=$(read_env_var "TS_AUTHKEY" || true)

# 检查 .env 必填项
for name in DOMAIN LETSENCRYPT_EMAIL ALI_KEY ALI_SECRET HEADSCALE_URL; do
  if [[ -z "${!name:-}" ]]; then
    echo "❌ Missing required value in .env: ${name}"
    exit 1
  fi
done

if [[ -n "${TS_AUTHKEY_OLD}" && "${TS_AUTHKEY_OLD}" != REPLACE_ME* ]]; then
  echo "ℹ️  TS_AUTHKEY 已配置（用于保持容器配置稳定；重新认证时会自动换新）。"
fi

# 确保数据目录存在
mkdir -p npm/data npm/letsencrypt tailscale/state certbot/{acme-home,conf} headscale/data

# ------------------------------------------------------------------------------
# 1. 签发 SSL 证书（Headscale 和 NPM 都依赖它，必须最先完成）
# ------------------------------------------------------------------------------
echo "🔐 签发 SSL 证书..."
./scripts/issue-cert.sh

# ------------------------------------------------------------------------------
# 2. 渲染 Headscale 配置并启动
# ------------------------------------------------------------------------------
echo "⚙️  渲染 Headscale 配置..."
sed \
  -e "s|__HEADSCALE_URL__|${HEADSCALE_URL}|g" \
  -e "s|__DOMAIN__|${DOMAIN}|g" \
  -e "s|__BASE_DOMAIN__|ts.${DOMAIN}|g" \
  headscale/config/config.yaml.template > headscale/config/config.yaml

# DERP map：ENABLE_DERPER=true 时向节点下发自建 Derper 区域
# derpport 是节点从公网连接的端口（经 NPM 反代），不是内部端口
if [[ "${ENABLE_DERPER}" == "true" ]]; then
  cat > headscale/config/derp-map.yaml <<EOF
regions:
  900:
    regionid: 900
    regioncode: cloud-derp
    regionname: Cloud DERP
    nodes:
      - name: 900a
        regionid: 900
        hostname: ${DERP_DOMAIN}
        derpport: ${NPM_PUBLIC_PORT}
        stunport: ${DERP_STUN_PORT}
EOF
else
  echo "regions: {}" > headscale/config/derp-map.yaml
fi

echo "🚀 启动 Headscale..."
docker compose up -d headscale

echo "⏳ 等待 Headscale 就绪（最多 60 秒）..."
if wait_for_url "https://127.0.0.1:${HEADSCALE_PORT}/health" 60; then
  echo "✅ Headscale 已就绪"
else
  echo "❌ Headscale 启动失败。请检查日志: docker compose logs -f headscale"
  exit 1
fi

# 创建 Headscale 用户（幂等）
docker exec headscale headscale users create "${HEADSCALE_USER}" &>/dev/null || true

# ------------------------------------------------------------------------------
# 3. 启动 Tailscale（如未认证则自动生成 pre-auth key）
# ------------------------------------------------------------------------------
echo "🚀 启动 Tailscale..."
if docker exec tailscale tailscale status &>/dev/null 2>&1; then
  echo "✅ Tailscale 已在线（复用已有认证状态，不重建容器）"
else
  echo "🔑 生成 Headscale pre-auth key..."
  # Headscale v0.26+ 的 --user 只接受数字 ID，需先解析用户名
  HEADSCALE_UID=$(docker exec headscale headscale users list -o json \
    | python3 -c "import json,sys; print(next(u['id'] for u in json.load(sys.stdin) if u['name']=='${HEADSCALE_USER}'))")
  PREAUTH_KEY=$(docker exec headscale headscale preauthkeys create \
    --user "${HEADSCALE_UID}" --reusable --expiration 90d \
    | grep -oE 'hskey-[A-Za-z0-9_-]+' | head -1)
  if [[ -z "${PREAUTH_KEY}" ]]; then
    echo "❌ pre-auth key 生成失败，请手动执行: docker exec headscale headscale preauthkeys create -u <用户ID，见 headscale users list> --reusable"
    exit 1
  fi

  # 必须 export：后续 docker compose up -d npm 会因 depends_on 重建 tailscale，
  # 不带 TS_AUTHKEY 的 compose 调用会导致配置漂移、tailscale 用空 key 重建后死循环
  export TS_AUTHKEY="${PREAUTH_KEY}"
  # 持久化到 .env：compose 每次调用都从 .env 解析 TS_AUTHKEY，持久化后配置不再漂移；
  # 注意空 TS_AUTHKEY 的 tailscale up 会向 Headscale 发起登录并因空 key 失败退出
  sed -i "s|^TS_AUTHKEY=.*|TS_AUTHKEY=${PREAUTH_KEY}|" "${ENV_FILE}"
  docker compose up -d tailscale

  # 等待 Tailscale 认证（最多 60 秒）
  echo "⏳ 等待 Tailscale 认证..."
  for i in {1..30}; do
    if docker exec tailscale tailscale status &>/dev/null; then
      echo "✅ Tailscale 已在线"
      break
    fi
    sleep 2
  done

  if ! docker exec tailscale tailscale status &>/dev/null; then
    echo "❌ Tailscale 认证失败。请检查 HEADSCALE_URL 是否可从本机访问。"
    echo "   查看日志: docker compose logs -f tailscale"
    exit 1
  fi
fi

# ------------------------------------------------------------------------------
# 4. 预填充 NPM 数据库
# ------------------------------------------------------------------------------
echo "⚙️  预填充 NPM 数据库..."
# NPM 容器以 root 运行，重建后会把 npm/data 下文件归属改回 root，
# init-db.py 需要写权限，有免密 sudo 时先修复归属
if sudo -n true 2>/dev/null; then
  sudo chown -R "$(id -u):$(id -g)" npm/data
fi
python3 scripts/init-db.py

# ------------------------------------------------------------------------------
# 5. 启动 NPM
# ------------------------------------------------------------------------------
echo "🚀 启动 NPM..."
docker compose up -d npm

echo "⏳ 等待 NPM 启动（最多 ${NPM_STARTUP_TIMEOUT} 秒，首次拉取 AWS IP Ranges 可能较慢）..."
if wait_for_url "http://127.0.0.1:81/api/" "${NPM_STARTUP_TIMEOUT}"; then
  echo "✅ NPM 已就绪"
else
  echo "❌ NPM 启动失败。请检查日志: docker compose logs -f npm"
  exit 1
fi

# ------------------------------------------------------------------------------
# 6. 按需启动 Derper
# ------------------------------------------------------------------------------
if [[ "${ENABLE_DERPER:-false}" == "true" ]]; then
  echo "🌐 启动 Derper..."
  docker compose --profile derper up -d --build
fi

# ------------------------------------------------------------------------------
# 7. 设置 cron 自动续签
# ------------------------------------------------------------------------------
# RENEW_MODE=push 时证书续签由外部机器（renew-and-push-cert.sh）负责，跳过本机 cron；
# 无国际出口的 VPS 连不上 CA API，必须用 push 模式
if [[ "${RENEW_MODE}" == "local" ]]; then
  mkdir -p "${ROOT_DIR}/logs"
  CRON_JOB="0 3 * * 1 cd ${ROOT_DIR} && ./scripts/renew-cert.sh >> ${ROOT_DIR}/logs/acme-renew.log 2>&1"
  if ! (crontab -l 2>/dev/null | grep -qF "${ROOT_DIR}/scripts/renew-cert.sh"); then
    echo "📝 设置 cron 自动续签..."
    (crontab -l 2>/dev/null || true; echo "${CRON_JOB}") | crontab -
  fi
else
  echo "ℹ️  RENEW_MODE=${RENEW_MODE}：跳过本机续签 cron"
fi

# ------------------------------------------------------------------------------
# 完成
# ------------------------------------------------------------------------------
echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "✅ 部署完成！"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo "🌐 管理界面: https://nginx.${DOMAIN}:${NPM_PUBLIC_PORT}"
echo "🔐 控制面:   ${HEADSCALE_URL}"
echo "📧 默认账号: admin@example.com"
echo "⚠️  首次登录后请立即修改默认密码"
echo ""
echo "📱 接入其他设备（如家里主机）:"
echo "   1. 生成 pre-auth key（v0.26+ 需用数字用户 ID，见 headscale users list）:"
echo "      docker exec headscale headscale preauthkeys create -u <用户ID> --reusable"
echo "   2. 在设备上执行:"
echo "      sudo tailscale up --login-server=${HEADSCALE_URL} --authkey=<key> --reset"
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
