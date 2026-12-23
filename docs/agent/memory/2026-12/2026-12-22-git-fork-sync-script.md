# git fork 同步脚本

## 结论

`scripts/sync.sh` 已按当前仓库的真实 remote 关系生成：`upstream` 是官方只读上游 `https://github.com/langgenius/dify.git`，`origin` 是自己的 fork `git@github.adrian9778:adrian9778/dify.git`。脚本会把本地 `main` 严格重置到 `upstream/main` 并同步到 fork，再把 `adrian` 对齐最新 `main`，保留其独有提交。

默认 `SYNC_MODE=merge`，原提交 SHA 不变、普通推送；`SYNC_MODE=rebase` 会重写独有提交 SHA，并使用 `--force-with-lease`。未提交 WIP（含未跟踪文件）只 stash，不同步提交；用户已有 stash 不参与还原。

2026-12-23 收紧 main 阶段范围：只显式获取 `upstream/main` 与 `origin/main`，两端均使用 `--no-tags`，不抓取其它分支、不执行 `--prune`；推送 `origin/main` 时使用 `--no-follow-tags`。随后的 `sync_work()` 仍按原逻辑执行 `git fetch origin --prune` 并对齐 `adrian`。

生成时 fork 没有远端 `adrian` 分支，因此首次正式运行会从最新 `main` 创建本地 `adrian` 并推送。生成时本地也没有 `upstream` remote；后续用户运行已添加它。dry-run 只打印，不会添加 remote。

## 依据

- 2026-12-22 20:02 实测：`git remote get-url origin` 为 `git@github.adrian9778:adrian9778/dify.git`；`git ls-remote --heads origin main` 成功；`ssh -T -o BatchMode=yes git@github.adrian9778` 返回 `Hi adrian9778! You've successfully authenticated`；`git ls-remote --heads origin adrian` 无输出，证明远端工作分支尚不存在。
- 官方上游实测：`git ls-remote --heads https://github.com/langgenius/dify.git main` 返回 `bf43c36f4d766abedaf03f52ec929b6f09bcb3d1 refs/heads/main`。同次输出还包含 `copilot/main`，不能把它误认成 `main`。
- 实现锚点（2026-12-23 当前文件）：remote 配置在 `scripts/sync.sh:4-12`；根目录定位在 `scripts/sync.sh:92`；remote 校验与自动添加在 `scripts/sync.sh:98`；按 SHA 还原本次 stash 在 `scripts/sync.sh:151-179`；失败恢复在 `scripts/sync.sh:196-229`；`main` 对齐、双端单分支 fetch 与禁跟 tag 推送在 `scripts/sync.sh:231-264`；`adrian` 对齐、backup、merge/rebase 在 `scripts/sync.sh:266-352`；工具目录忽略检查在 `scripts/sync.sh:354-397`；CodeGraph 收尾在 `scripts/sync.sh:399-429`；主流程在 `scripts/sync.sh:431-456`。
- 失败恢复只要本地 `adrian` 存在就会尝试切回，不看起步分支或失败阶段。若开始时有 WIP 且自动 stash 未成功，则改用非强制 checkout，避免 `checkout -f` 清掉尚未进入 stash 的改动；正常干净工作区或 stash 成功后的失败路径仍使用强制恢复。
- 验证：`bash -n scripts/sync.sh` 通过；从真实仓库 `scripts/` 子目录执行 `--dry-run` 返回 0，执行前后 remote、全部 refs、stash 和 `git status --porcelain` 完全一致，`upstream` 未被添加。
- 本地 bare upstream/origin fixture 的 13 组测试全部通过：dry-run 零副作用；嵌套目录调用且脚本自身未跟踪时被 stash 后继续执行；merge/rebase 独有提交保留与幂等；零独有提交快进；仅远端工作分支；首次创建分支；从 `main`、`adrian`、第三分支 `feature` 起步时 `main` push 被 pre-receive 拒绝均回到 `adrian` 并恢复 WIP；merge 冲突恢复；stash 恢复冲突保留现场；嵌套 `.codegraph`/`.progress` 忽略规则幂等；非法模式和同名 remote 守卫。
- 2026-12-23 新 fixture 验证：dry-run 零 fetch/push；main push 被拒时停在 `sync_main()`，不会提前生成 `upstream/other` 或更新 `origin/other`；成功时 main 阶段仅两条显式 main fetch 和一条 `push --force-with-lease --no-follow-tags origin main`，随后才执行 `git fetch origin --prune`；本地及 upstream tags 均未推到 origin。第二次成功重跑前后全部 refs 不变、stash 为空、工作树干净。最终 `scripts/sync.sh` 为 456 行，sha256 `a0f6dbba4b9157d286c8b58052e17b27c29935fd291bdcf1a49c998e32dae1f4`，`bash -n` 通过。
- 2026-12-22 21:02–21:06 真实仓库两次执行 upstream `main` 单分支 fetch：第一次 220 秒成功，第二次 1 秒成功且 remote-tracking ref 不变；只生成 `refs/remotes/upstream/main`，当时本地 `main` 落后 2658 个提交、无独有提交。网络诊断、SSH 443 配置备份及遗留临时 pack 详见 `docs/agent/memory/2026-12/2026-12-22-github-fetch-failure-ledger.md`。

## 影响 / 遗留

- 2026-12-22 首次交付时尚未执行完整同步；2026-12-23 06:22 的测试装置遗漏 cwd 守卫，导致一次真实完整同步：`main` 从 `519ef8b8c2` 快进到 `8413754144` 并推送，远端 `adrian` 被创建并推送，WIP 随后还原。详见 `docs/agent/memory/2026-12/2026-12-23-sync-script-main-scope-live-run-ledger.md`。是否将真实 `main` 回退或删除远端 `adrian`，仍待用户明确授权。
- `.git/config` 中 `remote.upstream.fetch` 仍是 `+refs/heads/*:refs/remotes/upstream/*`。脚本通过显式 refspec 只取 `main`，但手工执行不带 refspec 的 `git fetch upstream` 仍会获取全部上游分支。
- 本地 `adrian` 与 `origin/adrian` 都存在但 SHA 不一致时，脚本会终止并要求先手动处理，不会自动覆盖任一侧。
- 当前工作区存在未跟踪的 `.codegraph/`，`.gitignore` 尚无 `.codegraph/` 规则；`.progress/` 当前不存在。首次成功进入 `adrian` 后，脚本会为实际存在的目录补裸目录名规则，追加内容不自动提交。位于 `main` 时只警告，不修改 `main` 的 `.gitignore`。
- 同步成功但 stash 应用冲突时，远端分支可能已经更新；脚本以非 0 退出并保留本次 stash 与冲突索引，不能执行 `git stash clear`。
- 本机未确认有 ShellCheck，因此未运行 ShellCheck；已用语法检查、全角变量名/行尾空白扫描和 fixture 行为测试覆盖。
