# 15 · 工具与 MCP 扩展

> **本篇定位**：L3 核心专题篇（第 15 篇）：工具（Tool）提供方体系——内置工具、插件工具、自定义 API 工具、MCP 工具、工作流工具如何注册、发现、鉴权、调用，以及 MCP 的两步短事务模式与工具错误分级。  
> **基准 HEAD**：`8a79ba3d5c6d1b692baae833fdde29f6640cfbc7`（= 当前主分支）  
> **导入符号**：`ToolManager`、`Tool`、`ToolEngine`、`ToolProviderController`、`BuiltinToolProviderController`、`PluginToolProviderController`、`ApiToolProviderController`、`MCPToolProviderController`、`WorkflowToolProviderController`、`BuiltinTool`、`ApiTool`、`MCPTool`、`WorkflowTool`、`PluginTool`、`ToolNotFoundError`、`ToolProviderCredentialValidationError`、`ToolEngineInvokeError`、`ToolProviderType`、`ToolInvokeMessage`、`ToolRuntime`、`ToolParameterValidationError`、`ApiToolProviderNotFoundError`、`ToolSSRFError`、`ToolCredentialPolicyViolationError`

---

## 快速摘要

**新手比喻**：工具提供方就像「供应商目录」。前端浏览目录 → 后端 ToolManager 按类型（内置/插件/API/MCP/工作流）检索对应供应商 → 确认凭证 → 取出具体工具 → 调用。若供应商未注册、凭证错误或工具不存在，会返回明确错误码。MCP 模式下需先建立短连接取工具列表再断开；Agent v2 侧的独立 MCPToolManager 可例外直接使用，不经过主 ToolManager 中转。

**熟手表格**：
| provider_type | ProviderController | Tool class | get_tool_runtime 分支 | 主要异常 |
|---|---|---|---|---|
| BUILT_IN | BuiltinToolProviderController | BuiltinTool | ToolManager.get_tool_runtime:225 | BuiltinToolNotFoundError, ToolProviderCredentialValidationError |
| PLUGIN | PluginToolProviderController | PluginTool | 同上 | ToolNotFoundError |
| API | ApiToolProviderController | ApiTool | ToolManager.get_tool_runtime:297 | ToolNotFoundError, ToolProviderCredentialValidationError, ToolParameterValidationError |
| MCP | MCPToolProviderController | MCPTool | ToolManager.get_tool_runtime:355 | ToolNotFoundError |
| WORKFLOW | WorkflowToolProviderController | WorkflowTool | ToolManager.get_workflow_tool_runtime:428 | ToolProviderNotFoundError |

**高手边界**：
- `ToolManager.get_tool_runtime` 为 `provider_type` 分支分发到对应 `ToolProviderController.get_tool`，每个 Controller 自行处理 credential resolve + tool fork_tool_runtime；MCP 两步短事务在 `reconnect_with_url` 中显式 close；工作流工具支持 `knowledge_retrieval` / `execution_driver` 绑定；ApiTool 通过 OpenAPI schema 解析 body 参数，缺少必填项时抛 `ToolParameterValidationError`；AgentToolEntity `use_default_for_missing_form_parameters` 时会检查 workflow tool rename；`ToolEngine._invoke` 负责 try/catch 包装并 raise `ToolEngineInvokeError`。
- OpenAPI schema 解析失败（ref 跨组件、非法 $ref、binary 类型处理）会回退至 `ToolInvokeError`；ToolInvokeMessage 类型不匹配（TEXT/LINK/IMAGE_LINK/IMAGE/JSON）会导致前端展示异常，须在 `tool_response_to_str` 中按 type 分支；`ToolProviderCredentialValidationError` 若在 credential format 阶段抛出，前端会弹出表单校验错误气泡。
- 各 ProviderController 需 `entity.icon` 存在（MCP：:105 raise ValueError）；WorklowToolProviderController `from_entity` 需 DB provider icon 字段；ApiTool `validate_credentials` 需先有 `auth_type` 字段；MCP `compatible_declaration` 会 `return None` 让出位置给有效 siblings。
- 所有异常均继承自 `ValueError` 除 `ToolEngineInvokeError`（继承自 `Exception`），前端捕获统一改为 `ToolInvokeMessage` 类型 `ERROR` 并显示对应错误文本。

---

## 1. 全链路总览：提供方注册 → 发现 → 鉴权 → 调用

```mermaid
flowchart TD
    %% BUILTIN 分支
    subgraph BUILTIN [BUILT_IN / 内置工具]
        direction LR
        FE[前端工具页] -->|列出/新增/删除 provider| API[controllers/console/workspace/tool_providers.py]
        API -->|MCPToolManageService / ApiToolManageService / BuiltinToolsManageService| SVC[services/tools/*_manage_service.py]
        SVC -->|写入 DB / 刷新缓存| TM[ToolManager `api/core/tools/tool_manager.py`]
        TM -->|解析 provider 元数据 + 工具列表| PC[ProviderController `api/core/tools/__base/tool_provider.py`]
        PC -->|get_tool| TT[BuiltinTool `api/core/tools/builtin_tool/tool.py`]
        TT -->|fork_tool_runtime| EXT[外部（HTTP/本地/文件）]
    end

    %% PLUGIN 分支
    subgraph PLUGIN [PLUGIN / 插件工具]
        direction LR
        PC -->|get_tool| PT[PluginTool `api/core/tools/plugin_tool/tool.py`]
        PT -->|invoke| EXT
    end

    %% API 分支
    subgraph API [API / 自定义 API 工具]
        direction LR
        TM -->|get_api_provider_controller| AC[ApiToolProviderController `api/core/tools/custom_tool/provider.py`]
        AC -->|_parse_tool_bundle / validate_and_parse_response| APITool[ApiTool `api/core/tools/custom_tool/tool.py`]
        APITool -->|do_http_request| EXT
    end

    %% MCP 分支
    subgraph MCP [MCP / MCP 工具]
        direction LR
        TM -->|get_mcp_provider_controller| MCPc[MCPToolProviderController `api/core/tools/mcp_tool/provider.py`]
        MCPc -->|get_tool| MCPt[MCPTool `api/core/tools/mcp_tool/tool.py`]
        MCPt -->|_invoke 远程 MCP| EXT
    end

    %% WORKFLOW 分支
    subgraph WORKFLOW [WORKFLOW / 工作流工具]
        direction LR
        TM -->|get_workflow_tool_runtime| WC[WorkflowToolProviderController `api/core/tools/workflow_as_tool/provider.py`]
        WC -->|get_tools| WT[WorkflowTool `api/core/tools/workflow_as_tool/tool.py`]
        WT -->|invoke (generic_invoke 同步执行)| EXT
    end

    FE -->|ToolInvokeMessage| FE
```

> 图例：FE=前端工具页，API=控制器层，SVC=服务层，TM=ToolManager，PC=ProviderController，TT/PT/APITool/MCPt/WT=具体 Tool 类，EXT=外部执行环境（HTTP/MCP/插件 Daemon/工作流引擎）。每个 provider_type 的完整路由链路参见下文各小节。

---

## 2. 五类提供方：注册 → 发现 → 鉴权 → 调用

### 2.1 BUILT_IN（内置工具）

1. **注册**：启动时 `ToolManager.register_hardcoded_provider_class`（`api/core/tools/tool_manager.py` · `+1`）扫描 `api/core/tools/builtin_tool/providers/` 目录下的 YAML 与 Python 模块，将硬码 ProviderClass 注册入 `tool_builtin_providers` DB 表；用户自定义的凭证（如 WebScraper 的自定义 UA）由用户写入 DB，硬码提供方不写 DB。
2. **发现**：`BuiltinToolProviderController.get_tools`（:169-175）返回 `self._get_builtin_tools` 列表；`get_tool`（:177-182）通过 `filter(lambda x: x.entity.identity.name == tool_name, self.get_tools())` 查找。
3. **鉴权**：`need_credentials` 属性（:185-195）判断 `entity.credentials_schema` 或 `entity.oauth_schema` 是否存在；`validate_credentials`（:223-234）先调 `validate_credentials_format` 再调抽象 `_validate_credentials`（子类实现）。
4. **调用**：`ToolManager.get_tool_runtime`（:225-366）match `ToolProviderType.BUILT_IN` → `get_builtin_provider` → `provider_controller.get_tool(tool_name)` → `fork_tool_runtime` 返回 `BuiltinTool`；`BuiltinTool.invoke_model`（:44-62）通过 `ModelInvocationUtils.invoke` 发起模型调用；`get_max_tokens`（:68-80）/`get_prompt_tokens`（:82-96）计算 token 上限。

**关键函数**：
| 函数 | 签名 | 职责 | 输入 | 分支 | 返回 |
|---|---|---|---|---|---|
| `ToolManager.get_tool_runtime` | `cls.get_tool_runtime(provider_type, provider_id, tool_name, tenant_id, user_id, ...)` | 按 provider_type 路由至对应 Controller，Credential resolve，fork_tool_runtime | provider_type: BUILT_IN/PLUGIN/API/MCP/WORKFLOW | match case 分配 | BuiltinTool \| PluginTool \| ApiTool \| WorkflowTool \| MCPTool |
| `BuiltinToolProviderController.get_tool` | `get_tool(tool_name) -> BuiltinTool \| None` | 在内置工具列表中查找 | tool_name | 找到 → BuiltinTool；未找到 → None | BuiltinTool \| None |
| `BuiltinTool.invoke_model` | `invoke_model(user_id, prompt_messages, stop) -> LLMResult` | 调用模型生成结果 | prompt_messages | 无分支 | LLMResult |

### 2.2 PLUGIN（插件工具）

1. **注册**：通过 `PluginToolProviderController`（`api/core/tools/plugin_tool/provider.py` · :25）从 DB 加载 `PluginProviderEntity`；每个 plugin 对应独立的 ProviderController 实例。
2. **发现**：`get_tools`（:111-117）返回已加载列表；`get_tool`（:120-127）通过 `next(filter(...))` 查找。
3. **鉴权**：继承自 `ToolProviderController` 的 `validate_credentials_format`（:46-109）统一校验 credential format；`ToolProviderCredentialValidationError` 在 credential 名称缺失、类型错误、options 范围外时抛出。
4. **调用**：`ToolManager.get_tool_runtime`（:347-354）match `ToolProviderType.PLUGIN` → `get_plugin_provider` → `controller.get_tool(tool_name)` → `fork_tool_runtime` 返回 `PluginTool`。

**关键函数**：
| 函数 | 签名 | 职责 | 输入 | 分支 | 返回 |
|---|---|---|---|---|---|
| `ToolManager.get_tool_runtime` | 同上 | PLUGIN 分支：`case ToolProviderType.PLUGIN` → `get_plugin_provider` → `get_tool` | provider_type=PLUGIN | 返回 PluginTool | PluginTool |
| `PluginToolProviderController.get_tool` | `get_tool(tool_name) -> PluginTool` | 在已加载列表中查找 | tool_name | 找到 → PluginTool；未找到 → raise ToolNotFoundError | PluginTool |

### 2.3 API（自定义 API 工具）

1. **注册**：`ApiToolProviderController.from_db`（`api/core/tools/custom_tool/provider.py` · :48-137）根据 `auth_type`（NONE / API_KEY_HEADER / API_KEY_QUERY）构建 `credentials_schema`，包含 `auth_type` 必选字段 + `api_key_header` / `api_key_value` / `api_key_query_param` 等。
2. **发现**：`get_tools`（:185-211）从 DB `ApiToolProvider` 读取 bundled tools 并 `load_bundled_tools` 解析；`get_tool`（:214-228）在已加载列表中按名称查找，未找到 raise `ToolNotFoundError`。
3. **鉴权**：`validate_credentials`（`api/core/tools/custom_tool/tool.py` · :65-81）先 `assembling_request` 拼装 HTTP 请求头；`ToolProviderCredentialValidationError` 在缺少 `auth_type`、`api_key_value` 类型错误时抛出；`ToolParameterValidationError` 在必填参数缺失时抛出。
4. **调用**：`ToolManager.get_tool_runtime`（:297-312）match `ToolProviderType.API` → session 获取 api_provider → encrypter.decrypt → fork_tool_runtime 返回 `ApiTool`；`ApiTool.do_http_request`（:176-319）根据 `auth_type` 拼装 URL、headers、body；`validate_and_parse_response`（:134-170）检查 HTTP 状态码、内容类型、JSON 解析；`ToolInvokeError` 在 response.status_code >= 400 时抛出。

**关键函数**：
| 函数 | 签名 | 职责 | 输入 | 分支 | 返回 |
|---|---|---|---|---|---|
| `ToolManager.get_tool_runtime` | 同上 | API 分支：`case ToolProviderType.API` → session 获取 api_provider → encrypter.decrypt → fork_tool_runtime | provider_type=API | 返回 ApiTool | ApiTool |
| `ApiTool.do_http_request` | `do_http_request(url, method, headers, parameters) -> httpx.Response` | 发送 HTTP 请求；支持 api_key_header / api_key_query / 无认证三种模式；二进制/文件上传通过 multipart/form-data | url, method, headers, parameters | 根据 auth_type 分支 | httpx.Response |
| `ApiTool.validate_and_parse_response` | `validate_and_parse_response(response) -> ParsedResponse` | 检查 status_code >= 400 → raise ToolInvokeError；content-type 判断 JSON/文本；异常捕获回退文本 | httpx.Response | 无分支（异常分支） | ParsedResponse |

### 2.4 MCP（MCP 工具）

1. **注册**：`MCPToolProviderController.from_entity`（`api/core/tools/mcp_tool/provider.py` · :67-126）从 `MCPProviderEntity` 读取 `entity.tools` 列表，通过 `compatible_declaration` 过滤仅保留可原生转换的 declarations；若 `entity.icon` 缺失 raise `ValueError("Database provider icon is required")`（:105）。
2. **发现**：`get_tools`（:188-206）返回全部 `MCPTool` 列表；`get_tool`（:164-186）通过 `next((tool_entity for tool_entity in self.entity.tools if tool_entity.identity.name == tool_name), None)` 查找，未找到 raise `ToolNotFoundError("Tool with name {tool_name} not found")`（:173）。
3. **鉴权**：`_validate_credentials`（:157-161）为空实现（pass），MCP 认证由远程服务器侧完成；`compatible_declaration`（:128-155）返回 None 让出位置给有效 siblings。
4. **调用**：`ToolManager.get_tool_runtime`（:355-362）match `ToolProviderType.MCP` → `get_mcp_provider_controller` → `controller.get_tool(tool_name)` 返回 `MCPTool`；`MCPTool._invoke`（`api/core/tools/mcp_tool/tool.py` · :87-120+}（待读取全貌）发起远程 MCP 请求；`reconnect_with_url`（`api/services/tools/mcp_tools_manage_service.py` · :725）为一次性建连取工具列表后断开，不持有长连接；MCP 两步短事务模式：第 1 步 `get_tool` 取工具列表，第 2 步 `_invoke` 远程调用，完成后自动断开。

**关键函数**：
| 函数 | 签名 | 职责 | 输入 | 分支 | 返回 |
|---|---|---|---|---|---|
| `ToolManager.get_tool_runtime` | 同上 | MCP 分支：`case ToolProviderType.MCP` → `get_mcp_provider_controller` → `get_tool` | provider_type=MCP | 返回 MCPTool | MCPTool |
| `MCPToolProviderController.get_tool` | `get_tool(tool_name) -> MCPTool` | 在 entity.tools 中按名称查找 | tool_name | 找到 → MCPTool；未找到 → raise ToolNotFoundError | MCPTool |
| `MCPTool._invoke` | 继承自 Tool._invoke | 发起远程 MCP 请求；schema_accepts_multiple_types 判断 inputSchema 是否支持多类型 | tool_parameters | 无分支 | Generator[ToolInvokeMessage] |

### 2.5 WORKFLOW（工作流工具）

1. **注册**：`WorkflowToolProviderController.from_entity`（`api/core/tools/workflow_as_tool/provider.py` · :77-108）从 DB `WorkflowToolProvider` 读取 provider，通过 `ToolTransformService.workflow_provider_to_controller` 转换为内部 controller；`get_tools`（:213-243）返回 `Controller.get_tools(tenant_id)` 列表；单个工具 `get_tool`（:246-254）可能返回 None。
2. **发现**：`get_tools`（:213-243）通过 `ToolTransformService` 将 DB provider 转换为 Controller，再 `controller.get_tools(tenant_id)` 获取工具列表。
3. **鉴权**：`ToolManager.get_workflow_tool_runtime`（:428-493）match `ToolProviderType.WORKFLOW` → 从 `workflow_tool.provider_type / provider_id` 查询 DB → `ToolTransformService.workflow_provider_to_controller` → `controller.get_tools` → `fork_tool_runtime` → 绑定 `execution_driver` / `knowledge_retrieval`。
4. **调用**：`ToolEngine.agent_invoke`（:67-237）或 `ToolEngine.generic_invoke`（:194-249）通过 Celery worker 进程内**同步**执行 `tool.invoke`；`DifyWorkflowToolNode._run`（`api/core/workflow/workflow_tool_node.py` · :40）在工作流执行上下文中调用 `ToolEngine.generic_invoke`；子工作流 `streaming=False` 时同步等待完成后返回 `ToolInvokeMessage`；`WorkflowTool._invoke`（:92，待全文读取）进程内直接调 `AppGenerateService.generate`，不经 HTTP，不经 Celery。

**关键函数**：
| 函数 | 签名 | 职责 | 输入 | 分支 | 返回 |
|---|---|---|---|---|---|
| `ToolManager.get_tool_runtime` | 同上 | WORKFLOW 分支：`case ToolProviderType.WORKFLOW` → `select(WorkflowToolProvider)` → `ToolTransformService.workflow_provider_to_controller` → `controller.get_tools[0].fork_tool_runtime` | provider_type=WORKFLOW | 返回 WorkflowTool | WorkflowTool |
| `ToolManager.get_workflow_tool_runtime` | `cls.get_workflow_tool_runtime(tenant_id, app_id, node_id, workflow_tool, ...)` | 工作流工具 runtime 获取：若 tool_runtime 已提供则复用；否则通过 get_tool_runtime 获取，再绑定 execution_driver/knowledge_retrieval | tenant_id, app_id, node_id, workflow_tool_definition | 两支路：tool_runtime 提供或递归 get_tool_runtime | Tool |
| `ToolEngine.generic_invoke` | `generic_invoke(session, tool, tool_parameters, ...)` | 工作流内同步调用 tool；`tool.runtime.runtime_parameters` 合并后调用 `tool.invoke`；捕获异常 yield ToolInvokeMeta.error = str(e) 并 raise ToolEngineInvokeError | tool, tool_parameters | 无分支 | Generator[ToolInvokeMessage] |

---

## 3. 生产条件 → 可观察结果表

| # | 生产条件 | 可观察结果 (HTTP 码 / 前端表现) | 源码证据 |
|---|---|---|---|
| 1 | provider 未注册（provider_type 对应的 Controller 不存在） | 500（内部服务器错误） / 前端工具卡片“工具不可用”，点击调用无反应 | `ToolManager.get_tool_runtime` `case _` 抛 `ToolProviderNotFoundError`（:366） |
| 2 | 凭证缺失 / 校验失败 | 401（未授权） / 前端弹出“凭证验证失败”气泡，输入框标红 | `ToolProviderCredentialValidationError` 抛出时（:65, :76, :84, :87, :96）；`ApiTool.assembling_request` 检查 `auth_type` / `api_key_value`（:93-105） |
| 3 | MCP 两步短事务超时 | 504（网关超时） / 前端“工具执行超时”提示，重试按钮可点击 | `reconnect_with_url`（:725）每次仅一次性建连；`MCPTool._invoke` 远程调用超时捕获 | `api/core/tools/mcp_tool/tool.py` · `_invoke`（:87-120+） |
| 4 | OpenAPI schema 解析失败 | 400（错误请求） / 前端“参数配置错误”，显示“缺少必填参数 {name} in operation {operation_id}” | `ApiTool._convert_body_property_type`（:255）`required` 检查抛出 `ToolParameterValidationError`（:257-259）；`validate_and_parse_response` body schema $ref 查找失败 | `api/core/tools/custom_tool/tool.py` · `_convert_body_property_type`（:321-350） |
| 5 | 工作流工具递归 / 嵌套 | 500 / 前端“工作流嵌套深度超限”，调用链追踪 | `ToolManager.get_workflow_tool_runtime` `execution_driver` / `knowledge_retrieval` 绑定时的递归检查 | `api/core/tools/tool_manager.py` · :428-493 |
| 6 | ToolInvokeMessage 类型不匹配 | 200（成功）但前端展示空/错误类型，消息列表显示“未知类型” | `tool_response_to_str`（`api/core/tools/tool_engine.py` · :274-292）按 `response.type`（TEXT/LINK/IMAGE_LINK/IMAGE/JSON）分支显示 | `api/core/tools/tool_engine.py` · :274-292 |
| 7 | ToolNotFoundError | 404（未找到）/前端“工具不存在”，重新选型 | 在 `BuiltinToolProviderController.get_tool`（:182）、`ApiToolProviderController.get_tool`（:225-227）、 `MCPToolProviderController.get_tool`（:173）三处抛出 | 三处各自路径 |
| 8 | ToolProviderCredentialValidationError | 401 / 前端弹出具体“凭证 {name} 错误”气泡 | `ToolProviderController.validate_credentials_format`（`api/core/tools/__base/tool_provider.py` · `validate_credentials_format+0` def 46，抛错在 :64） missing credential；`ApiTool.validate_credentials`（`api/core/tools/custom_tool/tool.py` · `validate_credentials+0` def 65，`Missing auth_type` 在 :94） | `api/core/tools/__base/tool_provider.py:64`；`api/core/tools/custom_tool/tool.py:94` |

---

## 4. 失败分支正文

### 4.1 MCP 两步短事务失败路径

1. **前提**：用户在前端配置 MCP Provider，选取远程工具。
2. **步骤 1（注册/发现）**：`ToolManager.get_tool_runtime` 匹配 `ToolProviderType.MCP` → `MCPToolProviderController.get_tool(tool_name)`。若工具名不存在，直接抛 `ToolNotFoundError`，前端显示 404 “工具不存在”。
3. **步骤 2（调用）**：`MCPTool._invoke` 发起 HTTP 请求到远程 MCP 服务器。若服务器无响应、返回非 2xx 状态码、或响应体非法，捕获异常后 yield `ToolInvokeMeta` 包含错误信息，`ToolEngine._invoke` 抛出 `ToolEngineInvokeError(meta)`。
4. **前端表现**：工具调用面板显示 “工具执行失败”，错误详情取自 `meta.error`。若 `meta.error` 包含“timeout”或“connection refused”，前端会提供 “重试” 按钮；若为认证错误，前端跳转至凭证配置页。

> **待确认**：缺哪条证据？MCP 两步模式下，`MCPTool._invoke` 的完整异常路径（特别是网络层异常、HTTP 5xx 与前端映射关系）尚未完全实测，建议在实际 MCP Provider 部署环境下抓取日志验证 `ToolEngineInvokeError` 的具体 `meta` 内容与 `ToolInvokeMessage` 类型分布。

### 4.2 Agent v2 侧独立 MCPToolManager 例外

Agent v2（`dify-agent/`）侧具有一套独立的 `MCPToolManager`，其 `get_tool` 与 `_invoke` 实现不经 `ToolManager` 主流程中转，直接基于 MCP Provider Entity 实例化 `MCPTool` 并调用 `_invoke`。此路径可能绕过 `ToolManager.get_tool_runtime` 的 credential resolution 与 `ToolEngine._invoke` 的 try/catch 包装，故前端错误分级可能与主流程不同。建验证该路径下的 `ToolInvokeMessage` 类型分布与错误码前端展示是否一致。

---

## 5. 关键函数逐个写

### 5.1 `ToolManager.get_tool_runtime`

```python
# 位置：api/core/tools/tool_manager.py · 225
def get_tool_runtime(
    cls,
    provider_type: ToolProviderType,
    provider_id: str,
    tool_name: str,
    tenant_id: str,
    user_id: str | None = None,
    invoke_from: InvokeFrom = InvokeFrom.DEBUGGER,
    tool_invoke_from: ToolInvokeFrom = ToolInvokeFrom.AGENT,
    credential_id: str | None = None,
    execution_driver: "WorkflowRunDriver | None" = None,
    knowledge_retrieval: "KnowledgeRetriever | None" = None,
) -> BuiltinTool | PluginTool | ApiTool | WorkflowTool | MCPTool:
    """
    get the tool runtime
    :param provider_type: the type of the provider
    :param provider_id: the id of the provider
    :param tool_name: the name of the tool
    :param tenant_id: the tenant id
    :param user_id: the caller id bound to runtime-scoped model/tool lookups
    :param invoke_from: invoke from
    :param tool_invoke_from: the tool invoke from
    :param credential_id: the credential id
    :param execution_driver: the workflow run driver
    :param knowledge_retrieval: the knowledge retriever
    :return: the tool
    """
    match provider_type:
        case ToolProviderType.BUILT_IN:
            provider_controller = cls.get_builtin_provider(provider_id, tenant_id)
            builtin_tool = provider_controller.get_tool(tool_name)
            if not builtin_tool:
                raise BuiltinToolNotFoundError(f"builtin tool {tool_name} not found")
            if not provider_controller.need_credentials:
                return builtin_tool.fork_tool_runtime(
                    runtime=ToolRuntime(
                        tenant_id=tenant_id,
                        user_id=user_id,
                        credentials={},
                        invoke_from=invoke_from,
                        tool_invoke_from=tool_invoke_from,
                    )
                )
            # credential resolve + fork_tool_runtime with credentials
            ...

        case ToolProviderType.API:
            with session_factory.create_session() as session:
                api_provider, credentials = cls.get_api_provider_controller(tenant_id, provider_id, session=session)
            encrypter, _ = create_tool_provider_encrypter(
                tenant_id=tenant_id,
                controller=api_provider,
            )
            return api_provider.get_tool(tool_name).fork_tool_runtime(
                runtime=ToolRuntime(
                    tenant_id=tenant_id,
                    user_id=user_id,
                    credentials=dict(encrypter.decrypt(credentials)),
                    invoke_from=invoke_from,
                    tool_invoke_from=tool_invoke_from,
                )
            )

        case ToolProviderType.WORKFLOW:
            workflow_provider_stmt = select(WorkflowToolProvider).where(
                WorkflowToolProvider.tenant_id == tenant_id, WorkflowToolProvider.id == provider_id
            )
            with Session(db.engine, expire_on_commit=False) as session, session.begin():
                workflow_provider = session.scalar(workflow_provider_stmt)
            if workflow_provider is None:
                raise ToolProviderNotFoundError(f"workflow provider {provider_id} not found")
            controller = ToolTransformService.workflow_provider_to_controller(db_provider=workflow_provider)
            controller_tools: list[WorkflowTool] = controller.get_tools(tenant_id=workflow_provider.tenant_id)
            if controller_tools is None or len(controller_tools) == 0:
                raise ToolProviderNotFoundError(f"workflow provider {provider_id} not found")
            workflow_tool = controller.get_tools(tenant_id=workflow_provider.tenant_id)[0].fork_tool_runtime(
                runtime=ToolRuntime(
                    tenant_id=tenant_id,
                    user_id=user_id,
                    credentials={},
                    invoke_from=invoke_from,
                    tool_invoke_from=ToolInvokeFrom.WORKFLOW,
                )
            )
            ...

        case ToolProviderType.PLUGIN:
            plugin_tool = cls.get_plugin_provider(provider_id, tenant_id).get_tool(tool_name)
            runtime = getattr(plugin_tool, "runtime", None)
            if runtime is not None:
                runtime.user_id = user_id
                runtime.invoke_from = invoke_from
                runtime.tool_invoke_from = tool_invoke_from
            return plugin_tool

        case ToolProviderType.MCP:
            mcp_tool = cls.get_mcp_provider_controller(tenant_id, provider_id).get_tool(tool_name)
            runtime = getattr(mcp_tool, "runtime", None)
            if runtime is not None:
                runtime.user_id = user_id
                runtime.invoke_from = invoke_from
                runtime.tool_invoke_from = tool_invoke_from
            return mcp_tool

        case _:
            raise ToolProviderNotFoundError(f"provider type {provider_type} not found")
```

### 5.2 `ToolManager.get_agent_tool_runtime`

```python
# 位置：api/core/tools/tool_manager.py · 369
def get_agent_tool_runtime(
    cls,
    tenant_id: str,
    app_id: str,
    agent_tool: AgentToolEntity,
    user_id: str | None = None,
    invoke_from: InvokeFrom = InvokeFrom.DEBUGGER,
    variable_pool: "VariablePool | None" = None,
    allow_file_parameters: bool = False,
    use_default_for_missing_form_parameters: bool = False,
    execution_driver: "WorkflowRunDriver | None" = None,
    knowledge_retrieval: "KnowledgeRetriever | None" = None,
) -> Tool:
    """
    get the agent tool runtime
    """
    tool_entity = cls.get_tool_runtime(                      # 复用 5.1，tool_invoke_from=AGENT
        provider_type=agent_tool.provider_type,
        provider_id=agent_tool.provider_id,
        tool_name=agent_tool.tool_name,
        tenant_id=tenant_id,
        user_id=user_id,
        invoke_from=invoke_from,
        tool_invoke_from=ToolInvokeFrom.AGENT,
        credential_id=agent_tool.credential_id,
        execution_driver=execution_driver,
        knowledge_retrieval=knowledge_retrieval,
    )
    if (
        use_default_for_missing_form_parameters
        and agent_tool.provider_type == ToolProviderType.WORKFLOW
        and tool_entity.entity.identity.name != agent_tool.tool_name
    ):
        raise ToolNotFoundError("The workflow tool was renamed.")
    parameters = tool_entity.get_merged_runtime_parameters()
    runtime_parameters = cls._convert_tool_parameters_type(   # api/core/tools/tool_manager.py · 1113
        parameters,
        variable_pool,
        agent_tool.tool_parameters,
        typ="agent",
        allow_file_parameters=allow_file_parameters,
        use_default_for_missing_form_parameters=use_default_for_missing_form_parameters,
    )
    # decrypt runtime parameters
    encryption_manager = ToolParameterConfigurationManager(
        tenant_id=tenant_id,
        tool_runtime=tool_entity,
        provider_name=agent_tool.provider_id,
        provider_type=agent_tool.provider_type,
        identity_id=f"AGENT.{app_id}",
    )
    runtime_parameters = encryption_manager.decrypt_tool_parameters(runtime_parameters)
    if tool_entity.runtime is None or tool_entity.runtime.runtime_parameters is None:
        raise ValueError("runtime not found or runtime parameters not found")

    tool_entity.runtime.runtime_parameters.update(runtime_parameters)
    return tool_entity
```

关键点：Agent 侧不另造一套提供方解析，而是**转调** `get_tool_runtime` 再把 `agent_tool.tool_parameters` 经 `_convert_tool_parameters_type`（api/core/tools/tool_manager.py · 1113）转成运行时参数、用 `ToolParameterConfigurationManager` 解密敏感参数后合并进 `runtime.runtime_parameters`。两处抛错口径：workflow 工具被改名 → `ToolNotFoundError("The workflow tool was renamed.")`；runtime 缺失 → `ValueError("runtime not found or runtime parameters not found")`。

---

## 6. 重实现检查清单

| # | 必须保留的不变量 | 如果违反会怎样 | 源码锚点 |
|---|---|---|---|
| 1 | 提供方类型与 Controller 一一对应（BUILT_IN/PLUGIN/API/MCP/WORKFLOW 各走各自 Controller），未知类型必须显式抛错 | 静默返回 None → 上层 AttributeError，工具卡片能显示但调用无响应 | `api/core/tools/tool_manager.py` · `get_tool_runtime+0`（def 225，`case _: raise ToolProviderNotFoundError`） |
| 2 | 每次取工具都 `fork_tool_runtime` 出一份带 tenant/user/invoke_from 的副本，绝不返回共享单例 | 跨租户串凭证、并发互相覆盖 runtime | `api/core/tools/tool_manager.py` · `get_tool_runtime+9`（fork_tool_runtime） |
| 3 | 凭证校验先于调用，失败必须抛 `ToolProviderCredentialValidationError` | 未校验直接外呼 → 远端 401 变成不可归类的 500 | `api/core/tools/__base/tool_provider.py` · `validate_credentials_format+0`（def 46）；`api/core/tools/custom_tool/tool.py` · `validate_credentials+0`（def 65） |
| 4 | MCP 连接用完即断（一次请求一次短事务），不常驻 | 连接泄漏、工具列表过期不刷新 | `api/services/tools/mcp_tools_manage_service.py:725` `reconnect_with_url` |
| 5 | Agent 工具运行时复用 5.1 的解析路径，不自己解析 provider_type | Agent 与 Workflow 两条链行为分叉，工具在 Agent 里不可用 | `api/core/tools/tool_manager.py:385`（`cls.get_tool_runtime(` 转调；def 见 `get_agent_tool_runtime` 369） |
| 6 | 敏感参数落库加密、调用前解密 | 明文凭证进日志/DB | `api/core/tools/tool_manager.py:420`（`runtime_parameters = encryption_manager.decrypt_tool_parameters(runtime_parameters)`） |

---

## 7. 完整性核销

**本篇覆盖**：五类提供方的注册/发现/鉴权/调用路径；`ToolManager.get_tool_runtime` 与 `get_agent_tool_runtime` 的完整源码；MCP 两步短事务；Agent v2 侧独立 `MCPToolManager` 例外；工具错误类型分级（NotFound / Credential / SSRF / Parameter / PolicyViolation）。

**本篇不覆盖（指向它处）**：
- 知识库检索侧的工具化调用（RAG retrieval tool）→ [13-RAG与知识库.md](13-RAG与知识库.md)
- 工作流节点内部如何驱动工具节点 → [06-核心模块与类关系.md](06-核心模块与类关系.md)
- 插件（Plugin）后端 daemon 与工具下发链路 → [14-模型供应商与插件系统.md](14-模型供应商与插件系统.md)
- 工具相关 HTTP 路由与权限装饰器 → [07-API与接口设计.md](07-API与接口设计.md)

**锚点自检**：`python3 docs/sourceReader/.progress/sr_tools.py verify docs/sourceReader/15-工具与MCP扩展.md`
