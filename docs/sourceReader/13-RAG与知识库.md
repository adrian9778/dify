# 13 专题：RAG 与知识库

> 锚点基准：`main` `84137541`。覆盖：知识库（Dataset）创建 / 读取 / 更新 / 删除、文档与分段管理、外部知识库、检索配置。不展开：检索链执行（→ 06）、索引构建（→ 12）、向量库选型（→ 19）。

## 快速摘要

1. 知识库（Dataset，大白话：一组被切段并建了索引的文档集合）的增删改查全部走「控制器 → 服务门面 → 应用服务 → 仓储 → 模型」五层，控制器不直接碰 ORM。
2. 服务入口唯一：`api/extensions/ext_application_services.py:1427` `application_services()` 返回 `ApplicationServices`（`api/extensions/ext_application_services.py:434`），其下 `KnowledgeServices` 分组在 `api/extensions/application_services/knowledge.py:112`。
3. 创建知识库的真正实现在 `api/services/knowledge/datasets/application.py:302` `create_dataset`（Protocol 声明 `:69`，类 `DatasetApplicationService` 在 `:188`，另一条 `create_dataset_with_requested_permission` 在 `:312`）。
4. 创建顺序：RBAC 默认权限 → 嵌入模型解析 → 重排模型校验 → 外部库参数校验 → 写 `datasets` 表 → 初始化 creator 权限；初始化失败会回滚删库（`api/services/knowledge/datasets/application.py:390` `finish_created_dataset`）。
5. 外部知识库与普通库共用同一入口，靠 `provider` 字段分流（`api/models/dataset.py:171`），外部绑定另存 `ExternalKnowledgeBindings`（`api/models/dataset.py:894`）。
6. 检索配置存在 `Dataset.retrieval_model` JSON 列（`api/models/dataset.py:200`，可为 NULL）；读取时由 `retrieval_model_dict`（`api/models/dataset.py:234`）补默认值，空字段逐项回落到默认。
7. 已发布知识库改索引口径受限：分块结构不可改、`high_quality` 不可退到 `economy`（`api/services/knowledge/datasets/application.py:99`）。
8. 文档与分段各有独立控制器：文档 `api/controllers/console/datasets/datasets_document.py:364`，分段 `api/controllers/console/datasets/datasets_segments.py:225`。

## 知识库管理全景

```mermaid
flowchart TD
  A[前端 Dataset 页 / 创建表单] -->|POST /console/api/datasets| B[console 控制器]
  A2[外部知识库创建页] -->|POST /console/api/datasets  provider=external| B
  B --> C[ApplicationServices 门面<br/>api/extensions/ext_application_services.py:1427]
  C --> D[KnowledgeServices 分组<br/>api/extensions/application_services/knowledge.py:112]
  D --> E[DatasetApplicationService<br/>knowledge/datasets/application.py]
  E --> F[DatasetRepository.create_dataset<br/>dataset_repository.py:482]
  F --> G{provider}
  G -->|normal| H[Dataset 记录<br/>api/models/dataset.py:150]
  G -->|external| I[ExternalKnowledgeBindings<br/>api/models/dataset.py:894]
  H --> J[RAG 文档上传 + 分段 + 嵌入<br/>→ 12]
  I --> K[get_retrieval_request<br/>外部检索请求 → 06]
```

## 逐步说明

### 步骤 1：前端发起

- 位置：`web/app/features/new-rag/create/page.tsx`（`CreateKnowledgePage`，由 `web/app/(console)/datasets/new/create/page.tsx` 挂载）、`web/app/components/datasets/external-knowledge-base/create/index.tsx:20`。
- 普通知识库走 `useCreateDatasetMutation`；外部知识库走 `ExternalKnowledgeBaseCreate`（`handleFormChange` 同文件 `web/app/components/datasets/external-knowledge-base/create/index.tsx:41`，默认载荷 `provider: 'external'` 在同文件 `:34`，`external_retrieval_model` 初值 `top_k: 4` 在同文件 `:30`）。
- 外部检索参数表单见 `web/app/components/datasets/external-knowledge-base/create/RetrievalSettings.tsx`；知识库基础字段（名称 / 描述）见 `web/app/components/datasets/external-knowledge-base/create/InfoPanel.tsx`。

### 步骤 2：控制台控制器

- 位置：`api/controllers/console/datasets/datasets.py:481`（`DatasetApi`、批量 `POST` 建库、`PATCH`/`DELETE` 同文件）。
- 文档管理：`api/controllers/console/datasets/datasets_document.py:364` `DatasetDocumentListApi`（`GET` 列表 / `POST` 上传），错误经 `_raise_document_error` / `_raise_document_indexing_error` 映射。
- 分段管理：`api/controllers/console/datasets/datasets_segments.py`（`DatasetDocumentSegmentListApi` `api/controllers/console/datasets/datasets_segments.py:225`、单条 `api/controllers/console/datasets/datasets_segments.py:287`、新增 `api/controllers/console/datasets/datasets_segments.py:322`（`DatasetDocumentSegmentAddApi`）、更新 `api/controllers/console/datasets/datasets_segments.py:359`（`DatasetDocumentSegmentUpdateApi`）；未知 `change_status` action 在进入 service 前拒绝）。

### 步骤 3：服务门面与分组

- 位置：`api/extensions/ext_application_services.py:1427` `application_services()` → `api/extensions/ext_application_services.py:434` `ApplicationServices` → `api/extensions/application_services/knowledge.py:112` `KnowledgeServices`（`datasets` / `documents` / `external` / `retrieval` / `hit_testing` 分组，各 4 callers）。
- 控制器不直接碰 ORM，全部经门面；RBAC 键经 `get_dataset_permission_keys` 计算。

### 步骤 4：Dataset 应用服务

- 位置：`api/services/knowledge/datasets/application.py`（`DatasetApplicationService`（Protocol 声明 `create_dataset` 在 `api/services/knowledge/datasets/application.py:69`；实现类 `DatasetApplicationService` 在同文件 `:188`，具体 `create_dataset` 在 `:302`，另有 `create_dataset_with_requested_permission` 在 `:312`））。
- 创建时：解析嵌入模型（`resolve_embedding_model` / `resolve_default_embedding_model`）、校验重排模型、写库、初始化 creator access；失败则补偿回滚。
- 外部知识库：`api/services/knowledge/external/application.py:188` `create_dataset`（5 callers）→ `api/repositories/knowledge/external_repository.py:193`；重名报 application error、绑定先 commit 再同步 creator、拒绝绑定外来模板。

### 步骤 5：仓储层与数据模型

- 位置：`api/repositories/knowledge/dataset_repository.py:482` `create_dataset`（3 callers；e2e 验证重名拒绝、external 绑定同事务 commit）。
- 模型：`api/models/dataset.py:150` `Dataset(TypeBase)`（`datasets` 表，779 callers）；`Document` 同文件 `api/models/dataset.py:374`；外部绑定 `ExternalKnowledgeBindings` `api/models/dataset.py:894`。
- 检索配置：`Dataset.retrieval_model`（JSON）；外部检索 `external_retrieval_model` property `api/models/dataset.py:226`。

### 步骤 6：读取投影

- 位置：`api/services/knowledge/dataset_read_service.py:163` `format_document_read_projection`（把 `DocumentReadProjection` 拍平成 dict，供列表/详情接口）。
- 分段 CRUD 经 `KnowledgeIndexingLease` / `DocumentRetryBatch`（`api/services/knowledge/documents/application.py:182` `document`、`api/services/knowledge/documents/application.py:961` `retry_documents`）。

### 步骤 7：工具侧引用

- 位置：`api/core/tools/utils/dataset_retriever/dataset_retriever_base_tool.py:12` `DatasetRetrieverBaseTool`（持 `KnowledgeRetriever`；`_publish_retriever_resources` 发 `RetrievalSourceMetadata`（`api/core/tools/utils/dataset_retriever/dataset_retriever_base_tool.py:12`））。
- 前端 prompt-editor 的 `ContextBlockType`（`web/app/components/base/prompt-editor/types.ts:31`）经 `datasets?: Dataset[]` 引用知识库。

## 调用链

| 层 | 符号 | 位置 | 说明 |
|----|------|------|------|
| 前端创建 | `ExternalKnowledgeBaseCreate` | `web/app/components/datasets/external-knowledge-base/create/index.tsx:20` | 外部知识库表单 |
| 控制台控制器 | `DatasetApi` | `api/controllers/console/datasets/datasets.py:481` | 读/改/删 |
| 文档控制器 | `DatasetDocumentListApi` | `api/controllers/console/datasets/datasets_document.py:364` | 文档列表/上传 |
| 分段控制器 | `DatasetDocumentSegmentListApi` | `api/controllers/console/datasets/datasets_segments.py:225` | 分段列表/增改 |
| 服务门面 | `application_services` | `api/extensions/ext_application_services.py:1427` | 全局服务入口 |
| 知识服务分组 | `KnowledgeServices` | `api/extensions/application_services/knowledge.py:112` | datasets/documents/external/retrieval |
| 应用服务 | `create_dataset` | `api/services/knowledge/datasets/application.py:69` | 创建（模型解析+补偿） |
| 外部应用服务 | `create_dataset` | `api/services/knowledge/external/application.py:188` | 外部知识库创建 |
| 仓储 | `create_dataset` | `api/repositories/knowledge/dataset_repository.py:482` | 写 `datasets` 表 |
| 模型 | `Dataset` | `api/models/dataset.py:150` | `datasets` 表 |
| 外部绑定 | `ExternalKnowledgeBindings` | `api/models/dataset.py:894` | 外部知识库绑定 |
| 读取投影 | `format_document_read_projection` | `api/services/knowledge/dataset_read_service.py:163` | 列表/详情投影 |

## 数据流

| 步骤 | 操作 | 输入 | 输出 | 代码锚点 |
|------|------|------|------|----------|
| 1 | 创建表单 | name/嵌入模型/retrieval_model | 创建请求 | `web/app/components/datasets/external-knowledge-base/create/index.tsx:24` |
| 2 | 控制器鉴权 | RequestContext + RBAC 键 | 通过/拒绝 | `api/controllers/console/datasets/datasets.py:481` |
| 3 | 模型解析 | provider/model | 嵌入模型配置 | `api/services/knowledge/datasets/application.py:188` |
| 4 | 写库 | DatasetCreateMutation | dataset.id | `api/repositories/knowledge/dataset_repository.py:482` |
| 5 | 外部绑定 | template_id + external_knowledge_id | ExternalKnowledgeBindings | `api/repositories/knowledge/external_repository.py:193` |
| 6 | 文档上传/分段 | 文件/分段 | Document + Segment | `api/controllers/console/datasets/datasets_document.py:364`、`api/controllers/console/datasets/datasets_segments.py:225` |
| 7 | 工具引用 | DatasetRef | 检索源元数据 | `api/core/tools/utils/dataset_retriever/dataset_retriever_base_tool.py:12` |

## 排障对照

### 生产条件 → 可观察结果

| 生产条件（开关 / 配置 / 状态） | 代码判定点 | 可观察结果（实测值 / 报错字面串） |
|---|---|---|
| RBAC 已启用 | `api/services/knowledge/datasets/application.py:309` `permission = "all_team_members" if self._rbac_enabled else ...` | 创建时提交的 `permission` 恒为 `all_team_members`，前端传的 `only_me` 被忽略 |
| RBAC 未启用且请求未带 `permission` | 同上 `... values.get("permission") or "only_me"` | 落库 `permission = only_me` |
| `indexing_technique = high_quality` 且 provider + model 都非空 | `api/services/knowledge/datasets/application.py:340-349` | 走 `resolve_embedding_model`；解析失败由模型层抛错，知识库不落库 |
| `indexing_technique = high_quality` 但 provider / model 有一个为空 | `api/services/knowledge/datasets/application.py:348-349` | 回落 `resolve_default_embedding_model`（用 workspace 默认嵌入模型） |
| `indexing_technique` 非 `high_quality`（即 economy） | `api/services/knowledge/datasets/application.py:336`（`if indexing_technique == "high_quality":` 整块跳过） | 不解析嵌入模型，`embedding_model*` 两列写 NULL（`api/models/dataset.py:197`） |
| `provider = external` 且缺 `external_knowledge_api_id` | `api/services/knowledge/datasets/application.py:363` | `ValueError("external_knowledge_api_id is required")` → 接口 400 |
| `provider = external` 且缺 `external_knowledge_id` | `api/services/knowledge/datasets/application.py:365` | `ValueError("external_knowledge_id is required")` → 400 |
| `provider = external` 但模板不属于本 workspace | `api/services/knowledge/datasets/application.py:367` | `ValueError("External API template not found.")` |
| 同 workspace 内知识库重名 | `api/services/knowledge/datasets/application.py:388`（仓储抛 `DatasetNameConflictError` 被转译） | `DatasetNameDuplicateError`（原异常作为 `from error` 保留） |
| `Dataset.retrieval_model` 列为 NULL（老数据） | `api/models/dataset.py:248-249` | 接口返回默认：`search_method=semantic_search`、`reranking_enable=false`、`reranking_model` 两个空串、`top_k=2`、`score_threshold_enabled=false` |
| `retrieval_model` 里某关键键为空串或 None | `api/models/dataset.py:251-255` | 仅该键回落到默认，其余存值原样返回（不覆写整份配置） |
| 外部知识库取检索参数 | `api/models/dataset.py:226-231` | 默认只有两项：`top_k=2`、`score_threshold=0.0`（与普通库默认集不同） |
| 已发布知识库改分块结构 | `api/services/knowledge/datasets/application.py:99` | `ValueError("Chunk structure is not allowed to be updated.")` |
| 已发布知识库从 `high_quality` 改回 `economy` | `api/services/knowledge/datasets/application.py:101` | `ValueError("Knowledge base indexing technique is not allowed to be updated to economy.")` |
| 更新成 `high_quality` 但缺 provider/model | `api/services/knowledge/datasets/application.py:109` | `ValueError("Embedding model provider and model are required for high quality indexing")` |
| 更新时 `indexing_technique` 既非 high_quality 也非 economy | `api/services/knowledge/datasets/application.py:120` | `ValueError("Invalid index method")` |
| 快照是 `high_quality`、新配置是 `economy`（未发布的库） | `api/services/knowledge/datasets/application.py:122` | `action = DatasetIndexAction.REMOVE`（旧向量索引被撤，不报错） |
| 由未建索引/`economy` 升到 `high_quality`，或换了嵌入模型 | `api/services/knowledge/datasets/application.py:115-118` | `DatasetIndexAction.ADD` / `UPDATE`（触发重建，走 12 篇链路） |
| 校验模型期间另一请求改了该库 | `api/services/knowledge/datasets/application.py:541` | `DatasetConcurrentUpdateError("Dataset changed while model settings were being validated")` |
| 删除不存在（或已被并发删除）的知识库 | `api/services/knowledge/datasets/application.py:546` | `DatasetNotFoundError` |
| 请求上下文限定了可见 dataset（`context.resource_dataset_ids` 非 None） | `api/services/knowledge/datasets/application.py:333` | `DatasetAccessDeniedError`，创建/改权限入口直接拒 |

## 失败分支与补偿

| 场景 | 失败点 | 系统行为 | 锚点 |
|---|---|---|---|
| 知识库行已写入，但 creator 权限初始化失败 | `finish_created_dataset` 捕获全部异常 | 反向清理：调用 `delete_with_relations` 删掉刚建的库，再抛原异常 | `api/services/knowledge/datasets/application.py:391`（定义）、`:403`（`self._cleanup_dataset(cleanup)`）、`:405`（清理本身再失败 → `DatasetCreationRecoveryError(dataset_id)`） |
| 清理时发现库已经不存在 | `cleanup is None` | 改抛 `DatasetNotFoundError`（不静默成功） | `api/services/knowledge/datasets/application.py:402` |
| 创建请求带越权的 dataset 范围 | `_create_dataset` 首行守卫 | 立刻 `DatasetAccessDeniedError`，不进入写库 | `api/services/knowledge/datasets/application.py:333` |
| 外部库模板缺失 | 写库前的存在性检查 | 抛 `ValueError("External API template not found.")` → 接口 400，`datasets` 表零写入 | `api/services/knowledge/datasets/application.py:367` |
| 更新时并发冲突 | 乐观重试耗尽 | `DatasetConcurrentUpdateError`，不落半成品配置 | `api/services/knowledge/datasets/application.py:541` |
| 删除后仍有引用需要级联 | `delete_with_relations` 返回清理计划 | 由 `_cleanup_dataset` 逐类清理（向量索引、绑定、子资源） | `api/services/knowledge/datasets/application.py:547` |
| 嵌入模型解析失败（创建路径） | `resolve_embedding_model` / `resolve_default_embedding_model` 抛错 | 异常直接上抛，`datasets` 表不落库（校验在写库之前） | `api/services/knowledge/datasets/application.py:340-349` |
| 重排模型不可用 | `validate_reranking_model` | 写库前抛错，检索配置不会被半保存 | `api/services/knowledge/datasets/application.py:351-356` |

## 重实现检查清单

1. 服务入口单例化：一个 `application_services()` 门面（`api/extensions/ext_application_services.py:1427`）持有分组服务（`api/extensions/application_services/knowledge.py:112`）；控制器只拿门面，不 import 具体 service 模块。
2. 权限在入口决定，不在仓储决定：`_rbac_enabled` 分支只在应用服务里出现一次（`:309` / `:318`），仓储只接受已定权限的 mutation。
3. 「先校验后写」是硬顺序：嵌入模型解析（`:340-349`）→ 重排校验（`:351-356`）→ 外部库参数校验（`:361-367`）→ 写库（`:370+`）→ 权限初始化与补偿（`:391`）。任何重实现把校验放到写之后都会留脏行。
4. 名称冲突用专用异常转译，而不是复用通用 500：`DatasetNameConflictError` → `DatasetNameDuplicateError`（`:388`），保留 `from error` 链。
5. 默认检索参数属于「读取侧归一化」而非「写入侧填默认」：NULL 列照原样存，读取时补默认（`api/models/dataset.py:234-255`）；普通库默认集与外部库默认集不同（`top_k=2`、外部还有 `score_threshold=0.0`）——重实现时不要把两处默认合并成一份。
6. 索引口径变更要产出显式动作枚举（ADD/UPDATE/REMOVE，`api/services/knowledge/datasets/application.py:115-122`），不能只改列值；REMOVE 分支对应「向量索引撤销」，漏掉它会让旧向量残留。
7. 已发布（`has_published`）知识库受限项必须显式拒绝并给出可读消息（`:99`、`:101`），不能静默降级。
8. 并发写要带乐观重试并明确终态异常（`:537-541`），重试耗尽抛 `DatasetConcurrentUpdateError` 而不是返回旧快照。
9. 外部知识库不新建一条独立创建链：同一个 `create_dataset` 入口按 `provider` 分流（`api/models/dataset.py:171`），绑定另表 `ExternalKnowledgeBindings`（`api/models/dataset.py:894`）。
10. 列表/详情一律经读取投影（`api/services/knowledge/dataset_read_service.py:163`），控制器不直接序列化 ORM 对象。

### 完整性核销

本篇覆盖：Dataset 创建（含 RBAC 权限判定、嵌入/重排模型校验、外部库参数校验、重名转译、创建后补偿）、更新（索引口径受限项与 ADD/UPDATE/REMOVE 动作）、删除（含级联清理入口）、读取投影、检索配置的存储与默认值归一化、外部知识库绑定表、文档/分段控制器入口、工具侧 dataset 引用类型。
本篇**不**覆盖（下表指向对应篇目）：检索执行细节、文档索引构建流程、向量库选型与配置、外部 provider 的实际 HTTP 调用、pipeline（导入流水线）编排（→ 12）。

## 本篇不覆盖

| 内容 | 去哪 |
|------|------|
| 检索执行（向量查询 → 重排） | → 06 |
| 文档索引构建（分段 → 嵌入 → 向量写入） | → 12 |
| 向量库配置与选型 | → 19 |
| 外部检索 provider 调用 | → 06 |
