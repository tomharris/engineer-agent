#!/bin/bash
# lib-resource-lock.sh — one holder at a time for a machine-wide resource that config names (e.g. the
# one cloud-agent stack a machine can run), shared by every job and pipeline. The PID is written to a
# temp file and hard-linked into place, so a reader never sees an empty lock, and a dead holder's lock
# is reclaimed. lib-drafting-lock.sh uses the same _resource_lock_try.
#
# Requires EA_AGENT_DIR. EA_LOCK_POLL_SECS sets the wait poll (default 5).

# _resource_lock_try <file> — rc 0 if taken or already held by this process; else prints the
# holder's PID, rc 1.
_resource_lock_try() {
  local f="$1" t="${1}.$$" m="${1}.reclaim" pid got=1
  [ "$(cat "$f" 2>/dev/null)" = "$$" ] && return 0
  echo $$ > "$t" || return 1
  if ln "$t" "$f" 2>/dev/null; then rm -f "$t"; return 0; fi
  pid="$(cat "$f" 2>/dev/null)"
  if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then rm -f "$t"; printf '%s' "$pid"; return 1; fi
  # Reclaim under a mutex. Two waiters that both saw the holder dead would otherwise each remove
  # and link, the second remove deleting the first's fresh lock, and both would hold it. Under the
  # mutex the lock is removed only while it still names the holder seen dead. A mutex left by a
  # process killed inside these few lines is cleared once it is a minute old.
  [ -n "$(find "$m" -maxdepth 0 -mmin +1 2>/dev/null)" ] && rmdir "$m" 2>/dev/null
  if mkdir "$m" 2>/dev/null; then
    [ -n "$pid" ] && [ "$(cat "$f" 2>/dev/null)" = "$pid" ] && rm -f "$f"
    ln "$t" "$f" 2>/dev/null && got=0
    rmdir "$m" 2>/dev/null
  fi
  rm -f "$t"
  [ "$got" = 0 ] && return 0
  cat "$f" 2>/dev/null; return 1
}

# resource_lock_acquire <name> <wait-secs> — hold <name> for this process ($$), waiting up to
# <wait-secs> for a live holder. rc 0 held; rc 1 still held by another (its PID printed); rc 2 bad name.
resource_lock_acquire() {
  local name="$1" wait="${2:-0}" f end out
  [[ "$name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || { echo "invalid lock name '${name}'" >&2; return 2; }
  mkdir -p "${EA_AGENT_DIR}/state/locks" || return 1
  f="${EA_AGENT_DIR}/state/locks/${name}"
  end=$(( $(date +%s) + wait ))
  while :; do
    out="$(_resource_lock_try "$f")" && return 0
    [ "$(date +%s)" -lt "$end" ] || { printf '%s' "$out"; return 1; }
    sleep "${EA_LOCK_POLL_SECS:-5}"
  done
}

# resource_lock_release <name> — removes the lock only if this process holds it.
resource_lock_release() {
  local f="${EA_AGENT_DIR}/state/locks/${1}"
  [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || return 0
  [ "$(cat "$f" 2>/dev/null)" = "$$" ] && rm -f "$f"
  return 0
}
