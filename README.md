# nginx-deploy

Headscale + Tailscale + Nginx Proxy Manager + acme.sh 一键部署方案。

自建 Tailscale 控制面（Headscale），一个证书（`*.teraai.cn`）覆盖所有子域名，免费自动续签，零手动配置。

---

## 项目简介

本项目用于在**云服务器**上快速部署一套完整的反向代理 + VPN 网关：

- **Headscale**：自建 Tailscale 控制面（开源替代 `login.tailscale.com`），国内云服务器可无障碍使用
- **Tailscale**：官方客户端跑在容器里，接入 Headscale 网络，云服务器 ↔ 家里内网加密直连
- **Nginx Proxy Manager**：Web UI 管理反向代理、SSL 证书
- **acme.sh**：自动签发 Let's Encrypt 通配符证书
- **Derper**（可选）：自建 DERP 中继，P2P 无法直连时中继流量，由 Headscale 自动下发给所有节点

```
用户 → HTTPS 443 → 云服务器 NPM → Headscale 网络 (WireGuard) → 家里服务
```

**核心设计**：
- 只签一个通配符证书 `*.teraai.cn`，Headscale 和 NPM 共用
- 首次部署**完全自动化**：Headscale pre-auth key 自动生成，无需手动登录任何控制台
- 服务模块化（headscale/tailscale/npm/derper 各自独立）
- 81 端口不暴露公网，管理界面通过 `https://nginx.teraai.cn:6443` 访问

---

## 目录结构

```
nginx-deploy/
├── compose.yaml              # 主入口（include 子服务）
├── .env                      # 环境变量（敏感信息）
├── .env.example              # 环境变量模板
├── README.md                 # 本文件
├── docs/
│   ├── deployment-guide.md   # 详细技术文档
│   └── ssl-cert-plan.md      # SSL 方案设计
├── scripts/
│   ├── deploy.sh             # 一键部署
│   ├── init-db.py            # 预生成 NPM 数据库
│   ├── issue-cert.sh         # 首次签发证书
│   ├── renew-cert.sh         # 自动续签
│   ├── sync-cert-to-npm.sh   # 证书同步
│   ├── uninstall.sh          # 一键卸载/清理
│   └── lib/
│       └── acme-common.sh    # 证书脚本共享库
├── config/
│   └── services.yml          # 预定义服务（可选）
├── certbot/                  # acme.sh 证书目录
├── headscale/                # Headscale 控制面
│   ├── config/               # config.yaml（由模板自动生成）
│   └── data/                 # SQLite 数据、Noise 密钥（自动创建）
├── tailscale/                # Tailscale 状态
├── npm/                      # NPM 数据
└── derper/                   # Derper 构建上下文
```

---

## 前置条件

### 1. 云服务器

- **系统**：Ubuntu 22.04+ / Debian 12+
- **配置**：至少 1 vCPU / 1GB RAM
- **端口映射**（本项目的参考环境是 NAT VPS，通过服务商控制台做端口映射）：
  - 外网 `6443` → 内网 `443`：NPM 对外 HTTPS（所有网页服务入口，URL 形如 `https://xxx.teraai.cn:6443`）
  - 外网 `7443` → 内网 `7443`：Headscale 控制面
  - `41641/udp`（可选）：WireGuard P2P 直连；无 UDP 映射时流量全部走 Derper 中继
- 云服务器防火墙（ufw）放行：`443`、`7443`；`81` 端口**不要**放行公网

### 2. 域名

- 拥有一个域名（如 `teraai.cn`）
- DNS A 记录指向云服务器公网 IP：
  - `www.teraai.cn` → 云服务器 IP
  - `nginx.teraai.cn` → 云服务器 IP
  - `headscale.teraai.cn` → 云服务器 IP
  - `*.teraai.cn` → 云服务器 IP（泛解析，可替代上面三条单独记录）

### 3. 阿里云 DNS API 密钥

> 用于 acme.sh 通过 DNS-01 验证自动签发证书

1. 登录 [阿里云 RAM 控制台](https://ram.console.aliyun.com/users)
2. 创建 RAM 用户，添加权限策略 `AliyunDNSFullAccess`
3. 创建 AccessKey，记录 **AccessKey ID** 和 **AccessKey Secret**

### 4. 安装 Docker

```bash
curl -fsSL https://get.docker.com | sh
sudo usermod -aG docker $USER
# 重新登录后验证
docker --version
docker compose version
```

> ⚠️ 如果云服务器无法直接访问 Docker Hub / ghcr.io（国内常见），请在能访问的机器上
> `docker pull` 后 `docker save` 导出，再传到云服务器 `docker load`。需要的镜像：
> `headscale/headscale:0.29.8`、`tailscale/tailscale:v1.82.0`、
> `jc21/nginx-proxy-manager:2.11.3`、`neilpang/acme.sh:3.1.0`。

### 5. 安装 Python 3

> init-db.py 需要 Python 3（通常 Ubuntu/Debian 已预装）

```bash
python3 --version
```

---

## 快速开始

### 1. 克隆项目

```bash
cd /opt  # 或你喜欢的目录
git clone <仓库地址> nginx-deploy
cd nginx-deploy
```

### 2. 配置环境变量

```bash
cp .env.example .env
nano .env  # 或 vim
```

填写以下内容（**所有带 `REPLACE_ME` 的必须替换**）：

```bash
# Headscale
HEADSCALE_URL=https://headscale.teraai.cn:7443

# SSL 证书
DOMAIN=teraai.cn
LETSENCRYPT_EMAIL=admin@teraai.cn
ALI_KEY=LTAIxxxxxxxxxxxxxxxx
ALI_SECRET=xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx
```

> ⚠️ **`.env` 文件包含敏感密钥，务必设置权限：**
> ```bash
> chmod 600 .env
> ```

### 3. 一键部署

```bash
./scripts/deploy.sh
```

`deploy.sh` 会自动完成以下步骤：

1. 用 acme.sh + AliDNS 签发 `*.teraai.cn` 通配符证书
2. 渲染 Headscale 配置并启动（TLS 复用通配符证书）
3. 自动创建 Headscale 用户和 pre-auth key
4. 启动 Tailscale 容器，自动认证接入 Headscale
5. 运行 `init-db.py` 预生成 NPM 数据库（含默认用户、证书、Proxy Host）
6. 启动 NPM 容器（直接读取预配置，无需手动操作）
7. 按需启动 Derper（如果 `ENABLE_DERPER=true`，并自动向节点下发 DERP 配置）
8. 设置 cron 每周一 3 点自动续签

部署完成后，你会看到：

```
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
✅ 部署完成！
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
🌐 管理界面: https://nginx.teraai.cn:6443
🔐 控制面:   https://headscale.teraai.cn:7443
📧 默认账号: admin@example.com
⚠️  首次登录后请立即修改默认密码
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
```

### 4. 验证部署

```bash
# 查看所有服务状态
docker compose ps

# 查看各服务日志
docker compose logs -f headscale
docker compose logs -f tailscale
docker compose logs -f npm

# 查看 Headscale 节点列表
docker exec headscale headscale nodes list
```

访问 `https://nginx.teraai.cn:6443`，用默认账号登录，**立即修改密码**。

---

## 接入设备到 Headscale 网络

家里的机器和其他设备需要接入 Headscale 才能被 NPM 代理访问。

### 方式一：pre-auth key（推荐，适合服务器）

在云服务器的项目目录下生成 key：

```bash
docker exec headscale headscale preauthkeys create --user cloud --reusable
```

然后在目标设备（如家里主机）上执行：

```bash
sudo tailscale up --login-server=https://headscale.teraai.cn:7443 --authkey=<key> --reset
```

### 方式二：交互式登录（适合个人设备）

```bash
sudo tailscale up --login-server=https://headscale.teraai.cn:7443
```

命令会输出一个 `mkey:...`，在云服务器上完成注册：

```bash
docker exec headscale headscale nodes register --user cloud --key mkey:xxxxxxxx
```

### 手机 / Mac 客户端

在客户端的登录设置里把控制服务器（Custom Control Server）改为
`https://headscale.teraai.cn:7443`，然后按提示完成注册。

> ⚠️ 从官方 Tailscale 网络切换后，旧网络里的节点互不可见，需要逐台迁移。
> 建议先迁移家里主机验证连通性，再迁移其他设备。

---

## 添加代理服务

部署完成后，你可以通过 NPM Web UI 随时添加新的反向代理。

### 示例：添加家里 Home Assistant

假设家里 Home Assistant 运行在 Headscale 网络 IP `100.64.0.1:8123`：

1. 登录 `https://nginx.teraai.cn:6443`
2. 点击 **Hosts → Proxy Hosts → Add Proxy Host**
3. 填写：
   - **Domain Names**: `ha.teraai.cn`
   - **Scheme**: `http`
   - **Forward Hostname / IP**: `100.64.0.1`
   - **Forward Port**: `8123`
4. **SSL** 标签页：
   - **SSL Certificate**: 选择 `*.teraai.cn` 通配符证书
   - **Force SSL**: ✅
   - **HTTP/2 Support**: ✅
5. 点击 **Save**

> 所有子域名共用同一个通配符证书，不需要单独申请。

---

## 预定义服务（可选）

如果你希望在首次部署时就自动创建某些 Proxy Host，编辑 `config/services.yml`：

```yaml
services:
  - name: home_assistant
    domain: ha.teraai.cn
    target: http://100.64.0.1:8123
    websocket: true
```

然后重新运行 `./scripts/deploy.sh`，`init-db.py` 会自动创建这些反代。

---

## 启用 Derper（可选）

Derper 是自建 DERP 中继，用于在 P2P 无法直连时中继流量。

### 步骤 1：启用并启动容器

```bash
# 修改 .env
sed -i 's/ENABLE_DERPER=false/ENABLE_DERPER=true/' .env

# 重新部署（自动 build 并启动 derper 容器）
./scripts/deploy.sh
```

### 步骤 2：在 NPM 中添加 Derper 反代

1. 登录 `https://nginx.teraai.cn:6443`
2. **Hosts → Proxy Hosts → Add Proxy Host**
3. 填写：
   - **Domain Names**: `derper.teraai.cn`
   - **Scheme**: `http`
   - **Forward Hostname / IP**: `127.0.0.1`
   - **Forward Port**: `8080`
4. **SSL** 标签页：
   - **SSL Certificate**: 选择 `*.teraai.cn` 通配符证书
   - **Force SSL**: ✅
5. **Advanced** 标签页添加（WebSocket 支持）：
   ```nginx
   proxy_set_header Upgrade $http_upgrade;
   proxy_set_header Connection "upgrade";
   proxy_read_timeout 86400;
   proxy_buffering off;
   ```
6. 点击 **Save**

> 如果使用预定义服务（`config/services.yml` 中默认包含 derper），此步骤已由
> `init-db.py` 自动完成，无需手动添加。

### 步骤 3：无需手动配置 DERP map

`deploy.sh` 会在 `ENABLE_DERPER=true` 时自动生成 `headscale/config/derp-map.yaml`
并写入自建 DERP 区域（ID 900），Headscale 会自动把它下发给所有节点——
不需要像官方 Tailscale 那样手动在控制台粘贴 `derpMap` JSON。

### 步骤 4：验证是否成功

**在云服务器上**：
```bash
# 确认 derper 容器在运行
docker compose --profile derper ps

# 查看日志无报错
docker compose logs -f derper
```

**在任何已接入 Headscale 的设备上**：
```bash
# 查看 DERP map 是否包含自建区域
tailscale debug derp-map | grep -A5 900

# 查看当前使用的 DERP
tailscale netcheck
```

**成功标准 checklist**：
- [ ] `docker compose --profile derper ps` 显示 derper 状态为 `running`
- [ ] `curl -I https://derper.teraai.cn:6443` 返回 HTTP 200
- [ ] `tailscale debug derp-map`（任一设备）包含 region 900
- [ ] `tailscale netcheck`（家里主机）显示 `DERP latency: ... 900` 可用

---

## 日常维护

### 查看服务状态

```bash
docker compose ps
docker compose logs -f headscale
docker compose logs -f tailscale
docker compose logs -f npm
docker compose logs -f derper  # 如果已启动
```

### Headscale 节点管理

```bash
# 节点列表
docker exec headscale headscale nodes list

# 用户列表
docker exec headscale headscale users list

# 生成新的 pre-auth key
docker exec headscale headscale preauthkeys create --user cloud --reusable

# 删除节点
docker exec headscale headscale nodes delete --identifier <id>
```

### 重启服务

```bash
# 重启核心服务
docker compose restart

# 重启单个服务
docker compose restart npm
```

### 备份数据

```bash
# 一键备份全部（含 .env）
tar czf nginx-deploy-backup-$(date +%Y%m%d).tar.gz \
  .env npm/data certbot/conf certbot/acme-home tailscale/state headscale/data
```

### 恢复数据

```bash
# 解压备份到项目根目录
tar xzf nginx-deploy-backup-20260524.tar.gz

# 重启
docker compose up -d
```

### 卸载与重新部署

项目提供一键清理脚本，方便测试或彻底重装：

```bash
# 完整清理（删除所有容器、数据、证书和 cron 任务）
./scripts/uninstall.sh

# 自动化测试时跳过交互确认
./scripts/uninstall.sh --yes

# 保留 Tailscale/Headscale（不删除容器和认证状态，避免节点重新认证）
./scripts/uninstall.sh --yes --keep-tailscale
```

清理完成后，直接重新运行 `./scripts/deploy.sh` 即可重新部署。

> ⚠️ **注意**：完整清理会删除 `certbot/` 目录，导致 acme.sh 丢失已申请的证书记录。Let's Encrypt 对同一域名有速率限制，**不要频繁完整清理+重部署**。如需频繁测试，可保留 `certbot/` 目录，或临时切换到 Let's Encrypt Staging 环境。

### 更新镜像

```bash
# 拉取最新镜像
docker compose pull

# 全部重建（核心 + Derper）
docker compose pull && docker compose --profile derper up -d --build
```

> ⚠️ **升级 NPM 版本前，务必重新测试 `init-db.py` 的兼容性。**
> ⚠️ **升级 Headscale 前请阅读其 [升级指南](https://headscale.net/stable/setup/upgrade/)，并确认 Tailscale 客户端版本满足最低要求。**

### 手动续签证书

```bash
./scripts/renew-cert.sh
```

> 正常情况下由 cron 自动执行，不需要手动操作。续签后会自动 reload NPM 并重启 Headscale 加载新证书。

---

## 故障排查

### Headscale 无法启动

```bash
# 查看日志
docker compose logs -f headscale

# 确认证书已签发（Headscale 依赖通配符证书做 TLS）
ls certbot/conf/live/*/fullchain.pem

# 确认健康检查
curl -k https://127.0.0.1:7443/health
```

### Tailscale 无法认证

```bash
# 查看日志
docker compose logs -f tailscale

# 确认 Headscale 可达（HEADSCALE_URL 的域名需解析到本机）
curl -k https://headscale.teraai.cn:7443/health

# 如果 tailscale/state 里残留了旧的控制面登录状态，先清除再重新认证
docker compose stop tailscale
rm -rf tailscale/state/*
docker compose up -d tailscale
```

### NPM 管理界面无法访问

```bash
# 确认域名解析
dig nginx.teraai.cn

# 确认 443 端口可达
curl -I https://nginx.teraai.cn:6443

# 检查 NPM 是否运行
docker compose ps

# 检查 NPM 日志
docker compose logs npm
```

### 证书过期或错误

```bash
# 查看证书有效期
openssl x509 -in certbot/conf/live/teraai.cn/fullchain.pem -noout -dates

# 手动续签
./scripts/renew-cert.sh

# 检查 cron 任务
crontab -l | grep renew-cert
```

### 无法访问家里服务（502 Bad Gateway）

```bash
# 确认家里设备已接入 Headscale 网络
docker exec headscale headscale nodes list

# 确认家里 IP 可达
docker exec tailscale tailscale ping 100.64.0.x
docker exec tailscale wget -qO- http://100.64.0.x:8123

# 确认家里服务监听正确（不要只监听 127.0.0.1）
```

---

## 安全建议

- ✅ `.env` 文件设置 `chmod 600`
- ✅ 首次登录后立即修改 NPM 默认密码
- ✅ 81 端口不暴露在公网
- ✅ Headscale pre-auth key 由 deploy.sh 自动生成并设置 90 天过期，不写入 `.env`
- ✅ `headscale/data` 包含 Noise 私钥和节点数据库，备份时注意保密
- ✅ 定期 `docker exec headscale headscale nodes list` 检查，移除不认识设备
- ✅ deploy.sh 使用 `read_env_var()` 安全读取 `.env`，不会将密钥导出到全局环境（避免子进程继承敏感变量）

---

## 技术文档

- [部署技术详情](docs/deployment-guide.md)
- [SSL 证书方案设计](docs/ssl-cert-plan.md)

---

## TODO

以下功能尚未实现，欢迎 PR 或后续补充：

- [ ] **Headscale Web UI**：Headscale 本身没有官方管理界面，目前节点管理靠 CLI。后续可集成 [headplane](https://github.com/tale/headplane) 等第三方 UI。
- [ ] **自动预填充 Derper 反代**：当前 `init-db.py` 不会自动创建 `derper.teraai.cn` 的 Proxy Host，需要手动在 NPM Web UI 中添加（或写在 `config/services.yml` 里）。后续可检测 `ENABLE_DERPER=true` 时自动预填充。
- [ ] **OIDC 登录**：目前节点注册使用 pre-auth key / CLI 注册，后续可配置 OIDC 让设备用浏览器登录。

---

*项目版本: 3.0*
