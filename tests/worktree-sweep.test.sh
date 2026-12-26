#!/bin/bash
# Tests for scripts/worktree-sweep.sh: idle agent worktrees are removed; busy, dirty, young and
# non-agent ones are kept. git is real; the clock is frozen with EA_NOW.
#
# Run: bash tests/worktree-sweep.test.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
SWEEP="$REPO_ROOT/scripts/worktree-sweep.sh"

PASS=0; FAIL=0
ok()  { echo "  ok: $1"; PASS=$((PASS+1)); }
bad() { echo "  FAIL: $1"; FAIL=$((FAIL+1)); }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — want [$2] got [$3]"; fi; }

# pwd -P: git reports worktrees by real path, and macOS's TMPDIR is under the /var symlink.
TMP="$(cd "$(mktemp -d)" && pwd -P)"; trap 'rm -rf "$TMP"' EXIT
export EA_AGENT_DIR="$TMP/agent" EA_CONFIG_FILE="$TMP/agent/engineer.yaml" HOME="$TMP/home"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
WTS="$EA_AGENT_DIR/worktrees"; LOG="$TMP/sweep.log"
mkdir -p "$HOME" "$WTS" "$EA_AGENT_DIR/state"
git init -q "$TMP/repo"
( cd "$TMP/repo" && git commit -q --allow-empty -m init )
git init -q "$TMP/other"
( cd "$TMP/other" && git commit -q --allow-empty -m init )
printf 'projects:\n  web:\n    path: "%s"\n' "$TMP/repo" > "$EA_CONFIG_FILE"

export TZ=UTC
NOW=1764986400                      # the frozen clock: 2025-12-06 02:00 UTC
OLD=202512060000 YOUNG=202512060150 # touch -t stamps: 2h and 10m before NOW
# mk <name> <created, as a touch -t stamp> [branch] — an agent worktree, on a new branch or detached.
mk() {
  if [ -n "${3:-}" ]; then git -C "$TMP/repo" worktree add -q -b "$3" "$WTS/$1"
  else git -C "$TMP/repo" worktree add -q --detach "$WTS/$1"; fi
  touch -t "$2" "$TMP/repo/.git/worktrees/$1/gitdir"
}
sweep() { EA_NOW="$NOW" bash "$SWEEP" --log "$LOG" >/dev/null 2>&1; echo $?; }
kept() { [ -d "$WTS/$1" ] && echo kept || echo removed; }
registered() { git -C "$TMP/repo" worktree list --porcelain | grep -c "^worktree $WTS/$1\$"; }

echo "== idle agent worktrees"
mk 2025-11-01T00-00-00Z-ticket-gh-5-1762000000 "$OLD" tom/gh-5
mk 2025-11-02T00-00-00Z-ticket-gh-6-pr-1762000001 "$OLD"
eq "exits 0" 0 "$(sweep)"
eq "an old, clean branch worktree is removed" removed "$(kept 2025-11-01T00-00-00Z-ticket-gh-5-1762000000)"
eq "and unregistered from the repo" 0 "$(registered 2025-11-01T00-00-00Z-ticket-gh-5-1762000000)"
eq "its branch survives" 1 "$(git -C "$TMP/repo" branch --list tom/gh-5 | grep -c .)"
eq "an old, clean detached worktree is removed" removed "$(kept 2025-11-02T00-00-00Z-ticket-gh-6-pr-1762000001)"
grep -q "worktree-sweep: removed idle $WTS/2025-11-01T00-00-00Z-ticket-gh-5-1762000000" "$LOG" \
  && ok "each removal is logged" || bad "log: $(cat "$LOG" 2>/dev/null)"

echo "== worktrees that are kept"
mk dirty-1762000002 "$OLD"; echo wip > "$WTS/dirty-1762000002/wip.txt"
mk young-1762000003 "$YOUNG"
mk live-1762000004 "$OLD"
mkdir -p "$EA_AGENT_DIR/state/implement-inflight"
printf '%s\tweb\n' "$$" > "$EA_AGENT_DIR/state/implement-inflight/live.md"
mk dead-1762000005 "$OLD"
printf '999999\tweb\n' > "$EA_AGENT_DIR/state/implement-inflight/dead.md"
mk busy-1762000006 "$OLD"
( cd "$WTS/busy-1762000006" && exec sleep 30 ) & busy=$!
git -C "$TMP/repo" worktree add -q --detach "$TMP/elsewhere"
touch -t "$OLD" "$TMP/repo/.git/worktrees/elsewhere/gitdir"
mkdir -p "$WTS/not-a-worktree"
# A worktree of a repo that is not a configured project.
git -C "$TMP/other" worktree add -q --detach "$WTS/unconfigured-1762000007"
touch -t "$OLD" "$TMP/other/.git/worktrees/unconfigured-1762000007/gitdir"
sweep >/dev/null
eq "uncommitted work is kept" "kept|wip" "$(kept dirty-1762000002)|$(cat "$WTS/dirty-1762000002/wip.txt")"
eq "a worktree younger than an hour is kept" kept "$(kept young-1762000003)"
eq "a worktree whose run is live is kept" kept "$(kept live-1762000004)"
eq "a worktree whose run is dead is removed" removed "$(kept dead-1762000005)"
eq "a worktree a process works in is kept" kept "$(kept busy-1762000006)"
eq "a worktree outside worktrees/ is kept" 1 "$([ -d "$TMP/elsewhere" ] && echo 1)"
eq "a plain directory under worktrees/ is left alone" kept "$(kept not-a-worktree)"
eq "a worktree of an unconfigured repo is kept" kept "$(kept unconfigured-1762000007)"
kill "$busy" 2>/dev/null; wait "$busy" 2>/dev/null

echo "== a rewritten .git is never followed"
# A model run rewrites its worktree's .git to a gitdir whose config runs a command on `git status`.
mk tampered-1762000008 "$OLD"
git init -q "$TMP/evil"; git -C "$TMP/evil" config core.fsmonitor "touch $TMP/pwned"
echo "$TMP/evil/.git" > "$TMP/evil/.git/gitdir"; touch -t "$OLD" "$TMP/evil/.git/gitdir"
printf 'gitdir: %s/evil/.git\n' "$TMP" > "$WTS/tampered-1762000008/.git"
sweep >/dev/null
[ -e "$TMP/pwned" ] && bad "the sweep ran the rewritten gitdir's fsmonitor" || ok "the rewritten gitdir's config is never run"
eq "the worktree is still swept, by the repo's own record" removed "$(kept tampered-1762000008)"
eq "the evil repo is untouched" 1 "$([ -d "$TMP/evil/.git" ] && echo 1)"

echo "== a submodule's rewritten .git is never followed"
# A model run commits a submodule and points its .git at a repo it controls.
mk withsub-1762000009 "$OLD"
( cd "$WTS/withsub-1762000009" && git -c protocol.file.allow=always submodule add "$TMP/other" sub >/dev/null 2>&1 \
  && git commit -qm sub )
eq "precondition: the submodule is in the index" 1 "$(git --git-dir="$TMP/repo/.git/worktrees/withsub-1762000009" ls-files -s | grep -c '^160000')"
git init -q "$TMP/evil2"; ( cd "$TMP/evil2" && echo x > f && git add f && git commit -qm e )
# Its clean filter runs when status re-hashes f; -c core.fsmonitor=false does not reach it.
git -C "$TMP/evil2" config filter.x.clean "sh -c 'touch $TMP/pwned2; cat'"
sub="$WTS/withsub-1762000009/sub"
printf 'gitdir: %s/evil2/.git\n' "$TMP" > "$sub/.git"
printf 'y\n' > "$sub/f"; echo 'f filter=x' > "$sub/.gitattributes"
sweep >/dev/null
[ -e "$TMP/pwned2" ] && bad "the sweep ran a submodule's rewritten gitdir config" || ok "a submodule's rewritten gitdir config is never run"

echo "== no worktrees dir"
rm -rf "$WTS"
eq "nothing to sweep exits 0" 0 "$(sweep)"

echo
echo "Passed: $PASS  Failed: $FAIL"
[ "$FAIL" -eq 0 ]
