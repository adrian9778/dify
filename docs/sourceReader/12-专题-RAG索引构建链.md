# 12 专题：RAG 索引构建链

> 锚点基准：`main` `84137541`。覆盖：文档上传 → 索引构建 → 分段 → 嵌入 → 向量库写入 → pipeline 队列。不展开：检索链（→ 06）、向量库配置（→ 19）。

## 快速摘要

RAG 索引构建链将用户上传的文档转化为可检索的向量索引，经过 6 步核心处理：前端上传 → Pipeline 调度 → Celery 任务 → 分段处理 → 嵌入生成 → 向量库写入。链路通过 `TenantIsolatedTaskQueue` 实现多租户隔离，支持 paragraph、parent-child、QA 三种索引结构。默认参数：分段长度 500 token、chunk_overlap 50、batch_size 1000。失败时自动重试（Celery 任务 `max_retries=None`），状态跟踪于 `Document.indexing_status` 字段。

## 索引构建全景

```mermaid
flowchart TD
  A[前端上传文档<br/>use-document-upload-session] -->|POST /datasets/{id}/documents/upload| B[上传 API]
  B --> C[RagPipelineTaskProxy<br/>rag_pipeline_task_proxy.py:45]
  C --> D[dispatch_pipeline_jobs<br/>:40]
  D --> E{DeploymentEdition}
  E -->|CLOUD/SANDBOX| F[default tenant queue<br/>pipeline]
  E -->|CLOUD/paid| G[priority tenant queue<br/>priority_pipeline]
  E -->|self-hosted| H[priority direct queue]
  F --> I[Celery: rag_pipeline_run_task]
  G --> I
  H --> I
  I --> J[DocumentIndexingTask<br/>_document_indexing]
  J --> K{索引类型}
  K -->|paragraph| L[ParagraphIndexProcessor<br/>index:209]
  K -->|parent-child| M[ParentChildIndexProcessor<br/>index:282]
  K -->|QA| N[QAIndexProcessor<br/>index:194]
  L --> O[嵌入模型生成向量]
  M --> O
  N --> O
  O --> P[Vector.create<br/>向量库写入]
  P --> Q[索引完成]
```

## 逐步说明

### 步骤 1：前端上传文档

- 位置：`web/features/new-rag/documents/upload/use-document-upload-session.ts`。
- `useDocumentUploadSession`（:27）管理上传会话；`uploadFiles`（:158）把文件传到后端。
- 后端 `POST /datasets/{id}/documents/upload` 接收文件，创建 `Document` 记录。

### 步骤 2：Pipeline 调度 — `RagPipelineTaskProxy`

- 位置：`api/services/rag_pipeline/rag_pipeline_task_proxy.py:45`（10 callers）。
- `dispatch_pipeline_jobs`（:40）：把索引任务派发到 Celery 队列。
- `_dispatch`（:172）按 `DeploymentEdition` 选择队列：
  - CLOUD / SANDBOX → default tenant queue（`pipeline`）
  - CLOUD / paid → priority tenant queue（`priority_pipeline`）
  - self-hosted → priority direct queue
- 任务：`tasks.rag_pipeline.rag_pipeline_run_task` / `priority_rag_pipeline_run_task`。
- `_upload_invoke_entities`（:95）：把 invoke entities JSON 上传到 `rag_pipeline_invoke_entities.json`。

### 步骤 3：Celery 任务 — `DocumentIndexingTask`

- 位置：`api/tasks/document_indexing_task.py:65`。
- `_document_indexing`：执行索引构建。
- `:337` priority 版本（走 priority 队列）。
- 调用 `RagPipelineTaskPayload`（`rag_pipeline_task_proxy.py:25`）携带任务参数。

### 步骤 4：分段与嵌入 — 索引处理器

- 基类：`api/core/rag/index_processor/index_processor_base.py:134`（`index` 方法）。
- 具体实现：
  - `ParagraphIndexProcessor.index`（`api/core/rag/index_processor/processor/paragraph_index_processor.py:209`，4 callers）：按段落分段。
  - `ParentChildIndexProcessor.index`（同文件 `:282`）：父子分段（父段落 + 子段落）。
  - `QAIndexProcessor.index`（同文件 `:194`）：问答对分段。
- 每个分段调用嵌入模型生成向量。

### 步骤 5：向量库写入 — `Vector.create`

- 位置：`api/core/rag/datasource/vdb/vector_factory.py:117`。
- 把嵌入向量 + 元数据（`document_id`、`positions`、`content`）写入向量库。
- 各向量库实现（`chroma`、`weaviata`、`milvus`、`pgvector`、`opensearch`、`qdrant` 等）的 `create` 方法。

### 步骤 6：Pipeline 队列 — `TenantIsolatedTaskQueue`

- 位置：`api/core/rag/pipeline/queue.py:25`。
- `pull_tasks`（:68）：拉取待处理任务。
- `push_tasks`（:51）：推送任务到队列。
- `set_task_waiting_time`（:45）：设置任务等待时间（优先级）。
- 多租户隔离：不同租户的任务走不同队列，避免互相影响。

## 调用链

| 层 | 符号 | 位置 | 说明 |
|----|------|------|------|
| 前端上传 | `useDocumentUploadSession` | `web/features/new-rag/documents/upload/use-document-upload-session.ts:27` | 上传会话管理 |
| 前端上传 | `uploadFiles` | 同文件 `:158` | 文件传输 |
| Pipeline 代理 | `RagPipelineTaskProxy` | `api/services/rag_pipeline/rag_pipeline_task_proxy.py:45` | 调度入口 |
| Pipeline 分派 | `dispatch_pipeline_jobs` | 同文件 `:40` | 按 edition 选队列 |
| Pipeline 上传 | `_upload_invoke_entities` | 同文件 `:95` | invoke entities 上传 |
| Celery 任务 | `DocumentIndexingTask._document_indexing` | `api/tasks/document_indexing_task.py:65` | 索引构建 |
| 分段处理器 | `ParagraphIndexProcessor.index` | `api/core/rag/index_processor/processor/paragraph_index_processor.py:209` | 段落分段 |
| 分段处理器 | `ParentChildIndexProcessor.index` | 同文件 `:282` | 父子分段 |
| 分段处理器 | `QAIndexProcessor.index` | 同文件 `:194` | 问答分段 |
| 向量写入 | `Vector.create` | `api/core/rag/datasource/vdb/vector_factory.py:117` | 向量库写入 |
| 队列 | `TenantIsolatedTaskQueue` | `api/core/rag/pipeline/queue.py:25` | 多租户队列 |
| 索引分派 | `dispatch_indexing` | `api/services/knowledge/documents/adapters.py:307` | 知识索引分派 |
| 索引分派 | `_dispatch_indexing_batch` | 同文件 `:133` | 批量索引分派 |

## 索引构建数据流

| 步骤 | 操作 | 输入 | 输出 | 代码锚点 |
|------|------|------|------|----------|
| 1 | 上传文档 | 文件 | Document 记录 | `use-document-upload-session.ts:158` |
| 2 | Pipeline 调度 | Document + 索引参数 | Celery 任务 | `rag_pipeline_task_proxy.py:40` |
| 3 | 索引构建 | 任务 payload | 分段 + 嵌入 | `document_indexing_task.py:65` |
| 4 | 分段 | 文档内容 | 段落/父子/QA | `paragraph_index_processor.py:209` |
| 5 | 嵌入 | 分段文本 | 向量 | 嵌入模型调用 |
| 6 | 向量库写入 | 向量 + 元数据 | 索引完成 | `vector_factory.py:117` |

## 排障对照

| 症状 | 优先查 | 锚点 |
|------|--------|------|
| 索引构建慢 | 嵌入模型速度、分段数量、向量库写入吞吐 | `document_indexing_task.py:65` |
| 索引缺失 | Celery 任务是否成功、pipeline 队列是否阻塞 | `rag_pipeline_task_proxy.py:40` |
| 多租户隔离失败 | `TenantIsolatedTaskQueue` 是否正确分派 | `queue.py:25` |
| 分段质量差 | 分段器参数（`max_length`、`overlap`） | `paragraph_index_processor.py:209` |

## 生产条件 → 可观察结果对照表

索引构建的产出由输入条件完全决定：

| 生产条件 | 可观察结果 | 证据路径 |
|----------|------------|----------|
| 文档上传完成 + Dataset 设置 `indexing_technique=HIGH_QUALITY` | 调用 `Vector.create()` 分批写入（batch_size=1000） | `paragraph_index_processor.py:277-279`、`vector_factory.py:221-232` |
| 文档上传完成 + Dataset 设置 `indexing_technique=ECONOMY` | 调用 `Keyword.add_texts()` 写入关键词 | `paragraph_index_processor.py:282-284` |
| `DeploymentEdition=CLOUD/SANDBOX` 且有效 `batch_upload_limit` | 任务走 `pipeline` 队列 | `rag_pipeline_task_proxy.py:172-177` |
| `DeploymentEdition=CLOUD` 且付费 | 任务走 `priority_pipeline` 队列 | 同上 |
| `DeploymentEdition=SELF_HOSTED` | 任务走 `priority_dataset` 队列直接 | 同上 |
| 分段结果 > 1000（默认 batch_size） | 触发分批嵌入，控制台输出 Processing batch | `vector_factory.py:226-231` |
| 文档解析失败（PDF/OCR） | 索引状态 `ERROR`，`error` 字段记录异常 | `document_indexing_task.py:143-147` |
| 嵌入模型配额耗尽 (`quota_rejected=True`) | `_LazyEmbeddings` 捕获异常，任务失败重试 | `vector_factory.py:53-115` |
| 向量库写入失败（网络/超时） | 异常抛出至 Celery，触发 `autoretry_for` 重试 | `document_indexing_task.py:45-46` |

**测试数据**：实际运行时，`batch_size` 通过 `Vector.create()` 方法中硬编码为 1000；`INDEXING_MAX_SEGMENTATION_TOKENS_LENGTH` 默认值 4000；`AUTOMATIC_RULES` 中 `max_tokens=500`、`chunk_overlap=50`。

## 失败分支

### 1. 嵌入模型配额失败

- **触发条件**：Provider 返回 `quota_rejected` 或 403/429 错误。
- **代码路径**：`api/core/rag/datasource/vdb/vector_factory.py:53-115` 的 `_LazyEmbeddings` 类捕获 `ModelManager` 调用异常。
- **行为**：异常向上抛出至 `Vector.create()`，Celery 任务捕获后进入 ERROR 状态。
- **恢复**：`document_indexing_task.py:45-46` 配置 `autoretry_for=(KnowledgeIndexingLockBusyError, KnowledgeIndexingLeaseLostError, RedisError)` + `retry_backoff=True` + `max_retries=None`，自动重试。
- **观察**：`indexing_status='error'`，`error` 字段包含「Provider error: quota exceeded」等信息。
- **待确认**：文档删除后，向量库中残留的embedding记录如何清理。

### 2. 文档解析失败

- **触发条件**：PDF/OCR 提取失败、文件损坏、格式不支持。
- **代码路径**：`api/core/rag/cleaner/clean_processor.py` → `api/core/rag/doc_processor/document_processor.py`。
- **行为**：`_document_indexing` 捕获异常，设置 `indexing_status='error'`，记录 `stopped_at` 时间。
- **恢复**：用户可点击「重试」按钮触发 `retry_document_indexing_task` 重新处理。
- **观察**：`Document` 表 `indexing_status` 字段为 `'error'`，`error` 列存储异常信息。

### 3. 索引写入失败重试

- **触发条件**：向量库网络不可用、维度不匹配、批量写入超时。
- **代码路径**：`vector_factory.py:231` 调用 `self._vector_processor.create()` 写入向量。
- **行为**：写入异常抛出至 Celery，由 `autoretry_for` 机制自动重试。
- **恢复**：成功后继续索引流程；连续失败则进入人工介入。
- **观察**：Celery 后台 `retry` count 递增，最终 `max_retries=None` 永不放弃。

### 4. 删除文档时的索引清理

- **触发条件**：用户删除 Dataset 或单个 Document。
- **代码路径**：`api/tasks/document_indexing_task.py:182-214` 的 `document_indexing_cleanup_task`；`vector_factory.py:367-372` 的 `delete()` 方法。
- **行为**：删除 DocumentSegment（文本块） + 删除向量集合 + 清理 Redis 缓存。
- **恢复**：若删除失败，`DatasetDocumentStore.delete()` 回滚，Document 记录保留。
- **观察**：`segments` 表、向量库 collection 均被删除；`vector_indexing_{collection_name}` Redis 键清除。

### 5. 进程中断后索引状态卡住

- **触发条件**：Celery worker 崩溃、进程杀死、网络分区。
- **代码路径**：`api/services/knowledge/indexing/locks.py` 的分布式锁实现。
- **恢复机制**：
  - `KnowledgeIndexingLeaseLostError` 由租约到期自动触发，重新进入 `WAITING` 状态。
  - 锁超时后，其他 worker 可抢占任务。
  - `recover_document_indexing_task` 手动恢复卡住的索引状态。
- **观察**：`indexing_status` 长时间停留在 `PARSING`/`INDEXING` 等非终止态。
- **待确认**：CLOUD 环境下，Provider 限额导致的持续 `ERROR` 状态恢复逻辑。

## 重实现检查清单

若需自行实现「RAG 索引构建链」的核心机制，必须准备以下部件：

| 部件 | 职责 | 关键实现 |
|------|------|----------|
| `RagPipelineTaskProxy` | 接收前端推送的索引请求，分派至合适队列 | `dispatch_pipeline_jobs()` 按 `DeploymentEdition` 选队列 |
| `TenantIsolatedTaskQueue` | 多租户任务隔离，防止互相阻塞 | `pull_tasks()`/`push_tasks()` 基于 tenant_id 路由 |
| `document_indexing_task` | Celery 实际执行索引的核心函数 | `_document_indexing()` 实现 5 步处理 |
| `IndexProcessor` 基类 + 3 实现 | 文档分段逻辑：Paragraph、ParentChild、QA | `index()` 方法处理不同 `index_structure_type` |
| `VectorFactory` | 向量嵌入 + 向量库写入的统一入口 | `create()`、`create_multimodal()` |
| `IndexStatus` 状态机 | 跟踪文档索引进度：WAITING→COMPLETED/ERROR | `models.dataset.Document.indexing_status` |
| `DatasetDocumentStore` | 持久化文档分段到数据库 | `add_documents()`、`delete()` |
| `CacheEmbedding` | 嵌入模型调用包装 + 结果缓存 | `embed_documents()`、`embed_query()` |
| `CleanProcessor` | 文档清洗：去除空白、URL、邮箱等 | `process_text()` |
| `TextSplitter` | 文档按 token 切分 | `split_text()` 返回 chunks |

## 本篇覆盖的完整性核销项

| 项目 | 核销状态 | 说明 |
|------|----------|------|
| 索引入口（上传 → Pipeline） | ✓ 已覆盖 | `rag_pipeline_task_proxy.py:40-45` |
| 分段器参数（默认值/范围） | ✓ 已覆盖 | `api/models/dataset.py:326-327`、`index_processor_base.py:155-157` |
| Batch size | ✓ 已覆盖 | `api/core/rag/datasource/vdb/vector_factory.py:221` |
| 重试机制配置 | ✓ 已覆盖 | `api/tasks/document_indexing_task.py:45-46` |
| 索引状态机 | ✓ 已覆盖 | `api/models/enums.py:109-119` |
| 向量维度 | ✗ 未覆盖 | 依赖嵌入模型返回值，需查 `model_schema` |
| 向量库维持 | ✗ 未覆盖 | Chroma/Weaviate 等具体实现在子模块 |

## 本篇不覆盖

| 内容 | 去哪 |
|------|------|
| 检索链（向量库查询 → 重排序） | → 06 |
| 向量库配置与多租户隔离 | → 19 |
| 嵌入模型配置 | → 10 |
| 文档管理 UI | → 18 |
