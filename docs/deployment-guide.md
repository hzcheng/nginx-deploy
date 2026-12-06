# Headscale + Tailscale + Nginx Proxy Manager 云服务器部署指南

> **NPM** 是 **Nginx Proxy Manager** 的缩写，一个基于 Web 界面的 Nginx 图形化管理工具。本文档中用 "NPM" 代指它，不要和 Node.js 的包管理器混淆。
>
> 本项目使用 [Headscale](https://headscale.net)（开源的 Tailscale 控制面实现）替代官方 `login.tailscale.com`，设备上仍使用官方 Tailscale 客户端。

## 目录

- [1. 架构概述](#1-架构概述)
- [2. 前置准备](#2-前置准备)
- [3. 项目结构](#3-项目结构)
- [4. 配置文件说明](#4-配置文件说明)
  - [4.1 `.env` 环境变量](#41-env-环境变量)
  - [4.2 `compose.yaml`（主入口）](#42-composeyaml主入口)
  - [4.3 `tailscale/compose.yaml`](#43-tailscalecomposeyaml)
  - [4.4 `headscale/compose.yaml`](#44-headscalecomposeyaml)
  - [4.5 `npm/compose.yaml`](#45-npmcomposeyaml)
  - [4.6 `derper/compose.yaml`](#46-derpercomposeyaml)
  - [4.7 `derper/Dockerfile`](#47-derperdockerfile)
  - [4.8 `config/services.yml`](#48-configservicesyml)
  - [4.9 `.gitignore`](#49-gitignore)
- [5. 部署步骤](#5-部署步骤)
- [6. Nginx Proxy Manager 配置指南](#6-nginx-proxy-manager-配置指南)
- [7. Derper 配置（可选）](#7-derper-配置可选)
- [8. 家里主机配置](#8-家里主机配置)
- [9. 日常维护](#9-日常维护)
- [10. 故障排查](#10-故障排查)
- [11. 安全建议](#11-安全建议)

---

## 1. 架构概述

### 1.1 整体架构图

```
                                    互联网用户
                                         │
                                         ▼
┌─────────────────────────────────────────────────────────────────────────────┐
│                           云服务器 (公网 IP)                                 │
│                                                                             │
│  ┌─────────────────────────────────────────────────────────────────────┐   │
│  │  acme.sh（证书管理，临时容器）                                       │   │
│  │  • DNS-01 验证（AliDNS API）                                        │   │
│  │  • 签发通配符证书 *.teraai.cn（不覆盖裸域名）                       │   │
│  │  • 证书 → ./certbot/conf/live/teraai.cn/（通过 --install-cert 指定）│   │
│  └──────────────────────┬──────────────────────────────────────────────┘   │
│                         │ 卷挂载: ./certbot/conf:/certs:ro                │
│                         ▼                                                   │
│  ┌─────────────────────────────────────────────────────────────────────┐   │
│  │  Headscale 容器（自建控制面）                                        │   │
│  │  • 端口映射: 7443 → 控制面入口（TLS 复用通配符证书）                │   │
│  │  • 负责节点注册、下发网络配置/DERP map                               │   │
│  │  • 替代 login.tailscale.com，国内服务器可直连                        │   │
│  └─────────────────────────────────────────────────────────────────────┘   │
│                              │                                              │
│                              ▼                                              │
│  ┌─────────────────────────────────────────────────────────────────────┐   │
│  │  Tailscale 容器（网络核心层）                                        │   │
│  │  • 端口映射: 80 → NPM HTTP                                          │   │
│  │  • 端口映射: 443 → NPM HTTPS                                        │   │
│  │  • 端口映射: 127.0.0.1:81 → NPM 管理界面（不暴露公网）              │   │
│  │  • 端口映射: 41641/udp → WireGuard                                  │   │
│  │  • 端口映射: 3478/udp → Derper STUN（可选）                         │   │
│  │  • 创建 /dev/net/tun，加入 Headscale 网络 (100.x.y.z)               │   │
│  └─────────────────────────────────────────────────────────────────────┘   │
│                              │                                              │
│                              │ network_mode: service:tailscale              │
│                              ▼                                              │
│  ┌─────────────────────────────────────────────────────────────────────┐   │
│  │  Nginx Proxy Manager                                               │   │
│  │  • TLS 终结（acme.sh 通配符证书）                                   │   │
│  │  • 证书挂载: /certs/live/teraai.cn/（Custom Certificate）          │   │
│  │  • 反向代理到家里服务（通过 tailnet IP）                            │   │
│  │  • 反代 Derper WebSocket（可选）                                    │   │
│  │  • Web UI 管理界面（端口 81，仅 127.0.0.1 可访问）                  │   │
│  └─────────────────────────────────────────────────────────────────────┘   │
│                              │                                              │
│                              │ network_mode: service:tailscale              │
│                              ▼                                              │
│  ┌─────────────────────────────────────────────────────────────────────┐   │
│  │  Derper（可选，docker compose --profile derper）                     │   │
│  │  • 监听 HTTP :8080（无证书，TLS 由 NPM 统一处理）                   │   │
│  │  • STUN UDP 3478（直接暴露）                                        │   │
│  │  • 仅中继本 tailnet 节点的加密流量                                   │   │
│  └─────────────────────────────────────────────────────────────────────┘   │
└─────────────────────────────────────────────────────────────────────────────┘
                                         │
                        Headscale 网络 (WireGuard over UDP)
                                         │
┌─────────────────────────────────────────────────────────────────────────────┐
│                              家里主机                                        │
│                                                                             │
│  ┌─────────────────────────────────────────────────────────────────────┐   │
│  │  Tailscale 官方客户端 (systemd 或 Docker)                            │   │
│  │  • login-server 指向 Headscale                                      │   │
│  │  • tailnet IP: 100.a.b.c                                           │   │
│  └─────────────────────────────────────────────────────────────────────┘   │
│                              │                                              │
│                              ▼                                              │
│  ┌─────────────────────────────────────────────────────────────────────┐   │
│  │  Nginx / Home Assistant / NAS / 其他服务                            │   │
│  │  • 监听 127.0.0.1 或局域网 IP                                       │   │
│  │  • 不直接暴露在公网                                                 │   │
│  └─────────────────────────────────────────────────────────────────────┘   │
└─────────────────────────────────────────────────────────────────────────────┘
```

### 1.2 流量路径说明

| 场景 | 路径 |
|------|------|
| 用户访问云服务器首页 | `用户 → HTTPS 443 → NPM → 静态页/默认站点` |
| 用户访问家里服务 | `用户 → HTTPS 443 → NPM → tailnet (100.x.x.x) → 家里服务` |
| 设备接入控制面 | `设备 → HTTPS 7443 → Headscale`（注册、获取网络配置） |
| Tailscale P2P 直连 | `云服务器 ↔ UDP 41641 ↔ 家里` (WireGuard) |
| Tailscale DERP 中继 | `云服务器 ↔ Derper ↔ 家里` (TCP/WebSocket over HTTPS) |
| 管理员配置 NPM | `管理员 → https://nginx.teraai.cn:6443 → NPM Web UI`（HTTPS） |
| 证书自动续签 | `acme.sh --cron` → 同步到 NPM → reload nginx + 重启 Headscale |
| 裸域名访问 | `teraai.cn` 不在证书覆盖范围，建议用 `www.teraai.cn` |

### 1.3 关键技术决策

| 决策 | 选择 | 原因 |
|------|------|------|
| 控制面 | Headscale 自建 | 国内云服务器无法访问 login.tailscale.com；完全自托管 |
| Headscale TLS | 复用 acme.sh 通配符证书，独立监听 7443 | NPM 依赖 Tailscale 容器网络，若 Headscale 挂 NPM 后面会形成循环依赖 |
| Tailscale 部署方式 | Docker 容器 | 纯容器化，无 systemd 依赖 |
| 节点认证 | Headscale pre-auth key（deploy.sh 自动生成） | 无需注册任何账号，一键部署 |
| NPM 部署方式 | Docker 容器 + `network_mode: service:tailscale` | 共享 tailnet，可直接访问 100.x.x.x |
| NPM 管理界面访问 | `https://nginx.teraai.cn:6443`（公网 HTTPS） | 首次启动前预填充数据库，无需手动 |
| NPM 版本策略 | 锁定到具体版本（如 `2.11.3`） | 避免 `latest` 漂移，保证预填充数据库兼容 |
| SSL 证书管理 | acme.sh + AliDNS DNS-01 | 一个通配符证书覆盖所有子域名，自动续签 |
| 证书导入方式 | 预填充 SQLite + mount 证书文件 | 不依赖 NPM 内部 API，100% 可靠 |
| Derper TLS | 由 NPM 统一终结 | 证书集中管理，Derper 跑纯 HTTP |
| Derper STUN | UDP 3478 直接暴露 | Nginx 不支持 UDP 代理，必须直连 |
| DERP map 下发 | Headscale 配置文件（`derp-map.yaml`） | 无需手动在控制台粘贴 JSON，启用 Derper 时自动生成 |
| 家里服务 TLS | 不需要独立公网证书 | 云服务器 NPM 已提供 HTTPS，云→家走 Tailscale 加密隧道 |

---

## 2. 前置准备

### 2.1 云服务器要求

- [ ] 公网 IP（IPv4 或 IPv6）
- [ ] Ubuntu 22.04+ / Debian 12+ / 其他支持 Docker 的 Linux
- [ ] 至少 1 vCPU / 1GB RAM（Derper 会额外占用一些内存）
- [ ] 防火墙放行端口：`443`、`7443`（Headscale）、`3478/udp`（Derper 可选）；NAT VPS 需在控制台映射 6443→443、7443→7443
- [ ] **81 端口不需要放行公网**，管理界面通过 `https://nginx.teraai.cn:6443:6443` 访问

### 2.2 域名要求

- [ ] 域名：`teraai.cn`
- [ ] DNS A 记录指向云服务器公网 IP：
  - `www.teraai.cn` → 云服务器 IP（你的导航网站）
  - `nginx.teraai.cn` → 云服务器 IP（NPM 管理界面）
  - `headscale.teraai.cn` → 云服务器 IP（Headscale 控制面）
  - `derper.teraai.cn` → 云服务器 IP（Derper 入口，可选）
- [ ] 如果家里服务想用子域名，也需要相应 DNS 记录：
  - `ha.teraai.cn` → 云服务器 IP（NPM 反代到家里 Home Assistant）

### 2.3 AliDNS API 密钥（用于自动签发 SSL 证书）

> 本项目使用 **acme.sh + AliDNS API** 通过 DNS-01 验证自动签发通配符证书 `*.teraai.cn`。

- [ ] 登录 [阿里云控制台](https://ram.console.aliyun.com/users) → 创建 RAM 用户
- [ ] 为该用户添加权限策略：`AliyunDNSFullAccess`
- [ ] 创建 AccessKey，记录：

### 2.4 Headscale（自建控制面，无需注册任何账号）

本项目的 Tailscale 控制面由 Headscale 提供，**不需要注册 Tailscale 账号、也不需要申请 Auth Key**。

- 节点认证用的 pre-auth key 由 `deploy.sh` 调用 Headscale CLI 自动生成（90 天过期、可复用）
- 家里主机和其他设备接入时，把登录服务器指向 Headscale 即可：
  `sudo tailscale up --login-server=https://headscale.teraai.cn:7443 --authkey=<key> --reset`
- 设备上仍然使用官方 Tailscale 客户端，协议完全兼容

### 2.5 安装 Docker

如果云服务器尚未安装 Docker：

```bash
# 一键安装 Docker
curl -fsSL https://get.docker.com | sh

# 将当前用户加入 docker 组（需重新登录生效）
sudo usermod -aG docker $USER

# 验证
docker --version
docker compose version
```

---

## 3. 项目结构

```
nginx-deploy/
├── compose.yaml                # 主入口：include 所有子服务
├── .env                        # 环境变量（敏感信息，不提交 Git）
├── .env.example                # 环境变量模板
├── .gitignore
├── docs/
│   ├── deployment-guide.md     # 本文档
│   └── ssl-cert-plan.md        # SSL 方案设计文档
├── scripts/                    # 一键部署与证书管理脚本
│   ├── deploy.sh               # 一键部署主入口
│   ├── init-db.py              # 预生成 NPM SQLite 数据库
│   ├── issue-cert.sh           # 首次签发 SSL 证书
│   ├── renew-cert.sh           # 自动续签证书
│   ├── sync-cert-to-npm.sh     # 同步证书到 NPM 并 reload
│   ├── uninstall.sh            # 一键卸载/清理
│   └── lib/
│       └── acme-common.sh      # 证书脚本共享库（acme.sh 镜像版本、通用函数）
├── config/
│   └── services.yml            # 预定义的基础服务（可选）
├── certbot/                    # acme.sh 证书管理
│   ├── acme-home/              # acme.sh 账号与状态
│   └── conf/                   # 签发后的证书文件
├── headscale/                  # Headscale 自建控制面
│   ├── compose.yaml            # Headscale 服务定义
│   ├── config/
│   │   ├── config.yaml.template  # 配置模板（入库）
│   │   └── config.yaml         # 由 deploy.sh 渲染生成（不入库）
│   └── data/                   # SQLite 数据、Noise 密钥（自动创建）
├── tailscale/                  # Tailscale 网络核心
│   ├── compose.yaml            # Tailscale 服务定义
│   └── state/                  # tailscaled.state（自动创建）
├── npm/                        # Nginx Proxy Manager
│   ├── compose.yaml            # NPM 服务定义
│   ├── data/                   # 数据库 + 配置（自动创建）
│   └── letsencrypt/            # NPM 内部证书目录
└── derper/                     # Derper DERP 中继（可选）
    ├── compose.yaml            # Derper 服务定义
    └── Dockerfile              # Derper 镜像构建文件
```

---

## 4. 配置文件说明

### 4.1 `.env` 环境变量

```bash
# ============================================
# 基础配置
# ============================================

# 云服务器在 Headscale 网络中的主机名
TAILSCALE_HOSTNAME=cloud-server

# 是否接受 Headscale 下发的 DNS 配置
TS_ACCEPT_DNS=true

# ============================================
# Headscale 自建控制面
# ============================================

# Headscale 版本锁定
HEADSCALE_IMAGE_TAG=0.29.8

# 控制面对外地址（DNS A 记录需指向云服务器）
HEADSCALE_URL=https://headscale.teraai.cn:7443

# Headscale 监听端口（防火墙需放行）
HEADSCALE_PORT=7443

# Headscale 用户名（节点归属，deploy.sh 自动创建）
HEADSCALE_USER=cloud

# NPM 对外端口（NAT VPS 外网 6443 → 内网 443）
NPM_PUBLIC_PORT=6443

# ============================================
# NPM 版本锁定
# ============================================

# 锁定 NPM 版本，保证预填充数据库兼容
# 升级前需重新测试 init-db.py
NPM_IMAGE_TAG=2.11.3

# ============================================
# SSL 证书配置（acme.sh + AliDNS）
# ============================================

# 主域名（通配符证书仅覆盖 *.teraai.cn，不覆盖裸域名 teraai.cn）
DOMAIN=teraai.cn

# Let's Encrypt 注册邮箱
LETSENCRYPT_EMAIL=admin@teraai.cn

# 阿里云 DNS API 密钥（用于 DNS-01 验证）
# 从 https://ram.console.aliyun.com/users 获取
ALI_KEY=LTAIxxxxxxxxxxxxxxxx
ALI_SECRET=xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx

# ============================================
# Derper 配置（可选）
# ============================================

# Derper 域名
DERP_DOMAIN=derper.teraai.cn

# Derper HTTP 内部端口（不需要暴露到宿主机，NPM 反代）
DERP_HTTP_PORT=8080

# Derper STUN UDP 端口（必须暴露到宿主机）
DERP_STUN_PORT=3478
```

### 4.2 `compose.yaml`（主入口）

主文件只负责 `include` 各子服务，一目了然：

```yaml
include:
  - ./headscale/compose.yaml
  - ./tailscale/compose.yaml
  - ./npm/compose.yaml
  - ./derper/compose.yaml
```

> 💡 `include` 合并后所有服务在同一个命名空间，跨文件的 `network_mode: service:tailscale` 引用完全正常。

### 4.3 `tailscale/compose.yaml`

Tailscale 作为网络核心层，所有公网端口在此映射：

```yaml
services:
  tailscale:
    image: tailscale/tailscale:v1.82.0
    container_name: tailscale
    hostname: ${TAILSCALE_HOSTNAME:-cloud-server}
    restart: unless-stopped
    cap_add:
      - NET_ADMIN
      - NET_RAW
    devices:
      - /dev/net/tun:/dev/net/tun
    sysctls:
      - net.ipv4.ip_forward=1
      - net.ipv6.conf.all.forwarding=1
    volumes:
      - ./tailscale/state:/var/lib/tailscale
    environment:
      # pre-auth key 由 deploy.sh 调用 headscale CLI 自动生成后注入
      - TS_AUTHKEY=${TS_AUTHKEY:-}
      # 自建 Headscale 控制面地址
      - TS_EXTRA_ARGS=--login-server=${HEADSCALE_URL:?HEADSCALE_URL not set in .env}
      - TS_STATE_DIR=/var/lib/tailscale
      - TS_USERSPACE=false
      - TS_ACCEPT_DNS=${TS_ACCEPT_DNS:-true}
    ports:
      - "80:80"
      - "443:443"
      - "127.0.0.1:81:81"
      - "41641:41641/udp"
      - "${DERP_STUN_PORT:-3478}:${DERP_STUN_PORT:-3478}/udp"
    healthcheck:
      test: ["CMD", "tailscale", "status"]
      interval: 30s
      timeout: 10s
      retries: 3
      start_period: 10s
    logging:
      driver: json-file
      options:
        max-size: 10m
        max-file: 3
```

### 4.4 `headscale/compose.yaml`

Headscale 是自建控制面，独立监听 7443 端口，TLS 直接使用 acme.sh 签发的通配符证书（不走 NPM 反代，否则与 Tailscale 容器形成循环依赖）：

```yaml
services:
  headscale:
    image: headscale/headscale:${HEADSCALE_IMAGE_TAG:-0.29.8}
    container_name: headscale
    restart: unless-stopped
    command: serve
    volumes:
      - ./headscale/config:/etc/headscale
      - ./headscale/data:/var/lib/headscale
      - ./certbot/conf:/certs:ro
    ports:
      - "${HEADSCALE_PORT:-7443}:8443"
    logging:
      driver: json-file
      options:
        max-size: 10m
        max-file: 3
```

配置文件 `headscale/config/config.yaml` 由 `deploy.sh` 用 `config.yaml.template` 渲染生成（`server_url`、证书路径、MagicDNS base_domain 随 `.env` 变化），不提交到 Git。关键配置点：

- `derp.urls: []`：不拉取官方 DERP map（云服务器访问不了 controlplane.tailscale.com）
- `derp.paths`：指向 `derp-map.yaml`，`ENABLE_DERPER=true` 时由 deploy.sh 写入自建 Derper 区域（ID 900）
- `dns.override_local_dns: false`：不接管节点本地 DNS，避免影响家里机器
- `tls_cert_path` / `tls_key_path`：指向挂载的 `*.teraai.cn` 通配符证书

### 4.5 `npm/compose.yaml`

NPM 共享 Tailscale 的网络命名空间，可直接访问 tailnet IP：

```yaml
services:
  npm:
    image: jc21/nginx-proxy-manager:${NPM_IMAGE_TAG:-latest}
    container_name: npm
    restart: unless-stopped
    network_mode: service:tailscale
    volumes:
      - ./npm/data:/data
      - ./npm/letsencrypt:/etc/letsencrypt
      - ./certbot/conf:/certs:ro
    depends_on:
      - tailscale
    environment:
      - DB_SQLITE_FILE=/data/database.sqlite
    healthcheck:
      test: ["CMD", "curl", "-sf", "http://127.0.0.1:81/api/"]
      interval: 30s
      timeout: 10s
      retries: 3
      start_period: 10s
    logging:
      driver: json-file
      options:
        max-size: 10m
        max-file: 3
```

> ⚠️ **务必使用 `${NPM_IMAGE_TAG}` 锁定版本**，不要用 `latest`。预填充数据库脚本依赖特定表结构。

### 4.6 `derper/compose.yaml`

Derper 是可选服务，带有 `profiles: [derper]`，默认不启动。需要时会自动 multi-stage build：

```yaml
services:
  derper:
    build:
      context: .
      args:
        - GOPROXY=${GOPROXY:-https://proxy.golang.org,direct}
    container_name: derper
    restart: unless-stopped
    network_mode: service:tailscale
    profiles:
      - derper
    environment:
      - DERP_HOSTNAME=${DERP_DOMAIN:-}
      - DERP_HTTP_PORT=${DERP_HTTP_PORT:-8080}
    # 必须写成一行，YAML 的 > 折叠换行符会导致 derper 参数被 shell 当成独立命令
    command: >
      /bin/sh -c 'if [ -z "$${DERP_HOSTNAME}" ]; then echo "ERROR: DERP_DOMAIN is not set in .env" && exit 1; fi && echo "Starting derper on HTTP port $${DERP_HTTP_PORT}..." && derper -hostname $${DERP_HOSTNAME} -a :$${DERP_HTTP_PORT} -stun -stun-port ${DERP_STUN_PORT:-3478}'
    depends_on:
      - tailscale
    healthcheck:
      test: ["CMD", "curl", "-sf", "http://127.0.0.1:${DERP_HTTP_PORT:-8080}/"]
      interval: 30s
      timeout: 10s
      retries: 3
      start_period: 10s
    logging:
      driver: json-file
      options:
        max-size: 10m
        max-file: 3
```

### 4.7 `derper/Dockerfile`

```dockerfile
# 构建阶段
FROM golang:1.26-alpine AS builder
ARG GOPROXY=https://proxy.golang.org,direct
ARG DERP_VERSION=v1.80.0
WORKDIR /app

# 设置 Go 代理（国内环境可加速）
RUN go env -w GOPROXY=${GOPROXY}

# 安装指定版本的 derper
RUN go install tailscale.com/cmd/derper@${DERP_VERSION}

# 运行阶段
FROM alpine:3.20
RUN apk add --no-cache ca-certificates
COPY --from=builder /go/bin/derper /usr/local/bin/derper
# 使用 CMD 而非 ENTRYPOINT，让 compose.yaml 的 command 能完全覆盖
CMD ["derper"]
```

### 4.8 `config/services.yml`（可选，预定义基础服务）

首次部署时，`deploy.sh` 会读取此文件，由 `init-db.py` 预生成数据库时一并创建预定义的 Proxy Host。

```yaml
services:
  - name: nginx_ui
    domain: nginx.teraai.cn
    target: http://127.0.0.1:81

  - name: home_assistant
    domain: ha.teraai.cn
    target: http://100.101.7.100:8123
    websocket: true
```

> 如果你不需要预定义，可以留空或删除此文件。后续所有服务都通过 NPM Web UI 手动添加。

### 4.9 `.gitignore`

```
.env
tailscale/state/*
npm/data/*
npm/letsencrypt/*
certbot/acme-home/*
certbot/conf/*
headscale/data/*
headscale/config/config.yaml
headscale/config/derp-map.yaml
logs/*
!*/.gitkeep
```

---

## 5. 部署步骤（一键部署）

### 5.1 克隆项目并进入目录

```bash
cd /opt  # 或你喜欢的目录
git clone <仓库地址> nginx-deploy
cd nginx-deploy
```

### 5.2 创建环境变量文件

```bash
cp .env.example .env
nano .env  # 或 vim，按需编辑
```

编辑 `.env`，填入你的实际值：

```bash
TAILSCALE_HOSTNAME=my-cloud-server
TS_ACCEPT_DNS=true

HEADSCALE_URL=https://headscale.teraai.cn:7443

DOMAIN=teraai.cn
LETSENCRYPT_EMAIL=admin@teraai.cn
ALI_KEY=LTAIxxxxxxxxxxxxxxxx
ALI_SECRET=xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx

DERP_DOMAIN=derper.teraai.cn
DERP_HTTP_PORT=8080
DERP_STUN_PORT=3478
```

### 5.3 一键部署

```bash
./scripts/deploy.sh
```

`deploy.sh` 会自动完成以下步骤：

1. 使用 `acme.sh` 签发通配符证书 `*.teraai.cn`（不覆盖裸域名）
2. 渲染 Headscale 配置（`headscale/config/config.yaml` + `derp-map.yaml`）并启动 Headscale
3. 创建 Headscale 用户并生成 pre-auth key（不写回 `.env`）
4. 启动 `tailscale` 容器，用 pre-auth key 自动认证接入 Headscale
5. **预填充 NPM 数据库**：
   - 运行 `scripts/init-db.py`，生成预配置的 `database.sqlite`
   - 数据库包含默认用户、通配符证书记录、基础 Proxy Host
   - 证书文件复制到 `./npm/data/custom_ssl/npm-1/`
6. 启动 `npm` 容器，NPM 启动后直接读取预配置，无需任何手动操作
7. **如果 `ENABLE_DERPER=true`**：自动 build 并启动 Derper（DERP map 已在第 2 步写入 Headscale 配置）
8. 设置 cron 自动续签

部署完成后，你会看到输出信息：

```
✅ 部署完成！
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
🌐 管理界面: https://nginx.teraai.cn:6443
🔐 控制面:   https://headscale.teraai.cn:7443
📧 默认账号: admin@example.com
⚠️  首次登录后请立即修改默认密码
━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
```

### 5.4 验证部署

```bash
# 查看所有服务状态
docker compose ps

# 查看各服务日志
docker compose logs -f headscale
docker compose logs -f tailscale
docker compose logs -f npm

# 查看 Headscale 节点（cloud-server 应已注册）
docker exec headscale headscale nodes list
```

### 5.5 访问 NPM 管理界面

部署完成后，NPM 管理界面通过 **HTTPS** 访问：

```
https://nginx.teraai.cn:6443
```

**⚠️ 重要安全提醒：**
- **81 端口不暴露在公网**，不要在你的云服务器防火墙中放行 81 端口
- 管理界面只能通过 `https://nginx.teraai.cn:6443` 访问（外网 6443 映射到 NPM 的 443，由 NPM 自身反代）
- 首次登录后**务必立即修改默认密码**

---

## 6. Nginx Proxy Manager 配置指南

### 6.1 SSL 证书说明

本项目**不依赖 NPM 内置的 Let's Encrypt 功能**。证书由独立的 `acme.sh` 管理：

- **签发方式**：acme.sh + AliDNS API + DNS-01 验证
- **证书类型**：ECDSA P-256 通配符证书（`*.teraai.cn`）
- **覆盖范围**：覆盖所有子域名（`nginx.teraai.cn`、`derper.teraai.cn`、`ha.teraai.cn` 等）
- **不覆盖**：裸域名 `teraai.cn`。如需访问裸域名，建议 DNS 添加 `www` 子域名或使用 `www.teraai.cn`
- **自动续签**：`renew-cert.sh` 每周运行一次，`acme.sh --cron` 自动检测并续签

#### 证书文件位置

宿主机上：
```
certbot/conf/live/teraai.cn/
├── fullchain.pem   # 证书 + 中间证书
└── privkey.pem     # 私钥
```

NPM 容器内（通过卷挂载）：
```
/certs/live/teraai.cn/
```

#### 首次部署时证书如何进入 NPM？

**不依赖 NPM 内部 API**。`deploy.sh` 脚本通过以下方式自动完成：

1. `issue-cert.sh` 签发证书到 `./certbot/conf/live/teraai.cn/`
2. `init-db.py` 预生成 NPM 的 `database.sqlite`，包含：
   - 默认用户 `admin@example.com`
   - 通配符证书记录（指向 `./custom_ssl/npm-1/`）
   - 基础 Proxy Host（`nginx.teraai.cn`、`www.teraai.cn`）
3. 证书文件复制到 `./npm/data/custom_ssl/npm-1/`
4. NPM 容器启动后自动识别，无需任何手动操作

#### 自动续签

`renew-cert.sh` 每周运行一次：
1. `acme.sh --cron` 检测并续签证书
2. 新证书复制到 `./npm/data/custom_ssl/npm-1/`
3. `docker compose exec npm nginx -s reload` 热重载 Nginx 加载新证书（无需重启容器）
4. 重启 Headscale 容器加载新证书（Headscale 直接使用证书文件做 TLS）

> ⚠️ **NPM 版本已锁定**，升级版本前需重新测试 `init-db.py` 的兼容性。

### 6.2 添加云服务器默认站点

`www.teraai.cn` 作为你的导航页/首页，首次部署时已由脚本自动创建。如果你需要修改：

1. 登录 `https://nginx.teraai.cn:6443`
2. 点击 **Hosts** → **Proxy Hosts**
3. 找到 `www.teraai.cn` 条目，点击编辑
4. 根据你的实际情况修改 Forward 目标：
   - **静态网页**：Forward 到云服务器上的某个本地服务
   - **反代到家里**：Forward 到家里 Tailscale IP:端口
   - **其他云服务商**：Forward 到对应地址
5. **SSL** 标签页：选择 `*.teraai.cn` 通配符证书（Custom）
6. 点击 **Save**

### 6.3 添加家里服务的反向代理

假设家里有一台 Home Assistant 运行在 Tailscale IP `100.a.b.c:8123`：

1. 登录 `https://nginx.teraai.cn:6443`
2. 点击 **Hosts** → **Proxy Hosts** → **Add Proxy Host**
3. 填写：
   - **Domain Names**: `ha.teraai.cn`
   - **Scheme**: `http`
   - **Forward Hostname / IP**: `100.a.b.c`
   - **Forward Port**: `8123`
4. **SSL** 标签页：
   - **SSL Certificate**: 选择 `*.teraai.cn` 通配符证书（Custom）
   - **Force SSL**: ✅
   - **HTTP/2 Support**: ✅
5. **Advanced** 标签页（可选，某些服务需要）：

如果家里服务需要 WebSocket 支持（如 Home Assistant），在 Advanced 标签页添加：

```nginx
proxy_set_header Upgrade $http_upgrade;
proxy_set_header Connection "upgrade";
proxy_read_timeout 86400;
```

6. 点击 **Save**

现在访问 `https://ha.teraai.cn`，流量路径是：

```
你 → https://ha.teraai.cn → 云服务器 NPM (TLS 终结)
  → tailnet (100.a.b.c:8123) → 家里 Home Assistant
```

### 6.4 NPM 管理界面域名

`nginx.teraai.cn` 反代到 NPM 自身的管理界面（端口 81），**首次部署时已由脚本自动创建**。

如果你需要手动查看或修改配置：

1. 登录 `https://nginx.teraai.cn:6443`
2. **Hosts** → **Proxy Hosts**
3. 找到 `nginx.teraai.cn` 条目：
   - **Forward Hostname / IP**: `127.0.0.1`
   - **Forward Port**: `81`
4. **SSL** 标签页：
   - **SSL Certificate**: `*.teraai.cn` 通配符证书（Custom）
   - **Force SSL**: ✅
   - **HTTP/2 Support**: ✅

> 🔒 管理界面始终通过 `https://nginx.teraai.cn:6443` 访问，81 端口不暴露在公网。

### 6.5 添加更多家里服务

按照同样的方式添加其他服务。所有子域名**共用同一个通配符证书**：

| 服务 | 域名 | 目标 IP:端口 | 特殊配置 |
|------|------|-------------|---------|
| Home Assistant | `ha.teraai.cn` | `100.a.b.c:8123` | WebSocket |
| NAS 管理页 | `nas.teraai.cn` | `100.a.b.c:5000` | - |
| 个人博客 | `blog.teraai.cn` | `100.a.b.c:8080` | - |
| 开发环境 | `dev.teraai.cn` | `100.a.b.c:3000` | WebSocket |

> 💡 **推荐用子域名**（`ha.teraai.cn`）而不是路径（`teraai.cn/ha`），因为路径反代可能会遇到 cookie path、资源引用等问题。
> 💡 **SSL 证书不需要单独申请**，所有 `*.teraai.cn` 子域名都使用同一个通配符证书。

### 6.6 配置你的导航页（www.teraai.cn）

`www.teraai.cn` 是你自己的网站导航，**首次部署时已由脚本自动创建基础反代**。

如果你需要修改：

1. 登录 `https://nginx.teraai.cn:6443`
2. **Hosts** → **Proxy Hosts**
3. 找到 `www.teraai.cn` 条目并编辑
4. 根据你的实际情况修改 Forward 目标：
   - **静态网页**：Forward 到云服务器上的某个本地服务/目录
   - **反代到家里**：Forward 到家里 Tailscale IP:端口
   - **其他云服务商**：Forward 到对应地址
5. **SSL** 标签页：选择 `*.teraai.cn` 通配符证书（Custom）

> 这个站点完全由你掌控，按你的需求配置即可。

---

## 7. Derper 配置（可选）

### 7.1 启动 Derper

```bash
# 带 derper profile 启动
docker compose --profile derper up -d --build

# 查看日志
docker compose logs -f derper
```

### 7.2 在 NPM 中添加 Derper 反代

1. 登录 NPM 管理界面
2. **Hosts** → **Proxy Hosts** → **Add Proxy Host**
3. 填写：
   - **Domain Names**: `derper.teraai.cn`
   - **Scheme**: `http`
   - **Forward Hostname / IP**: `127.0.0.1`
   - **Forward Port**: `8080`（`DERP_HTTP_PORT` 的值）
4. **SSL** 标签页：
   - **SSL Certificate**: 选择 `*.teraai.cn` 通配符证书（Custom）
   - **Force SSL**: ✅
5. **Advanced** 标签页添加（WebSocket 支持）：

```nginx
proxy_set_header Upgrade $http_upgrade;
proxy_set_header Connection "upgrade";
proxy_read_timeout 86400;
proxy_buffering off;
```

6. 点击 **Save**

### 7.3 DERP map：Headscale 自动下发，无需手动配置

当 `.env` 中 `ENABLE_DERPER=true` 时，`deploy.sh` 会自动生成 `headscale/config/derp-map.yaml`：

```yaml
regions:
  900:
    regionid: 900
    regioncode: cloud-derp
    regionname: Cloud DERP
    nodes:
      - name: 900a
        regionid: 900
        hostname: derper.teraai.cn
        derpport: 6443
        stunport: 3478
```

Headscale 通过 `derp.paths` 加载该文件，并自动把 900 号区域下发给所有节点——
不需要像官方 Tailscale 那样手动在控制台粘贴 `derpMap` JSON。你的设备在无法 P2P 直连时，会通过这个节点中继。

> 注意：`derp.urls` 为空，节点只使用自建 DERP（云服务器无法访问官方 DERP map 源）。这是一个单点，如自建 Derper 宕机则仅剩 P2P 直连。

### 7.4 验证 Derper 是否工作

```bash
# 在云服务器上查看 derper 日志
docker compose logs -f derper

# 在任一设备上查看 DERP map 是否包含自建区域
tailscale debug derp-map | grep -A6 900

# 在家里主机上查看当前使用的 DERP
tailscale netcheck
```

如果在 netcheck 输出中看到 900 号区域的延迟数据，说明自定义 DERP 已生效。

### 7.5 关闭 Derper

```bash
# 停止并删除 Derper 容器
docker compose --profile derper down

# 或者修改 .env 中 ENABLE_DERPER=false，然后重新运行 deploy.sh
```

---

## 8. 家里主机配置

### 8.1 安装 Tailscale

```bash
# Linux
curl -fsSL https://tailscale.com/install.sh | sh

# macOS / Windows / iOS / Android
# 下载客户端: https://tailscale.com/download
```

### 8.2 登录并加入 Headscale 网络

**方式一：pre-auth key（推荐）**

在云服务器上生成 key：

```bash
docker exec headscale headscale preauthkeys create --user cloud --reusable
```

然后在家里主机执行：

```bash
sudo tailscale up --login-server=https://headscale.teraai.cn:7443 --authkey=<key> --reset
```

**方式二：交互式注册**

```bash
sudo tailscale up --login-server=https://headscale.teraai.cn:7443
```

命令输出一个 `mkey:...` 后，在云服务器上完成注册：

```bash
docker exec headscale headscale nodes register --user cloud --key mkey:xxxxxxxx
```

### 8.3 查看 Tailscale IP

```bash
tailscale ip -4
# 输出: 100.a.b.c
```

把这个 IP 填入 NPM 的反向代理配置中。

### 8.4（可选）宣告家里局域网路由

如果你希望云服务器也能访问家里局域网的其他设备（如打印机、路由器）：

```bash
# 假设家里局域网是 192.168.1.0/24
sudo tailscale up --login-server=https://headscale.teraai.cn:7443 --advertise-routes=192.168.1.0/24 --accept-dns=false --reset
```

然后在云服务器上批准路由：

```bash
# 查看节点宣告的路由
docker exec headscale headscale nodes list -o json-line

# 批准路由（<id> 为节点 ID）
docker exec headscale headscale routes approve -i <id> -r 192.168.1.0/24
```

### 8.5 家里服务部署

家里的 Nginx / Home Assistant / NAS 等按你自己的习惯部署即可。关键是：

- 服务监听在 `127.0.0.1` 或局域网 IP 上（不要暴露在公网）
- Tailscale 已安装并在线
- 记住各服务的端口号，填入 NPM 反代配置

> 🔒 **家里不需要独立 HTTPS 证书**。云服务器 NPM 已经提供 HTTPS，云→家走 Tailscale WireGuard 加密，双层安全。

---

## 9. 日常维护

### 9.1 查看服务状态

```bash
# 所有服务（一目了然）
docker compose ps

# 各服务日志
docker compose logs -f headscale
docker compose logs -f tailscale
docker compose logs -f npm

# Headscale 节点管理
docker exec headscale headscale nodes list
docker exec headscale headscale users list

# Derper 日志（如果已启动）
docker compose logs -f derper
```

### 9.2 重启服务

```bash
# 重启核心服务
docker compose restart

# 重启单个服务
docker compose restart npm

# 重启 Derper（如果已启动）
docker compose --profile derper restart derper
```

### 9.3 更新镜像

```bash
# 拉取最新镜像（核心服务）
docker compose pull

# 重建并启动 Derper（自动 build）
docker compose --profile derper up -d --build

# 全部重建（核心 + Derper，先拉取最新镜像）
docker compose pull && docker compose --profile derper up -d --build
```

### 9.4 备份

定期备份以下目录：

```bash
# 一键备份全部（含 .env）
tar czf nginx-deploy-backup-$(date +%Y%m%d).tar.gz \
  .env \
  npm/data \
  certbot/conf \
  certbot/acme-home \
  tailscale/state \
  headscale/data
```

### 9.5 恢复

```bash
# 解压备份到项目根目录
tar xzf nginx-deploy-backup-20260524.tar.gz

# 确保 .env 已恢复后，重启所有服务
docker compose up -d
```

### 9.6 卸载与重新部署

如需彻底清理环境（例如测试一键部署能力），使用提供的清理脚本：

```bash
# 交互式清理（会提示确认）
./scripts/uninstall.sh

# 自动化测试：跳过确认
./scripts/uninstall.sh --yes

# 保留 Tailscale/Headscale：不删除容器和认证状态，避免节点重新认证
./scripts/uninstall.sh --yes --keep-tailscale
```

清理完成后，直接重新运行 `./scripts/deploy.sh` 即可重新部署。

> ⚠️ **注意**：完整清理会删除 `certbot/` 目录，导致 acme.sh 丢失已申请的证书记录。Let's Encrypt 对同一域名有速率限制（每周最多 50 张新证书），**不要频繁完整清理+重部署**。如需频繁测试，建议保留 `certbot/` 目录，或在 `issue-cert.sh` 中临时切换到 Let's Encrypt Staging 环境。

---

## 10. 故障排查

### 10.1 Tailscale 无法认证

**现象**：`docker logs tailscale` 显示认证失败或反复重试。

**排查**：

```bash
# 确认 Headscale 健康（HEADSCALE_URL 域名需解析到本机，7443 已放行）
curl -k https://headscale.teraai.cn:7443/health

# 查看 Headscale 日志
docker compose logs -f headscale

# 手动生成 pre-auth key 并触发认证
docker exec headscale headscale preauthkeys create --user cloud --reusable
docker exec -it tailscale tailscale up --login-server=https://headscale.teraai.cn:7443 --authkey=<key>

# 如果 tailscale/state 残留了旧控制面（如 login.tailscale.com）的登录状态，清除后重新认证
docker compose stop tailscale
rm -rf tailscale/state/*
docker compose up -d tailscale

# 查看详细状态
docker exec tailscale tailscale status
docker exec tailscale tailscale netcheck
```

### 10.2 SSL 证书问题

**现象**：访问 `https://xxx.teraai.cn` 时浏览器提示证书错误，或证书已过期。

**排查步骤**：

1. **确认证书是否有效**：
   ```bash
   openssl x509 -in certbot/conf/live/teraai.cn/fullchain.pem -noout -dates
   ```

2. **手动执行续签**：
   ```bash
   ./scripts/renew-cert.sh
   ```

3. **检查 acme.sh 日志**：
   ```bash
   docker run --rm -v ./certbot/acme-home:/acme.sh neilpang/acme.sh:3.1.0 --list
   ```

4. **确认 NPM 中的证书是否已同步**：
   ```bash
   # 查看 NPM custom_ssl 目录
   ls -la npm/data/custom_ssl/
   ```

5. **检查 AliDNS API 密钥**：
   ```bash
   grep ALI .env
   ```

### 10.3 无法访问家里服务

**现象**：`https://ha.teraai.cn` 返回 502 Bad Gateway。

**排查步骤**：

1. **确认家里 Tailscale 在线**：
   ```bash
   # 在云服务器上执行
   docker exec tailscale tailscale status
   # 确认家里主机出现在列表中
   ```
2. **确认家里 IP 可达**：
   ```bash
   # 在云服务器上执行
   docker exec tailscale tailscale ping 100.a.b.c
   docker exec tailscale wget -qO- http://100.a.b.c:8123
   ```
3. **确认家里服务监听正确**：
   ```bash
   # 在家里主机上执行
   sudo ss -tlnp | grep 8123
   # 确认监听在 0.0.0.0:8123 或 tailscale IP:8123，不是 127.0.0.1:8123
   ```
4. **检查 NPM 配置**：Forward Hostname / IP 是否正确？Scheme 是 http 还是 https？

### 10.4 Derper 无法连接

**现象**：`tailscale netcheck` 没有显示自定义 DERP。

**排查**：

```bash
# 检查 derper 是否运行
docker compose ps

# 检查 derper 日志
docker compose logs derper

# 测试 derper 的 HTTPS 可达性（从外部）
curl -I https://derper.teraai.cn

# 检查 Headscale 是否下发了 DERP map
tailscale debug derp-map | grep 900
cat headscale/config/derp-map.yaml
docker compose logs headscale | grep -i derp
```

### 10.5 NPM 管理界面无法访问

**现象**：`https://nginx.teraai.cn:6443` 无法打开。

**排查**：

1. **确认域名解析正确**：
   ```bash
   dig nginx.teraai.cn
   # 确认指向云服务器公网 IP
   ```

2. **确认 443 端口可达**：
   ```bash
   curl -I https://nginx.teraai.cn:6443
   # 如果证书错误但返回 HTTP 200，说明服务正常
   ```

3. **检查 NPM 是否运行**：`docker compose ps`

4. **检查 NPM 日志**：`docker compose logs npm`

5. **确认 `nginx.teraai.cn` 的 Proxy Host 配置存在**：
   ```bash
   # 在宿主机上查看 NPM 数据库中的配置
   # 或者直接访问 http://127.0.0.1:81 检查
   ```

---

## 11. 安全建议

### 11.1 NPM 管理界面

- `nginx.teraai.cn` 暴露在公网（走 443 HTTPS），NPM 有登录密码保护
- **81 端口不暴露公网**，管理界面只能通过 HTTPS 域名访问
- ✅ 首次登录后立即修改默认密码
- ✅ 考虑启用 NPM 的 Two-Factor Authentication
- ✅ 在 Headscale 的 ACL policy 中可以进一步限制设备访问权限

### 11.5 文件权限与环境变量

```bash
# .env 包含 AliDNS API 密钥，必须限制访问权限
chmod 600 .env

# NPM 数据目录可能需要调整属主（NPM 容器内 UID 可能不同）
mkdir -p npm/data npm/letsencrypt
docker compose up -d npm
# 如遇到权限问题，查看容器日志后调整：
# sudo chown -R 911:911 npm/data
```

- ✅ `deploy.sh` 使用 `read_env_var()` 函数安全读取 `.env`，**不会通过 `source .env` 将密钥导出到全局环境**，避免子进程继承敏感变量
- ✅ `acme-common.sh` 同样使用 `read_env_var()`，仅在脚本内部使用变量，不泄漏到外部
- ✅ 不要在命令行中直接导出 `ALI_SECRET` 等敏感变量

### 11.6 防火墙配置

如果云服务器使用 UFW：
```bash
sudo ufw allow 80/tcp
sudo ufw allow 443/tcp
sudo ufw allow 7443/tcp      # Headscale 控制面
sudo ufw allow 41641/udp   # （可选）WireGuard P2P
# 81 端口不要放行！
# sudo ufw deny 81/tcp
```

### 11.7 pre-auth key 过期

deploy.sh 生成的 pre-auth key 默认 90 天过期。到期后容器节点需要重新认证：

1. 生成新 key：`docker exec headscale headscale preauthkeys create --user cloud --reusable`
2. 删除 `./tailscale/state/` 下的旧状态文件
3. `TS_AUTHKEY=<key> docker compose up -d tailscale` 重新认证

> 只要 `tailscale/state` 状态目录不删除、节点未被 Headscale 踢出，容器重启不需要重新认证，90 天过期只影响新认证。

### 11.2 Tailscale / Headscale

- ✅ pre-auth key 设置为 **Reusable**，有效期 90 天，由 deploy.sh 自动生成不落盘
- ✅ 定期 `docker exec headscale headscale nodes list` 检查，移除不认识的设备
- ✅ 可在 `headscale/config/config.yaml` 中配置 `policy.path` 使用 ACL 限制设备之间的访问权限
- ✅ `headscale/data` 包含 Noise 私钥和节点数据库，备份时注意保密

### 11.3 Derper

- ✅ Derper 仅中继本网络节点的端到端加密流量，无法解密内容
- ✅ 如果不需要，保持 Derper 关闭（`docker compose --profile derper down`）

### 11.4 家里服务

- ✅ 家里服务不要暴露在公网（不要映射路由器端口）
- ✅ 敏感服务（如 NAS 管理页）在 NPM 中配置 **Access List** 限制 IP

---

*文档版本: 3.0*
*最后更新: 2026-12-06*
