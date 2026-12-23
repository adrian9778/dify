# GitHub fetch 失败诊断、停止与配置修改台账

## 1. 日期、环境、库

- 日期：2026-12-22，Asia/Shanghai。
- 项目：`/Users/vincent/workspace/16_AI/dify`。
- Git：`git version 2.56.0`，macOS，LibreSSL。
- 涉及 remote：`upstream=https://github.com/langgenius/dify.git`；`origin=git@github.adrian9778:adrian9778/dify.git`。
- 数据库：未连接、未修改任何数据库。

## 2. 一句话结论

失败由两个因素叠加：脚本按通配 refspec 拉取 upstream 的 1296 个分支，首次传输量被显著放大；同时本机到 GitHub 的 SSH/HTTPS 连接存在间歇性中断。改为脚本显式只取 `upstream/main` 后，真实 fetch 已连续两次成功；SSH 别名改走 `ssh.github.com:443` 后仍观察到一次瞬时断开，因此它不是网络稳定性的保证。

## 3. 操作前状态

- 本地 `main` 与 `origin/main` 初始均为 `519ef8b8c2d75f597b8a1dfff79ef4b8c5013e3e`。
- 工作区仅有未跟踪的 `.codegraph/`、`docs/agent/`、`scripts/sync.sh`；没有已跟踪文件修改。
- 无 rebase、merge、cherry-pick 或 `index.lock`；磁盘空间充足；仓库不是 shallow clone。
- 初始 `.git/config` 的 `remote.upstream.fetch` 为 `+refs/heads/*:refs/remotes/upstream/*`。
- 20:48 左右活动 fetch 的 `index-pack` 参数为 `--pack_header=2,614616`，说明它要接收的对象总量很大；本地已有 363943 个对象，因此全分支协商和下载明显超出只同步 `main` 的需要。

## 4. 前置条件与确认结果

- `git ls-remote --heads origin main` 曾成功；SSH 也返回过 `Hi adrian9778! You've successfully authenticated`，排除了稳定的仓库权限错误。
- `git ls-remote --heads https://github.com/langgenius/dify.git main` 曾成功，确认上游 URL 和 `main` 分支真实存在。
- `ssh -v` 显示 TCP 22 已连接，但在发送 SSH 版本后报 `kex_exchange_identification: Connection closed by remote host`，失败发生在认证之前。
- 环境无 `HTTP_PROXY`、`HTTPS_PROXY`、`ALL_PROXY` 等代理变量，macOS 系统 HTTP/HTTPS/SOCKS 代理均关闭。
- 用户在 20:58 明确选择：停止仍在进行的 fetch，恢复工作区；批准脚本只取 `upstream/main`，并将该 SSH 别名改为 443；不执行完整同步或 push。

## 5. 开工前手工步骤

- 多次确认目标 PID 的完整命令行，只对确切的 `git fetch --no-tags upstream --prune` 进程发送 SIGINT。
- 停止后等待脚本 EXIT trap 完成分支切回和 stash 还原，再检查 `git status`、`git stash list` 与关键文件内容。
- 修改 SSH 配置前执行备份：`/tmp/ssh-config.before-github443-20261222-205827`，共 68 行；随后用 `cmp` 验证备份与当时原文件一致。

## 6. 脚本清单

| 文件 | 行数 | 配对/用途 | 结果 |
|---|---:|---|---|
| `scripts/sync.sh` | 453 | fork/main/adrian 同步脚本；本次修改 `sync_main()` 的 upstream fetch | `bash -n` 通过，13 组 fixture 全通过，真实 main-only fetch 通过 |
| `/tmp/dify_sync_test_20261222_2007.sh` | 432 | 临时 bare upstream/origin 端到端测试器 | 13/13 通过；不操作真实仓库 |
| `/tmp/ssh-config.before-github443-20261222-205827` | 68 | SSH 修改前备份 | 已保留，可用于人工比对或回退 |

## 7. 执行命令原文

以下为关键验证命令，不含密钥或凭证：

```bash
cd /Users/vincent/workspace/16_AI/dify

git fetch --no-tags upstream --prune

git fetch --no-tags upstream \
  "+refs/heads/main:refs/remotes/upstream/main"

git for-each-ref --format='%(refname:short) %(objectname)' refs/remotes/upstream
git rev-list --count HEAD..upstream/main
git rev-list --count upstream/main..HEAD

bash -n scripts/sync.sh
bash /tmp/dify_sync_test_20261222_2007.sh

ssh -T -o BatchMode=yes git@github.adrian9778
```

实际停止进程时先以 `ps -p <PID> -o pid=,command=` 核对命令，再发送 `kill -INT <PID>`；没有使用按名称批量杀进程。

## 8. 终态数据表与关键数据

| 项目 | 终态/观测值 |
|---|---|
| `scripts/sync.sh:230-231` | upstream fetch 使用显式 `main` refspec，不再 `--prune` 全部分支 |
| `.ssh/config` 的 `github.adrian9778` | `HostName ssh.github.com`、`Port 443`、`HostKeyAlias github.com`；其余用户、密钥和 ProxyCommand 保持不变 |
| 第一次真实 main-only fetch | 21:02:16 开始，21:05:56 成功，220 秒，rc=0 |
| 第二次真实 main-only fetch | 21:06 成功，1 秒，rc=0 |
| `upstream/main` | `29472d4e84cb642741e7fc6512a07556f6af293a` |
| upstream remote-tracking refs | 仅 `upstream/main` |
| 本地相对 `upstream/main` | 落后 2658，独有提交 0 |
| 工作区 | 仍只有原有未跟踪文件；验证过程未 commit、merge、rebase、reset 工作区或 push |
| 失败 fetch 临时文件 | 11 个 `.git/objects/pack/tmp_pack_*`，合计约 1.5G，仍保留 |

第一次 main-only 验证在 21:00:55 曾立即报 `LibreSSL SSL_connect: SSL_ERROR_SYSCALL in connection to github.com:443`；21:02 网络恢复后才成功。因此不能把单次成功表述为“网络已完全稳定”。

## 9. 本次独有发现

- `git ls-remote upstream` 能返回 1296 个 heads；只取 `main` 时，index-pack 的对象头从 614616 降为 125619，最终实际新增到本地 main 历史的差距为 2658 个提交。
- 多次中断会留下只读的 `tmp_pack_*`，它们不会因为后续 fetch 成功自动全部消失；本次共发现 11 个旧临时包。
- SSH 22 和 443 都出现过连接关闭；443 的后续尝试可成功，说明更换端口能绕过特定 22 端口链路故障，但不能消除所有 GitHub 网络抖动。
- HTTPS 匿名读取公开上游可用；但向当前 HTTPS origin 做 dry-run push 时因没有可用的用户名/凭证而失败，所以没有擅自把 origin 改成 HTTPS。

## 10. 幂等性验证

- 同一 main-only refspec 连续执行两次均成功，第二次没有改变 `upstream/main` SHA，也没有产生其他 upstream 远端分支引用。
- 13 组 fixture 覆盖 merge/rebase 重复执行、零独有提交、重复失败恢复、stash 只还原本次记录、ignore 规则重复追加等幂等场景。
- 未执行真实 `sync_main` 的硬重置和推送，因此这些步骤的幂等性仅有 fixture 证据，没有真实远端写入证据。

## 11. 可复用复核语句

```bash
cd /Users/vincent/workspace/16_AI/dify

git remote -v
git config --get-all remote.upstream.fetch
git for-each-ref --format='%(refname:short) %(objectname)' refs/remotes/upstream
git rev-parse HEAD upstream/main
git rev-list --count HEAD..upstream/main
git stash list
git status --short --branch

ps -axo pid=,command= | grep -E '[g]it (fetch|index-pack)'
```

SSH 以是否出现 `Hi adrian9778! You've successfully authenticated` 判断认证成功；GitHub 的 `ssh -T` 即使认证成功也可能返回非 0，不能只看退出码。

## 12. 遗留与后续

- 尚未执行完整 `scripts/sync.sh`，因此本地 `main` 仍停在旧 SHA，`adrian` 分支创建、main/adrian 推送及 `.gitignore` 自动追加均未发生。
- 手工执行不带 refspec 的 `git fetch upstream` 仍按通配配置获取全部分支；本次只保证脚本内的 fetch 只取 `main`。
- 1.5G 旧临时 pack 未删除。确认没有任何 `git fetch`/`git index-pack` 正在运行后，可在用户明确授权时清理；不要删除正式 `pack-*.pack`。
- 若再次遇到 `SSL_ERROR_SYSCALL` 或 `kex_exchange_identification`，先做多次轻量 `git ls-remote`/`ssh -T` 对照，不要误判为账号权限或仓库不存在。
