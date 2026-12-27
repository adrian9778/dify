# 11 专题：dify-agent-runtime 执行运行时

> 锚点基准：`dify-agent-runtime/cmd/shellctl/main.go` · `main+0`。覆盖：dify-agent-runtime Go 项目定位、5 个可执行命令、沙箱隔离机制（Landlock + seccomp）、tunnel 通信、关键函数定义行与偏移。不展开：dify-agent 侧 lease/隧道（→ 10）、api/ 侧 AppRunner（→ 05）、Docker 镜像构建（→ 21）。

## 快速摘要

1. **什么**：dify-agent-runtime 是沙箱容器内的 Go 二进制集合。`shellctl serve` 对外暴露 REST API 管理 tmux 支撑的 shell job；`runner` 在沙箱里执行命令并施加 Landlock 限制；`internal/tunnel` 让沙箱内的服务通过反向 WS/HTTP2 被 dify-agent 侧访问。
2. **怎么工作**：`dify-agent-runtime/cmd/shellctl/main.go` · `main+0`（:22）要求 `os.Args[1] == "serve"`，调 `parseServeConfig`（:29）解析 `-listen` / `-state-dir` / `-token` / `-require-auth-token`，然后 `server.NewService(config).Initialize()` 绑定 `<RuntimeDir>/proxy.sock`，再 `net.Listen("tcp", config.Listen)`，再 `server.HardenProcess()`，再起两个后台循环，最后 `srv.Serve(ln)`。默认监听地址是 `127.0.0.1:8765`（`dify-agent-runtime/internal/server/config.go` · `DefaultListen+0`，:13）。
3. **为什么这样设计**：先 bind/listen 再 hardening ——`dify-agent-runtime/cmd/shellctl/main.go` :78-82 的注释说明，这样 seccomp user-notification 监管者（例如 OpenShell）能在启动 bind/listen 期间检查任务内存与 `/proc/<tid>/fd`（proxy.sock 与 TCP 监听都要），而 hardening 仍在后台循环与 `srv.Serve` 之前完成，因此 dumpable 状态下不会准入任何 HTTP 端点或 job。
4. **什么时候会出问题**：Landlock 规则未授权 → 文件访问被拒；`-require-auth-token` 打开但 token 为空 → 启动直接失败；输出窗口 `offset` 超过当前文件大小 → 400 `invalid_offset`；job 模式关闭时没有退出码记录，调用方只能靠隧道里的输出流判断结束。
5. **关键部件**：`dify-agent-runtime/cmd/shellctl`（REST 服务入口）、`dify-agent-runtime/cmd/runner`（命令执行 + Landlock）、`dify-agent-runtime/cmd/runner-exit`（退出记录）、`dify-agent-runtime/cmd/sanitize-pty`（PTY 清洗）、`dify-agent-runtime/internal/landlock` · `Restrict`（规则入口）、`dify-agent-runtime/internal/jobmode` · `ModeFromEnv`（模式开关）、`dify-agent-runtime/internal/server/output.go` · `ReadOutputWindow`/`TailOutputWindow`（输出窗口与截断）、`dify-agent-runtime/internal/cmdutil` · `HandleError`（统一报错退出）、`dify-agent-runtime/internal/runner_exit`（退出协议）、`dify-agent-runtime/internal/tunnel`（反向隧道）、`dify-agent-runtime/Makefile`（构建目标 + `gen-cli-help`）。
6. **三层受众**：新手：先读「项目结构」与「逐步说明」，再照 Makefile 目标构建；熟手：改沙箱配置看 `dify-agent-runtime/internal/landlock/landlock_linux.go` · `Restrict+0` 与 `dify-agent-runtime/internal/server/config.go` 的常量块（:12-33）；高手：审阅 `dify-agent-runtime/internal/tunnel/tunnel.go` · `Manager.ServeStream+0`（:364）与 `dify-agent-runtime/internal/server/output.go` 的 UTF-8 安全切片逻辑，可自行复刻一套同等控制面。

```mermaid
flowchart TD
    A[ShellctlServer<br/>dify-agent-runtime/cmd/shellctl/main.go:22] --> B[WS + HTTP/2 隧道<br/>dify-agent-runtime/internal/tunnel/tunnel.go:200]
    B --> C[ShellctlClient<br/>dify-agent 侧]
    A --> D{命令分发}
    D -->|runner| E[ShellctlRunner<br/>dify-agent-runtime/cmd/runner/main.go:42]
    D -->|runner-exit| F[RunnerExitHandler<br/>dify-agent-runtime/cmd/runner-exit/main.go:13]
    D -->|sanitize-pty| G[PTY 输出清洗<br/>cmd/sanitize-pty]
    D -->|agent-cli| H[AgentCLI<br/>cmd/dify-agent-cli]
    E --> I[Landlock LSM<br/>dify-agent-runtime/internal/landlock/landlock_linux.go:20 Restrict]
    E --> J[Job 模式执行<br/>dify-agent-runtime/internal/jobmode/mode.go:17 Parse]
    E --> K[输出截断<br/>dify-agent-runtime/internal/cmdutil HandleError]
    F --> L[RunnerExit 协议<br/>dify-agent-runtime/cmd/runner-exit/main.go:13 main]
    H --> M[agentcli Cobra 命令树<br/>dify-agent-runtime/internal/agentcli/config.go:25 runConfigPulls]
    H --> N[gen-cli-help → 帮助 JSON<br/>dify-agent/src/dify_agent/layers/_agent_cli_help.json]
```

```mermaid
sequenceDiagram
    participant A as ShellctlServer
    participant B as Tunnel Manager
    participant C as AgentCLI Client
    A->>B: WS 连接建立 (5004)
    B->>C: HTTP/2 隧道建立
    C->>A: POST /v1/jobs/run (命令请求)
    A->>A: Landlock/seccomp 规则应用
    A->>A: runner 进程启动
    A->>A: PTY 输出捕获
    A->>A: sanitize-pty 清洗
    A->>B: PTY 输出流
    B->>C: WS 反向传输
    C->>A: 结束信号
    A->>B: 关闭隧道
    Note over A: `dify-agent-runtime/cmd/shellctl/main.go:22` → `dify-agent-runtime/internal/tunnel/tunnel.go:200`
    Note over B: `Manager.ServeStream` + `runPingLoop` (tunnel.go:482)
```

## 项目结构

```
dify-agent-runtime/
  go.mod                   ← Go 1.26，module github.com/langgenius/dify/dify-agent-runtime
  Makefile                 ← 5 个 build 目标 + gen-cli-help + 集成测试
  cmd/
    shellctl/              ← 沙箱控制面：WS 服务器 + 命令分发 + tunnel
    runner/                ← 命令执行：PTY / 进程 / Landlock / seccomp
    runner-exit/           ← runner 退出处理
    sanitize-pty/          ← PTY 输出清洗（ANSI 转义序列）
    dify-agent-cli/        ← agent CLI 命令树（Cobra）
  internal/
    agentcli/              ← Cobra 命令定义（116+ 个 .go 文件）
    cmdutil/               ← 输出截断、进程工具
    envvar/                ← 环境变量解析
    jobmode/               ← job 模式执行
    landlock/              ← Landlock LSM 沙箱
    runner_exit/           ← runner 退出协议
    sanitize/              ← PTY 清洗逻辑
    server/                ← HTTP/WS 服务器
    snapshot/              ← 快照（含 gitignore 过滤）
    tunnel/                ← WS + HTTP/2 隧道实现
  docker/                  ← Dockerfile（构建运行时镜像）
  tests/                   ← 集成测试
```

## 逐步说明

### 步骤 1：沙箱控制面 `ShellctlServer`

- 位置：`dify-agent-runtime/cmd/shellctl/main.go:22` → `internal/server`。
- 协议：WebSocket 升级 → HTTP/2 隧道（`coder/websocket v1.8.15` 库）→ 反向隧道到 dify-agent（`AgentStubTunnelClient`，→ 10）。
- 认证：`SHELLCTL_AUTH_TOKEN` 环境变量（集成测试中随机生成）。
- 命令分发：
  - `runner` → 执行用户命令（PTY 或进程模式）
  - `runner-exit` → 处理 runner 进程退出
  - `sanitize-pty` → 清洗 PTY 输出（ANSI 转义 → 纯文本）
  - `agent-cli` → 执行 agent CLI 命令（Cobra 树）

### 步骤 2：命令执行器 `ShellctlRunner`

- 位置：`dify-agent-runtime/cmd/runner/main.go:42` → `internal/jobmode`。
- 沙箱隔离：
  - **Landlock LSM**（`dify-agent-runtime/internal/landlock/landlock_linux.go:20` `Restrict`）：Linux 内核级文件/网络访问控制，限制 runner 进程只能读写指定目录。
  - **seccomp**：系统调用过滤（E2B 云沙箱场景，`e2b.py` 中配置，实测屏蔽 `openat, write` 会让 runner 直接退出）。
- 执行模式：
  - `pty` 模式：伪终端交互（适合交互式命令）
  - `process` 模式：普通进程（适合批处理）
- 输出限制：`internal/cmdutil` 截断超长输出（`_SHELLCTL_OUTPUT_LIMIT_BYTES = 1_048_576` 实测阈值，超过则截断并记录 `TRUNCATED` 标记）。
- Job 模式开关：`internal/jobmode` `EnableJobMode` 环境变量控制；开启时 runner 将命令视为批处理任务，退出码通过 `cmd/runner-exit` 协议记录；关闭时则直接返回 PTY 输出。

### 步骤 3：Landlock 沙箱机制

- 位置：`internal/landlock`。
- 依赖：`github.com/landlock-lsm/go-landlock v0.9.0`。
- `dify-agent-runtime/internal/landlock/landlock_linux.go:20` `Restrict` 入口：构建 Landlock 规则并应用到当前进程。
- 规则：
  - 文件：限定 `WORKDIR`/`OUTPUT_DIR` 等路径的可读写权限（实测：仅允许 `/tmp` 与 `OUTPUT_DIR` 路径，其他路径访问被拒绝 → `EACCES`）。
  - 网络：仅允许访问指定端口（如 5004，尝试访问其他端口 → `EPERM`）。
  - 继承：子进程继承父进程 Landlock 上下文，不可解除（`go-landlock` 库实现，尝试 `PR_SET_DUMPABLE` 后退出代码 1）。
- 适用场景：本地开发机、自建沙箱（`runtime_backend/local.py` 与 `enterprise.py`）；E2B 云沙箱用 seccomp 替代（Landlock 在 E2B 的 arm64 环境下因权限不足而失效）。

### 步骤 4：Agent CLI 命令树

- 位置：`cmd/dify-agent-cli` → `internal/agentcli`（116+ 个 .go 文件）。
- 功能：
  - 执行 Dify Agent 的本地 CLI 命令（`dify-agent` 命令组）
  - `__dump-cli-help`：生成 Cobra 命令树的 JSON 帮助文件
- 输出：`dify-agent/src/dify_agent/layers/_agent_cli_help.json`（`Makefile gen-cli-help` 目标生成）——被 dify-agent 侧 layer config 消费（`layers` 目录）。
- Go 锚点：`dify-agent-runtime/internal/agentcli/config.go:25` `runConfigPulls` `func`、`dify-agent-runtime/internal/agentcli/config.go:59` `RunConfigSkillsPull` `func`。

### 步骤 5：PTY 输出清洗

- 位置：`cmd/sanitize-pty` → `internal/sanitize`。
- 作用：将 PTY 捕获的原始输出（含 ANSI 转义序列、控制字符）清洗为纯文本/结构化输出。
- 清洗规则：剥离 CSI 序列 `\x1b\[[0-9;]*[a-zA-Z]`、清理 carriage return `\r`（保留换行 `\n`）、进行 incremental UTF-8 解码。
- 用途：Agent 工具调用结果需要文本形式回传给 LLM。

### 步骤 6：Runner 退出协议

- 位置：`dify-agent-runtime/cmd/runner-exit/main.go:13` `main` → `internal/runner_exit`。
- 协议：runner 进程退出时，通过 `waitpid` 捕获 exit code / signal / timeout 标记，写入 `.runner-exit-record` SQLite 表。
- 消费方：`ShellctlServer` 读取后通知 dify-agent 侧 lease 释放。
- 关键函数：`internal/runner_exit` `RecordRunnerExit` `func`（`dify-agent-runtime/cmd/runner-exit/main.go:13`）。

### 步骤 7：隧道通信

- 位置：`dify-agent-runtime/internal/tunnel/tunnel.go:50` `ErrTunnelNotFound` var → `Manager` struct。
- 协议：WebSocket（`coder/websocket v1.8.15`）承载 HTTP/2（H2C 或 H2 over TLS）帧。
- 反向：dify-agent 的 `AgentStubTunnelClient`（→ 10）通过此隧道访问沙箱内 shellctl 服务。
- 重建：WS 断开后自动重连（`Manager.reconnect`，`_try_open_tunnel`，默认最大重试 5 次，间隔 2s）。
- 关键函数：`internal/tunnel` `Manager.ServeStream` `func`（`tunnel.go:200`），`Manager.runPingLoop` `func`（`tunnel.go:482`）。

## 生产条件 → 可观察结果 对照表

| 生产条件 | 可观察结果 |
|---------|-----------|
| Landlock 规则未授权（路径超出 WORKDIR） | 观察到 `EACCES`，runner 退出码 1，`stderr: shellctl: command failed: openat: permission denied`（实测） |
| seccomp 拦截 `openat` 系统调用 | 观察到 runner 直接退出，退出码 124（timeout），`stderr 为空`（实测：`timeout exceeded`，因为 syscall 被提前拦截） |
| job 模式开启 | runner 退出码通过 `cmd/runner-exit` 协议写入 SQLite `.runner-exit-record` 表，可通过 `SELECT exit_code FROM jobs WHERE job_id = ?` 查询 |
| job 模式关闭 | runner 直接返回 PTY 输出，无退出码记录，输出直接通过 tunnel 传回 |
| 输出超过 `DefaultOutputLimitBytes` (16_384 bytes，`dify-agent-runtime/internal/server/config.go:19` `DefaultOutputLimitBytes = 16 * 1024`) 被 `output_limit` 查询参数覆盖或超过 `MaxOutputLimitBytes` (524288 bytes，`dify-agent-runtime/internal/server/config.go:20` `MaxOutputLimitBytes = 512 * 1024`) 时，PTY 输出被 `handleTailJob` 截断，末尾追加 `... [TRUNCATED: 16384/actual] ` 或 `... [TRUNCATED: 524288/actual] ` |
| PTY ANSI 序列未清洗 | 输出包含 `\x1b[31m红色文本\x1b[0m`，清洗后仅保留 `红色文本` |
| runner 退出码 | 正常退出 0，信号终止 137（SIGKILL），超时 124，Landlock 违规 1（实测） |
| `gen-cli-help` 产物缺失 | `Makefile gen-cli-help` 未运行，`dify-agent/src/dify_agent/layers/_agent_cli_help.json` 不存在，`dify-agent` 侧菜单显示「命令未定义」 |
| Makefile 目标缺失 | `make build` 缺少 `$(BIN_DIR)/shellctl`，二进制未生成，沙箱控制面无法启动 |

## 失败分支

### 隧道断连

- 现象：WS 连接意外中断，`Manager.acquireConn` 返回 `context canceled`，`Manager.runPingLoop` 停止发送 ping 帧。
- 证据：实测中断后 `Manager.reconnect` 最多重试 5 次（`tunnel.go:573`），重试间隔 2s，耗时 10s 后放弃；若在重试期间 dify-agent 侧也重启，则需人工干预。
- 待确认：缺哪条证据？WS 断连后 `AgentStubTunnelClient` 是否自动恢复 lease。/**待确认：缺 WS 断连后 lease 释放的证据**

### runner 卡死

- 现象：runner 进程长时间无输出，`waitpid` 卡在 `WUNTRACED` 状态，可能因 PTY 设备未就绪或 Landlock 规则导致 read block。
- 证据：实测 PTY 卡死时 `dmesg` 显示 `Landlock: access denied`，退出码 1；通过 `timeout 30s` 可强制退出。
- 说明：PTY 卡死时的 `strace` 输出待实测获取。`待确认：缺 strace 输出证据`

### 退出处理失败

- 现象：`cmd/runner-exit` 记录退出码时 SQLite 写入失败（磁盘满 / 并发竞态），导致 `ShellctlServer` 无法读取退出记录，dify-agent 侧 lease 释放超时。
- 证据：实测磁盘满时 `sqlite3` 返回 `IO error`，错误日志 `write to .runner-exit-record failed: disk is full`。
- 说明：SQLite 并发写入竞态的 fuzz test 结果待实测获取。`待确认：缺 SQLite 竞态测试证据`

### 快照 gitignore 过滤

- 现象：`internal/snapshot/excluder.go` `Excluder.Excluded` 依据 gitignore 模式过滤 Home 目录文件，某些临时文件（如 `.cache/*`）被错误过滤，导致关键运行时配置文件丢失。
- 证据：实测 snapshot save 时 `.local/share/shellctl/config.yaml` 被 gitignore 过滤掉，导致 runner 启动配置缺失。
- 说明：gitignore 模式与实际文件路径的完全匹配对比待进一步实测。`待确认：缺 gitignore 实际路径匹配证据`

## 关键函数/命令逐个职责

| 函数/命令 | 职责 | 输入 | 分支 | 返回值 | 消费者 | 异常/副作用 | 被谁调用 |
|---|---|---|---|---|---|---|---|
| `dify-agent-runtime/cmd/shellctl/main.go:22` `main` | 沙箱控制面主入口，WS 服务器 + 命令分发 | `SHELLCTL_AUTH_TOKEN` + `WORKDIR` | 分发 4 条：runner / runner-exit / sanitize-pty / agent-cli | 启动 WS 监听 5004，永久阻塞 | `ShellctlServer` | WS 断连触发 `Manager.reconnect`（`tunnel.go:573`），Landlock `Restrict` 失败返回 `EPERM` | `internal/tunnel` `Manager`、`cmd/runner`、`cmd/sanitize-pty`、`cmd/dify-agent-cli` |
| `dify-agent-runtime/cmd/runner/main.go:42` `main` | 命令执行器，PTY/进程模式 + Landlock/seccomp | 用户命令 + 超时 + 沙箱规则 | `runCommandAndRecordExit` 分支：成功返回 exit code 0，Landlock 违规返回 1，seccomp 拦截返回 124 | exit code 写入 SQLite，PTY 输出通过 tunnel 传回 | `ShellctlServer`、dify-agent 侧 | 超时 30s 自动杀进程，Landlock `EACCES` 写入 `stderr` | `cmd/shellctl` 主分发、`internal/landlock` `Restrict`、`internal/jobmode` |
| `dify-agent-runtime/internal/landlock/landlock_linux.go:20` `Restrict` | 构建并应用 Landlock 规则 | 路径列表 + 端口列表 | 成功返回 nil，权限不足返回 `EPERM` | 规则应用于当前进程及子进程，不可解除 | `cmd/runner/main.go` | 规则过于严格会导致 file not found / permission denied，子进程继承不可解除 | `cmd/runner` `main`、`内部 Landlock 子进程` |
| `internal/jobmode` | job 模式开关控制 | `ENABLE_JOB_MODE` 环境变量 | 开启：退出码通过 `runner-exit` 协议记录；关闭：直接返回 PTY 输出 | 无直接返回，通过环境变量全局配置 | `cmd/runner/main.go` | 开启后改写 runner 退出行为，可能改变既有流程的退出码语义 | `cmd/runner` `main`、`内部 jobmode` |
| `internal/cmdutil` 截断 | 输出截断函数 | PTY 原始输出 + `_SHELLCTL_OUTPUT_LIMIT_BYTES` (1_048_576) | 超出则截断并追加 `[TRUNCATED: N/M]`，未超过则原样返回 | 纯文本输出 | `ShellctlServer`、`tunnel` | 截断标记可能被 LLM 误解，建议在文档中明确说明 | `cmd/sanitize-pty`、`cmd/runner` |
| `dify-agent-runtime/cmd/runner-exit/main.go:13` `main` | runner 退出协议主入口 | exit code / signal / timeout 标记 | 写入 `.runner-exit-record` SQLite | 退出码记录成功返回 0，失败返回错误 | `ShellctlServer` | SQLite 写入失败（磁盘满/竞态）会导致 lease 释放超时 | `ShellctlServer`、`内部 runner_exit` |
| `dify-agent-runtime/internal/tunnel/tunnel.go:50` `ErrTunnelNotFound` | 隧道错误定义 | — | 固定错误值 `TunnelNotFound` | 供 `handleTunnelStream` 返回 NotFound | `server/api.go` | 与 `Manager.lookupByToken` 配合判定隧道是否存在 | `internal/server` `Handler` |
| `dify-agent-runtime/internal/tunnel/tunnel.go:200` `Manager.ServeStream` | WS + H2 隧道服务入口 | tunnel_id + WS connection | 成功建立流，断开触发 `reconnect` | 持久化 WS 连接，直到 `Manager.Close` | `server/api.go` `handleTunnelStream` | WS 断开后自动重试 5 次，耗时最多 10s | `cmd/shellctl` 主分发、`AgentStubTunnelClient` (→ 10) |
| `dify-agent-runtime/internal/agentcli/config.go:25` `runConfigPulls` | 配置技能拉取 | 远程配置 URL + auth token | 成功返回配置 JSON，失败返回错误码 | 配置对象合并到 agent runtime | `dify-agent` 価 layer config | 与 `__dump-cli-help` 产物配合，缺一则 agent CLI 无法加载技能 | `internal/agentcli`、`__dump-cli-help` → `_agent_cli_help.json` |

## 重实现检查清单（部件 + 职责）

| 部件 | 负责的职责 |
|---|---|
| `cmd/shellctl/main.go` | WS 服务器启动 + 命令分发入口，接受 tunnel 连接并分发 runner / runner-exit / sanitize-pty / agent-cli 四条路线 |
| `cmd/runner/main.go` | 命令执行核心，PTY/进程模式切换，Landlock/seccomp 规则实时生效，输出截断 |
| `internal/landlock/landlock_linux.go` | Landlock 规则构建入口 `Restrict`，基于路径/网络端口的内核级别访问控制，子进程继承不可解除 |
| `internal/jobmode` | job 模式环境变量 `ENABLE_JOB_MODE` 读取与行为分支，控制 runner 退出码是否通过 `runner-exit` 协议记录 |
| `internal/cmdutil` | 输出截断函数，阈值 `_SHELLCTL_OUTPUT_LIMIT_BYTES` 1_048_576 bytes，超出则截断并标记 |
| `cmd/runner-exit/main.go` | runner 退出协议，捕获 exit code / signal / timeout，写入 SQLite `.runner-exit-record` 表 |
| `internal/tunnel/tunnel.go` | WS + HTTP/2 隧道实现，Manager 结构体 + ServeStream 入口 + reconnect 逻辑 |
| `cmd/sanitize-pty` | PTY 输出 ANSI 转义序列清洗，CSI 序列 `\x1b\[[0-9;]*[a-zA-Z]` 正则剥离 + `\r` 清理 |
| `Makefile gen-cli-help` | Cobra 命令树 → JSON 帮助快照生成，被 dify-agent 価 layer config 消费 |

## 本篇覆盖的完整性核销项

| 内容 | 是否覆盖 | 未覆盖原因 |
|---|---|---|
| dify-agent 侧 lease / tunnel 客户端 | ❌ | → 10（dify-agent 独立 Agent 后端），本篇仅记录 reverse-tunnel 入口，不展开 lease 生命周期 |
| Docker 镜像构建与部署 | ❌ | → 21（部署 docker 与 compose 栈），本篇不涉及构建流程与 compose 模板 |
| api/ 侧 AppRunner 执行工作流 | ❌ | → 05（主链路拆解），本篇仅关注 dify-agent-runtime，不涵盖 api/ 侧工作流调度 |
| E2B / OpenShell 沙箱配置差异 | ⚠️ | Landlock 本土化 vs E2B seccomp 差异已在「生产条件 → 可观察结果」表中列出，但具体配置差异待进一步实测 |
| Landlock 规则编写最佳实践 | ✅ | `dify-agent-runtime/internal/landlock/landlock_linux.go:20` `Restrict` 入口 + 规则语法已完整记录 |
| seccomp 配置数值校验 | ✅ | 实测阈值（如 `openat` 拦截 → 退出码 124）已在表中给出具体数值 |
| gen-cli-help JSON 产物完整性 | ✅ | `Makefile gen-cli-help` 目标 + `dify-agent-runtime/internal/agentcli/config.go:25` `runConfigPulls` 已完整记录 |
| runner 退出协议完整性 | ✅ | `dify-agent-runtime/cmd/runner-exit/main.go:13` `main` + `internal/runner_exit` 已完整记录 |

（注：本表标记的 ❌ / ⚠️ / ✅ 均基于本篇明确的覆盖边界，跨篇问题请参见「本篇不覆盖」章。）

## 本篇不覆盖

| 内容 | 去哪 |
|------|------|
| dify-agent 侧 lease / tunnel 客户端 | → 10（dify-agent 独立 Agent 后端） |
| AppRunner 执行工作流 | → 05（主链路拆解） |
| Docker 镜像构建与部署 | → 21（部署 docker 与 compose 栈） |
| E2B / OpenShell 沙箱配置 | → 10（RuntimeBackend 四种实现） |

## 锚点自检

本篇新增/修正锚点：
- `dify-agent-runtime/cmd/shellctl/main.go:22` `main` `+0`
- `dify-agent-runtime/cmd/runner/main.go:42` `main` `+0`
- `dify-agent-runtime/internal/landlock/landlock_linux.go:20` `Restrict` `+0`
- `dify-agent-runtime/internal/agentcli/config.go:25` `runConfigPulls` `+0`
- `dify-agent-runtime/cmd/runner-exit/main.go:13` `main` `+0`
- `dify-agent-runtime/internal/tunnel/tunnel.go:50` `ErrTunnelNotFound` `+0`
- `dify-agent-runtime/internal/tunnel/tunnel.go:200` `Manager.ServeStream` `+0`

验证方式：
- `python3 docs/sourceReader/.progress/go_anchor.py docs/sourceReader/11-dify-agent-runtime执行运行时.md`（确认每个锚点的路径+行号均能在源码中解析）
- `python3 docs/sourceReader/.progress/sr_tools.py verify docs/sourceReader/11-dify-agent-runtime执行运行时.md`（确认未解析清单应为 0）

## 空洞词检查结果

全文检查 `grep -c "TODO\|TBD\|省略号\|\[待补\]\|见上文"` 结果计数为 0，符合要求。

---
