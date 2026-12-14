#!/bin/bash
# lib-drafting-lock.sh — the one lock every drafting run (each job's jobs-draft.sh, queue hygiene)
# takes, so no two models edit the same queue file. Watch jobs dispatch concurrently, so acquiring
# must be atomic: the PID is written to a temp file and hard-linked into place (`ln` fails if the
# lock exists), so a reader never sees an empty lock.
#
# Requires lib-paths.sh (EA_AGENT_DIR).

# shellcheck source=lib-resource-lock.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib-resource-lock.sh"

DRAFTING_LOCK="${EA_AGENT_DIR}/state/drafting.lock"

# drafting_lock_acquire — rc 0 if taken (holds $$); else prints the holder's PID, rc 1.
# A dead holder's lock is reclaimed, safely when several waiters race (_resource_lock_try).
drafting_lock_acquire() {
  mkdir -p "$(dirname "$DRAFTING_LOCK")"
  _resource_lock_try "$DRAFTING_LOCK"
}

# drafting_lock_release — removes the lock only if this process holds it.
drafting_lock_release() {
  [ "$(cat "$DRAFTING_LOCK" 2>/dev/null)" = "$$" ] && rm -f "$DRAFTING_LOCK"
  return 0
}
