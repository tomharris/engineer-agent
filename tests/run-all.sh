#!/bin/bash
# Run every test suite. CI (.github/workflows/ci.yml) runs this on Ubuntu only.
#
# Each suite is self-isolating (its own mktemp -d + EA_AGENT_DIR), so they run in parallel and
# never touch the real ~/.local/share/engineer-agent. Start the slowest suites before the pipeline
# groups, then use file size to estimate the rest. Print each result whole when it finishes.
#
# Run: bash tests/run-all.sh [-j N] [name-fragment]  (default N = half the cores; EA_TEST_JOBS=N works
# too; -j 1 is serial)
#
# One run at a time per machine: concurrent runs (parallel agents, worktrees) each sized to half the
# cores overloaded the box into timing failures and port clashes. A later run waits for the lock in
# EA_TEST_LOCK (default /tmp/engineer-agent-run-all.lock); EA_TEST_LOCK=none skips it.
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")" || exit 2

# Half the cores: the suites are fork-heavy, and a full-width run measured slower than half-width.
JOBS="${EA_TEST_JOBS:-$(( $(sysctl -n hw.ncpu 2>/dev/null || nproc 2>/dev/null || echo 8) / 2 ))}"
[ "$JOBS" -ge 1 ] 2>/dev/null || JOBS=1
if [ "${1:-}" = "-j" ]; then JOBS="$2"; shift 2; fi
FILTER="${1:-}"
OUT="$(mktemp -d)"; LOCK="${EA_TEST_LOCK:-/tmp/engineer-agent-run-all.lock}"; HELD=""
trap 'rm -rf "$OUT"; [ -z "$HELD" ] || rm -rf "$LOCK"' EXIT

# take_lock — mkdir is atomic. A dead holder's lock, or one a minute old with no PID, is reclaimed.
# Two waiters reclaiming at once can both run: tolerable for a test throttle.
take_lock() {
  local pid said=""
  [ "$LOCK" != none ] || return 0
  while :; do
    if mkdir "$LOCK" 2>/dev/null; then echo $$ > "$LOCK/pid"; HELD=1; return 0; fi
    [ -d "$LOCK" ] || { echo "run-all: cannot create ${LOCK}; running unlocked" >&2; return 0; }
    pid="$(cat "$LOCK/pid" 2>/dev/null)"
    if { [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; } \
       || { [ -z "$pid" ] && [ -n "$(find "$LOCK" -maxdepth 0 -mmin +1 2>/dev/null)" ]; }; then
      rm -rf "$LOCK"; continue
    fi
    [ -n "$said" ] || { echo "run-all: waiting for another run (PID ${pid:-?}) to finish" >&2; said=1; }
    sleep 2
  done
}
take_lock
TOTAL=0; FAILED=0; FAILED_NAMES=""

suite_order() {
  wc -l *.test.sh | awk '
    $2 == "total" { next }
    { slow = ($2 ~ /^(github-implement-next|implement-next|github-address-feedback|jobs)\.test\.sh$/)
      print slow, $1, $2 }
  ' | sort -k1,1nr -k2,2nr | awk '{print $3}'
}

SUITES=()
while IFS= read -r s; do
  [[ "$s" == *"$FILTER"* ]] || continue
  if [ "$s" = pr-pipeline.test.sh ]; then
    groups="$(bash "$s" --list)" || exit 1
    [ -n "$groups" ] || exit 1
    for group in $groups; do
      SUITES+=("$s:$group")
    done
  else
    SUITES+=("$s")
  fi
done < <(suite_order)

report() {  # report <suite> — print a finished suite's output and tally it
  printf '\n\033[1m== %s ==\033[0m\n' "$1"
  cat "$OUT/$1.log"
  if [ "$(cat "$OUT/$1.rc")" = 0 ]; then
    printf '\033[32mPASS\033[0m %s\n' "$1"
  else
    printf '\033[31mFAIL\033[0m %s\n' "$1"
    FAILED=$((FAILED+1)); FAILED_NAMES="${FAILED_NAMES} $1"
  fi
}

running=() reported=""
reap() {  # reap — report every suite whose rc file has appeared; keep the rest in `running`
  local s still=()
  for s in ${running[@]+"${running[@]}"}; do
    if [ -e "$OUT/$s.rc" ]; then report "$s"; else still+=("$s"); fi
  done
  running=(${still[@]+"${still[@]}"})
}

for suite in ${SUITES[@]+"${SUITES[@]}"}; do
  TOTAL=$((TOTAL+1))
  while [ "${#running[@]}" -ge "$JOBS" ]; do reap; [ "${#running[@]}" -ge "$JOBS" ] && sleep 0.2; done
  args=("${suite%%:*}")
  [[ "$suite" == *:* ]] && args+=("${suite#*:}")
  ( bash "${args[@]}" > "$OUT/$suite.log" 2>&1; echo $? > "$OUT/$suite.rc.tmp"; mv "$OUT/$suite.rc.tmp" "$OUT/$suite.rc" ) </dev/null &
  running+=("$suite")
done
while [ "${#running[@]}" -gt 0 ]; do reap; [ "${#running[@]}" -gt 0 ] && sleep 0.2; done
wait

printf '\n\033[1m=== %d suite(s), %d failed ===\033[0m\n' "$TOTAL" "$FAILED"
[ "$FAILED" -eq 0 ] || { printf 'failed:%s\n' "$FAILED_NAMES"; exit 1; }
