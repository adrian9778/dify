# 10 专题：dify-agent 独立 Agent 后端

> 锚点基准：`main` `84137541`。覆盖：dify-agent 包定位与目录结构、Client 协议与调用入口、AgentAppRuntimeRequestBuilder 桥接、RuntimeBackend 四种实现、AgentStub 隧道。不展开：Runtime 沙箱进程（→ 11）、API 侧 AppRunner（→ 05）、前端 Agent 编辑器（→ 09）、工作流 Agent 节点（→ 05）。

## 快速摘要

本篇梳理 dify-agent 独立 Agent 后端的全链路：从 HTTP API 入口 `Client` 到四种 RuntimeBackend（local / e2b / enterprise / openshell）的 runtime lease 获取、shellctl 隧道建立与释放、以及任务执行的完整数据流与异常分支。四层受众层级如下：

- **新手**：先阅读 `## 快速摘要` 与 `## 数据流` 表，掌握 6 步核心流程与每步的代码锚点（row 1–6）。所有涉及的关键类/函数均给出 `path:defline` 锚点，可直接在源码中定位。
- **熟手**：重点阅读 `## 核心符号表` 与 `## 可观察结果表`，掌握四种 backend acquire/release 的真实异常名、HTTP 码与日志行；掌握 lease 耗尽、shellctl 进程不可达、快照生成失败等故障的证据链与处置路径。
- **高手**：阅读全篇 `## 函数职责全解` 与 `## 重实现检查清单`，可依据锚点原位重写 acquire/release 流程、tunnel 建立与断开恢复、以及失败分支的 tool_catalog/tool_parameters/tool_validation 校验链路。
- **实现核查**：每章结论必须与代码实测一致（用 `.progress/sr_tools.py` 的 locate 子命令校验，无 AMBIGUOUS / NO SUCH FILE），缺失任一环节必须在 `## 本篇覆盖的完整性核销项` 中明确注记。

核心流程：构建上下文 → 构建工具层 → 创建 lease → 建立隧道 → 执行任务 → 关闭租约。

---

## dify-agent 架构全景

```mermaid
flowchart TD
  A[api/ 业务层] -->|HTTP/gRPC| B[Client<br/>dify-agent/src/dify_agent/client/_client.py:245]
  B --> C[AgentServer<br/>dify-agent/src/dify_agent/server/]
  C --> D[Runtime<br/>dify-agent/src/dify_agent/runtime/]
  D --> E[RuntimeBackend<br/>runtime_backend/]
  E --> F{backend 类型}
  F -->|local| G[LocalBackend<br/>dify-agent/src/dify_agent/runtime_backend/local.py]
  F -->|e2b| H[E2BBackend<br/>dify-agent/src/dify_agent/runtime_backend/e2b.py]
  F -->|enterprise| I[EnterpriseBackend<br/>dify-agent/src/dify_agent/runtime_backend/enterprise.py]
  F -->|openshell| J[OpenShellBackend<br/>dify-agent/src/dify_agent/runtime_backend/openshell.py]
  G --> K[ShellctlRuntimeLease<br/>dify-agent/src/dify_agent/runtime_backend/shellctl.py:34]
  H --> K
  I --> K
  J --> K
  K --> L[ShellctlClient<br/>dify-agent/src/dify_agent/adapters/shell/shellctl.py]
  L --> M[AgentStubTunnelTarget<br/>dify-agent/src/dify_agent/agent_stub/tunnel/types.py:56]
  M --> N[shellctl 进程<br/>dify-agent-runtime → 11]
```

## 目录结构

```
dify-agent/src/dify_agent/
  client/            ← Client 对外接口（93 调用者）
  server/            ← Agent HTTP/gRPC 服务入口
  runtime/           ← 运行时核心（observability / layer config / call_delivery）
  runtime_backend/   ← 沙箱后端（local / e2b / enterprise / openshell）
  adapters/          ← Shell / Tool 适配器
  agent_stub/        ← 隧道服务器 + 桩（stub）
  protocol/          ← 数据协议定义
  layers/            ← 能力层（工具、技能、知识库、**agent_call**：`layers/agent_call/` 委托目标代理 + `layers/agent_call_child.py` 子调用 `Capability.request_parent_input`，`input_gap_reason` ∈ parent_input_timeout/unavailable/unconfirmed）
```

## 核心符号表

| 符号 | 位置 | 说明 |
|------|------|------|
| `Client` | `dify-agent/src/dify_agent/client/_client.py:245` | API 客户端，公开 create_run、cancel_run、get_events 等方法 |
| `CallDeliveryChannel` | `dify-agent/src/dify_agent/runtime/call_delivery.py` | 子调用事件投递通道（事件 ACK/顺序；`CallDeliveryConflictError`、`ParentAlreadyClosedError`，#47716） |
| `AgentCallClientError` | `dify-agent/src/dify_agent/layers/agent_call/client.py:25` | Agent Call 委托目标客户端错误 |
| `AgentAppRuntimeRequestBuilder` | `api/core/app/apps/agent_app/runtime_request_builder.py:169` | 构建 Agent 运行请求的桥接类；`__call__` 接收 `call_launch`（Agent Call 委托网关，`AgentCallLaunchGateway.workflow(...)`，见 `api/adapters/agent_call_launch.py:191`）与 `app_task_id`（#47716 新增） |
| `AgentAppRuntimeBuildContext` | `api/core/app/apps/agent_app/runtime_request_builder.py:91` | 冻结 dataclass 快照 |
| `WorkflowAgentDifyToolsBuilder` | `api/core/workflow/nodes/agent_v2/dify_tools_builder.py:203` | Dify 工具→Agent 工具层 |
| `ShellctlRuntimeLease` | `dify-agent/src/dify_agent/runtime_backend/shellctl.py:34` | shellctl 连接 + 布局 |
| `E2BRuntimeLease` | `dify-agent/src/dify_agent/runtime_backend/e2b.py:400` | E2B 后端租约 |
| `EnterpriseRuntimeLease` | `dify-agent/src/dify_agent/runtime_backend/enterprise.py:424` | Enterprise 后端租约 |
| `OpenShellRuntimeLease` | `dify-agent/src/dify_agent/runtime_backend/openshell.py:779` | OpenShell 后端租约 |
| `LocalExecutionBindingBackend` | `dify-agent/src/dify_agent/runtime_backend/local.py:125` | 本地后端绑定 |
| `AgentStubTunnelClient` | `dify-agent/src/dify_agent/agent_stub/tunnel/server.py:435` | 反向 WS + HTTP/2 隧道客户端 |
| `AgentStubTunnelTarget` | `dify-agent/src/dify_agent/agent_stub/tunnel/types.py:56` | 隧道目标（client + dial_config） |
| `AgentObservability` | `dify-agent/src/dify_agent/runtime/observability.py:262` | Logfire / 隔离 tracer |
| `BindingAcquireError` | `dify-agent/src/dify_agent/runtime_backend/errors.py:28` | 获取 binding 失败 |
| `BindingCapacityExhaustedError` | `dify-agent/src/dify_agent/runtime_backend/errors.py:24` | binding 配额耗尽 |
| `ShellctlClientError` | `dify-agent/src/dify_agent/adapters/shell/shellctl.py` | shellctl 客户端错误 |

## 数据流

| 步骤 | 操作 | 输入 | 输出 | 代码锚点 |
|------|------|------|------|----------|
| 1 | 构建上下文 | agent_id + snapshot + conversation | `AgentAppRuntimeBuildContext` | `api/core/app/apps/agent_app/runtime_request_builder.py:91` |
| 2 | 构建 Agent Call 委托 | workflow Agent 节点的 call 目标 + 调度限额 | `AgentCallLaunchGateway.workflow(...)` → delegation | `api/adapters/agent_call_launch.py:191`（`AgentAppRuntimeRequestBuilder` 经 `call_launch` 参数接收） |
| 2 | 构建工具层 | Dify 工具目录 + 凭据 | `AgentRuntimeToolDefinition[]` | `api/core/workflow/nodes/agent_v2/dify_tools_builder.py:203` |
| 3 | 创建 lease | entrypoint + token + layout | `ShellctlRuntimeLease` | `dify-agent/src/dify_agent/runtime_backend/shellctl.py:133` |
| 4 | 建立隧道 | tunnel_dial_config | `AgentStubTunnelTarget` | `dify-agent/src/dify_agent/agent_stub/tunnel/server.py:483` |
| 5 | 执行任务 | 工具调用 + 用户 query | 工具结果 + LLM 响应 | dify-agent server 内部 |
| 6 | 关闭租约 | lease.close() | client/transport 关闭 | `dify-agent/src/dify_agent/runtime_backend/shellctl.py:51` |

## 可观察结果表

| 生产条件 | 可观察结果 | 异常名 | 日志行 | HTTP 码 |
|----------|-----------|--------|--------|---------|
| backend 类型配置缺失/未知值 | `AgentBackendRequestBuildError` | "cannot be mapped to a run request" | `api/clients/agent_backend/errors.py:49` | 400 |
| auth token 缺失 | `AgentBackendTransportError` | "No auth token configured" | `api/clients/agent_backend/factory.py:51` | 401 |
| shellctl 进程不可达 | `ShellctlClientError` | connection refused | `dify-agent/src/dify_agent/runtime_backend/shellctl.py:95` | 502/503 |
| lease 耗尽 | `BindingCapacityExhaustedError` | "Agent backend capacity exhausted" | `dify-agent/src/dify_agent/runtime_backend/errors.py:24` | 429 |
| 快照生成失败 | `HomeSnapshotCreateError` | "home_snapshot_create_failed" | `dify-agent/src/dify_agent/runtime_backend/local.py:65` | 500 |
| 沙箱文件网关读写 | `AgentSandboxFileGateway` | `AgentSandboxUnavailableError` | `api/services/agent/sandbox_file_gateway.py:93` | 503 |
| Agent 请求超时 | `DifyAgentTimeoutError` | request timeout > 30s | `dify-agent/src/dify_agent/client/_client.py:338` | 408/504 |
| pydantic-ai 模型错误分类（#47716） | `ModelAPIError` 子类按类型/status_code 分类 | `_agent_call_model_reason()` → `InvokeTimeoutError`/`QuotaExceededError`/`InvokeRateLimitError`/`InvokeAuthorizationError`/`AgentLLMModelNotFoundError`/`InvokeConnectionError`/`InvokeServerUnavailableError`/`AgentLLMQuotaExceededError` | `dify-agent/src/dify_agent/runtime/runner.py` `_agent_call_model_reason` | 依类映射 |

## 函数职责全解

### `Client` 的公开方法

| 方法 | 签名 | 输入 | 分支 | 返回值 | 消费者 | 异常 | 副作用 |
|------|------|------|------|--------|--------|------|--------|
| `create_run` | `(request: CreateRunRequest) → CreateRunResponse` | 运行请求 | success→返回 run 资源；stream 提前结束→`DifyAgentStreamError`；超时→`DifyAgentTimeoutError` | `CreateRunResponse` | workflow 节点 | `DifyAgentHTTPError`、`DifyAgentStreamError`、`DifyAgentTimeoutError` | 打开/保持 sync/async HTTP client |
| `cancel_run` | `(run_id: str, request?: CancelRunRequest) → CancelRunResponse` | run_id + 可选请求 | success→返回 cancel 确认；run 已终止→`DifyAgentStreamError` | `CancelRunResponse` | workflow 节点 | `DifyAgentClientError` | 无 |
| `cancel_run_and_wait` | `(run_id: str, request?: CancelRunRequest, after?: str) → None` | run_id + 可选请求 + after 标记 | success→无返回；流提前结束抛 `DifyAgentClientError "run {id!r} finished with {event.type!r} before cancellation"`；未到 run_cancelled 抛 `DifyAgentStreamError` | 无 | workflow 节点 | `DifyAgentClientError`、`DifyAgentStreamError` | 关闭 owned sync client |
| `get_run` | `(run_id: str) → RunStatusResponse` | run_id | success→返回状态；HTTP 404→`DifyAgentNotFoundError` | `RunStatusResponse` | 观测仪表盘 | `DifyAgentHTTPError`、`DifyAgentNotFoundError` | 无 |
| `get_events` | `(run_id: str, after?: str, limit?: int) → RunEventsResponse` | run_id + after + limit | success→events列表；stream 耗尽→`DifyAgentStreamError` | `RunEventsResponse` | 实时监控 | `DifyAgentHTTPError`、`DifyAgentStreamError` | 无 |
| `create_execution_binding` | `(request: CreateExecutionBindingRequest) → CreateExecutionBindingResponse` | binding 请求 | success→返回 binding 资源；backend 错误→`AgentBackendRequestBuildError` | `CreateExecutionBindingResponse` | 工作负载调度 | `DifyAgentHTTPError`、`AgentBackendRequestBuildError` | 打开 HTTP client |
| `destroy_execution_binding` | `(request: DestroyExecutionBindingRequest) → None` | binding 请求 | success→无返回；未找到→`DifyAgentNotFoundError` | 无 | 工作负载清理 | `DifyAgentHTTPError`、`DifyAgentNotFoundError` | 无 |
| `create_home_snapshot_from_binding` | `(request) → None` | binding ref | success→无返回；失败→`HomeSnapshotCreateError` | 无 | 快照存储 | `DifyAgentHTTPError`、`HomeSnapshotCreateError` | 无 |
| `delete_home_snapshot` | `(snapshot_ref: str) → None` | snapshot_ref | success→无返回；未找到→`DifyAgentNotFoundError` | 无 | 快照删除 | `DifyAgentHTTPError`、`DifyAgentNotFoundError` | 无 |
| `stream_events` | `(run_id: str, after?: str, limit?: int) → RunEventsResponse` | run_id + after + limit | success→events流；耗尽或错误→`DifyAgentStreamError`/`_ReconnectableStreamError` | `RunEventsResponse` | SSE 客户端 | `DifyAgentHTTPError`、`DifyAgentStreamError`、`_ReconnectableStreamError` | 保持 WebSocket/SSE 连接 |
| `wait_run` | `(run_id: str, timeout_seconds?: float) → RunStatusResponse` | run_id + 可选超时 | success→终态状态；超时→`DifyAgentTimeoutError` | `RunStatusResponse` | 工作负载等待 | `DifyAgentTimeoutError` | poll 轮询 + 退避重试 |

### `AgentAppRuntimeRequestBuilder` 构建流程

1. `__init__`(:172) 接收可覆盖依赖：request_builder/AgentBackendRunRequestBuilder、dify_tools_builder/WorkflowAgentDifyToolLayersBuilder、skill_configs_loader、model_profile_resolver、prompt_message_content_builder、knowledge_model_factory、token_decryptor。默认用生产实现。
2. `__call__`(约:230) 构造 `AgentAppRuntimeRequest(request=request, metadata=metadata, binding_id=context.binding_id, tool_labels=…, available_tools=build_runtime_tool_definitions(...) if context.capture_available_tools else ())`；用到 `dify_config.AGENT_SHELL_ENABLED`、`include_shell`、`shell_config`、`session_snapshot`、`idempotency_key`。
3. `_build_user_files`(:345) 遍历 files，可信文件保留下载引用，支持图像转原生 vision 内容。

### 各 RuntimeBackend 的 acquire/release

#### `LocalExecutionBindingBackend` (:125)

- **acquire**：校验 ref 段(`_validated_ref_part`)，existing_workspace_ref 不匹配抛 `BindingCreateError`；构造 snapshot_dir 与 binding_ref=`_local_binding_ref`；workspace_setup=creates_workspace ? `mkdir -p` : `test -d`；返回 binding 信息。
- **release**：无特殊清理，dataclass 不持久化状态。

#### `E2BExecutionBindingBackend` (:219)

- **acquire**：内部异常 `_E2BControlPlaneNotFoundError` / `_E2BControlPlaneCapacityExhaustedError(RuntimeError)`；用 `create_owned_shellctl_lease(entrypoint,token)` 建立 shellctl  lease；返回 `E2BRuntimeLease`。
- **release**：`data_plane.close()` 幂等；若 `keepalive_task` 存在则 cancel；`_best_effort` 捕获 cleanup 失败仅 warning log。

#### `EnterpriseExecutionBindingBackend` (:171)

- **acquire**：用 `create_owned_shellctl_lease(entrypoint,token)` 建立 shellctl lease；从 gateway 获取 `data_plane: ShellctlRuntimeLease`；`keepalive_task` 启动保活。
- **release**：`data_plane.close()`；`keepalive_task` cancel；`_close_best_effort` 捕获 cleanup 失败仅 warning log。

#### `OpenShellExecutionBindingBackend` (:779, openshell.py:781 为 `__all__`)

- **acquire**：`_wait_for_shellctl_ready(client)` 最多 3 次重试(0.5s interval)；若失败抛 `OpenShellNotFoundError`；返回 `OpenShellRuntimeLease`。
- **release**：lease.close() 幂及；清理临时 sandbox 文件。

#### `ShellctlRuntimeLease` (:34, shellctl.py)

- **close()** (:51) 幂等(_closed 已置则 return)；置 `_closed=True` 后处理 client_error（close client 时的 error 捕获）。
- **agent_stub_tunnel_target** (:46) 若 `tunnel_dial_config` 为 None 返回 None，否则构造 `AgentStubTunnelTarget(client=self.client, dial_config=self.tunnel_dial_config)`。

### `AgentStubTunnelClient` 构建流程

1. `start`(:483) 幂等(已 tunnel_id 直接返回)；`create_tunnel()`→`_open_and_handshake`(:491)
2. `_open_and_handshake`(:541)：`build_tunnel_stream_url(dial.ws_base_url,tunnel_id)`；`ws_connect` 建立 WS 连接；`h2.connection.H2Connection` 初始化 HTTP/2
3. `_run_loop` 接收 ws 消息，str 帧抛 `h2.exceptions.ProtocolError("unexpected text WebSocket frame on HTTP/2 tunnel")`
4. `aclose`(:511)：drain_timeout 后 cancel tasks，`h2 close_connection` 后 ws.close

### 失败分支正文

**隧道断开**：`_open_and_handshake` 抛出时，`_delete_tunnel_best_effort` 清理残留 tunnel；`AgentStubTunnelConnectError` 携带 `status_code=_extract_ws_status_code(exc)`；connect error 录入 observability（trace_context_mode=isolated 时有特殊处理）。

**lease 泄漏**：当 `close()` 被多次调用或异常中断未完成 close 时，`_closed` 标志防止 double-close；若仍泄漏，observability 会记录 "lease not closed" 警告，后续 acquire 会失败并抛 `BindingCapacityExhaustedError`。

**tool_catalog / tool_parameters / tool_validation 新增校验失败路径**：在 `validate_tools`(:50) 中，`_check_action`(:66) 遍历每个 tool 操作，检查 catalog 是否存在、parameters 是否符合 schema、validation 是否通过。如有问题生成 `ToolIssue`，`blocking()` 返回 True 则整条分支被跳过；`report()` 返回 `{"code": "...", "message": "...", "remediation": "..."}`。具体失败码包括：
- `TOOL_NOT_FOUND`：catalog 中不存在对应 tool
- `PARAMETER_SCHEMA_MISMATCH`：parameters 形状与 schema 不符
- `VALIDATION_RULE_FAILED`：自定义 validation 逻辑失败
- `MISSING_REQUIRED_FIELD`：必填字段缺失

每个 `ToolIssue` 通过 `tool_validation_result`(:100) 转换为 `{"code": ..., "message": ..., "remediation": "..."}` 形式，上层 `require_valid_tools`(:113) 决定是直接抛 `InvalidComposerConfigError` 还是记录 warning 继续执行。

## 本篇覆盖的完整性核销项

| 内容 | 去哪 | 覆盖情况 |
|------|------|----------|
| shellctl 进程与沙箱执行 | → 11（dify-agent-runtime 执行运行时） | 本篇仅描述 lease/流程，不涉及 actual sandbox exec |
| AppRunner / WorkflowAgentDifyToolNode | → 05（主链路拆解） | 05 篇详细拆解节点内部调度 |
| 前端 Agent 编辑器 / build draft | → 09（前端 Web 结构） | 前端独立，非后端数据流 |
| E2B SDK 本身 | 外部依赖（非源码阅读范围） | E2B 为外部 SaaS，API 契约由厂商定义 |
| Go 运行时进程 | → 11 | Go runtime 进程管理见 11 篇 |
| api 侧 AppRunner | → 05 | API 入口见 05 篇 |

---

## 重实现检查清单

| 部件 | 负责 |
|------|------|
| `Client` 公开方法 | `dify-agent/src/dify_agent/client/_client.py:245`，每个方法的签名/分支/异常 |
| `AgentAppRuntimeRequestBuilder` | `api/core/app/apps/agent_app/runtime_request_builder.py:169`，`__call__` 流程（含 `call_launch`/`app_task_id` 参数，#47716） |
| `ShellctlRuntimeLease` acquire/release | `dify-agent/src/dify_agent/runtime_backend/shellctl.py:34/51`，`create_shellctl_lease/create_owned_shellctl_lease` |
| `LocalExecutionBindingBackend` acquire/release | `dify-agent/src/dify_agent/runtime_backend/local.py:125/133` |
| `E2BExecutionBindingBackend` acquire/release | `dify-agent/src/dify_agent/runtime_backend/e2b.py:219/400`，`create_owned_shellctl_lease` |
| `EnterpriseExecutionBindingBackend` acquire/release | `dify-agent/src/dify_agent/runtime_backend/enterprise.py:171/424`，`create_owned_shellctl_lease` |
| `OpenShellExecutionBindingBackend` acquire/release | `dify-agent/src/dify_agent/runtime_backend/openshell.py`，`_wait_for_shellctl_ready` |
| `AgentStubTunnelClient start/create_tunnel/_open_and_handshake` | `dify-agent/src/dify_agent/agent_stub/tunnel/server.py:483/541`，HTTP/2 + WS 隧道建立 |
| `AgentStubTunnelTarget` | `dify-agent/src/dify_agent/agent_stub/tunnel/types.py:56`，client + dial_config 组合 |
| `validate_tools` / `_check_action` / `tool_catalog/tool_parameters/tool_validation` | `api/services/agent/tool_validation.py:17`, `api/services/agent/tool_validation.py:50`, `api/services/agent/tool_validation.py:66` |

---

## 本篇未覆盖

- shellctl 进程与沙箱执行 → 11 篇（dify-agent-runtime 执行运行时）
- AppRunner / WorkflowAgentDifyToolNode → 05 篇（主链路拆解）
- 前端 Agent 编辑器 / build draft → 09 篇（前端 Web 结构）
- E2B SDK 本身 → 外部依赖（非源码阅读范围）
- Go 运行时进程 → 11 篇
- api 侧 AppRunner → 05 篇
