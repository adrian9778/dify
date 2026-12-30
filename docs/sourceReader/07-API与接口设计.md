# 07 API 与接口设计

> 层级：L4（深化模块篇）｜依赖：02 后端架构总览、06 控制器与 Service 层｜本篇拆解：后端 4 个 REST 表面（surface，请求面）的路由注册（`init_app` 装配）、「控制器 → 装饰器（decorator，装饰器）→ service（服务层）」调用链、两族 SSE（Server-Sent Events，服务端推送流式）接口、前端 oRPC 契约生成客户端、`controllers/openapi/` 下的 OpenAPI 契约模型与错误契约、跨表面错误处理注册点。

## 快速摘要

- 一个 Flask App（`api/app_factory.py`）挂 11 个 Blueprint（蓝图，路由组），按 URL 前缀分成 4 个业务表面：console（管理台，118 个路由模块）、web（WebApp 用户面，27）、service_api（旧 `/v1`，22）、openapi（契约面，32）；外加 files/inner/mcp/trigger 等辅助 bp。
- 每个表面在 `controllers/<面>/__init__.py` 里建 `Blueprint` + `ExternalApi`（RESTX 命名空间 + 错误处理），路由模块数由 `_register_controllers()` 的 return 元组决定（实测 118/27/22/32）。
- 调用链三层：控制器 `ApiResource` → 装饰器栈（身份/许可/校验，各面 wraps.py）→ `application_services()` 服务层；web 面额外叠 JWT 解码，service_api 面叠 Bearer 令牌 + Redis 单飞（Single-flight，并发去重）缓存。
- SSE 两族：web/service_api 用 Flask 生成器 + `compact_generate_response`（`data: {...}\n\n` 帧）；openapi 面用 `answers_stream_or_job`，`X-Dify-Stream-Result: job` 头切后台 job（配 `X-Dify-Idempotency-Key` 幂等键、`X-Dify-Job-Wait-Seconds` 等待窗）。
- 前端不手写 REST：`packages/contracts` 由 Swagger 生成 oRPC 契约（openapi-ts），`web/service/console|webapp` 暴露 `consoleClient` / `webAppClient`；401/403 走 `web/service/base.ts` 恢复链。
- 错误处理集中在 3 类注册点：`ExternalApi` 全局兜底（`register_external_error_handlers` 5 个 handler）、各面 error.py 业务错误类（28/25/27/88 个）、RBAC/凭证刷新等专用 handler。

## 1. 后端 4 个表面：谁被放行、怎么验

**结论**：Dify 后端不是「一套 REST API」，而是 4 个业务表面共用一个 Flask App，按 URL 前缀区分身份模型——console 是「会话（session）+ RBAC（基于角色的访问控制，Role-Based Access Control）」，web 是「JWT（JSON Web Token，JSON 网页令牌）+ 终端用户」，service_api 是「API Key + 应用绑定」，openapi 是「契约化重发的 service_api + 错误/流式契约」。路由注册全部发生在 `api/extensions/ext_blueprints.py` · `init_app` `+0`（第 55 行起）里的一次 `register_blueprint` 循环，而不是分散在各控制器包内。

**装配顺序**：`api/app_factory.py`（唯一 app factory）→ 各 `ext_*` 扩展 → `ext_blueprints.init_app(app)` 依次注册：`service_api_bp`→`/v1`、`openapi_bp`→`/openapi/v1`（仅当 `OPENAPI_ENABLED`）、`web_bp`→`/api`、`console_app_bp`→`/console/api`、`files_bp`→`/files`、`inner_api_bp`→`/inner/api`、`mcp_bp`→`/mcp`、`mcp_shared_bp`→`/openapi/v1`（MCP 签入 URL 在 openapi 关闭时仍可达——这是有意的例外）、`well_known_bp`、`trigger_bp`→`/triggers`、`im_provider_webhook_bp`（条件注册）。

### 1.1 各表面自己的「装配块」

每个表面在 `controllers/<面>/__init__.py` 里做三件事：建 `bp = Blueprint(...)`、建 `api = ExternalApi(bp, ...)`（RESTX Api，挂命名空间与错误契约）、`_register_controllers()` 把路由模块 return 出去供 ext_blueprints 挂载。面与面的差异都写在这些 `__init__.py` 里：

| 表面 | 装配差异（锚点） |
|---|---|
| console | `api/controllers/console/__init__.py` · `_register_controllers` `+0`（第 139 行，118 个路由模块）；额外调 `register_permission_error_handler` + `register_credential_refresh_error_handler` + `register_moderation_error_handlers` |
| web | `api/controllers/web/__init__.py` · `document_generic_errors`（7 类通用错误文档化）；`bp` 前缀 `/api` |
| service_api | `api/controllers/service_api/__init__.py` · `register_auth_error_response`（401 带 `WWW-Authenticate: Bearer realm="api"`） |
| openapi | `api/controllers/openapi/__init__.py` · `_OpenApi` `+0`（第 234 行）+ `_register_controllers` `+0`（第 486 行，32 个路由模块）；重写 `finish_document` 套 multipart 说明与 `OpenApiErrorFormatter` |

### 1.2 请求 → 注册 → 认证 → 控制器 → service → 响应（主链路）

```mermaid
flowchart TD
    A[HTTP 请求] --> B{URL 前缀}
    B -->|/console/api| C[console bp · 118 路由模块]
    B -->|/api| D[web bp · 27 路由模块]
    B -->|/v1| E[service_api bp · 22 路由模块]
    B -->|/openapi/v1| F[openapi bp · 32 路由模块 · 仅 OPENAPI_ENABLED]
    B -->|/mcp| G[mcp bp · openapi 关闭仍可达]
    C --> H[装饰器栈 · setup / RBAC / 载荷校验]
    D --> I[JWT 解码 + 终端用户解析]
    E --> J[Bearer 令牌 + Redis 单飞缓存]
    F --> K[契约校验 + 错误契约]
    H --> M[控制器 ApiResource 方法体]
    I --> M
    J --> M
    K --> M
    M --> L[application_services 服务层]
    L --> N{返回形状}
    N -->|Mapping 字典| O[200 JSON 阻塞结果]
    N -->|生成器| P[SSE 帧 data 紧凑 JSON 双换行 · X-Accel-Buffering no]
    N -->|openapi job 头| Q[后台 job 短 JSON]
    M -->|抛异常| R[错误 handler 翻译成 HTTP 错误体]
```

主链路只画一次：蓝图注册（§1.1）→ 认证/权限装饰器栈（§2.1）→ 控制器方法体（只做参数组装 + 异常翻译）→ `application_services()` 服务层 → 响应形状决定分帧方式（§3）；异常路径交给 §6 的错误 handler，不在主链路里重复。

### 1.3 对照表：生产条件 → 可观察结果（实测）

| # | 生产条件 | 可观察结果 | 实测证据（命令） |
|---|---|---|---|
| 1 | 请求落在 4 个业务表面之一 | 路由模块数 = 118 / 27 / 22 / 32 | `python3 -c "import ast,…" 解析各 `controllers/<面>/__init__.py` 的 `_register_controllers()` return 元组长度"`（本文档 §1 表 1） |
| 2 | `OPENAPI_ENABLED=true` | `/openapi/v1/*` 挂载 32 个路由模块；MCP 共享命名空间复用同前缀 | `ext_blueprints.py` · `init_app` `+0` 的条件注册分支 |
| 3 | `OPENAPI_ENABLED=false` | `/openapi/v1/*` 全部 404，但 `/mcp` 签入 URL 仍可达（有意例外） | 同上；`mcp_shared_bp` 注册不受开关控制 |
| 4 | 错误类计数（按面） | console 28 / web 25 / common 27 / openapi 88（全类计数，含 ResponseModel） | `grep -cE '^class ' <error 文件>` |
| 5 | openapi 契约错误码 | `OpenApiErrorCode` 枚举成员 = 105（StrEnum，线上 `ErrorBody.code` 保持开放字符串以兼容旧客户端） | `api/controllers/openapi/_errors.py` · `OpenApiErrorCode` `+53`；`__init__.py` · `register_enum_models(openapi_ns, OpenApiErrorCode)`（第 483 行） |
| 6 | 装饰器密度（按面） | console wraps 49 行级顶层定义（43 def + overload + class）；web 7；service_api 18；common 3 | `grep -cE '^(def \|class \|@)' api/controllers/<面>/wraps.py` |

> 证据命令（可复跑，在仓库根目录）：
> ```bash
> python3 - <<'PY'
> import ast
> for p,n in [("api/controllers/console/__init__.py","console"),("api/controllers/web/__init__.py","web"),("api/controllers/service_api/__init__.py","service_api"),("api/controllers/openapi/__init__.py","openapi")]:
>     fns=[x for x in ast.walk(ast.parse(open(p).read())) if isinstance(x,ast.FunctionDef) and x.name=="_register_controllers"]
>     print(n, len(fns[0].body[-1].value.elts))
> PY
> for f in api/controllers/console/error.py api/controllers/web/error.py api/controllers/common/errors.py api/controllers/openapi/_errors.py; do printf '%s all-class: ' "$f"; grep -cE '^class ' "$f"; done
> ```

### 1.4 失败分支与例外（表面层）

- **openapi 开关关闭**：`/openapi/v1/*` 404；但 `mcp_shared_bp` 不受开关影响——MCP 签入端点始终挂载（设计例外，锚点 `api/extensions/ext_blueprints.py` · `init_app` `+0`）。
- **RBAC 资源 API 嵌套路由**：`api/controllers/console/workspace/rbac/resources.py` · `register` `+0`（嵌套于 `_build_resource_access_apis` `+0`）动态生成 12 个 `Resource`，挂 URL 模板 `/workspaces/current/rbac/{segment}/<uuid>` 与 `/workspaces/current/rbac/workspace/{segment}`，覆盖 3 资源（APP/DATASET/AGENT）× 3 访问矩阵；全部带 `@console_account_admission()`，转调 `application_services().rbac.resources.catalog|matrix|whitelist`。这是 console 表面里唯一「路由本身动态生成」的子面。
- **inner_api 面 Agent Call 运行路由（#47716 新增，挂 `/inner/api`）**：`api/controllers/inner_api/agent/` 为 dify-agent 后端（Agent v2）暴露的「内部代理面」，全部走 `inner_api_ns`——`AgentCallRuntimeApi`（`api/controllers/inner_api/agent/calls.py:121` `/agent-call/runtime`）、`NativeChildRuntimeApi`（`api/controllers/inner_api/agent/child_calls.py:79` `/agent-call/child-runtime`）、`AgentLLMInvokeApi`（`api/controllers/inner_api/agent/llm.py:39` `/agent/llm/invoke`）、`AgentToolInvokeApi`（`api/controllers/inner_api/agent/tools.py:42` `/agent/tools/invoke`）、`AgentKnowledgePrepareApi`/`AgentKnowledgeInvestigationApi`（`api/controllers/inner_api/agent/knowledge.py:28/71`）、`AgentFileUploadRequestApi`/`AgentFileDownloadRequestApi`（`api/controllers/inner_api/agent/files.py:88/134`）、`TemporarySkillDownloadApi`（`api/controllers/inner_api/agent/temporary_skills.py:52`）、`SandboxUsageEventsApi`/`SandboxUsageStateApi`（`api/controllers/inner_api/agent/runtime_usage.py:65/89`）、`AgentTraceBatchesApi`（`api/controllers/inner_api/agent/tracing.py:37`）。错误类集中在 `api/controllers/inner_api/agent/errors.py`（`InvalidAgentRequestError`、`AgentLLMModelNotFoundHttpError`、`AgentLLMQuotaExceededHttpError`、`AgentToolCredentialInvalidHttpError` 等 13 个 `BaseHTTPException` 子类）。
- **许可证门控（license gating）**：`api/app_factory.py` 的 `_LicenseGatedSurface` 表（第 79–81 行）把 `/console/api/`、`/api/` 判为会话表面（缺许可证 → 会话侧 HTTPException）、`/v1` 判为 Bearer 表面（缺许可证 → 401 侧）。
- **IM webhook 条件注册**：`im_provider_webhook_bp` 仅当配置启用时注册，前缀 `/callbacks/human-input/v2/im`。

## 2. 控制器 → 装饰器 → service 调用链

**三层受众**：
- *是什么*：每个 REST 端点 = 一个 `ApiResource` 子类（控制器）+ 一叠方法装饰器（身份/许可/校验）+ 方法体里一次 `application_services()` 转调。
- *怎么工作*：Python 装饰器自下而上包裹，**执行顺序 = 源码 top→bottom 书写顺序**；最外层先跑（身份门），最内层最后跑（载荷校验），然后才进方法体。
- *为什么这样设计*：把「谁能进」（身份/许可）与「怎么算」（业务）彻底分层，控制器薄到只做参数组装 + 异常翻译，service 层可单测、可跨面复用（web 与 service_api 都调同一个 `app_generation`）。

### 2.1 四个表面的装饰器栈对照

| 表面 | 方法装饰器栈（执行序 top→bottom） | 身份注入方式 | 锚点 |
|---|---|---|---|
| console（登录） | `@error_responses(14 类)` → `@setup_required` → `@email_password_login_enabled` → `@decrypt_password_field` → `@model_validate(LoginPayload)` | 会话 cookie；登录后种 3 个 no-store cookie | `api/controllers/console/auth/login.py` · `LoginApi` `+0`（`def post` 第 321 行） |
| web（工作流运行） | 继承 `WebApiResource.method_decorators=[validate_jwt_token]` → `@error_responses(18 类)` → `@with_session` | JWT 解码 → `set_web_identity(app_model, end_user)` 注入 | `api/controllers/web/workflow.py` · `WorkflowRunApi` `+0`（`def post` 第 113 行） |
| service_api（工作流运行） | `@service_api_ns.response(200, …)` → `@validate_app_token(fetch_user_arg=FetchUserArg(WhereisUserArg.JSON, required=True))` → `@with_session` | Bearer 令牌解析 + Redis 令牌缓存 | `api/controllers/service_api/app/workflow.py` · `WorkflowRunApi` `+0`（`def post` 第 350 行） |
| openapi | `@answers_stream_or_job(op)` + 契约校验 + 错误契约 | 认证缝 `endpoint` 门控（context 族 `orm`/`workspace`/`app`） | `api/controllers/openapi/_stream_result.py` · `answers_stream_or_job` `+0` |

关键部件：

- `api/controllers/common/session.py:36`（`with_session` 实现行；第 21/29 行是两个 `@overload` 签名）：给写处理器开一个请求级 SQLAlchemy 会话（`session_factory.create_session`），成功 commit、异常 rollback；读处理器可 `write=False` 免 commit。
- `api/controllers/console/wraps.py:672`（`model_validate`）：把 `request.get_json()` 实例化进 payload 类，再把实例注入 `self` 之后作为第一参数传给方法体。
- `api/controllers/web/wraps.py:36`（`validate_jwt_token`，装饰器工厂）→ `api/controllers/web/wraps.py:72`（`decode_jwt_token`，两路：`app_code` 取 `X-App-Code` 头走 JWT，或 cookie 走 passport；第 83 行转 `application_services().web_passport.resolve_identity`）→ `api/controllers/web/wraps.py:32`（`set_web_identity`）→ `view(app_model, end_user, …)`。
- `api/controllers/service_api/wraps.py` · `resolve_service_api_app_token` `+0`（4 条不变量：令牌即身份、每请求 1 次 DB 读、不二次查、最多 1 条 DB 连接防连接池死锁）→ `api/controllers/service_api/wraps.py` · `validate_and_get_api_token` `+0`（Redis `ApiTokenCache.get` 命中 → 直接回；miss → `api/services/api_token_service.py` · `fetch_token_with_single_flight` `+0` Redis 锁防并发）；`api/controllers/service_api/wraps.py` · `extract_service_api_bearer_token` `+0` 把 `\t` 归一成空格（防 Unicode 空白绕过策略身份查询），且要求恰好 2 段且首段 `bearer`。
- `api/controllers/common/wraps.py:13`（`rbac_permission_required`）：RBAC 开关关闭时直接放行（legacy 路径），开启时查权限矩阵。

### 2.2 失败分支：每道闸门不通过时抛什么

| 闸门 | 不通过时 | 可观察结果 |
|---|---|---|
| `setup_required`（console） | 实例未完成 setup | 4xx（`NotSetupError`）；`api/controllers/console/wraps.py` · `_is_setup_completed` `+0` 用独立短会话查 `DifySetup` 表，setup 前恒 False 不缓存 | `api/controllers/console/wraps.py:387`（`setup_required` 实现行；第 376/382 行为 `@overload` 签名） |
| `email_password_login_enabled`（console） | 邮箱/密码登录被策略禁用 | 403 | `api/controllers/console/wraps.py:432`（`email_code_login_enabled`）同族 |
| `validate_jwt_token`（web） | JWT 无效/过期/app 不可访问 | 401；`api/controllers/web/wraps.py` · `web_app_access_errors` `+0` contextmanager 把 6 类 passport 错误翻译成 HTTP 异常 | `api/controllers/web/wraps.py:36`（`validate_jwt_token`） |
| `validate_app_token`（service_api） | Bearer 缺失 | 401 `MISSING_BEARER_MESSAGE`；令牌无效/无权限 → 401/403 | `api/controllers/service_api/wraps.py` · `api/controllers/service_api/wraps.py:120-129`（`validate_app_token` 的三个重载） |
| `model_validate`（console） | 载荷不合法 | 422（Pydantic 错误）；GET/DELETE 走 query、坏 JSON 兜底为 `{}`（注释自认 TODO） | `api/controllers/console/wraps.py:672`（`model_validate`）、`api/controllers/console/wraps.py:646`（`validate_request`） |
| `with_session`（各面） | 业务异常 | session rollback 后异常继续上抛，由错误 handler 翻译成 HTTP | `api/controllers/common/session.py:36`（`with_session` 实现行）

### 2.3 service 层转调

各面控制器方法体统一以 `application_services()` 为唯一服务入口（扩展 `api/extensions/ext_application_services.py` 装配），例如：

- web 工作流运行：`application_services().app_generation.generate(streaming=True, InvokeFrom.WEB_APP)` → 异常翻译（`api/controllers/web/workflow.py` · `WorkflowRunApi` `+0` 内第 136–158 行）：`EndUserBusy`→409、`WebExecutionResourcesChanged`→409、4 类 `Provider*`→各自 4xx、兜底 `Exception`→500。
- service_api 工作流运行：`api/controllers/service_api/app/workflow.py` · `WorkflowRunApi` `+0` 第 371 行 `application_services().app_generation.generate(...)`，`AppMode` 非 WORKFLOW 先抛 `NotWorkflowAppError`。
- RBAC 资源：`application_services().rbac.resources.catalog|matrix|whitelist`（`api/controllers/console/workspace/rbac/resources.py` · `register` `+0`）。
- console Agent Call 日志/文件/检查清单：`application_services().agent_calls.*`（`api/services/agent_calls/service.py`）——`AgentCallLogsApi` 族（`api/controllers/console/agent_call_logs.py:607` 起 5 条 `console_ns.route`，含 `/agent/<id>/logs/<conversation>/messages/<message>/agent-calls`、`/apps/<app>/workflow-runs/<run>/agent-call-statuses`、`/agent/<id>/logs/agent-calls/<source_call_id>`）、`AgentLogCallFileApi`/`WorkflowLogCallFileApi`/`WorkflowLastRunCallFileApi`/`NativeTargetCallFileApi`（`api/controllers/console/agent_call_files.py`）、`WorkflowCallAgentChecklistApi`（`api/controllers/console/agent/call_agent_checklist.py:31` `/apps/<app>/workflows/draft/call-agent-checklist`）、`AgentCallTargetListApi`/`AgentCallTargetReferencesApi`/`AgentCallTargetCardApi`（`api/controllers/console/agent/call_targets.py:141/157/172` `/agent/<id>/composer/call-agents*`）。

## 3. SSE 流式接口：两族

**结论**：「生产条件 → 可观察结果」在流式接口上由**响应分帧（framing）**决定：同一后端逻辑，web/service_api 面输出 SSE 帧（`data: {json}\n\n`），openapi 面可切成「后台 job + 短 JSON」（客户端按头选择）。两族分帧器不同，不能互换。

### 3.1 族 1：Flask 生成器（web / service_api）

`api/libs/helper.py` · `compact_generate_response` `+0`：
- 输入是 `Mapping`（dict）→ 直接 200 JSON（阻塞结果）；
- 输入是迭代器（生成器）→ `Response(generator, 200, mimetype="text/event-stream")`，头 `Cache-Control: no-cache` + `X-Accel-Buffering: no`（第 391–392 行，`X-Accel-Buffering` 是关 Nginx 代理缓冲的关键头，缺了流会被缓冲成整块下发）。
- 帧编码：`api/libs/sse.py` · `encode_sse_data` → `data: {紧凑 UTF-8 JSON}\n\n`。
- 同文件 `api/libs/helper.py` · `length_prefixed_response` `+0` 是插件 daemon 的帧协议（1B magic + 1B reserved + 2B header_len + 4B data_len + 6B reserved，小端），**不是 SSE**，别混用。

### 3.2 族 2：OpenAPI 契约流（openapi 面）

`api/controllers/openapi/_stream_result.py`：

- `api/controllers/openapi/_stream_result.py` · `answers_stream_or_job` `+0`（装饰器工厂）：
  - **无** `X-Dify-Stream-Result: job` 头 → `stream_response(frames)`（第 82 行）：200 `text/event-stream` + `STREAM_HEADERS`（第 31 行：`Cache-Control: no-cache` + `Connection: keep-alive`）逐帧下发。
  - **有** `job` 头 → 先读 `job_start_fields()`（第 92 行，`X-Dify-Job-Wait-Seconds` 等待秒、`X-Dify-Idempotency-Key` 幂等键；`JOB_FIELD_HEADERS` 第 48 行与 `JobStartFields` 字段做集合一致性断言，第 51–52 行）→ 坏值 422（`api/controllers/openapi/_errors.py` · `refuse_invalid_request` `+0`，`api/controllers/openapi/_stream_result.py` · `_header_loc` `+0` 把 Pydantic 校验 `loc` 从字段名改写为**头名**，客户端能直接看到是哪个请求头坏）→ 延迟 import `controllers.openapi.jobs.start_job`（破循环依赖）→ 返回短 JSON（job id + 状态）；`followed_run_id = run_id` 仅在 handler 签名含 `run_id` 时生效。
  - **job 不支持的例外**：应用模式非 workflow/chatflow → 抛 `job_not_supported`（openapi 错误码）。
- 常量：`api/constants/__init__.py` 第 88–89 行 `HEADER_NAME_STREAM_RESULT = "X-Dify-Stream-Result"`、`HEADER_NAME_JOB_WAIT_SECONDS = "X-Dify-Job-Wait-Seconds"`；第 84 行 `HEADER_NAME_IDEMPOTENCY_KEY = "Idempotency-Key"`；第 82 行 `HEADER_NAME_APP_CODE = "X-App-Code"`。

### 3.3 流式条件 → 结果对照表

| 生产条件 | 可观察结果 | 锚点 |
|---|---|---|
| openapi 面，无 `X-Dify-Stream-Result` 头 | 200 `text/event-stream`，SSE 帧逐条下发 | `api/controllers/openapi/_stream_result.py` · `stream_response` `+0` |
| openapi 面，`X-Dify-Stream-Result: job` + 应用是 workflow/chatflow | 后台 job，响应为短 JSON（job id + 状态）；`X-Dify-Job-Wait-Seconds` 控制同步等待窗 | `api/controllers/openapi/_stream_result.py` · `answers_stream_or_job` `+0` |
| openapi 面，`X-Dify-Stream-Result: job` + 应用非 workflow/chatflow | `job_not_supported` 错误码（4xx） | 同上 |
| openapi 面，job 头值非法 | 422，校验 `loc` 指向请求头名（非字段名） | `api/controllers/openapi/_errors.py` · `refuse_invalid_request` `+0`、`api/controllers/openapi/_stream_result.py` · `_header_loc` `+0` |
| 重放同一 `Idempotency-Key` | 返回**首个** job（不新建） | `api/constants/__init__.py` 第 84 行 + `api/controllers/openapi/_stream_result.py` · `job_start_fields` `+0` |
| web/service_api 面，迭代器结果 | SSE 帧 + `X-Accel-Buffering: no`（Nginx 不缓冲） | `api/libs/helper.py` · `compact_generate_response` `+0` |
| web 面，客户端中途断开（abort） | `isAbortError` 静默吞掉，不报 onError | `web/service/event-stream.ts` · `streamGeneratorEvents` `+0`（第 492 行） |

### 3.4 前端流消费与失败分支

- `web/service/event-stream.ts` · `streamGeneratorEvents` `+0`：plan/result 两段式；`web/service/event-stream.ts` · `streamEvents` `+0` 是底层分发器，事件名表 `payloadEvents`（第 121–152 行，共 27 个事件）；**未识别事件仅 `console.warn("Unknown event:")` 不抛**；ORPC 401 → 错误文本 `'Unauthorized'`；浏览器级失败（断网/解码失败）走 `web/service/event-stream.ts` · `browserFailureText` `+0` + `CLIENT_STREAM_ERROR_CODES`（`web/service/stream-error.ts` 第 36 行 import）。
- 后端心跳：`api/core/app/apps/streaming_utils.py` 发 `ping` 事件，前端 `payloadEvents` 不含 ping 分发（心跳不走业务回调）。
- `web/service/base.ts` · `request`（第 156 行起）是前端唯一 HTTP 入口：`TIME_OUT = 100000`（第 26 行，100 秒）；401/403 恢复链见 §4.3。

## 4. oRPC 契约客户端（前端生成代码）

**结论**：前端**不手写 REST 客户端与 DTO**；所有新后端调用走 `@dify/contracts` 生成 oRPC（开放 RPC 契约）客户端。生成链从后端 Swagger 开始，产物分 console/web 两套，入口在 `web/service/console/index.ts` 与 `web/service/webapp/index.ts`。

### 4.1 生成链（`packages/contracts`）

```mermaid
flowchart LR
    A[api 后端 Swagger spec] --> B[gen-api-openapi · 产 openapi yaml]
    B --> C[openapi-ts · openapi-ts.api.config.ts]
    C --> D[patch-api-streaming-contracts.mjs]
    D --> E[add-orpc-error-maps.ts]
    E --> F[generate-console-routes.ts · routes.gen.ts]
    F --> G[generated/api/console 69 条目]
    F --> H[generated/api/web 4 文件]
```

- 脚本定义在 `packages/contracts/package.json`：`gen-api-openapi`（调 `api/dev/generate_swagger_specs.py` + `generate_fastopenapi_specs.py`）、`gen-api-contract-from-openapi`（openapi-ts + 三个 node 脚本串联）。
- fastopenapi 侧：`api/controllers/fastopenapi.py` 仅 3 行（`FlaskRouter() = console_router`），由 `api/extensions/ext_fastopenapi.py` 装配。
- 生成物规模：`packages/contracts/generated/api/console/` 69 条目（按域分目录 + `router.gen.ts` oRPC + `errors.gen.ts` 按 URL 命名别名导出 + `types/zod/orpc.gen.ts`）；`packages/contracts/generated/api/web/` 仅 4 文件（`errors`/`orpc`/`types`/`zod` 各 `.gen.ts`，纯 oRPC 契约无分域目录）。
- 特例：`packages/contracts/console.ts`（12 行）把生成 console SSO 契约与手写 `consoleSsoContract`（`packages/contracts/sso.ts`，带邀请 token 入参）合并——生成侧 SSO 无入参，手写侧补上；企业版 `enterpriseAppDeployContract` 同法覆盖。

### 4.2 客户端入口与使用约束

| 入口 | 定义 | 说明 |
|---|---|---|
| `consoleClient` / `consoleQuery` | `web/service/console/index.ts` 第 27–28 行 | `createORPCClient(consoleBrowserLink)` + `createConsoleQuery`；管理台所有新调用 |
| `webAppClient` / `webAppQuery` | `web/service/webapp/index.ts` 第 27、29 行 | `WebAppClientContext` 含 `address` / `authSession` / `onRawResponse`（OpenAPILink 在 body 读取前捕获未缓冲流，供 SSE 用）/ `onUploadProgress` / `stream` / `timeout` |
| 约束 | `web/AGENTS.md` | 「新后端调用与已迁移面必须用属主生成客户端；不许手写 REST helper / DTO 镜像 / mock 态 / 直接改生成契约」 |

依赖：`@orpc/client`、`@orpc/openapi-client`、`@orpc/contract`、`@orpc/tanstack-query`。`web/orpc.ts` 不存在（旧文档误写）。

### 4.3 前端 401/403 恢复链（`web/service/base.ts`）

```mermaid
flowchart TD
    A[HTTP 401 / 403] --> B{handleUnauthorizedLocally?}
    B -->|否 · console 401| C[refreshAccessTokenOrReLogin]
    C -->|刷新成功| D[原请求重发]
    C -->|失败| E[jumpTo 登录页]
    B -->|是 · webapp| F[handleWebAppAuthorizationError]
    F -->|web_app_access_denied| G[requiredWebSSOLogin 403 跳 webapp-signin]
    F -->|passport 过期| H[clearWebAppPassport + reload]
```

- 401 恢复：`refreshAccessTokenOrReLogin`（第 244 行 `asyncRunSafe` 包裹）成功即重发原请求；失败 `jumpTo(buildSigninUrlWithRedirect())`（第 254 行，且仅在不在 `/signin` 时跳）。
- webapp 401/403：`web/service/base.ts` · `handleWebAppAuthorizationError` `+0` → 业务码 `APPDEPLOY_WEB_APP_ACCESS_DENIED` / `web_app_access_denied` → `web/service/base.ts` · `requiredWebSSOLogin` `+0`（跳 `/webapp-signin`，403）；passport 过期 → `clearWebAppPassport` + `web/service/base.ts` · `recoverWebAppAuthorization` `+0`（reload 恢复）。
- 失败分支：`web/service/base.ts` · `jumpTo` `+0` 带防循环守卫；bootstrap 码（第 235 行）走独立重定向路径；403 与 401 在 webapp 面**不共用**恢复路径（401 清 passport，403 跳 SSO 登录）。

## 5. OpenAPI 相关模型与错误契约（`controllers/openapi/`）

### 5.1 契约模型（`_models.py`，2177 行）

| 符号 | 定义行 | 字段（摘录） |
|---|---|---|
| `WorkflowRunData` | `api/controllers/openapi/_models.py:151` | `id` / `workflow_id` / `status` / `outputs: dict\|None` / `error: str\|None` / `elapsed_time: float\|None` / `total_tokens: int\|None` |
| `ServiceApi` | `api/controllers/openapi/_models.py:1009` | `enabled: bool` / `base_url: str` |
| `AgentServiceApi` | `api/controllers/openapi/_models.py:1014` | 继承 `ServiceApi` + `access_ready: bool` / `api_rpm: int = 0` / `api_rph: int = 0` |
| `ServiceApiPatch` | `api/controllers/openapi/_models.py:1020` | `model_config = ConfigDict(extra="forbid")`；`enabled: bool`（PATCH 面只允许改开关） |

`extra="forbid"` 是契约面的关键约束：客户端多传字段直接 422，防止静默丢弃未知字段。

### 5.2 `_OpenApi` 与错误契约

- `api/controllers/openapi/__init__.py` · `_OpenApi` `+0`（第 234 行）：重写 `finish_document`（套 `describe_multipart_bodies`）、`error_code_for`（走 `OpenApiErrorFormatter`）、`implicit_error_codes`；`api = _OpenApi(bp)`（第 252 行）；`openapi_ns = Namespace`（第 265 行）。
- 模型注册（调用点行号实测）：`api/controllers/openapi/__init__.py:267`（`register_schema_models` 调用点，76 个请求模型）、`api/controllers/openapi/__init__.py:346`（`register_response_schema_models` 调用点，132 个响应模型）、`api/controllers/openapi/__init__.py:483`（`register_enum_models(openapi_ns, OpenApiErrorCode)` 调用点）；三个注册函数定义在 `api/controllers/common/schema.py:213`（`register_schema_models`）/ `api/controllers/common/schema.py:226`（`register_response_schema_models`）/ `api/controllers/common/schema.py:256`（`register_enum_models`）。
- 错误契约：`api/controllers/openapi/_errors.py` · `OpenApiErrorCode` `+53`（StrEnum，105 成员；`register_enum_models(openapi_ns, OpenApiErrorCode)` 第 483 行单独进 codegen，**线上 `ErrorBody.code` 保持开放字符串**以兼容旧客户端）、`api/controllers/openapi/_errors.py` · `ErrorBody` `+0`、`api/controllers/openapi/_errors.py` · `OpenApiErrorFormatter` `+0`、`api/controllers/openapi/_errors.py` · `refuse_invalid_request` `+0`（422 统一拒绝器）。
- 面级差异：openapi 表面错误类 88 个（`grep -cE '^class '` 实测），比 web（25）/console（28）多出的部分主要是契约化重发的 service_api 业务错误 + 流式/job 错误。

### 5.3 认证缝与失败分支

- **唯一认证缝**：`api/controllers/openapi/_contract.py` · `endpoint` `+0`（keyword-only 装饰器工厂）：`op`/`kind`/`requirements`/`query`/`body`/`returns`/`edition`/`context: AdmissionContext | None = "orm"`/`pat_policy`/`grant_scope`/`mcp` 一处处声明；docstring 定死顺序——「auth, then accepts, then returns」（认证 → 请求校验 → 响应序列化）；暴露 `view.__handler__`（裸 handler）与 `view.__spec__`（router 执行的 `EndpointSpec`）。`AdmissionContext = Literal["orm", "workspace", "app"]` 定义在 `api/controllers/openapi/auth/spec.py:23`（默认 `"orm"`）。
- 注入的 `Context` 数据类在 `api/controllers/openapi/auth/context.py` · `Context` `+44`：subject/session/view_args/request_id/trace_id + `pat_policy`/`grant_scopes`（`pat_policy=None` 表示该端点不开 PAT，admission 必须拒）；派生属性 `caller_identity` 是跨 application 边界传递的稳定身份值。
- **失败分支**：`RouteContractError`（`api/controllers/openapi/auth/context.py` · `RouteContractError` `+0`，`LookupError` 子类）——路由声明与 handler 读法不一致（读了 requirements 没加载的槽位 / 读错 caller 类型 / 要求路径参数但路由没有）；docstring 自认**故意从不捕获**——它只意味着端点接错线（装配期缺陷，不是运行时 4xx）。
- OAuth device SSO 端点另有一道面级准入门：`api/controllers/openapi/flask_admission.py`（全文件 32 行，唯一符号）· `api/controllers/openapi/flask_admission.py:17`（`oauth_device_sso_admission`）（使用方 `api/controllers/openapi/oauth_device_sso.py` 第 132/149/165/178 行的 4 条路由）：无有效 Enterprise 许可证 → 404 `NotFound`（不是 403，避免泄露功能存在）；注入 `DeviceRequestContext`（request_id + trace_id，trace_id 兜底取 `X-Trace-Id` 头）。
- 反框架头：`api/controllers/openapi/__init__.py:229`（`attach_anti_framing` 调用点，定义在 `api/libs/device_flow_security.py:7`）给该面**所有响应**加 `X-Frame-Options` + CSP 头（`after_request` + `headers.setdefault`；docstring 自认 CI invariant #4）；`api/controllers/openapi/__init__.py:231`（`attach_catalog` 调用点，定义在 `api/controllers/openapi/_catalog.py:221`）挂能力目录。

## 6. 跨表面错误处理注册点

**结论**：异常 → HTTP 的翻译分散在 3 类注册点，全局兜底只有一处（`ExternalApi` 构造时挂 5 个 handler），其余都是「面专属」的窄 handler。重实现时若漏掉全局兜底，未声明的异常会直接 500 HTML。

### 6.1 注册点对照

| 注册点 | 覆盖范围 | 内容 | 锚点 |
|---|---|---|---|
| `register_external_error_handlers` | 所有挂 `ExternalApi` 的表面（console/web/service_api/openapi） | 5 个 `api.errorhandler`：`HTTPException`（第 468 行）、`handle_value_error`（528）、`handle_quota_exceeded`（535）、`handle_plugin_runtime_error`（541）、`handle_general_exception`（555）兜底；可选 `ErrorBodyFormatter`（第 456 行 Protocol，`finalize(e, data, status_code)`）按面改写错误体 | `api/libs/external_api.py` · `register_external_error_handlers` `+0`（`ExternalApi.__init__` 第 619 行调用） |
| 面业务错误类 | 各面 4xx | console 28 / web 25 / common 27 / openapi 88 个类；openapi 面走 `OpenApiErrorFormatter` 出契约错误体 | `api/controllers/console/error.py` · `api/controllers/web/error.py` · `api/controllers/common/errors.py` · `api/controllers/openapi/_errors.py`（各 `^class` 计数实测） |
| 专用窄 handler | 单点 | `NoPermissionError`（第 200 行，`register_permission_error_handler` 内）、`register_credential_refresh_error_handler`（第 214 行）、moderation 循环（264，`register_moderation_error_handlers`） | `api/controllers/common/errors.py` · `register_permission_error_handler` `+0` / `api/controllers/common/errors.py:214`（`register_credential_refresh_error_handler`）/ `api/controllers/common/errors.py:264`（`register_moderation_error_handlers` 的循环注册） |

### 6.2 失败分支（错误处理层）

- 未声明异常 → `handle_general_exception`（第 555 行）→ 500；body 形状由该面的 `ErrorBodyFormatter` 决定（openapi 面是契约 `ErrorBody`，console 面是裸 dict）。
- console 面「新错误类提权」：`api/controllers/console/__init__.py` 第 108 行 `move_to_end` 把新错误类提到 handler 链前部，第 111/116/117 行 `document_error_handler`（`WorkflowRunArchiveInvalidMonthError`→400、`NotFoundError`→404）。
- 401 的 `WWW-Authenticate`：service_api 面 `register_auth_error_response` 显式带 `Bearer realm="api"`；console 面 401 不带（会话面），这是客户端区分「清 token」还是「清 passport」的依据。

## 7. 重实现检查清单

| 部件名 | 职责（不翻译代码） |
|---|---|
| 表面装配器（`ext_blueprints.init_app`） | 一次挂 11 个 bp；按开关与 URL 前缀决定挂载；MCP 共享前缀例外须保留 |
| 面 `__init__.py`（4 份） | 建 Blueprint + ExternalApi + 注册路由模块；面级差异（错误文档化、401 WWW-Authenticate、RBAC handler）挂在这里 |
| 全局错误兜底（`register_external_error_handlers`） | 5 个 handler 覆盖 HTTP/ValueError/配额/插件/未知异常；`ErrorBodyFormatter` 按面定制错误体 |
| 面 wraps（4 份） | 身份/许可/载荷校验装饰器栈；console 49 行级顶层定义、web 7、service_api 18、common 3 |
| 会话注入（`with_session`） | 请求级 SQLAlchemy 会话；写处理器 commit/rollback，读处理器可 `write=False` |
| 单飞令牌缓存（`fetch_token_with_single_flight`） | Redis 锁防并发穿透；每请求 ≤1 次 DB 读是硬不变量 |
| SSE 分帧器（`compact_generate_response`） | 迭代器 → `text/event-stream` + `X-Accel-Buffering: no`；Mapping → 200 JSON |
| 契约流切换器（`answers_stream_or_job`） | 按 `X-Dify-Stream-Result` 头切 SSE / 后台 job；job 字段 422 时 `loc` 指向头名；幂等键重放返首 job |
| 认证缝（`endpoint`） | openapi 面唯一认证入口：auth→校验→序列化三步固定；`context` 族 `orm`/`workspace`/`app`，声明与 handler 读法不符即 `RouteContractError`（不捕获）；OAuth device SSO 另设 404 门 |
| 错误契约（`OpenApiErrorCode` + `ErrorBody`） | 105 枚举成员进 codegen；线上 `code` 保持开放字符串兼容旧客户端 |
| 前端契约生成（`packages/contracts`） | Swagger → oRPC 契约；console 69 条目 / web 4 文件；手写 SSO/企业契约合并 |
| 前端恢复链（`base.ts`） | 401 刷新重发 / 403 跳 SSO；webapp 清 passport 与 console 跳登录互不串用 |
| inner_api 面 Agent Call 错误契约（`inner_api/agent/errors.py`） | 13 个 `BaseHTTPException` 子类：`InvalidAgentRequestError`、`AgentFileTenantNotFoundHttpError`、`AgentLLMModelNotFoundHttpError`、`AgentLLMQuotaExceededHttpError`、`AgentToolCredentialInvalidHttpError`、`AgentToolParametersInvalidHttpError` 等，供 dify-agent 后端错误 → HTTP 翻译 |

## 8. 本篇覆盖的完整性核销项

- ✅ 后端 4 表面路由注册与面级装配差异（§1，含 OPENAPI_ENABLED 开关、MCP 例外、RBAC 动态路由、许可证门控）。
- ✅ 控制器 → 装饰器 → service 三层调用链，含 4 面装饰器栈对照与每道闸门失败分支（§2）。
- ✅ SSE 两族分帧器 + 前端流消费 + 事件表 + 心跳例外（§3，对照表 7 行实测条件）。
- ✅ oRPC 契约生成链 + 客户端入口 + 使用约束 + 401/403 恢复链（§4）。
- ✅ `controllers/openapi/` 契约模型（`_models.py` 4 符号 + 行号）、`_OpenApi`、`_errors.py` 错误契约、准入门（§5）。
- ✅ 跨表面错误处理 3 类注册点 + 全局兜底 + 面级例外（§6）。
- **未覆盖**（交后续篇）：`ext_application_services.py` 服务层内部装配（→ 06 篇）；`streaming_utils.py` 事件表全量 27 事件的逐事件语义（→ 02/06 篇）；前端 TanStack Query 缓存策略（→ 09 篇前端 Web 结构）。

## 9. 后续篇索引

- 02 后端架构总览（服务层与扩展装配全景）
- 06 控制器与 Service 层（`application_services` 与各 service 实现）
- 09 前端 Web 结构（`web/` 目录、路由与 TanStack Query）
- 10 dify-agent 独立 Agent 后端（与 4 表面的边界）
