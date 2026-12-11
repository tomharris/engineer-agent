#!/bin/bash
# Tests for scripts/confined-push.sh — the only push a confined ticket run may make.
# Uses real git against a local bare "origin".
#
# Run: bash tests/confined-push.test.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PUSH="$(cd "$SCRIPT_DIR/.." && pwd)/scripts/confined-push.sh"

PASS=0; FAIL=0
ok()  { echo "  ok: $1"; PASS=$((PASS+1)); }
bad() { echo "  FAIL: $1"; FAIL=$((FAIL+1)); }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — want [$2] got [$3]"; fi; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
# Isolate from the real user's global gitignore and git config.
export HOME="$TMP/home" XDG_CONFIG_HOME="$TMP/home/.config" GIT_CONFIG_NOSYSTEM=1
mkdir -p "$XDG_CONFIG_HOME/git"
export EA_AGENT_DIR="$TMP/agent"; mkdir -p "$EA_AGENT_DIR"
printf 'agent:\n  branch_prefix: "ea"\n' > "$EA_AGENT_DIR/engineer.yaml"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
G() { git -c init.defaultBranch=main "$@" >/dev/null 2>&1; }

G init --bare "$TMP/origin.git"
G clone "$TMP/origin.git" "$TMP/w"
cd "$TMP/w" || exit 1
echo a > f; G add f; G commit -m init; G push -u origin main
G remote set-head origin main

remote_sha() { git --git-dir="$TMP/origin.git" rev-parse --verify --quiet "refs/heads/$1"; }
push() { bash "$PUSH" "$@" >/dev/null 2>"$TMP/err"; }

echo "== allowed"
G checkout -b ea/BILL-1; echo b > f; G commit -am b
push; eq "pushes the current prefixed branch" "0|$(git rev-parse HEAD)" "$?|$(remote_sha ea/BILL-1)"
eq "sets upstream" "origin/ea/BILL-1" "$(git rev-parse --abbrev-ref '@{u}')"
G checkout -b ea/BILL-2; echo c > f; G commit -am c; G checkout main
push ea/BILL-2; eq "pushes a named local prefixed branch" "0|$(git rev-parse ea/BILL-2)" "$?|$(remote_sha ea/BILL-2)"
G checkout ea/BILL-1; echo d > f; G commit -am d
push --no-verify; eq "--no-verify passes through" "0|$(git rev-parse HEAD)" "$?|$(remote_sha ea/BILL-1)"

echo "== refused"
main_before="$(remote_sha main)"
G checkout main; echo e > f; G commit -am e
push; eq "the base branch is refused" "2" "$?"
push main; eq "the base branch by name is refused" "2" "$?"
eq "origin main untouched" "$main_before" "$(remote_sha main)"
G checkout -b develop
push; eq "a branch outside agent.branch_prefix is refused" "2" "$?"
eq "nothing pushed for it" "" "$(remote_sha develop)"
for a in "HEAD:main" "ea/BILL-1:main" "--force" "--delete" "-f" "--receive-pack=sh" "ea/../main"; do
  push "$a"; eq "argument '$a' refused" "2" "$?"
done
push ea/BILL-1 ea/BILL-2; eq "two branches refused" "2" "$?"
for a in "--force" "--delete" "--force-with-lease"; do
  push "$a" ea/BILL-1; eq "option '$a' refused before a valid branch" "2|unsupported option" "$?|$(grep -o 'unsupported option' "$TMP/err")"
done
G remote set-head origin ea/BILL-2
push ea/BILL-2; eq "a base branch under the prefix is refused" "2|refusing to push the base branch" "$?|$(grep -o 'refusing to push the base branch' "$TMP/err")"
G remote set-head origin main
G branch 'ea/a@b' ea/BILL-1
push 'ea/a@b'; eq "a branch name outside the safe charset is refused" "2|invalid branch name|" "$?|$(grep -o 'invalid branch name' "$TMP/err")|$(remote_sha 'ea/a@b')"
push ea/nope; eq "a branch that does not exist locally is refused" "2" "$?"
G checkout --detach; push; eq "detached HEAD without a name is refused" "2|detached HEAD" "$?|$(grep -o 'detached HEAD' "$TMP/err")"

echo "== stray helper files the branch adds are refused"
G checkout main; G checkout -b ea/STRAY
stray() {  # stray <label> <path> — commit <path> on ea/STRAY, push must refuse, then drop it
  mkdir -p "$(dirname "$2")"; echo x > "$2"; G add -f -- "$2"; G commit -m "add $2"
  push; eq "$1 refused" "2|$2" "$?|$(grep -oF -- "$2" "$TMP/err" | head -1)"
  eq "$1: nothing pushed" "" "$(remote_sha ea/STRAY)"
  G rm -q --cached -- "$2"; rm -f -- "$2"; G commit -m "drop $2"
}
stray "a root dotfile script" ".cbf.sh"
stray "a root dotfile python script" ".scratch.py"
echo '.env.local' > .git/info/exclude
stray "a file matching .git/info/exclude" ".env.local"
echo 'notes.txt' > "$XDG_CONFIG_HOME/git/ignore"
stray "a file matching the global gitignore" "docs/notes.txt"
printf 'build/\n' > .gitignore; G add .gitignore; G commit -m ignore
stray "a file matching the repo .gitignore" "build/out.js"
stray "a merge leftover" "src/app.js.orig"
stray "an editor backup" "src/app.js~"
stray "a .DS_Store" "src/.DS_Store"
push; eq "a branch that added and then removed them pushes" "0|$(git rev-parse HEAD)" "$?|$(remote_sha ea/STRAY)"
echo "== legitimate added files still push"
G checkout -b ea/LEGIT main
mkdir -p src scripts; for f in .eslintrc.js .envrc .github/workflows/ci.yml src/.keep scripts/setup.sh src/app.ts; do
  mkdir -p "$(dirname "$f")"; echo y > "$f"; G add -- "$f"
done; G commit -m legit
push; eq "dot-configs, nested scripts and source files push" "0|$(git rev-parse HEAD)" "$?|$(remote_sha ea/LEGIT)"
echo x > .tool.sh; push; eq "an untracked helper the branch does not add is left alone" "0" "$?"
rm -f .tool.sh

echo "== a configured base (EA_PUSH_BASE)"
G checkout -b proto/catalog main; echo p > .proto.sh; G add -f .proto.sh; G commit -m proto
G push -u origin proto/catalog
G checkout -b ea/PROTO-1; echo q > q.txt; G add q.txt; G commit -m q
push; eq "unset: a stray file the configured base already has is judged against origin/HEAD" "2|.proto.sh" \
  "$?|$(grep -oF -- ".proto.sh" "$TMP/err" | head -1)"
EA_PUSH_BASE=proto/catalog push; rc=$?
eq "set: the stray-file diff is against the configured base" "0|$(git rev-parse HEAD)" "$rc|$(remote_sha ea/PROTO-1)"
G push -q origin ea/BILL-2:ea/BASE-1; G branch ea/BASE-1 ea/BILL-2; G checkout ea/BASE-1; echo r > f; G commit -am r
before="$(remote_sha ea/BASE-1)"
EA_PUSH_BASE=ea/BASE-1 push; eq "set: the configured base is refused" "2|refusing to push the base branch" "$?|$(grep -o 'refusing to push the base branch' "$TMP/err")"
EA_PUSH_BASE=ea/BASE-1 push ea/BASE-1; eq "set: the configured base by name is refused" "2" "$?"
eq "set: the configured base is untouched" "$before" "$(remote_sha ea/BASE-1)"
G remote set-head origin ea/BILL-2
EA_PUSH_BASE=proto/catalog push ea/BILL-2; eq "set: origin/HEAD is still refused" "2|refusing to push the base branch" "$?|$(grep -o 'refusing to push the base branch' "$TMP/err")"
G remote set-head origin main
G checkout ea/PROTO-1
EA_PUSH_BASE='proto/../catalog' push; eq "an invalid EA_PUSH_BASE is refused" "2|invalid EA_PUSH_BASE" "$?|$(grep -o 'invalid EA_PUSH_BASE' "$TMP/err")"

echo "== history is never rewritten"
G checkout ea/BILL-1; G reset --hard HEAD~1; echo z > f; G commit -am rewrite
before="$(remote_sha ea/BILL-1)"
push; rc=$?
eq "a non-fast-forward push fails (no force)" "1|$before" "$( [ "$rc" -ne 0 ] && echo 1)|$(remote_sha ea/BILL-1)"

echo
echo "Passed: $PASS  Failed: $FAIL"
[ "$FAIL" -eq 0 ]
