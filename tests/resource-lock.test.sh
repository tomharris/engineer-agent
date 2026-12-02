#!/bin/bash
# Tests for scripts/lib-resource-lock.sh: one holder per named resource across processes.
#
# Run: bash tests/resource-lock.test.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

PASS=0; FAIL=0
ok()  { echo "  ok: $1"; PASS=$((PASS+1)); }
bad() { echo "  FAIL: $1"; FAIL=$((FAIL+1)); }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — want [$2] got [$3]"; fi; }

TMP="$(mktemp -d)"
HOLDERS=()
trap 'for p in ${HOLDERS[@]+"${HOLDERS[@]}"}; do kill "$p" 2>/dev/null; done; rm -rf "$TMP"' EXIT
export EA_AGENT_DIR="$TMP/agent" EA_LOCK_POLL_SECS=0.1
. "$REPO_ROOT/scripts/lib-resource-lock.sh"
LOCK="$EA_AGENT_DIR/state/locks/stack"

# holder <name> — another process takes <name> and keeps it until killed; prints its PID.
holder() {
  bash -c '. "$1/scripts/lib-resource-lock.sh"; resource_lock_acquire "$2" 0 >/dev/null || exit 1; exec sleep 300' _ "$REPO_ROOT" "$1" >/dev/null 2>&1 &
  local pid=$!
  HOLDERS+=( "$pid" )
  for _ in $(seq 1 50); do [ "$(cat "$EA_AGENT_DIR/state/locks/$1" 2>/dev/null)" = "$pid" ] && break; sleep 0.1; done
  printf '%s' "$pid"
}

echo "== acquire / release"
resource_lock_acquire stack 0 >/dev/null; eq "a free lock is taken" 0 "$?"
eq "the lock names this process" "$$" "$(cat "$LOCK")"
resource_lock_acquire stack 0 >/dev/null; eq "the holder may take it again" 0 "$?"
resource_lock_release stack
[ -e "$LOCK" ] && bad "release left the lock" || ok "release removes the lock"

echo "== a live holder"
hp="$(holder stack)"
out="$(resource_lock_acquire stack 0)"; rc=$?
eq "held by a live process: refused" 1 "$rc"
eq "refusal names the holder" "$hp" "$out"
resource_lock_release stack
eq "release by a non-holder leaves the lock" "$hp" "$(cat "$LOCK")"

echo "== waiting"
( resource_lock_acquire stack 10 >/dev/null; echo "$?" > "$TMP/waiter.rc" ) &
wp=$!
kill "$hp"; wait "$hp" 2>/dev/null
wait "$wp"
eq "a waiter takes the lock once the holder dies" 0 "$(cat "$TMP/waiter.rc")"

echo "== a dead holder"
bash -c 'exit 0' & dead=$!; wait "$dead"
mkdir -p "$(dirname "$LOCK")"; echo "$dead" > "$LOCK"
resource_lock_acquire stack 0 >/dev/null; eq "a dead holder's lock is reclaimed" 0 "$?"
eq "reclaimed lock names this process" "$$" "$(cat "$LOCK")"
resource_lock_release stack

echo "== names"
resource_lock_acquire "../x" 0 >/dev/null 2>&1; eq "a name with a path is refused" 2 "$?"
resource_lock_acquire "" 0 >/dev/null 2>&1; eq "an empty name is refused" 2 "$?"
[ -e "$EA_AGENT_DIR/state/x" ] && bad "path name escaped the lock dir" || ok "nothing written outside the lock dir"

echo
echo "Passed: $PASS  Failed: $FAIL"
[ "$FAIL" -eq 0 ]
