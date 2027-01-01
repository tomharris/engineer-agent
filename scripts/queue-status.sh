#!/bin/bash
# queue-status.sh — the data behind `/engineer-agent status`, computed rather than read out.
#
# WHY: counting four directories, diffing every ISO timestamp against now to render "2h ago",
# reading job receipts and formatting tables is `ls | wc -l`, arithmetic and string formatting. A
# model doing it by hand costs a turn per invocation and can be wrong in ways nothing checks (a
# mis-added column, a relative time computed against the wrong clock, a receipt summarized more
# optimistically than it reads).
#
# Usage: queue-status.sh [--json]
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "${SCRIPT_DIR}/lib-paths.sh"
. "${SCRIPT_DIR}/lib-yaml.sh"
. "${SCRIPT_DIR}/lib-time.sh"
. "${SCRIPT_DIR}/lib-queue.sh"

JSON=0
[ "${1:-}" = "--json" ] && JSON=1

QUEUE="${EA_AGENT_DIR}/queue"

count_dir() { [ -d "$QUEUE/$1" ] && queue_items "$1" | wc -l | tr -d ' ' || echo 0; }
INCOMING="$(count_dir incoming)"; DRAFTS="$(count_dir drafts)"
COMPLETED="$(count_dir completed)"; REJECTED="$(count_dir rejected)"

# Items needing attention: everything in drafts/, plus _unrouted items parked in incoming/ (which
# review-queue also surfaces, because a human is the last tier of the routing ladder).
UNROUTED=0
while IFS= read -r f; do
  [ -n "$f" ] || continue
  [ "$(fm "$f" project)" = "_unrouted" ] && UNROUTED=$((UNROUTED+1))
done < <(queue_items incoming)

# STRANDED is not in commands/status.md today because it could not happen before: items reached
# incoming/ and drafts/ in the same model turn. With a scripted collector a drafting phase can die
# between the two, and such an item is invisible to BOTH approval paths — so surface it here rather
# than let it sit silently.
STRANDED="$(poll_resume_candidates | wc -l | tr -d ' ')"

# The other stranding shape: a FINISHED draft parked in incoming/. Counted separately because the
# remedy differs (a move, not a re-draft) and because reporting them as one number hid a real
# outage — this count was the missing half, so `status` read `stranded: 0` for eight weeks while
# five verified audit findings sat unapprovable. Queue hygiene heals these, so a non-zero here means
# the heal declined (a name collision with drafts/) or hygiene has not run since they appeared.
STRANDED_DRAFTED="$(poll_stranded_drafted | wc -l | tr -d ' ')"

# Duplicates that queue-dedup-check could not auto-heal. This is reported HERE, on demand, because
# queue hygiene deliberately pushes about a given duplicate only once (queue-hygiene.sh) — a warning
# re-sent every run trains you to ignore the topic your Approve/Reject buttons arrive on.
# Pushed once, visible always: that trade only works if `status` actually shows it.
DUPES="$("${SCRIPT_DIR}/queue-dedup-check.sh" --keys 2>/dev/null | grep -c . || true)"
DUPES="${DUPES:-0}"

# --- Scheduled jobs: discovery coverage and health ----------------------------------------------
. "${SCRIPT_DIR}/lib-jobs.sh"
. "${SCRIPT_DIR}/lib-job-report.sh"
if [ "$JSON" -eq 1 ]; then jobs_report summary; else jobs_report table; fi
UNCOVERED=0
DISCOVERY=""
nl=$'\n'

# Per configured project source: the newest last_checked across its watch jobs' state files and
# ok/partial receipts. A source with no valid, unpaused watch job is UNCOVERED: nothing discovers it.
state_last_checked() {  # state_last_checked <key> <slug> <src>
  local f; f="$(job_path "$1" state.yaml)"
  [ -f "$f" ] || return 0
  YAML_SEP='|' yaml_dump "$f" | sed -n "s/^projects|$2|$3|last_checked=//p" | head -1 | sed 's/^"//; s/"$//'
}
while IFS= read -r slug; do
  [ -n "$slug" ] || continue
  for src in github github_issues jira slack slite; do
    case "$(_jcfg "projects.${slug}.source.${src}")" in
      configured) ;;
      *) continue ;;
    esac
    integ="$src"; [ "$src" = github_issues ] && integ=github-issues
    best=""; best_key=""; covered=0; notes=""
    while IFS='|' read -r rslug rinteg key state rstat; do
      [ "$rslug" = "$slug" ] && [ "$rinteg" = "$integ" ] || continue
      case "$state" in
        invalid) notes="${notes}, ${key} invalid" ;;
        paused)  notes="${notes}, ${key} paused" ;;
        *) covered=1 ;;
      esac
      # Not `$(case … in ok|partial) …)`: bash 3.2 misparses a case pattern inside $().
      rts=""
      case "$rstat" in
        ok|partial) rts="$(job_receipt_field "$key" finished_at)" ;;
      esac
      for ts in "$(state_last_checked "$key" "$slug" "$src")" "$rts"; do
        [ -n "$ts" ] || continue
        if [ -z "$best" ] || [[ "$ts" > "$best" ]]; then best="$ts"; best_key="$key"; fi
      done
    done <<< "$JOB_DISCOVERY_ROWS"
    label="$(printf '%s / %s' "$slug" "$integ")"
    if [ "$covered" -eq 0 ]; then
      UNCOVERED=$((UNCOVERED+1))
      DISCOVERY="${DISCOVERY}$(printf '  %-30s UNCOVERED: no watch job%s' "$label" "${notes:+ runnable (${notes#, })}")${nl}"
    elif [ -n "$best" ]; then
      DISCOVERY="${DISCOVERY}$(printf '  %-30s %-10s via %s' "$label" "$(relative_age "$best")" "$best_key")${nl}"
    else
      DISCOVERY="${DISCOVERY}$(printf '  %-30s %-10s' "$label" "never")${nl}"
    fi
  done
done < <(printf '%s\n' "${EA_JOBS_CFG:-}" | awk 'index($0,"project[]=")==1 {print substr($0,11)}')

if [ "$JSON" -eq 1 ]; then
  printf '{"incoming":%d,"drafts":%d,"completed":%d,"rejected":%d,"unrouted":%d,"stranded":%d,"stranded_drafted":%d,"duplicates":%d,' \
    "$INCOMING" "$DRAFTS" "$COMPLETED" "$REJECTED" "$UNROUTED" "$STRANDED" "$STRANDED_DRAFTED" "$DUPES"
  printf '"jobs":{"ok":%d,"partial":%d,"error":%d,"paused":%d,"invalid":%d,"never":%d},"uncovered":%d}\n' \
    "$J_OK" "$J_PARTIAL" "$J_ERROR" "$J_PAUSED" "$J_INVALID" "$J_NEVER" "$UNCOVERED"
  exit 0
fi

echo "Queue"
echo "| Directory | Items |"
echo "|---|---|"
printf '| incoming | %s |\n| drafts | %s |\n| completed | %s |\n| rejected | %s |\n' \
  "$INCOMING" "$DRAFTS" "$COMPLETED" "$REJECTED"
echo
printf 'Awaiting review: %s draft(s)' "$DRAFTS"
[ "$UNROUTED" -gt 0 ] && printf ' + %s unrouted item(s) needing a project' "$UNROUTED"
printf '\n'
if [ "$STRANDED" -gt 0 ]; then
  printf 'WARNING: %s item(s) sit in incoming/ with no draft. They are invisible to every approval\n' "$STRANDED"
  printf '         path until drafted; the owning watch job re-emits them on its next run.\n'
fi
if [ "$STRANDED_DRAFTED" -gt 0 ]; then
  printf 'WARNING: %s item(s) sit in incoming/ with a FINISHED draft. That work is done and\n' "$STRANDED_DRAFTED"
  printf '         invisible — no approval path can see it. Run scripts/queue-heal-stranded.sh --heal\n'
  printf '         to move them to drafts/ (queue hygiene also does this automatically).\n'
fi
if [ "$DUPES" -gt 0 ]; then
  printf 'WARNING: %s duplicate (type, source_id) group(s) need a decision. Auto-healing declined\n' "$DUPES"
  printf '         them (a completed copy, or two human-owned drafts), and queue hygiene pushes about\n'
  printf '         each one only once. Run scripts/queue-dedup-check.sh for the detail.\n'
fi
echo

if [ -n "$JOB_ROWS" ] || [ -n "$DISCOVERY" ]; then
  echo "Discovery (per project / per source, from scheduled watch jobs)"
  if [ -n "$DISCOVERY" ]; then printf '%s' "$DISCOVERY"; else echo "  No configured sources."; fi
  echo
  printf 'Job health: %d ok, %d partial, %d error, %d paused, %d invalid, %d never run\n' \
    "$J_OK" "$J_PARTIAL" "$J_ERROR" "$J_PAUSED" "$J_INVALID" "$J_NEVER"
  [ -n "$JOB_PROBLEMS" ] && printf '%s' "$JOB_PROBLEMS" | sed 's/^/  /'
  echo
fi

if [ -z "$JOB_ROWS" ]; then
  echo "No scheduled jobs — nothing discovers new work. Add watch jobs: scripts/migrate-poll-to-jobs.sh"
  echo
else
  echo "Scheduled jobs"
  printf '%s\n' "$JOB_TABLE" | sed 's/^/  /'
fi

# --- versions: the scheduler runs whatever checkout its LaunchAgent names, which drifts from the
# plugin a session loads (a false "invalid job" alarm and runs without a merged fix came from that).
plugin_version() {
  local v=""
  [ -f "$1/.claude-plugin/marketplace.json" ] \
    && v="$(jq -r '[.plugins[]? | select(.name == "engineer-agent") | .version][0] // empty' "$1/.claude-plugin/marketplace.json" 2>/dev/null)"
  printf '%s' "${v:-unknown}"
}
scheduler_root() {
  local bin
  if [ -n "${EA_SCHEDULER_ROOT:-}" ]; then printf '%s' "$EA_SCHEDULER_ROOT"; return 0; fi
  command -v plutil >/dev/null 2>&1 || return 1
  bin="$(plutil -extract ProgramArguments.0 raw -o - "$HOME/Library/LaunchAgents/engineer-agent-jobs.plist" 2>/dev/null)" || return 1
  [ -n "$bin" ] && (cd "$(dirname "$bin")/.." 2>/dev/null && pwd)
}
if SROOT="$(scheduler_root)" && [ -d "$SROOT" ]; then
  HERE="$(cd "${SCRIPT_DIR}/.." && pwd)"
  echo
  echo "Versions"
  printf '  this session: %s (%s)\n' "$(plugin_version "$HERE")" "$HERE"
  sinfo=""
  if git -C "$SROOT" rev-parse --git-dir >/dev/null 2>&1; then
    sbranch="$(git -C "$SROOT" symbolic-ref --quiet --short HEAD 2>/dev/null || echo detached)"
    sinfo=", ${sbranch} @ $(git -C "$SROOT" rev-parse --short HEAD 2>/dev/null)"
    behind="$(git -C "$SROOT" rev-list --count HEAD..origin/main 2>/dev/null || echo 0)"
  fi
  printf '  scheduler:    %s (%s%s)\n' "$(plugin_version "$SROOT")" "$SROOT" "$sinfo"
  [ "$SROOT" = "$HERE" ] || [ "$(plugin_version "$SROOT")" = "$(plugin_version "$HERE")" ] \
    || echo "WARNING: scheduled jobs run a different plugin version than this session."
  [ -z "$sinfo" ] || [ "$sbranch" = main ] \
    || echo "WARNING: the scheduler's checkout is on ${sbranch}, not main."
  [ "${behind:-0}" = 0 ] \
    || echo "WARNING: the scheduler's checkout is ${behind} commit(s) behind origin/main (as of its last fetch); pull it."
fi
