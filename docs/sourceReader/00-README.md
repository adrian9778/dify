# Dify 源码阅读文档库（source-doc 形态 A 四层文档库）

> **基准**：`main` `84137541`（即 `adrian@d0f3437706adac9e8e7906e8005a8818b7ba94cc`）。
> **目录**：`docs/sourceReader/`。
> **方法论**：source-doc 形态 A 四层文档库（L1 导读 → L2 全路径/主链路 → L3 核心模块 → L4 横切篇），共 25 篇、4508 行。
> **校验**：`verify_docs.py` 锚点/覆盖/交叉引用、`verify_mermaid.py` 语法/渲染、`gate_check.py` 12 条禁止模式、`check_openspec_coverage.py` OpenSpec 覆盖。

---

## 0. 快速入口（四档读法，见 [01-阅读指南与文档地图.md](01-阅读指南与文档地图.md)）

| 档位 | 适用场景 | 推荐篇章 | 预估时间 |
|------|----------|----------|----------|
| **30 秒** | 只需定位关键文件/符号 | [00-术语表与源码查找手册.md](00-术语表与源码查找手册.md)（第 4-5 节） | 30 秒 |
| **15 分钟** | 新人快速建立全局心智模型 | [01-阅读指南与文档地图.md](01-阅读指南与文档地图.md) → [02-简单框架-系统骨架.md](02-简单框架-系统骨架.md) → [04-启动与退出全流程.md](04-启动与退出全流程.md) | 15 分钟 |
| **1 小时** | 需深入某子系统（RAG/工作流/Agent/模型/工具） | [05-详细逐步说明-主链路拆解.md](05-详细逐步说明-主链路拆解.md) + 对应 L3 篇章 | 1 小时 |
| **持续** | 日常开发/排障/Code Review | [03-简单例子-全路径走读.md](03-简单例子-全路径走读.md) + L3 篇章 + grep 模板 | 按需 |

---

## 1. 文档地图（按层级）

### L1 导读层（2 篇）
| 编号 | 文件 | 行数 | 核心内容 |
|------|------|------|----------|
| 01 | [阅读指南与文档地图.md](01-阅读指南与文档地图.md) | 114 | 四档读法、文档库结构、命名规范、维护流程 |
| 02 | [简单框架-系统骨架.md](02-简单框架-系统骨架.md) | 166 | 7 个可运行单元、目录拓扑、数据流总览、技术栈清单 |

### L2 全路径/主链路层（3 篇）
| 编号 | 文件 | 行数 | 核心内容 |
|------|------|------|----------|
| 03 | [简单例子-全路径走读.md](03-简单例子-全路径走读.md) | 403 | 登录 17 跳、工作流执行 12 跳、SSE 事件流、交叉引用表 |
| 04 | [启动与退出全流程.md](04-启动与退出全流程.md) | 160 | `app_factory.py:33 create_app` 14 步、Gunicorn/信号处理、健康检查 |
| 05 | [详细逐步说明-主链路拆解.md](05-详细逐步说明-主链路拆解.md) | 273 | `AppGenerateService`→`AppGenerator` 7 具体+2 基类、`Runner` 5 实现、`TaskPipeline` 2 种 |

### L3 核心模块层（11 篇）
| 编号 | 文件 | 行数 | 核心符号/锚点 |
|------|------|------|---------------|
| 06 | [核心模块与类关系.md](06-核心模块与类关系.md) | 228 | `AppGenerator` 全表、`Runner` 全表、`TaskPipeline` 全表、调用链图 |
| 06R | [详细逐步说明-RAG检索链.md](06-详细逐步说明-RAG检索链.md) | 100 | `DataPostProcessor.invoke:49`→`Vector.query:117`→`rerank:100`、混合检索流程 |
| 07 | [API与接口设计.md](07-API与接口设计.md) | 225 | 53 Blueprint 分组、oRPC 客户端、错误码体系、版本探测 |
| 08 | [配置与数据流.md](08-配置与数据流.md) | 186 | `configs.dify_config`、SSRF Proxy、存储抽象、迁移策略 |
| 09 | [前端Web结构.md](09-前端Web结构.md) | 235 | `packages/dify-ui` 94 exports、路由/状态/API 客户端、工作流画布 |
| 10 | [dify-agent独立Agent后端.md](10-dify-agent独立Agent后端.md) | 142 | `AppRuntimeRequestBuilder`→4 种 `RuntimeBackend`→`ShellctlLease`→`shellctl` |
| 11 | [dify-agent-runtime执行运行时.md](11-dify-agent-runtime执行运行时.md) | 165 | `ShellctlServer`→WS/H2 隧道→5 可执行分发、Landlock 沙箱、命令对应表 |
| 12 | [专题-RAG索引构建链.md](12-专题-RAG索引构建链.md) | 125 | `RagPipelineTaskProxy:45`→`DocumentIndexingTask._document_indexing:65`→分段/嵌入/入库 |
| 13 | [RAG与知识库.md](13-RAG与知识库.md) | 109 | `Dataset` CRUD、`DocumentIndexSetting`、创建流 mermaid、知识库检索工具 |
| 14 | [模型供应商与插件系统.md](14-模型供应商与插件系统.md) | 104 | `ModelManager(106callers)`→`PluginModelClient`→Plugin Daemon、4+5+2 类模型 |
| 15 | [工具与MCP扩展.md](15-工具与MCP扩展.md) | 209 | `ToolManager(113callers)` 5 类 Tool 子类、`ProviderController` 族、MCP 两步短事务（`api/controllers/console/workspace/tool_providers.py:1599`）、WorkflowTool/ToolNode、错误分级熔断 |
| 16 | [认证账户与权限.md](16-认证账户与权限.md) | 117 | 装饰器链 7 层 mermaid、`login_required` 32 callers、OAuth/RBAC/外部知识库边界 |
| 17 | [Celery任务调度与事件.md](17-Celery任务调度与事件.md) | 165 | 5 队列、`IMInboxTask` 幂等重试、`DocumentIndexingTask` 租户隔离、Beat 周期 |

### L4 横切/部署/工具层（6 篇）
| 编号 | 文件 | 行数 | 核心内容 |
|------|------|------|----------|
| 18 | [cli命令行工具.md](18-cli命令行工具.md) | 142 | 10 叶子命令、`Command` 抽象类、Device Auth 登录流、插件机制 |
| 19 | [e2e端到端测试.md](19-e2e端到端测试.md) | 142 | Cucumber+Playwright、oRPC 校验、Seed/Cleanup、7 子命令编排 |
| 20 | [packages共享前端包.md](20-packages共享前端包.md) | 142 | `dify-ui` 原语、contracts oRPC、dev-proxy、测试策略 |
| 21 | [部署docker与compose栈.md](21-部署docker与compose栈.md) | 142 | 生成式 Compose、16 向量库矩阵、双网卡隔离、SSRF-Nginx、KnowledgeFS |
| 22 | [OpenSpec-sdks-connectors与守卫脚本.md](22-OpenSpec-sdks-connectors与守卫脚本.md) | 142 | OpenSpec 校验流程、`check_openspec_coverage.py`、`ast_grep_guard.py` 12 禁止模式 |
| 00G | [术语表与源码查找手册.md](00-术语表与源码查找手册.md) | 完整 | 243 词术语表、全库模块索引、grep 模板、文件快速定位、学习路径 |

---

## 2. 学习路径（按角色）

| 角色 | 推荐顺序 | 关键篇章 |
|------|----------|----------|
| **新入职后端** | 01→02→04→05→06→13→14→15→16→17→07→08 | 核心：AppGenerator、Dataset、ModelManager、ToolManager、Celery |
| **新入职前端** | 01→02→09→03→05→18→19 | 核心：路由/状态/API 客户端、工作流画布、dify-ui 原语 |
| **运维/部署** | 01→02→21→04→08 | 核心：生成式 Compose、双网卡隔离、SSRF-Nginx、健康检查 |
| **安全审计** | 01→16→17→21（SSRF/网络隔离）→22（Guard 护栏） | 核心：装饰器链、租户隔离队列、12 禁止模式 |
| **Agent 开发** | 01→02→10→11→05（AgentAppRunner）→15（工具调用） | 核心：RuntimeBackend、Shellctl、ToolEngine、MCP |
| **全栈快速上手** | 01→02→03（登录+工作流两条全路径）→04 | 30 分钟建立端到端心智模型 |

---

## 3. 关键符号速查（高频入口）

| 符号 | 文件 | 行 | 篇章 |
|------|------|-----|------|
| `create_app` | `api/app_factory.py` | 33 | 04 |
| `AppGenerateService.generate` | `api/services/app_generate_service.py` | 429 | 05 |
| `AppGenerator` (7 具体 + 2 基类) | `api/core/app/` | - | 05, 06 |
| `WorkflowExecuteTask` | `api/tasks/workflow_execute_task.py` | 611 | 05, 17 |
| `Dataset` (TypeBase, 779 callers) | `api/models/dataset.py` | 150 | 13 |
| `ModelManager.get_model_instance` | `api/core/model_runtime/model_manager.py` | - | 14 |
| `ToolManager.invoke` | `api/core/tools/tool_manager.py` | 126 | 15 |
| `login_required` (32 callers) | `api/libs/login.py` | 170 | 16 |
| `IMInboxTask` (queue=human_input_delivery) | `api/tasks/im_inbox_task.py` | - | 17 |
| `AppRuntimeRequestBuilder` | `dify-agent/src/dify_agent/` | - | 10 |
| `ShellctlServer` | `dify-agent-runtime/cmd/shellctl-server/main.go` | - | 11 |

---

## 4. 校验与维护

### 4.1 自动化校验脚本
```bash
# 文档锚点/覆盖/交叉引用校验
python scripts/verify_docs.py --root docs/sourceReader/

# Mermaid 语法/渲染校验
python scripts/verify_mermaid.py --root docs/sourceReader/

# Gate Check：12 条禁止模式（BaseModel 以外新建、硬编码 secret、未校验输入等）
python scripts/gate_check.py --changed-files $(git diff --name-only HEAD~1)

# OpenSpec 覆盖校验
python scripts/check_openspec_coverage.py --report

# AST-Grep 基线护栏（PR 变更增量扫描）
python scripts/ast_grep_guard.py --base HEAD~1 --head HEAD
```

### 4.2 维护流程
1. **代码变更** → 运行 `gate_check.py` / `ast_grep_guard.py` 阻断违规
2. **文档同步** → 更新对应篇章 → 更新 `00-术语表与源码查找手册.md` 交叉引用 → 跑 `verify_docs.py` + `verify_mermaid.py`
3. **OpenSpec 变更** → 更新 `openspec/specs/` → 跑 `check_openspec_coverage.py` → 同步 `22-OpenSpec-sdks-connectors与守卫脚本.md`
4. **版本基准推进** → 更新 `00-README.md` 顶部基准 SHA → 重新生成统计数据

---

## 5. 常用 Grep 模板（见 00-术语表与源码查找手册.md 第 4 节）

```bash
# 找类/函数定义
grep -r "class ClassName" api/ --include="*.py"
grep -r "function functionName" web/ --include="*.ts" --include="*.tsx"

# 找调用链
grep -r "ClassName(" api/ --include="*.py" | grep -v "class ClassName"
grep -r "\.methodName(" api/ --include="*.py"

# 找装饰器/任务
grep -r "@shared_task" api/ --include="*.py"
grep -r "@property" api/models/ --include="*.py"

# 找测试
grep -r "test_" api/tests/ --include="*.py" | grep "ClassName"
```

---

## 6. 版本记录

| 版本 | 基准 SHA | 日期 | 变更 |
|------|----------|------|------|
| v1.0 | `84137541` | 2026-12-23 | 首次生成完整 24 篇文档库 |
| v1.1 | `84137541` | 2026-12-23 | 补写 `15-工具与MCP扩展.md`（v1.0 交付时该篇仅有素材、未落盘，摘要漂移被误报已完成）；L3 计数 11→12、总数 24→25；全库实测 4508 行 |

---

> **下一步**：运行 `UVERIFY` 全量校验（`verify_docs.py` + `verify_mermaid.py` + `gate_check.py` + `check_openspec_coverage.py` + `ast_grep_guard.py`），通过后执行 `UCLOSE` 清理 `.progress/` 与临时文件。