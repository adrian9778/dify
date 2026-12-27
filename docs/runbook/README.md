# Dify 构建与部署 Runbook

> 本目录是**面向交付**的构建/部署操作手册（铁律 #4：成品 → 交付物目录）。
> 与 `docs/sourceReader/`（源码挖掘，读代码用）不同，这里回答「怎么把 Dify 编译出来、跑起来、上线」。
> 所有命令、路径、镜像 tag 都以**仓库当前真实内容**为准（证据见各篇内标注的行号）。

## 目录

| 文件 | 内容 |
|------|------|
| [01-编译与构建产物](./01-编译与构建产物.md) | 四大可构建组件（web / api / dify-agent / dify-agent-runtime）的构建系统、构建命令、**生成物路径与文件**、如何确认产物 |
| [02-二进制与源码部署](./02-二进制与源码部署.md) | 非 Docker 部署：编译 Go 二进制、搭 Python/Node 运行环境、逐服务启动 |
| [03-docker部署](./03-docker部署.md) | Docker Compose 部署命令与步骤、`.env` / `envs/*.env` 配置详解、服务拓扑、排障 |
| [04-k8s部署](./04-k8s部署.md) | Kubernetes 部署参考步骤：镜像选择、`MODE` 分发、队列拆分、一次性 Job、参考 YAML |

## 组件与产物速查

| 组件 | 语言 | 构建系统 | 生成物 | 运行态 |
|------|------|----------|--------|--------|
| `web` | TypeScript/Node | pnpm + Vite(`vp`) + esbuild | `web/dist/client` + `web/dist/server` | 静态 + Node SSR，镜像 `langgenius/dify-web:1.21.0` |
| `api` | Python/Flask | uv（解释型，无编译） | 镜像 `langgenius/dify-api:1.21.0` | gunicorn(API) / celery(worker/beat) |
| `dify-agent` | Python/FastAPI | uv | 镜像 `langgenius/dify-agent-backend:1.21.0` | uvicorn :5050 |
| `dify-agent-runtime` | Go | `go build` | `dify-agent-runtime/bin/*` 5 个二进制 | `shellctl serve :5004` |

> **关键认知**：Dify 不是「单一二进制」。它是 **Go + Python + Node** 的多语言栈，外加 postgres/redis/weaviate 中间件。
> 「二进制部署」在本仓库语境下 = 编译 Go 运行时时 + 源码运行 Python/Node 服务（即非 Docker 部署）。

## 三种部署方式怎么选

- **二进制/源码部署**（02）：需要定制、调试、二次开发；要自己管理中间件与进程。
- **Docker 部署**（03）：**仓库官方推荐**，`docker-compose.yaml` 即参考拓扑，一条 `up -d` 拉起全栈。
- **k8s 部署**（04）：生产集群。仓库**未内置 k8s/helm 清单**；本文基于镜像 + `MODE` 分发 + 队列环境变量给出可落地的参考步骤。

## 交付物说明（铁律 #4）

- 本目录 = **交付物目录**（给人看的成品）。
- 若部署过程动了数据/环境（建表、导数据、重启服务、批量改数），按铁律 #5 在 `docs/notes/` 另起独立台账，日常日志只留一行指针。
