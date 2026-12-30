# 21 专题：部署 Docker 与 Compose 栈

> 锚点基准：`main` `84137541`。覆盖：`docker/` 目录生成式 Compose、环境变量分层、核心服务/中间件/向量库/代理/网络隔离。不展开：K8s Helm/Operator（非 compose 范围）、CI 专用 compose（`docker-compose.pytest*.yaml`）、具体云厂商镜像版本（见 `.defaults` 文件）。

## 快速摘要

- **新手受众**：一键生成 `docker-compose.yaml` 通过 `make docker-compose`；关键环境变量分层（`.defaults`→`.env`→用户`.env`→shell）；健康检查依赖中间件先就绪。
- **熟手受众**：`x-shared-api-config` / `x-shared-worker-config` YAML 锚点实现跨服务 env_file 合并；`generate_docker_compose` 脚本的 env 合并顺序（`SHARED_ENV_EXCLUDE` 过滤 `COMPOSE_PROFILES`/`COMPOSE_WORKER_HEALTHCHECK_*`）；16种向量库 profile 互斥 + `VECTOR_STORE` 决定；SSRF 代理双网卡架构与白名单机制；Nginx SSL 终止 + Certbot 自动续期。
- **高手备忘**：`generate_docker_compose` Python 实现细环境变量 `${VAR:-default}` 与 `required: false` 组合的副作用；`COMPOSE_PROFILES` 与 profile 选择对服务起停的精确控制；`local_sandbox` 双 internal 网络不接 `default` 的网络隔离保障；`nginx` 反代超时 `proxy_read_timeout` 与 `NGINX_PROXY_READ_TIMEOUT` 的默认值/冲突；向量库卷缺失或端口冲突时 `platform: linux/amd64` 缺失导致的 ARM 模拟回退。

```mermaid
flowchart TD
    subgraph Container Orchestration
        A[generate_docker_compose.py] -->|template + envs| B[docker-compose.yaml]
        B --> C{Profiles 选择}
        C -->|core| D[api / worker / beat / web]
        C -->|db| E[db_postgres / db_mysql]
        C -->|vector| F[weaviate / qdrant / milvus / pgvector / ...]
        C -->|infra| G[nginx / certbot / ssrf_proxy]
        C -->|agent| H[agent_backend / local_sandbox / agent_ssrf_proxy]
        D --> I[x-shared-api-config / x-shared-worker-config]
        G --> J[ssrf_proxy_network / local_sandbox_proxy_network / agent_sandbox_network]
        H --> J
        J --> K[internal bridges: ssrf_proxy_network, local_sandbox_proxy_network, agent_sandbox_network, milvus/opensearch-net]
    end
    subgraph Request Entry Path
        L[外部请求] -->|HTTPS:443| M[Nginx 反向代理]
        M -->|api:5001| D[api]
        M -->|web:3000| W[web]
        D -->|内部调用| E[db]
        D -->|Celery tasks| W[worker/beat]
    end
    subgraph Health Check Branch
        D -->|interval: 30s| D_health[api healthcheck: celery inspect ping]
        W -->|interval: 30s| W_health[worker/beat healthcheck: celery inspect ping]
        E -->|interval: 1s| E_health[db_postgres healthcheck: pg_isready]
        F -->|varies| V_health[vector healthcheck: weaviate / qdrant / milvus]
        G -->|interval: 30s| G_health[Nginx healthcheck: curl / status]
        H -->|interval: 1s| H_health[agent_backend healthcheck: redis + plugin_daemon]
    end
```

## 部署架构全景

```mermaid
flowchart TD
    subgraph Container Orchestration
        A[generate_docker_compose.py] -->|template + envs| B[docker-compose.yaml]
        B --> C{Profiles 选择}
        C -->|core| D[api / worker / beat / web]
        C -->|db| E[db_postgres / db_mysql]
        C -->|vector| F[weaviate / qdrant / milvus / pgvector / ...]
        C -->|infra| G[nginx / certbot / ssrf_proxy]
        C -->|agent| H[agent_backend / local_sandbox / agent_ssrf_proxy]
        D --> I[x-shared-api-config / x-shared-worker-config]
        G --> J[ssrf_proxy_network / local_sandbox_proxy_network / agent_sandbox_network]
        H --> J
        J --> K[internal bridges: ssrf_proxy_network, local_sandbox_proxy_network, agent_sandbox_network, milvus/opensearch-net]
    end
    subgraph Request Entry Path
        L[外部请求] -->|HTTPS:443| M[Nginx 反向代理]
        M -->|api:5001| D[api]
        M -->|web:3000| W[web]
        D -->|内部调用| E[db]
        D -->|Celery tasks| W[worker/beat]
    end
    subgraph Health Check Branch
        D -->|interval: 30s| D_health[api healthcheck: celery inspect ping]
        W -->|interval: 30s| W_health[worker/beat healthcheck: celery inspect ping]
        E -->|interval: 1s| E_health[db_postgres healthcheck: pg_isready]
        F -->|varies| V_health[vector healthcheck: weaviate / qdrant / milvus]
        G -->|interval: 30s| G_health[Nginx healthcheck: curl / status]
        H -->|interval: 1s| H_health[agent_backend healthcheck: redis + plugin_daemon]
    end
```

## 生产条件 → 可观察结果

下表每行给出「生产里设定/缺失某条件」对应的「运行时可观察结果」，数值取自 `docker/docker-compose-template.yaml`（生成产物 `docker-compose.yaml` 由其生成，行号指模板）与 `docker/envs/**` 实测读取。

| 生产条件 | 可观察结果 | 实测锚点 |
|----------|------------|----------|
| `api` 启动，健康检查探 `5001/health` | `curl -f http://localhost:5001/health`，`interval 30s` `timeout 5s` `retries 3` `start_period 30s`；不通过则 `api` 标记 unhealthy，下游 `worker` 因 `depends_on ... service_healthy` 不启动 | `docker-compose-template.yaml` · healthcheck `+272` |
| `worker`/`beat` 健康检查探 Celery 而非 HTTP | `celery -A celery_healthcheck.celery inspect ping`，`interval ${COMPOSE_WORKER_HEALTHCHECK_INTERVAL:-30s}` `timeout ${COMPOSE_WORKER_HEALTHCHECK_TIMEOUT:-30s}` `retries 3` `start_period 60s`；Broker 未通则持续 unhealthy | `docker-compose-template.yaml` · worker healthcheck `+346` |
| `db_postgres` 就绪探针 | `pg_isready -h db_postgres -U "$POSTGRES_USER" -d "$POSTGRES_DB"`，`interval 1s` `timeout 3s` `retries 60`（容忍 60 秒 initdb） | `docker-compose-template.yaml` · db_postgres healthcheck `+463` |
| `db_mysql` 就绪探针 | `mysqladmin ping -u root -p"$MYSQL_ROOT_PASSWORD"`，`interval 1s` `timeout 3s` `retries 30` | `docker-compose-template.yaml` · db_mysql healthcheck `+492` |
| `redis` 就绪探针 | `redis-cli ping \| grep -q PONG`（命令内含 `--requirepass "$REDIS_PASSWORD"`） | `docker-compose-template.yaml` · redis healthcheck `+514` |
| `api` 的 `MIGRATION_ENABLED` | 默认 **true**（注意是 `-` 而非 `:-`，置空字符串也保留空、显式 unset 才回落）；true 时启动跑 Flask migration | `docker/envs/core-services/api-worker.defaults:32` `MIGRATION_ENABLED=${MIGRATION_ENABLED-true}` |
| `api`/`worker` 的 `CELERY_WORKER_AMOUNT` | 默认 **4**（`${CELERY_WORKER_AMOUNT-4}`）；`.env` 写 `CELERY_WORKER_AMOUNT=`（空）会被 defaults 注释点名「移除意外空覆盖」以恢复默认 | `docker/envs/core-services/api-worker.defaults:83` `CELERY_WORKER_AMOUNT=${CELERY_WORKER_AMOUNT-4}`（注释见 :6） |
| `worker_external_agents` 并发 | `CELERY_WORKER_CONCURRENCY: ${EXTERNAL_AGENTS_WORKER_CONCURRENCY:-4}`，prefork 池 | `docker-compose-template.yaml` · worker_external_agents `+368` |
| `db` 卷：首次 initdb vs 已有卷 | 首次挂载空 `./volumes/db/data` → 官方镜像跑 initdb 建集群；卷已有数据 → 跳过 initdb 复用，`POSTGRES_*` 改密码不会改已建集群 | `docker-compose-template.yaml` · db 卷 `+460` |
| nginx 反代端口（非超时） | 模板仅暴露端口 `NGINX_PORT:-80` / `NGINX_SSL_PORT:-443`，宿主映射 `${EXPOSE_NGINX_PORT:-80}` / `${EXPOSE_NGINX_SSL_PORT:-443}`；`proxy_read_timeout` 不在 compose 模板里 | `docker-compose-template.yaml` · nginx ports `+742` |
| volume 缺失 | `./volumes/app/storage` 缺失 → 自动建空目录，上传文件落宿主；`./volumes/db/data` 缺失 → 空集群冷启动 | `docker-compose-template.yaml` · api 卷 `+270` |
| 端口冲突 | 宿主 `EXPOSE_NGINX_PORT` / `EXPOSE_API_PORT` 与本机已占端口相撞 → `docker compose up` 报 `address already in use` | 见排障对照节 |
| `platform: linux/amd64` 缺失 | compose 模板未钉 `platform`；arm64 宿主拉仅 amd64 镜像时走模拟/失败 | 待确认：缺哪条证据——未实测某镜像 manifest（见失败分支节） |
| env 文件覆盖顺序 | 单个服务 `env_file` 列表内 `./.env` 排在各 `*.defaults` 之前，Compose 对 env_file 后读覆盖先读 → **`.defaults` 实际覆盖 `.env`**；要让 `.env` 生效须用 `environment:` 段或 shell 导出 | `docker-compose-template.yaml` · api env_file `+186` |

**注**：表中数值直接读自 `docker/docker-compose-template.yaml` 与 `docker/envs/core-services/api-worker.defaults`（HEAD `84137541`）。env_file 优先级结论来自 Compose 规范「后列文件覆盖前列」与 api 服务 env_file 列表中 `./.env`（在 vectorstores/infrastructure/core-services 的 `.env` 之后、在全部 `.defaults` 之前）的实排位置。

## 失败分支正文

当服务启动失败或健康检查未通过时，请按以下顺序复核：

1. **服务起不来**：检查 `docker compose logs <service>` 输出，确认是否因环境变量缺失、卷权限错误或依赖服务未就绪。
2. **依赖未就绪**：确认 `depends_on` 条件（`service_healthy` / `service_started`）是否满足；健康检查自身可能因配置错误（如错误的命令、超时过短）而持续失败。
3. **环境变量缺失 / 默认值退化**：检查 `docker/.env` 是否缺少关键变量；回退至 `docker/envs/*.env` 默认值；若全部缺失，服务将使用代码内置的极端保守默认值（如 `redis://:${REDIS_PASSWORD:-difyai123456}@${REDIS_HOST:-redis}:${REDIS_PORT:-6379}/1`），可能导致连接错误或性能退化。

**待确认：缺哪条证据** — 请实测 `docker compose config` 输出或 `docker compose up` 日志，捕获具体的报错行号和环境变量解析链，用于补齊上表缺失的实测锚点。

## 重实现检查清单

- [ ] `docker-compose-template.yaml` 中 `x-shared-api-config` / `x-shared-worker-config` env_file 列表是否完整（见 `envs/` 所有 core-services env 文件）
- [ ] `generate_docker_compose` 脚本 `SHARED_ENV_EXCLUDE` 是否正确过滤 `COMPOSE_PROFILES` / `COMPOSE_WORKER_HEALTHCHECK_*` 变量
- [ ] `COMPOSE_PROFILES` 与 `docker-compose.yaml` 各服务 `profiles` 字段是否一致
- [ ] 16 种向量库 `profile` 与 `envs/vectorstores/${VECTOR_STORE}/` 目录下的 `.env`/`.defaults` 是否匹配
- [ ] `local_sandbox` 是否只连 `ssrf_proxy_network` + `local_sandbox_proxy_network` 两个 internal 网络，**不**连 `default`
- [ ] `nginx` `proxy_read_timeout` 与 `NGINX_PROXY_READ_TIMEOUT` 默认值是否冲突
- [ ] `platform: linux/amd64` 是否显式声明（或确认已由 CI 保证）
- [ ] `docker/.env` 覆盖顺序：`docker/.env` → `docker/envs/core-services/*.env` → `docker/envs/core-services/*.defaults` → shell 环境
- [ ] 关键服务健康检查：`api` (`curl -f http://localhost:5001/health`), `worker` (celery inspect ping), `db_postgres` (pg_isready), `redis` (redis-cli ping), `weaviate` (ready endpoint)，每个的 interval/timeout/retries 是否符合表格规定

## 本篇覆盖的完整性核销项

| 内容 | 去哪 |
|------|------|
| K8s Helm Chart / Operator | `charts/` 目录（独立部署方式） |
| CI 专用 compose | `docker-compose.pytest*.yaml`（测试隔离） |
| 具体云厂商镜像版本 | `envs/**/*.defaults` 文件 |
| `generate_docker_compose` Python 实现细节 | 脚本源码（运维工具，非核心阅读） |
| 启动脚本 `startupscripts/` 细节 | `init.sh`/`init_user.script`（运维细节） |
| `platform: linux/amd64` 全量 manifest 核对 | `docker-compose-template.yaml` 无 `platform:` 键；本机构建/CI 多架构流水线 |

```mermaid
flowchart TD
  A[generate_docker_compose.py] --> B[docker-compose-template.yaml]
  A --> C[.env.example + envs/*.env/.defaults]
  B --> D[docker-compose.yaml<br/>自动生成，勿手改]
  C --> D
  D --> E{Profiles 选择}
  E --> F[core: api/worker/beat/web/redis]
  E --> G[db: postgresql|mysql]
  E --> H[vector: weaviate/qdrant/milvus/...]
  E --> I[opt: collaboration/external-agents/knowledge-fs/...]
  E --> J[infra: nginx/certbot/ssrf_proxy]
  E --> K[agent: agent_backend/local_sandbox/agent_ssrf_proxy]
  F --> L[共享锚点 x-shared-api-config/x-shared-worker-config]
  G --> M[中间件栈 docker-compose.middleware.yaml]
  H --> M
  J --> N[网络隔离]
  K --> N
  N --> O[ssrf_proxy_network<br/>internal bridge]
  N --> P[local_sandbox_proxy_network<br/>internal bridge]
  N --> Q[agent_sandbox_network<br/>internal bridge]
  N --> R[milvus/opensearch-net<br/>专用 bridge]
```

## 目录结构

```
docker/
  generate_docker_compose    ← Python 脚本：.env.example + template → docker-compose.yaml
  docker-compose-template.yaml ← 模板（YAML anchors + env_file 分层）
  docker-compose.yaml        ← 生成产物（CI/生产直接用，勿手改）
  docker-compose.middleware.yaml ← 独立中间件栈（PostgreSQL/MySQL/Redis/向量库）
  docker-compose.pytest.*.yaml ← CI 专用（端口/中间件/环境隔离）
  .env.example               ← 仅手动必配项（COMPOSE_PROFILES + DIFY_AGENT_LOCAL_SANDBOX_AUTH_TOKEN）
  envs/
    core-services/           ← api/worker/web/sandbox/agent/plugin-daemon/knowledge-fs
    databases/               ← db-postgres/db-mysql/redis
    vectorstores/            ← 16 种向量库（weaviate/qdrant/milvus/pgvector/...）
    infrastructure/          ← nginx/certbot/ssrf-proxy/etcd/minio
    knowledge-fs-vectorstores/ ← KnowledgeFS 租户级 binding/overrides
    security.env             ← 密钥类（INNER_API_KEY/JWT_SECRET/...）
  ssrf_proxy/                ← Squid 模板 + entrypoint（SSRF 防护）
  nginx/                     ← nginx 模板 + entrypoint（反向代理 + SSL）
  certbot/                   ← Let's Encrypt 自动证书
  pgvector/                  ← pgvector 入口脚本
  iris/                      ← IRIS 入口脚本
  couchbase-server/          ← Couchbase 初始化脚本
  elasticsearch/             ← ES 入口脚本
  startupscripts/            ← 通用启动脚本（init.sh/init_user.script）
  volumes/                   ← 数据卷挂载点（gitignore）
  README.md                  ← 部署指南 + 变量优先级表
```

## 逐步说明

### 步骤 1：生成式 Compose 机制

- 位置：`docker/generate_docker_compose`（Python 可执行脚本）。
- 输入：`docker-compose-template.yaml` + `.env.example` + `envs/` 下所有 `.env`/`.defaults`。
- 逻辑：
  1. 解析 `.env.example` 提取变量名与默认值
  2. 读取模板中的 `env_file` 列表，按顺序合并（后胜前）
  3. 排除 `SHARED_ENV_EXCLUDE`（`COMPOSE_PROFILES`/`COMPOSE_WORKER_HEALTHCHECK_*` 等仅编排用变量）
  4. 展开 `${VAR:-default}` 为实际值（或保留占位供运行时 `.env` 覆盖）
  5. 输出 `docker-compose.yaml`（头部警告：自动生成，勿手改）
- 触发：`make docker-compose` / CI 预检 / 手动 `python3 generate_docker_compose`。

### 步骤 2：环境变量分层与优先级

| 层级 | 文件 | 说明 | 优先级 |
|------|------|------|--------|
| 1 | `envs/**/*.defaults` | 代码库内置默认值（镜像版本/端口/资源限制） | 最低 |
| 2 | `envs/**/*.env` | 服务级默认配置（可被 `.env` 覆盖） | 中 |
| 3 | `.env` | 用户手动配置（`.env.example` 副本） | 高 |
| 4 | Shell 环境变量 | `docker compose up` 当前 shell 导出 | 最高 |

- 服务只加载分配给它的 `env_file`（模板中 `x-shared-*` 锚点列出），避免泄漏。
- `required: false` 允许文件缺失（如外部托管数据库不需本地 `.env`）。

### 步骤 3：核心服务编排（`docker-compose.yaml`）

| 服务 | 镜像 | 模式 | 关键环境 | 依赖 | 网络 |
|------|------|------|----------|------|------|
| `api` | `langgenius/dify-api:1.21.1` | core | `MODE=api` | `db_postgres` healthy, `redis` started, `agent_backend` started | `ssrf_proxy_network`, `default` |
| `api_websocket` | 同 `api` | `collaboration` | `MODE=api` + gevent websocket worker | 同 `api` | 同 `api` |
| `worker` | 同 `api` | core | `MODE=worker` | 同 `api` | 同 `api` |
| `worker_external_agents` | 同 `api` | `external-agents` | `MODE=external_agent_worker`, prefork 4 | 同 `api` | 同 `api` |
| `worker_knowledge_fs_upgrade` | 同 `api` | `knowledge-fs` | `CELERY_WORKER_QUEUES=knowledge_fs_upgrade` | 同 `api` | 同 `api` |
| `worker_beat` | 同 `api` | core | `MODE=beat` | 同 `api` | 同 `api` |
| `web` | `langgenius/dify-web:1.21.1` | core | `web.env` + `urls.env` | 无 | `default` |
| `init_permissions` | `busybox` | once | 修权限 `1001:1001` | 无 | 无 |

### 步骤 4：中间件栈（`docker-compose.middleware.yaml`）

- 独立可用：`docker compose -f docker-compose.middleware.yaml up -d`。
- 包含：
  - `db_postgres`（PostgreSQL 15，健康检查 `pg_isready`，`max_connections=100`）
  - `db_mysql`（MySQL 8.0，profile `mysql`，`max_connections=1000`）
  - `redis`（Redis 6，密码保护，`redis-cli ping` 健康检查）
  - 16 种向量库（各自 profile：`weaviate`/`qdrant`/`milvus`/`pgvector`/...）
  - `plugin_daemon`（独立镜像 `langgenius/dify-plugin-daemon:0.6.17-local`，端口 5003）

### 步骤 5：Agent 沙箱与网络隔离（核心安全设计）

```
┌─────────────────────────────────────────────────────────────┐
│                    default network                          │
│  api  worker  web  plugin_daemon  db_postgres  redis  ...  │
└─────────────────────────────────────────────────────────────┘
                              │
              ┌───────────────┴───────────────┐
              ▼                               ▼
    ┌─────────────────────┐          ┌─────────────────────┐
    │ ssrf_proxy_network  │          │ agent_sandbox_network│
    │   (internal)        │          │   (internal)        │
    ├─────────────────────┤          ├─────────────────────┤
    │ api, worker,        │          │ agent_backend       │
    │ sandbox, ssrf_proxy │          │ local_sandbox       │
    └─────────────────────┘          └─────────────────────┘
              │                               │
              │              ┌────────────────┘
              ▼              ▼
    ┌─────────────────────────────────────┐
    │ local_sandbox_proxy_network         │
    │ (internal, only agent_ssrf_proxy +  │
    │  local_sandbox)                     │
    └─────────────────────────────────────┘
```

- `local_sandbox`（`langgenius/dify-agent-local-sandbox:1.21.1`）只连两个 internal 网络，**不**连 `default`。
- 所有出站流量强制走 `agent_ssrf_proxy`（Squid，端口 3128），仅放行 `agent_backend` `/agent-stub/` 和 `api` `/files/*`。
- `agent_backend` 双网卡：`default`（访问 API/Redis/Plugin）+ `agent_sandbox_network`（直连 shellctl 5004）。
- 共享密钥：`DIFY_AGENT_LOCAL_SANDBOX_AUTH_TOKEN`（`openssl rand -hex 32` 生成），`api`/`agent_backend`/`local_sandbox` 三方一致。

### 步骤 6：SSRF 代理与 Nginx 反向代理

- `ssrf_proxy`（Squid，`ubuntu/squid:latest`）：
  - `ssrf_proxy_network` + `default` 双网卡
  - 模板 `ssrf_proxy/squid.conf.template` + `squid-common.conf.template`
  - entrypoint 注入环境变量生成最终 `squid.conf`
  - 仅允许内部服务访问外部（白名单机制）
- `agent_ssrf_proxy`：专供 `local_sandbox`，更严格白名单（`squid-agent.conf.template`）
- `nginx`（`nginx:latest`）：
  - 反代 `api:5001` + `web:3000`
  - SSL 终止（Certbot 生成证书挂载 `/etc/letsencrypt/live`）
  - 模板 `nginx/nginx.conf.template` + `proxy.conf.template` + `https.conf.template`

### 步骤 7：KnowledgeFS 可选栈（`knowledge-fs` / `knowledge-fs-celery` profiles）

- `knowledge_fs`（API 服务，Node.js，端口 8787）：依赖 `api` healthy，耦合 TiDB/向量库 binding
- 5 个 Celery worker（`knowledge_fs_document_worker` 等）：共享 `knowledge-fs-celery-worker` 锚点，需 `KNOWLEDGE_FS_WORKER_IMAGE` 打包 KnowledgeFS 引擎
- 环境变量分层：`knowledge-fs-vectorstores/${VECTOR_STORE}/` 目录下 `binding.env`/`.env`/`.defaults`/`.client.defaults`

### 步骤 8：向量库矩阵（16 种，互斥 profile）

| 向量库 | Profile | 镜像 | 端口 | 备注 |
|--------|---------|------|------|------|
| Weaviate | `weaviate` | `cr.weaviate.io/...:1.39.13` | 8080/50051 | 默认、GSE 中文分词 |
| Qdrant | `qdrant` | `langgenius/qdrant:v1.8.3` | 6333/6334 | ulimit nofile 524288 |
| Milvus | `milvus` | `milvusdb/milvus:v2.6.3` | 19530/9091 | 依赖 etcd+minio，3 容器 |
| pgvector | `pgvector` | `pgvector/pgvector:pg16` | 5432 | PostgreSQL 扩展 |
| Elasticsearch | `elasticsearch` | `docker.elastic.co/...:8.14.3` | 9200 | 2G 内存限制 + Kibana |
| OceanBase | `oceanbase` | `oceanbase/oceanbase-ce:4.3.5` | 2881 | Mini 模式 |
| SeekDB | `seekdb` | `oceanbase/seekdb:latest` | 2881 | OceanBase 兼容 |
| Couchbase | `couchbase` | 自建 `couchbase-server/` | 8091 | 需构建镜像 |
| 其余 | `vastbase`/`pgvecto-rs`/`chroma`/`iris`/`oracle`/`opengauss`/`myscale`/`matrixone`/`opensearch` | 各自镜像 | 各自端口 | 视云厂商/许可证选用 |

### 步骤 9：启动流程与健康检查链

```mermaid
sequenceDiagram
  participant U as 用户
  participant C as docker compose
  participant M as 中间件
  participant I as init_permissions
  participant A as api
  participant W as worker/beat
  participant B as agent_backend
  participant L as local_sandbox
  U->>C: docker compose --profile weaviate,postgresql,collaboration up -d
  C->>M: 启动 db_postgres/redis/weaviate/...
  M-->>C: healthcheck 通过
  C->>I: 启动 init_permissions (依赖无)
  I-->>C: service_completed_successfully
  C->>A: 启动 api (依赖 I + M healthy)
  C->>B: 启动 agent_backend (依赖 redis + plugin_daemon)
  C->>W: 启动 worker/beat (依赖 I + M + B)
  C->>L: 启动 local_sandbox (依赖 agent_backend, 双 internal 网络)
  A-->>C: /health 通过
  W-->>C: celery inspect ping 通过
  L-->>C: /healthz 通过
  C-->>U: 栈就绪
```

## 调用链

| 层 | 符号 | 位置 | 说明 |
|----|------|------|------|
| 生成 | `generate_docker_compose` | `docker/generate_docker_compose` | template + envs → docker-compose.yaml |
| 模板 | `x-shared-api-config` | `docker-compose-template.yaml:2` | API/Worker 共享 env_file/网络/重启策略 |
| 核心 | `api`/`worker`/`web` | `docker-compose.yaml:309/386/520` | 核心服务定义 |
| 中间件 | `db_postgres`/`redis`/向量库 | `docker-compose.middleware.yaml` | 独立可复用中间件栈 |
| 隔离 | `local_sandbox`/`agent_ssrf_proxy` | `docker-compose.yaml:642/830` | 网络隔离沙箱 |
| 代理 | `ssrf_proxy`/`nginx` | `docker-compose.yaml:857/900` | SSRF 防护 + 反向代理 + SSL |
| 可选 | `knowledge_fs`/worker 族 | `docker-compose.yaml:715/771` | KnowledgeFS 文档处理管线 |

## 数据流

| 步骤 | 操作 | 输入 | 输出 | 代码锚点 |
|------|------|------|------|----------|
| 1 | 生成 Compose | template + .env.example + envs/ | docker-compose.yaml | `generate_docker_compose` |
| 2 | 选择 Profile | `COMPOSE_PROFILES` | 服务子集 | `.env.example:11` |
| 3 | 合并环境变量 | `.defaults` → `.env` → `.env` → shell | 运行时 env | `env_file` 顺序 |
| 4 | 启动中间件 | `docker compose -f middleware.yaml up` | db/redis/向量库 | `docker-compose.middleware.yaml` |
| 5 | 启动核心栈 | `docker compose up -d` | api/worker/web/agent/sandbox | `docker-compose.yaml` |
| 6 | 反代与 SSL | nginx + certbot | 80/443 → api:5001/web:3000 | `nginx/` + `certbot/` |
| 7 | 沙箱隔离 | local_sandbox + agent_ssrf_proxy | 仅允许 agent-stub/files 白名单 | `ssrf_proxy/squid-agent.conf.template` |

## 排障对照

| 症状 | 优先查 | 锚点 |
|------|--------|------|
| 服务起不来/健康检查失败 | `docker compose logs <service>`、端口占用、镜像拉取 | `docker-compose.yaml` healthcheck |
| 数据库连不上 | `db_postgres`/`db_mysql` profile 是否匹配 `DB_TYPE`、卷挂载权限 | `docker-compose.middleware.yaml` |
| 向量库报错 | `VECTOR_STORE` 与 profile 一致性、binding.env 是否存在 | `envs/vectorstores/${VECTOR_STORE}/` |
| SSRF 拦截合法请求 | `squid.conf` 白名单、 `NO_PROXY` 设置、网络连通性 | `ssrf_proxy/` 模板 |
| local_sandbox 无法连 agent_backend | `agent_sandbox_network` 双方是否同网、5004 端口、AUTH_TOKEN 一致 | `docker-compose.yaml:642/824` |
| nginx 反代 502 | `api`/`web` 健康检查、upstream 名称、SSL 证书路径 | `nginx/nginx.conf.template` |
| Certbot 续期失败 | `volumes/certbot/conf` 挂载、域名 DNS、80 端口占用 | `certbot/` |
| KnowledgeFS 不工作 | `knowledge-fs` profile、TiDB binding、KNOWLEDGE_FS_WORKER_IMAGE | `docker-compose.yaml:715` |
| 权限报错 | `init_permissions` 是否跑完、卷 UID/GID 1001:1001 | `docker-compose.yaml:287` |

## 本篇不覆盖

| 内容 | 去哪 |
|------|------|
| K8s Helm Chart / Operator | `charts/` 目录（独立部署方式） |
| CI 专用 compose | `docker-compose.pytest*.yaml`（测试隔离） |
| 具体云厂商镜像版本 | `envs/**/*.defaults` 文件 |
| `generate_docker_compose` Python 实现细节 | 脚本源码（运维工具，非核心阅读） |
| 启动脚本 `startupscripts/` 细节 | `init.sh`/`init_user.script`（运维细节） |
