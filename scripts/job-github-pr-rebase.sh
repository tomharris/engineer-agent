#!/bin/bash
# job-github-pr-rebase.sh — the github / pr-rebase scheduled job: rebase one of your open PRs that
# conflicts with its base, resolve the conflicts, and force-push it. One PR per run, oldest first.
#
# Usage: job-github-pr-rebase.sh --job <project>.<id> [--errors <file>] [--items <file>] [--budget <usd>] [--preview]
#   --preview  print what would happen to each conflicting PR; changes nothing and starts no model
# Exit: 0 ok (items = PRs pushed), 1 setup error, 2 usage, 3 GitHub unavailable.
#
# THE MODEL NEVER PUSHES. Bash picks the PR, starts the rebase on a detached HEAD in a throwaway
# worktree, checks the result, runs exec.validate and pushes one sha to one branch with
# --force-with-lease pinned to the head it started from. The model runs only when the rebase stops
# on a conflict, and has no push, gh or network verb. This is the one forced push in the plugin:
# confined-push.sh, which models can call, stays unforced.
#
# State: state/jobs/<key>.prs/<owner>~<repo>~<n>, key=value lines, all about one PR head:
#   tries  "<head> <n>": attempts made. MAX_TRIES ends them until the branch moves
#   noted  "<head> <why>": the skip or failure last pushed as a notification
set -uo pipefail

PLUGIN_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "${PLUGIN_ROOT}/scripts/lib-paths.sh"
. "${PLUGIN_ROOT}/scripts/lib-jobs.sh"
. "${PLUGIN_ROOT}/scripts/lib-confined-run.sh"
. "${PLUGIN_ROOT}/scripts/lib-review.sh"
. "${PLUGIN_ROOT}/scripts/lib-stray.sh"
ea_trust_system_ca

JOB="" ERRORS="/dev/null" ITEMS="/dev/null" BUDGET="" PREVIEW=0
while [ $# -gt 0 ]; do
  case "$1" in
    --job) JOB="$2"; shift 2 ;;       --errors) ERRORS="$2"; shift 2 ;;
    --items) ITEMS="$2"; shift 2 ;;   --budget) BUDGET="$2"; shift 2 ;;
    --preview) PREVIEW=1; shift ;;
    *) echo "unknown argument $1" >&2; exit 2 ;;
  esac
done
[ -n "$JOB" ] || { echo "--job is required" >&2; exit 2; }

AGENT_DIR="$EA_AGENT_DIR"
LOG_FILE="${EA_AGENT_DIR}/state/jobs.log"
CLAUDE_BIN="${CLAUDE_BIN:-$(command -v claude || echo "${HOME}/.local/bin/claude")}"
NOTIFY="${EA_NOTIFY_BIN:-${PLUGIN_ROOT}/scripts/notify.sh}"
BUDGET="${BUDGET:-5.00}"
GH_TIMEOUT="${EA_POLL_CMD_TIMEOUT:-120}"
VALIDATE_TIMEOUT="${EA_PR_REBASE_VALIDATE_TIMEOUT:-1500}"
MAX_TRIES=2
mkdir -p "$(dirname "$LOG_FILE")"

log() { printf '%s %s: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$JOB" "$*" >> "$LOG_FILE"; }
err() { printf '%s\n' "$*" >> "$ERRORS"; log "ERROR: $*"; [ "$PREVIEW" = 0 ] || echo "error: $*" >&2; }
push() { "$NOTIFY" --fyi --title "engineer-agent: PR rebase" --priority "$1" --message "$2" </dev/null >>"$LOG_FILE" 2>&1 || true; }
echo 0 > "$ITEMS"

jobs_cfg_load
IFS='|' read -r SLUG IDX _ <<< "$(jobs_enumerate | awk -F'|' -v k="$JOB" '($1 "." $3) == k { print; exit }')"
[ -n "${SLUG:-}" ] || { echo "no such job: $JOB" >&2; exit 2; }
reason="$(jobs_validate_pr_rebase "$SLUG" "$IDX")" || { echo "$reason" >&2; exit 2; }
P="projects.${SLUG}.job.${IDX}"
PREFIX="$(_jcfg agent.branch_prefix)"; PREFIX="${PREFIX:-engineer-agent}"
PROJECT_PATH="$(yaml_project_scalar "$SLUG" path)"; PROJECT_PATH="${PROJECT_PATH/#\~/$HOME}"
# The top level: git resolves pathspecs and check-ignore paths from where it runs.
PROJECT_PATH="$(git -C "$PROJECT_PATH" rev-parse --show-toplevel 2>/dev/null)" && COMMON="$(repo_common_dir "$PROJECT_PATH")" || { err "projects.${SLUG}.path is not a git checkout"; exit 1; }
# github.repos may also list an issues-only repo; only the checkout's own repo can be rebased here.
REPO="$(git -C "$PROJECT_PATH" config --get remote.origin.url 2>/dev/null \
  | sed -E 's#^(git@[^:]+:|https?://[^/]+/|ssh://[^/]+/)##; s#\.git$##' | tr '[:upper:]' '[:lower:]')"
grep -qxF -- "$REPO" <<< "$(gr_project_repos "$SLUG")" \
  || { err "origin of ${PROJECT_PATH} (${REPO:-none}) is not in projects.${SLUG}.github.repos"; exit 1; }

# _exec_command drops an unusable command with a log line, which here would skip the check.
project_validate_command "$SLUG"
[ -n "$VALIDATE_CMD" ] || { err "projects.${SLUG}.exec.validate is not usable (see state/jobs.log)"; exit 1; }

if [ "$PREVIEW" = 0 ]; then
  cap="$(_jcfg "${P}.daily_cap")"; cap="${cap:-5}"
  n="$(job_picks_today "$JOB")"
  [ "$n" -lt "$cap" ] || { log "daily_cap ${cap} reached (${n} today)"; exit 0; }
fi

SD="$(job_path "$JOB" prs)"
[ "$PREVIEW" = 1 ] || mkdir -p "$SD"
st_get() { awk -F= -v k="$1" '$1==k {sub(/^[^=]*=/,""); print; exit}' "$SF" 2>/dev/null; }
st_set() {
  local tmp="$SF.tmp.$$"
  { grep -v "^$1=" "$SF" 2>/dev/null; printf '%s=%s\n' "$1" "$2"; } > "$tmp" && mv "$tmp" "$SF"
}
tries() { local h c; read -r h c <<< "$(st_get tries)"; if [ "${h:-}" = "$OLD" ]; then echo "${c:-0}"; else echo 0; fi; }
# note <why> <priority> <message> — push once per head and reason.
note() {
  [ "$(st_get noted)" != "${OLD} $1" ] || return 0
  st_set noted "${OLD} $1"
  push "$2" "$3"
}
pgit() { git -C "$PROJECT_PATH" -c core.hooksPath=/dev/null "$@"; }

# branch_in_use — prints the item whose live run is working on $BR (its worktree may not hold the
# branch right now: a pipeline waiting on CI has none).
branch_in_use() {
  local f pid id
  for f in "$INFLIGHT_DIR"/*; do
    [ -f "$f" ] || continue
    IFS="	" read -r pid _ < "$f"
    kill -0 "$pid" 2>/dev/null || continue
    id="${f##*/}"; id="${id%.pipeline}"; id="${id%.md}"
    if [ "$(head -1 "${PR_PIPELINE_DIR}/${id}/branch" 2>/dev/null)" = "$BR" ] \
       || [ "$(cut -d'|' -f2 "${PR_PIPELINE_DIR}/${id}/feedback_branch" 2>/dev/null)" = "$BR" ]; then
      echo "$id"; return 0
    fi
  done
  return 1
}

# child_prs — how many open PRs have $BR as their base (0 or 1+); rc 1 if unknown.
child_prs() {
  with_timeout "$GH_TIMEOUT" gh pr list --repo "$REPO" --base "$BR" --state open --limit 1 --json number --jq length 2>>"$LOG_FILE"
}

# eligible — rc 0 when $PR may be rebased now. Otherwise sets WHY, and NOTE=<code> when a person has
# to act on it.
eligible() {
  local v holder here
  WHY="" NOTE=""
  [ "$FORK" = false ] || { WHY="the branch is on a fork"; return 1; }
  [[ "$BR" =~ ^[A-Za-z0-9._/-]+$ ]] && [[ "$BR" != *..* ]] && base_branch_valid "$BASE" && [ "$BR" != "$BASE" ] \
    || { WHY="unusable branch name"; return 1; }
  [[ "$OLD" =~ ^[0-9a-f]{40}$ ]] || { WHY="unreadable head"; return 1; }
  [ "$(tries)" -lt "$MAX_TRIES" ] || { WHY="already tried on this head"; return 1; }
  case "$BR" in "${PREFIX}/"?*) ;; *) WHY="${BR} is not under ${PREFIX}/" NOTE=prefix; return 1 ;; esac
  if v="$(branch_in_use)"; then WHY="${v} is still running on ${BR}"; return 1; fi
  # The rebase pulls the base's code into a run that builds it, and only the default branch is taken
  # to be reviewed. This also skips a PR stacked on another one.
  [ "$BASE" = "$DEFAULT" ] || { WHY="its base ${BASE} is not the default branch (${DEFAULT})" NOTE=base; return 1; }
  # Rebasing the parent of a stack orphans the commits its children share with it.
  v="$(child_prs)" || { WHY="could not check for stacked PRs"; return 1; }
  [ "$v" = 0 ] || { WHY="another open PR is stacked on it" NOTE=stack; return 1; }
  # The run builds the branch's code, so every push to it must be yours.
  v="$(gr_branch_pusher_verdict "$REPO" "$BR")"
  case "$v" in
    ok) ;;
    "pushed by "*) WHY="$(printf '%s' "$v" | _neutral | cut -c1-80)" NOTE=pusher; return 1 ;;
    *) WHY="cannot tell who pushed to it (${v})"; return 1 ;;
  esac
  holder="$(branch_holder "$PROJECT_PATH" "$BR")"
  if [ -n "$holder" ] && ! agent_worktree_idle "$holder" "$COMMON"; then
    WHY="it is checked out at ${holder}" NOTE=held; return 1
  fi
  here="$(pgit rev-parse -q --verify "refs/heads/${BR}" 2>/dev/null)"
  if [ -n "$here" ] && [ "$here" != "$OLD" ]; then
    with_timeout 120 git -C "$PROJECT_PATH" fetch --quiet origin "$BR" >>"$LOG_FILE" 2>&1 || true
    pgit merge-base --is-ancestor "$here" "$OLD" 2>/dev/null \
      || { WHY="your local ${BR} has commits that are not on origin" NOTE=local; return 1; }
  fi
  return 0
}

# --- 1. pick --------------------------------------------------------------------------------------
gr_my_login >/dev/null || { err "GitHub unavailable (gh api user failed)"; exit 3; }
rows="$(with_timeout "$GH_TIMEOUT" gh pr list --repo "$REPO" --author @me --state open --limit 100 \
  --json number,headRefName,headRefOid,baseRefName,mergeable,isCrossRepository \
  --jq 'sort_by(.number)[] | select(.mergeable == "CONFLICTING")
        | "\(.number)\t\(.headRefName)\t\(.headRefOid)\t\(.baseRefName)\t\(.isCrossRepository)"' 2>>"$LOG_FILE")" \
  || { err "could not list open PRs in ${REPO}"; exit 3; }

DEFAULT="$(with_timeout 60 git -C "$PROJECT_PATH" ls-remote --symref origin HEAD 2>>"$LOG_FILE" \
  | awk '$1=="ref:" { sub(/^refs\/heads\//,"",$2); print $2; exit }')"
[ -n "$DEFAULT" ] || { err "could not read the default branch of ${REPO}"; exit 3; }

PR=""
while IFS="	" read -r n BR OLD BASE FORK; do
  [[ "$n" =~ ^[0-9]+$ ]] || continue
  SF="$SD/${REPO%%/*}~${REPO#*/}~${n}"
  LABEL="${REPO}#${n}" URL="https://github.com/${REPO}/pull/${n}"
  if eligible; then
    [ "$PREVIEW" = 0 ] || { echo "${LABEL} ${BR}: would rebase onto ${BASE}"; continue; }
    PR="$n"; break
  fi
  [ "$PREVIEW" = 0 ] || { echo "${LABEL} ${BR}: skipped, ${WHY}"; continue; }
  log "${LABEL} skipped: ${WHY}"
  [ -z "$NOTE" ] || note "$NOTE" normal "${LABEL} conflicts with ${BASE} but was not rebased: ${WHY}. ${URL}"
done <<< "$rows"
if [ "$PREVIEW" = 1 ]; then [ -n "$rows" ] || echo "no conflicting PRs in ${REPO}"; exit 0; fi
[ -n "$PR" ] || { log "nothing to rebase"; exit 0; }

# --- 2. worktree ----------------------------------------------------------------------------------
# <id>-<epoch> and <id>.pipeline are the names agent_worktree_idle matches, so the sweep leaves a
# live run's worktree alone.
ID="rebase-${REPO//\//-}-${PR}"
RD="${EA_AGENT_DIR}/state/pr-rebase/${ID}"
WT=""
cleanup() { [ -z "$WT" ] || teardown_run_worktree "$PROJECT_PATH" "$WT"; WT=""; inflight_end "${ID}.pipeline"; }
trap cleanup EXIT
trap 'exit 143' TERM INT
rm -rf "$RD"; mkdir -p "$RD"
inflight_begin "${ID}.pipeline" "$SLUG"
st_set tries "${OLD} $(( $(tries) + 1 ))"
job_record_pick "$JOB" "$LABEL"

# failed <message> — may be transient: retried until MAX_TRIES, then one push.
failed() {
  log "${LABEL}: $1"
  [ "$(tries)" -lt "$MAX_TRIES" ] || note failed high "⚠️ Could not rebase ${LABEL}: $1. The PR is unchanged. ${URL}"
  exit 0
}
# give_up <message> — needs a person: not tried again until the branch moves.
give_up() { st_set tries "${OLD} ${MAX_TRIES}"; failed "$1"; }

with_timeout 120 git -C "$PROJECT_PATH" fetch --quiet origin "+refs/heads/${BASE}:refs/remotes/origin/${BASE}" \
  "+refs/heads/${BR}:refs/remotes/origin/${BR}" >>"$LOG_FILE" 2>&1 || failed "git fetch failed"
[ "$(pgit rev-parse "refs/remotes/origin/${BR}")" = "$OLD" ] || { log "${LABEL} moved since it was listed; next run"; exit 0; }
BASE_SHA="$(pgit rev-parse "refs/remotes/origin/${BASE}")"
LOCAL="$(pgit rev-parse -q --verify "refs/heads/${BR}" 2>/dev/null)"
holder="$(branch_holder "$PROJECT_PATH" "$BR")"
[ -z "$holder" ] || ! agent_worktree_idle "$holder" "$COMMON" || remove_agent_worktree "$COMMON" "$holder"

WT="${AGENT_DIR}/worktrees/${ID}-$(date +%s)"
mkdir -p "$(dirname "$WT")"
# Detached, so the local branch ref moves only after the push has succeeded.
pgit worktree add --quiet --detach "$WT" "$OLD" >>"$LOG_FILE" 2>&1 || failed "could not create a worktree"
ADMIN="$(worktree_admin "$COMMON" "$(cd "$WT" && pwd -P)")" || failed "could not find the worktree's git dir"
# After the model has run, its worktree's .git file is not trusted.
wgit() { git --git-dir="$ADMIN" --work-tree="$WT" -c core.hooksPath=/dev/null -c core.fsmonitor=false "$@"; }
rebasing() { [ -d "$ADMIN/rebase-merge" ] || [ -d "$ADMIN/rebase-apply" ]; }
prepare_run_worktree "$SLUG" "$WT"

# --- 3. rebase ------------------------------------------------------------------------------------
rebase_model() {
  if [ -n "${EA_WORKFLOW_BUDGET:-}" ]; then
    python3 "$PLUGIN_ROOT/scripts/workflow_spend.py" "$AGENT_DIR/state" "$LABEL" "$SLUG" rebase "$CLAUDE_BIN" "$@"
  else
    "$CLAUDE_BIN" "$@"
  fi
}

log "${LABEL}: rebasing ${BR} (${OLD:0:7}) onto ${BASE} (${BASE_SHA:0:7})"
# updateRefs would move other local branches. It is saved in the rebase state, so --continue keeps it.
( cd "$WT" && GIT_EDITOR=true with_timeout 300 git -c core.hooksPath=/dev/null -c rebase.updateRefs=false \
    -c rebase.autoSquash=false -c rebase.rebaseMerges=false rebase "$BASE_SHA" ) </dev/null >>"$LOG_FILE" 2>&1
rc=$?
FILES=""
if rebasing; then
  FILES="$(wgit diff --name-only --diff-filter=U | head -5 | paste -sd, - | sed 's/,/, /g')"
  [ -n "$FILES" ] || failed "the rebase stopped without a conflict (see state/jobs.log)"
  project_build_rules "$SLUG"
  nonce="$(od -An -tx1 -N8 /dev/urandom | tr -d ' \n')"
  blocked="$RD/unresolved.txt"
  # No confined-push.sh, branch or checkout-branch rule. `rebase --continue` has no `:*`, so no other
  # rebase form (--abort, --exec) matches.
  tools=( Read Edit Write Glob Grep "${CONFINED_GIT_READ_RULES[@]}" "Bash(git add:*)" "Bash(git rm:*)"
    "Bash(git mv:*)" "Bash(git restore:*)" "Bash(git commit:*)" "Bash(git checkout --ours:*)"
    "Bash(git checkout --theirs:*)" "Bash(git rebase --continue)" "Edit(/${blocked})"
    ${BUILD_RULES[@]+"${BUILD_RULES[@]}"} "Bash(echo:*)" )
  prompt="A rebase of the pull request branch ${BR} onto origin/${BASE} is in progress in the current directory (a git worktree on a detached HEAD; stay inside it) and has stopped on conflicts. Finish it. \
For each stop: read both sides of every conflicted file (git diff, git log, git show), resolve so that both the base's change and the commit's intent survive, git add the files by path, then run exactly 'git rebase --continue' (the editor is already disabled). Repeat until the rebase is finished. In a rebase 'ours' is the base and 'theirs' is the PR's commit. The branch before the rebase is ${OLD}: 'git show ${OLD}:<path>' shows how it was meant to look, including conflicts resolved in earlier merge commits, which a rebase drops. \
Where the base already does what a commit did, keep the base's version. Regenerate generated files (lockfiles, schema dumps, type stubs) with the project's own commands where you can, instead of merging them by hand. Afterwards check that nothing is defined twice, no conflict marker is left and nothing refers to code a resolution dropped. Do not change anything the conflicts and the checks do not require. \
If the two sides make incompatible product or design decisions, or you cannot regenerate a file, do not guess: write ${blocked} with the first line exactly 'UNRESOLVED ${nonce}' and then, in at most 5 lines, what a person has to decide, and stop. \
Once the rebase is finished: $(validation_prompt) Commit any further fix as a new commit. \
Never skip, delete or weaken a test, lint rule or type check. Do not edit CI configuration. Do not push, and do not touch other branches: the caller checks the result and pushes it. ${SHELL_RULE} ${STAGING_RULE} ${NO_MEMORY_RULE} Be concise."
  log "${LABEL}: conflicts in ${FILES}; starting the resolution run (budget ${BUDGET})"
  ( cd "$WT" && GIT_EDITOR=true rebase_model -p --plugin-dir "$PLUGIN_ROOT" --model sonnet --permission-mode acceptEdits \
      --allowedTools "${tools[@]}" --max-budget-usd "$BUDGET" "$prompt" </dev/null ) >>"$LOG_FILE" 2>&1
  if [ "$(head -1 "$blocked" 2>/dev/null)" = "UNRESOLVED ${nonce}" ]; then
    give_up "it needs your decision: $(tail -n +2 "$blocked" | tr '\r\n\t' '   ' | _neutral | cut -c1-300)"
  fi
  ! rebasing || failed "the resolution run did not finish the rebase"
elif [ "$rc" != 0 ]; then
  failed "git rebase failed (see state/jobs.log)"
fi

# --- 4. check the result --------------------------------------------------------------------------
# All from the project's own repo and the recorded shas; the run's report is not used.
NEW="$(wgit rev-parse HEAD 2>/dev/null)"
[[ "$NEW" =~ ^[0-9a-f]{40}$ ]] || failed "unreadable result"
[ -z "$(wgit status --porcelain --untracked-files=no --ignore-submodules=all 2>&1)" ] || failed "the resolution run left uncommitted changes"
pgit merge-base --is-ancestor "$BASE_SHA" "$NEW" || failed "the result is not based on ${BASE}"
# Pushing the base's own tree would make GitHub close or empty the PR.
[ "$(pgit rev-parse "${BASE_SHA}^{tree}")" != "$(pgit rev-parse "${NEW}^{tree}")" ] || give_up "nothing is left of it after the rebase; ${BASE} already has its changes. Close it if that is right"
# Explicit options, so the user's git config or the repo's attributes cannot blank or color a diff.
rawdiff() { pgit -c core.quotePath=false diff --no-ext-diff --no-textconv --no-color --no-relative --no-renames --text "$@"; }
# awk, not `grep -c`, whose exit 1 on no match would hide a failed diff.
markers() { rawdiff "$1" "$2" | LC_ALL=C awk '/^\+(<<<<<<<|>>>>>>>|[|][|][|][|][|][|][|]) / {n++} END {print n + 0}'; }
old_base="$(pgit merge-base "$BASE_SHA" "$OLD")"
now="$(markers "$BASE_SHA" "$NEW")" && was="$(markers "$old_base" "$OLD")" && [ "$now" -le "$was" ] || failed "conflict markers are left in the result"
stray=""
while IFS= read -r f; do
  [ -n "$f" ] && ! pgit cat-file -e "${OLD}:${f}" 2>/dev/null || continue
  if stray_kind "$f" >/dev/null || pgit check-ignore --no-index -q -- "$f"; then stray="${stray:+${stray}, }${f}"; fi
done < <(rawdiff --name-only --diff-filter=A "$BASE_SHA" "$NEW")
[ -z "$stray" ] || failed "the resolution added local leftovers ($(printf '%s' "$stray" | _neutral | cut -c1-120))"

# CI runs with the repo's secrets, so its files must be exactly what git's own merge of the PR and the
# base gives. A CI conflict is refused by name: a modify/delete one leaves the file in the merged tree
# without markers.
CI_PATHS=( .github .circleci .buildkite .gitlab-ci.yml .travis.yml azure-pipelines.yml Jenkinsfile )
ci_files() { pgit ls-tree -r --full-tree "$1" -- "${CI_PATHS[@]}"; }
# The tree id, then the conflicted paths, one per line (pipefail keeps merge-tree's exit code).
merged="$(pgit merge-tree --write-tree -z --name-only --no-messages "$BASE_SHA" "$OLD" 2>>"$LOG_FILE" | tr '\0' '\n')"
[ $? -le 1 ] || failed "git merge-tree failed (see state/jobs.log)"
# `~`: git names one side of a file/directory conflict <path>~<commit>.
ci_re="$(printf '%s\n' "${CI_PATHS[@]}" | sed 's/\./\\./g' | paste -sd'|' -)"
! grep -qE "^(${ci_re})(/|~|\$)" <<< "$(tail -n +2 <<< "$merged")" || give_up "its CI configuration conflicts with ${BASE}"
want="$(ci_files "${merged%%$'\n'*}")" && got="$(ci_files "$NEW")" || failed "could not compare the CI configuration"
[ "$want" = "$got" ] || give_up "the rebased branch changes CI configuration differently from the PR"
EXTRA="$(LC_ALL=C comm -13 <(rawdiff --name-only "$old_base" "$OLD" | LC_ALL=C sort) \
  <(rawdiff --name-only "$BASE_SHA" "$NEW" | LC_ALL=C sort) | head -5 | paste -sd, - | sed 's/,/, /g')"

log "${LABEL}: running exec.validate on ${NEW:0:7}"
# One simple command (_exec_command), so splitting on spaces runs it without a shell.
read -ra vcmd <<< "$VALIDATE_CMD"
( cd "$WT" && with_timeout "$VALIDATE_TIMEOUT" "${vcmd[@]}" ) </dev/null > "$RD/validate.log" 2>&1 \
  || failed "exec.validate fails on the rebased branch (log: ${RD}/validate.log)"

# --- 5. push --------------------------------------------------------------------------------------
if v="$(branch_in_use)"; then log "${LABEL}: ${v} started on ${BR} meanwhile; not pushing"; exit 0; fi
live="$(with_timeout "$GH_TIMEOUT" gh pr view "$PR" --repo "$REPO" --json state,headRefOid,baseRefName \
  --jq '"\(.state) \(.headRefOid) \(.baseRefName)"' 2>>"$LOG_FILE")" || failed "could not re-read the PR"
[ "$live" = "OPEN ${OLD} ${BASE}" ] || { log "${LABEL} changed during the run (${live}); not pushing"; exit 0; }
pgit update-ref "refs/engineer-agent/before-rebase/${BR}" "$OLD" >>"$LOG_FILE" 2>&1 || failed "could not save the previous head"
with_timeout 120 git -C "$PROJECT_PATH" push --quiet --no-verify "--force-with-lease=refs/heads/${BR}:${OLD}" \
  origin "${NEW}:refs/heads/${BR}" </dev/null >>"$LOG_FILE" 2>&1 || failed "the push was refused (see state/jobs.log)"
echo 1 > "$ITEMS"
log "${LABEL}: pushed ${NEW:0:7} (was ${OLD:0:7})"

# Keep the local branch in step, unless it changed or was checked out during the run.
if [ -n "$LOCAL" ] && [ -z "$(branch_holder "$PROJECT_PATH" "$BR")" ]; then
  pgit update-ref -m "engineer-agent: rebased onto ${BASE}" "refs/heads/${BR}" "$NEW" "$LOCAL" >>"$LOG_FILE" 2>&1 || true
fi
push normal "Rebased ${LABEL} onto ${BASE}${FILES:+; resolved conflicts starting in $(printf '%s' "$FILES" | _neutral | cut -c1-160)}.${EXTRA:+ Also changed, not in the PR before: $(printf '%s' "$EXTRA" | _neutral | cut -c1-160).} Previous head: ${OLD:0:12}. ${URL}"
exit 0
