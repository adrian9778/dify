#!/usr/bin/env bash
set -euo pipefail

UPSTREAM_REMOTE="${UPSTREAM_REMOTE:-upstream}"
UPSTREAM_URL="${UPSTREAM_URL:-https://github.com/langgenius/dify.git}"
MAIN_REMOTE="${MAIN_REMOTE:-origin}"
FORK_URL="${FORK_URL:-git@github.adrian9778:adrian9778/dify.git}"
MAIN_BRANCH="${MAIN_BRANCH:-main}"
DOCS_BRANCH="${DOCS_BRANCH:-adrian}"
SYNC_MODE="${SYNC_MODE:-merge}"
CODEGRAPH_INDEX="${CODEGRAPH_INDEX:-auto}"
IGNORE_DIRS=(.codegraph .progress)

DRY_RUN=0
STASHED=0
STASH_SHA=""
BACKUP_BRANCH=""
WORKTREE_DIRTY=0

log() {
  printf '\033[1;34m[sync]\033[0m %s\n' "$*"
}

warn() {
  printf '\033[1;33m[sync]\033[0m %s\n' "$*"
}

die() {
  printf '\033[1;31m[sync]\033[0m %s\n' "$*" >&2
  exit 1
}

run() {
  if (( DRY_RUN )); then
    log "(dry-run) $*"
  else
    log "$*"
    "$@"
  fi
}

usage() {
  cat <<'EOF'
用法:
  ./scripts/sync.sh --dry-run
  ./scripts/sync.sh
  SYNC_MODE=rebase ./scripts/sync.sh

模式:
  merge   默认；保留工作分支原提交 SHA，不重写历史，普通推送
  rebase  线性历史；改写工作分支独有提交 SHA，使用 --force-with-lease

可覆盖环境变量:
  UPSTREAM_REMOTE  默认 upstream（官方只读上游）
  UPSTREAM_URL     默认 https://github.com/langgenius/dify.git
  MAIN_REMOTE      默认 origin（自己的 fork）
  FORK_URL         默认 git@github.adrian9778:adrian9778/dify.git；仅远端缺失时添加
  MAIN_BRANCH      默认 main
  DOCS_BRANCH      默认 adrian；不存在时首次创建
  SYNC_MODE        merge 或 rebase
  CODEGRAPH_INDEX  auto、on 或 off

安全边界:
  上游只读，绝不推送；main 会被硬重置到上游；只在 DOCS_BRANCH 上对齐工作分支。
  main 阶段只获取 upstream/main 和 origin/main，不获取其它分支或 tags；
  只推送 origin/main，不跟随推送本地 tags；随后才处理 DOCS_BRANCH。
  未提交改动（含未跟踪文件）只 stash，不同步提交，不触碰用户已有 stash。
EOF
}

while (($# > 0)); do
  case "$1" in
    --dry-run)
      DRY_RUN=1
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      usage >&2
      die "未知参数: $1"
      ;;
  esac
  shift
done

remote_exists() {
  git remote get-url "$1" >/dev/null 2>&1
}

cd_to_git_root() {
  local toplevel
  toplevel="$(git rev-parse --show-toplevel 2>/dev/null)" || die "当前目录不在 git 仓库中"
  cd "$toplevel"
}

ensure_remotes() {
  local upstream_effective=""
  local main_effective=""

  if remote_exists "$UPSTREAM_REMOTE"; then
    upstream_effective="$(git remote get-url "$UPSTREAM_REMOTE")"
    if [[ -n "$UPSTREAM_URL" && "$upstream_effective" != "$UPSTREAM_URL" ]]; then
      warn "远端 ${UPSTREAM_REMOTE} 的实际 URL 与 UPSTREAM_URL 不同，继续使用实际 URL"
    fi
  else
    [[ -n "$UPSTREAM_URL" ]] || die "远端 ${UPSTREAM_REMOTE} 不存在，请设置 UPSTREAM_URL"
    upstream_effective="$UPSTREAM_URL"
  fi

  if remote_exists "$MAIN_REMOTE"; then
    main_effective="$(git remote get-url "$MAIN_REMOTE")"
  else
    [[ -n "$FORK_URL" ]] || die "远端 ${MAIN_REMOTE} 不存在，请设置 FORK_URL 或先添加该远端"
    main_effective="$FORK_URL"
  fi

  [[ "$UPSTREAM_REMOTE" != "$MAIN_REMOTE" ]] || die "UPSTREAM_REMOTE 与 MAIN_REMOTE 不能相同"
  if [[ -n "$upstream_effective" && "$upstream_effective" == "$main_effective" ]]; then
    die "上游与推送目标 URL 相同，拒绝向非 fork 远端强推 main"
  fi

  if ! remote_exists "$UPSTREAM_REMOTE"; then
    run git remote add "$UPSTREAM_REMOTE" "$UPSTREAM_URL"
  fi
  if ! remote_exists "$MAIN_REMOTE"; then
    run git remote add "$MAIN_REMOTE" "$FORK_URL"
  fi
}

stash_workdir() {
  if [[ -z "$(git status --porcelain)" ]]; then
    STASHED=0
    return
  fi
  WORKTREE_DIRTY=1
  if (( DRY_RUN )); then
    log "(dry-run) 将执行 git stash push --include-untracked"
    STASHED=0
    return
  fi

  local output
  output="$(git stash push --include-untracked -m "sync.sh auto-stash $(date '+%F %T')")" || die "stash 失败"
  log "$output"
  STASHED=1
  STASH_SHA="$(git rev-parse 'stash@{0}' 2>/dev/null || true)"
}

restore_one_stash() {
  if (( STASHED == 0 )); then
    return 0
  fi
  if [[ -z "$STASH_SHA" ]]; then
    warn "未记录本次 stash 的 SHA，跳过自动还原；请手动检查 git stash list"
    return 0
  fi

  local match
  match="$(git stash list --format='%H %gd' | awk -v s="$STASH_SHA" '$1 == s {print $2; exit}')"
  if [[ -z "$match" ]]; then
    warn "本次脚本创建的 stash 已不在栈中，跳过还原"
    STASHED=0
    return 0
  fi

  if git stash apply --index "$match"; then
    if git stash drop "$match" >/dev/null 2>&1; then
      STASHED=0
    else
      warn "改动已还原，但删除 ${match} 失败；请确认后手动删除该条 stash"
      STASHED=0
    fi
  else
    warn "stash 还原发生冲突，本次改动完整保留在 ${match}；请手动处理，不要执行 git stash clear"
    return 1
  fi
}

cleanup_backup() {
  if [[ -z "$BACKUP_BRANCH" ]]; then
    return 0
  fi
  if ! git show-ref --verify -q "refs/heads/${BACKUP_BRANCH}"; then
    BACKUP_BRANCH=""
    return 0
  fi
  if run git branch -D "$BACKUP_BRANCH"; then
    BACKUP_BRANCH=""
  else
    warn "备份分支 ${BACKUP_BRANCH} 删除失败，请确认后手动删除"
  fi
}

restore_on_failure() {
  local rc=$?
  trap - EXIT

  git rebase --abort >/dev/null 2>&1 || true
  git merge --abort >/dev/null 2>&1 || true

  if git show-ref --verify -q "refs/heads/${DOCS_BRANCH}"; then
    if (( STASHED == 1 || WORKTREE_DIRTY == 0 )); then
      git checkout -f "$DOCS_BRANCH" >/dev/null 2>&1 || true
    else
      git checkout "$DOCS_BRANCH" >/dev/null 2>&1 || true
    fi
  fi

  if [[ -n "$BACKUP_BRANCH" ]] && git show-ref --verify -q "refs/heads/${BACKUP_BRANCH}"; then
    if [[ "$(git branch --show-current 2>/dev/null || true)" == "$DOCS_BRANCH" ]]; then
      git reset --hard "$BACKUP_BRANCH" >/dev/null 2>&1 || true
    fi
  elif (( STASHED == 1 || WORKTREE_DIRTY == 0 )); then
    git reset --hard >/dev/null 2>&1 || true
  fi

  if (( STASHED == 1 )); then
    warn "中途失败（rc=${rc}），正在还原本次自动 stash"
    restore_one_stash || true
  fi

  if [[ -n "$BACKUP_BRANCH" ]] && git show-ref --verify -q "refs/heads/${BACKUP_BRANCH}"; then
    warn "${DOCS_BRANCH} 已恢复到同步前状态，${BACKUP_BRANCH} 保留为回滚锚点；确认后执行 git branch -D ${BACKUP_BRANCH}"
  fi

  exit "$rc"
}

sync_main() {
  run git fetch --no-tags "$UPSTREAM_REMOTE" \
    "+refs/heads/${MAIN_BRANCH}:refs/remotes/${UPSTREAM_REMOTE}/${MAIN_BRANCH}"
  run git fetch --no-tags "$MAIN_REMOTE" \
    "+refs/heads/${MAIN_BRANCH}:refs/remotes/${MAIN_REMOTE}/${MAIN_BRANCH}"

  if (( DRY_RUN )); then
    log "(dry-run) 跳过 main 比较和 reset；实际执行时将严格对齐 ${UPSTREAM_REMOTE}/${MAIN_BRANCH}"
    run git push --force-with-lease --no-follow-tags "$MAIN_REMOTE" "$MAIN_BRANCH"
    return 0
  fi

  git rev-parse --verify "${UPSTREAM_REMOTE}/${MAIN_BRANCH}^{commit}" >/dev/null \
    || die "找不到 ${UPSTREAM_REMOTE}/${MAIN_BRANCH}"

  local local_main
  local upstream_main
  local_main="$(git rev-parse "${MAIN_BRANCH}^{commit}")"
  upstream_main="$(git rev-parse "${UPSTREAM_REMOTE}/${MAIN_BRANCH}^{commit}")"

  if [[ "$local_main" == "$upstream_main" ]]; then
    log "${MAIN_BRANCH} 已与上游一致"
  else
    local ahead
    ahead="$(git rev-list --count "${upstream_main}..${local_main}")"
    if (( ahead > 0 )); then
      warn "本地 ${MAIN_BRANCH} 有 ${ahead} 个 fork 独有提交，将被 reset --hard 丢弃；可通过 reflog 找回"
    fi
    run git checkout "$MAIN_BRANCH"
    run git reset --hard "$upstream_main"
  fi

  run git push --force-with-lease --no-follow-tags "$MAIN_REMOTE" "$MAIN_BRANCH"
}

sync_work() {
  local local_existed=1
  if ! git show-ref --verify -q "refs/heads/${DOCS_BRANCH}"; then
    local_existed=0
  fi

  if (( local_existed == 1 )); then
    run git checkout "$DOCS_BRANCH"
  fi

  if (( DRY_RUN )); then
    log "(dry-run) 将校验 ${DOCS_BRANCH} 与 ${MAIN_REMOTE}/${DOCS_BRANCH} 是否一致，并以 ${SYNC_MODE} 模式对齐 ${MAIN_BRANCH}"
    return 0
  fi

  run git fetch "$MAIN_REMOTE" --prune

  local remote_exists=0
  if git show-ref --verify -q "refs/remotes/${MAIN_REMOTE}/${DOCS_BRANCH}"; then
    remote_exists=1
  fi

  if (( local_existed == 0 )); then
    if (( remote_exists == 1 )); then
      run git checkout -b "$DOCS_BRANCH" "${MAIN_REMOTE}/${DOCS_BRANCH}"
    else
      run git checkout -b "$DOCS_BRANCH" "$MAIN_BRANCH"
      run git push -u "$MAIN_REMOTE" "$DOCS_BRANCH"
      return 0
    fi
  fi

  local local_sha
  local remote_sha
  local_sha="$(git rev-parse "${DOCS_BRANCH}^{commit}")"

  if (( remote_exists == 1 )); then
    remote_sha="$(git rev-parse "${MAIN_REMOTE}/${DOCS_BRANCH}^{commit}")"
    if [[ "$local_sha" != "$remote_sha" ]]; then
      die "本地 ${DOCS_BRANCH} 与 ${MAIN_REMOTE}/${DOCS_BRANCH} 不一致，请先手动处理"
    fi
  else
    run git push -u "$MAIN_REMOTE" "$DOCS_BRANCH"
    remote_sha="$local_sha"
  fi

  local main_sha
  main_sha="$(git rev-parse "${MAIN_BRANCH}^{commit}")"
  if [[ "$remote_sha" == "$main_sha" ]]; then
    log "${DOCS_BRANCH} 已与 ${MAIN_BRANCH} 一致"
    return 0
  fi

  local backup="${DOCS_BRANCH}-backup"
  run git branch -f "$backup" "$DOCS_BRANCH"
  BACKUP_BRANCH="$backup"

  local base
  local unique
  base="$(git merge-base "$DOCS_BRANCH" "$MAIN_BRANCH")"
  unique="$(git rev-list --count "${base}..${DOCS_BRANCH}")"

  if (( unique == 0 )); then
    log "${DOCS_BRANCH} 无独有提交，将快进到 ${MAIN_BRANCH}"
    run git reset --hard "$MAIN_BRANCH"
    run git push "$MAIN_REMOTE" "$DOCS_BRANCH"
    cleanup_backup
    return 0
  fi

  if [[ "$SYNC_MODE" == "rebase" ]]; then
    log "${DOCS_BRANCH} 有 ${unique} 个独有提交，使用 rebase 逐个重放到 ${MAIN_BRANCH} 之后"
    run git rebase "$MAIN_BRANCH"
    run git push --force-with-lease "$MAIN_REMOTE" "$DOCS_BRANCH"
    run git reset --hard "${MAIN_REMOTE}/${DOCS_BRANCH}"
  else
    log "${DOCS_BRANCH} 有 ${unique} 个独有提交，使用 merge 保留原提交 SHA"
    if git merge-base --is-ancestor "$MAIN_BRANCH" "$DOCS_BRANCH"; then
      log "${MAIN_BRANCH} 已包含在 ${DOCS_BRANCH} 中，无需再次合并"
    else
      run git merge --no-edit -m "merge: 同步 ${MAIN_BRANCH} 到 ${DOCS_BRANCH}" "$MAIN_BRANCH"
    fi
    run git push "$MAIN_REMOTE" "$DOCS_BRANCH"
  fi

  cleanup_backup
}

ensure_ignored() {
  local name="$1"
  local current
  current="$(git branch --show-current)"

  if [[ "$current" == "$MAIN_BRANCH" ]]; then
    if ! git check-ignore -q "${name}/"; then
      warn "${name}/ 未被 gitignore 覆盖，但当前位于 ${MAIN_BRANCH}；请在 ${DOCS_BRANCH} 的 .gitignore 中添加 ${name}/"
    fi
    return 0
  fi

  local -a paths=()
  local path
  while IFS= read -r path; do
    [[ -n "$path" ]] && paths+=("$path")
  done < <(find . -name .git -prune -o -type d -name "$name" -print 2>/dev/null)

  if (( ${#paths[@]} == 0 )); then
    return 0
  fi

  local missing=0
  for path in "${paths[@]}"; do
    if ! git check-ignore -q "${path}/"; then
      missing=1
    fi
  done
  if (( missing == 0 )); then
    return 0
  fi

  if [[ -f .gitignore ]] && grep -Fqx "${name}/" .gitignore >/dev/null 2>&1; then
    warn ".gitignore 已有 ${name}/，但未覆盖现有目录；为避免重复追加，未自动修改"
    return 0
  fi

  if (( DRY_RUN )); then
    log "(dry-run) 将向 .gitignore 追加 ${name}/"
  else
    printf '\n%s/\n' "$name" >> .gitignore
    warn "已向当前分支的 .gitignore 追加 ${name}/（未提交）"
  fi
}

finalize_codegraph() {
  if [[ "$CODEGRAPH_INDEX" == "off" ]]; then
    return 0
  fi

  local dir
  for dir in "${IGNORE_DIRS[@]}"; do
    ensure_ignored "$dir" || warn "检查 ${dir}/ 的 gitignore 状态失败"
  done

  if ! command -v codegraph >/dev/null 2>&1; then
    if [[ "$CODEGRAPH_INDEX" == "on" ]]; then
      die "CODEGRAPH_INDEX=on，但 PATH 上找不到 codegraph"
    fi
    warn "未找到 codegraph，跳过索引刷新"
    return 0
  fi

  if ! run codegraph status; then
    warn "codegraph status 失败，继续执行增量同步"
  fi
  if [[ -d .codegraph ]]; then
    if ! run codegraph sync; then
      warn "codegraph sync 失败；代码同步本身已成功"
    fi
  else
    if ! run codegraph init -y; then
      warn "codegraph init 失败；代码同步本身已成功"
    fi
  fi
}

cd_to_git_root
[[ -n "$(git branch --show-current)" ]] || die "当前处于 detached HEAD，请先切换到分支"

[[ "$SYNC_MODE" == "merge" || "$SYNC_MODE" == "rebase" ]] \
  || die "SYNC_MODE 只能是 merge 或 rebase，当前值: ${SYNC_MODE}"
[[ "$CODEGRAPH_INDEX" == "auto" || "$CODEGRAPH_INDEX" == "on" || "$CODEGRAPH_INDEX" == "off" ]] \
  || die "CODEGRAPH_INDEX 只能是 auto、on 或 off，当前值: ${CODEGRAPH_INDEX}"
[[ -n "$DOCS_BRANCH" ]] || die "DOCS_BRANCH 不能为空"
[[ "$DOCS_BRANCH" != "$MAIN_BRANCH" ]] || die "DOCS_BRANCH 不能与 MAIN_BRANCH 相同"
[[ "$UPSTREAM_REMOTE" != "$MAIN_REMOTE" ]] || die "UPSTREAM_REMOTE 与 MAIN_REMOTE 不能相同"
git check-ref-format --branch "$MAIN_BRANCH" >/dev/null 2>&1 || die "非法 MAIN_BRANCH: ${MAIN_BRANCH}"
git check-ref-format --branch "$DOCS_BRANCH" >/dev/null 2>&1 || die "非法 DOCS_BRANCH: ${DOCS_BRANCH}"
git show-ref --verify -q "refs/heads/${MAIN_BRANCH}" || die "本地 ${MAIN_BRANCH} 不存在，请先从上游创建"

ensure_remotes
trap restore_on_failure EXIT
stash_workdir
sync_main
sync_work
trap - EXIT
if ! restore_one_stash; then
  warn "代码同步已完成，但工作区改动还原失败；本次 stash 仍保留，请手动处理后再继续"
  exit 1
fi
finalize_codegraph
log "同步完成: ${MAIN_BRANCH} 已对齐上游，${DOCS_BRANCH} 已按 ${SYNC_MODE} 模式对齐"
