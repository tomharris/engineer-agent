#!/bin/bash
# uat-audit-scope.sh — decide which expanded tickets `/engineer-agent uat-plan --audit` audits.
#
# Excludes cancelled / won't-do tickets and non-build (spike, decision, planning) tickets, each with
# the evidence, so the report can list what was left out. "Non-build" is the ticket-kind ladder
# (lib-ticket-kind.sh) over the effective investigation lists, so an audit and the pollers agree on
# what a spike is. Ticket text is only ever compared against fixed or config-derived values.
#
# Usage: uat-audit-scope.sh [--project <slug>] < rows
#   row (TSV): key  tracker(jira|github)  issue_type  status  resolution  title  labels(comma-sep)
#   out (TSV): key  include|exclude  reason
# Exit 1 on a malformed row (nothing after it is printed).
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib-ticket-kind.sh
. "${SCRIPT_DIR}/lib-ticket-kind.sh"

SLUG=""
[ "${1:-}" = "--project" ] && SLUG="${2:-}"

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
for k in jira_types github_labels title_keywords; do
  bash "${SCRIPT_DIR}/ea-config.sh" kind-list "$k" "$SLUG" > "$TMP/$k" || exit 1
done

# Whole-value match after lowercasing and folding the curly apostrophe, so `Cancellation Review`
# is not cancelled.
_cancelled() {
  local v
  v="$(printf '%s' "$1" | sed "s/’/'/g" | tr '[:upper:]' '[:lower:]' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
  case "$v" in
    cancelled|canceled|"won't do"|"wont do"|"won't fix"|"wont fix"|duplicate|rejected|obsolete|\
    abandoned|"not planned"|not_planned|invalid) return 0 ;;
  esac
  return 1
}

TAB="$(printf '\t')"
# _field <n> <line> — nth tab field. `read` with IFS=tab collapses empty fields (tab is IFS
# whitespace), which shifts every column after an empty issue type or rationale.
_field() { printf '%s' "$2" | awk -F'\t' -v n="$1" '{print $n}'; }

while IFS= read -r line || [ -n "$line" ]; do
  [ -z "$(printf '%s' "$line" | tr -d "$TAB")" ] && continue
  key="$(_field 1 "$line")"; tracker="$(_field 2 "$line")"; itype="$(_field 3 "$line")"
  status="$(_field 4 "$line")"; resolution="$(_field 5 "$line")"; title="$(_field 6 "$line")"
  labels="$(_field 7 "$line")"
  [ -n "$key" ] || { echo "uat-audit-scope: row without a key" >&2; exit 1; }
  case "$tracker" in jira|github) ;; *) echo "uat-audit-scope: $key: unknown tracker '$tracker'" >&2; exit 1 ;; esac

  if _cancelled "$status"; then printf '%s\texclude\tcancelled: status %s\n' "$key" "$status"; continue; fi
  if _cancelled "$resolution"; then printf '%s\texclude\tcancelled: resolution %s\n' "$key" "$resolution"; continue; fi

  printf '%s' "$labels" | tr ',' '\n' > "$TMP/labels"
  verdict="$(ticket_kind_classify --tracker "$tracker" --jira-issue-type "$itype" --title "$title" \
    --labels-file "$TMP/labels" --jira-types-file "$TMP/jira_types" \
    --github-labels-file "$TMP/github_labels" --title-keywords-file "$TMP/title_keywords")"
  kind="$(_field 1 "$verdict")"; rationale="$(_field 3 "$verdict")"
  needs="$(_field 4 "$verdict")"; word="$(_field 5 "$verdict")"
  if [ "$kind" = "ticket-investigation" ]; then
    printf '%s\texclude\tnon-build: %s\n' "$key" "$rationale"
  elif [ "$needs" = "1" ]; then
    printf "%s\tinclude\tbuild (title leads with '%s'; confirm it ships code)\n" "$key" "$word"
  else
    printf '%s\tinclude\tbuild\n' "$key"
  fi
done
