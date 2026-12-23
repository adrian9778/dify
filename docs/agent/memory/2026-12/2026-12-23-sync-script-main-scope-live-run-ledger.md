# sync.sh main 范围收紧与一次真实同步台账

## 1. 日期、环境、库

- 日期：2026-12-23，Asia/Shanghai。
- 项目：`/Users/vincent/workspace/16_AI/dify`。
- 系统与工具：macOS，`git version 2.56.0`，ShellCheck 未安装。
- remote：`upstream=https://github.com/langgenius/dify.git`；`origin=git@github.adrian9778:adrian9778/dify.git`。
- 数据库：未连接、未修改任何数据库。

## 2. 一句话结论

`scripts/sync.sh` 的 main 阶段已改为只获取和推送 `main`，并禁止获取或推送 tags；本地隔离 fixture 的拒绝、成功和重复执行验证均通过。但第一版测试器遗漏工作目录守卫，于 06:22 在真实 Dify 仓库执行了一次完整同步，将 `main` 从 `519ef8b8c2` 快进到 `8413754144` 并推送，同时新建、推送了远端 `adrian`。工作区未丢失 tracked 修改，原有未跟踪文件和本次脚本修改已由 stash 流程还原；远端回滚尚未执行，等待用户明确授权。

```mermaid
flowchart TD
  A["启动测试器"] --> B{"是否进入临时 work tree"}
  B -->|"第一版：否"| C["沿用真实 Dify 工作目录"]
  C --> D["真实获取重置并推送 main"]
  D --> E["新建并推送 adrian"]
  E --> F["还原 WIP 后返回成功"]
  B -->|"修正版：是"| G["断言仓库根与本地 remote URL"]
  G --> H["只操作临时 bare 仓库和 work tree"]
  H --> I["拒绝、成功、幂等三组验证"]
```

文字说明：第一版测试器的 bare 仓库和种子提交都在 `/tmp`，但调用被测脚本前没有 `cd "$WORK"`。`scripts/sync.sh` 的 `cd_to_git_root()` 只定位“当前调用目录所属的 Git 仓库”，不会根据脚本自身所在位置选择仓库，因此实际目标仍是 Dify。修正版在每次调用前进入 `$WORK`，断言 `git rev-parse --show-toplevel` 等于该目录的物理路径，并核对 `origin`/`upstream` 都指向本次临时 bare 仓库；同时用 `UPSTREAM_URL`、`FORK_URL` 环境变量固定本地 URL。

## 3. 操作前状态

- 真实本地 `main`、`origin/main` 均为 `519ef8b8c2d75f597b8a1dfff79ef4b8c5013e3e`。
- 真实 `upstream/main` 在前一次 main-only fetch 后为 `29472d4e84`；事故输出记录本次从 `29472d4e84` 更新到 `8413754144`。
- 本地和远端原本均没有 `adrian`；2026-12-22 的 `git ls-remote --heads origin adrian` 无输出。
- 工作区只有未跟踪的 `.codegraph/`、`docs/agent/`、`scripts/sync.sh`，没有 tracked 文件修改，没有已有 stash。
- 修改前 `scripts/sync.sh` 为 453 行、13621 字节，sha256 `46c5ceee4279faa9ffb700daba3f4fc22787ea96758e70341a6405a74cf8ee30`。该文件当时未被 Git 跟踪，因此不能用 `git show HEAD:scripts/sync.sh` 作为修改前基线。

## 4. 前置条件与确认结果

- 用户明确要求“修改 scripts/sync.sh”，授权范围是修改该文件并做本地验证；没有明确授权真实 `git push`、远端分支创建或远端回滚。
- 2026-12-22 已实测真实 `origin` SSH 认证和 upstream `main` URL；本次没有重新猜测或更换 remote。
- 修改前执行了 `git status`、`git stash list`，确认没有陌生 tracked 修改和 stash。
- 隔离测试的前置条件本应是“当前仓库为临时 work tree，且两个 remote 均为本地 bare 仓库”；第一版只完成了 fixture 创建，没有验证这两个关键条件，这是事故直接原因。
- 事故后没有再对真实仓库执行 fetch、reset、checkout、stash、push 或分支删除；只做只读核查和 `/tmp` 隔离验证。

## 5. 开工前手工步骤

- 将修改前脚本复制到 `/tmp/dify-sync-sh.before.MRyrjy/sync.sh`。该临时目录在 2026-12-23 07:47 复查时已被系统或会话清理；07:57 按已审阅的三处反向差异重建到 `/tmp/dify-sync-live-incident.C312o6/sync.sh.before-reconstructed`，并实测 sha256 与修改前 `46c5ceee...ee30` 完全一致、行数为 453，可作为临时回退基线。
- 用 `apply_patch` 修改 `scripts/sync.sh`，随后执行 `bash -n`，并逐段读取最终文件核对调用顺序。
- 事故后将真实 reflog、status、远端引用等证据保存到 `/tmp/dify-sync-live-incident.C312o6/`。该目录同样属于临时证据，长期可复核信息以本台账记录的 SHA 和命令为准。
- 没有手工执行远端回滚，没有删除 `adrian`，没有执行 `git commit`。

## 6. 脚本清单

| 文件 | 行数 | 配对/用途 | 结果 |
|---|---:|---|---|
| `/Users/vincent/workspace/16_AI/dify/scripts/sync.sh` | 456 | 被修改的真实项目同步脚本；`sync_main()` 在 231–264 行，`sync_work()` 从 266 行开始 | `bash -n` 通过；隔离 fixture 通过；sha256 `a0f6dbba4b9157d286c8b58052e17b27c29935fd291bdcf1a49c998e32dae1f4` |
| `/tmp/dify-sync-main-scope.8RIOWc/run.sh` | 原始行数未留存 | 第一版端到端 fixture；缺少 `cd "$WORK"` 和仓库身份断言 | 在真实 Dify 上执行；临时目录已于 07:47 确认消失 |
| `/tmp/dify-sync-fixture-v2.pUie3G/run.sh` | 189 | 修正版测试器；加入 `enter_fixture()`、top-level/remote 断言和本地 URL 固定 | 在 v3 fixture 通过；sha256 `5cc7b79a75e0d7c605c3894ea8e6a028f8f8368e3b188cdfa168e618b0b08689` |
| `/tmp/dify-sync-live-incident.C312o6/sync.sh.before-reconstructed` | 453 | 按反向差异重建的修改前脚本 | sha256 与原文件完全一致，可用于核对或回退 |
| `/tmp/dify-sync-live-incident.C312o6/fixture-v3/run.sh` | 189 | 修正版测试器及日志的证据副本 | 已保存；原文见本文附录，避免临时目录清理后无法重跑 |
| `/tmp/dify-sync-fixture-v3.CjcsZW/` | 不适用 | 本地 `upstream.git`、`origin.git`、seed 和 work tree | 全部操作均为本地 file remote；第二次成功重跑后 refs 零变化 |

## 7. 执行命令原文

事故命令如下。它的工作目录是真实 Dify，且第一版测试器没有自行切换目录；此命令不得在未确认 cwd 的情况下再次运行：

```bash
cd /Users/vincent/workspace/16_AI/dify
TEST_ROOT=/tmp/dify-sync-main-scope.8RIOWc \
SYNC_SCRIPT=/Users/vincent/workspace/16_AI/dify/scripts/sync.sh \
bash /tmp/dify-sync-main-scope.8RIOWc/run.sh
```

修正版成功验证使用的命令：

```bash
TEST_ROOT=/tmp/dify-sync-fixture-v3.CjcsZW \
SYNC_SCRIPT=/Users/vincent/workspace/16_AI/dify/scripts/sync.sh \
bash /tmp/dify-sync-fixture-v2.pUie3G/run.sh
```

第二次幂等验证在 `/tmp/dify-sync-fixture-v3.CjcsZW/work` 中执行，先断言 top-level 和两个 remote URL，再以 `CODEGRAPH_INDEX=off`、本地 `UPSTREAM_URL`/`FORK_URL` 调用同一脚本；执行前后分别保存 `git show-ref` 并 `diff -u`。

事故后的关键只读核查：

```bash
cd /Users/vincent/workspace/16_AI/dify
git status --short --branch
git stash list
git rev-parse HEAD main origin/main upstream/main origin/adrian
git for-each-ref --format='%(refname:short) %(objectname)' refs/remotes/upstream
git reflog --date=iso -n 8 main
git merge-base --is-ancestor 519ef8b8c2 8413754144dce1df7b31941ff417fbe0cb0ba71e
```

## 8. 终态数据表与关键数据

| 项目 | 终态/观测值 |
|---|---|
| 真实 `HEAD` | `adrian`，`8413754144dce1df7b31941ff417fbe0cb0ba71e` |
| 真实 `main`、`origin/main`、`upstream/main` | 均为 `8413754144dce1df7b31941ff417fbe0cb0ba71e` |
| 真实 `adrian`、`origin/adrian` | 均为 `8413754144dce1df7b31941ff417fbe0cb0ba71e`；`adrian` 由本次事故首次创建 |
| 旧 `main` 是否为新 `main` 祖先 | 是，`git merge-base --is-ancestor` 返回 0；本次真实 main 是快进，没有丢弃旧 main 上的独有提交 |
| `main` reflog | `8413754144 ... reset: moving to 8413754144...`，时间 `2026-12-23 06:22:26 +0800`；前一条为 clone 时的 `519ef8b8c2` |
| 工作区 | 仍只有 `?? .codegraph/`、`?? docs/agent/`、`?? scripts/sync.sh`；无 tracked 修改 |
| stash | 空；本次自动 stash 已成功还原 |
| upstream remote-tracking refs | 仅 `upstream/main`，SHA 为 `8413754144...` |
| Git commit | 未由 agent 创建新提交；`8413754144` 是已有的上游提交 |
| 部署/服务重启 | 未执行 |
| 真实远端回滚 | 未执行；`origin/main` 仍在新 SHA，`origin/adrian` 仍存在 |

## 9. 本次独有发现

- 外部绝对路径调用脚本不会把工作目录切换到脚本所在目录。必须在测试器里显式 `cd "$WORK"`，并在每次调用前验证 `rev-parse --show-toplevel`；只检查 `TEST_ROOT` 目录存在不足以防止误操作真实仓库。
- 本地 bare `origin` 的 pre-receive 只能拦截发往该 bare 仓库的 push。第一版的 `push-refs.log` 为空却显示“main push 成功”，当时就应意识到 push 发到了真实 GitHub，而不是继续按 fixture hook 排查。
- `push.followTags=true` 时，普通 `git push origin main` 可能额外推送可达 tags，因此 main 阶段显式使用 `--no-follow-tags`；`--no-tags` 只约束 fetch，不能替代 push 侧参数。
- main 阶段的边界是“不获取其它分支”，所以不能在 `sync_main()` 中使用 `git fetch origin --prune`。该命令保留在 `sync_work()`，因此 main push 被拒绝时不会提前更新 `origin/other` 或进入 `adrian` 对齐流程。
- `/tmp` 中的备份和测试目录会在隔一段时间或会话恢复后消失；需要长期保留的复现方法必须写入开发备注，不能只记录临时路径。

## 10. 幂等性验证

- 在同一 v3 fixture 中第二次执行完整同步，输出 `adrian 已与 main 一致`、`同步完成`；执行前后完整 `git show-ref` 无差异，`git stash list` 为空，`git status --porcelain` 为空。
- 第一次成功场景验证了 main 从旧 SHA 更新到上游 SHA、`origin/main` 被本地 hook 接受、`adrian` 阶段继续执行；拒绝场景验证了 `origin/main` 保持旧 SHA且不进入工作分支阶段。
- 真实仓库只发生一次事故性完整执行，没有为了测试幂等而再次对真实仓库运行。

## 11. 可复用复核语句

在真实仓库复核当前状态：

```bash
cd /Users/vincent/workspace/16_AI/dify
git status --short --branch
git stash list
git rev-parse main origin/main upstream/main adrian origin/adrian
git for-each-ref --format='%(refname:short) %(objectname)' refs/remotes/upstream
git log -1 --oneline main
```

复核脚本关键调用顺序：

```bash
sed -n '231,282p' scripts/sync.sh
bash -n scripts/sync.sh
```

预期：`231–235` 行是两条带 `--no-tags` 的显式 main fetch；dry-run 和正常 main push 都带 `--force-with-lease --no-follow-tags`；`sync_work()` 内仍保留 `git fetch "$MAIN_REMOTE" --prune`。

重跑隔离测试：将本文附录中的完整代码块保存为新的临时目录下的 `run.sh`，然后执行：

```bash
root="$(mktemp -d /tmp/dify-sync-replay.XXXXXX)"
TEST_ROOT="$root" \
SYNC_SCRIPT=/Users/vincent/workspace/16_AI/dify/scripts/sync.sh \
bash /path/to/run.sh
```

前置条件：本机有 `bash`、`git`、`python3`；`TEST_ROOT` 是本次新建的空目录；不需要网络或真实 GitHub 凭证。成功时应输出 `git command assertions passed` 和 `PASS: actual scripts/sync.sh main scope and work-stage fetch verified`。测试器只操作 `TEST_ROOT` 下的本地仓库，并会在 cwd/remote 不符合预期时拒绝调用被测脚本。

## 12. 遗留与后续

- 是否将 `origin/main` 和本地 `main` 回退到 `519ef8b8c2`，以及是否删除远端 `adrian`，必须由用户明确决定。回退 main 属于反向历史操作；删除远端分支也属于不可逆的远端写操作，当前均未执行。
- 旧 main 是新 main 的祖先，因此本次没有 fork 独有提交被丢弃；但这并不意味着可以未经确认地改写或删除远端引用。
- `.git/config` 的 `remote.upstream.fetch` 仍是通配 refspec。脚本内显式 refspec 只取 main，手工执行不带 refspec 的 `git fetch upstream` 仍可能获取全部上游分支。
- 本次没有运行 ShellCheck，因为本机未安装；验证依据是 `bash -n`、实际 fixture 行为测试和真实事故输出，不把未运行的检查写成已通过。
- 2026-12-22 台账记录的旧临时 pack、网络抖动等遗留事项不在本次操作范围内，未清理或改动。

## 附录：隔离测试器完整原文

以下内容与上述 sha256 的 189 行 `run.sh` 完全一致；保存时保留 shebang，用 `bash run.sh` 执行，无需添加可执行位。

```bash
#!/usr/bin/env bash
set -euo pipefail

ROOT="${TEST_ROOT:?}"
SCRIPT="${SYNC_SCRIPT:?}"
REAL_GIT="$(command -v git)"
UPSTREAM="$ROOT/upstream.git"
ORIGIN="$ROOT/origin.git"
SEED="$ROOT/seed"
WORK="$ROOT/work"
WORK_REAL=""

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  exit 1
}

assert_eq() {
  local actual="$1"
  local expected="$2"
  local label="$3"
  [[ "$actual" == "$expected" ]] || fail "$label: expected $expected, got $actual"
}

enter_fixture() {
  [[ -d "$WORK/.git" ]] || fail "fixture work tree missing: $WORK"
  cd "$WORK"
  WORK_REAL="$(pwd -P)"
  local top
  top="$(git rev-parse --show-toplevel)"
  [[ "$top" == "$WORK_REAL" ]] || fail "refusing to run outside fixture: top=$top work=$WORK_REAL"
  assert_eq "$(git remote get-url origin)" "$ORIGIN" "fixture origin URL"
  assert_eq "$(git remote get-url upstream)" "$UPSTREAM" "fixture upstream URL"
}

run_sync() {
  enter_fixture
  PATH="$ROOT/bin:$PATH" \
    GIT_ARGS_LOG="$ROOT/git-args.log" \
    CODEGRAPH_INDEX=off \
    UPSTREAM_URL="$UPSTREAM" \
    FORK_URL="$ORIGIN" \
    bash "$SCRIPT" "$@"
}

git init -q --bare "$UPSTREAM"
git init -q --bare "$ORIGIN"
git -C "$UPSTREAM" symbolic-ref HEAD refs/heads/main
git -C "$ORIGIN" symbolic-ref HEAD refs/heads/main
git init -q "$SEED"
git -C "$SEED" config user.name fixture
git -C "$SEED" config user.email fixture@example.invalid
git -C "$SEED" checkout -q -b main
printf 'initial\n' > "$SEED/file.txt"
git -C "$SEED" add file.txt
git -C "$SEED" commit -qm initial
git -C "$SEED" remote add upstream "$UPSTREAM"
git -C "$SEED" remote add origin "$ORIGIN"
git -C "$SEED" push -q upstream main
git -C "$SEED" push -q origin main
git -C "$SEED" branch other main
git -C "$SEED" push -q origin other

git clone -q "$ORIGIN" "$WORK"
git -C "$WORK" config user.name fixture
git -C "$WORK" config user.email fixture@example.invalid
git -C "$WORK" remote add upstream "$UPSTREAM"
OTHER_OLD="$(git -C "$WORK" rev-parse refs/remotes/origin/other)"
MAIN_OLD="$(git -C "$WORK" rev-parse refs/remotes/origin/main)"
assert_eq "$MAIN_OLD" "$(git -C "$WORK" rev-parse main)" "initial main"

printf 'upstream update\n' >> "$SEED/file.txt"
git -C "$SEED" add file.txt
git -C "$SEED" commit -qm upstream-update
UPSTREAM_MAIN="$(git -C "$SEED" rev-parse HEAD)"
git -C "$SEED" push -q upstream main
git -C "$SEED" push -q origin "$UPSTREAM_MAIN:refs/heads/adrian"

git -C "$SEED" checkout -q other
printf 'other update\n' > "$SEED/other.txt"
git -C "$SEED" add other.txt
git -C "$SEED" commit -qm other-update
OTHER_NEW="$(git -C "$SEED" rev-parse HEAD)"
git -C "$SEED" push -q upstream other
git -C "$SEED" push -q origin other
git -C "$SEED" tag -a upstream-only-tag -m upstream-only-tag other
git -C "$SEED" push -q upstream refs/tags/upstream-only-tag
git -C "$SEED" checkout -q main
git -C "$SEED" tag -a upstream-main-tag -m upstream-main-tag main
git -C "$SEED" push -q upstream refs/tags/upstream-main-tag

git -C "$WORK" fetch -q --no-tags upstream "+refs/heads/main:refs/remotes/upstream/main"
git -C "$WORK" branch adrian "$UPSTREAM_MAIN"
git -C "$WORK" checkout -q adrian
git -C "$WORK" tag -a local-follow-tag -m local-follow-tag "$UPSTREAM_MAIN"
git -C "$WORK" config push.followTags true

mkdir -p "$ROOT/bin"
printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s/git-args.log"\nexec "%s" "$@"\n' "$ROOT" "$REAL_GIT" > "$ROOT/bin/git"
chmod +x "$ROOT/bin/git"

cat > "$ORIGIN/hooks/pre-receive" <<EOF
#!/usr/bin/env bash
deny=0
while read -r old new ref; do
  printf '%s %s %s\\n' "\$old" "\$new" "\$ref" >> "$ROOT/push-refs.log"
  if [[ "\$ref" == "refs/heads/main" && "\$(cat "$ROOT/main-policy")" == "reject" ]]; then
    deny=1
  fi
done
if (( deny )); then
  printf 'fixture rejected main push\\n' >&2
  exit 1
fi
exit 0
EOF
chmod +x "$ORIGIN/hooks/pre-receive"
printf 'allow\n' > "$ROOT/main-policy"
: > "$ROOT/git-args.log"
: > "$ROOT/push-refs.log"

printf '=== dry-run ===\n' >> "$ROOT/git-args.log"
if ! run_sync --dry-run > "$ROOT/dry-run.out" 2>&1; then
  fail "dry-run failed; see $ROOT/dry-run.out"
fi

printf '=== rejected ===\n' >> "$ROOT/git-args.log"
printf 'reject\n' > "$ROOT/main-policy"
if run_sync > "$ROOT/rejected.out" 2>&1; then
  fail "main push unexpectedly succeeded under reject policy"
fi
assert_eq "$(git -C "$WORK" branch --show-current)" "adrian" "branch after rejected push"
assert_eq "$(git -C "$WORK" rev-parse refs/remotes/origin/other)" "$OTHER_OLD" "origin/other tracking before sync_work"
assert_eq "$(git -C "$WORK" rev-parse refs/remotes/origin/main)" "$MAIN_OLD" "origin/main tracking after rejected push"
assert_eq "$(git --git-dir="$ORIGIN" rev-parse refs/heads/main)" "$MAIN_OLD" "origin/main after rejected push"
if git -C "$WORK" show-ref --verify -q refs/remotes/upstream/other; then
  fail "upstream/other was fetched during main-only phase"
fi
assert_eq "$(git -C "$WORK" tag -l upstream-only-tag upstream-main-tag)" "" "upstream tags fetched"

printf '=== success ===\n' >> "$ROOT/git-args.log"
printf 'allow\n' > "$ROOT/main-policy"
if ! run_sync > "$ROOT/success.out" 2>&1; then
  fail "successful sync failed; see $ROOT/success.out"
fi

assert_eq "$(git -C "$WORK" rev-parse main)" "$UPSTREAM_MAIN" "local main"
assert_eq "$(git -C "$WORK" rev-parse refs/remotes/upstream/main)" "$UPSTREAM_MAIN" "upstream/main"
assert_eq "$(git --git-dir="$ORIGIN" rev-parse refs/heads/main)" "$UPSTREAM_MAIN" "origin/main"
assert_eq "$(git -C "$WORK" rev-parse refs/remotes/origin/other)" "$OTHER_NEW" "sync_work origin fetch"
assert_eq "$(git -C "$WORK" branch --show-current)" "adrian" "final branch"
assert_eq "$(git -C "$WORK" tag -l upstream-only-tag upstream-main-tag)" "" "upstream tags after success"
assert_eq "$(git -C "$WORK" for-each-ref --format='%(refname)' refs/remotes/upstream)" "refs/remotes/upstream/main" "upstream remote-tracking refs"
assert_eq "$(git ls-remote --tags "$ORIGIN")" "" "tags on origin"
if grep -q 'refs/tags/' "$ROOT/push-refs.log"; then
  fail "a tag was pushed: $(grep 'refs/tags/' "$ROOT/push-refs.log")"
fi
MAIN_PUSHES="$(grep -c ' refs/heads/main$' "$ROOT/push-refs.log" || true)"
assert_eq "$MAIN_PUSHES" "2" "main push attempts logged"

python3 - "$ROOT/git-args.log" <<'PY'
import sys
from pathlib import Path
text = Path(sys.argv[1]).read_text()
blocks = text.split("=== ")[1:]
assert len(blocks) == 3, len(blocks)
for block in blocks:
    name, _, body = block.partition(" ===\n")
    lines = [line for line in body.splitlines() if line]
    fetches = [line for line in lines if line.startswith("fetch ")]
    pushes = [line for line in lines if line.startswith("push ")]
    if name == "dry-run":
        assert not fetches, fetches
        assert not pushes, pushes
        continue
    push_index = next(i for i, line in enumerate(lines) if line.startswith("push "))
    before = lines[:push_index]
    main_fetches = [line for line in before if line.startswith("fetch ")]
    expected = [
        "fetch --no-tags upstream +refs/heads/main:refs/remotes/upstream/main",
        "fetch --no-tags origin +refs/heads/main:refs/remotes/origin/main",
    ]
    assert main_fetches == expected, (name, main_fetches)
    assert lines[push_index] == "push --force-with-lease --no-follow-tags origin main", (name, lines[push_index])
    assert not any("--prune" in line for line in main_fetches)
print("git command assertions passed")
PY

printf 'PASS: actual scripts/sync.sh main scope and work-stage fetch verified\n'
```
