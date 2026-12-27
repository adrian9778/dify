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

`docker/.env.example` 只放**必须人工填**的键（仓库约定：有默认值的键不进此文件，走 `envs/`）：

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

## 六、验收（铁律 #6）

- 全 service `docker compose ps` 绿；`init_permissions` exit 0。
- `http://localhost/install` 能进首装。
- `api /health` 200；`worker` ping 通。
- 动过 DB/凭证 → 铁律 #5 在 `docs/notes/` 落台账。
