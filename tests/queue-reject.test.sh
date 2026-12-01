#!/bin/bash
# Tests for scripts/queue-reject.sh: the one way a draft moves to rejected/ at the approval gate.
#
# Run: bash tests/queue-reject.test.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REJECT="$(cd "$SCRIPT_DIR/.." && pwd)/scripts/queue-reject.sh"

PASS=0; FAIL=0
ok()  { echo "  ok: $1"; PASS=$((PASS+1)); }
bad() { echo "  FAIL: $1"; FAIL=$((FAIL+1)); }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — want [$2] got [$3]"; fi; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
export EA_AGENT_DIR="$TMP/agent"; Q="$EA_AGENT_DIR/queue"
mkdir -p "$Q"/{drafts,rejected} "$TMP/bin"
printf '#!/bin/bash\necho 2025-11-05T10:00:00Z\n' > "$TMP/bin/date"; chmod +x "$TMP/bin/date"
export PATH="$TMP/bin:$PATH"
mk() { printf -- '---\ntype: ticket\nsource_id: "a/b#1"\nstatus: drafted\n%s---\nrejected_at: body\n' "${2:-}" > "$Q/drafts/$1"; }

mk a.md $'rejected_reason: "blocked: needs the API"\nrejected_at: "1999-01-01T00:00:00Z"\n'
eq "rejects a draft" "0" "$(bash "$REJECT" a.md >/dev/null 2>&1; echo $?)"
eq "status, the caller's reason and the clock's time are recorded; the body is untouched" \
  "$(printf -- '---\ntype: ticket\nsource_id: "a/b#1"\nstatus: "rejected"\nrejected_reason: "blocked: needs the API"\nrejected_at: "2025-11-05T10:00:00Z"\n---\nrejected_at: body')" \
  "$(cat "$Q/rejected/a.md" 2>/dev/null)"
eq "the draft is gone" "0" "$(ls "$Q/drafts" | wc -l | tr -d ' ')"
eq "an item already moved exits 3" "3" "$(bash "$REJECT" a.md >/dev/null 2>&1; echo $?)"

mk b.md; bash "$REJECT" "$Q/drafts/b.md" >/dev/null 2>&1
eq "a full path works and a missing reason gets a default" 'rejected_reason: "rejected via execute"' \
  "$(grep '^rejected_reason' "$Q/rejected/b.md" 2>/dev/null)"
mk a.md; bash "$REJECT" a.md >/dev/null 2>&1
eq "an earlier rejection is never clobbered" "a-dup1.md a.md b.md" "$(ls "$Q/rejected" | sort | tr '\n' ' ' | sed 's/ $//')"
eq "an invalid name exits 2" "2" "$(bash "$REJECT" 'x y.md' >/dev/null 2>&1; echo $?)"

echo; echo "Passed: $PASS  Failed: $FAIL"
[ "$FAIL" -eq 0 ]
