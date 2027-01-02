#!/bin/bash
# jobs-stuck.sh [<ticket key | number>] — which autopilot tickets need a person, why, and what to do
# (backs `jobs-ctl.sh stuck`). Reads local state only: no network, no writes.
#
# Without an argument: every stuck ticket (by its newest autopilot item, so a later run hides an
# earlier stop), then every paused or invalid job. With one: that ticket's state, stuck or not.
#
# Stop reasons, and blocked.json's text above all, can hold words a model wrote: print them through
# _clean, and readers treat them as data.
set -uo pipefail

PLUGIN_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=lib-paths.sh
. "${PLUGIN_ROOT}/scripts/lib-paths.sh"
# shellcheck source=lib-jobs.sh
. "${PLUGIN_ROOT}/scripts/lib-jobs.sh"

STATE="${EA_AGENT_DIR}/state"
QUEUE="${EA_AGENT_DIR}/queue"
LEDGER="${STATE}/autopilot-items.tsv"
WANT="$(printf '%s' "${1:-}" | tr '[:upper:]' '[:lower:]')"
FOUND=0 OLD=""

_clean() { LC_ALL=C tr -c '[:print:]' ' ' | sed 's/  */ /g; s/ $//' | cut -c1-400; }

# _alive <file> — the PID that starts <file> is a live process.
_alive() {
  local pid; pid="$(head -1 "$1" 2>/dev/null | grep -oE '^[0-9]+')"
  [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null
}

# _wanted <key> — the key matches the argument (ENG-1, acme/web#12, #12 or 12), or there is none.
_wanted() {
  local key; key="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
  [ -n "$WANT" ] || return 0
  [ "$key" = "$WANT" ] || [ "${key##*#}" = "${WANT#\#}" ]
}

# say <key> <job> <what> <reason> <next>
say() {
  FOUND=$((FOUND+1))
  printf '%s  [%s]  %s\n' "$1" "$2" "$3"
  [ -z "$4" ] || printf '    why:  %s\n' "$4"
  [ -z "$5" ] || printf '    next: %s\n' "$5"
}

pr_url() {
  local repo n
  [ -s "$1/verified-pr" ] || return 0
  IFS="	" read -r repo n _ < "$1/verified-pr"
  [[ "$repo" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ && "$n" =~ ^[0-9]+$ ]] && printf 'PR #%s in %s' "$n" "$repo"
}

# report_item <item> <job> <key> — print the item when it is stuck, or whatever its state when asked
# for by key.
report_item() {
  local item="$1" job="$2" key="$3" d="${STATE}/pr-pipeline/${1%.md}" verdict="" why="" at pr br rerun block
  rerun="/engineer-agent jobs rerun-pipeline ${key}"
  if _alive "${STATE}/implement-inflight/${item}"; then
    [ -z "$WANT" ] || say "$key" "$job" "implementing now" "" ""
    return
  fi
  if _alive "$d/lock/pid"; then
    [ -z "$WANT" ] || say "$key" "$job" "PR pipeline running now" "" ""
    return
  fi
  block="$(grep -lF "\"${item}\"" "${STATE}"/blocked/*.json 2>/dev/null | head -1)"
  if [ -n "$block" ]; then
    say "$key" "$job" "blocked before any work: $(jq -r '.reason // "unknown"' "$block" 2>/dev/null | _clean)" \
      "the run asked for: $(jq -r '.input // "nothing recorded"' "$block" 2>/dev/null | _clean)" \
      "answer on the ticket; the job picks it up again once the ticket changes"
    return
  fi
  if [ -e "$d/needs-reconciliation" ]; then
    say "$key" "$job" "the run ended but its PR could not be verified" \
      "work is kept in $(head -1 "$d/needs-reconciliation" | _clean)" \
      "compare that worktree with GitHub, then follow 'needs-reconciliation' in the plugin's README"
    return
  fi
  [ ! -s "$d/result" ] || IFS="	" read -r verdict why < "$d/result"
  why="$(printf '%s' "$why" | _clean)"
  pr="$(pr_url "$d")"
  at="$(awk -F'\t' '$2 == "result" { t = $1 } END { print t }' "$d/decisions.tsv" 2>/dev/null)"
  br="$(head -1 "$d/branch" 2>/dev/null | _clean)"
  case "$verdict" in
    stopped|refused)
      if [ -e "$d/branch_gone" ] && [ ! -s "$d/stopped_head" ]; then
        [ -z "$WANT" ] || say "$key" "$job" "closed: its branch was deleted after the pipeline stopped" "$why" ""
      elif [ -s "$d/held_by" ]; then
        say "$key" "$job" "PR pipeline ${verdict}${at:+ ${at}}${pr:+, ${pr}}" "$why" \
          "free the branch at $(head -1 "$d/held_by" | _clean); the pipeline then resumes by itself"
      elif [ -s "$d/stopped_head" ]; then
        say "$key" "$job" "PR pipeline ${verdict}${at:+ ${at}}${pr:+, ${pr}}" "$why" \
          "push a fix to ${br} (the pipeline resumes by itself while the job is unpaused), or after fixing the cause elsewhere: ${rerun}"
      elif [ -n "$WANT" ] || [ -s "$d/unwatched" ]; then
        say "$key" "$job" "PR pipeline ${verdict}${at:+ ${at}}${pr:+, ${pr}}" "$why" \
          "not watched for new commits$([ ! -s "$d/unwatched" ] || printf ' (%s)' "$(head -1 "$d/unwatched" | _clean)"); after fixing the cause: ${rerun}"
      else
        # Written before the branch_gone and unwatched markers: most are merged tickets.
        OLD="${OLD:+${OLD}, }${key}"
      fi ;;
    "")
      if [ -e "${QUEUE}/drafts/${item}" ]; then
        say "$key" "$job" "draft waiting in the review queue" "" "/engineer-agent review-queue"
      elif [ -n "$WANT" ]; then
        say "$key" "$job" "no pipeline result for its newest run (${item})" "" "see ${STATE}/jobs.log"
      fi ;;
    *) [ -z "$WANT" ] || say "$key" "$job" "${verdict}${at:+ ${at}}${pr:+, ${pr}}" "$why" "" ;;
  esac
}

if [ -f "$LEDGER" ]; then
  # The newest item per ticket: item names start with their timestamp.
  while IFS="	" read -r item job key; do
    [[ "$item" =~ ^[A-Za-z0-9._-]+\.md$ ]] && _wanted "$key" || continue
    report_item "$item" "$job" "$key"
  done < <(sort "$LEDGER" | awk -F'\t' '{ k = tolower($4); row[k] = $1 "\t" $2 "\t" $4 } END { for (k in row) print row[k] }' | sort)
fi

if [ -n "$WANT" ]; then
  [ "$FOUND" -gt 0 ] || echo "No autopilot run for '$(printf '%s' "$1" | _clean)'. To see why a job passes it over: /engineer-agent jobs preview <project>.<id>"
  exit 0
fi

while IFS='|' read -r slug _ id _; do
  [ -n "$id" ] || continue
  key="${slug}.${id}"
  if [ -f "$(job_path "$key" invalid)" ]; then
    say "$key" job "invalid config, not running" "$(_clean < "$(job_path "$key" invalid)")" "fix engineer.yaml"
  elif [ -f "$(job_path "$key" paused)" ]; then
    say "$key" job "paused ($(_clean < "$(job_path "$key" paused)"))" "" "/engineer-agent jobs resume ${key}"
  fi
done < <(jobs_enumerate)

[ "$FOUND" -gt 0 ] || echo "Nothing is stuck."
[ -z "$OLD" ] || echo "Stopped earlier and no longer watched, usually because the branch was merged: ${OLD}"
