#!/bin/bash
# Tests for the github / pr-watch job (scripts/job-github-pr-watch.sh): which PRs it watches, the
# one push per condition (CI failing, check stuck, new review/comment), and that it only reads.
#
# `gh` is a stub that serves JSON fixtures through the script's own --jq (real jq); notify.sh is
# stubbed via EA_NOTIFY_BIN. The clock is frozen with EA_NOW.
#
# Run: bash tests/pr-watch.test.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
WATCH="${REPO_ROOT}/scripts/job-github-pr-watch.sh"

PASS=0; FAIL=0
ok()  { echo "  ok: $1"; PASS=$((PASS+1)); }
bad() { echo "  FAIL: $1"; FAIL=$((FAIL+1)); }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — want [$2] got [$3]"; fi; }
has() { if printf '%s' "$3" | grep -qF -- "$2"; then ok "$1"; else bad "$1 — [$2] not in [$3]"; fi; }

command -v jq >/dev/null || { echo "jq is required for this suite's gh stub"; exit 1; }

TMP="$(mktemp -d)"; trap '[ -n "${KEEP:-}" ] || rm -rf "$TMP"' EXIT
export EA_AGENT_DIR="$TMP/agent" HOME="$TMP/home" TZ=UTC
export ST="$TMP/gh"
mkdir -p "$EA_AGENT_DIR/state" "$TMP/bin" "$HOME" "$ST/pr" "$ST/list"
export PATH="$TMP/bin:$PATH"
printf '#!/bin/bash\nexit 1\n' > "$TMP/bin/security"; chmod +x "$TMP/bin/security"

T0=1794218400   # Monday 2026-11-09 10:00:00 UTC
export EA_NOW="$T0"

cat > "$TMP/bin/gh" <<'EOF'
#!/bin/bash
printf "%s\n" "$*" | tr "\n" " " >> "$ST/calls"; echo >> "$ST/calls"
[ -f "$ST/down" ] && exit 1
sub="$1 $2"; shift 2
jqf="" repo="" head="" owner="" name="" n=""
while [ $# -gt 0 ]; do
  case "$1" in
    --jq) jqf="$2"; shift 2 ;;
    --repo) repo="$2"; shift 2 ;;
    --head) head="$2"; shift 2 ;;
    -F) case "$2" in owner=*) owner="${2#*=}" ;; name=*) name="${2#*=}" ;; n=*) n="${2#*=}" ;; esac; shift 2 ;;
    *) shift ;;
  esac
done
case "$sub" in
  "api user") echo "${GH_ME:-Tom}" ;;
  "pr list")
    fx="$ST/list/$(printf '%s~%s' "$repo" "$head" | tr '/' '_').json"
    [ -f "$fx" ] || fx=/dev/null
    { cat "$fx" 2>/dev/null | grep . || echo '[]'; } | jq -r "$jqf" ;;
  "api graphql")
    [ -f "$ST/fail.$n" ] && exit 1
    jq -r "$jqf" < "$ST/pr/${owner}~${name}~${n}.json" ;;
  *) exit 1 ;;
esac
EOF
chmod +x "$TMP/bin/gh"

export PUSHES="$TMP/pushes"; : > "$PUSHES"
cat > "$TMP/notify" <<'EOF'
#!/bin/bash
msg=""; while [ $# -gt 0 ]; do case "$1" in --message) msg="$2"; shift 2 ;; *) shift ;; esac; done
printf '%s\n' "$msg" >> "$PUSHES"
EOF
chmod +x "$TMP/notify"; export EA_NOTIFY_BIN="$TMP/notify"

cat > "$EA_AGENT_DIR/engineer.yaml" <<'YAML'
projects:
  alpha:
    path: "/tmp/alpha"
    github:
      owner: "acme"
      repos: ["web"]
    jobs:
      - id: prs
        integration: github
        action: pr-watch
        every: 10m
        stuck_after: 30m
        ignore_authors: [ci-user]
YAML

LEDGER="$EA_AGENT_DIR/state/autopilot-items.tsv"
ledger() {  # ledger <item> <job> <key> [branch]
  printf '%s\t%s\trule\t%s\tjira\n' "$1" "$2" "$3" >> "$LEDGER"
  [ -z "${4:-}" ] || { mkdir -p "$EA_AGENT_DIR/state/pr-pipeline/${1%.md}"; echo "$4" > "$EA_AGENT_DIR/state/pr-pipeline/${1%.md}/branch"; }
}
prlist() { printf '%s\n' "$3" > "$ST/list/$(printf '%s~%s' "$1" "$2" | tr '/' '_').json"; }
# mkpr <n> <state> <head> <rollup> <contexts> <reviews> <comments> (JSON arrays)
mkpr() {
  jq -n --arg s "$2" --arg h "$3" --arg r "$4" --argjson c "$5" --argjson rv "$6" --argjson cm "$7" '
    {data: {repository: {pullRequest: {state: $s, headRefOid: $h,
      commits: {nodes: [{commit: {statusCheckRollup: (if $r == "" then null else {state: $r, contexts: {nodes: $c}} end)}}]},
      reviews: {nodes: $rv}, comments: {nodes: $cm}}}}}' > "$ST/pr/acme~web~$1.json"
}
run() { : > "$TMP/errors"; bash "$WATCH" --job alpha.prs --errors "$TMP/errors" --items "$TMP/items" "$@"; }
npush() { grep -c . "$PUSHES" | tr -d ' '; }
last_push() { tail -1 "$PUSHES"; }
SF="$EA_AGENT_DIR/state/jobs/alpha.prs.prs/acme~web~7"
ok_check='[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-11-09T09:00:00Z"}]'
review_bob='[{"author":{"__typename":"User","login":"bob"},"submittedAt":"2026-11-09T09:00:00Z"}]'

ledger 20261109-ticket-ENG-1.md alpha.auto ENG-1 engineer-agent/eng-1
ledger 20261109-ticket-OTH-1.md beta.auto OTH-1 engineer-agent/oth-1
ledger 20261109-ticket-ENG-2.md alpha.auto ENG-2
prlist acme/web engineer-agent/eng-1 '[{"number":7,"state":"OPEN","isCrossRepository":false},{"number":99,"state":"OPEN","isCrossRepository":true}]'
mkpr 7 OPEN aaa SUCCESS "$ok_check" "$review_bob" '[]'

echo "== 1. first run: finds the pipeline's PR, baselines its history, pushes nothing =="
run; rc=$?
eq "exit 0" 0 "$rc"
eq "no push for feedback that predates the job" 0 "$(npush)"
eq "items is the push count" 0 "$(cat "$TMP/items")"
[ -f "$SF" ] && ok "the PR is watched" || bad "no state for acme/web#7"
[ -e "$EA_AGENT_DIR/state/jobs/alpha.prs.prs/acme~web~99" ] && bad "a fork PR on the same branch is watched" || ok "a fork PR on the same branch is ignored"
has "lists PRs by the bash-recorded branch" "pr list --repo acme/web --head engineer-agent/eng-1" "$(cat "$ST/calls")"
grep -q "oth-1" "$ST/calls" && bad "another project's item was looked up" || ok "another project's item is not looked up"
run
eq "a resolved item is not listed again" 1 "$(grep -c '^pr list' "$ST/calls")"

echo "== 2. a new comment from a person: one push, then silence =="
mkpr 7 OPEN aaa SUCCESS "$ok_check" "$review_bob" '[{"author":{"__typename":"User","login":"carol"},"createdAt":"2026-11-09T09:30:00Z"}]'
run
eq "one push" 1 "$(npush)"
eq "names the PR, ticket, author and a bash-built link" "1 new comment on acme/web#7 (ENG-1) from carol — https://github.com/acme/web/pull/7" "$(last_push)"
eq "items counts it" 1 "$(cat "$TMP/items")"
run
eq "the same comment is not pushed again" 1 "$(npush)"

echo "== 3. bots, you and ignore_authors send nothing =="
mkpr 7 OPEN aaa SUCCESS "$ok_check" "$review_bob" '[
  {"author":{"__typename":"Bot","login":"dependabot"},"createdAt":"2026-11-09T09:40:00Z"},
  {"author":{"__typename":"User","login":"tom"},"createdAt":"2026-11-09T09:41:00Z"},
  {"author":{"__typename":"User","login":"CI-User"},"createdAt":"2026-11-09T09:42:00Z"},
  {"author":{"__typename":"User","login":"renovate[bot]"},"createdAt":"2026-11-09T09:43:00Z"}]'
run
eq "no push" 1 "$(npush)"
eq "but they are marked seen" "2026-11-09T09:43:00Z" "$(awk -F= '$1=="seen"{print $2}' "$SF")"
mkpr 7 OPEN aaa SUCCESS "$ok_check" '[{"author":{"__typename":"User","login":"dave"},"submittedAt":"2026-11-09T09:50:00Z"},{"author":{"__typename":"User","login":"erin"},"submittedAt":"2026-11-09T09:51:00Z"}]' '[]'
run
eq "two reviews in one push" "2 new reviews on acme/web#7 (ENG-1) from dave, erin — https://github.com/acme/web/pull/7" "$(last_push)"

echo "== 4. CI failing: once per head; recovery is silent =="
: > "$PUSHES"
fail_check='[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-11-09T09:00:00Z"},
  {"__typename":"StatusContext","context":"lint see https://evil.tld/x","state":"ERROR","createdAt":"2026-11-09T09:00:00Z"},
  {"__typename":"CheckRun","name":"build","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-11-09T09:00:00Z"}]'
mkpr 7 OPEN aaa FAILURE "$fail_check" '[]' '[]'
run
eq "one push" 1 "$(npush)"
has "names the failing checks" "CI failing on acme/web#7 (ENG-1): test,lint see (link)" "$(last_push)"
grep -q "evil.tld" "$PUSHES" && bad "a link from a check name reached the push" || ok "links in check names are neutralized"
grep -q "build" "$PUSHES" && bad "a passing check was named" || ok "passing checks are not named"
run
eq "still failing on the same head: no push" 1 "$(npush)"
mkpr 7 OPEN aaa SUCCESS "$ok_check" '[]' '[]'
run
eq "green again: no push" 1 "$(npush)"
mkpr 7 OPEN bbb FAILURE "$fail_check" '[]' '[]'
run
eq "failing on a new head: pushed again" 2 "$(npush)"

echo "== 5. stuck checks: past stuck_after, once per head =="
: > "$PUSHES"
mkpr 7 OPEN ccc PENDING '[{"__typename":"CheckRun","name":"e2e","status":"IN_PROGRESS","conclusion":null,"startedAt":"2026-11-09T09:20:00Z"}]' '[]' '[]'
run
eq "running 40m against a 30m threshold: pushed" "CI stuck on acme/web#7 (ENG-1): e2e running over 30m — https://github.com/acme/web/pull/7" "$(last_push)"
run
eq "not pushed again" 1 "$(npush)"
mkpr 7 OPEN ddd PENDING '[{"__typename":"CheckRun","name":"deploy","status":"QUEUED","conclusion":null,"startedAt":null}]' '[]' '[]'
run
eq "a queued check with no start time is not stuck when first seen" 1 "$(npush)"
EA_NOW=$((T0 + 1799)) run
eq "nor just under the threshold" 1 "$(npush)"
EA_NOW=$((T0 + 1800)) run
has "but is once queued past it since the head was seen" "CI stuck on acme/web#7 (ENG-1): deploy" "$(last_push)"

echo "== 6. a PR found after the first run: its earlier feedback counts =="
: > "$PUSHES"
ledger 20261109-ticket-ENG-4.md alpha.auto ENG-4 engineer-agent/eng-4
prlist acme/web engineer-agent/eng-4 '[{"number":8,"state":"OPEN","isCrossRepository":false}]'
jq -n '{data: {repository: {pullRequest: {state: "OPEN", headRefOid: "eee",
  commits: {nodes: [{commit: {statusCheckRollup: null}}]},
  reviews: {nodes: [{author: {__typename: "User", login: "frank"}, submittedAt: "2026-11-09T08:00:00Z"}]}, comments: {nodes: []}}}}}' > "$ST/pr/acme~web~8.json"
run
has "pushed" "1 new review on acme/web#8 (ENG-4) from frank" "$(cat "$PUSHES")"

echo "== 7. a failed read is an error line, not a push; the PR stays watched =="
: > "$PUSHES"; touch "$ST/fail.8"
run; rc=$?
eq "exit 0" 0 "$rc"
has "error recorded" "could not read acme/web#8" "$(cat "$TMP/errors")"
eq "no push" 0 "$(npush)"
rm -f "$ST/fail.8"

echo "== 8. merged or closed: no push, never read again =="
mkpr 7 MERGED fff FAILURE "$fail_check" '[]' '[{"author":{"__typename":"User","login":"gina"},"createdAt":"2026-11-09T09:59:00Z"}]'
run
eq "no push for a merged PR" 0 "$(npush)"
eq "marked done" "MERGED" "$(awk -F= '$1=="done"{print $2}' "$SF")"
before="$(grep -c 'n=7' "$ST/calls")"
run
eq "a merged PR is not queried again" "$before" "$(grep -c 'n=7' "$ST/calls")"
ledger 20261109-ticket-ENG-5.md alpha.auto ENG-5 engineer-agent/eng-5
prlist acme/web engineer-agent/eng-5 '[{"number":9,"state":"CLOSED","isCrossRepository":false}]'
run
grep -q 'n=9' "$ST/calls" && bad "a PR closed before discovery was queried" || ok "a PR closed before discovery is never queried"

echo "== 9. GitHub unavailable: exit 3 =="
touch "$ST/down"
run; rc=$?
eq "exit 3" 3 "$rc"
has "says why" "GitHub unavailable" "$(cat "$TMP/errors")"
rm -f "$ST/down"

echo "== 10. read-only: only read verbs, no mutation =="
eq "every gh call is api user, pr list or api graphql" "" \
  "$(grep -vE '^(api user|pr list|api graphql)( |$)' "$ST/calls")"
grep -q mutation "$ST/calls" && bad "a GraphQL mutation was sent" || ok "no GraphQL mutation"

echo "== 11. validation =="
vrow() {  # vrow <yaml for the job's extra keys> — validation reason, empty if valid
  mkdir -p "$TMP/v"
  cat > "$TMP/v/engineer.yaml" <<YAML
projects:
  alpha:
    path: "/tmp/alpha"
    github:
      owner: "acme"
      repos: ${2:-["web"]}
    jobs:
      - id: prs
        integration: github
        action: pr-watch
        every: 10m
${1}
YAML
  ( export EA_AGENT_DIR="$TMP/v"; . "$REPO_ROOT/scripts/lib-paths.sh"; . "$REPO_ROOT/scripts/lib-jobs.sh"
    rows="$(jobs_enumerate)"; jobs_validate "$(head -1 <<< "$rows")" "$rows" )
}
eq "valid" "" "$(vrow '        stuck_after: 2h')"
has "bad stuck_after" "github:pr-watch stuck_after '2 hours' must look like 30m or 2h" "$(vrow '        stuck_after: 2 hours')"
has "bad ignore_authors entry" "ignore_authors entry 'not a login' is not a GitHub login" "$(vrow '        ignore_authors: ["not a login"]')"
has "needs github repos" "github:pr-watch needs projects.alpha.github.owner and github.repos" "$(vrow '' '[]')"

echo "== 12. the dispatcher runs it =="
out="$(bash "$REPO_ROOT/scripts/jobs-ctl.sh" run alpha.prs 2>&1)"
has "receipt status ok" "status: ok" "$out"

echo
echo "Passed: $PASS  Failed: $FAIL"
[ "$FAIL" -eq 0 ]
