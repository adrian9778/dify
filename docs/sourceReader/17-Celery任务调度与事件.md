# 17 专题：Celery 任务调度与事件

> 层级：L3（专题深挖）
> 锚点基准：HEAD `8a79ba3d5c`。覆盖：Celery 应用工厂与任务目录、队列路由、租户隔离队列、Beat 周期任务、IM 收件箱重试、文档索引入队。不展开：工作流执行任务细节（→ 05）、RAG 分段/嵌入（→ 12）、Plugin Daemon（→ 21 部署）。
> 本篇已核销旧稿假锚点：`api/tasks/__init__.py:33`、`api/tasks/queue.py:18`、`api/tasks/workflow_execute_task.py:611`、`api/tasks/app_generate_task.py:65`、`api/tasks/__init__.py:85` 均不存在于 HEAD，真实落点见下文。

## 快速摘要

一句话：Dify 的异步任务不是「一个 `Celery('dify')` 全局对象」，而是**由 `api/extensions/ext_celery.py` 的应用工厂按部署形态（API / 冷启动 spawn / 健康检查）动态装配**，任务目录散在 `api/tasks/`（78 个模块）+ 3 个子目录（`annotation/`、`app_generate/`、`rag_pipeline/`）+ `api/schedule/` 的 Beat 周期任务里，按 30 多个队列名分流。

关键结论（先读这几条）：

- **`api/tasks/__init__.py` 是空文件**（0 行）——旧稿引的 `celery_app = Celery('dify')` 在这里不存在。真正的 Celery 应用工厂在 `api/extensions/ext_celery.py`，`configure_celery()` 按 `DeploymentEdition` 与冷启动路径决定任务目录（`imports=`）与 `beat_schedule`（`api/extensions/ext_celery.py` 内，`celery_app.conf.update(beat_schedule=..., imports=...)`）。
- **队列即路由**：每个任务用 `@shared_task(queue=...)` 声明落哪个队列（`api/extensions/ext_celery.py:226` 的 `task_routes` + 各任务文件），worker 启动时按 `-Q` 订阅一组队列。队列名是字符串常量，拼错 = 消息永远 PENDING。
- **租户隔离队列不是 Celery 原生队列**：`api/core/rag/pipeline/queue.py:TenantIsolatedTaskQueue+1`（第 25 行）是一个 **Redis 队列**（`pull_tasks` 用 rpop 取 FIFO），专门防大租户饿死其它租户的文档索引；它包在 Celery 任务 `document_indexing_task` 里，不是一条 Celery 队列。
- **IM 收件箱任务带退避重试 + acks_late**：`api/tasks/im_message_inbox_tasks.py:process_im_message_inbox_record+1`（`@shared_task` 第 62 行起，`name="im_message_inbox.process_record"`、`queue="human_input_delivery"`、`autoretry_for=(IMInboxTaskRetryError,)`、`retry_backoff=True`、`retry_kwargs={"max_retries": _MAX_RETRIES}`、`acks_late=True`、`reject_on_worker_lost=True`），`_MAX_RETRIES = 5`（第 20 行）。
- **冷启动 worker 显式 import 数据目录任务**：`api/extensions/ext_celery.py` 的 `DATASET_TASK_MODULES`（12 个模块名）列出了「没人 import 它们、但 worker 启动必须显式加载，否则拒收其消息」的文档/数据集任务——这是 Celery 任务「按名注册」的坑：任务名在 broker 里，但代码没被 import 就无法反序列化执行。

三层受众导读：新手读「快速摘要 + 一张图 + §一 队列目录」即可分清「消息投到哪个队列、谁消费」；熟手按 §二~§五 直达对应任务；高手看 §六 生产条件→可观察结果实测表与 §八 重实现清单。

一张图（调度全貌）：

```mermaid
flowchart TD
  BIZ[业务代码 task.delay/apply_async] -->|TaskSignature| FACTORY[api/extensions/ext_celery.py<br/>configure_celery 装配 imports + beat_schedule]
  FACTORY -->|queue= 路由| Q{30+ 队列}
  Q -->|human_input_delivery| IM[api/tasks/im_message_inbox_tasks.py<br/>process_im_message_inbox_record<br/>autoretry_for=IMInboxTaskRetryError max_retries=5 acks_late]
  Q -->|dataset| DOC[api/tasks/document_indexing_task.py<br/>document_indexing_task → TenantIsolatedTaskQueue<br/>api/core/rag/pipeline/queue.py 租户隔离 Redis FIFO]
  Q -->|workflow_based_app_execution| WF[api/tasks/app_generate/workflow_execute_task.py<br/>workflow_based_app_execution_task → graphon]
  Q -->|schedule_* / retention / pipeline / plugin / mail ...| SCH[api/schedule/*.py Beat 周期任务<br/>beat_schedule 由 ext_celery 动态生成]
  IM -->|失败 IMInboxTaskRetryError| RETRY[退避重试 ≤5 次]
```

---

## 1. 队列目录（实测 24 个字面量 + 常量）

代码里以 `queue="..."` 形式出现的队列名（`grep queue=` 去重，HEAD `8a79ba3d5c`）：

| 队列 | 主要消费者任务 | 文件 |
|------|--------|------|
| `human_input_delivery` | `process_im_message_inbox_record`（IM 收件箱投递） | `api/tasks/im_message_inbox_tasks.py` |
| `dataset` | `document_indexing_task`（文档索引） | `api/tasks/document_indexing_task.py` |
| `workflow_based_app_execution` | `workflow_based_app_execution_task`（工作流执行） | `api/tasks/app_generate/workflow_execute_task.py` |
| `triggered_workflow_dispatcher` | 触发式工作流分发（`TRIGGER_QUEUE` 常量） | `api/schedule/` + 触发器 |
| `retention` | 清理类周期任务（`clean_messages` 等） | `api/schedule/` |
| `pipeline` / `priority_pipeline` | RAG 管道执行 | `api/tasks/rag_pipeline/` |
| `schedule_poller` / `schedule_executor` | 定时工作流轮询/执行 | `api/schedule/` |
| `mail` | 邮件发送 | `api/tasks/` |
| `plugin` | 插件可升级检查（`check_upgradable_plugin_task`，`max_retries=3`、`default_retry_delay=30`、`acks_late=True`、`reject_on_worker_lost=True`） | `api/schedule/check_upgradable_plugin_task.py:31` |
| `monitor` | 队列监控（`queue_monitor_task`） | `api/schedule/queue_monitor_task.py:33` |
| `ops_trace` / `enterprise_telemetry` | 遥测心跳 | `api/schedule/` |
| `knowledge_fs_*`（lifecycle/document/priority_document/research/source/upgrade/maintenance/dispatch） | 知识文件系统系列 | `api/tasks/` |
| `enterprise:member:sync:queue` / `enterprise:workspace:sync:queue` | 企业版成员/工作区同步 | `api/tasks/` |
| `app_rbac` | App RBAC | `api/tasks/` |
| `workflow_archive` | 工作流运行归档下载（`WORKFLOW_RUN_ARCHIVE_DOWNLOAD_QUEUE`） | `api/tasks/workflow_run_archive_download_tasks.py` |
| `conversation` | **Agent Call 原生执行**（`native_agent_call_task`，`_QUEUE="conversation"`，#47716；`QueueEvent.AGENT_CALL="agent_call"` 已在 `api/core/app/entities/queue_entities.py:47` 定义但本任务复用既有 conversation 队列，不新增队列） | `api/tasks/native_agent_call_task.py` |

> **生产条件 → 可观察结果**（实测）：worker 的 `DEFAULT_QUEUES` 由 `docker/` 的 compose 变量拼装（见 `docker/.env` 与 `docker/10-services` worker 命令）；`community` 版含 `workflow,workflow_storage,...`，`professional/team` 版追加 `workflow_professional,workflow_team,workflow_sandbox`。**拼错队列名 = 消息在 broker 堆积、worker 不消费、任务永远 PENDING**——这是排障第一查项。

**Agent Call 原生执行任务（#47716 新增）**：`api/tasks/native_agent_call_task.py` 定义 3 个任务，全部走 `_QUEUE="conversation"`——`start_native_agent_call(call_id, execution_ref=None)`（`@shared_task(bind=True, acks_late=True, reject_on_worker_lost=True, autoretry_for=(Exception,), retry_backoff=True, max_retries=3)`，用持久化 dispatch claim 保证**只提交一次**，`NativeBindingPendingError` 时 `task.retry(args=(call_id, exc.execution_ref))` 保留已接受 run 不重提）、`observe_native_agent_call(call_id, cursor, stop_sent)`（`max_retries=4`，观测一页已知 run 后在检查间释放 worker）、`cleanup_retired_agent_call_files()`（回收 Call 进入终态后无人认领的子调用上传）。`start_native_agent_call` 由 `api/services/agent_calls/native_execution/` 的调度器入队；`external_agent_call_task.py:16` 的 `execute_external_agent_call` 也用 `queue="conversation"` 入队外部 Agent Call。

---

## 2. 人工输入任务：`process_im_message_inbox_record`

落点 `api/tasks/im_message_inbox_tasks.py`（旧稿引 `:62`，真实 `@shared_task` 装饰器在第 62 行起、函数定义 `def process_im_message_inbox_record(record_id: str)` 在第 71 行）：

```python
@shared_task(
    name="im_message_inbox.process_record",
    queue="human_input_delivery",
    autoretry_for=(IMInboxTaskRetryError,),
    retry_backoff=True,
    retry_kwargs={"max_retries": _MAX_RETRIES},   # _MAX_RETRIES = 5（第 20 行）
    acks_late=True,
    reject_on_worker_lost=True,
)
def process_im_message_inbox_record(record_id: str) -> None: ...
```

- **幂等前提**：`acks_late=True` + `reject_on_worker_lost=True` 保证 worker 崩溃时消息重投而非丢失；`autoretry_for` 白名单只有 `IMInboxTaskRetryError`（`api/tasks/im_message_inbox_tasks.py:IMInboxTaskRetryError+1`，第 41 行）这一个异常，但任务体在 `api/tasks/im_message_inbox_tasks.py:78` `except Exception as error:` 后于 `:91` `raise IMInboxTaskRetryError(f"failed to process IM callback record {record_id}") from None` 把**处理器抛出的任何异常**都改写成它——所以「只重试白名单」在这条任务上的实际效果是「处理器失败一律重试 ≤5 次、且重试异常不带原始类型与参数」。
- **运行时处理器**：真正的业务逻辑不写死在任务里，而是由 `configure_im_inbox_task_runtime(app, processor_factory=...)`（`api/tasks/im_message_inbox_tasks.py:configure_im_inbox_task_runtime+1`，第 45 行）注入的 `IMInboxRecordProcessor`（第 26 行 `process()`）承担——任务层只负责「取 record_id → 调处理器 → 失败时抛重试异常」，业务可替换。
- **生产条件 → 可观察结果**：处理器内任何异常 → 退避重试，最多 5 次（`_MAX_RETRIES`，`api/tasks/im_message_inbox_tasks.py:20`）；`try` 之外的失败不参与重试——processor 未安装时 `_task_runtime()`（`api/tasks/im_message_inbox_tasks.py:55`）抛 `IMInboxRuntimeNotConfiguredError`（第 37 行类定义，消息 `"IM callback processor is not configured"`），它既不在 `autoretry_for` 白名单、也没被任务体改写 → 单次 FAILURE。

---

## 3. 文档索引任务：`document_indexing_task` + 租户隔离

落点 `api/tasks/document_indexing_task.py`（旧稿引 `:43`，真实 `@shared_task(queue="dataset")` 在第 43 行、`def document_indexing_task(dataset_id, document_ids)` 在第 49 行）：

```python
@shared_task(queue="dataset", ...)
def document_indexing_task(dataset_id: str, document_ids: list):
    ...
```

- **内部两条路径**：`_document_indexing`（第 65 行）是普通串行；`_document_indexing_with_tenant_queue`（第 268 行）走租户隔离——`tenant_isolated_task_queue = TenantIsolatedTaskQueue(tenant_id, "document_indexing")`（第 284 行）再用 `pull_tasks(count=...)` 取下一批。
- **租户隔离队列本体**：`api/core/rag/pipeline/queue.py:TenantIsolatedTaskQueue+1`（第 25 行，旧稿引的 `api/tasks/queue.py:18` 不存在）——它是 **Redis 实现的 FIFO 队列**，`pull_tasks` 用 rpop 顺序取（第 284 行注释「rpop → FIFO」）。配置 `api/configs/feature/__init__.py:TenantIsolatedTaskQueueConfig+1`（第 1979 行）提供每租户并发上限。
- **生产条件 → 可观察结果**：大租户堆了 N 个文档任务 → `pull_tasks` 按 FIFO 每次只放 `count` 个进 `dataset` 队列，避免饿死其它租户；`count` 由 `TenantIsolatedTaskQueueConfig` 的每租户并发上限决定。

---

## 4. 工作流执行与 Beat 周期任务

- **工作流执行任务**：`api/tasks/app_generate/workflow_execute_task.py:workflow_based_app_execution_task+1`（第 612 行，`queue="workflow_based_app_execution"`，旧稿引的 `api/tasks/workflow_execute_task.py:611` 不存在——真实在 `app_generate/` 子目录、队列名也不同）。细节见 05 篇 §5。
- **Beat 周期任务**：`beat_schedule` 由 `api/extensions/ext_celery.py` 动态生成（第 313 行起，旧稿引的 `api/tasks/__init__.py:85` 不存在），条目随特性开关增减：

| beat 键 | 周期 | 作用 |
|---|---|---|
| `log-export-queue-recovery` | 5 分钟 | 恢复日志导出队列 |
| `evaluation-run-reconciler` | 1 分钟 | 评测运行对账 |
| `knowledge_fs_background_*` | 按 operation | 知识文件系统后台操作 |
| `knowledge_fs_lifecycle_worker` | `KNOWLEDGE_FS_LIFECYCLE_POLL_INTERVAL_SECONDS` | 知识 FS 生命周期 |
| `knowledge_fs_staged_upload_cleanup` / `knowledge_fs_upgrade_file_cleanup` | 轮询 | 暂存上传/升级文件清理 |
| `conversation_cleanup_sweeper` / `guest_connection_cleanup` | 周期 | 会话/匿名连接清理 |
| `clean_embedding_cache_task` / `clean_unused_datasets_task` | 周期 | 嵌入缓存/无用数据集清理 |
| `create_tidb_serverless_task` / `update_tidb_serverless_status_task` | 周期 | TiDB Serverless 状态 |
| `community_telemetry_heartbeat` | beat 初始入队 | 社区遥测心跳（`_enqueue_initial_community_telemetry_heartbeat`，第 87 行） |

**生产条件 → 可观察结果**：`EXTERNAL_AGENTS_ENABLED` / 知识 FS 特性关闭时对应 beat 键不注册；`celery beat` 进程没起 = 周期任务全部不执行，但即时任务不受影响。

---

## 5. 冷启动 worker 的任务目录装配

`api/extensions/ext_celery.py` 的工厂按形态决定加载哪些任务模块：

- `configure_worker_application_factory(factory)`（第 46 行）：普通 API/worker 用默认 `Celery`；冷启动 spawn 路径用 `ExternalSpawnCelery`（`api/external_agent_celery_entrypoint.py:ExternalSpawnCelery+1`，第 42 行）；健康检查用独立 `api/celery_healthcheck.py:celery+1`（第 10 行）。三者**不能混用**，「构造后再换工厂」会抛 `RuntimeError`。
- `DATASET_TASK_MODULES`（12 个模块，`api/extensions/ext_celery.py` 顶部）：`add_document_to_index_task` 等数据集/文档任务，**没有任何 import 链加载它们**，worker 必须显式 import，否则拒收其消息（Celery 按任务名反序列化，名在 broker、代码没加载 = 无法执行）。
- worker 入口 `api/celery_entrypoint.py`：先做 gevent monkey-patch（`psycopg2`/`gRPC` 在 `-P gevent` 下要单独 patch），再 `from app import app, celery`。

**生产条件 → 可观察结果**：`-P gevent` 启动 → `api/celery_entrypoint.py` 顶部 `if is_module_patched("socket")` 命中，打印 "gRPC patched with gevent."；prefork 启动 → 跳过 gevent patch，保留原生 subprocess。

---

## 6. 生产条件 → 可观察结果对照表（实测汇总）

| # | 生产条件 | 可观察结果 | 证据 |
|---|---|---|---|
| 1 | 队列名拼错 | 消息堆积、任务永远 PENDING | worker `-Q` 订阅列表（`docker/` compose 的 `DEFAULT_QUEUES`） |
| 2 | 处理器抛 `IMInboxTaskRetryError` | 退避重试 ≤5 次 | `api/tasks/im_message_inbox_tasks.py:20/65-67` |
| 3 | 大租户文档任务堆叠 | `pull_tasks` 每次限 `count` 个，FIFO 公平 | `api/core/rag/pipeline/queue.py:25` + `document_indexing_task.py:284` |
| 4 | 特性开关关闭（external_agents / 知识 FS） | 对应 beat 键不注册 | `api/extensions/ext_celery.py` beat_schedule 条件 |
| 5 | `celery beat` 未起 | 周期任务全不跑、即时任务正常 | beat_schedule 由 ext_celery 动态生成 |
| 6 | `-P gevent` 启动 | gevent monkey-patch 命中、gRPC/psycopg 单独 patch | `api/celery_entrypoint.py` 顶部 |
| 7 | 冷启动 worker 未 import `DATASET_TASK_MODULES` | 拒收数据集/文档任务消息 | `api/extensions/ext_celery.py` 顶部 12 模块清单 |

## 7. 失败分支与排障对照（保留自旧稿，锚点已核正）

本篇的失败分支只有四类，且都在正文（不藏附录）：**入队成功但无人消费**（队列名不一致 → 消息堆积、任务永不执行，且不抛任何异常）、**重试类失败**（只有白名单异常才退避重试：IM ≤5 次 `_MAX_RETRIES`、文档索引与 `resume_app_execution` 为 `max_retries=None`）、**永久失败**（白名单外的异常不重试；本仓库 `task_ignore_result=True`（`api/extensions/ext_celery.py:224`），所以不要指望 result backend 里有 FAILURE 记录，唯一可靠证据是 worker 日志的 exception 行与「不再出现第二次 attempt」）、**周期任务单独停摆**（beat 进程未起或特性开关关闭 → 即时任务仍正常）。下表按症状定位。

| 症状 | 优先查 | 锚点 |
|---|---|---|
| 任务卡在 PENDING | worker `-Q` 订阅的队列名与任务 `queue=` 是否一致 | `api/extensions/ext_celery.py` task_routes + `docker/` DEFAULT_QUEUES |
| IM 收件箱重试风暴 | `IMInboxTaskRetryError` 抛出条件、处理器幂等键、`_MAX_RETRIES` | `api/tasks/im_message_inbox_tasks.py:20/41/62` |
| 租户索引任务饥饿 | `TenantIsolatedTaskQueue.pull_tasks` FIFO、`count` 上限 | `api/core/rag/pipeline/queue.py:25`、`document_indexing_task.py:284` |
| 工作流执行失败不自动重试 | 设计如此（执行结果不可重放），查 `WorkflowRun` 状态 | `api/tasks/app_generate/workflow_execute_task.py` |
| Beat 任务不执行 | `celery beat` 进程、时区、对应 beat 键是否被特性开关关掉 | `api/extensions/ext_celery.py` beat_schedule |

## 8. 重实现检查清单

要自己实现这套「动态装配 + 多队列路由 + 租户隔离 + 退避重试」的任务体系，必须保留以下设计不变量（每行锚定 HEAD `8a79ba3d5c` 的真实源码）：

| 必须保留的不变量 | 如果违反会怎样 | 源码锚点 |
|---|---|---|
| **任务名 ↔ 队列名严格对应**：任务侧 `@shared_task(queue=...)` / `name=...` 与 worker 侧 `-Q` 订阅列表、`task_routes` 三处必须同源 | 队列名拼错时 broker 照常入队但无人消费，任务永远停留 PENDING，且没有任何异常抛出（排障第一查项） | `api/tasks/im_message_inbox_tasks.py:64` `queue="human_input_delivery"`；`api/extensions/ext_celery.py:226` `task_routes={`；`api/docker/entrypoint.sh:167` `-Q "${DEFAULT_QUEUES}"`（队列清单本身在 `:97-107` 按 `DEPLOYMENT_EDITION` 生成） |
| **显式任务名与 broker 名一致**（`name="im_message_inbox.process_record"`） | 默认任务名取「模块路径.函数名」；一旦代码搬目录（如 `workflow_execute_task.py` → `app_generate/` 子目录）而 broker 里旧名消息仍在飞行，worker 反序列化时报未注册任务 | `api/tasks/im_message_inbox_tasks.py` · `process_im_message_inbox_record+1`；`api/tasks/app_generate/workflow_execute_task.py:611` `@shared_task(queue=WORKFLOW_BASED_APP_EXECUTION_QUEUE)` |
| **可重投递任务必须幂等**（AGENTS.md 硬约束：重试/重投递的 Celery 任务副作用必须幂等，并记录受影响资源标识符） | `acks_late=True` 下 worker 崩溃会把消息重投；副作用非幂等 = 同一 `record_id` 被处理两次（重复投递、重复计数、重复扣量） | `api/AGENTS.md:33`；`api/tasks/im_message_inbox_tasks.py:68` `acks_late=True` + `api/tasks/im_message_inbox_tasks.py:69` `reject_on_worker_lost=True` |
| **重试策略必须三件套齐全**：`autoretry_for` 白名单 + `retry_backoff=True` + 显式 `max_retries` | 白名单太宽（或任务体把所有异常改写进白名单，见 §2）而 `max_retries` 缺失 = 毒消息无限重试、重试风暴挤占 worker；反过来只给上限不给退避 = 锁竞争类失败以固定间隔猛撞同一把锁 | `api/tasks/im_message_inbox_tasks.py:65` `autoretry_for=(IMInboxTaskRetryError,)`、`:66` `retry_backoff=True`、`:67` `retry_kwargs={"max_retries": _MAX_RETRIES}`、`_MAX_RETRIES = 5` 在 `api/tasks/im_message_inbox_tasks.py:20`；对照 `api/tasks/document_indexing_task.py:45-48`（`autoretry_for=(KnowledgeIndexingLockBusyError, KnowledgeIndexingLeaseLostError, RedisError)`、`retry_backoff=True`、`max_retries=None`——只重试锁竞争类异常，所以不设上限） |
| **失败必须可见：日志带受影响资源标识符** | 只打「任务失败」不带 id，运维无法定位是哪条记录/哪个数据集；异常原文含回调 token 时直接写日志还会泄露凭证 | `api/tasks/im_message_inbox_tasks.py:81` `logger.exception("IM callback processing will be retried record_id=%s error_type=%s\n%s", ...)`（`:85-89` 手工展开 traceback 帧并 `exc_info=False`，源码注释 `:79-80` 说明理由「Exception messages and chained SQL parameters may contain callback tokens」；`:91` `raise IMInboxTaskRetryError(...) from None` 切断原始链）；`api/tasks/document_indexing_task.py:122-123` `document.indexing_status = IndexingStatus.ERROR` / `document.error = str(e)` |
| **worker 并发与队列订阅由环境变量决定，不写死** | 并发数与 Celery 池类型不匹配（`-P gevent` vs `prefork`）时阻塞 I/O 会独占 greenlet；`CELERY_WORKER_AMOUNT` 被写成空串会让 `-c` 参数退化 | `api/docker/entrypoint.sh:92` `CONCURRENCY_OPTION="-c ${CELERY_WORKER_AMOUNT:-1}"`、`:90` `CONCURRENCY_OPTION="--autoscale=${MAX_WORKERS},${MIN_WORKERS}"`（由 `:85` `CELERY_AUTO_SCALE` 分支决定）、`:124` `CELERY_WORKER_CONCURRENCY` 覆盖、`:128` `WORKER_POOL="${CELERY_WORKER_POOL:-${CELERY_WORKER_CLASS:-gevent}}"`；`docker/envs/core-services/api-worker.defaults:83` `CELERY_WORKER_AMOUNT=${CELERY_WORKER_AMOUNT-4}`、`docker/envs/core-services/api-worker.defaults:6`（注释：Remove accidental empty overrides (especially CELERY_WORKER_AMOUNT=) to restore defaults） |
| **Beat 周期任务与即时任务解耦**：`beat_schedule` 由应用工厂按特性开关动态生成，beat 是独立进程模式 | 周期任务与即时任务混在同一进程会互相抢并发；`celery beat` 没起时周期任务全停但即时任务照常，误判成「任务系统全挂」 | `api/extensions/ext_celery.py:311` `beat_schedule: dict[str, CeleryBeatScheduleEntry] = {}`、`:308` `day = dify_config.CELERY_BEAT_SCHEDULER_TIME`；`api/docker/entrypoint.sh:171` `exec celery -A app.celery beat --loglevel ${LOG_LEVEL:-INFO}` |
| **异步副作用与数据库事务边界分离**：状态落库与耗时索引/向量写入分处不同 session，慢操作不持有行锁 | 在长事务里做嵌入调用 = 长时间持锁，其他 worker 撞锁失败或整库连接池耗尽；漏 commit 则状态回滚后文档永远停在 WAITING | `api/tasks/document_indexing_task.py:129-130` `# Phase 1` + `with session_factory.create_session() as session, session.begin():`；`:147` `# Phase 2: Execute indexing without holding locks from the parsing-status update.`；`:96` `session.rollback()` 后仍补 `_queue_document_summaries(...)`（`:97`） |
| **专用队列分流（`task_routes`）而不是靠任务自觉** | 运维类任务（trace / external agents / sandbox 统计）与业务索引任务抢同一批 worker 时，慢的遥测投递会饿死用户请求侧任务 | `api/extensions/ext_celery.py:226-234`（`tasks.external_agent_task.*` → `dify_config.EXTERNAL_AGENTS_QUEUE`；`tasks.trace_delivery_task.*` / `tasks.application_trace_task.*` → `dify_config.OPS_TRACE_QUEUE`；`schedule.collect_agent_sandbox_usage.collect_agent_sandbox_usage` → `OPS_TRACE_QUEUE`） |
| **无 import 链的任务必须显式装配（`imports=`）** | Celery 按任务名反序列化：名在 broker、代码没被 import 就无法执行，worker 静默拒收该类消息 | `api/extensions/ext_celery.py:22` `DATASET_TASK_MODULES = (`、`:284` `*DATASET_TASK_MODULES,  # dataset and document tasks with lazy dispatch sites` |
| **租户隔离队列不是 Celery 队列**（它是 Redis FIFO，包在 Celery 任务内） | 误把它当 Celery 队列去配 `-Q` 订阅 = 永远不会被消费；不限量则单个大租户可独占 `dataset` 队列 | `api/core/rag/pipeline/queue.py` · `TenantIsolatedTaskQueue+0`；`api/tasks/document_indexing_task.py` · `_document_indexing_with_tenant_queue+16`（`TenantIsolatedTaskQueue(tenant_id, "document_indexing")`，第 284 行） |
| **租户隔离队列的 TTL 兜底** | 「该租户有任务在等」的标记键若没有过期时间，一次崩溃会让标记永久存在，后续批次被永久挂起 | `api/core/rag/pipeline/queue.py:11` `_DEFAULT_TASK_TTL = 60 * 60  # 1 hour`、`api/core/rag/pipeline/queue.py:45` `def set_task_waiting_time(self, ttl: int = _DEFAULT_TASK_TTL):`、`api/core/rag/pipeline/queue.py:46` `self._client().setex(self._task_key, ttl, 1)` |

## 9. 完整性核销

### 本篇覆盖什么

| 覆盖项 | 落点（本篇章节） |
|---|---|
| Celery 应用工厂与三种 worker 形态（普通 / 冷启动 spawn / 健康检查）、`imports` 与 `beat_schedule` 的动态装配 | §1、§4、§5 |
| 队列目录与队列路由（24 个队列字面量 + `task_routes` 专用队列） | §1、§8 |
| 租户隔离 Redis FIFO 队列（非 Celery 队列）与每租户限流 | §3 |
| IM 收件箱任务的重试/退避/幂等/可见性契约 | §2、§8 |
| 文档索引任务的事务边界（Phase 1 / Phase 2）与 legacy 路径告警 | §3、§8 |
| Beat 周期任务清单与特性开关 | §4 |
| 生产条件 → 可观察结果对照、排障对照 | §6、§7 |
| 重实现不变量清单 | §8 |

### 本篇不覆盖什么

| 内容 | 去哪 |
|---|---|
| 工作流执行任务内部（graphon 驱动、SSE、HITL 暂停/恢复） | → [05-详细逐步说明-主链路拆解.md](05-详细逐步说明-主链路拆解.md) §5 |
| 文档分段 / 嵌入 / 向量写入 / 索引构建链 | → [12-专题-RAG索引构建链.md](12-专题-RAG索引构建链.md) |
| worker/beat 容器的 compose 服务定义、broker 镜像与 `docker/.env` 组合 | → [21-部署docker与compose栈.md](21-部署docker与compose栈.md) |
| 任务侧的权限校验（任务体内不再做 RBAC，鉴权发生在入队前的 API 层） | → [16-认证账户与权限.md](16-认证账户与权限.md)、[07-API与接口设计.md](07-API与接口设计.md) |
| 配置项全集（`CELERY_BROKER_URL` / `CELERY_BACKEND` / `CELERY_TASK_ANNOTATIONS` 等取值口径） | → [08-配置与数据流.md](08-配置与数据流.md) |
| Plugin Daemon 后台任务与插件侧异步调用 | → [14-模型供应商与插件系统.md](14-模型供应商与插件系统.md)、[21-部署docker与compose栈.md](21-部署docker与compose栈.md) |
| Celery 集群拓扑 / broker 选型 / 监控指标 | 运维文档（非源码阅读范围） |
