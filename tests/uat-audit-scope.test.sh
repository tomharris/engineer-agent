#!/bin/bash
# Tests for scripts/uat-audit-scope.sh — which expanded tickets a `uat-plan --audit` run audits.
#
# An audit that silently drops a build ticket under-reports gaps; one that keeps a cancelled or
# spike ticket reports gaps nobody should fix. Every exclusion must carry its reason.
#
# Run: bash tests/uat-audit-scope.test.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
SCOPE="${REPO_ROOT}/scripts/uat-audit-scope.sh"
EA="${REPO_ROOT}/scripts/ea-config.sh"

PASS=0; FAIL=0
ok()  { echo "  ok: $1"; PASS=$((PASS+1)); }
bad() { echo "  FAIL: $1"; FAIL=$((FAIL+1)); }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — want [$2] got [$3]"; fi; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
export EA_AGENT_DIR="$TMP/agent"
mkdir -p "$EA_AGENT_DIR/state"

cat > "$EA_AGENT_DIR/engineer.yaml" <<'YAML'
agent:
  investigation:
    jira_types: ["Spike", "Decision"]
projects:
  api:
    path: /tmp/api
    investigation:
      jira_types: ["Spike"]
      github_labels: ["discovery"]
YAML

# row <key> <tracker> <type> <status> <resolution> <title> <labels>
row() { printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$@"; }
# scope [args] <<rows — print "key|verdict|reason" per line
scope() { bash "$SCOPE" "$@" | awk -F'\t' '{print $1"|"$2"|"$3}'; }

echo "== build tickets are included =="
eq "open story" "EP-1|include|build" \
  "$(row EP-1 jira Story 'In Progress' '' 'Add export button' '' | scope)"
eq "done story" "EP-2|include|build" \
  "$(row EP-2 jira Story Done Done 'Add CSV export' '' | scope)"
eq "story titled with a kind word is still build (Jira type is terminal)" "EP-3|include|build" \
  "$(row EP-3 jira Story 'To Do' '' 'Spike: cache invalidation' '' | scope)"

echo "== cancelled / won't-do tickets are excluded with the evidence =="
eq "status Cancelled" "EP-4|exclude|cancelled: status Cancelled" \
  "$(row EP-4 jira Story Cancelled '' 'Add PDF export' '' | scope)"
eq "status Canceled (US spelling)" "EP-5|exclude|cancelled: status Canceled" \
  "$(row EP-5 jira Story Canceled '' 'x' '' | scope)"
eq "resolution Won't Do under a Done status" "EP-6|exclude|cancelled: resolution Won't Do" \
  "$(row EP-6 jira Story Done "Won't Do" 'x' '' | scope)"
eq "curly apostrophe in Won’t Do" "EP-7|exclude|cancelled: resolution Won’t Do" \
  "$(row EP-7 jira Story Done 'Won’t Do' 'x' '' | scope)"
eq "resolution Duplicate" "EP-8|exclude|cancelled: resolution Duplicate" \
  "$(row EP-8 jira Story Done Duplicate 'x' '' | scope)"
eq "GitHub not_planned" "o/r#9|exclude|cancelled: resolution not_planned" \
  "$(row 'o/r#9' github '' closed not_planned 'x' '' | scope)"
eq "status containing 'cancel' only as a substring is not cancelled" "EP-10|include|build" \
  "$(row EP-10 jira Story 'Cancellation Review' '' 'x' '' | scope)"
eq "GitHub completed close is build" "o/r#11|include|build" \
  "$(row 'o/r#11' github '' closed completed 'Add export' '' | scope)"

echo "== planning / spike tickets are excluded via the ticket-kind ladder =="
eq "Jira Spike (agent default list)" "EP-12|exclude|non-build: Jira issue type Spike" \
  "$(row EP-12 jira Spike 'To Do' '' 'Pick a queue backend' '' | scope)"
eq "Jira Decision (agent list)" "EP-13|exclude|non-build: Jira issue type Decision" \
  "$(row EP-13 jira Decision Done Done 'Choose auth' '' | scope)"
eq "project list replaces the agent list: Decision is build in api" "EP-13|include|build" \
  "$(row EP-13 jira Decision Done Done 'Choose auth' '' | scope --project api)"
eq "GitHub label (shipped default list)" "o/r#14|exclude|non-build: label type: spike" \
  "$(row 'o/r#14' github '' open '' 'Look at caching' 'bug,type: spike' | scope)"
eq "GitHub title prefix" "o/r#15|exclude|non-build: title prefix 'rfc' (Form A)" \
  "$(row 'o/r#15' github '' open '' 'RFC | new auth flow' '' | scope)"
eq "project label list replaces the default: spike label is build in api" "o/r#16|include|build" \
  "$(row 'o/r#16' github '' open '' 'Look at caching' 'spike' | scope --project api)"
eq "leading verb is only a candidate: kept, flagged for confirmation" \
  "o/r#17|include|build (title leads with 'Investigate'; confirm it ships code)" \
  "$(row 'o/r#17' github '' open '' 'Investigate checkout 500s' '' | scope)"

echo "== cancellation wins over kind; input hygiene =="
eq "cancelled spike reports cancelled" "EP-18|exclude|cancelled: status Won't Do" \
  "$(row EP-18 jira Spike "Won't Do" '' 'x' '' | scope)"
out="$( { row EP-19 jira Story Done '' 'a' ''; printf '\n'; row EP-20 jira Spike Done '' 'b' ''; } | scope)"
eq "blank lines skipped, order kept" "EP-19|include|build
EP-20|exclude|non-build: Jira issue type Spike" "$out"
eq "row without a key is rejected" "1" \
  "$(printf '\tjira\tStory\tDone\t\tx\t\n' | bash "$SCOPE" >/dev/null 2>&1; echo $?)"
eq "unknown tracker is rejected" "1" \
  "$(row EP-21 gitlab Story Done '' x '' | bash "$SCOPE" >/dev/null 2>&1; echo $?)"

echo "== ea-config kind-list =="
eq "agent-level list without a project" "Spike
Decision" "$(bash "$EA" kind-list jira_types)"
eq "project list replaces agent list" "Spike" "$(bash "$EA" kind-list jira_types api)"
eq "shipped default when nothing set" "spike decision adr rfc investigate research evaluate compare assess determine" \
  "$(bash "$EA" kind-list title_keywords | tr '\n' ' ' | sed 's/ $//')"
eq "unknown key is a usage error" "2" "$(bash "$EA" kind-list nope >/dev/null 2>&1; echo $?)"

echo
echo "uat-audit-scope: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
