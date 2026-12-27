# 03 · Docker 部署（官方推荐路径）

> 本篇回答：如何用 Docker Compose 把 Dify 全栈拉起来，`.env` / `envs/*.env` 各配置项详解。
> 证据：`docker/README.md`（官方步骤）、`docker/docker-compose.yaml`（服务拓扑与镜像 tag）、`docker/.env.example`（必需键）。

## 一、前置条件

- 安装 Docker（守护进程运行中）+ **Docker Compose v2.35.0 及以上**（`.env` 根目录覆盖优先级需要，`docker/README.md`「Start Dify」）。
  ```bash
  docker compose version   # 须 ≥ 2.35.0
  ```
- OpenSSL（生成沙箱 token）：`openssl version`。

## 二、最小部署步骤（默认 weaviate + postgres + collaboration）

```bash
cd docker
# 1) 生成 .env（从仓库根进 docker 目录）
cp .env.example .env

# 2) 生成沙箱共享 token
openssl rand -hex 32
#    把输出粘到 .env 的 DIFY_AGENT_LOCAL_SANDBOX_AUTH_TOKEN=

# 3) 启动
docker compose up -d
docker compose ps --all
#    等长驻服务 healthcheck 通过；一次性 init_permissions 服务预期退出码 0

# 4) 初始化
#    打开 http://localhost/install 完成首装（若改了对外 HTTP 端口，用对应端口）
```

> `COMPOSE_PROFILES=weaviate,postgresql,collaboration` 已在 `.env.example` 里，默认即选 weaviate + postgres + 协作 profile。
> 换 DB/向量库时改这个 profile 并配对应 `DB_TYPE` / `VECTOR_STORE`。

## 三、服务拓扑（`docker/docker-compose.yaml`）

| 服务 | 镜像（tag） | 说明 |
|------|-------------|------|
| `init_permissions` | busybox | 一次性，权限初始化（预期 exit 0） |
| `api` | `langgenius/dify-api:1.21.0` | Flask/gunicorn，`MODE=api`，:5001 |
| `api_websocket` | `langgenius/dify-api:1.21.0` | profile `collaboration`，实时协作 |
| `worker` | `langgenius/dify-api:1.21.0` | `MODE=worker`，默认 celery 队列 |
| `worker_external_agents` | 同上 | profile，`MODE=external_agent_worker`，专用队列 |
| `worker_beat` | 同上 | `MODE=beat`，celery beat 定时 |
| `web` | `langgenius/dify-web:1.21.0` | 前端 |
| `db_postgres` | `postgres:15-alpine` | profile `postgresql` |
| `db_mysql` | `mysql:8.0` | profile（`DB_TYPE=mysql` 时用） |
| `redis` | `redis:6-alpine` | 队列 + 缓存 + SSE（`--requirepass`） |
| `sandbox` | `langgenius/dify-sandbox:0.2.15` | 代码执行沙箱 |
| `local_sandbox` | `langgenius/dify-agent-local-sandbox:1.21.0` | `shellctl serve :5004 --require-auth-token` |
| `plugin_daemon` | `langgenius/dify-plugin-daemon:0.6.17-local` | 插件守护 |
| `agent_backend` | `langgenius/dify-agent-backend:1.21.0` | dify-agent 服务 |
| `agent_ssrf_proxy` / `ssrf_proxy` | `ubuntu/squid:latest` | SSRF 出站代理 |
| `certbot` | certbot | profile（HTTPS） |
| `nginx` | nginx | 反向代理 + HTTPS |
| `weaviate` | `cr.weaviate.io/...weaviate:1.39.13` | profile `weaviate`，向量库 |
| `oceanbase` / `seekdb` / `qdrant` / `couchbase` | 各 profile | 可选向量库/DB |

> 镜像 tag 全部固定为 `1.21.0`（`docker-compose.yaml:253/430/552/623` 等）。本地自建镜像须对齐 tag（见 01 篇第五节坑位）。

## 四、配置详解

### 4.1 `docker/.env`（必需，仅「需人工配置」项）

`docker/.env` 是**部署时生成的文件**，仓库里只有 `docker/.env.example`——先
`cp docker/.env.example docker/.env` 再填值；compose 读的是 `docker/.env`。
`.env.example` 只放**必须人工填**的键（仓库约定：有默认值的键不进此文件，走 `envs/`）：

| 键 | 说明 | 取值 |
|----|------|------|
| `COMPOSE_PROFILES` | 选 DB/向量库/websocket profile | `weaviate,postgresql,collaboration`（默认） |
| `DIFY_AGENT_LOCAL_SANDBOX_AUTH_TOKEN` | agent↔shellctl 共享密钥 | `openssl rand -hex 32` |

> `.env` 优先级：Compose v2.35+ 下，根 `.env` 覆盖 service 默认。改动现有部署时**编辑现有 `.env` 而非替换**。

### 4.2 `docker/envs/*.env.example`（可选，按需 copy 成对应 .env）

```
docker/envs/
├── middleware.env.example   # 中间件（postgres/redis/weaviate 连接与密码）
└── security.env.example     # 生产安全凭证（上线前必换，docker/README.md「Review...」）
```

| 文件 | 覆盖场景 |
|------|----------|
| `middleware.env` | 自建/外部 postgres、redis、weaviate、`DB_TYPE`/`VECTOR_STORE` 切换 |
| `security.env` | 上线前替换内置凭证（SECRET_KEY、DB 密码等） |

各 service 只加载**分配给它的环境输入**（`docker/README.md`「Configure Dify」）——不要把所有键堆进一个文件。

### 4.3 API 服务 `MODE` 分发（同一镜像多形态）

`api/docker/entrypoint.sh` 按 `MODE` 决定同一 `langgenius/dify-api` 镜像跑什么：

| `MODE` | 运行 | 对应 compose 服务 |
|--------|------|------------------|
| `api`（默认 else 分支） | gunicorn `app:socketio_app` :5001 | `api` / `api_websocket` |
| `worker` | `celery -A celery_entrypoint.celery worker -P gevent` | `worker` |
| `external_agent_worker` | `celery -A external_agent_celery_entrypoint.celery worker` | `worker_external_agents` |
| `beat` | `celery -A app.celery beat` | `worker_beat` |
| `job` | `flask <args>`（一次性） | 手工 `docker run -e MODE=job` |

### 4.4 关键运行变量（worker 队列，K8s 拆分也可用）

`api/docker/entrypoint.sh:112-116` 明确标注这几个变量「支持 Kubernetes 特定队列 worker」：

| 变量 | 默认 | 说明 |
|------|------|------|
| `CELERY_WORKER_QUEUES` | 全队列 | 逗号分隔，限定该 worker 消费哪些队列 |
| `CELERY_WORKER_CONCURRENCY` | 默认 | 并发数 |
| `CELERY_WORKER_POOL` | `gevent` | worker 池 |

> `external_agent_worker` 只接受 `external_agents`（数据）与 `EXTERNAL_AGENTS_CONTROL_QUEUE`（控制）两个队列，混入其它队列名直接 `exit 1`（`entrypoint.sh:16-34`）——**这是会骗人的静默点**：配错队列名 worker 直接起不来，日志在启动前就退出。

## 五、升级 / 排障

```bash
# 升级镜像 tag 后
docker compose pull
docker compose up -d

# 数据库迁移（若 compose 未自动跑）
docker compose run --rm api flask upgrade-db      # 等价 MODE=job

# 健康检查
docker compose exec api curl -f http://localhost:5001/health
docker compose exec worker celery -A celery_entrypoint.celery inspect ping

# 日志
docker compose logs -f api
```

上线前核对：`docker/README.md`「Review configuration after an upgrade」+「Configure HTTPS and telemetry」；生产务必按「security 模板」换内置凭证。

## 六、HTTPS / certbot 落地

> 全部步骤取自官方 `docker/certbot/README.md`；机制取自真实文件
> `docker/certbot/docker-entrypoint.sh`、`docker/certbot/update-cert.template.txt`、
> `docker/nginx/docker-entrypoint.sh`、`docker/nginx/https.conf.template`、
> `docker/nginx/conf.d/default.conf.template`、`docker/docker-compose.yaml`
> （certbot 服务 `:698-714`、nginx 服务 `:718-749`）。

### 6.1 nginx 路由真源（改路由前先读它）

`docker/nginx/conf.d/default.conf.template` 是所有反代路由的落点：

| 前端路径 | upstream | 备注 |
|----------|----------|------|
| `/console/api` `/api` `/v1` `/openapi` `/files` `/mcp` `/.well-known/oauth-protected-resource` `/.well-known/oauth-authorization-server` `/triggers` `/callbacks/human-input/v2/im/` | `api:5001` | 主后端（`:8-89`；`/mcp` `:60`，两条 OAuth 发现 `:67/:73`，`/triggers` `:79`，IM 回调 `:85`） |
| `/socket.io/` | `${NGINX_SOCKET_IO_UPSTREAM}` | 带 `Upgrade`/`Connection: upgrade`（WebSocket/协作，`:20-27`） |
| `/e/` | `plugin_daemon:5002` | 插件钩子，带 `Dify-Hook-Url`（`:47-52`） |
| `/` | `web:3000` | 前端 SSR（`:54-58`） |

`resolver 127.0.0.11 valid=30s ipv6=off`（`:6`，compose 内置 DNS）。每个 location 先
`set $api_upstream api:5001;` 再 `proxy_pass http://$api_upstream;`——**用变量而非字面量**，
这是为了让 nginx 在运行时解析（配合上面的 `resolver`），改名/换 upstream 时要改的是那行 `set`。
HTTPS 不是改这张表，而是给它注入 TLS 段（表尾两个占位符 `${ACME_CHALLENGE_LOCATION}` `:92`、
`${HTTPS_CONFIG}` `:95`）。

### 6.2 开关如何生效（`docker/nginx/docker-entrypoint.sh`）

nginx 启动脚本共 42 行，渲染顺序（不是按变量名，是按脚本顺序）：

1. `:5` 只有 `NGINX_HTTPS_ENABLED=true` 才进 HTTPS 分支；`:7-9` 先判
   `CERTBOT_DOMAIN` 非空**且** `/etc/letsencrypt/live/<domain>/${NGINX_SSL_CERT_FILENAME}`、
   `.../${NGINX_SSL_CERT_KEY_FILENAME}` 两个文件**都存在**，才用 certbot 路径（`:10-11`）；
   否则退回 `/etc/ssl/${NGINX_SSL_CERT_FILENAME}`（`:13-14`，即 legacy 挂载 `docker/nginx/ssl`）。
   ⇒ 证书没签发好就打开 HTTPS，**不会报错**，只是证书路径换成 `/etc/ssl/…`（多半不存在）。
2. `:20` `HTTPS_CONFIG=$(envsubst < /etc/nginx/https.conf.template)` → `:23`
   `envsubst '${HTTPS_CONFIG}' < default.conf.template > /etc/nginx/conf.d/default.conf`。
3. `:27-32` `NGINX_ENABLE_CERTBOT_CHALLENGE=true` → `ACME_CHALLENGE_LOCATION='location /.well-known/acme-challenge/ { root /var/www/html; }'`，
   否则赋**空串**（ACME 验证口就没了）。
4. `:34` 把**当前所有环境变量名**拼成 `$A,$B,...` 交给 `envsubst`，再依次渲染
   `nginx.conf.template`→`nginx.conf`（`:36`）、`proxy.conf.template`→`proxy.conf`（`:37`）、
   `default.conf.template`→`default.conf`（`:39`）。⇒ 后一次渲染会覆盖第 2 步写的 `default.conf`，
   `HTTPS_CONFIG` 已在 `:25` 导出所以仍被替换进去。
5. `:42` `exec nginx -g 'daemon off;'`。

⚠️ `nginx.conf.template:45` 是 `include /etc/nginx/conf.d/*.conf;`——
**`/etc/nginx/conf.d/` 下任何 `.conf` 都会被加载**（生成的 `default.conf` 与你自己放的 `real-ip.conf` 都是）。

### 6.3 签发证书（两阶段，官方口径）

阶段 A —— 先只暴露 ACME 挑战、HTTP 签发：

```bash
cd docker
# docker/.env 追加（占位符换成你的域名/邮箱）
NGINX_SSL_CERT_FILENAME=fullchain.pem
NGINX_SSL_CERT_KEY_FILENAME=privkey.pem
NGINX_ENABLE_CERTBOT_CHALLENGE=true
CERTBOT_DOMAIN=your.domain.com
CERTBOT_EMAIL=admin@your.domain.com
# 可选测试：CERTBOT_OPTIONS=--dry-run   # 改后必须重建 certbot 容器才生效

docker compose --profile certbot up --force-recreate -d
docker compose exec -it certbot /bin/sh /update-cert.sh
```

`/update-cert.sh` **不是仓库里的文件**，是容器启动时生成的：
`docker/certbot/docker-entrypoint.sh:22-25` 用 `sed` 把挂载的 `/update-cert.template.txt`
（挂载点 `docker/docker-compose.yaml:711`）里的 `${CERTBOT_EMAIL}` / `${CERTBOT_DOMAIN}` /
`${CERTBOT_OPTIONS}` 替换成实际值后写出 `/update-cert.sh`，`:27 chmod +x`，`:30 exec "$@"`。
⇒ 改了 `CERTBOT_*` 必须**重建 certbot 容器**才会重新生成脚本，只 `docker compose exec` 用的还是旧的。
脚本内容取自 `docker/certbot/update-cert.template.txt`：已存在
`/etc/letsencrypt/renewal/<domain>.conf` → 走 `certbot renew`；否则走
`certbot certonly --webroot --webroot-path=/var/www/html`。证书落在宿主侧
`docker/volumes/certbot/conf/live/<domain>/`（= 容器内 `/etc/letsencrypt/live/<domain>/`）。

阶段 B —— 打开 HTTPS 并重建 nginx：

```bash
# docker/.env 再加
NGINX_HTTPS_ENABLED=true
docker compose --profile certbot up -d --no-deps --force-recreate nginx
```

对外端口由 compose nginx 服务映射（`docker/docker-compose.yaml:747-749`）：
`${EXPOSE_NGINX_PORT:-80}:${NGINX_PORT:-80}` 与 `${EXPOSE_NGINX_SSL_PORT:-443}:${NGINX_SSL_PORT:-443}`。
注意这是**两段变量**：容器内监听端口由 `NGINX_PORT`/`NGINX_SSL_PORT` 决定（compose `:742-743`，
默认 80/443，也是 `default.conf.template:4` 的 `listen ${NGINX_PORT}` 用的那个），
宿主暴露端口由 `EXPOSE_*` 决定。只改 `EXPOSE_*` 不改 `NGINX_PORT` → 容器仍听 80/443。

### 6.4 续约与生效

certbot 服务的 `command: ["tail", "-f", "/dev/null"]`（`docker/docker-compose.yaml:714`）——
**它不会自动续约**（容器只是活着，没有任何定时器），靠手动触发：

```bash
docker compose exec -it certbot /bin/sh /update-cert.sh
docker compose exec nginx nginx -s reload      # 新证书须 reload 才生效
```

### 6.5 上游还有 Cloudflare / LB 时

用真实客户端 IP：`docker/README.md:492-498` → **新建** `docker/nginx/conf.d/real-ip.conf`。
⚠️ **该文件仓库里不存在**（`docker/nginx/conf.d/` 只有 `default.conf.template`），
README 原文称它是 *operator-managed*：「the existing mount and Nginx include load this file without
changes to the entrypoint」——因为 compose 挂的是整个目录（`docker/docker-compose.yaml:729`
`./nginx/conf.d:/etc/nginx/conf.d`），而 `nginx.conf.template:45` 是 `include /etc/nginx/conf.d/*.conf;`。
⇒ 放进去即生效，无需改 compose 或 entrypoint；`conf.d/default.conf.template` 也在这个目录里，
**别把自己的 .conf 起名 `default.conf`**（会被 entrypoint `:39` 生成的那份覆盖）。

内容（`set_real_ip_from` 填上游网段、`real_ip_header X-Forwarded-For`、`real_ip_recursive on`；
Cloudflare 直连用 `real_ip_header CF-Connecting-IP`）。改后只需 `nginx -s reload`。

⚠️ **禁止** `set_real_ip_from 0.0.0.0/0`——那等于允许任何人伪造 `X-Forwarded-For`，
把限流与审计的客户端身份完全交出去。只填你确实控制的 upstream 段。

## 七、验收（铁律 #6）

- 全 service `docker compose ps` 绿；`init_permissions` exit 0。
- `http://localhost/install` 能进首装。
- `api /health` 200；`worker` ping 通。
- （启用 HTTPS 时）`https://<domain>/` 出前端、证书链有效；续约后已 `nginx -s reload`。
- 动过 DB/凭证 → 铁律 #5 在 `docs/notes/` 落台账。
