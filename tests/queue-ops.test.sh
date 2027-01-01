#!/bin/bash
# Tests for scripts/queue-status.sh and scripts/queue-list.sh.
#
# Both replace work commands/status.md and commands/review-queue.md currently ask a model to do by
# hand. Two behaviours are worth pinning because the specs have to WARN about them in prose:
#
#   - EXACT type matching. review-queue.md says "Match filters against the frontmatter type
#     exactly, never as a prefix", because `--type ticket` must not sweep up ticket-plan,
#     ticket-refinement or ticket-investigation.
#   - Discovery coverage: a configured source with no runnable watch job is UNCOVERED, and with no
#     jobs at all status says nothing discovers new work.
#
# Run: bash tests/queue-ops.test.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
STATUS="${REPO_ROOT}/scripts/queue-status.sh"
LIST="${REPO_ROOT}/scripts/queue-list.sh"
TAB="$(printf '\t')"

PASS=0; FAIL=0
ok()  { echo "  ok: $1"; PASS=$((PASS+1)); }
bad() { echo "  FAIL: $1"; FAIL=$((FAIL+1)); }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — want [$2] got [$3]"; fi; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
export EA_AGENT_DIR="$TMP/agent"
mkdir -p "$EA_AGENT_DIR"/queue/{incoming,drafts,completed,rejected} "$EA_AGENT_DIR/state"

mk() { # mk <dir> <name> <type> <project> <priority> <created> [--drafted]
  local dir="$1" name="$2" typ="$3" proj="$4" prio="$5" created="$6" drafted="${7:-}"
  {
    echo "---"; echo "type: $typ"; echo "source: github"
    echo "source_id: \"acme/repo#${name%%-*}\""
    echo "title: \"title of $name\""; echo "priority: $prio"
    echo "created_at: \"$created\""; echo "status: incoming"; echo "project: \"$proj\""
    echo "---"; echo "## Context"
    [ "$drafted" = "--drafted" ] && { echo "## Draft Response"; echo "x"; }
  } > "$EA_AGENT_DIR/queue/$dir/$name"
}

mk drafts  "1-ticket.md"              ticket               alpha "normal" "2026-01-03T00:00:00Z" --drafted
mk drafts  "2-ticket.md"              ticket               alpha "urgent" "2026-01-04T00:00:00Z" --drafted
mk drafts  "3-ticket.md"              ticket               beta  "low"    "2026-01-01T00:00:00Z" --drafted
mk drafts  "4-ticket-plan.md"         ticket-plan          alpha "normal" "2026-01-02T00:00:00Z" --drafted
mk drafts  "5-ticket-investigation.md" ticket-investigation alpha "normal" "2026-01-05T00:00:00Z" --drafted
mk drafts  "6-pr-review.md"           pr-review            beta  "normal" "2026-01-06T00:00:00Z" --drafted
mk incoming "7-ticket.md"             ticket               _unrouted "normal" "2026-01-07T00:00:00Z" --drafted
mk incoming "8-ticket.md"             ticket               alpha "normal" "2026-01-08T00:00:00Z"   # stranded: no draft
mk completed "9-ticket.md"            ticket               alpha "normal" "2026-01-09T00:00:00Z" --drafted

echo "== queue-list: EXACT type filter (review-queue.md's stated trap) =="
eq "--type ticket matches only ticket" "ticket ticket ticket ticket" \
   "$("$LIST" --type ticket --tsv | cut -f5 | sort | tr '\n' ' ' | sed 's/ $//')"
eq "ticket-plan is its own type"        "ticket-plan" \
   "$("$LIST" --type ticket-plan --tsv | cut -f5 | tr '\n' ' ' | sed 's/ $//')"
eq "ticket-investigation is its own"    "ticket-investigation" \
   "$("$LIST" --type ticket-investigation --tsv | cut -f5 | tr '\n' ' ' | sed 's/ $//')"

echo "== queue-list: review-queue.md's short filter names resolve to their types =="
eq "--type investigation is ticket-investigation" "ticket-investigation" \
   "$("$LIST" --type investigation --tsv | cut -f5 | tr '\n' ' ' | sed 's/ $//')"
eq "--type pr is pr-review" "pr-review" \
   "$("$LIST" --type pr --tsv | cut -f5 | tr '\n' ' ' | sed 's/ $//')"
ALIASES="$TMP/aliases"
mkdir -p "$ALIASES/queue"/{incoming,drafts,completed,rejected}
for t in qa-test-plan code-audit-finding codify-candidate slack-question doc-review spec-refinement \
         design-doc ticket-refinement gap; do
  EA_AGENT_DIR="$ALIASES" mk drafts "1-$t.md" "$t" alpha normal "2026-01-01T00:00:00Z" --drafted
done
for pair in qa:qa-test-plan audit:code-audit-finding codify:codify-candidate slack:slack-question \
            doc:doc-review spec:spec-refinement design:design-doc refinement:ticket-refinement gap:gap; do
  eq "--type ${pair%%:*} is ${pair#*:}" "${pair#*:}" \
     "$(EA_AGENT_DIR="$ALIASES" "$LIST" --type "${pair%%:*}" --tsv | cut -f5 | tr '\n' ' ' | sed 's/ $//')"
done
eq "full type names still work" "qa-test-plan" \
   "$(EA_AGENT_DIR="$ALIASES" "$LIST" --type qa-test-plan --tsv | cut -f5)"

echo "== queue-list: project filter =="
eq "--project beta" "3-ticket.md 6-pr-review.md" \
   "$("$LIST" --project beta --tsv | cut -f4 | sort | tr '\n' ' ' | sed 's/ $//')"
eq "filters combine" "3-ticket.md" \
   "$("$LIST" --project beta --type ticket --tsv | cut -f4 | tr '\n' ' ' | sed 's/ $//')"

echo "== queue-list: sort order (unrouted, then priority, then created_at asc) =="
# 7 is unrouted so it leads; then urgent (2); then the three normals oldest-first (4, 1, 5, 6);
# then low (3) last.
eq "full order" "7-ticket.md 2-ticket.md 4-ticket-plan.md 1-ticket.md 5-ticket-investigation.md 6-pr-review.md 3-ticket.md" \
   "$("$LIST" --tsv | cut -f4 | tr '\n' ' ' | sed 's/ $//')"
TABLE="$("$LIST")"
if printf '%s' "$TABLE" | head -4 | grep -q '_unrouted'; then ok "unrouted is surfaced first in the table"; else bad "unrouted must lead"; fi

echo "== queue-list: only drafts/ and unrouted incoming/ are reachable =="
# A resolved incoming/ item is NOT awaiting review, and a completed one is done.
FILES="$("$LIST" --tsv | cut -f4)"
if printf '%s' "$FILES" | grep -q '^8-ticket.md$'; then bad "resolved incoming/ must not be listed"; else ok "resolved incoming/ excluded"; fi
if printf '%s' "$FILES" | grep -q '^9-ticket.md$'; then bad "completed/ must not be listed"; else ok "completed/ excluded"; fi

echo "== queue-list: empty queue =="
mkdir -p "$TMP/empty/queue"/{incoming,drafts,completed,rejected}
eq "empty message" "Queue is empty — nothing awaiting review." "$(EA_AGENT_DIR="$TMP/empty" "$LIST")"
eq "empty tsv is silent" "" "$(EA_AGENT_DIR="$TMP/empty" "$LIST" --tsv)"

echo "== queue-status: counts =="
J="$("$STATUS" --json)"
jget() { printf '%s' "$J" | sed -n "s/.*\"$1\":\([0-9]*\).*/\1/p"; }
eq "drafts count"   "6" "$(jget drafts)"
eq "incoming count" "2" "$(jget incoming)"
eq "completed"      "1" "$(jget completed)"
eq "unrouted"       "1" "$(jget unrouted)"
# The stranded count exists because a scripted collector can now leave an item in incoming/ that no
# approval path can see. status.md has no equivalent today.
eq "stranded"       "1" "$(jget stranded)"
SOUT="$("$STATUS")"
if printf '%s' "$SOUT" | grep -q 'WARNING: 1 item'; then ok "stranded item is surfaced as a warning"; else bad "stranded item must warn"; fi

echo "== queue-status: scheduler version drift =="
HEREV="$(jq -r '.plugins[0].version' "$REPO_ROOT/.claude-plugin/marketplace.json")"
SR="$TMP/sched"; SO="$TMP/sched-origin.git"
git init -q --bare "$SO"
git init -q -b main "$SR"; mkdir -p "$SR/.claude-plugin"
printf '{"plugins":[{"name":"engineer-agent","version":"%s"}]}\n' "$HEREV" > "$SR/.claude-plugin/marketplace.json"
git -C "$SR" add -A; git -C "$SR" -c user.name=t -c user.email=t@t commit -qm one
git -C "$SR" remote add origin "$SO"; git -C "$SR" push -q origin main; git -C "$SR" fetch -q origin
vers() { EA_SCHEDULER_ROOT="$SR" "$STATUS" | sed -n '/^Versions$/,$p'; }
case "$(vers)" in *WARNING*) bad "an up-to-date scheduler on main warns: $(vers)" ;; *"scheduler:    ${HEREV} ($SR, main @ "*) ok "an up-to-date scheduler is listed without a warning" ;; *) bad "versions: $(vers)" ;; esac
printf '{"plugins":[{"name":"engineer-agent","version":"0.0.1"}]}\n' > "$SR/.claude-plugin/marketplace.json"
vers | grep -qx 'WARNING: scheduled jobs run a different plugin version than this session.' \
  && ok "a different scheduler version warns" || bad "versions: $(vers)"
git -C "$SR" checkout -q -- .
w="$TMP/sched-w"; git clone -q -b main "$SO" "$w"; git -C "$w" -c user.name=t -c user.email=t@t commit -q --allow-empty -m two; git -C "$w" push -q origin main
git -C "$SR" fetch -q origin
vers | grep -qx "WARNING: the scheduler's checkout is 1 commit(s) behind origin/main (as of its last fetch); pull it." \
  && ok "a scheduler behind origin/main warns" || bad "versions: $(vers)"
git -C "$SR" checkout -q -b feature
vers | grep -qx "WARNING: the scheduler's checkout is on feature, not main." && ok "a scheduler on a branch warns" || bad "versions: $(vers)"
case "$(EA_SCHEDULER_ROOT="$SR" "$STATUS" --json)" in *Versions*) bad "versions leak into --json" ;; *) ok "--json has no versions section" ;; esac

echo "== queue-status: no jobs, and a left-over global-poll receipt is ignored =="
cat > "$EA_AGENT_DIR/state/last-poll-receipt.yaml" <<'EOF'
run_id: "x"
finished_at: "2026-08-25T15:00:00Z"
status: partial
items_queued: 0
errors:
  - "alpha/github: gh auth failed"
EOF
printf 'projects:\n  alpha:\n    github:\n      last_checked: "2026-08-25T15:00:00Z"\n' > "$EA_AGENT_DIR/state/last-poll.yaml"
SOUT="$("$STATUS")"
has_line() { printf '%s\n' "$SOUT" | grep -qxF -- "$1"; }
if has_line "No scheduled jobs — nothing discovers new work. Add watch jobs: scripts/migrate-poll-to-jobs.sh"; then
  ok "no jobs: says nothing discovers new work"; else bad "no-jobs line missing"; fi
case "$SOUT" in *"gh auth failed"*|*"Global poll"*|*"receipt"*) bad "legacy poll files must be ignored" ;; *) ok "legacy poll files ignored" ;; esac
case "$("$STATUS" --json)" in *'"receipt"'*) bad "json still carries the legacy receipt" ;; *) ok "json has no receipt object" ;; esac
rm -f "$EA_AGENT_DIR/state/last-poll-receipt.yaml" "$EA_AGENT_DIR/state/last-poll.yaml"

echo "== queue-status: discovery reads job state =="
JA="$TMP/jobs-agent"; JS="$JA/state/jobs"
mkdir -p "$JA"/queue/{incoming,drafts,completed,rejected} "$JS"
cat > "$JA/engineer.yaml" <<'YAML'
projects:
  alpha:
    path: "/tmp/alpha"
    tracker: "jira"
    jira:
      project: "ENG"
    slack:
      channels: ["C1"]
    jobs:
      - id: jira-a
        integration: jira
        action: watch
        every: 5m
      - id: jira-b
        integration: jira
        action: watch
        every: 5m
      - id: sw
        integration: slack
        action: watch
        every: 5m
        watch: [channels]
  beta:
    path: "/tmp/beta"
    tracker: "none"
    github:
      owner: acme
      repos: [web]
      review_requested_for: tom
YAML
receipt() { # receipt <key> <status> <finished> [error]
  { printf 'run_id: "r"\nstarted_at: "%s"\nfinished_at: "%s"\nstatus: %s\nitems: 0\ndrafting: none\n' "$3" "$3" "$2"
    if [ -n "${4:-}" ]; then printf 'errors:\n  - "%s"\n' "$4"; else printf 'errors: []\n'; fi
  } > "$JS/$1.receipt"
}
printf 'projects:\n  alpha:\n    jira:\n      last_checked: "2026-11-09T09:00:00Z"\n' > "$JS/alpha.jira-a.state.yaml"
receipt alpha.jira-a ok "2026-11-09T08:00:00Z"
printf 'projects:\n  alpha:\n    jira:\n      last_checked: "2026-11-09T08:30:00Z"\n' > "$JS/alpha.jira-b.state.yaml"
receipt alpha.jira-b ok "2026-11-09T09:30:00Z"
receipt alpha.sw error "2026-11-09T09:10:00Z" "slack auth expired"
echo "auto 2026-11-09T09:10:00Z" > "$JS/alpha.sw.paused"

printf '  - "secondary failure"\n' >> "$JS/alpha.sw.receipt"
JOUT="$(EA_AGENT_DIR="$JA" "$STATUS")"
jobs_list="$(EA_AGENT_DIR="$JA" "$REPO_ROOT/scripts/jobs-ctl.sh" list)"
for view in status jobs; do
  if [ "$view" = status ]; then
    table="$(printf '%s\n' "$JOUT" | sed '1,/^Scheduled jobs$/d')"
  else
    table="$jobs_list"
  fi
  eq "$view shows the paused job and its failed receipt" "alpha.sw slack:watch 5m paused - (error) -" \
    "$(awk '$1=="alpha.sw" {$1=$1; print}' <<< "$table")"
  eq "$view shows only the first receipt error" "last error: slack auth expired" \
    "$(sed -n 's/^ *\(last error: .*\)/\1/p' <<< "$table")"
done
line() { printf '%s\n' "$JOUT" | grep -F -- "$1" | head -1; }
case "$(line '  alpha / jira ')" in
  *"via alpha.jira-b"*) ok "newest timestamp wins across two jobs of one source" ;;
  *) bad "alpha / jira should show alpha.jira-b — got [$(line '  alpha / jira ')]" ;;
esac
case "$(line '  alpha / jira ')" in *UNCOVERED*) bad "a source with a valid job is covered" ;; *) ok "a source with a valid job is covered" ;; esac
case "$(line 'alpha / slack')" in
  *"UNCOVERED"*"alpha.sw paused"*) ok "a source whose only job is paused is uncovered" ;;
  *) bad "alpha / slack should be uncovered with alpha.sw paused — got [$(line 'alpha / slack')]" ;;
esac
case "$(line 'beta / github')" in
  *"UNCOVERED"*"no watch job"*) ok "a configured source with no watch job is uncovered" ;;
  *) bad "beta / github should be uncovered — got [$(line 'beta / github')]" ;;
esac
eq "unconfigured sources are not listed" "" "$(line 'beta / slack')"
eq "job health aggregate" "Job health: 2 ok, 0 partial, 0 error, 1 paused, 0 invalid, 0 never run" "$(line 'Job health:' | sed 's/^ *//')"
eq "paused job listed with its error" "alpha.sw paused: slack auth expired" "$(line 'alpha.sw paused:' | sed 's/^ *//')"
case "$JOUT" in *"No scheduled jobs"*) bad "jobs configured: no 'no jobs' line" ;; *) ok "jobs configured: no 'no jobs' line" ;; esac
JJ="$(EA_AGENT_DIR="$JA" "$STATUS" --json)"
eq "json job counts" '"jobs":{"ok":2,"partial":0,"error":0,"paused":1,"invalid":0,"never":0}' \
  "$(printf '%s' "$JJ" | grep -o '"jobs":{[^}]*}')"
eq "json uncovered count" "2" "$(printf '%s' "$JJ" | sed -n 's/.*"uncovered":\([0-9]*\).*/\1/p')"

echo
echo "Passed: $PASS  Failed: $FAIL"
[ "$FAIL" -eq 0 ]
