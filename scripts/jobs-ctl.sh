#!/bin/bash
# jobs-ctl.sh — inspect and control scheduled jobs (backs /engineer-agent jobs and status).
#
# Usage:
#   jobs-ctl.sh list               one line per job: key, schedule, state, last receipt, next due
#   jobs-ctl.sh stuck [<ticket>]   tickets that need a person (stopped pipeline, unverified PR,
#                                  blocked, unreviewed draft) and paused jobs, each with its reason
#                                  and next step; with a ticket key or number, that ticket's state
#   jobs-ctl.sh workflows          GitHub attempts, stage failures and scheduler receipts
#   jobs-ctl.sh run <key>          run a job now in the foreground (ignores every/hours/days;
#                                  honors validation, pause and lock)
#   jobs-ctl.sh pause <key>        stop a job running until resumed (never expires)
#   jobs-ctl.sh resume <key>       clear a pause (manual or circuit-breaker) and its failure streak;
#                                  a circuit-breaker pause also expires after
#                                  guards.auto_resume_after_hours (default 24, 0 = never)
#   jobs-ctl.sh preview <key>      pr-rebase: list conflicting PRs and what would happen to each;
#                                  implement-next / address-feedback only: fetch each rule's tickets and show which
#                                  one would be picked and why each other one was skipped (read-only;
#                                  ignores the job's guards)
#   jobs-ctl.sh requeue <key> <pr url | request ts>
#                                  cr-qa only: let the job pick that PR's requests up again on its
#                                  next run, even with its own claim reaction on them (any other
#                                  reaction, e.g. approve, still skips a request)
#   jobs-ctl.sh rerun-pipeline <item | ticket key> [--trust-head <sha>]
#                                  start the after_pr pipeline again for an autopilot item (the
#                                  newest one for a ticket key), detached, pinned to the branch tip.
#                                  Refused when someone else pushed since the trusted head, unless
#                                  --trust-head names the tip you reviewed
# <key> is <project>.<id>.
set -uo pipefail

PLUGIN_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=lib-paths.sh
. "${PLUGIN_ROOT}/scripts/lib-paths.sh"
# shellcheck source=lib-jobs.sh
. "${PLUGIN_ROOT}/scripts/lib-jobs.sh"

die() { echo "jobs-ctl: $*" >&2; exit 2; }

known_key() {
  jobs_enumerate | awk -F'|' -v k="$1" '($1 "." $3) == k { f = 1 } END { exit !f }'
}

cmd_list() {
  . "${PLUGIN_ROOT}/scripts/lib-job-report.sh"
  jobs_report table
  printf '%s\n' "${JOB_TABLE:-No scheduled jobs configured.}"
}

cmd_preview() {
  local key="$1" row slug idx integ action reason rc out
  row="$(jobs_enumerate | awk -F'|' -v k="$key" '($1 "." $3) == k { print; exit }')"
  [ -n "$row" ] || die "no such job: $key"
  IFS='|' read -r slug idx _ integ action _ <<< "$row"
  if [ "${integ}:${action}" = github:pr-rebase ]; then
    exec bash "${PLUGIN_ROOT}/scripts/job-github-pr-rebase.sh" --job "$key" --preview
  fi
  # shellcheck source=lib-time.sh
  . "${PLUGIN_ROOT}/scripts/lib-time.sh"
  # shellcheck source=lib-queue.sh
  . "${PLUGIN_ROOT}/scripts/lib-queue.sh"
  # shellcheck source=lib-ticket-kind.sh
  . "${PLUGIN_ROOT}/scripts/lib-ticket-kind.sh"
  TMPD="$(mktemp -d)"; trap 'rm -rf "$TMPD"' EXIT
  case "${integ}:${action}" in
    jira:implement-next)
      reason="$(ar_validate "$slug" "$idx")" || die "$key rules are invalid: $reason"
      # shellcheck source=lib-secret.sh
      . "${PLUGIN_ROOT}/scripts/lib-secret.sh"
      # shellcheck source=lib-jira-api.sh
      . "${PLUGIN_ROOT}/scripts/lib-jira-api.sh"
      ar_jira_init || die "$AR_ERR"
      _arcl "projects.${slug}.investigation.jira_types" > "$TMPD/jira_types"
      export AR_JIRA_TYPES_FILE="$TMPD/jira_types"
      out="$(AR_TRACE=1 AR_EVAL_ALL=1 ar_select "$slug" "$idx" 2>&1 >"$TMPD/pick")"; rc=$? ;;
    github-issues:implement-next|github-issues:address-feedback)
      reason="$(gr_validate "$slug" "$idx")" || die "$key rules are invalid: $reason"
      gr_init || die "$GR_ERR"
      out="$(AR_TRACE=1 AR_EVAL_ALL=1 gr_select "$slug" "$idx" 2>&1 >"$TMPD/pick")"; rc=$? ;;
    *) die "preview applies to implement-next, address-feedback and pr-rebase jobs only" ;;
  esac
  printf '%s\n' "$out"
  case "$rc" in
    0) printf 'would pick: %s (rule %s)\n' "$(cut -f2 "$TMPD/pick")" "$(cut -f1 "$TMPD/pick")" ;;
    1) echo "would pick: nothing eligible" ;;
    *) die "$(cat "$TMPD/pick")" ;;
  esac
}

case "${1:-}" in
  list) cmd_list ;;
  stuck) exec bash "${PLUGIN_ROOT}/scripts/jobs-stuck.sh" "${2:-}" ;;
  workflows)
    command -v python3 >/dev/null || die "workflows requires Python 3.9+ with sqlite3"
    if [ -n "${EA_WORKFLOW_BUDGET:-}" ]; then
      python3 "$PLUGIN_ROOT/scripts/workflow_spend.py" "$EA_AGENT_DIR/state" status "$(jobs_now)" || exit 1
    fi
    exec python3 -B "$PLUGIN_ROOT/scripts/workflow_status.py" "$EA_AGENT_DIR/state" "$(jobs_now)"
    ;;
  preview)
    [ -n "${2:-}" ] || die "usage: jobs-ctl.sh preview <project>.<id>"
    cmd_preview "$2"
    ;;
  run)
    [ -n "${2:-}" ] || die "usage: jobs-ctl.sh run <project>.<id>"
    known_key "$2" || die "no such job: $2"
    idx="$(jobs_enumerate | awk -F'|' -v k="$2" '($1 "." $3) == k { print $2; exit }')"
    job_pause_expire "$2" "$(job_auto_resume_hours "${2%.*}" "$idx")" "$(jobs_now)" || true
    job_is_paused "$2" && die "$2 is paused; resume it first"
    before="$(job_receipt_field "$2" run_id)"
    bash "${PLUGIN_ROOT}/scripts/jobs-tick.sh" --only "$2" --force --foreground
    if [ -f "$(job_path "$2" invalid)" ]; then die "$2 is invalid: $(cat "$(job_path "$2" invalid)")"; fi
    [ "$(job_receipt_field "$2" run_id)" != "$before" ] || die "$2 did not run (another run in progress?)"
    cat "$(job_path "$2" receipt)"
    ;;
  pause)
    [ -n "${2:-}" ] || die "usage: jobs-ctl.sh pause <project>.<id>"
    known_key "$2" || die "no such job: $2"
    mkdir -p "$JOBS_STATE_DIR"
    echo "manual $(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$(job_path "$2" paused)"
    echo "paused $2"
    ;;
  resume)
    [ -n "${2:-}" ] || die "usage: jobs-ctl.sh resume <project>.<id>"
    known_key "$2" || die "no such job: $2"
    rm -f "$(job_path "$2" paused)" "$(job_path "$2" failures)"
    echo "resumed $2"
    ;;
  requeue)
    [ -n "${3:-}" ] || die "usage: jobs-ctl.sh requeue <project>.<id> <pr url | request ts>"
    known_key "$2" || die "no such job: $2"
    [ "$(jobs_enumerate | awk -F'|' -v k="$2" '($1 "." $3) == k { print $5; exit }')" = cr-qa ] || die "$2 is not a cr-qa job"
    ledger="$(job_path "$2" requests.tsv)"
    # Every row for the PR (named directly, or through one of its requests) becomes a retry due
    # now with fresh attempts; its other verdicts go too, or the request would be a duplicate.
    url="$(awk -F'\t' -v a="$3" '$1 == a { print $2; exit }' "$ledger" 2>/dev/null)"; url="${url:-$3}"
    n="$(awk -F'\t' -v u="$(printf '%s' "$url" | tr '[:upper:]' '[:lower:]')" 'tolower($2) == u' "$ledger" 2>/dev/null | grep -c .)"
    [ "$n" -gt 0 ] || die "no request for '$3' in $2's ledger"
    tmp="$ledger.tmp.$$"
    awk -F'\t' -v u="$(printf '%s' "$url" | tr '[:upper:]' '[:lower:]')" 'BEGIN { OFS = "\t" }
      tolower($2) == u { print $1, $2, $3, "retry", 0, "", 0; next } { print }' "$ledger" > "$tmp" && mv "$tmp" "$ledger"
    echo "requeued ${n} request(s) for ${url} in $2"
    ;;
  rerun-pipeline)
    [ -n "${2:-}" ] || die "usage: jobs-ctl.sh rerun-pipeline <item | ticket key> [--trust-head <sha>]"
    trust=""
    if [ "${3:-}" = --trust-head ]; then
      [[ "${4:-}" =~ ^[0-9a-f]{40}$ ]] || die "--trust-head needs a full commit SHA"
      trust="$4"
    elif [ -n "${3:-}" ]; then die "unknown argument '$3'"; fi
    ledger="${EA_AGENT_DIR}/state/autopilot-items.tsv"
    [ -f "$ledger" ] || die "no autopilot items yet"
    if [[ "$2" =~ ^[A-Za-z0-9._-]+\.md$ ]]; then
      item="$(awk -F'\t' -v i="$2" '$1 == i { print $1; exit }' "$ledger")"
    else
      item="$(awk -F'\t' -v k="$(printf '%s' "$2" | tr '[:upper:]' '[:lower:]')" 'tolower($4) == k { print $1 }' "$ledger" | sort | tail -1)"
    fi
    [ -n "$item" ] || die "no autopilot item for '$2'"
    [ -f "${EA_AGENT_DIR}/queue/completed/${item}" ] || die "${item} is not in completed/; its implementation has not finished"
    # shellcheck source=lib-confined-run.sh
    . "${PLUGIN_ROOT}/scripts/lib-confined-run.sh"
    jobs_cfg_load   # here, not inside a $(...), or each lookup reloads it
    d="${PR_PIPELINE_DIR}/${item%.md}"
    job="$(autopilot_pipeline_job "$item")" || die "${item} has no pipeline job"
    IFS='|' read -r slug idx _ <<< "$(jobs_enumerate | awk -F'|' -v k="$job" '($1 "." $3) == k { print; exit }')"
    [ -n "${slug:-}" ] || die "job ${job} is no longer configured"
    [ -n "$(_ar_children "projects.${slug}.job.${idx}.after_pr")" ] || die "job ${job} has no after_pr pipeline"
    path="$(yaml_project_scalar "$slug" path)"
    repo="$(git -C "$path" config --get remote.origin.url 2>/dev/null | sed -E 's#^(git@[^:]+:|https?://[^/]+/|ssh://[^/]+/)##; s#\.git$##' | tr '[:upper:]' '[:lower:]')"
    br="$(head -1 "$d/branch" 2>/dev/null)"
    [[ "$br" =~ ^[A-Za-z0-9._/-]+$ ]] || die "no ticket branch recorded for ${item}"
    tip="$(git -C "$path" ls-remote origin "refs/heads/${br}" 2>/dev/null | cut -f1)"
    [[ "$tip" =~ ^[0-9a-f]{40}$ ]] || die "cannot read ${br} on the remote"
    # The run executes branch code (fix-run builds, browser.serve): the same pusher check as the
    # automatic resume, unless the person names the tip they reviewed.
    if [ -n "$trust" ]; then
      [ "$trust" = "$tip" ] || die "${br} is at ${tip}, not ${trust}"
    else
      # Not stopped_head: it is the tip when the run stopped, which may already hold another's push.
      from="$(head -1 "$d/trusted_from" 2>/dev/null)"
      [[ "$from" =~ ^[0-9a-f]{40}$ ]] || die "no trusted head recorded for ${item}; review the pushes to ${br}, then rerun with --trust-head ${tip}"
      verdict="$(resume_push_verdict "$repo" "$br" "$from" "$tip")"
      case "$verdict" in
        ok) ;;
        untrusted\ *) die "${br} was pushed by $(printf '%s' "${verdict#untrusted }" | sed 's/[^][A-Za-z0-9_.-]//g' | cut -c1-60); review it, then rerun with --trust-head ${tip}" ;;
        *) die "cannot tell who pushed ${br} yet; try again shortly, or review it and rerun with --trust-head ${tip}" ;;
      esac
    fi
    LOG_FILE="${EA_AGENT_DIR}/state/jobs.log"
    declare -F log >/dev/null || log() { printf '%s jobs-ctl: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >> "$LOG_FILE"; }
    # The same launch as the automatic resume: it primes GitHub recovery state for the pinned head.
    pr_pipeline_launch "$item" "$tip" || die "could not start the pipeline for ${item}"
    echo "started the PR pipeline for ${item} on ${tip:0:7}; progress in ${LOG_FILE}, outcome in ${d}/result"
    ;;
  ""|-h|--help) sed -n '2,29p' "$0" | sed 's/^# \{0,1\}//' ;;
  *) die "unknown command '$1'" ;;
esac
