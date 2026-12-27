# 18 专题：CLI 命令行工具

> 锚点基准：`main` `84137541`。覆盖：difyctl 架构、命令树、插件机制、配置与会话、认证流程。不展开：API 客户端（→ 07）、前端构建（→ 09）、技能安装（→ 01/10）、发布脚本（非源码阅读范围）。

## 快速摘要

`difyctl` 是一个用 TypeScript 写的、面向 Dify 后端的命令行工具，跑在 Node.js 上，命令实现在 `cli/src/commands/` 里。它把「命令」和「服务端操作」两套东西合并成一颗命令树：本地静态命令靠 `cli/src/commands/tree.generated.ts` 生成，服务端操作靠运行时从 `/openapi/v1/_catalog` 拉目录动态并入。核心执行链路是 `main.ts` 的 `main` → 插件服务 `commands.run()` → `runPipeline`：先剥全局标志（`global-flags`），再把余下参数交给 `argv` 解析器 `parseArgv`，然后在合并后的命令树上解析命令（`registry.resolveCommand`），命中后走 `finalize` 校验输入，最后执行对应命令类的 `run`，返回值按 `io`/`output` 规则打印成 JSON 或文本，进程退出码由错误码决定（0 成功 / 1 通用 / 2 用法 / 4 认证 / 6 目录 / 7 限流）。本文按「入口 → 解析 → 插件注册 → 具体命令 → API 调用 → 输出/错误」主链路展开。

## CLI 架构全景

```mermaid
flowchart TD
  A["cli/src/main.ts · main+0<br/>入口"] --> B["cli/src/plugins/base.ts · BASE_PLUGINS+0<br/>九大插件依赖图"]
  B --> C["cli/src/plugins/commands/index.ts · runPipeline+0<br/>命令调度主链路"]
  C --> D["cli/src/plugins/global-flags/index.ts · globalFlags+0<br/>先剥 --verbose/--json"]
  D --> E["cli/src/plugins/argv/parse.ts · parseArgv+0<br/>解析 flags + positional"]
  E --> F["cli/src/plugins/commands/registry.ts · resolveCommand+0<br/>命令树解析命令"]
  F --> G{静态命令还是服务端操作?}
  G -- 静态命令 --> H["cli/src/commands/tree.generated.ts · tree.generated.ts:16<br/>10 个叶子命令"]
  G -- 服务端操作 --> I["cli/src/plugins/commands/index.ts · fromOps+0<br/>拉 /openapi/v1/_catalog"]
  H --> J["cli/src/plugins/commands/command.ts · Command.finalize+0<br/>Zod 校验输入"]
  I --> J
  J --> K["各命令类 run(input, ctx)<br/>ctx.get 读插件服务"]
  K --> L["cli/src/plugins/io/index.ts · io+0<br/>打印 JSON/文本"]
  K --> M["cli/src/errors/envelope.ts · printEnvelope+0<br/>出错包信封"]
```

主链路判定路径：`main` 构造 `Context` → `commands.run()` 进 `runPipeline` → 先剥全局标志、再 `parseArgv`、再在合并树上 `resolveCommand`；静态命令直接落到 `tree.generated.ts` 的叶子，服务端操作要先 `fromOps` 拉目录（未登录则返回空、不打 API）。两种来源都汇入 `Command.finalize` 做输入校验，然后跑命令的 `run`。`--help`/`--full`/`--all` 这类帮助与内省请求在 `discover` 分支里被截走，不进 `run`。

## 目录结构

```
cli/
  src/
    main.ts                  ← 入口：Context + runPipeline（main.ts · main+0）
    commands/                ← 10 个叶子命令（注册表按 **/index.ts 自动发现）
      login/index.ts         ← 设备授权码登录（Login+0，def 81）
      logout/index.ts        ← 撤销 token + 清除会话（Logout+0，def 12）
      version/index.ts       ← 客户端版本 + 服务端版本探测（Version+0，def 17）
      get/config/index.ts    ← 读本地配置（ConfigGet+0，def 8）
      set/config/index.ts    ← 写本地配置（ConfigSet+0，def 8）
      unset/config/index.ts  ← 删本地配置键（ConfigUnset+0，def 8）
      use/workspace/index.ts ← 切换默认工作区（WorkspaceUse+0，def 22）
      refresh/cache/index.ts ← 清理缓存目录（CacheRefresh+0，def 9）
      delete/cache/index.ts  ← 删缓存目录别名（CacheClear+0，def 8）
      install/skills/index.ts← 技能安装到本地技能根（SkillsInstall+0，def 22）
    plugins/                 ← 九大基础设施插件（cli/src/plugins/base.ts · BASE_PLUGINS+0）
      base.ts                ← BASE_PLUGINS + CommandContext 类型
      commands/              ← 命令框架（Command、registry、help、describe、examples、text）
      argv/                  ← 参数解析 parseArgv + zod finalize
      config/                ← 本地 YAML 配置（http.timeout 唯一键）
      session/               ← 登录会话（SavedLogin + login.yml）
      token/                 ← OS keyring + 文件回退（tokens.yml）
      catalog/               ← 服务端操作目录（kind/bind/pins）
      http/                  ← 请求发送（含 auth、超时、重试）
      ops/                   ← 目录操作（command、pins、tree）
      global-flags/          ← 全局标志 --verbose/--json
      env/ config/ io/ output/ ← 环境变量 / 配置 / 输入输出 / 输出模式
    auth/                    ← 设备授权码轮询（device-flow.ts）
    errors/                  ← 错误码/退出码/信封（codes.ts、base.ts、envelope.ts）
    version/info.ts          ← 编译期版本信息
    store/                   ← 本地文件存取（local-file.ts、dir.ts）
```

## 逐步说明

### 步骤 1：入口与插件上下文

`cli/src/main.ts` 的 `main(args, overrides, ctx)` 是唯一入口。它先 `ctx.get(io)` 拿到输出通道，读全局 `verbose` 标志，然后调 `(await ctx.get(commands)).run()`；整个命令体如果抛错，在 catch 里交给 `printEnvelope` 包成信封；`finally` 里按逆序执行所有 `ctx.deferred` 的清理函数（注释明确「清理绝不掩盖命令结果」，见 `cli/src/main.ts:9`）。`Context`（`cli/src/kernel/context.ts` · `Context+0`）负责插件依赖注入与 `defer` 清理注册；`definePlugin`（`cli/src/kernel/plugin.ts` · `definePlugin+0`）定义插件并声明其 `needs`。

### 步骤 2：插件注册（BASE_PLUGINS）

`cli/src/plugins/base.ts` 的 `BASE_PLUGINS = [globalFlags, env, config, session, token, catalog, http, ops, io]`（`BASE_PLUGINS+0`）是九大基础设施插件的编译期白名单，顺序即依赖声明。注释点明：`needs` 是「编译期允许清单，不是加载清单」——某个插件只有在被 `ctx.get(...)` 真正请求时才 build，所以命令框架与 argv 解析器是唯一被直接 import 的模块，其余插件一律经 `ctx.get` 访问。

### 步骤 3：命令调度主链路 runPipeline

`cli/src/plugins/commands/index.ts` 的 `runPipeline(tree, ctx)` 是调度核心，逐段分解：

1. 取 `globalFlags` 的 `rest`（即剥掉 `--verbose`/`--json` 后剩下的 argv）。若 argv 为空，直接打印 `pointer()` 帮助文档并返回成功（`runPipeline+0`）。
2. 用 `isWord` 把不以 `-` 开头的 token 挑成 `words`；`words[0] === 'help'` 或 argv 含 `--help`/`-h` 或 words 为空 → `wantsHelp = true`。
3. 命令命中且是 help 请求但多余词超过 positional 数 → 走 `discover`（`--full` 逐个打印描述、`--all` 含隐藏命令）。
4. 命中且要 help → `descriptorView(await Ctor.help(...))` 打印命令描述。
5. 否则 `parseArgv(rest, {positional, schema})` 解析输入，`new Ctor().run(Ctor.finalize(input, resolved.path), ctx)` 执行命令；返回值若是 `Outcome` 则打印其 body 并返回 `out.code`；`undefined` 返回成功；其它可打印值经 `streams.document(out)` 打印。

### 步骤 4：参数解析与输入校验

`cli/src/plugins/argv/parse.ts` 的 `parseArgv` 按 Zig 风格解析：`--` 之后全进 rest；`-x` 这类短划线开头但 schema 没认的属性 → `unknown flag "-x"`；布尔值出现即 true；需要值却后面没有 → `flag "<token>" needs a value`；positional 名取不到 → `unexpected argument`（`parseArgv+0`，各分支在 `cli/src/plugins/argv/parse.ts` `parseArgv+0` 函数体内）。`partitionArgv`（`cli/src/plugins/argv/parse.ts` · `partitionArgv+0`）在 `globalFlags` 插件里被调用，把全局标志从命令参数里提前剥出。

输入校验在 `cli/src/plugins/commands/command.ts` 的 `finalize`：先 `assertValidInput`（`validateInput` 出错 → `ErrorCode.InputInvalid`，提示 `run difyctl help <command>`，带字段与 schema，见 `assertValidInput+0`），再 `this.input.safeParse`；失败 → `ErrorCode.Unknown` 且把 zod issues 用 `'; '` 连接（注释「parseArgv 只做类型强转，声明的默认值归 zod 管」，见 `Command.finalize+0`）。

### 步骤 5：命令解析与目录合并

`cli/src/plugins/commands/registry.ts` 的 `resolveCommand` 在 `tree.generated.ts` 的静态命令树上按路径解析；`mergeTrees`（`cli/src/plugins/commands/registry.ts:99`）把静态命令树与 `fromOps` 拉到的服务端操作树合并。`cli/src/plugins/commands/index.ts` 的 `resolveWithOps` 是合并决策者：静态命中即返回；未登录且非 help → 走 `unlessStaticTypo(tree, loggedOut)` 返回 `not_logged_in` 错误；否则 `fromOps(...)` 拉服务端目录再 `mergeTrees`。`fromOps` 里若未登录只 `streams.notice(NO_SERVER_NOTICE)` 并返回 `{}`（不打 API），拉取抛错则 notice `could not list server operations: …`（`cli/src/plugins/commands/index.ts:84`）。帮助搜索总命中数为 0 时 notice `nothing matched; run difyctl help for the map`。`unknownCommand` 抛出 `ErrorCode.UsageInvalidFlag` + `unknown command: ...`（`unknownCommand+0`）。

### 步骤 6：服务端操作目录 catalog

`cli/src/plugins/catalog/index.ts` 的 `catalog` 插件在登录态下从 `GET /openapi/v1/_catalog`（`cli/src/plugins/catalog/types.ts` 的 `CATALOG_PATH`）拉取服务端操作描述，按 host 用 `cachePath`（`cachePath+0`）缓存在 `DIFY_CONFIG_DIR` 下的 catalog 目录里，`fingerprintOf`（`fingerprintOf+0`）做内容指纹。`cli/src/plugins/catalog/types.ts` 的 `CATALOG_OP_SCHEMA` 对 kind/bind/effect 刻意放开——未知值被视为「向前兼容契约」而非解析错误（`parseCatalog+0`）。缓存不可读时 notice `ignoring unreadable catalog cache `，`DIFY_CACHE_DIR` 已废弃（消息明说「catalog 缓存跟随 DIFY_CONFIG_DIR」）。

### 步骤 7：认证流程（设备授权码）

`cli/src/commands/login/index.ts` 的 `Login.run` 走设备授权码流程。登录 schema 有六个默认 false 的布尔开关：`no_browser`（不打浏览器、打印 URL+code）、`no_keyring`（token 存文件而非 keyring）、`insecure`（跳过 TLS 校验、允许 http://）、`no_wait`（打印 URL+code、存 pending 后直接退出）、`resume`（对 `--no-wait` 起的登录查一次状态）、`force`（即使旧登录仍可用也重开一个新登录）；`server` 是必填、无默认（`cli/src/commands/login/index.ts` `Login+0`，schema 在函数体 `const INPUT` 里）。轮询逻辑在 `cli/src/auth/device-flow.ts`：`awaitAuthorization` 里 `code.interval > 0 ? interval*1000 : DEFAULT_INTERVAL_MS`（5 秒），`slow_down` 时 `interval = min(interval*2, MAX_INTERVAL_MS)`（60 秒上限）；`pollWithRetry` 对 `retry_5xx` 做指数退避，初值 1 秒、上限 16 秒、最多 5 次；`settle` 把轮询结果归一成成功/过期/拒绝/被取代（`awaitAuthorization+0`、`pollWithRetry+0`、`settle+0`）。成功后 `save`（`cli/src/commands/login/index.ts` · `save+0`）把 `Pending` 转成 `SavedLogin` 并写 `login.yml` + token。

### 步骤 8：配置与会话存储

`cli/src/plugins/config/index.ts` 的 `config` 插件管理 `config.yml`，唯一合法键是 `http.timeout`（`cli/src/plugins/config/index.ts:20`），默认 **30000ms**（`CONFIG_SCHEMA+0` 里的 `z.number().int().positive().default(30_000)`）；`requireConfigKey` 对未知键抛 `ConfigInvalidKey` + `unknown config key`（`requireConfigKey+0`）。`cli/src/plugins/session/index.ts` 的 `session` 插件读写 `login.yml`（`session+0`）；`cli/src/plugins/token/index.ts` 的 `token` 插件管理 `tokens.yml` + OS keyring（`token+0`）。配置目录由 `cli/src/store/dir.ts` 的 `resolveConfigDir` 决定：`DIFY_CONFIG_DIR` 非空即覆盖，否则取平台默认配置目录（`resolveConfigDir+0`）。

### 步骤 9：环境变量与输出

`cli/src/plugins/env/index.ts` 的 `ENV` 表列全部环境变量名：`DIFY_SERVER`、`DIFY_TOKEN`、`DIFY_WORKSPACE_ID`、`DIFY_CONFIG_DIR`、`DIFY_OUTPUT`、`DIFY_CACHE_DIR`（注释「不再读取，仅说明」）、`DIFY_HOST`（注释「difyctl v1 时代的名字，现为 DIFY_SERVER」）（`ENV+0`）。`validateServer` 要求 URL scheme 必须是 `http:`/`https:`/`http+unix:`（`validateServer+0`）；`DIFY_TOKEN` 设了却没 `DIFY_SERVER` → 报错（`env+0`）。输出模式在 `cli/src/plugins/output/index.ts` 的 `output`：`--json` 强制 JSON；否则 `DIFY_OUTPUT` 环境变量在合法模式表内才生效；都不是则按终端 `isTTY` 决定——终端文本、管道 JSON（`output+0`，逻辑见 `forced`/`fromTTY`）。

## 调用链

| 层 | 符号 | 位置 | 说明 |
|----|------|------|------|
| 入口 | `main` | `cli/src/main.ts:9` `export async function main(` | Context 构建 + runPipeline + 错误信封 |
| 插件注册 | `BASE_PLUGINS` | `cli/src/plugins/base.ts` · `BASE_PLUGINS+0` | 九大基础设施插件白名单 |
| 调度 | `runPipeline` | `cli/src/plugins/commands/index.ts` · `runPipeline+0` | 剥全局标志 → 解析 → 解析命令 → run |
| 解析 | `parseArgv` | `cli/src/plugins/argv/parse.ts` · `parseArgv+0` | flags + positional 解析 |
| 命令解析 | `resolveCommand` | `cli/src/plugins/commands/registry.ts` · `resolveCommand+0` | 静态树 + 服务端树合并解析 |
| 校验 | `Command.finalize` | `cli/src/plugins/commands/command.ts` · `Command.finalize+0` | Zod 校验 + 默认值 |
| 认证 | `awaitAuthorization` | `cli/src/auth/device-flow.ts` · `awaitAuthorization+0` | 设备授权码轮询 |
| 配置 | `CONFIG_SCHEMA` | `cli/src/plugins/config/index.ts` · `CONFIG_SCHEMA+0` | `http.timeout` 默认 30s |
| 会话 | `session` | `cli/src/plugins/session/index.ts` · `session+0` | SavedLogin + login.yml |
| 目录 | `catalog` | `cli/src/plugins/catalog/index.ts` · `catalog+0` | 服务端操作目录缓存 |

## 生产条件 → 可观察结果

下表写实测/代码真值：默认值、超时、环境变量名、退出码、文件权限，取代码行号。

| 生产条件 | 可观察结果（代码真值） | 代码落点 |
|----------|------------------------|----------|
| `http.timeout` 未在 config.yml 配置 | 默认 **30000ms**（30 秒），必须正整数；这是「响应头到达」的期限，不是整个响应体的期限 | `cli/src/plugins/config/index.ts` `CONFIG_SCHEMA+0`（`z.default(30_000)`）；`cli/src/plugins/http/index.ts` `http+0`（`:204` 读、`:227` 超时消息 `` `${method} ${url} timed out after ${timeoutMs}ms` ``） |
| 设备授权码轮询基础间隔 | `code.interval > 0 ? interval*1000 : DEFAULT_INTERVAL_MS`，`DEFAULT_INTERVAL_MS = 5000ms`；慢速时翻倍，封顶 `MAX_INTERVAL_MS = 60000ms` | `cli/src/auth/device-flow.ts` `awaitAuthorization+0`（`DEFAULT_INTERVAL_MS` :7、`MAX_INTERVAL_MS` :8） |
| 轮询遇 `retry_5xx` 重试 | 最多 `POLL_RETRY_ATTEMPTS = 5` 次；指数退避初值 `POLL_RETRY_INITIAL_MS = 1000ms`、封顶 `POLL_RETRY_CAP_MS = 16000ms`；耗尽返回 `{status:'retry_5xx'}` → `ServerError` | `cli/src/auth/device-flow.ts` `pollWithRetry+0`（`POLL_RETRY_INITIAL_MS` :10、`POLL_RETRY_CAP_MS` :11） |
| 未登录 / token 失效 | `not_logged_in` / `auth_expired` → 退出码 **4**（Auth）；提示 `run difyctl help login` | `cli/src/errors/codes.ts` `ExitCode+0`（`:24-30`）；`cli/src/errors/base.ts` `notLoggedIn+0` |
| 未知命令 / 参数校验失败 | `usage_invalid_flag` / `input_invalid` → 退出码 **2**（Usage）；消息 `unknown command: ...` / `invalid input for "<command>"` | `cli/src/errors/codes.ts` `ExitCode+0`；`cli/src/plugins/commands/index.ts` `unknownCommand+0`；`cli/src/plugins/commands/command.ts` `assertValidInput+0` |
| 网络/服务端错误 | `network_connection` / `server_error` → 退出码 **1**（Generic）；`rate_limited` → 退出码 **7**（RateLimited，与硬失败区分以便重试） | `cli/src/errors/codes.ts` `ExitCode+0`（`:22-30`）与 `exitFor+0` |
| `DIFY_SERVER` 不合法 | scheme 非 `http:`/`https:`/`http+unix:` → 报 `DIFY_SERVER must use http, https, or http+unix, got "<v>"` | `cli/src/plugins/env/index.ts` `validateServer+0` |
| `DIFY_TOKEN` 设了没 `DIFY_SERVER` | 报 `DIFY_TOKEN requires DIFY_SERVER to be set`，hint 提示 `DIFY_HOST was renamed to DIFY_SERVER` | `cli/src/plugins/env/index.ts` `env+0` |
| 全局标志默认值 | `--verbose` 默认 **false**、`--json` 默认 **false** | `cli/src/plugins/global-flags/index.ts` `GLOBAL_INPUT+0`（`z.boolean().default(false)`） |
| 终端 vs 管道输出 | 终端（isTTY）→ 文本；管道 → JSON；`--json` 强制 JSON；`DIFY_OUTPUT` 在合法模式表内才生效 | `cli/src/plugins/output/index.ts` `output+0`（`OutputMode` :8、`forced`/`fromTTY`） |
| 配置/会话/令牌文件权限 | 配置文件 `FILE_PERM = 0o600`、目录 `DIR_PERM = 0o700` | `cli/src/store/dir.ts` `resolveConfigDir+0` |
| 配置目录覆盖 | `DIFY_CONFIG_DIR` 非空即覆盖平台默认；`DIFY_CACHE_DIR` 已废弃（catalog 缓存跟随 DIFY_CONFIG_DIR） | `cli/src/store/dir.ts` `resolveConfigDir+0`；`cli/src/plugins/catalog/index.ts` `catalog+0`（`:21` 废弃提示） |
| 服务端版本探测 | `GET /openapi/v1/_version`，路径常量 `SERVER_VERSION_PATH` | `cli/src/commands/version/index.ts` `SERVER_VERSION_PATH+0` |
| 登录默认开关 | `server` 必填无默认；`no_browser`/`no_keyring`/`insecure`/`no_wait`/`resume`/`force` 均默认 **false** | `cli/src/commands/login/index.ts` `Login+0`（schema 在 `const INPUT`，`:6-41`） |

## 失败分支

### 1. 未登录 / token 失效（登录门）

- **触发条件**：执行一个需要登录的命令或服务端操作，但 `login.yml` 无有效登录，或已保存的 token 被服务端拒绝。
- **代码落点**：`cli/src/plugins/commands/index.ts` `resolveWithOps` 未登录且非 help → `unlessStaticTypo(tree, loggedOut)`；`loggedOut` 抛 `ErrorCode.NotLoggedIn`，消息 `not_logged_in`（见 `cli/src/plugins/commands/index.ts` `resolveWithOps+0`）。服务端拒绝时 `cli/src/errors/base.ts` `LOGIN_REJECTED_HINT` 明说「这个登录过期、被登出、或被更新的登录取代」。
- **可观察现象**：退出码 **4**；提示 `run difyctl help login`；若正在等设备轮询，`--no-wait` 起的登录用 `resume` 查会看到 `pending`。
- **排查建议**：跑 `difyctl login` 重登；若多进程共享同一配置目录，先确认是不是别的进程刚替换了登录（`LOGIN_REJECTED_HINT` 提示「换配置目录的另一个 difyctl 可能取代了它」），必要时重试一次。

### 2. 命令不存在（静态树未命中）

- **触发条件**：输入的命令词在 `tree.generated.ts` 静态树和 `fromOps` 拉到的服务端操作里都找不到，也不是 `help` 前缀。
- **代码落点**：`cli/src/plugins/commands/index.ts` `unknownCommand` 抛 `ErrorCode.UsageInvalidFlag` + `unknown command: <words>`（`unknownCommand+0`）；`cli/src/plugins/commands/registry.ts` `findSuggestions` 做最近命令建议（`findSuggestions+0`）。
- **可观察现象**：退出码 **2**；stderr 打 `unknown command: ...`，可能带 `did you mean ...` 建议。
- **排查建议**：跑 `difyctl help` 看地图；若新加的本地命令不出现，多半是没跑 `pnpm tree:gen` 重新生成 `tree.generated.ts`（`cli/src/commands/tree.generated.ts:16` 头部注释：用 `pnpm tree:gen` 重新生成，CI 用 `pnpm tree:check` 门禁漂移）。

### 3. 参数校验失败（InputInvalid）

- **触发条件**：`finalize` 或 `parseArgv` 发现类型/必填/未知标志问题，如 `server` 缺失、`--key=value` 值类型不对、未知 flag。
- **代码落点**：`cli/src/plugins/commands/command.ts` `finalize`（`Command.finalize+0`）与 `assertValidInput`（`assertValidInput+0`）；`cli/src/plugins/argv/parse.ts` `parseArgv+0`（`:102` `unknown flag "-x"`、`:118` `flag "<token>" needs a value`、`:125` `unexpected argument`）。
- **可观察现象**：退出码 **2**；消息 `invalid input for "<command>"` + `run difyctl help <command>`，或 `unknown flag`/`needs a value`。
- **排查建议**：`difyctl help <command>` 看该命令的 `input` schema（`--help` 打印的 `input` 就是校验 schema）。

### 4. 网络失败 / 超时

- **触发条件**：服务器不可达、连接被拒、或响应头在 `http.timeout` 期限内没到达。
- **代码落点**：`cli/src/plugins/http/index.ts` `http+0`（`:204` 读 timeout、`:227` 抛 `` `${method} ${url} timed out after ${timeoutMs}ms` ``）；错误码 `network_connection` → 退出码 **1**。
- **可观察现象**：退出码 **1**；超时消息带毫秒数（默认 30000ms）；`DIFY_OUTPUT` 或 `--verbose` 时可能带原始响应。
- **排查建议**：确认 `DIFY_SERVER` 指向可达的服务器；`curl <DIFY_SERVER>/openapi/v1/_version` 测连通性；需要更长的响应头等待就改 `config.yml` 的 `http.timeout`（唯一合法键，正整数，见 `cli/src/plugins/config/index.ts:20`）。

### 5. 版本守卫 / 登录被取代（AuthExpired）

- **触发条件**：设备授权码流程里出现 `slow_down`、`expired`、`denied`、`superseded`，或已保存登录被服务端判过期。
- **代码落点**：`cli/src/auth/device-flow.ts` `settle`（`settle+0`）——`expired` → `auth_expired` + `code expired before authorization`；`denied` → `access_denied` + `authorization denied`；`superseded` → `auth_expired` + `SUPERSEDED_MESSAGE`（「另一个登录取代了它，什么都没保存」）。
- **可观察现象**：退出码 **4**；消息区分「过期」「拒绝」「被取代」三态；`--no-wait` 起的登录返回后 `resume` 看到 `pending` 直到用户批准。
- **排查建议**：`slow_down` 时进程会自动把轮询间隔翻倍直到 60s 上限（`awaitAuthorization+0`），不必手工处理；`expired`/`denied` 需重新发起 `difyctl login`；`superseded` 说明别的进程替你把登录换掉了，确认是否是你本意。

## 重实现检查清单

从零重写一个行为等价的 `difyctl` 时，逐条核对：

- [ ] 入口 `main` 构造 `Context`（插件依赖注入 + `defer` 清理），整个命令体包 try/catch → `printEnvelope`，`finally` 逆序执行清理（`cli/src/main.ts:9`）。
- [ ] `BASE_PLUGINS` 白名单含 `globalFlags, env, config, session, token, catalog, http, ops, io`，`needs` 只是编译期允许清单、非加载清单（`cli/src/plugins/base.ts` `BASE_PLUGINS+0`）。
- [ ] `runPipeline` 处理空 argv（打印 pointer）、help 前缀、`--full`/`--all` 内省、命令命中后的 `finalize+run`（`cli/src/plugins/commands/index.ts` `runPipeline+0`）。
- [ ] 全局标志先剥：`--verbose`/`--json` 走 `globalFlags`，命令只看到 `rest`（`cli/src/plugins/global-flags/index.ts` `globalFlags+0`）。
- [ ] `parseArgv` 处理 `--` 结束符、`-x` 未知 flag、布尔无值、需要值缺值、positional 越界；`finalize` 里 zod 管默认值（`cli/src/plugins/argv/parse.ts` `parseArgv+0`；`cli/src/plugins/commands/command.ts` `Command.finalize+0`）。
- [ ] 命令树合并静态 `tree.generated.ts` 与运行时服务端目录（`cli/src/plugins/commands/index.ts` `resolveWithOps+0`、`cli/src/plugins/commands/index.ts:84`；`cli/src/plugins/commands/registry.ts` `resolveCommand+0`、`cli/src/plugins/commands/registry.ts:99`）。
- [ ] 服务端目录 `GET /openapi/v1/_catalog`，缓存在 `DIFY_CONFIG_DIR` 下，`DIFY_CACHE_DIR` 废弃；未知 kind/bind/effect 不报错（`cli/src/plugins/catalog/index.ts` `catalog+0`；`cli/src/plugins/catalog/types.ts` `parseCatalog+0`）。
- [ ] 设备授权码：`code.interval` 或 5000ms 基础间隔、slow_down 翻倍封顶 60s、`retry_5xx` 退避 1s→16s 最多 5 次、settle 归一四态（`cli/src/auth/device-flow.ts` `awaitAuthorization+0`、`pollWithRetry+0`、`settle+0`）。
- [ ] 配置 `config.yml` 唯一键 `http.timeout` 默认 30000ms，未知键报 `ConfigInvalidKey`（`cli/src/plugins/config/index.ts` `CONFIG_SCHEMA+0`、`requireConfigKey+0`）。
- [ ] 环境变量表与校验：`DIFY_SERVER`/`DIFY_TOKEN`/`DIFY_WORKSPACE_ID`/`DIFY_CONFIG_DIR`/`DIFY_OUTPUT`/`DIFY_HOST`；scheme 白名单 `http:`/`https:`/`http+unix:`；`DIFY_TOKEN` 无 `DIFY_SERVER` 报错（`cli/src/plugins/env/index.ts` `ENV+0`、`validateServer+0`、`env+0`）。
- [ ] 输出模式：终端文本 / 管道 JSON / `--json` 强制 / `DIFY_OUTPUT` 合法值才生效（`cli/src/plugins/output/index.ts` `output+0`）。
- [ ] 退出码映射：`not_logged_in`/`auth_expired`/`access_denied`→4，`usage_*`/`input_invalid`/`config_invalid_*`→2，`catalog_unavailable`/`unknown_op`→6，`rate_limited`→7，`network_connection`/`server_error`/`keyring_unavailable`/`skill_missing`/`unknown`→1（`cli/src/errors/codes.ts` `ExitCode+0`、`exitFor+0`）。
- [ ] 十个叶子命令覆盖登录/登出/版本/配置读写删/工作区切换/缓存刷新删除/技能安装，注册表按 `**/index.ts` 自动发现、`_` 前缀目录排除（`cli/src/commands/AGENTS.md`）。

## 完整性核销

### 本篇覆盖

| 能力 | 说明 | 关键锚点 |
|------|------|----------|
| CLI 架构与命令树 | 入口、插件机制、静态+服务端命令合并、调度主链路 | `cli/src/main.ts:9`；`cli/src/plugins/commands/index.ts` `runPipeline+0` |
| 参数解析与输入校验 | argv 解析、zod 校验、默认值、错误提示 | `cli/src/plugins/argv/parse.ts` `parseArgv+0`；`cli/src/plugins/commands/command.ts` `Command.finalize+0` |
| 认证流程 | 设备授权码轮询、登录/登出、token 与会话存储 | `cli/src/auth/device-flow.ts` `awaitAuthorization+0`；`cli/src/commands/login/index.ts` `Login+0` |
| 配置与会话 | config.yml、login.yml、tokens.yml、keyring、目录权限 | `cli/src/plugins/config/index.ts` `CONFIG_SCHEMA+0`；`cli/src/store/dir.ts` `resolveConfigDir+0` |
| 服务端操作目录 | catalog 拉取与缓存、未知值向前兼容 | `cli/src/plugins/catalog/index.ts` `catalog+0` |
| 错误与退出码 | 错误码表、退出码映射、错误信封 | `cli/src/errors/codes.ts` `ExitCode+0`；`cli/src/errors/envelope.ts` `printEnvelope+0` |
| 环境变量与输出模式 | 全部环境变量名、scheme 校验、终端/管道/`--json` 输出 | `cli/src/plugins/env/index.ts` `ENV+0`；`cli/src/plugins/output/index.ts` `output+0` |
| 十个叶子命令 | login/logout/version/config get/set/unset/use workspace/refresh cache/delete cache/install skills | `cli/src/commands/tree.generated.ts:16` |

### 本篇不覆盖

| 内容 | 去哪 |
|------|------|
| Dify 后端运行时如何实现被 CLI 调用的 API | → 05（详细逐步说明-主链路拆解）、→ 07（API 与接口设计） |
| Web 前端 / 各 packages 前端包 | → 09（前端 Web 结构）、→ 20（packages 共享前端包） |
| Skill 开发/发布 | → 01（阅读指南·技能篇）+ 10（dify-agent 侧技能层） |
| 发布/安装脚本（install-r2/release-*） | 非源码阅读范围（见 `cli/scripts/`） |
| Mock 服务器（测试用） | `cli/test/fixtures/dify-mock/`（行为测试基础设施） |
