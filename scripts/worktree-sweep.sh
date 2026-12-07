#!/bin/bash
# worktree-sweep.sh — remove idle engineer-agent worktrees that a killed or crashed run left behind.
# Run by queue-hygiene.sh. A leaked worktree keeps its branch checked out, and git lets a branch be
# checked out in only one worktree, so it blocks every later run on that branch.
#
# Removed only when agent_worktree_idle holds (no uncommitted or untracked work, no live run, no
# process working in it) and it is at least EA_WORKTREE_SWEEP_AGE seconds old (default 1h), which
# covers a run between creating its worktree and marking itself in flight. Removing one loses
# nothing: its branch and commits stay in the repo. Kept worktrees are not logged: this runs every
# hygiene tick.
#
# Usage: worktree-sweep.sh [--log <file>]
set -uo pipefail

PLUGIN_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=lib-paths.sh
. "${PLUGIN_ROOT}/scripts/lib-paths.sh"
# shellcheck source=lib-confined-run.sh
. "${PLUGIN_ROOT}/scripts/lib-confined-run.sh"

LOG_FILE="${EA_AGENT_DIR}/state/jobs.log"
[ "${1:-}" = --log ] && LOG_FILE="$2"
NOW="${EA_NOW:-$(date +%s)}"
AGE="${EA_WORKTREE_SWEEP_AGE:-3600}"

mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || echo "$NOW"; }

for wt in "${EA_AGENT_DIR}/worktrees"/*; do
  [ -f "$wt/.git" ] || continue
  # .git is "gitdir: <repo>/.git/worktrees/<name>"; its gitdir file is written once, at `worktree add`.
  admin="$(sed -n 's/^gitdir: //p' "$wt/.git")"
  [ -n "$admin" ] && [ -f "$admin/gitdir" ] || continue
  [ $((NOW - $(mtime "$admin/gitdir"))) -ge "$AGE" ] || continue
  agent_worktree_idle "$wt" || continue
  common="$(dirname "$(dirname "$admin")")"
  if git --git-dir="$common" worktree remove --force "$wt" >>"$LOG_FILE" 2>&1; then
    git --git-dir="$common" worktree prune >>"$LOG_FILE" 2>&1
    echo "worktree-sweep: removed idle ${wt}" >> "$LOG_FILE"
  fi
done
exit 0
