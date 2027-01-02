#!/bin/bash
# lib-confined-run.sh — the confined sandbox for a headless `ticket` implementation, shared by the
# approval listener (an Approve tap) and the jira implement-next scheduled job, so there is one
# definition of what a headless ticket run may touch.
#
# Caller provides: AGENT_DIR, LOG_FILE, CLAUDE_BIN, PLUGIN_ROOT, EA_CONFIG_FILE, QA_BUDGET_USD,
# and the functions log and push_ack. Requires lib-paths.sh (yaml_project_scalar & co.).

# shellcheck source=lib-queue.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib-queue.sh"
# shellcheck source=lib-decision-log.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib-decision-log.sh"

. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib-implementation-pr.sh"
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib-workflow-capacity.sh"
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib-workflow-reconcile.sh"

# NO_MEMORY_RULE — appended to every headless prompt below. A queue item is a fact about ONE
# item; a memory is a belief applied to ALL future runs, so an unattended run must not write
# one. This is not hypothetical: on 2026-07-24 a failing cron poll wrote a memory asserting
# `gh` was permanently blocked ("Do not treat this as transient and just rerun"), and every
# later poll loaded it and re-confirmed the wrong conclusion instead of retesting — one flake
# became five identical failures (see CLAUDE.md's headless-run notes).
# The listener is exposed to the SAME pool: memory is keyed by CWD, and this service runs from
# $HOME, so run_generic_execute shares ~/.claude/projects/-home-tom/memory/ with the poll and
# would have loaded that same poisoned file. (The ticket/QA runs cd into a per-run worktree, so
# they get a throwaway namespace — isolated only as a side effect of the path sandbox. Applied
# uniformly here so the guarantee does not depend on that accident.)
NO_MEMORY_RULE="MEMORY: do NOT create or update memory files, and do NOT treat any pre-existing memory as evidence about this run — a wrong conclusion recorded once would otherwise be re-read and re-confirmed by every later run instead of being retested. If a tool or command appears unavailable, establish that fresh THIS run."
# Staging rule for every confined run that commits. confined-push.sh refuses the obvious leftovers;
# this keeps the rest (an untracked scratch file with an ordinary name) out of the commit.
# READ_RULE — a user's own PreToolUse hook may refuse a large Read and name a tool no run is granted.
READ_RULE="If a hook refuses a Read as too large, read the file in parts with offset and limit: the ctx_* tools it may suggest are not available here."
# SHELL_RULE — the Bash allowlist matches one simple command, so every compound form is denied
# and costs a turn.
SHELL_RULE="SHELL: each Bash call must be ONE allowlisted command, run from the current directory; anything else is denied. No cd (give paths instead), and no ;, &&, ||, pipes, \$VAR, \$?, \$(...), backticks, braces, redirects or heredocs. The tool reports each command's exit code: run a probe on its own and read that. Use Read for files (not cat, head, tail or sed -n), Grep and Glob to search (not grep, rg, find or ls -R), and Edit or Write to change files (not sed -i, tee or echo >). ${READ_RULE}"
STAGING_RULE="STAGING: stage files by explicit path only (git add -- <path>...). Never git add -A, git add ., git add --all, git add -u or git commit -a. Before each commit run git status --porcelain and stage only the files this change needs; leave other untracked files (helper scripts, scratch notes, logs) unstaged and uncommitted."

# git/gh verbs for confined runs, enumerated rather than `Bash(git *)` / `Bash(gh *)`. The broad
# prefixes also grant `git -C /elsewhere`, `git -c alias.x='!cmd' x` (arbitrary exec), `gh api -X
# POST`, `gh pr merge` and `gh secret`. A rule is a command PREFIX, so anything may follow it:
#   - no raw `git push`: it takes any refspec (`HEAD:main --force`, `--delete`). Pushes go through
#     confined-push.sh, which pushes one prefixed branch to the same name, never forced.
#   - no `git branch`, `git stash`, plain `git checkout`/`git switch`: a linked worktree shares refs
#     with the user's own checkout, so `branch -f`, `stash clear` or `checkout -B` reach it. New
#     branches only, via `checkout -b` / `switch -c`.
# Residual, accepted: `git diff/log/show --output=<path>` writes a file anywhere,
# and repo-tracked hooks run on `git commit` — the same class as the build commands, which run
# files the model can edit. That is why an UNATTENDED run additionally requires trusted authors
# (job-jira-implement-next.sh), not just these rules.
CONFINED_GIT_READ_RULES=(
  "Bash(git status:*)" "Bash(git diff:*)" "Bash(git log:*)" "Bash(git show:*)"
  "Bash(git rev-parse:*)" "Bash(git symbolic-ref:*)" "Bash(git show-ref:*)" "Bash(git ls-files:*)"
  "Bash(git merge-base:*)"
)
CONFINED_GIT_WRITE_RULES=(
  "${CONFINED_GIT_READ_RULES[@]}"
  "Bash(git checkout -b:*)" "Bash(git switch -c:*)" "Bash(git add:*)" "Bash(git commit:*)"
  "Bash(git restore:*)" "Bash(git rm:*)" "Bash(git mv:*)"
  "Bash(git ls-remote --exit-code --heads origin:*)" "Bash(git ls-remote --heads origin:*)"
  "Bash(${PLUGIN_ROOT}/scripts/confined-push.sh:*)"
)
CONFINED_GH_READ_RULES=(
  "Bash(gh pr view:*)" "Bash(gh pr list:*)" "Bash(gh issue view:*)"
  "Bash(gh auth status:*)" "Bash(gh --version:*)"
)

# In-flight markers: one file per running implementation, state/implement-inflight/<item>, holding
# "<pid>\t<project>". Written by run_ticket_implementation whichever entry point called it, so the
# implement-next job's max_in_flight guard also counts an Approve tap's run on the same project.
# A marker whose pid is dead is stale (crashed run) and does not count.
INFLIGHT_DIR="${EA_AGENT_DIR}/state/implement-inflight"
inflight_begin() { mkdir -p "$INFLIGHT_DIR"; printf '%s\t%s\n' "$(self_pid)" "$2" > "${INFLIGHT_DIR}/$1"; }
inflight_end()   { rm -f "${INFLIGHT_DIR}/$1"; }
# inflight_count <project> — live implementations for this project; reclaims stale markers.
inflight_count() {
  local f pid proj n=0
  for f in "$INFLIGHT_DIR"/*; do
    [ -f "$f" ] || continue
    IFS="	" read -r pid proj < "$f"
    if ! kill -0 "$pid" 2>/dev/null; then rm -f "$f"; continue; fi
    [ "$proj" = "$1" ] && n=$((n+1))
  done
  echo "$n"
}

# branch_holder <project_path> <branch> — the worktree with <branch> checked out, if any. git lets a
# branch be checked out in only one worktree, so this is what blocks a `worktree add` on it.
branch_holder() {
  git -C "$1" worktree list --porcelain 2>/dev/null \
    | awk -v b="branch refs/heads/$2" '/^worktree / { p = substr($0, 10) } $0 == b { print p; exit }'
}

# _cwd_inside <dir> — true when a live process works in <dir> or below it. Unknown counts as true.
_cwd_inside() {
  if [ -e /proc/self/cwd ]; then
    [ -n "$(find /proc/[0-9]*/cwd -maxdepth 0 \( -lname "$1" -o -lname "$1/*" \) -print -quit 2>/dev/null)" ]
  elif command -v lsof >/dev/null 2>&1; then
    lsof -d cwd -Fn 2>/dev/null | awk -v d="$1" 'substr($0, 2) == d || index(substr($0, 2), d "/") == 1 { f = 1 } END { exit !f }'
  else
    return 0
  fi
}

# repo_common_dir <project_path> — the project's shared .git directory, absolute.
repo_common_dir() {
  local c; c="$(git -C "$1" rev-parse --git-common-dir 2>/dev/null)" || return 1
  ( cd "$1" && cd "$c" && pwd -P )
}

# worktree_admin <common> <wt> — the admin dir (<common>/worktrees/<name>) registered for <wt>, an
# absolute, resolved path. Read from the project's own records, never from <wt>/.git, which a model
# run can rewrite.
worktree_admin() {
  local a g
  for a in "$1"/worktrees/*; do
    g="$(cat "$a/gitdir" 2>/dev/null)" || continue
    [ "$(cd "$(dirname "$g")" 2>/dev/null && pwd -P)" = "$2" ] && { echo "$a"; return 0; }
  done
  return 1
}

# remove_agent_worktree <common> <wt> — delete <wt> and drop its registration. rm, not
# `git worktree remove`, which reads the worktree's own .git.
remove_agent_worktree() {
  rm -rf "$2" && git --git-dir="$1" worktree prune >>"${LOG_FILE:-/dev/null}" 2>&1
}

# teardown_run_worktree <project path> <wt> — remove a run's own worktree at the end of the run. A
# run can rewrite <wt>/.git, and `git worktree remove` then refuses ("does not point back"), leaking
# a worktree that holds its branch for good; so rm + prune, as remove_agent_worktree does.
teardown_run_worktree() {
  local common
  case "$2" in
    "${EA_AGENT_DIR}/worktrees/"?*) ;;
    *) [ -n "$2" ] && log "WARN: not removing ${2}: not under ${EA_AGENT_DIR}/worktrees/"; return 0 ;;
  esac
  if common="$(repo_common_dir "$1")"; then
    remove_agent_worktree "$common" "$2" || true
  else
    rm -rf "$2"; git -C "$1" worktree prune >>"${LOG_FILE:-/dev/null}" 2>&1 || true
  fi
}

# agent_worktree_idle <wt> <common> [own-inflight] — true when <wt> is a worktree of the repo whose
# shared .git is <common>, under worktrees/, that nothing is using: no uncommitted or untracked
# work, no live inflight marker for its item (other than <own-inflight>), and no process working in
# it. Removing it loses nothing: its branch and commits stay in the repo. Run worktrees are named
# <item-id>[-pr]-<epoch>.
agent_worktree_idle() {
  local root wt st id f pid admin
  root="$(cd "${EA_AGENT_DIR}/worktrees" 2>/dev/null && pwd -P)" || return 1
  wt="$(cd "$1" 2>/dev/null && pwd -P)" || return 1
  case "$wt" in "$root"/?*) ;; *) return 1 ;; esac
  admin="$(worktree_admin "$2" "$wt")" || return 1
  # An explicit --git-dir, so a rewritten <wt>/.git is never read. No submodules: git would run
  # status inside each one, through its own model-writable .git and that repo's config (filters).
  st="$(git --git-dir="$admin" --work-tree="$wt" -c core.fsmonitor=false -c core.hooksPath=/dev/null \
          status --porcelain --ignore-submodules=all 2>/dev/null)" || return 1
  [ -z "$st" ] || return 1
  id="$(basename "$wt" | sed -E 's/-[0-9]+$//; s/-pr$//')"
  for f in "${INFLIGHT_DIR}/${id}.md" "${INFLIGHT_DIR}/${id}.pipeline"; do
    [ -f "$f" ] && [ "$(basename "$f")" != "${3:-}" ] || continue
    IFS="	" read -r pid _ < "$f"
    ! kill -0 "$pid" 2>/dev/null || return 1
  done
  ! _cwd_inside "$wt"
}

# project_build_rules <project> — sets BUILD_RULES to one Bash(<cmd> *) rule per
# exec.allowed_commands entry. Config is trusted, but each entry is checked against a safe charset
# as defense in depth: an allowlist rule is security-load-bearing, so a stray metacharacter must
# not widen it.
project_build_rules() {
  local c
  BUILD_RULES=()
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    if [[ "$c" =~ ^[A-Za-z0-9._/-]+$ ]]; then
      BUILD_RULES+=( "Bash(${c} *)" )
    else
      log "WARN: ignoring unsafe exec.allowed_commands entry '${c}' for project '${1}'"
    fi
  done < <(yaml_project_list "$1" exec allowed_commands)
}

# run_ticket_implementation — the confined SANDBOX for a headless approved `ticket`.
#
# This function builds the sandbox; it does NOT decide what approving a ticket means. That
# decision lives in skills/execute-item/SKILL.md, the single source of truth every entry point
# shares, which probes for the ticket branch and delegates to implement-ticket when there is
# none. Everything security-load-bearing (worktree, build allowlist, budget, turn-notify env)
# is still resolved HERE, in plain bash, before claude starts.
# Throwaway worktree at the base branch, shared by the implementation and investigation paths.
# Kept as ONE function for the reason reconcile_queue_move is: two copies of this setup already
# drifted once, and only one of them would have learned about a stale base.
#
# Sets WT_PATH / WT_BASE / WT_BASE_SHA / WT_STALE; returns 1 if no worktree could be created.
#
# A failed `git fetch` is deliberately NOT fatal: github being briefly unreachable must not
# strand the item in drafts/ and fire a ⚠️ Failed push (which invites a retry) for a transient
# blip. But it must not be silent either. Before this, the failure was swallowed by `|| true`
# and the run proceeded from whatever the LOCAL origin/<base> ref happened to say — observed
# detaching at a days-old release commit while the log still reported a reassuring "base main".
# So the outcome is recorded and every site that reports the base names the sha and the
# staleness (see wt_base_desc).
#
# The base is the REMOTE's default branch (`ls-remote --symref origin HEAD`), not the local
# origin/HEAD: that symref is set at clone time and is never updated by a plain fetch. Observed:
# a checkout whose origin/HEAD still named a long-deleted `stage` branch, so the fetch failed and
# the old fallback detached at a LOCAL `stage` branch 22 months behind master. The local symref
# is used only when the remote can't be asked, and only `origin/<base>` is ever checked out —
# never a local branch of the same name, which nothing keeps current.
#
# <base> (optional) is a job's configured base_branch (run_base_branch). It replaces the remote's
# default and is fetched into origin/<base> by an explicit refspec. A branch the remote does not
# have fails the run: falling back to the default branch would open the PR against the wrong base.
# A fetch that fails for any other reason is the same transient case as above.
# <dest> (optional) replaces the default ${AGENT_DIR}/worktrees/<item>-<epoch> path.
create_run_worktree() {
  local project_path="$1" item="$2" configured="${3:-}" dest="${4:-}" fetched=1
  WT_STALE=0
  if [ -n "$configured" ]; then
    WT_BASE="$configured"
  else
    WT_BASE="$(with_timeout 30 git -C "$project_path" ls-remote --symref origin HEAD 2>/dev/null \
      | awk '$1=="ref:" { sub(/^refs\/heads\//,"",$2); print $2; exit }')"
    [ -n "$WT_BASE" ] || WT_BASE="$(git -C "$project_path" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null | sed 's@^origin/@@')"
    WT_BASE="${WT_BASE:-main}"
  fi
  WT_PATH="${dest:-${AGENT_DIR}/worktrees/${item%.md}-$(date +%s)}"
  mkdir -p "$(dirname "$WT_PATH")"
  if [ -n "$configured" ]; then
    # `+`: a configured base (stage, develop) is often reset or force-pushed upstream, and an
    # unforced refspec refuses that update, leaving every run on the stale local ref.
    with_timeout 60 git -C "$project_path" fetch --quiet origin \
      "+refs/heads/${WT_BASE}:refs/remotes/origin/${WT_BASE}" >>"$LOG_FILE" 2>&1 || fetched=0
  else
    git -C "$project_path" fetch --quiet origin "$WT_BASE" >>"$LOG_FILE" 2>&1 || fetched=0
  fi
  if [ "$fetched" = 0 ]; then
    if [ -n "$configured" ]; then
      with_timeout 30 git -C "$project_path" ls-remote --exit-code --heads origin "refs/heads/${WT_BASE}" >/dev/null 2>&1
      if [ $? = 2 ]; then
        log "ERROR: base_branch '${WT_BASE}' does not exist on origin; refusing to fall back to the default branch for ${item}"
        return 1
      fi
    fi
    WT_STALE=1
    log "WARN: git fetch origin ${WT_BASE} failed for ${item} — proceeding from the LOCAL origin/${WT_BASE} ref, which may be behind"
  fi
  if ! git -C "$project_path" worktree add --quiet --detach "$WT_PATH" "origin/${WT_BASE}" >>"$LOG_FILE" 2>&1; then
    log "WARN: origin/${WT_BASE} is not available in ${project_path}; refusing to fall back to a local branch"
    return 1
  fi
  WT_BASE_SHA="$(git -C "$WT_PATH" rev-parse --short HEAD 2>/dev/null)"
  WT_BASE_SHA="${WT_BASE_SHA:-unknown}"
  return 0
}

# prepare_run_worktree <project> <worktree> — runs projects.<slug>.exec.worktree_setup (a shell
# string, trusted config like after_pr.browser.setup) in a fresh run worktree, from plain bash
# before claude starts. A worktree has only tracked files: no vendor/, node_modules/ or other
# installed dependencies, so the project's checks cannot run in it until something provides
# them (e.g. `cp -Rc "$EA_PROJECT_PATH/vendor" vendor`, an APFS clone of the user's checkout).
# EA_PROJECT_PATH is the project's checkout. Sets WT_SETUP to none | ok | failed; a failure is
# logged and the run proceeds, and the prompt tells the model its checks may not run.
prepare_run_worktree() {
  local project="$1" wt="$2" setup project_path
  WT_SETUP=none
  setup="$(yaml_project_subscalar "$project" exec worktree_setup)"
  [ -n "$setup" ] || return 0
  project_path="$(yaml_project_scalar "$project" path)"
  if ( cd "$wt" && export EA_PROJECT_PATH="$project_path" \
         && with_timeout "${EA_WORKTREE_SETUP_TIMEOUT:-900}" bash -c "$setup" ) </dev/null >>"$LOG_FILE" 2>&1; then
    WT_SETUP=ok
    log "exec.worktree_setup done in ${wt}"
  else
    WT_SETUP=failed
    log "WARN: exec.worktree_setup failed in ${wt} for project ${project}; the run's checks may not run"
  fi
  return 0
}

# _exec_command <project> <key> — prints projects.<slug>.exec.<key> if it is runnable under the
# run's allowlist, else logs a WARN and prints nothing. The commands are put in the prompt, not run
# here, so each must be ONE simple command (no ; & | < > ` $ or newline) whose first word is one of
# exec.allowed_commands: a Bash(<cmd> *) rule is matched per subcommand, and a denied command in a
# headless run stalls silently.
_exec_command() {
  local project="$1" key="$2" cmd first c allowed=0
  cmd="$(yaml_project_subscalar "$project" exec "$key")"
  [ -n "$cmd" ] || return 0
  if [[ "$cmd" == *[\;\&\|\<\>\`\$]* ]] || [ "$(printf '%s\n' "$cmd" | wc -l | tr -d ' ')" != 1 ]; then
    log "WARN: ignoring exec.${key} for project '${project}': it must be one simple command"
    return 0
  fi
  first="${cmd%% *}"
  while IFS= read -r c; do
    [ "$c" = "$first" ] && allowed=1
  done < <(yaml_project_list "$project" exec allowed_commands)
  if [ "$allowed" != 1 ]; then
    log "WARN: ignoring exec.${key} for project '${project}': '${first}' is not in exec.allowed_commands"
    return 0
  fi
  printf '%s' "$cmd"
}

# project_validate_command <project> — sets VALIDATE_CMD to exec.validate, the one command a
# code-writing run must run green before it may report its work complete, and TEST_CMD to
# exec.test, a command that takes test paths and runs only those, for iterating between full
# checks. An invalid entry is logged and dropped.
project_validate_command() {
  VALIDATE_CMD="$(_exec_command "$1" validate)"
  TEST_CMD="$(_exec_command "$1" test)"
}

# validation_prompt — the prompt clause that makes the project's checks part of "done", from
# VALIDATE_CMD and WT_SETUP. Without it a run with no runnable checks reported `complete` on a
# `php -l` claim and shipped a parse error that failed every CI job.
validation_prompt() {
  local s=""
  [ "${WT_SETUP:-none}" = failed ] && s="NOTE: the project's worktree setup (exec.worktree_setup) FAILED, so its dependencies may be missing here. "
  if [ -n "${VALIDATE_CMD:-}" ]; then
    s="${s}VALIDATION: the project's check command is \`${VALIDATE_CMD}\`. Run it exactly as written from this worktree root after your changes, and fix what it reports (it runs the project's own toolchain, in Docker where the host has none). You may report the work complete only if that command ran and exited 0 on your final commit; put its final summary lines in Test Results. If it cannot run, say why and report the work as partial."
  else
    s="${s}VALIDATION: this project configures no check command (exec.validate). Run the project's checks as the implement-ticket skill's 'Running checks' section describes. Never report a check you did not run, and report the work as partial if you could run none."
  fi
  if [ -n "${TEST_CMD:-}" ]; then
    s="${s} FOCUSED TESTS: while iterating, run only the tests you are working on with \`${TEST_CMD} <test paths>\`; it is much faster than the full check. Run the full check once your focused tests pass."
  fi
  s="${s} If a check fails the same way three times in a row, stop changing code for it: report the work as partial and quote the failure."
  printf '%s' "$s"
}

# run_facts <item> <project> <project_path> <unattended> — the prompt clause with the config values
# the ticket skills need, so the run does not read the whole config or search queue/ for its item.
run_facts() {
  local item="$1" slug="$2" path="$3" unattended="$4" draft tracker repo tiers checks="" i=0 n cmd EA_JOBS_CFG=""
  draft="${AGENT_DIR}/queue/drafts/${item}"
  command -v jobs_enumerate >/dev/null 2>&1 || . "${PLUGIN_ROOT}/scripts/lib-jobs.sh"
  jobs_cfg_load
  tracker="$(_arc "projects.${slug}.tracker")"
  case "${tracker:-none}:$(fm "$draft" source)" in
    none:github) tracker=github-issues ;; none:jira) tracker=jira ;;
  esac
  repo="$(git -C "$path" config --get remote.origin.url 2>/dev/null | sed -E 's#^(git@[^:]+:|https?://[^/]+/|ssh://[^/]+/)##; s#\.git$##')"
  tiers="$(_arcl agent.autonomy.auto_execute | paste -sd, - | sed 's/,/, /g')"
  n="$(_arc "projects.${slug}.contract_check_count")"
  while [ "$i" -lt "${n:-0}" ]; do
    cmd="$(_arc "projects.${slug}.contract_check.${i}.command")"
    checks="${checks:+${checks}; }paths $(_arcl "projects.${slug}.contract_check.${i}.paths" | paste -sd, - | sed 's/,/, /g') run \`${cmd}\`"
    i=$((i+1))
  done
  printf '%s' "RUN FACTS, already resolved from the config and the queue. Use them wherever a skill says to read engineer.yaml; do not read that file or search queue/. Item file: ${draft}. agent.branch_prefix: $(_arc agent.branch_prefix). Project: ${slug}. Tracker: ${tracker}. Repository for the PR: ${repo:-unknown, use the origin remote}. agent.autonomy.auto_execute: ${tiers:-none}. contract_checks: ${checks:-none}. "
  if [ "$unattended" = 1 ]; then
    printf '%s' "The item holds the ticket text this run may use: do not fetch the issue or any PR."
  else
    printf '%s' "The item holds the ticket text. If you still need the issue, use gh issue view with --json (plain --comments fails)."
  fi
}

# How the base is named in every log line: the branch, the commit actually checked out, and
# whether that commit is trustworthy. "base main" alone is what made the stale-base failure
# invisible for two runs.
wt_base_desc() {
  if [ "${WT_STALE:-0}" = "1" ]; then
    printf '%s @ %s (STALE: fetch failed, local ref may be behind)' "$WT_BASE" "$WT_BASE_SHA"
  else
    printf '%s @ %s' "$WT_BASE" "$WT_BASE_SHA"
  fi
}

# A ticket is the one item type whose execution WRITES CODE in the target repo, so it
# cannot use the read/post allowlist above. Confinement (the "medium" posture) is three
# layers, and the two that define the sandbox are decided HERE in bash — before claude
# starts — so untrusted ticket text can influence code inside the sandbox but never the
# shape of the sandbox:
#   1. Path isolation — a throwaway git worktree checked out at the base branch, run as
#      cwd. The user's real checkout is never the target. Removed when done.
#   2. Narrow allowlist — build/test commands come from projects.<slug>.exec.allowed_commands,
#      each expanded to a Bash(<cmd> *) rule. DENY-BY-DEFAULT: no list => we refuse rather
#      than fall back to an unconfined session. Never Bash(*) / bypassPermissions.
#   3. (downstream) the output is a DRAFT PR the human reviews before merge.
# Honest limit: this is "medium," not airtight. Bash() rules are prefix matches, not
# cwd-scoped, and the build commands run files the model can edit, so ticket text that steers
# the model can run code as the user. git/gh are enumerated (CONFINED_GIT_*_RULES above); the
# remaining gap is why an unattended run needs trusted authors.
#
# Returns 1 (refuses to start) when the project/path/allowlist can't be resolved — the item
# then stays in drafts/ and the caller's drafts/ check emits the ⚠️ Failed ack with the
# reason logged. Returns 0 once it has launched the run (success is judged by drafts/).
# UNATTENDED (3rd arg 1, the implement-next job with no Approve tap): the trust gate vouched only
# for the queue item's text, so this run may read nothing else that strangers write — no `gh
# issue/pr view` — and gets no QA follow-on, whose allowlist reads Jira live and holds curl.
run_ticket_implementation() {
  local item="$1" budget="$2" unattended="${3:-0}"
  # Separate `local`: one `local` expands all its words before assigning any, so ${item} here
  # would be the caller's variable, not $1 (it only worked because every caller names it item).
  local draft="${AGENT_DIR}/queue/drafts/${item}"
  local project project_path base wt scratch

  project="$(grep -m1 '^project:' "$draft" 2>/dev/null | sed 's/^project:[[:space:]]*//; s/["'\'' ]//g')"
  if [ -z "$project" ] || [ "$project" = "_unrouted" ]; then
    log "WARN: ticket ${item} has no routable project ('${project:-}'); cannot implement headlessly"
    return 1
  fi
  project_path="$(yaml_project_scalar "$project" path)"
  if [ -z "$project_path" ] || [ ! -d "$project_path" ]; then
    log "WARN: project '${project}' path unresolved or missing ('${project_path:-}'); cannot implement ${item}"
    return 1
  fi

  local build_rules=()
  project_build_rules "$project"
  [ ${#BUILD_RULES[@]} -eq 0 ] || build_rules=( "${BUILD_RULES[@]}" )

  if [ ${#build_rules[@]} -eq 0 ]; then
    log "WARN: project '${project}' has no valid exec.allowed_commands; refusing headless ticket implementation. Set projects.${project}.exec.allowed_commands in ${EA_CONFIG_FILE}."
    return 1
  fi

  run_base_branch "$item" || return 1
  # Path isolation: throwaway worktree at the base branch (detached HEAD).
  if ! create_run_worktree "$project_path" "$item" "$RUN_BASE_BRANCH"; then
    log "WARN: could not create worktree for ${item} at ${WT_PATH}; cannot implement"
    return 1
  fi
  base="$WT_BASE"; wt="$WT_PATH"
  IMPL_WT="$wt"   # for autopilot_interrupted, which runs outside this function's scope
  if ! feedback_checkout "$item" "$project_path" "$wt"; then
    teardown_run_worktree "$project_path" "$wt"
    return 1
  fi
  if [ -n "${IMPL_GH_KEY:-}" ] && ! implementation_start "$item" "$project" "$project_path" "$wt"; then
    log "ERROR: cannot establish GitHub implementation baseline for $item"
    teardown_run_worktree "$project_path" "$wt"
    return 1
  fi
  prepare_run_worktree "$project" "$wt"
  # Scratch files left in the worktree fail implementation_verify's clean-checkout check.
  if ! scratch="$(mktemp -d "${TMPDIR:-/tmp}/ea-scratch-${item%.md}.XXXXXX")"; then
    log "WARN: could not create scratchpad for ${item}; cannot implement"
    teardown_run_worktree "$project_path" "$wt"
    return 1
  fi
  project_validate_command "$project"
  log "implementing ticket ${item} in isolated worktree ${wt} (project ${project}, base $(wt_base_desc)); build tools: ${build_rules[*]}; validate: ${VALIDATE_CMD:-none}; test: ${TEST_CMD:-none}"
  local dlog="${PR_PIPELINE_DIR}/${item%.md}/decisions.tsv"
  dlog_row "$dlog" implement "start $([ "$unattended" = 1 ] && echo unattended || echo approved) run" \
    "$([ "$unattended" = 1 ] && echo "implement-next, trusted author" || echo "Approve")" \
    "base $(wt_base_desc)" "budget ${budget}, validate: ${VALIDATE_CMD:-none}"
  inflight_begin "$item" "$project"

  # Confined tool set: file edits + git + the narrow build rules + gh (draft PR) + mv
  # (queue move) + notify (draft-pr FYI). No spy/slite/atlassian — a ticket implementation
  # posts nowhere but GitHub, and only a DRAFT PR at that.
  local gh_rules=( "${CONFINED_GH_READ_RULES[@]}" )
  [ "$unattended" = 1 ] && gh_rules=( "Bash(gh auth status:*)" "Bash(gh --version:*)" )
  local allowed_tools=(
    Read Edit Write Glob Grep
    "${CONFINED_GIT_WRITE_RULES[@]}" "${build_rules[@]}"
    "${gh_rules[@]}" "Bash(gh pr create:*)" "Bash(echo:*)"
    "Agent(engineer-agent:adversarial-reviewer)"
    "Bash(mv *)" "Bash(${PLUGIN_ROOT}/scripts/notify.sh *)"
  )
  # adversary: codex — the run passes only a material file; codex-adversary.sh fixes the worktree,
  # base and charge from this env. The agent rule stays as the fallback.
  local adversary_prompt="" adversary_env=()
  if [ "${RUN_ADVERSARY:-}" = codex ]; then
    allowed_tools+=( "Bash(bash ${PLUGIN_ROOT}/scripts/codex-adversary.sh *)" )
    adversary_env=( "EA_WORKTREE=${wt}" "EA_SCRATCH=${scratch}" "BASH_MAX_TIMEOUT_MS=1800000" )
    adversary_prompt="ADVERSARIAL PASS: this job delegates it to codex instead of the adversarial-reviewer agent. Write the material the reference says to hand the agent (the ticket and its acceptance criteria as the stated goal, your candidate findings without your reasoning) to ${scratch}/adversary.md, then run exactly \`bash ${PLUGIN_ROOT}/scripts/codex-adversary.sh ${scratch}/adversary.md\` with the Bash tool's timeout set to 1800000; it reviews this worktree's HEAD against origin/${base} itself, so do not save or pass a diff. Resolve its challenges as the reference says and record \`Adversary: codex, …\`. If it exits non-zero or prints nothing, fall back to the agent once as the reference's 'If the agent can't run' says, and name the codex failure in the record."
  fi
  # Dispatch goes through execute-item, exactly like every other item type. This function's job
  # is the SANDBOX (worktree, build allowlist, budget, turn-notify env, QA follow-on, teardown,
  # reconcile) — all of it decided above in plain bash, before claude starts. What approving a
  # ticket *means* is execute-item's job: it probes for the branch and either finishes a pushed
  # one or delegates the coding session to implement-ticket. Keeping the two separate is what
  # stopped the interactive path from silently having no implementation step at all.
  #
  # The prompt names the SKILL FILE rather than invoking the Skill tool, and rather than going
  # through commands/execute.md: `Skill` is deliberately absent from every confined allowlist in
  # this repo (see CLAUDE.md on `references/`), and commands/execute.md would send a second
  # notify.sh FYI on top of the listener's own outcome ack.
  local finalize="To finalize the queue item, WRITE the completed record to ${AGENT_DIR}/queue/completed/${item} (status: completed). You do NOT need to delete the drafts/ original — the listener reconciles that afterward; do not spend effort trying to remove it. Operate ONLY inside this working directory (plus writing that one completed/ queue file)."
  if [ -n "${IMPL_GH_KEY:-}" ]; then
    finalize="For a new PR include the exact line 'Closes: ${IMPL_GH_KEY}' in its body. The controller handles queue completion after verifying GitHub. Override skill instructions to write or move queue files. Leave the draft untouched and stay on the pushed branch. If blocked BEFORE edits or remote writes, leave the checkout untouched and write only ${scratch}/blocked.json with reason (clarification, dependency, manual, or satisfied for apparently resolved feedback), input (what would allow resume), unmet and evidence (each a list of 1-8 short strings, e.g. criterion and issue references). No secrets. Keep every string under 256 characters."
  fi
  local prompt="Execute the approved engineer-agent queue item '${item}' (decision: approve). \
Read ${PLUGIN_ROOT}/skills/execute-item/SKILL.md and follow it with item='${item}' and decision='approve'. Its ticket case probes for the ticket branch and, when the branch does not exist yet, implements the ticket by following ${PLUGIN_ROOT}/skills/implement-ticket/SKILL.md before opening a DRAFT pull request. \
The current working directory is an isolated git worktree of the target repo, checked out on a detached HEAD at the base branch '${base}' (origin/${base}; use it as the base for diffs, and open the PR against it with gh pr create --base '${base}'). Create the ticket branch HERE and stay inside this worktree — do not cd elsewhere. Self-review the branch diff, including the skill's adversarial pass, and fix findings BEFORE opening any PR. ${adversary_prompt} \
$(validation_prompt) \
${SHELL_RULE} ${STAGING_RULE} SCRATCHPAD: ${scratch} is this run's scratchpad. Write the PR body there as ${scratch}/pr-body.md and pass it with gh pr create --body-file ${scratch}/pr-body.md. Put any other scratch file (notes, helper scripts, logs) there too, never in the worktree: an untracked file left in the worktree blocks completion. PUSH ONLY with: ${PLUGIN_ROOT}/scripts/confined-push.sh --no-verify (from the ticket branch). Plain git push is not permitted in this run and will be denied; this replaces the push commands in the skill files. \
$(run_facts "$item" "$project" "$project_path" "$unattended") \
${finalize} \
${FEEDBACK_PROMPT} ${HANDOFF_PROMPT:-} ${NO_MEMORY_RULE} Be concise."

  # Turn-completion push (opt-in: agent.notify.turn_completions). hooks/hooks.json fires
  # scripts/turn-notify-hook.sh at the end of every turn, but ONLY when armed — and this run is
  # armed by environment, not by a marker file: nothing to correlate, nothing orphaned if the run
  # dies. Resolved HERE, in plain bash, on the privileged side of the sandbox boundary — the same
  # rule as the worktree and the allowlist: untrusted ticket text may influence the code produced
  # inside the sandbox, never whether or what we notify. ${item} is already validated
  # ^[A-Za-z0-9._-]+$ by handle_line.
  #
  # Passed as an INLINE `env` on this ONE process, so it reaches this run's hooks and nothing
  # else — notably NOT run_qa_generation's separate run below, which stays silent.
  #
  # NOTE: hook commands are NOT subject to --allowedTools. That grants nothing new here (the
  # allowlist above already carries Bash(notify.sh *)), but see CLAUDE.md — the general rule is
  # that a plugin hook is a capability outside every allowlist in this repo.
  local turn_notify=0
  case "${EA_TURN_NOTIFY_ENABLED:-$(yaml_agent_notify turn_completions)}" in
    true|yes|1|on) turn_notify=1 ;;
  esac

  # Always pass 0|1 rather than conditionally building an array: `set -u` plus an empty-array
  # expansion is an unbound-variable error on bash 3.2, which macOS still ships.
  # EA_PUSH_BASE is the base confined-push.sh refuses to push and diffs stray files against. The
  # model cannot reset it: `EA_PUSH_BASE=x confined-push.sh` does not match the push rule's prefix.
  local model=("$CLAUDE_BIN")
  if [ -n "${EA_WORKFLOW_BUDGET:-}" ] && [ -n "${IMPL_GH_KEY:-}" ]; then
    model=(python3 "$PLUGIN_ROOT/scripts/workflow_spend.py" "$AGENT_DIR/state" "$IMPL_GH_KEY" "$project" implementation "$CLAUDE_BIN")
  fi
  # adversary_env may be empty: expand with the ${a[@]+…} guard for bash 3.2 under set -u.
  ( cd "$wt" && env "EA_TURN_NOTIFY=${turn_notify}" "EA_TURN_NOTIFY_LABEL=${item%.md}" "EA_PUSH_BASE=${base}" \
      ${adversary_env[@]+"${adversary_env[@]}"} \
      "${model[@]}" -p \
      --plugin-dir "$PLUGIN_ROOT" \
      --model sonnet \
      --permission-mode acceptEdits \
      --add-dir "$scratch" \
      --allowedTools "${allowed_tools[@]}" \
      --max-budget-usd "$budget" \
      "$prompt" \
      </dev/null ) >> "$LOG_FILE" 2>&1
  if [ -n "${IMPL_GH_KEY:-}" ] && { [ -e "$scratch/blocked.json" ] || [ -L "$scratch/blocked.json" ]; }; then
    local disposition="$PR_PIPELINE_DIR/${item%.md}/disposition"
    if [ -f "$scratch/blocked.json" ] && [ ! -L "$scratch/blocked.json" ]; then
      head -c 8193 "$scratch/blocked.json" > "$disposition" || return 4
      [ "$(wc -c < "$disposition")" -le 8192 ] || : > "$disposition"
    else
      : > "$disposition" || return 4
    fi
  fi
  rm -rf "$scratch"

  if [ -n "${IMPL_GH_KEY:-}" ]; then
    local verify_rc=0
    implementation_finish "$item" || verify_rc=$?
    [ "$verify_rc" != 4 ] || return 4
  fi

  # Best-effort QA test plan for the branch we just built — a SEPARATE confined run (its own
  # allowlist adds curl + a Jira read verb and drops the build rules; see run_qa_generation).
  # Run it HERE, before teardown, while the worktree is still checked out on the ticket branch
  # so `git diff <base>...HEAD` sees the changes. Gate on the implementation having actually
  # succeeded (completed/<item> present — the same side-effect signal the reconcile below uses):
  # no PR, no QA. It never fails the ticket — the ticket's ✅/⚠️ ack is decided by the caller
  # from the drafts/ check alone.
  if [ "$unattended" = 1 ]; then
    log "QA for ${item} deferred to pr-pipeline (unattended run)"
  elif [ -e "${AGENT_DIR}/queue/completed/${item}" ]; then
    run_qa_generation "$item" "$project" "$base" "$wt" "$QA_BUDGET_USD" || true
  fi

  # The ticket branch, read by bash rather than reported by the model, for pr-pipeline.sh.
  [ -z "${IMPL_GH_KEY:-}" ] && [ -e "${AGENT_DIR}/queue/completed/${item}" ] && record_ticket_branch "$item" "$wt"
  local head_now; head_now="$(git -C "$wt" rev-parse --short HEAD 2>/dev/null)"
  if [ -e "${AGENT_DIR}/queue/completed/${item}" ]; then
    dlog_row "$dlog" implement "run completed" "completed/ record written" \
      "$(head -1 "${PR_PIPELINE_DIR}/${item%.md}/branch" 2>/dev/null || echo "no branch recorded") @ ${head_now:-?}" completed
    dlog_attach "$dlog" "${AGENT_DIR}/queue/completed/${item}"
  else
    dlog_row "$dlog" implement "run ended without a completed/ record" "no completed/ record" "HEAD ${head_now:-?}" failed
  fi

  # Tear down the worktree regardless of outcome. The branch and any pushed commits / draft
  # PR persist in the repo; only the working copy is disposable.
  teardown_run_worktree "$project_path" "$wt"

  # Reconcile the queue move on the privileged side of the sandbox boundary. The confined
  # run writes completed/<item> (the terminal record) but CANNOT delete the drafts/<item>
  # original: that path is outside the worktree cwd and the narrow allowlist grants it no
  # delete, so the run leaves a stub behind. The move succeeded in intent — finish it here
  # in plain bash so the caller's "drafts/ empty?" success check reflects the shipped PR
  # instead of false-flagging it. Guarded on completed/<item> existing, so we never remove a
  # drafts item that wasn't actually completed. (The draft PR is the real review gate; this
  # move grants no new capability.)
  reconcile_queue_move "$item"
  inflight_end "$item"
  return 0
}

# run_base_branch <item> — sets RUN_BASE_BRANCH to the base_branch of the job the item runs under
# (autopilot_pipeline_job: a handoff's target job, else the ledger's). Empty, meaning the remote's
# default branch, for an item with no ledger row or a job that sets none. Read from the ledger and
# config only, never from the queue item, which a model may have written. rc 1 for an invalid name,
# and for a job that can no longer be found (renamed or removed since the pick, or config unreadable):
# its base_branch is unknown, and falling back to the default branch would target the wrong base.
run_base_branch() {
  local job slug idx EA_JOBS_CFG=""   # fresh config: the listener is long-lived
  RUN_BASE_BRANCH="" RUN_ADVERSARY=""
  job="$(autopilot_pipeline_job "$1")" || return 0
  command -v jobs_enumerate >/dev/null 2>&1 || . "${PLUGIN_ROOT}/scripts/lib-jobs.sh"
  jobs_cfg_load
  IFS='|' read -r slug idx _ <<< "$(_job_locate "$job")"
  if [ -z "${slug:-}" ]; then
    log "ERROR: job ${job} is not in config (or config could not be read); refusing to implement $1"
    return 1
  fi
  RUN_BASE_BRANCH="$(_jcfg "projects.${slug}.job.${idx}.base_branch")"
  case "$(_jcfg "projects.${slug}.job.${idx}.adversary")" in
    codex) RUN_ADVERSARY=codex ;;
  esac
  if [ -n "$RUN_BASE_BRANCH" ] && ! base_branch_valid "$RUN_BASE_BRANCH"; then
    log "ERROR: job ${job} has an invalid base_branch '${RUN_BASE_BRANCH}'; refusing to implement $1"
    RUN_BASE_BRANCH=""
    return 1
  fi
  return 0
}

# --- address-feedback ------------------------------------------------------------------------------
# state/pr-pipeline/<item>/feedback_branch is "<reuse|new>|<branch>|<original PR>|<owner/repo#N>", written by the
# job from GitHub's PR fields before any model ran. The checkout and the branch named in the prompt
# come from it alone, so feedback text can steer the code but not where it is pushed.

# feedback_branch_row <item> — "mode|branch|pr|issue" for a valid row; rc 1 when the item is no
# feedback run. issue is empty on rows written before it was recorded.
feedback_branch_row() {
  local f="${PR_PIPELINE_DIR}/${1%.md}/feedback_branch" mode br pr issue prefix
  [ -s "$f" ] || return 1
  IFS='|' read -r mode br pr issue < "$f"
  prefix="$("${PLUGIN_ROOT}/scripts/ea-config.sh" dump 2>/dev/null | awk -F= '$1=="agent.branch_prefix" {print $2; exit}')"
  case "$mode" in reuse|new) ;; *) return 1 ;; esac
  [[ "$br" =~ ^[A-Za-z0-9._/-]+$ ]] && [[ "$br" != *..* ]] || return 1
  case "$br" in "${prefix:-engineer-agent}/"?*) ;; *) return 1 ;; esac
  [[ "$pr" =~ ^[0-9]*$ ]] || return 1
  [ -z "$issue" ] || [[ "$issue" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+#[0-9]+$ ]] || return 1
  printf '%s|%s|%s|%s\n' "$mode" "$br" "$pr" "$issue"
}

# feedback_checkout <item> <project-path> <worktree> — sets FEEDBACK_PROMPT. For a reuse run, puts
# the worktree on the PR branch at origin's tip here, on the privileged side: the confined run may
# only create branches. rc 1 refuses the run (a corrupt row, or a branch that cannot be checked
# out, e.g. because it is checked out in the user's own checkout).
feedback_checkout() {
  local item="$1" project_path="$2" wt="$3" row mode br pr issue
  FEEDBACK_PROMPT=""
  [ -e "${PR_PIPELINE_DIR}/${item%.md}/feedback_branch" ] || return 0
  row="$(feedback_branch_row "$item")" || { log "WARN: ${item} has an unusable feedback_branch record; refusing"; return 1; }
  IFS='|' read -r mode br pr issue <<< "$row"
  if [ "$mode" = reuse ]; then
    if ! with_timeout 60 git -C "$project_path" fetch --quiet origin "refs/heads/${br}:refs/remotes/origin/${br}" >>"$LOG_FILE" 2>&1 \
       || ! git -C "$wt" checkout --quiet -B "$br" "origin/${br}" >>"$LOG_FILE" 2>&1; then
      log "WARN: could not check out ${br} for feedback run ${item}; refusing"
      return 1
    fi
    FEEDBACK_PROMPT="FEEDBACK RUN: this ticket was reopened with feedback; the item's '## Feedback' section is the work to do, the original description is context. The worktree is already checked out on '${br}', the branch of the still-open PR #${pr}. Commit the fix ON THIS BRANCH (do not create another branch), push it with confined-push.sh, and do NOT open a new pull request: PR #${pr} picks up the push. This overrides the skill's branch probe and branch creation."
  else
    FEEDBACK_PROMPT="FEEDBACK RUN: this ticket was reopened with feedback; the item's '## Feedback' section is the work to do, the original description is context${pr:+ (its earlier PR was #${pr})}. Create the branch '${br}' with git checkout -b (not the usual ticket branch name), implement the feedback, push it, and open a DRAFT PR from it whose body starts with 'Closes: ${issue:-<owner>/<repo>#<issue number>}' (the issue's full org/repo reference, never a bare #N)${pr:+ and references #${pr} as the PR this follows up}. This overrides the skill's branch probe and branch name."
  fi
  log "feedback run ${item}: ${mode} ${br}${pr:+ (PR #${pr})}"
}

# record_ticket_branch <item> <worktree> — state/pr-pipeline/<item>/branch, only for a branch under
# agent.branch_prefix (the same shape confined-push.sh would push).
PR_PIPELINE_DIR="${EA_AGENT_DIR}/state/pr-pipeline"
record_ticket_branch() {
  local br prefix d="${PR_PIPELINE_DIR}/${1%.md}"
  br="$(git -C "$2" symbolic-ref --quiet --short HEAD 2>/dev/null)" || { log "WARN: ${1} finished on a detached HEAD; no branch recorded"; return 0; }
  prefix="$("${PLUGIN_ROOT}/scripts/ea-config.sh" dump 2>/dev/null | awk -F= '$1=="agent.branch_prefix" {print $2; exit}')"
  case "$br" in "${prefix:-engineer-agent}/"?*) ;; *) log "WARN: ${1} branch '${br}' is not under the branch prefix; not recorded"; return 0 ;; esac
  [[ "$br" =~ ^[A-Za-z0-9._/-]+$ ]] || return 0
  mkdir -p "$d" && printf '%s\n' "$br" > "${d}/branch"
}

# record_ticket_text <item> <title> <body-file> — state/pr-pipeline/<item>/ticket.md, the ticket as
# fetched once by bash. Callers record it only after the trusted-author check passed: pr-pipeline.sh
# skips findings that contradict this text, so untrusted text here could suppress real findings.
record_ticket_text() {
  local d="${PR_PIPELINE_DIR}/${1%.md}"
  mkdir -p "$d" && { printf '# %s\n\n' "$2"; cat "$3"; } > "${d}/ticket.md"
}

# reconcile_queue_move — finish a confined run's queue move on the privileged side of the sandbox
# boundary. A confined run writes completed/<item> but CANNOT delete the drafts/<item> original:
# that path is outside the worktree cwd and the narrow allowlist grants no delete, so the run
# leaves a stub behind. Guarded on completed/<item> existing, so we never remove a drafts item
# that wasn't actually completed. Shared by run_ticket_implementation and
# run_ticket_investigation so the two cannot drift (without it, a shipped result false-flags as
# "⚠️ Failed" because the drafts/ copy lingers).
reconcile_queue_move() {
  local item="$1" draft="${AGENT_DIR}/queue/drafts/${1}"
  if [ -e "${AGENT_DIR}/queue/completed/${item}" ] && [ -e "$draft" ]; then
    rm -f "$draft" && log "reconciled: removed stale drafts/${item} (completed/ copy present)"
  fi
}

# reconcile_incoming_draft_move — the incoming/ -> drafts/ half of the same problem.
# run_qa_generation's confined run creates its queue item in incoming/ and must then move it to
# drafts/, but drafts/ is the ONLY dir the approval gate reads, and the move is a delete outside
# the worktree cwd — which the sandbox refuses regardless of the `Bash(mv *)` rule. So the run
# writes the drafts/ copy and the incoming/ original survives: a live duplicate of the exact same
# (type, source_id), reported by queue-dedup-check.sh on every poll from then on.
#
# Same resolution as reconcile_queue_move: the run states intent by writing the destination, and
# the listener finishes the move here in plain bash. Guarded on the drafts/ counterpart existing
# under the identical basename — same timestamp, type and id means it IS the same item mid-move,
# never a different one. Scoped by glob to the type this run produces, so an unrelated item parked
# in incoming/ is left for poll_resume_candidates to heal.
reconcile_incoming_draft_move() {
  local pattern="$1" f base
  for f in "${AGENT_DIR}/queue/incoming/"$pattern; do
    [ -e "$f" ] || continue
    base="$(basename "$f")"
    if [ -e "${AGENT_DIR}/queue/drafts/${base}" ]; then
      rm -f "$f" && log "reconciled: removed stale incoming/${base} (drafts/ copy present)"
    fi
  done
}

# run_qa_generation — best-effort QA test plan for a freshly-implemented ticket branch.
# Called by run_ticket_implementation after a successful draft PR, from INSIDE the still-live
# worktree (cwd), which is checked out on the ticket branch. Produces a `qa-test-plan` queue
# DRAFT for later interactive review — it posts nothing external (Slite publishing happens
# later, at review-queue/execute-item), so like the poll it only reads and drafts and needs no
# approval gate.
#
# This is deliberately a SEPARATE claude -p run from the implementation, with a different
# allowlist: QA needs curl (Pass 3 execution) + a Jira read verb but must NOT carry the
# build-command rules, and the implementation needs the build rules but must NOT gain network
# egress. Keeping them apart preserves the tight code-writing sandbox (untrusted issue text can
# steer code but never reach curl/MCP).
#
# Opt-in + non-fatal: skipped (return 0) when the project has no qa.base_url configured, and it
# never flips the ticket's ✅/⚠️ outcome — a QA hiccup must not fail a shipped PR.
run_qa_generation() {
  local item="$1" project="$2" base="$3" wt="$4" budget="$5"
  local base_url
  base_url="$(yaml_project_subscalar "$project" qa base_url)"
  if [ -z "$base_url" ]; then
    log "skipping QA generation for ${item}: project ${project} has no qa.base_url configured"
    return 0
  fi

  # QA-shaped allowlist: read + queue-draft-write. Adds curl (script execution) and the Jira
  # read verb (ticket AC for jira projects) vs. the implementation set; drops the build rules
  # (QA writes no code). gh is read-only in practice here (ticket / PR fetch).
  local allowed_tools=(
    Read Edit Write Glob Grep
    "${CONFINED_GIT_READ_RULES[@]}" "${CONFINED_GH_READ_RULES[@]}" "Bash(echo:*)"
    "Bash(curl *)" "Bash(mv *)"
    "mcp__atlassian__getJiraIssue"
  )
  local prompt="Generate a QA test plan for the engineer-agent ticket in queue item '${item}' (just implemented). \
The current working directory is an isolated git worktree of the target repo, checked out on the ticket branch. \
Read config from ${EA_CONFIG_FILE}. Follow skills/generate-qa/SKILL.md via the engineer-agent qa command (commands/qa.md): \
project '${project}', base branch '${base}', deriving the ticket from the current branch / the queue item — gather the ticket AC, any PR, and the branch diff, create a qa-test-plan queue item, and draft it. \
Leave the drafted item in ${AGENT_DIR}/queue/drafts/ (write it there directly); you do NOT need to delete the incoming/ original — the listener reconciles that afterward; do not spend effort trying to remove it. \
Do NOT modify the already-completed ticket record at ${AGENT_DIR}/queue/completed/${item}. Operate only inside this working directory and the engineer-agent queue. \
${SHELL_RULE} ${NO_MEMORY_RULE} Be concise."

  # Success marker, stamped immediately before the run. The side-effect check below asks "did
  # THIS run touch a QA draft", not "does the queue contain one" — drafts/ accumulates
  # qa-test-plan items from every previous ticket, so a bare glob reports success whenever any
  # older plan is still awaiting review, which is the steady state. `find -newer` also catches
  # the update-in-place case (the run reconciling an existing draft for this source_id rather
  # than minting a new file), which a before/after filename snapshot would miss.
  local marker="${AGENT_DIR}/state/.qa-run-marker.$$"
  mkdir -p "${AGENT_DIR}/state"
  : > "$marker"

  local model=("$CLAUDE_BIN")
  if [ -n "${EA_WORKFLOW_BUDGET:-}" ] && [ -n "${IMPL_GH_KEY:-}" ]; then
    model=(python3 "$PLUGIN_ROOT/scripts/workflow_spend.py" "$AGENT_DIR/state" "$IMPL_GH_KEY" "$project" qa "$CLAUDE_BIN")
  fi
  ( cd "$wt" && "${model[@]}" -p \
      --plugin-dir "$PLUGIN_ROOT" \
      --model sonnet \
      --permission-mode acceptEdits \
      --allowedTools "${allowed_tools[@]}" \
      --max-budget-usd "$budget" \
      "$prompt" \
      </dev/null ) >> "$LOG_FILE" 2>&1

  # Finish the incoming/ -> drafts/ move the confined run could not complete (see above).
  reconcile_incoming_draft_move '*qa-test-plan*.md'

  local fresh_qa
  fresh_qa="$(find "${AGENT_DIR}/queue/drafts" -maxdepth 1 -name '*qa-test-plan*.md' -newer "$marker" -print 2>/dev/null | head -n 1)"
  rm -f "$marker"

  # Judge success by a real side effect (never by claude -p's exit code): a qa-test-plan draft
  # this run actually wrote. FYI only — qa-test-plan is interactive-only for approval, so we
  # surface it as information, never as an actionable Approve/Reject push.
  if [ -n "$fresh_qa" ]; then
    log "QA test plan drafted for ${item} (project ${project})"
    push_ack normal "🧪 QA test plan drafted for ${item} — review in terminal"
  else
    log "WARN: QA generation for ${item} produced no qa-test-plan draft; skipping (ticket outcome unaffected)"
  fi
  return 0
}

# --- Autopilot (jira / github-issues implement-next) ------------------------------------------
# Observation failures must never change dispatch or approval decisions.
workflow_observe() {
  python3 -B "$PLUGIN_ROOT/scripts/workflow_history.py" "$EA_AGENT_DIR/state" "$@" 2>/dev/null ||
    log "WARN: could not record workflow $1 for $2" || true
}
workflow_event() {
  [ "${EA_WORKFLOW_HISTORY:-}" = 1 ] || return 0
  [ -f "$EA_AGENT_DIR/state/workflows.db" ] || return 0
  workflow_observe event "$@" </dev/null
}

# state/autopilot-items.tsv: "<item>\t<job key>\t<rule>\t<ticket key>[\t<tracker>]", one row per
# item a job wrote; tracker is `github` for github-issues jobs, absent (jira) for rows written
# before it existed. It is the ONLY provenance the listener honors: queue frontmatter can be written
# by a drafting model that read untrusted text, so `autopilot: true` there never triggers a claim.
AUTOPILOT_LEDGER="${EA_AGENT_DIR}/state/autopilot-items.tsv"
autopilot_record() { mkdir -p "$(dirname "$AUTOPILOT_LEDGER")"; printf '%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" "${5:-jira}" >> "$AUTOPILOT_LEDGER"; }
# autopilot_lookup <item> — prints "<job>\t<rule>\t<key>\t<tracker>"; rc 1 if not an autopilot pick.
autopilot_lookup() {
  [ -f "$AUTOPILOT_LEDGER" ] || return 1
  awk -F'\t' -v i="$1" '$1==i {print $2 "\t" $3 "\t" $4 "\t" ($5 == "" ? "jira" : $5); f=1; exit} END {exit !f}' "$AUTOPILOT_LEDGER"
}

# _autopilot_claim_cmd <claim|release> <item> [--approved] — the run id is the item name: one claim
# per item, and the listener and the job agree on it without sharing state. The claim script is
# chosen by the ledger's tracker column, never by the item.
_autopilot_claim_cmd() {
  local mode="$1" item="$2" row job rule key tracker script
  row="$(autopilot_lookup "$item")" || return 2
  IFS="	" read -r job rule key tracker <<< "$row"
  case "$tracker" in
    github) script=gh-claim.sh ;;
    jira)   script=jira-claim.sh ;;
    *)      return 2 ;;
  esac
  shift 2
  bash "${PLUGIN_ROOT}/scripts/${script}" "$mode" --job "$job" --rule "$rule" --key "$key" \
    --item "${AGENT_DIR}/queue/drafts/${item}" --run-id "${item%.md}" "$@" >>"$LOG_FILE" 2>&1
}
autopilot_claim()   { _autopilot_claim_cmd claim "$@"; }
# autopilot_release <item> — undo the claim and delete the draft, so the next pick of the ticket
# starts from a fresh one. rc 3 means this run holds no claim, so there is nothing to undo. Any
# other failure may leave the claim held: the draft stays as the human's handle on it.
autopilot_release() {
  local rc
  if [ -f "$PR_PIPELINE_DIR/${1%.md}/blocked" ]; then
    mkdir "$PR_PIPELINE_DIR/${1%.md}/release-started" || return 4
  fi
  workflow_event "$1" release_intent
  _autopilot_claim_cmd release "$1"; rc=$?
  case "$rc" in
    0|3) workflow_event "$1" released; rm -f "${AGENT_DIR}/queue/drafts/$1"; log "autopilot: deleted the draft for ${1}"; return 0 ;;
  esac
  workflow_event "$1" release_failed
  return "$rc"
}

# TERM/INT uses the same GitHub evidence gate, even without a worker report.
autopilot_interrupted() {
  local item="$1" rc=0
  workflow_event "$item" interrupted
  if [ -n "${IMPL_GH_KEY:-}" ]; then
    if [ "${IMPL_ACTIVE:-0}" = 1 ]; then
      implementation_finish "$item" || rc=$?
      [ "$rc" != 4 ] || return 4
    fi
    if [ -n "${IMPL_VERIFIED:-}" ]; then
      [ ! -d "$IMPL_WT" ] || teardown_run_worktree "$IMPL_PATH" "$IMPL_WT"
      reconcile_queue_move "$item"; inflight_end "$item"
      pr_pipeline_launch "$item" "$IMPL_VERIFIED"
      return 0
    fi
    [ ! -e "$PR_PIPELINE_DIR/${item%.md}/needs-reconciliation" ] || return 4
    autopilot_release "$item"
    return 1
  fi
  if [ -e "${AGENT_DIR}/queue/completed/${item}" ]; then
    log "interrupted after ${item} completed; keeping the claim"
    [ -n "${IMPL_WT:-}" ] && [ -d "$IMPL_WT" ] && record_ticket_branch "$item" "$IMPL_WT"
    reconcile_queue_move "$item"; inflight_end "$item"
    pr_pipeline_launch "$item"
    return 0
  fi
  log "interrupted; releasing the claim for ${item}"
  autopilot_release "$item"
  [ -n "${IMPL_WT:-}" ] && [ -d "$IMPL_WT" ] && log "autopilot: ${item}'s uncommitted work, if any, is in ${IMPL_WT}"
  return 1
}

# --- Project handoff --------------------------------------------------------------------------
# A job's selection (e.g. a summary-based JQL) can pick a ticket whose code lives in another
# project. The confined run may then name that project in a nonce-bearing verdict file, and bash
# re-runs it there, at most once per item, and only for an unattended run. The model only chooses among config-derived candidates:
# other projects with an implement-next job of the same integration. The target job must trust every author the source job trusts, so text that passed the source gate passes the
# target's. The claim stays the source job's (its rule's on_fail undoes it); after_pr and the
# pipeline's project come from the target (state/pr-pipeline/<item>/handoff_job).
HANDOFF_DIR="${EA_AGENT_DIR}/state/handoff"

# _job_locate <job key> — "slug|idx|integration|action"; rc 1 if not configured.
_job_locate() {
  local r
  r="$(jobs_enumerate | awk -F'|' -v k="$1" '($1 "." $3) == k { print $1 "|" $2 "|" $4 "|" $5; exit }')"
  [ -n "$r" ] && printf '%s\n' "$r"
}

# handoff_candidates <job key> — "slug|job key", one per other project with a job of the same
# integration and action (its first such job).
handoff_candidates() {
  local s integ action
  IFS='|' read -r s _ integ action <<< "$(_job_locate "$1")"
  [ -n "$s" ] || return 0
  jobs_enumerate | awk -F'|' -v s="$s" -v g="$integ" -v a="$action" \
    '$1 != s && $4 == g && $5 == a && !seen[$1]++ { print $1 "|" $1 "." $3 }'
}

# autopilot_pipeline_job <item> — the job whose after_pr and project run the item's pipeline.
autopilot_pipeline_job() {
  local h="${PR_PIPELINE_DIR}/${1%.md}/handoff_job" row
  if [ -s "$h" ]; then head -1 "$h"; return 0; fi
  row="$(autopilot_lookup "$1")" || return 1
  printf '%s\n' "${row%%	*}"
}

# _handoff_offer <item> — sets HANDOFF_PROMPT/HANDOFF_NONCE for the next run when the item has not
# been handed off yet and another project could take it; clears them otherwise.
_handoff_offer() {
  local item="$1" row slug repos desc list="" EA_JOBS_CFG=""   # fresh config: the listener is long-lived
  HANDOFF_PROMPT="" HANDOFF_NONCE=""
  [ -e "${PR_PIPELINE_DIR}/${item%.md}/handoff_job" ] && return 0
  # A feedback run's branch belongs to this project's PR.
  [ -e "${PR_PIPELINE_DIR}/${item%.md}/feedback_branch" ] && return 0
  row="$(autopilot_lookup "$item")" || return 0
  command -v jobs_enumerate >/dev/null 2>&1 || . "${PLUGIN_ROOT}/scripts/lib-jobs.sh"
  jobs_cfg_load
  while IFS='|' read -r slug _; do
    [ -n "$slug" ] || continue
    repos="$(gr_project_repos "$slug" | paste -sd, -)"
    desc="$(_arc "projects.${slug}.routing.description")"
    list="${list}${list:+; }'${slug}' (repos: ${repos:-none}${desc:+; ${desc}})"
  done < <(handoff_candidates "${row%%	*}")
  [ -n "$list" ] || return 0
  HANDOFF_NONCE="$(od -An -tx1 -N8 /dev/urandom | tr -d ' \n')"
  mkdir -p "$HANDOFF_DIR" && rm -f "${HANDOFF_DIR}/${item}"
  HANDOFF_PROMPT="WRONG REPO HANDOFF: if, before changing any code, you find that the ticket's work belongs in a different repository than this worktree, and that repository belongs to exactly one of these configured projects: ${list} — do not implement it here and do not write the completed/ record. Instead WRITE the single line 'HANDOFF ${HANDOFF_NONCE} <project>' to ${HANDOFF_DIR}/${item} and stop; it will be re-run in that project. If it belongs to none of them, follow the skill's wrong-repo rule."
}

# _handoff_accept <item> <unattended> — prints the target "slug|job key" when this run's verdict
# names a handoff bash can honor; rc 1 (reason logged) otherwise. Always consumes the verdict file.
_handoff_accept() {
  local item="$1" unattended="$2" f="${HANDOFF_DIR}/${1}" line slug row src tracker tgt
  local tslug tidx sslug sidx max ci=0 a ttrust EA_JOBS_CFG=""
  [ -n "${HANDOFF_NONCE:-}" ] && [ -f "$f" ] || return 1
  jobs_cfg_load
  line="$(head -1 "$f")"; rm -f "$f"
  [[ "$line" =~ ^HANDOFF\ ${HANDOFF_NONCE}\ ([A-Za-z0-9._-]+)$ ]] \
    || { log "autopilot: ignoring a malformed handoff verdict for ${item}"; return 1; }
  slug="${BASH_REMATCH[1]}"
  row="$(autopilot_lookup "$item")" || return 1
  IFS="	" read -r src _ _ tracker <<< "$row"
  tgt="$(handoff_candidates "$src" | awk -F'|' -v s="$slug" '$1 == s { print; exit }')"
  [ -n "$tgt" ] || { log "autopilot: ${item} named project '${slug}', which has no matching implement-next job; not handing off"; return 1; }
  IFS='|' read -r tslug tidx _ <<< "$(_job_locate "${tgt#*|}")"
  max="$(_jcfg "projects.${tslug}.job.${tidx}.max_in_flight")"
  [ -n "$CAPACITY_TOKEN" ] || [ "$(inflight_count "$tslug")" -lt "${max:-1}" ] \
    || { log "autopilot: ${tslug} is at max_in_flight; not handing ${item} off"; return 1; }
  [ "$unattended" = 1 ] || return 1
  IFS='|' read -r sslug sidx _ <<< "$(_job_locate "$src")"
  [ "$tracker" = github ] && ci=1
  ttrust="$(_arcl "projects.${tslug}.job.${tidx}.trusted_authors")"
  while IFS= read -r a; do
    [ -n "$a" ] || continue
    _ar_member "$a" "$ttrust" "$ci" \
      || { log "autopilot: ${tgt#*|} does not trust ${a}, whom ${src} trusts; not handing ${item} off"; return 1; }
  done < <(_arcl "projects.${sslug}.job.${sidx}.trusted_authors")
  printf '%s\n' "$tgt"
}

# autopilot_implement <item> <budget> [--approved] — claim, implement, roll back on failure.
# rc 0 implemented, 3 someone else claimed it first (item moved to rejected/), 1 failed (claim
# rolled back, draft deleted; see autopilot_release), 4 held for PR reconciliation,
# 5 stale GitHub pick (discarded before any write), 6 approval deferred before claim.
autopilot_implement() {
  local rc row branch="" key tracker
  if [ "${EA_WORKFLOW_CAPACITY:-}" = 1 ] && [ -z "$CAPACITY_TOKEN" ]; then
    row="$(autopilot_lookup "$1")" || return 1
    IFS="	" read -r _ _ key tracker <<< "$row"
    if [ "$tracker" = github ]; then
      if [ -f "$PR_PIPELINE_DIR/${1%.md}/feedback_branch" ]; then
        IFS='|' read -r _ branch _ < "$PR_PIPELINE_DIR/${1%.md}/feedback_branch"
      fi
      capacity_reserve "$(autopilot_pipeline_job "$1")" "$key" "$branch" 30 || return 6
    fi
  fi
  _autopilot_run "$@"; rc=$?
  capacity_release
  return "$rc"
}

_autopilot_run() {
  local item="$1" budget="$2" rc draft="${AGENT_DIR}/queue/drafts/$1" unattended=1 tgt from
  local IMPL_REFS=""
  shift 2
  [ "${1:-}" = --approved ] && unattended=0
  local IMPL_GH_KEY="" IMPL_VERIFIED="" IMPL_ACTIVE=0 IMPL_PATH IMPL_START IMPL_ADMIN IMPL_REPO IMPL_PREFIX IMPL_BASE IMPL_WT=""
  local row tracker key reason branch=""
  row="$(autopilot_lookup "$item")" || return 1
  IFS="	" read -r _ _ key tracker <<< "$row"
  if [ "$tracker" = github ]; then
    IMPL_GH_KEY="$key"
    if [ "$unattended" = 0 ] && ! reason="$(capability_preflight "${row%%	*}")"; then
      push_ack normal "$reason. Retry approval after resolving it."
      return 8
    fi
    [ ! -e "$PR_PIPELINE_DIR/${item%.md}/needs-reconciliation" ] || return 4
  fi
  if [ "$tracker" = github ] && recovery_enabled; then
    recovery_begin "$PR_PIPELINE_DIR/${item%.md}" || return 4
  fi
  workflow_event "$item" claim_intent
  autopilot_claim "$item" "$@"; rc=$?
  case "$rc" in
    0) workflow_event "$item" claimed ;;
    5) # A terminal rejection would suppress the next eligible pick.
       workflow_event "$item" claim_skipped
       rm -f "$draft"
       push_ack low "Autopilot skipped ${item}. Eligibility or content changed. The next pick will be evaluated again."
       return 5 ;;
    3) workflow_event "$item" claim_skipped
       queue_mark_rejected "$draft" "autopilot: ticket was claimed by someone else first"
       mv "$draft" "${AGENT_DIR}/queue/rejected/${item}"
       log "autopilot: ${item} lost the claim race; moved to rejected/"
       push_ack low "ℹ️ Autopilot skipped ${item}: someone else took the ticket first"
       return 3 ;;
    *) workflow_event "$item" claim_failed
       log "autopilot: claim failed for ${item} (exit ${rc}); rolling back"
       autopilot_release "$item"
       return 1 ;;
  esac
  # An Approve tap approved this project's sandbox for text that may be untrusted; only an
  # unattended run (trust gate passed) may move to another project's.
  HANDOFF_PROMPT="" HANDOFF_NONCE=""
  [ "$unattended" = 1 ] && _handoff_offer "$item"
  workflow_event "$item" implementation_intent
  run_ticket_implementation "$item" "$budget" "$unattended"; rc=$?
  [ "$rc" != 4 ] || return 4
  if [ ! -f "$PR_PIPELINE_DIR/${item%.md}/blocked" ] && [ -z "$IMPL_VERIFIED" ] && [ -e "$draft" ] && tgt="$(_handoff_accept "$item" "$unattended")"; then
    if [ -n "$CAPACITY_TOKEN" ]; then
      if [ -f "$PR_PIPELINE_DIR/${item%.md}/feedback_branch" ]; then
        IFS='|' read -r _ branch _ < "$PR_PIPELINE_DIR/${item%.md}/feedback_branch"
      fi
      if ! capacity_reserve "${tgt#*|}" "$key" "$branch" 0 transfer; then
        log "autopilot: cannot reserve handoff to ${tgt#*|}"
        workflow_event "$item" implementation_failed
        autopilot_release "$item"
        return 1
      fi
    fi
    from="$(grep -m1 '^project:' "$draft" | sed 's/^project:[[:space:]]*//; s/["'\'' ]//g')"
    fm_set "$draft" project "${tgt%%|*}"
    mkdir -p "${PR_PIPELINE_DIR}/${item%.md}" && printf '%s\n' "${tgt#*|}" > "${PR_PIPELINE_DIR}/${item%.md}/handoff_job"
    log "autopilot: ${item} belongs to project ${tgt%%|*}, not ${from}; handing off to ${tgt#*|}"
    HANDOFF_PROMPT="" HANDOFF_NONCE=""
    workflow_event "$item" implementation_intent
    run_ticket_implementation "$item" "$budget" "$unattended"; rc=$?
    [ "$rc" != 4 ] || return 4
  fi
  HANDOFF_PROMPT="" HANDOFF_NONCE=""
  if [ -f "$PR_PIPELINE_DIR/${item%.md}/blocked" ]; then
    autopilot_release "$item" || return 1
    push_ack normal "Blocked on $key. See workflow status for required input."
    return 7
  fi
  if [ -n "$IMPL_GH_KEY" ] && [ -n "$IMPL_VERIFIED" ]; then
    pr_pipeline_launch "$item" "$IMPL_VERIFIED"
    return 0
  fi
  if [ -e "$draft" ]; then
    workflow_event "$item" implementation_failed
    log "autopilot: ${item} did not complete; releasing the claim"
    autopilot_release "$item"
    return 1
  fi
  [ -z "$IMPL_GH_KEY" ] || return 4
  pr_pipeline_launch "$item"
  return 0
}

# pr_pipeline_launch <item> [expect-head] — start scripts/pr-pipeline.sh detached when the item's job (from the
# ledger) has an after_pr block. Detached so the CI wait is bounded by after_pr.max_runtime, not
# held under the job's own watchdog, whose TERM trap would release a claim whose PR already exists.
pr_pipeline_launch() {
  capacity_release
  local job slug idx EA_JOBS_CFG=""   # fresh config: the listener is long-lived
  job="$(autopilot_pipeline_job "$1")" || return 0
  command -v jobs_enumerate >/dev/null 2>&1 || . "${PLUGIN_ROOT}/scripts/lib-jobs.sh"
  jobs_cfg_load
  IFS='|' read -r slug idx _ <<< "$(jobs_enumerate | awk -F'|' -v k="$job" '($1 "." $3) == k { print; exit }')"
  if [ -z "${slug:-}" ] || [ -z "$(_ar_children "projects.${slug}.job.${idx}.after_pr")" ]; then
    if recovery_enabled && [ -s "$PR_PIPELINE_DIR/${1%.md}/recovery" ]; then
      recovery_write "$PR_PIPELINE_DIR/${1%.md}" done 0 0 0 -
    fi
    return 0
  fi
  if recovery_enabled && [ -s "$PR_PIPELINE_DIR/${1%.md}/recovery" ] && [ -z "${RECOVERY_SWEEP:-}" ]; then
    recovery_write "$PR_PIPELINE_DIR/${1%.md}" pending 0 0 0 "${2:--}" || return 1
  fi
  workflow_event "$1" pipeline_intent "${2:-}"
  log "autopilot: starting pr-pipeline for ${1}"
  if [ "${EA_PR_PIPELINE_FOREGROUND:-0}" = 1 ]; then
    bash "${EA_PR_PIPELINE_BIN:-${PLUGIN_ROOT}/scripts/pr-pipeline.sh}" --item "$1" ${2:+--expect-head "$2"} </dev/null >>"$LOG_FILE" 2>&1
  else
    nohup bash "${EA_PR_PIPELINE_BIN:-${PLUGIN_ROOT}/scripts/pr-pipeline.sh}" --item "$1" ${2:+--expect-head "$2"} </dev/null >>"$LOG_FILE" 2>&1 &
  fi
  return 0
}

# resume_push_verdict <repo> <branch> <from> <to> — whether the pushes that took <branch> from <from>
# to <to> may resume a pipeline unattended: "ok" when the repository activity API names the gh
# user as the pusher of every one, "untrusted <login>" at the first other pusher, "unknown" when it
# can't tell (API error, or the push is not in the activity yet). The resumed run executes branch
# code (fix-run builds, browser.serve), and commit author fields can be forged, so the pusher is
# what is checked.
resume_push_verdict() {
  local t="${EA_POLL_CMD_TIMEOUT:-120}" me acts
  me="$(with_timeout "$t" gh api user --jq .login 2>/dev/null)" && [ -n "$me" ] || { echo unknown; return; }
  acts="$(with_timeout "$t" gh api "repos/$1/activity?ref=refs/heads/$2&per_page=100" 2>/dev/null)" \
    || { echo unknown; return; }
  printf '%s' "$acts" | jq -r --arg from "$3" --arg to "$4" --arg me "$me" '
    (map({key: .after, value: .}) | from_entries) as $by
    | def back($sha; $n):
        if $sha == $from then "ok"
        elif $n > 100 or $by[$sha] == null then "unknown"
        elif (($by[$sha].actor.login // "") | ascii_downcase) != ($me | ascii_downcase)
          then "untrusted \($by[$sha].actor.login // "unknown-user")"
        else back($by[$sha].before; $n + 1) end;
      back($to; 0)' 2>/dev/null || echo unknown
}

# blockers_closed_since <item> <ISO time> — rc 0 when the item's GitHub issue has blockers, all are
# closed, and the last one closed after <ISO time>. Unreadable counts as no.
blockers_closed_since() {
  local row key tracker
  [[ "$2" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$ ]] || return 1
  row="$(autopilot_lookup "$1")" || return 1
  IFS="	" read -r _ _ key tracker <<< "$row"
  [ "$tracker" = github ] && [[ "$key" =~ ^([A-Za-z0-9._-]+)/([A-Za-z0-9._-]+)#([0-9]+)$ ]] || return 1
  [ "$(with_timeout "${EA_POLL_CMD_TIMEOUT:-120}" gh api graphql -f owner="${BASH_REMATCH[1]}" -f name="${BASH_REMATCH[2]}" -F number="${BASH_REMATCH[3]}" \
    -f query='query($owner: String!, $name: String!, $number: Int!) { repository(owner: $owner, name: $name) { issue(number: $number) { blockedBy(first: 50) { totalCount nodes { state closedAt } } } } }' \
    --jq '.data.repository.issue.blockedBy | (.nodes // []) as $n
      | ($n | length) > 0 and .totalCount == ($n | length) and all($n[]; .state == "CLOSED")
        and ([$n[].closedAt // ""] | max) > "'"$2"'"' 2>/dev/null)" = true ]
}

# pr_pipeline_resume_stopped <job> — relaunch each of the job's stopped pipelines whose remote
# branch has moved past the tip it stopped on (stopped_head), so a pushed fix gets the same CI,
# review and ready handling. Every push since the head that run started from (trusted_from) must
# be the gh user's (resume_push_verdict): anyone else's ends the watch with an urgent push, and an
# unverifiable one waits a tick. The relaunch names the checked tip, and the pipeline runs only
# if the PR head still is it. An unmoved branch whose browser test failed (blocked_since) is relaunched
# once when its issue's last blocker closes. A deleted branch ends the watch; an unreachable remote skips the tick.
pr_pipeline_resume_stopped() {
  local job="$1" slug idx path repo item d br tip out verdict who unblocked EA_JOBS_CFG=""
  [ -f "$AUTOPILOT_LEDGER" ] || return 0
  command -v jobs_enumerate >/dev/null 2>&1 || . "${PLUGIN_ROOT}/scripts/lib-jobs.sh"
  jobs_cfg_load
  IFS='|' read -r slug idx _ <<< "$(jobs_enumerate | awk -F'|' -v k="$job" '($1 "." $3) == k { print; exit }')"
  [ -n "${slug:-}" ] || return 0
  path="$(yaml_project_scalar "$slug" path)"
  [ -d "$path" ] || return 0
  repo="$(git -C "$path" config --get remote.origin.url 2>/dev/null | sed -E 's#^(git@[^:]+:|https?://[^/]+/|ssh://[^/]+/)##; s#\.git$##' | tr '[:upper:]' '[:lower:]')"
  [[ "$repo" =~ ^[a-z0-9._-]+/[a-z0-9._-]+$ ]] || return 0
  if recovery_enabled && [ "$(_jcfg "projects.$slug.job.$idx.integration")" = github-issues ]; then
    recovery_sweep "$job" "$path" "$repo"
  fi
  awk -F'\t' '{print $1}' "$AUTOPILOT_LEDGER" | sort -u | while IFS= read -r item; do
    d="${PR_PIPELINE_DIR}/${item%.md}" unblocked=0
    if recovery_enabled && [ -e "$d/recovery" ]; then continue; fi
    [ -s "$d/stopped_head" ] && [ -s "$d/trusted_from" ] || continue
    [ "$(autopilot_pipeline_job "$item")" = "$job" ] || continue
    br="$(head -1 "$d/branch" 2>/dev/null)"
    [[ "$br" =~ ^[A-Za-z0-9._/-]+$ ]] || continue
    out="$(git -C "$path" ls-remote origin "refs/heads/${br}" 2>/dev/null)" || continue
    tip="$(printf "%s" "$out" | cut -f1)"
    if [ -z "$tip" ]; then
      log "autopilot: ${br} is gone; no longer watching ${item} for new commits"
      rm -f "$d/stopped_head" "$d/trusted_from" "$d/held_by"; : > "$d/branch_gone"; continue
    fi
    if [ -s "$d/held_by" ]; then
      # Stopped because another worktree had the branch: resume once none does, moved or not.
      [ -z "$(branch_holder "$path" "$br")" ] || continue
    else
      if [ "$tip" = "$(head -1 "$d/stopped_head")" ]; then
        [ -s "$d/blocked_since" ] && blockers_closed_since "$item" "$(head -1 "$d/blocked_since")" || continue
        unblocked=1
      fi
    fi
    verdict="$(resume_push_verdict "$repo" "$br" "$(head -1 "$d/trusted_from")" "$tip")"
    case "$verdict" in
      ok) ;;
      untrusted\ *)
        who="$(printf '%s' "${verdict#untrusted }" | sed "s/[^][A-Za-z0-9_.-]//g" | cut -c1-60)"
        log "autopilot: ${br} was pushed by ${who}; not resuming ${item} unattended"
        rm -f "$d/stopped_head" "$d/trusted_from" "$d/held_by"
        echo "pushed by ${who}" > "$d/unwatched"
        "${EA_NOTIFY_BIN:-${PLUGIN_ROOT}/scripts/notify.sh}" --fyi --title "engineer-agent" --priority urgent \
          --message "⚠️ ${item%.md}: ${br} was pushed by ${who}, so its stopped PR pipeline was not resumed. To run it: ${PLUGIN_ROOT}/scripts/pr-pipeline.sh --item ${item}" \
          </dev/null >>"$LOG_FILE" 2>&1 || true
        continue ;;
      *) log "autopilot: cannot yet tell who pushed ${br} to ${tip:0:7}; ${item} waits a tick"; continue ;;
    esac
    if [ -s "$d/held_by" ]; then
      log "autopilot: ${br} is no longer checked out at $(head -1 "$d/held_by"); resuming ${item}"
      # Resume a held stop once: a relaunch that stops before it starts (no open PR, say) keeps
      # stopped_head but would otherwise keep held_by too, relaunching and pushing every tick.
      rm -f "$d/held_by"
    elif [ "$unblocked" = 1 ]; then
      log "autopilot: the blockers of ${item} are closed; resuming it on ${tip:0:7}"
      # on-failed.head too: the same head failing again is news to the ticket.
      rm -f "$d/blocked_since" "$d/on-failed.head"
    else
      log "autopilot: ${br} moved to ${tip:0:7} since its pipeline stopped; resuming ${item}"
    fi
    pr_pipeline_launch "$item" "$tip"
  done
  return 0
}

# Trusted read-only helpers run with the same account, PATH and closed stdin as implementation.
capability_preflight() {
  local job="$1" slug idx probe path rc probes reason EA_JOBS_CFG=""
  command -v jobs_enumerate >/dev/null || . "$PLUGIN_ROOT/scripts/lib-jobs.sh"
  jobs_cfg_load
  IFS='|' read -r slug idx _ <<< "$(jobs_enumerate | awk -F'|' -v k="$job" '($1 "." $3)==k {print; exit}')"
  [ -n "$slug" ] || { echo "cannot resolve job $job"; return 1; }
  probes="$(_arcl "projects.$slug.job.$idx.capability_probes")"
  [ -n "$probes" ] || return 0
  path="$(yaml_project_scalar "$slug" path)"
  while IFS= read -r probe; do
    if ! [[ "$probe" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]*$ ]] ||
       ! yaml_project_list "$slug" exec allowed_commands | grep -Fxq -- "$probe"; then
      echo "invalid capability probe, configure a helper from exec.allowed_commands"
      return 1
    fi
    rc=0
    ( cd "$path" && with_timeout 15 env "$probe" ) </dev/null >/dev/null 2>&1 || rc=$?
    case "$rc" in
      0) continue ;;
      1) reason="capability missing, restore headless access or staged inputs" ;;
      124) reason="probe timed out, check helper availability" ;;
      *) reason="probe unavailable, check installation and permissions" ;;
    esac
    echo "$probe: $reason"
    return 1
  done <<< "$probes"
}
