#!/bin/bash
# Tests for scripts/pr-feedback.sh (vet-feedback's read-only feedback fetch) with a stubbed `gh`.
# The stub runs each --jq filter through real jq over fixture JSON, so the script's filters are
# exercised. A list endpoint returns its second page only when --paginate is passed.
#
# Run: bash tests/pr-feedback.test.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
FEEDBACK="${REPO_ROOT}/scripts/pr-feedback.sh"
TAB="$(printf '\t')"

PASS=0; FAIL=0
ok()  { echo "  ok: $1"; PASS=$((PASS+1)); }
bad() { echo "  FAIL: $1"; FAIL=$((FAIL+1)); }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — want [$2] got [$3]"; fi; }

command -v jq >/dev/null || { echo "jq required"; exit 1; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
export EA_AGENT_DIR="$TMP/agent"; mkdir -p "$EA_AGENT_DIR"
STUB="$TMP/bin"; mkdir -p "$STUB"
export PATH="$STUB:$PATH"
export FX="$TMP/fx"; mkdir -p "$FX"

cat > "$STUB/gh" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$FX/calls"
jqf="."; paginate=0; path=""; sub="$1"; shift
[ "$sub" = pr ] && { path="pr-$1"; shift 2; }
while [ $# -gt 0 ]; do
  case "$1" in
    --jq) jqf="$2"; shift 2 ;;
    --paginate) paginate=1; shift ;;
    --repo|--json|-f|-F) shift 2 ;;
    *) [ -z "$path" ] && path="$1"; shift ;;
  esac
done
case "$path" in
  pr-view)                        f=pr ;;
  graphql)                        f=threads ;;
  repos/acme/web/pulls/7/comments*) f=inline ;;
  repos/acme/web/pulls/7/reviews*)  f=reviews ;;
  repos/acme/web/issues/7/comments*) f=conversation ;;
  *) exit 1 ;;
esac
[ -e "$FX/$f.fail" ] && { echo "HTTP 502" >&2; exit 1; }
jq -r "$jqf" "$FX/$f.json"
[ "$paginate" = 1 ] && [ -f "$FX/$f.p2.json" ] && jq -r "$jqf" "$FX/$f.p2.json"
exit 0
EOF
chmod +x "$STUB/gh"

user() { printf '{"login":"%s","type":"%s"}' "$1" "${2:-User}"; }

reset() {
  rm -f "$FX"/*
  cat > "$FX/pr.json" <<EOF
{"author":{"login":"tom"},"commits":[{"committedDate":"2026-12-01T00:00:00Z"},{"committedDate":"2026-12-05T00:00:00Z"}]}
EOF
  cat > "$FX/inline.json" <<EOF
[
 {"id":101,"user":$(user ann),"created_at":"2026-12-04T10:00:00Z","path":"app/a.rb","line":12,"html_url":"u101","body":"old point"},
 {"id":102,"user":$(user bob),"created_at":"2026-12-06T10:00:00Z","path":"app/b.rb","line":null,"original_line":40,"html_url":"u102","body":"line one\nline two"},
 {"id":103,"in_reply_to_id":101,"user":$(user tom),"created_at":"2026-12-04T11:00:00Z","path":"app/a.rb","line":12,"html_url":"u103","body":"done"},
 {"id":104,"user":$(user ann),"created_at":"2026-12-02T10:00:00Z","path":"app/c.rb","line":3,"html_url":"u104","body":"resolved root"},
 {"id":105,"in_reply_to_id":104,"user":$(user bob),"created_at":"2026-12-03T10:00:00Z","path":"app/c.rb","line":3,"html_url":"u105","body":"resolved reply"},
 {"id":106,"user":$(user "copilot[bot]" Bot),"created_at":"2026-12-06T09:00:00Z","path":"app/a.rb","line":1,"html_url":"u106","body":"bot says"}
]
EOF
  cat > "$FX/inline.p2.json" <<EOF
[{"id":107,"user":$(user cat),"created_at":"2026-12-07T10:00:00Z","path":"app/d.rb","line":9,"html_url":"u107","body":"page two"}]
EOF
  cat > "$FX/reviews.json" <<EOF
[
 {"id":201,"user":$(user ann),"state":"CHANGES_REQUESTED","submitted_at":"2026-12-06T12:00:00Z","html_url":"u201","body":"Please add tests"},
 {"id":202,"user":$(user bob),"state":"COMMENTED","submitted_at":"2026-12-06T13:00:00Z","html_url":"u202","body":""},
 {"id":203,"user":$(user cat),"state":"PENDING","submitted_at":null,"html_url":"u203","body":"draft"}
]
EOF
  cat > "$FX/conversation.json" <<EOF
[
 {"id":301,"user":$(user dan),"created_at":"2026-12-03T00:00:00Z","html_url":"u301","body":"why not X?"},
 {"id":302,"user":$(user tom),"created_at":"2026-12-04T00:00:00Z","html_url":"u302","body":"because Y"},
 {"id":303,"user":$(user "github-actions[bot]" Bot),"created_at":"2026-12-06T00:00:00Z","html_url":"u303","body":"coverage"}
]
EOF
  cat > "$FX/threads.json" <<EOF
{"data":{"repository":{"pullRequest":{"reviewThreads":{"nodes":[
 {"isResolved":false,"isOutdated":false,"comments":{"nodes":[{"databaseId":101}]}},
 {"isResolved":false,"isOutdated":true,"comments":{"nodes":[{"databaseId":102}]}},
 {"isResolved":true,"isOutdated":false,"comments":{"nodes":[{"databaseId":104}]}}
]}}}}}
EOF
}

run() { OUT="$(bash "$FEEDBACK" "$@" 2>"$TMP/err")"; RC=$?; }
row() { printf '%s\n' "$OUT" | awk -F'\t' -v id="$1" '$2 == id'; }
col() { row "$1" | cut -f"$2"; }   # col <id> <n>
ids() { printf '%s\n' "$OUT" | awk -F'\t' '!/^#/ && $1 != "kind" { printf "%s ", $2 }'; }

echo "== listing =="
reset; run acme/web 7
eq "exit 0" 0 "$RC"
eq "rows: reviewer feedback only, oldest first" "301 101 102 201 107 " "$(ids)"
eq "header names author, last commit and thread lookup" \
  "# pr=acme/web#7 author=tom last_commit=2026-12-05T00:00:00Z threads=ok" "$(printf '%s\n' "$OUT" | sed -n 1p)"
eq "skip counts" "# skipped bots=2 own=2 resolved=2 empty_reviews=1" "$(printf '%s\n' "$OUT" | sed -n 2p)"
eq "inline where is path:line" "app/a.rb:12" "$(col 101 7)"
eq "inline falls back to original_line" "app/b.rb:40" "$(col 102 7)"
eq "comment before last commit is old" "old" "$(col 101 6)"
eq "comment after last commit is new" "new" "$(col 102 6)"
eq "outdated thread is marked" "outdated" "$(col 102 8)"
eq "open thread is marked" "open" "$(col 101 8)"
eq "author reply later in thread" "yes" "$(col 101 9)"
eq "no author reply in thread" "no" "$(col 102 9)"
eq "author replied later on the PR conversation" "yes" "$(col 301 9)"
eq "review row carries state and n/a thread" "CHANGES_REQUESTED${TAB}n/a" "$(row 201 | cut -f7,8)"
eq "multi-line body stays on one row" 'line one\nline two' "$(col 102 11)"
eq "reply target is the thread root" "101" "$(col 101 3)"

echo "== thread lookup failure keeps resolved threads =="
reset; touch "$FX/threads.fail"; run acme/web 7
eq "exit 0" 0 "$RC"
eq "resolved-thread comments still listed" "104 301 105 101 102 201 107 " "$(ids)"
eq "thread_state unknown" "unknown" "$(col 104 8)"
case "$(printf '%s\n' "$OUT" | sed -n 1p)" in *threads=unknown) ok "header says threads=unknown" ;; *) bad "header threads=unknown" ;; esac

echo "== fetch failure prints nothing =="
for f in pr inline reviews conversation; do
  reset; touch "$FX/$f.fail"; run acme/web 7
  eq "$f failure exits 3" 3 "$RC"
  eq "$f failure prints no rows" "" "$OUT"
done

echo "== usage =="
run acme/web; eq "missing number exits 2" 2 "$RC"
run acme 7; eq "repo without owner exits 2" 2 "$RC"
run acme/web 7x; eq "non-numeric number exits 2" 2 "$RC"

echo
echo "pr-feedback: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
