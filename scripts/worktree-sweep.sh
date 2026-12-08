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

# Worktrees come from each configured project's own registrations (<common>/worktrees/*), never
# from a .git file inside a worktree, which a model run can rewrite.
"${PLUGIN_ROOT}/scripts/ea-config.sh" dump 2>/dev/null \
  | sed -nE 's/^projects\.[^.]+\.path=//p' | sort -u | while IFS= read -r proj; do
  proj="${proj/#\~/$HOME}"
  [ -d "$proj" ] || continue
  common="$(repo_common_dir "$proj")" || continue
  for admin in "$common"/worktrees/*; do
    [ -f "$admin/gitdir" ] || continue
    # gitdir is written once, at `worktree add`: its age is the worktree's.
    [ $((NOW - $(mtime "$admin/gitdir"))) -ge "$AGE" ] || continue
    wt="$(dirname "$(cat "$admin/gitdir")")"
    agent_worktree_idle "$wt" "$common" || continue
    wt="$(cd "$wt" && pwd -P)"
    remove_agent_worktree "$common" "$wt" && echo "worktree-sweep: removed idle ${wt}" >> "$LOG_FILE"
  done
done
exit 0
