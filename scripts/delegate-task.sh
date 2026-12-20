#!/bin/bash
# delegate-task.sh — the bash side of a delegated codex task (scripts/delegate.py runs it; never
# model-run). The agent only edits files; this owns the worktree, verification, commit and cleanup.
# Every git call names the gitdir from the project's own worktree registrations (worktree_admin)
# and disables hooks and fsmonitor, so nothing the agent wrote in the worktree (a rewritten .git
# file, a hooks dir) can redirect or run code through git.
#
#   prepare <project> <job-id> <worktree> <branch> [<base>]
#       New worktree on <branch> from origin/<base> (default: the remote's default branch), then
#       exec.worktree_setup. Prints base=, base_sha=, stale=, admin=, setup= lines.
#   verify <worktree> <admin> <outdir> <timeout> <sandbox 1|0> <message-file> [<command>...]
#       Stages every changed path but untracked build artifacts (artifact_path), runs each command, and on success commits the staged content
#       and prints the sha. Staging comes first so a check (agent-written code) cannot change
#       what is committed. 0 committed; 10 no change; 11 stray files; 12 a check failed; 3 the
#       verification sandbox is unusable. On failure the index is reset and digest.txt written.
#       Seals first.
#   seal <worktree> <admin>
#       Restores <worktree>/.git to the registered gitdir and deletes any other .git in the tree,
#       so a human's git in a kept worktree never reads agent-written git config. After every turn.
#   cleanup <project-path> <worktree> <branch> [--force]
#       0 removed (worktree and branch); 1 kept, reason on stdout (uncommitted work other than
#       build artifacts, or commits on no remote ref).
set -uo pipefail

PLUGIN_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=lib-paths.sh
. "${PLUGIN_ROOT}/scripts/lib-paths.sh"
# shellcheck source=lib-confined-run.sh
. "${PLUGIN_ROOT}/scripts/lib-confined-run.sh"
# shellcheck source=lib-stray.sh
. "${PLUGIN_ROOT}/scripts/lib-stray.sh"

AGENT_DIR="$EA_AGENT_DIR"
LOG_FILE="${DG_LOG:-/dev/null}"
WT_ROOT="${EA_AGENT_DIR}/delegate/worktrees"
DIGEST_LINES=80
log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >> "$LOG_FILE"; }
die() { echo "delegate-task: $*" >&2; exit 2; }

# g <admin> <worktree> <git args...>
g() {
  local admin="$1" wt="$2"; shift 2
  git --literal-pathspecs --git-dir="$admin" --work-tree="$wt" -c core.fsmonitor=false \
    -c core.hooksPath=/dev/null -c core.quotePath=false "$@"
}

under_root() {
  local root; root="$(cd "$WT_ROOT" 2>/dev/null && pwd -P)" || return 1
  case "$1" in "$root"/?*) return 0 ;; *) return 1 ;; esac
}

cmd_prepare() {
  local project="$1" id="$2" wt="$3" branch="$4" base="${5:-}" path common admin
  path="$(yaml_project_scalar "$project" path)"
  path="${path/#\~/$HOME}"
  [ -d "$path" ] || die "project ${project} has no checkout at '${path}'"
  mkdir -p "$WT_ROOT"
  case "$wt" in "$(cd "$WT_ROOT" && pwd -P)"/?*) ;; *) die "worktree ${wt} is not under ${WT_ROOT}" ;; esac
  create_run_worktree "$path" "$id" "$base" "$wt" || die "could not create a worktree for ${project} (see ${LOG_FILE})"
  common="$(repo_common_dir "$path")" || die "no git repository at ${path}"
  admin="$(worktree_admin "$common" "$(cd "$wt" && pwd -P)")" || die "worktree ${wt} is not registered in ${common}"
  g "$admin" "$wt" checkout -q -b "$branch" >>"$LOG_FILE" 2>&1 || die "could not create branch ${branch}"
  prepare_run_worktree "$project" "$wt"
  printf 'base=%s\nbase_sha=%s\nstale=%s\nadmin=%s\nsetup=%s\n' \
    "$WT_BASE" "$(g "$admin" "$wt" rev-parse HEAD)" "$WT_STALE" "$admin" "$WT_SETUP"
}

cmd_seal() {
  local wt="$1" admin="$2" want f rel
  under_root "$wt" || die "worktree ${wt} is not under ${WT_ROOT}"
  want="gitdir: ${admin}"
  if [ -L "$wt/.git" ] || [ "$(cat "$wt/.git" 2>/dev/null)" != "$want" ]; then
    log "seal: restoring ${wt}/.git"
    rm -rf "$wt/.git" && printf '%s\n' "$want" > "$wt/.git" || { echo "could not restore ${wt}/.git"; return 3; }
  fi
  while IFS= read -r -d '' f; do
    rel="${f#"$wt"/}"
    # An initialized submodule's .git is the project's, not the agent's.
    [ "$(g "$admin" "$wt" ls-files -s -- "${rel%/.git}" 2>/dev/null | cut -c1-6)" = 160000 ] && continue
    log "seal: removing ${f}"
    rm -rf "$f"
  done < <(find "$wt" -mindepth 2 -name .git -prune -print0 2>/dev/null)
  return 0
}

# digest <outdir> <text...> — the failure report the next fix turn starts from.
digest() { local out="$1"; shift; printf '%s\n' "$@" > "$out/digest.txt"; }

cmd_verify() {
  local wt="$1" admin="$2" out="$3" secs="$4" sandbox="$5" msg="$6"; shift 6
  local xy path orig stray="" n=0 i=0 rc cmd tmp why esc runner=()
  cmd_seal "$wt" "$admin" || return 3
  mkdir -p "$out"
  : > "$out/changed.z"
  while IFS= read -r -d '' rec; do
    xy="${rec:0:2}" path="${rec:3}"
    [ "$xy" = "??" ] && artifact_path "$path" && continue
    case "$xy" in R*|C*|?R|?C) IFS= read -r -d '' orig; printf '%s\0' "$orig" >> "$out/changed.z" ;; esac
    printf '%s\0' "$path" >> "$out/changed.z"
    n=$((n + 1))
    if [ "$xy" = "??" ] && why="$(stray_kind "$path")"; then stray="${stray}- ${path} (${why})"$'\n'
    else case "/$path" in */.codex/*) stray="${stray}- ${path} (codex config)"$'\n' ;; esac; fi
  done < <(g "$admin" "$wt" status --porcelain=v1 -z --untracked-files=all --ignore-submodules=all)
  if [ "$n" = 0 ]; then
    digest "$out" "The worktree has no changes: nothing was edited, so there is nothing to commit."
    return 10
  fi
  if [ -n "$stray" ]; then
    digest "$out" "These new files look like local leftovers, not part of the change. Delete them:" "$stray"
    return 11
  fi
  g "$admin" "$wt" add --pathspec-from-file="$out/changed.z" --pathspec-file-nul >>"$LOG_FILE" 2>&1 \
    || { echo "git add failed in ${wt}"; return 3; }
  if [ "$sandbox" = 1 ]; then
    runner=( "${EA_CODEX_BIN:?}" sandbox --permission-profile :workspace --cd "$wt" -- )
    esc="$out/.sandbox-escape"; rm -f "$esc"
    if ! ( cd "$wt" && with_timeout 60 "${runner[@]}" true ) </dev/null >>"$LOG_FILE" 2>&1; then
      g "$admin" "$wt" reset -q >>"$LOG_FILE" 2>&1
      echo "codex sandbox cannot run in ${wt}; set agent.delegate.task.verify_sandbox: false to verify without it"
      return 3
    fi
    ( cd "$wt" && with_timeout 60 "${runner[@]}" sh -c 'echo x > "$1"' ea-sandbox-probe "$esc" ) </dev/null >/dev/null 2>&1
    if [ -e "$esc" ]; then
      rm -f "$esc"; g "$admin" "$wt" reset -q >>"$LOG_FILE" 2>&1
      echo "the verification sandbox let a write escape ${wt}; refusing to run checks in it"
      return 3
    fi
  fi
  for cmd in "$@"; do
    i=$((i + 1))
    tmp="$(mktemp -d /tmp/ea-verify.XXXXXX)" || { g "$admin" "$wt" reset -q; echo "no temp dir for check ${i}"; return 3; }
    rc=0
    ( cd "$wt" && with_timeout "$secs" ${runner[@]+"${runner[@]}"} env -i PATH="$PATH" HOME="$HOME" \
        USER="${USER:-}" LANG="${LANG:-C.UTF-8}" ${SSL_CERT_FILE:+"SSL_CERT_FILE=$SSL_CERT_FILE"} \
        TMPDIR="$tmp" bash -c "$cmd" ) </dev/null > "$out/check-${i}.log" 2>&1 || rc=$?
    rm -rf "$tmp"
    log "check ${i} exit ${rc}: ${cmd}"
    if [ "$rc" != 0 ]; then
      g "$admin" "$wt" reset -q >>"$LOG_FILE" 2>&1
      local what="exited ${rc}"
      [ "$rc" = 124 ] && what="timed out after ${secs}s"
      digest "$out" "This check ${what}:" "" "    ${cmd}" "" "Last ${DIGEST_LINES} lines of its output:" "" '```' \
        "$(tail -n "$DIGEST_LINES" "$out/check-${i}.log" | cut -c1-400)" '```'
      return 12
    fi
  done
  with_timeout 120 git --literal-pathspecs --git-dir="$admin" --work-tree="$wt" -c core.fsmonitor=false \
    -c core.hooksPath=/dev/null commit -q --no-verify -F "$msg" </dev/null >>"$LOG_FILE" 2>&1 \
    || { g "$admin" "$wt" reset -q; echo "git commit failed in ${wt} (see ${LOG_FILE})"; return 3; }
  g "$admin" "$wt" rev-parse HEAD
}

# has_work <admin> <worktree> — uncommitted changes other than untracked build artifacts.
has_work() {
  local rec
  while IFS= read -r -d '' rec; do
    [ "${rec:0:2}" = "??" ] && artifact_path "${rec:3}" && continue
    return 0
  done < <(g "$1" "$2" status --porcelain=v1 -z --untracked-files=all --ignore-submodules=all 2>/dev/null)
  return 1
}

cmd_cleanup() {
  local path="$1" wt="$2" branch="$3" force="${4:-}" common admin real n
  common="$(repo_common_dir "$path")" || die "no git repository at ${path}"
  if [ -d "$wt" ]; then
    real="$(cd "$wt" && pwd -P)"
    under_root "$real" || die "worktree ${wt} is not under ${WT_ROOT}"
    if [ "$force" != --force ] && admin="$(worktree_admin "$common" "$real")" && has_work "$admin" "$real"; then
      echo "uncommitted changes in ${wt}"; return 1
    fi
  fi
  if git -C "$path" show-ref --verify --quiet "refs/heads/${branch}"; then
    n="$(git -C "$path" rev-list --count "refs/heads/${branch}" --not --remotes 2>/dev/null)"
    if [ "$force" != --force ] && [ "${n:-1}" != 0 ]; then
      echo "${branch} has ${n:-unknown} commit(s) on no remote ref"; return 1
    fi
  fi
  [ -d "$wt" ] && remove_agent_worktree "$common" "$real"
  git --git-dir="$common" worktree prune >>"$LOG_FILE" 2>&1
  if git -C "$path" show-ref --verify --quiet "refs/heads/${branch}"; then
    git -C "$path" branch -q -D "$branch" >>"$LOG_FILE" 2>&1 || { echo "could not delete ${branch}"; return 1; }
  fi
  return 0
}

case "${1:-}" in
  prepare) shift; [ $# -ge 4 ] || die "usage: prepare <project> <job-id> <worktree> <branch> [<base>]"; cmd_prepare "$@" ;;
  verify)  shift; [ $# -ge 6 ] || die "usage: verify <worktree> <admin> <outdir> <timeout> <sandbox> <message-file> [cmd...]"; cmd_verify "$@" ;;
  seal)    shift; [ $# -eq 2 ] || die "usage: seal <worktree> <admin>"; cmd_seal "$@" ;;
  cleanup) shift; [ $# -ge 3 ] || die "usage: cleanup <project-path> <worktree> <branch> [--force]"; cmd_cleanup "$@" ;;
  *) die "usage: delegate-task.sh prepare|verify|seal|cleanup ..." ;;
esac
