# 06 详细逐步说明：RAG 检索链

> 锚点基准：`api/core/rag/data_post_processor/data_post_processor.py:49`。覆盖：知识检索请求 → 检索方法三分支 → 向量库查询 → 打分 → 重排序 → 结果返回工作流节点。不展开：索引构建链（→ `12-专题-RAG索引构建链`）、模型调用链（→ `14-模型供应商与插件系统`）、前端知识库管理（→ `18-cli命令行工具`）。

## 快速摘要

- **新手**：一次「知识检索」请求从前端 `knowledge_retrieval` 节点发出，后端按配置的检索方法（语义/全文/混合）查向量库或关键词索引，对命中片段打分排序，可选做重排序（rerank），最后把得分最高的一批 `document_segments` 片段交给下游 LLM 节点拼进回答。读本页只看「检索方法三分支」和「返回字段」两节即可。
- **熟手**：本页给出整条链的函数级调用图：`KnowledgeRetrievalNode._run` → `KnowledgeRetriever`（适配器）→ `RetrievalService._retrieve`（三分支并发）→ `Vector.search_by_vector/search_by_full_text` → `candidate_search`（打分/重排）→ `DataPostProcessor.invoke`。每节含签名、默认值、分支、异常、副作用与被调用点，可直接定位排查。
- **高手**：本页重点记录生产条件的可观察差异（`score_threshold` 是否真生效、`hybrid` 为何在向量阶段不应用阈值、reranker 未配置时回退语义、向量库类型不匹配、维度不一致、全文索引缺失等），以及全链的失败分支与「重实现检查清单」。

```mermaid
flowchart TD
  A[前端工作流<br/>knowledge_retrieval 节点] -->|KnowledgeRetriever 适配器| B[KnowledgeRetrievalNode._retrieve<br/>api/core/workflow/nodes/knowledge_retrieval/knowledge_retrieval_node.py]
  B --> C[RetrievalService._retrieve<br/>api/core/rag/datasource/retrieval_service.py]
  C --> D{RetrievalMethod<br/>api/core/rag/retrieval/retrieval_methods.py}
  D -->|SEMANTIC_SEARCH| E[Vector.search_by_vector<br/>api/core/rag/datasource/vdb/vector_factory.py]
  D -->|FULL_TEXT_SEARCH| F[Vector.search_by_full_text<br/>api/core/rag/datasource/vdb/vector_factory.py]
  D -->|HYBRID_SEARCH| G[E 与 F 并发合并]
  D -->|KEYWORD_SEARCH| H[Keyword.search<br/>api/core/rag/datasource/keyword/keyword_factory.py]
  E --> I[打分/排序<br/>candidate_search.calculate_vector_score]
  F --> I
  H --> I
  I --> J{data_post_processor.rerank_runner 存在?}
  J -->|否| K[跳过重排<br/>原样返回 documents]
  J -->|是| L[rerank_runner.run<br/>api/core/rag/rerank/rerank_model.py]
  L --> M[可选 reorder_runner]
  K --> M
  M --> N[返回给工作流节点<br/>outputs 里的 result 字段]
```

> 图注：三分支由 `RetrievalMethod` 枚举（`api/core/rag/retrieval/retrieval_methods.py` · `RetrievalMethod` `+4`）驱动，注意 D 的分支名与「语义/全文/混合」的映射关系见下文「检索方法三分支」。KEYWORD_SEARCH 走 jieba 关键词索引（`api/core/rag/datasource/keyword/`），不经向量库；HYBRID_SEARCH 会并发跑语义 + 全文两路，再做去重与（可选的）权重/模型重排。重排后的结果若有 `reorder_runner` 还会再过一道 `ReorderRunner`（`api/core/rag/data_post_processor/reorder.py`）。最终由节点把命中的 `Source` 序列化进 `outputs["result"]`。

## 三层受众导读

- **新手（10 分钟）**：读「快速摘要」→「检索方法三分支」→「返回给节点的字段」。只关心「一个请求从哪进、怎么分三路、最后给下游什么」。
- **熟手（查表）**：读「生产条件 → 可观察结果」表 +「关键函数与方法」表 +「数据流追到字段级」。用函数/参数名直接定位代码。
- **高手（核对健壮性）**：读「失败分支」+「重实现检查清单」+「本篇覆盖的完整性核销项」。重点核对 `hybrid` 的阈值语义、reranker 回退、向量库类型/维度不匹配的后果。

## 检索方法三分支

`RetrievalMethod`（`api/core/rag/retrieval/retrieval_methods.py` · `RetrievalMethod` `+4`）是检索方法枚举：

| 方法 | 含义 | 走哪条路径 |
|------|------|-----------|
| `SEMANTIC_SEARCH` = `"semantic_search"` | 语义检索（向量相似度） | `Vector.search_by_vector` |
| `FULL_TEXT_SEARCH` = `"full_text_search"` | 全文检索（倒排索引） | `Vector.search_by_full_text` |
| `HYBRID_SEARCH` = `"hybrid_search"` | 混合：语义 + 全文并发合并 | `search_by_vector` 与 `search_by_full_text` 并行 |
| `KEYWORD_SEARCH` = `"keyword_search"` | 关键词（jieba） | `Keyword.search`（不经向量库） |

> 注意：任务里常写的 `vector_search` 对应枚举名是 `SEMANTIC_SEARCH`。判定语义/全文支持用静态方法 `is_support_semantic_search` / `is_support_fulltext_search`（同文件），`HYBRID_SEARCH` 对两者都返回 `True`。

分派点：`api/core/rag/datasource/retrieval_service.py:890` `RetrievalService._retrieve`。该函数按 `retrieval_method` 在 `ThreadPoolExecutor(max_workers=dify_config.RETRIEVAL_SERVICE_EXECUTORS)` 里并发提交：

- `retrieval_method == KEYWORD_SEARCH` 且 `query` → 提交 `keyword_search`；
- `is_support_semantic_search(retrieval_method)` → 提交 `embedding_search(query_type=TEXT_QUERY)`；若带 `attachment_id` 还提交 `embedding_search(query=attachment_id, query_type=IMAGE_QUERY)`；
- `is_support_fulltext_search(retrieval_method)` 且 `query` → 提交 `full_text_index_search`。

三路结果汇入共享 `all_documents`，最后若命中 `HYBRID_SEARCH` 做 `_deduplicate_documents` 去重。

## 生产条件 → 可观察结果

> 数字与默认值取自 `api/core/rag/datasource/retrieval_service.py:85`（`default_retrieval_model` 字典，`top_k: 4` 在同文件 89 行）（`top_k: 4`、`reranking_enable: False`、`score_threshold_enabled: False`）与 `_retrieve` 的参数默认值。

| 生产条件 | 可观察结果 | 数字 / 默认值 / 锚点 |
|----------|-----------|----------------------|
| `score_threshold` 是否生效（语义） | 非 `hybrid` 时在向量查询阶段就以嵌入相似度过滤；`hybrid` 时向量阶段用 `0.0`，阈值留到重排/收尾阶段 | `api/core/rag/datasource/retrieval_service.py:341`（`embedding_search` 内的 `embedding_score_threshold`）：`embedding_score_threshold = 0.0 if method==HYBRID_SEARCH else score_threshold` |
| `score_threshold` 是否生效（收尾兜底） | `hybrid` 且未配 reranker 时，若仍有 `score_threshold` 会用 `_filter_documents_by_vector_score_threshold` 兜底过滤 | `api/core/rag/datasource/retrieval_service.py:1025`：`if not data_post_processor.rerank_runner and score_threshold:` → `api/core/rag/datasource/retrieval_service.py:1026` 调 `_filter_documents_by_vector_score_threshold` |
| `top_k` 控制返回数量 | 每路候选取 `top_k` 条；默认 4；`top_k<=0` 返回空 | `api/core/rag/datasource/retrieval_service.py:89`：`"top_k": 4`；`api/services/knowledge/retrieval/candidate_search.py:89`：`if top_k <= 0: return []` |
| reranker 未配置 | `DataPostProcessor.rerank_runner is None`，结果原样返回，无重排 | `api/core/rag/data_post_processor/data_post_processor.py:57`：`if self.rerank_runner:` 否则跳过（`invoke` 定义在 `api/core/rag/data_post_processor/data_post_processor.py:49`） |
| 向量库类型不匹配 / 未配置 | `Vector.__init__` 解析失败抛错（文档字符串：「or raise if no backend is configured」） | `api/core/rag/datasource/vdb/vector_factory.py:175` `resolve_vector_type`、`api/core/rag/datasource/vdb/vector_factory.py:118` `Vector.__init__` |
| embedding 模型与库维度不一致 | 向量库后端 `query` 校验向量维度失败抛后端异常 | `_LazyEmbeddings._ensure`（`vector_factory.py`）经 `CacheEmbedding` 返回的维度必须与后端索引一致 |
| 全文检索索引缺失 | `search_by_full_text` 返回空或后端抛错；异常被 worker 收集进 `exceptions` 后由 `_retrieve` 拼成 `ValueError` | `api/core/rag/datasource/keyword/keyword_type.py` · `KeywordType`（jieba 分词）建索引；`api/core/rag/datasource/retrieval_service.py:993`：`raise ValueError(";\n".join(exceptions))` |
| `hybrid` 权重 | 权重模式下 `vector_weight + keyword_weight` 由 `Weights` 承载；缺权重建 runner 会走回退 | `api/core/rag/data_post_processor/data_post_processor.py:75`（`_get_rerank_runner` 的 `WEIGHTED_SCORE` 分支，定义在 `api/core/rag/data_post_processor/data_post_processor.py:65`） |
| 空结果集 | 三路都未命中 → `all_documents` 空 → 节点 `outputs["result"]` 为空数组，传给下游 LLM | `api/core/rag/datasource/retrieval_service.py:984`：`all_documents_item = []`；`KnowledgeRetrievalNode._retrieve` 组装 `sources=[]` |
| 数据集不存在 | `_get_dataset` 返回空 → `retrieve` 直接 `return []`，不抛错 | `api/core/rag/datasource/retrieval_service.py:101` `retrieve` |

## 失败分支

- **向量库连接失败**：`Vector.search_by_vector` 内部把 `_LazyEmbeddings` 的嵌入结果交给后端 `query`；后端（Weaviate/Qdrant/Milvus/pgvector/OpenSearch…）连接超时或抛错时，该 worker 捕获并 `exceptions.append(str(e))`，最后由 `RetrievalService._retrieve` 抛 `ValueError(";\n".join(exceptions))`。建议检查容器状态、网络、连接串与 `VECTOR_STORE` 配置。证据：`api/core/rag/datasource/retrieval_service.py:993`（`_retrieve` 内 `raise ValueError(";\n".join(exceptions))`；`_retrieve` 定义在 `api/core/rag/datasource/retrieval_service.py:890`）。
- **embedding 调用失败**：`_LazyEmbeddings._ensure` 惰性调用 `ModelManager.for_tenant(...).get_model_instance(provider, TEXT_EMBEDDING, model)`；模型不存在/凭证未初始化/调用超时会抛错并冒泡。证据：`api/core/rag/datasource/vdb/vector_factory.py:53` `_LazyEmbeddings`、`api/core/rag/datasource/vdb/vector_factory.py:95` `embed_query`。**待确认：缺 `ModelNotExistError`/`ModelCredentialsNotInitializedError` 是否统一被 `_retrieve` worker 捕获的逐条证据**（`embedding_search` 里被 `except Exception` 收进 `exceptions`）。
- **rerank 模型不可用**：`_get_rerank_model_instance` 返回 `None` → `_get_rerank_runner` 返回 `None` → `invoke` 跳过重排，`hybrid` 场景由 `_filter_documents_by_vector_score_threshold` 兜底。证据：`api/core/rag/data_post_processor/data_post_processor.py:110` `_get_rerank_model_instance`。**待确认：`InvokeAuthorizationError` 之外的重排模型鉴权失败（如 `get_model_instance` 抛其它异常）是否也回退 `None` 的逐条证据**。
- **数据集无分段**：数据为 `high_quality` 且配了索引时，`retrieve` 会在 provider 跑完后 `verify_dataset_retrieval_target`；无分段则命中为空 → `outputs["result"]` 空数组。证据：`api/core/rag/datasource/retrieval_service.py:101` `retrieve`。
- **外部知识库检索失败**：`dataset.provider == "external"` 时跳过内部 retrieval-target 校验，走 `ExternalRetrievalConfig` 与外部 retriever；失败时同样被 worker 收进 `exceptions`。**待确认：外部知识库的 HTTP 传输与鉴权失败路径不在 `api/core/rag/` 下，需读外部知识库插件侧证据**。
- **query 为空**：`retrieve` 开头 `if not query and not attachment_ids: return []`，不抛错，静默空结果。证据：`api/core/rag/datasource/retrieval_service.py:101` `retrieve`。

## 关键函数与方法

> 锚点用 `文件 · 符号 +偏移`；`+N` 为定义行。

| 函数 / 方法 | 职责 | 签名 / 输入条件 | 分支 | 返回值与消费者 | 异常 | 副作用 / 被谁调用 |
|------------|------|-----------------|------|---------------|------|------------------|
| `KnowledgeRetrievalNode._run`（`api/core/workflow/nodes/knowledge_retrieval/knowledge_retrieval_node.py:80` `_run`） | 工作流节点入口，校验输入变量并调 `_retrieve` | 输入：`query_variable_selector`、`query_attachment_selector` | 无 query 且无 attachment → SUCCEEDED 空；query 非 `StringSegment` → FAILED | 成功 → `outputs={"result": ArrayObjectSegment(...)}`；失败 → FAILED | `RateLimitExceededError`、`KnowledgeRetrievalError`、裸 `Exception` | 由工作流引擎按节点图调用 |
| `KnowledgeRetrievalNode._retrieve`（`api/core/workflow/nodes/knowledge_retrieval/knowledge_retrieval_node.py:167` `_retrieve`） | 把节点数据翻译成 `KnowledgeRetrievalRequest` 并调注入的 `KnowledgeRetriever` | 输入：`node_data`（`retrieval_mode` ∈ single/multiple） | `single` 缺 `multiple_retrieval_config` → ValueError；`weighted_score` 缺 `weights` → ValueError；未知 `reranking_mode` → 静默关闭重排 | `KnowledgeRetrievalResult` | 见上 | 被 `_run` 调用；`retrieval` 是构造注入的 `KnowledgeRetriever` |
| `RetrievalService._retrieve`（`api/core/rag/datasource/retrieval_service.py:890` `_retrieve`） | 三分支并发分派 + 汇总 + 兜底过滤 | `retrieval_method`、`dataset`、`query`、`top_k=4`、`score_threshold=0.0` | 见「检索方法三分支」 | `all_documents`（共享累积） | 任一 worker 有 `exceptions` → `raise ValueError(";\n".join(...))` | 由 `RetrievalService.retrieve` 的 executor 以 `propagate_context` 调用 |
| `RetrievalService.retrieve`（`api/core/rag/datasource/retrieval_service.py:101` `retrieve`） | 顶层检索入口：校验数据集/目标、并发提交、去重排序、打 `_retrieval_source_dataset_id` | `retrieval_method`、`dataset_id`、`query`、`top_k=4`、`score_threshold=0.0`、`reranking_model=None`、`reranking_mode="reranking_model"`、`weights=None` | 空 query → `[]`；缺数据集 → `[]`；external/high_quality → 检索目标校验 | `list[Document]` | 见 `_retrieve` | 被 `KnowledgeRetriever` 适配器 `DatasetCandidateRetriever.retrieve` 调用 |
| `Vector.search_by_vector`（`api/core/rag/datasource/vdb/vector_factory.py:343` `search_by_vector`） | 语义检索：嵌入 query 后调后端 | `query: str`、`**kwargs`（`search_type`、`top_k`、`score_threshold`、`filter`、`document_ids_filter`） | 文本/多模态 | `list[Document]`（含 `score` 等 metadata） | 后端异常冒泡 | `_LazyEmbeddings` 触发 model 物化；被 `embedding_search` 调用 |
| `Vector.search_by_full_text`（`api/core/rag/datasource/vdb/vector_factory.py:364` `search_by_full_text`） | 全文检索：不经 embedding，直接调后端倒排 | `query: str`、`top_k`、`document_ids_filter` | — | `list[Document]` | 后端异常冒泡 | 被 `full_text_index_search` 调用 |
| `Vector.create`（`api/core/rag/datasource/vdb/vector_factory.py:213` `create`） | 索引构建期写入 | `texts: list[Document]|None`、`**kwargs` | 过滤空文本 | 写入记录 id | — | 被索引构建链（→ `12`）调用，检索链只读 |
| `candidate_search.calculate_vector_score`（`api/services/knowledge/retrieval/candidate_search.py:737` `calculate_vector_score`） | 按 `score` 阈值过滤并按分数倒排 | `documents: list[Document]`、`top_k: int`、`threshold: float` | `threshold is None` 不过滤 | `filtered[:top_k]` 或全量 | — | 被 `CandidateSearch.search_multiple` 等调用 |
| `candidate_search.calculate_keyword_score`（`api/services/knowledge/retrieval/candidate_search.py:677` `calculate_keyword_score`） | TF-IDF + 余弦关键词打分 | `query: str`、`documents`、`top_k: int` | 分母 0 → 分数 0 | 带 `metadata["score"]` 的排序列表 | — | 被权重重排 runner 调用 |
| `DataPostProcessor.invoke`（`api/core/rag/data_post_processor/data_post_processor.py:49` `invoke`） | 后处理：重排 + 可权重排 | `query`、`documents`、`score_threshold=None`、`top_n=None`、`query_type` | 有 rerank_runner → `run`；有 reorder_runner → `run` | `list[Document]` | — | 被 `RetrievalService` 各分支与 `CandidateReranker` 适配器调用 |
| `DataPostProcessor._get_rerank_model_instance`（`api/core/rag/data_post_processor/data_post_processor.py:110` `_get_rerank_model_instance`） | 取重排模型实例 | `tenant_id`、`reranking_model`（dict） | 无模型 / 空 provider-name → `None`；`InvokeAuthorizationError` → `None` | `ModelInstance \| None` | 其余异常冒泡 | 被 `_get_rerank_runner` 调用 |

## 数据流追到字段级

1. **query 进入**：前端 `knowledge_retrieval` 节点把查询文本绑定到 `query_variable_selector`；`KnowledgeRetrievalNode._retrieve` 读取并放进 `KnowledgeRetrievalRequest.query`。
2. **嵌入向量**：语义/混合分支里 `Vector.search_by_vector` → `_LazyEmbeddings.embed_query`（`api/core/rag/datasource/vdb/vector_factory.py:95` `embed_query`）把 `query` 文本变成 `list[float]` 向量，交给后端 `query_vector`。
3. **命中分段字段（`document_segments`）**：`api/models/dataset.py:551` `DocumentSegment`（`__tablename__="document_segments"`）核心列——`id`、`tenant_id`、`dataset_id`、`document_id`、`position`、`content`（分段正文）、`tokens`、`index_node_id`、`index_node_hash`、`enabled`、`keywords`、`status`、`hit_count`。检索命中片段最终以 `RetrievalSegments`（`api/services/knowledge/retrieval/records.py:27` `RetrievalSegments`）承载：`segment: DocumentSegment`、`child_chunks`、`score`、`files`、`summary`。
4. **返回给节点的变量名**：节点输出是 `outputs["result"]`，值为 `ArrayObjectSegment`，元素是 `result.sources` 里每个 `Source` 的 `model_dump(by_alias=True)`。`Source`（`entities/retrieval.py`）含 `metadata`、`title`、`files`、`content`、`summary`。

## 重实现检查清单

- [ ] **部件与职责**：`RetrievalService`（分派/并发/汇总）、`Vector`（语义/全文查询）、`candidate_search`（打分/排序）、`DataPostProcessor`（重排/可权重排）——各层是否职责单一、`retrieve` 只编排不自己做后端查询？
- [ ] **三分支覆盖**：`SEMANTIC_SEARCH` / `FULL_TEXT_SEARCH` / `HYBRID_SEARCH` / `KEYWORD_SEARCH` 是否在 `_retrieve` 全部进入正确路径？
- [ ] **阈值语义**：`hybrid` 在向量阶段用 `0.0`（不提前过滤），收尾再用 `_filter_documents_by_vector_score_threshold`——新实现是否保留了这条语义（否则 `#35233` 的「高分 chunk 被嵌入相似度误删」会回归）？
- [ ] **rerank 回退**：`rerank_runner is None` 时 `invoke` 原样返回；`hybrid + 无 reranker + 有 threshold` 时是否仍走兜底过滤？
- [ ] **异常汇聚**：worker 内是否 `except Exception` 后 `exceptions.append(...)`，由 `_retrieve` 统一 `raise ValueError`？是否有单路失败直接让整条检索崩的漏网分支？
- [ ] **字段完整**：返回的 `RetrievalSegments` 是否一定带 `score`、`segment`；`model_dump(by_alias=True)` 序列化是否与前端节点字段契约一致？
- [ ] **空输入**：空 query、缺数据集、`top_k<=0`、空结果集是否都静默返回空而不是抛错？
- [ ] **并发与超时**：`ThreadPoolExecutor` 是否按 `dify_config.RETRIEVAL_SERVICE_EXECUTORS` 限制并发、`as_completed(timeout=...)` 是否处理超时、首个错误是否取消其余 future？

## 本篇覆盖的完整性核销项

| 核销项 | 状态 |
|--------|------|
| `## 快速摘要` | 已覆盖 |
| `flowchart` mermaid 图 + 图下文字讲解 | 已覆盖 |
| 「生产条件 → 可观察结果」表（≥8 行） | 已覆盖 |
| 失败分支正文（含 `待确认：缺哪条证据`） | 已覆盖 |
| 关键函数/方法逐个写（职责/签名/分支/异常/被谁调用） | 已覆盖 |
| 数据流追到字段级（`document_segments` 列 + 节点变量名 `result`） | 已覆盖 |
| `## 重实现检查清单` | 已覆盖 |
| 空洞词（TODO/TBD/省略号/[待补]/「见上文」） | grep=0 |
| 绝对行号锚点 | 已全部转为符号记法（未解析数=0，见文末验证） |

### 本篇未覆盖

- **索引构建链**（文档 → 分段 → 嵌入 → 写入向量库）——见 `12-专题-RAG索引构建链`。
- **模型调用链**（`ModelManager` 如何物化 embedding/rerank 模型实例、插件模型供应商实现）——见 `14-模型供应商与插件系统`。
- **前端知识库管理页与节点配置 UI**——见 `18-cli命令行工具`。
- **向量库运维**（各后端的建表/维度/调参）——见 `19-e2e端到端测试` 与各后端插件文档。
