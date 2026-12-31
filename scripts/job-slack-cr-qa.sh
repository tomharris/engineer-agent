#!/bin/bash
# job-slack-cr-qa.sh — the slack / cr-qa scheduled job: pick the oldest trusted "CR/QA" request in
# the job's channel for one of the project's repos, review the PR (`/code-review high`), QA it against
# the ticket, and either stop or approve (Jira QA summary, approve reaction, transition). Each
# verdict is posted on the PR and as a reply in the request's Slack thread.
#
# Usage: job-slack-cr-qa.sh --job <project>.<id> --errors <file> --items <file> [--budget <usd>]
# Exit: 0 ok (nothing eligible, a review/QA stop, or approved), 1 error, 3 Slack/Jira unavailable.
#
# Every external write is bash behind its own tier (slack-react, slack-post, pr-comment, jira-comment,
# jira-transition, security-review), checked before the claim. The ledger
# (state/jobs/<key>.requests.tsv) is the dedup key: a request is handled at most once.
set -uo pipefail
PLUGIN_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "${PLUGIN_ROOT}/scripts/lib-paths.sh"
. "${PLUGIN_ROOT}/scripts/lib-jobs.sh"
. "${PLUGIN_ROOT}/scripts/lib-secret.sh"
. "${PLUGIN_ROOT}/scripts/lib-jira-api.sh"
. "${PLUGIN_ROOT}/scripts/lib-confined-run.sh"
. "${PLUGIN_ROOT}/scripts/lib-review.sh"
. "${PLUGIN_ROOT}/scripts/lib-cr-qa.sh"
ea_trust_system_ca
JOB="" ERRORS="/dev/null" ITEMS="/dev/null" BUDGET=""
while [ $# -gt 0 ]; do
  case "$1" in
    --job) JOB="$2"; shift 2 ;;       --errors) ERRORS="$2"; shift 2 ;;
    --items) ITEMS="$2"; shift 2 ;;   --budget) BUDGET="$2"; shift 2 ;;
    *) echo "unknown argument $1" >&2; exit 2 ;;
  esac
done
[ -n "$JOB" ] || { echo "--job is required" >&2; exit 2; }
LOG_FILE="${EA_AGENT_DIR}/state/jobs.log"
CLAUDE_BIN="${CLAUDE_BIN:-$(command -v claude || echo "${HOME}/.local/bin/claude")}"
BUDGET="${BUDGET:-${EA_CRQA_BUDGET_USD:-3.00}}"
GH_TIMEOUT="${EA_POLL_CMD_TIMEOUT:-120}"
# A transient failure before any verdict leaves the request `retry`: picked again after RETRY_AFTER
# seconds, up to MAX_ATTEMPTS runs, then recorded `error`.
MAX_ATTEMPTS="${EA_CRQA_ATTEMPTS:-3}"
RETRY_AFTER="${EA_CRQA_RETRY_AFTER:-1800}"
WRITE_RETRY_DELAY="${EA_CRQA_WRITE_RETRY_DELAY:-10}"
log() { printf '%s %s: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$JOB" "$*" >> "$LOG_FILE"; }
err() { printf '%s\n' "$*" >> "$ERRORS"; log "ERROR: $*"; }
echo 0 > "$ITEMS"

jobs_cfg_load
IFS='|' read -r SLUG IDX _ <<< "$(jobs_enumerate | awk -F'|' -v k="$JOB" '($1 "." $3) == k { print; exit }')"
[ -n "${SLUG:-}" ] || { echo "no such job: $JOB" >&2; exit 2; }
P="projects.${SLUG}.job.${IDX}"
PREFIX="$(_arc "$P.trigger_prefix")"; PREFIX="${PREFIX:-CR/QA}"
CLAIM="$(_arc "$P.reactions.claim")"; CLAIM="${CLAIM:-eyes}"
APPROVE="$(_arc "$P.reactions.approve")"; APPROVE="${APPROVE:-approve}"
TRANSITION="$(_arc "$P.transition")"
SEC_CMD="$(_arc "$P.security.command")"; SEC_CMD="${SEC_CMD/#\~/$HOME}"
SEC_TO="$(jobs_duration_seconds "$(_arc "$P.security.timeout")")"; SEC_TO="${SEC_TO:-1800}"
QA_TO="$(jobs_duration_seconds "$(_arc "$P.qa.timeout")")"; QA_TO="${QA_TO:-1800}"
TRUSTED="$(_arcl "$P.trusted_authors")"
LEDGER="$(job_path "$JOB" requests.tsv)"
PROJECT_PATH="$(yaml_project_scalar "$SLUG" path)"; PROJECT_PATH="${PROJECT_PATH/#\~/$HOME}"
ALLOWED="$(yaml_project_list "$SLUG" exec allowed_commands | grep -E '^[A-Za-z0-9._/-]+$')"

# --- guards and tiers (before anything is claimed) ------------------------------------------------
cap="$(_jcfg "$P.daily_cap")"; cap="${cap:-10}"
n="$(job_picks_today "$JOB")"
[ "$n" -lt "$cap" ] || { log "skipped: daily_cap ${cap} reached (${n} today)"; exit 0; }
missing=""
for t in slack-react slack-post pr-comment jira-comment jira-transition security-review; do
  jobs_autonomy_allows "$t" || missing="${missing}${missing:+, }${t}"
done
[ -z "$missing" ] || { err "cr-qa needs autonomy tier(s): ${missing}"; exit 1; }
[ -e "$PROJECT_PATH/.git" ] || { err "project path '${PROJECT_PATH}' is not a git checkout"; exit 1; }

# --- find -----------------------------------------------------------------------------------------
w="$(_arc "projects.${SLUG}.slack.workspace")"; [ -n "$w" ] || w="$(_arc agent.slack.workspace)"
ea_slack_bin "$(_arc agent.slack.method)" "$(_arc agent.slack.bin)" "$w"
TMPD="$(mktemp -d "${TMPDIR:-/tmp}/crqa.XXXXXX")"
WT="" REF=""
cleanup() {
  [ -z "$WT" ] || teardown_run_worktree "$PROJECT_PATH" "$WT"
  [ -z "$REF" ] || git -C "$PROJECT_PATH" update-ref -d "$REF" >/dev/null 2>&1
  rm -rf "$TMPD"
}
trap cleanup EXIT
jobs_kill_tree_children() { local c; for c in $(pgrep -P $$ 2>/dev/null); do jobs_kill_tree "$c"; done; }
# One request per run: the oldest eligible one across the job's channels. A channel that can't be
# read is reported and skipped; the run fails only when none could be read.
read_ok=0
: > "$TMPD/cands.tsv"
while IFS= read -r ch; do
  [ -n "$ch" ] || continue
  if ! with_timeout "$GH_TIMEOUT" "$SLACK_BIN" read "$ch" 100 --json ${SLACK_WS[@]+"${SLACK_WS[@]}"} > "$TMPD/msgs.json" 2>>"$LOG_FILE"; then
    err "Slack read of ${ch} failed"; continue
  fi
  jq -e 'type == "array" and all(has("reactions"))' "$TMPD/msgs.json" >/dev/null 2>&1 \
    || { err "the Slack backend returned no reactions; cr-qa needs them to skip claimed requests"; exit 3; }
  read_ok=1
  crqa_candidates "$TMPD/msgs.json" "$PREFIX" "$(_arcl "$P.trusted_slack_users")" "$(gr_project_repos "$SLUG")" "$LEDGER" "$CLAIM" "$RETRY_AFTER" \
    | awk -F'\t' -v c="$ch" 'BEGIN { OFS = "\t" } { $1 = $1 OFS c; print }' >> "$TMPD/cands.tsv"
done <<< "$(crqa_channels "$P")"
[ "$read_ok" = 1 ] || exit 3
mkdir -p "$JOBS_STATE_DIR"
STATUSES="$(_arcl "$P.require.statuses")"
jira_ready=0 picked=0

# A ticket outside require.statuses is skipped without a ledger row, so it is retried once the
# ticket moves; the next candidate is tried instead. Every other skip below ends the run.
while IFS="	" read -r -u 3 TS CHANNEL PR_URL REPO PR KEY _; do
  log "considering ${PR_URL} (${KEY:-no ticket yet}) from ${TS} in ${CHANNEL}"

  # The channel read is parsed from a text blob, where a message body can imitate another message's
  # header. It only nominates a ts: re-read that message alone (its real header comes first) and act
  # on what that read says. If the real message is not a trusted request for this project, the ts
  # is marked untrusted — safe, since no trusted request lives at that ts.
  with_timeout "$GH_TIMEOUT" "$SLACK_BIN" thread "$CHANNEL" "$TS" --json ${SLACK_WS[@]+"${SLACK_WS[@]}"} > "$TMPD/thread.json" 2>>"$LOG_FILE" \
    || { err "Slack read of ${TS} failed"; exit 3; }
  poster="$(jq -r --arg t "$TS" '.[0] | select(.ts == $t) | .user_id // empty' "$TMPD/thread.json" 2>/dev/null)"
  again="$(jq -r --arg t "$TS" '.[0] | select(.ts == $t) | .text // empty' "$TMPD/thread.json" 2>/dev/null)"
  verified="$(crqa_parse "$again")"
  if ! _arcl "$P.trusted_slack_users" | grep -qxF -- "$poster" \
     || [ -z "$verified" ] || ! gr_project_repos "$SLUG" | grep -qxF -- "$(printf '%s' "$verified" | cut -f2)" \
     || [ "$(printf '%s' "$again" | sed -E 's/^[[:space:]]+//' | head -n1 | cut -c1-${#PREFIX})" != "$PREFIX" ]; then
    crqa_ledger_set "$LEDGER" "$TS" "$PR_URL" "$KEY" untrusted
    log "request ${TS} did not verify (poster ${poster:-unknown}); skipped"
    exit 0
  fi
  # A request due again may carry this job's own claim; any other reaction still skips it.
  if crqa_due "$LEDGER" "$TS" "$RETRY_AFTER"; then others="[\"${CLAIM}\"]"; else others='[]'; fi
  if [ "$(jq -r --arg t "$TS" --argjson o "$others" '.[0] | select(.ts == $t) | (.reactions // []) - $o | length' "$TMPD/thread.json" 2>/dev/null)" != 0 ]; then
    log "request ${TS} already has a reaction; skipped"
    continue
  fi
  IFS="	" read -r PR_URL REPO PR KEY _ <<< "$verified"
  if [ -z "$KEY" ]; then
    meta="$(with_timeout "$GH_TIMEOUT" gh pr view "$PR" --repo "$REPO" --json title,headRefName 2>>"$LOG_FILE")" \
      || { err "could not read ${PR_URL}"; exit 1; }
    KEY="$(crqa_ticket_from_pr "$(printf '%s' "$meta" | jq -r '.title // empty')" "$(printf '%s' "$meta" | jq -r '.headRefName // empty')")"
    if [ -z "$KEY" ]; then
      crqa_ledger_set "$LEDGER" "$TS" "$PR_URL" "" no-ticket
      printf 'CR/QA skipped: no Jira ticket. Link one in the request, or name exactly one in the PR title or branch, and post a new request.\n' > "$TMPD/c.md"
      with_timeout "$GH_TIMEOUT" "$SLACK_BIN" send "$CHANNEL" "$(cat "$TMPD/c.md")" --thread "$TS" --json ${SLACK_WS[@]+"${SLACK_WS[@]}"} >>"$LOG_FILE" 2>&1 \
        || err "Slack reply in thread ${TS} failed"
      log "request ${TS} names no single Jira ticket (${PR_URL}); skipped"
      exit 0
    fi
    log "ticket ${KEY} taken from ${PR_URL}"
  fi

  # --- ticket status and trust (before any reaction or model run) ----------------------------------
  if [ "$jira_ready" = 0 ]; then
    ar_jira_init || { err "Jira unavailable: ${AR_ERR}"; exit 3; }
    jira_ready=1
  fi
  jira_get_issue "$KEY" "$TMPD/issue.json" || { err "could not read ${KEY} (HTTP ${JIRA_HTTP})"; exit 3; }
  if ! crqa_status_allowed "$TMPD/issue.json" "$STATUSES"; then
    log "${KEY} status '$(jq -r '.fields.status.name // "unknown"' "$TMPD/issue.json")' not in require.statuses; skipped for now"
    continue
  fi
  reason="$(jira_untrusted_reason "$TMPD/issue.json" "$TRUSTED")"
  if [ -n "$reason" ]; then
    crqa_ledger_set "$LEDGER" "$TS" "$PR_URL" "$KEY" untrusted
    printf 'CR/QA skipped: ticket text is not from a trusted author.\n' > "$TMPD/c.md"
    jira_add_comment "$KEY" "$TMPD/c.md" || err "Jira comment on ${KEY} failed (HTTP ${JIRA_HTTP})"
    log "untrusted ${KEY}: ${reason}"
    exit 0
  fi

  # One verdict per PR head: the same PR requested again (another channel, a repost) before new
  # commits gets a pointer to the verdict it already has instead of a second, possibly different one.
  view="$(with_timeout "$GH_TIMEOUT" gh pr view "$PR" --repo "$REPO" --json baseRefName,headRefOid 2>>"$LOG_FILE")"
  BASE="$(printf '%s' "$view" | jq -r '.baseRefName // empty' 2>/dev/null)"
  SHA="$(printf '%s' "$view" | jq -r '.headRefOid // empty' 2>/dev/null)"
  [[ "$BASE" =~ ^[A-Za-z0-9._/-]+$ ]] && [[ "$SHA" =~ ^[0-9a-f]{40}$ ]] || { err "could not read ${PR_URL}"; exit 1; }
  if prior="$(crqa_ledger_verdict "$LEDGER" "$PR_URL" "$SHA" "$TS")"; then
    crqa_ledger_set "$LEDGER" "$TS" "$PR_URL" "$KEY" duplicate "" "$SHA"
    printf 'CR/QA skipped: this PR already has a verdict (%s) for commit %s from another request; see the PR. Post a new request after pushing changes.\n' "$prior" "${SHA:0:7}" > "$TMPD/c.md"
    with_timeout "$GH_TIMEOUT" "$SLACK_BIN" send "$CHANNEL" "$(cat "$TMPD/c.md")" --thread "$TS" --json ${SLACK_WS[@]+"${SLACK_WS[@]}"} >>"$LOG_FILE" 2>&1 \
      || err "Slack reply in thread ${TS} failed"
    log "request ${TS} duplicates the ${prior} verdict on ${PR_URL} at ${SHA:0:7}; skipped"
    continue
  fi
  picked=1; break
done 3< <(sort -t "	" -k1,1n "$TMPD/cands.tsv")
[ "$picked" = 1 ] || { log "nothing eligible"; exit 0; }
log "picked ${PR_URL} (${KEY}) from ${TS} in ${CHANNEL}"

# --- claim ----------------------------------------------------------------------------------------
ATTEMPTS="$(crqa_ledger_field "$LEDGER" "$TS" 5)"
[[ "$ATTEMPTS" =~ ^[0-9]+$ ]] || ATTEMPTS=0
ATTEMPTS=$((ATTEMPTS + 1))
crqa_ledger_set "$LEDGER" "$TS" "$PR_URL" "$KEY" claimed "$ATTEMPTS" "$SHA"
# retry <reason> — a transient failure before any verdict was posted: leave the request for a
# later run while attempts remain (exit 0, so the job is not paused for it); otherwise post the
# reason and record `error`.
retry() {
  if [ "$ATTEMPTS" -lt "$MAX_ATTEMPTS" ]; then
    crqa_ledger_set "$LEDGER" "$TS" "$PR_URL" "$KEY" retry "$ATTEMPTS" "$SHA"
    err "$1; will retry (attempt ${ATTEMPTS} of ${MAX_ATTEMPTS})"; log "${KEY}: retry"; exit 0
  fi
  printf 'CR/QA: could not complete after %s attempts — %s\n' "$ATTEMPTS" "$1" > "$TMPD/c.md"
  post_verdict "$TMPD/c.md"; err "$1"; finish error 1
}
if ! with_timeout "$GH_TIMEOUT" "$SLACK_BIN" react "$CHANNEL" "$TS" "$CLAIM" --json ${SLACK_WS[@]+"${SLACK_WS[@]}"} >/dev/null 2>>"$LOG_FILE"; then
  crqa_ledger_set "$LEDGER" "$TS" "$PR_URL" "$KEY" "$([ "$ATTEMPTS" -lt "$MAX_ATTEMPTS" ] && echo retry || echo error)" "$ATTEMPTS" "$SHA"
  err "could not add :${CLAIM}: to ${TS}"; exit 1
fi
job_record_pick "$JOB" "$TS"
echo 1 > "$ITEMS"
# The job watchdog (jobs-tick.sh) TERMs a run that overstays: record it, so the request is not
# left `claimed` with nobody working on it.
# Once an outcome is decided (decide), it is in the ledger before anything is posted, and an
# interruption keeps it: a retry would post a second, possibly different verdict.
DECIDED=""
trap 'err "interrupted while handling ${PR_URL}"; crqa_ledger_set "$LEDGER" "$TS" "$PR_URL" "$KEY" "${DECIDED:-$([ "$ATTEMPTS" -lt "$MAX_ATTEMPTS" ] && echo retry || echo error)}" "$ATTEMPTS" "$SHA"; jobs_kill_tree_children; exit 1' TERM INT
decide() { DECIDED="$1"; crqa_ledger_set "$LEDGER" "$TS" "$PR_URL" "$KEY" "$1" "$ATTEMPTS" "$SHA"; }

finish() {  # finish <outcome> <rc>
  crqa_ledger_set "$LEDGER" "$TS" "$PR_URL" "$KEY" "$1" "$ATTEMPTS" "$SHA"; log "${KEY}: $1"; exit "$2"
}
# pr_comment retries: GitHub's API fails transiently ("Something went wrong"), and a failed
# comment is not posted.
pr_comment() {
  local try
  for try in 1 2 3; do
    with_timeout "$GH_TIMEOUT" gh pr comment "$PR" --repo "$REPO" --body-file "$1" >>"$LOG_FILE" 2>&1 && return 0
    [ "$try" = 3 ] || sleep "$WRITE_RETRY_DELAY"
  done
  err "PR comment on ${PR_URL} failed"
}
slack_reply() {
  with_timeout "$GH_TIMEOUT" "$SLACK_BIN" send "$CHANNEL" "$(head -n 40 "$1")" --thread "$TS" --json ${SLACK_WS[@]+"${SLACK_WS[@]}"} >>"$LOG_FILE" 2>&1 \
    || err "Slack reply in thread ${TS} failed"
}
post_verdict() { pr_comment "$1"; slack_reply "$1"; }
verdict() {  # verdict <header> <body.md> <out.md> — a verdict once the review found nothing blocking
  { echo "$1"; echo; echo "Review: no blocking findings"; crqa_notes "$W"; echo; cat "$2"; } > "$3"
}
jira_comment() { jira_add_comment "$KEY" "$1" || err "Jira comment on ${KEY} failed (HTTP ${JIRA_HTTP})"; }
# keep_qa — QA evidence outlives the run's temp dir, for diagnosing a failed or skipped QA.
keep_qa() {
  crqa_keep_artifacts "$W" "${EA_AGENT_DIR}/state/cr-qa/${JOB}/${KEY}-$(date +%Y%m%dT%H%M%S)"
  log "${KEY}: QA evidence kept in state/cr-qa/${JOB}/"
}

# --- checkout of the PR head -----------------------------------------------------------------------
REF="refs/cr-qa/${PR}"
with_timeout "$GH_TIMEOUT" git -C "$PROJECT_PATH" fetch --quiet origin "+refs/pull/${PR}/head:${REF}" "+refs/heads/${BASE}:refs/remotes/origin/${BASE}" >>"$LOG_FILE" 2>&1 \
  && [ "$(git -C "$PROJECT_PATH" rev-parse "$REF" 2>/dev/null)" = "$SHA" ] \
  || retry "could not fetch ${PR_URL} at ${SHA:0:7}"
WT="${EA_AGENT_DIR}/worktrees/cr-qa-${SLUG}-${PR}-$(date +%s)"
git -C "$PROJECT_PATH" worktree add --quiet --detach "$WT" "$SHA" >>"$LOG_FILE" 2>&1 || { WT=""; retry "could not create a worktree for ${PR_URL}"; }

# --- QA inputs (trusted text and scripts only) ----------------------------------------------------------
W="$TMPD/work"; mkdir -p "$W/scripts"
crqa_qa_inputs "$TMPD/issue.json" "$TRUSTED" "$W"
while IFS="	" read -r id name; do
  [ -n "$name" ] || continue
  jira_download_attachment "$id" "$W/scripts/$name" || retry "could not download ${name} from ${KEY} (HTTP ${JIRA_HTTP})"
done < "$W/scripts.tsv"

# --- review ---------------------------------------------------------------------------------------
crqa_review "$WT" "$W" "$REPO" "$PR" "$BASE" "$SEC_CMD" "$SEC_TO" "$BUDGET" \
  || retry "review of ${PR_URL} could not complete: $(cat "$W/review.err")"
crqa_blocking "$W" > "$W/blocking.json" || { err "unreadable review findings"; finish error 1; }
# QA scripts can execute PR code, so a security or critical finding keeps QA from running. Decided
# before the AC guard, which may drop a medium security finding.
NO_QA=0
jq -e 'any(.[]; .source == "security" or ((.severity // "") | tostring | ascii_downcase) == "critical")' "$W/blocking.json" >/dev/null && NO_QA=1
crqa_ac_guard "$W" "${EA_AC_GUARD_BUDGET_USD:-0.50}"
# --- QA (runs even with blocking findings, so the author gets both in one pass) -------------------
if [ "$NO_QA" = 1 ]; then
  decide review-stopped
  crqa_review_comment "$W/blocking.json" "$TMPD/c.md"; printf '\nQA: not run\n' >> "$TMPD/c.md"
  post_verdict "$TMPD/c.md"
  finish review-stopped 0
fi
[ -s "$W/scripts.tsv" ] && prepare_run_worktree "$SLUG" "$WT"
crqa_runners_file "$P" "$W/runners"
QA_RC=0; crqa_qa "$WT" "$W" "$ALLOWED" "$QA_TO" "$BUDGET" "$W/runners" || QA_RC=$?
case "$QA_RC" in 0) QA_MODE=pass ;; 2) QA_MODE=notrun ;; *) QA_MODE=fail ;; esac
[ "$QA_MODE" = pass ] || keep_qa
if [ "$(jq length "$W/blocking.json")" -gt 0 ]; then
  decide review-stopped
  crqa_qa_comment "$W" "$QA_MODE" "$PR_URL" "$TMPD/q.md"
  jira_comment "$TMPD/q.md"
  crqa_review_comment "$W/blocking.json" "$TMPD/c.md"; { echo; cat "$TMPD/q.md"; } >> "$TMPD/c.md"
  post_verdict "$TMPD/c.md"
  finish review-stopped 0
fi
if [ "$QA_MODE" = notrun ]; then
  decide qa-not-run
  crqa_qa_comment "$W" notrun "$PR_URL" "$TMPD/c.md"; jira_comment "$TMPD/c.md"
  verdict "CR/QA: QA could not run" "$TMPD/c.md" "$TMPD/v.md"; post_verdict "$TMPD/v.md"
  finish qa-not-run 0
fi
if [ "$QA_MODE" = fail ]; then
  decide qa-stopped
  crqa_qa_comment "$W" fail "$PR_URL" "$TMPD/c.md"; jira_comment "$TMPD/c.md"
  verdict "CR/QA: QA failed" "$TMPD/c.md" "$TMPD/v.md"; post_verdict "$TMPD/v.md"
  finish qa-stopped 0
fi

# --- approve --------------------------------------------------------------------------------------
now="$(with_timeout "$GH_TIMEOUT" gh pr view "$PR" --repo "$REPO" --json headRefOid 2>>"$LOG_FILE" | jq -r '.headRefOid // empty' 2>/dev/null)"
[ "$now" = "$SHA" ] || retry "${PR_URL} moved from ${SHA:0:7} during the review; not approving"
crqa_qa_comment "$W" pass "$PR_URL" "$TMPD/c.md"
printf '\nReviewed commit: %s\n' "$SHA" >> "$TMPD/c.md"
jira_add_comment "$KEY" "$TMPD/c.md" || retry "Jira QA summary on ${KEY} failed (HTTP ${JIRA_HTTP})"
decide error   # until approved: a rerun would repeat the posted QA summary
with_timeout "$GH_TIMEOUT" "$SLACK_BIN" react "$CHANNEL" "$TS" "$APPROVE" --json ${SLACK_WS[@]+"${SLACK_WS[@]}"} >/dev/null 2>>"$LOG_FILE" \
  || { err "could not add :${APPROVE}: to ${TS}"; finish error 1; }
jira_transition_by_name "$KEY" "$TRANSITION"; rc=$?
case "$rc" in
  0) ;;
  4) err "no transition to '${TRANSITION}' from ${KEY}'s current status"; finish error 1 ;;
  *) err "transition of ${KEY} failed (HTTP ${JIRA_HTTP})"; finish error 1 ;;
esac
verdict "CR/QA: approved" "$TMPD/c.md" "$TMPD/v.md"; post_verdict "$TMPD/v.md"
finish approved 0
