#!/bin/bash
# codex-adversary.sh: what reaches delegate.sh, and what is refused before it.
# Runs a copy of the script in a temp plugin tree whose scripts/delegate.sh is a recorder.
# Run: bash tests/codex-adversary.test.sh
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0; FAIL=0
ok()  { echo "  ok: $1"; PASS=$((PASS+1)); }
bad() { echo "  FAIL: $1"; FAIL=$((FAIL+1)); }
eq()  { [ "$2" = "$3" ] && ok "$1" || bad "$1 — want [$2] got [$3]"; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
P="$TMP/plugin"; mkdir -p "$P/scripts" "$P/agents"
cp "$REPO_ROOT/scripts/codex-adversary.sh" "$REPO_ROOT/scripts/lib-paths.sh" "$P/scripts/"
cp "$REPO_ROOT/agents/adversarial-reviewer.md" "$P/agents/"
cat > "$P/scripts/delegate.sh" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" > "$DLOG"
cat > "$DSTDIN"
echo "challenge: none survived"
exit "${FAKE_RC:-0}"
EOF
export DLOG="$TMP/delegate.args" DSTDIN="$TMP/delegate.stdin" EA_AGENT_DIR="$TMP/agent"
mkdir -p "$TMP/scratch" "$TMP/wt" "$TMP/elsewhere"
printf 'Ticket BILL-1: reject empty names.\nCandidate: none\n' > "$TMP/scratch/adversary.md"

run() {
  rm -f "$DLOG" "$DSTDIN"
  env EA_WORKTREE="$TMP/wt" EA_SCRATCH="$TMP/scratch" EA_PUSH_BASE="main" "$@"
}
adv() { bash "$P/scripts/codex-adversary.sh" "$@"; }

echo "== passes the pinned worktree, base and charge"
out="$(run bash "$P/scripts/codex-adversary.sh" "$TMP/scratch/adversary.md" 2>/dev/null)"; rc=$?
eq "exit 0 when delegate succeeds" 0 "$rc"
eq "delegate's report is printed" "challenge: none survived" "$out"
eq "review of the env worktree against origin/<EA_PUSH_BASE>, prompt on stdin" \
  "review --cwd $TMP/wt --base origin/main -" "$(cat "$DLOG" 2>/dev/null)"
grep -q '^You are the adversary in a review' "$DSTDIN" && ok "the charge leads the prompt" || bad "charge missing"
grep -q '^name: adversarial-reviewer' "$DSTDIN" && bad "frontmatter leaked into the prompt" || ok "frontmatter stripped"
eq "the material follows the marker" "Ticket BILL-1: reject empty names." \
  "$(awk 'f { print; exit } $0 == "=== MATERIAL ===" { f = 1 }' "$DSTDIN")"

echo "== passes delegate's failure through"
run env FAKE_RC=5 bash "$P/scripts/codex-adversary.sh" "$TMP/scratch/adversary.md" >/dev/null 2>&1
eq "delegate exit 5 is returned" 5 "$?"

echo "== refusals never reach delegate"
refused() {  # refused <name> <expected stderr fragment> <cmd...>
  local name="$1" want="$2" err; shift 2
  err="$("$@" 2>&1 >/dev/null)"; local rc=$?
  eq "$name: exit 2" 2 "$rc"
  case "$err" in *"$want"*) ok "$name: says why" ;; *) bad "$name: stderr [$err]" ;; esac
  [ -e "$DLOG" ] && bad "$name: delegate ran" || ok "$name: delegate not run"
}
printf 'x\n' > "$TMP/elsewhere/secret.txt"
refused "material outside the scratchpad" "must be directly in" run bash "$P/scripts/codex-adversary.sh" "$TMP/elsewhere/secret.txt"
mkdir -p "$TMP/scratch/sub"; printf 'x\n' > "$TMP/scratch/sub/a.md"
refused "material in a scratchpad subfolder" "must be directly in" run bash "$P/scripts/codex-adversary.sh" "$TMP/scratch/sub/a.md"
ln -sf "$TMP/elsewhere/secret.txt" "$TMP/scratch/link.md"
refused "symlinked material" "regular file" run bash "$P/scripts/codex-adversary.sh" "$TMP/scratch/link.md"
refused "material that does not exist" "regular file" run bash "$P/scripts/codex-adversary.sh" "$TMP/scratch/none.md"
head -c 200001 /dev/zero | tr '\0' a > "$TMP/scratch/big.md"
refused "oversized material" "over 200000 bytes" run bash "$P/scripts/codex-adversary.sh" "$TMP/scratch/big.md"
refused "two arguments" "usage" run bash "$P/scripts/codex-adversary.sh" "$TMP/scratch/adversary.md" extra
rm -f "$DLOG"
refused "outside a confined run" "not inside a confined implementation run" \
  env -u EA_WORKTREE -u EA_SCRATCH -u EA_PUSH_BASE bash "$P/scripts/codex-adversary.sh" "$TMP/scratch/adversary.md"

echo "== a hung review is cut off"
cat > "$P/scripts/delegate.sh" <<'EOF'
#!/bin/bash
cat > /dev/null; exec sleep 30
EOF
run env EA_ADVERSARY_TIMEOUT=1 bash "$P/scripts/codex-adversary.sh" "$TMP/scratch/adversary.md" >/dev/null 2>&1
eq "timeout exits 124" 124 "$?"

echo
echo "Passed: $PASS  Failed: $FAIL"
[ "$FAIL" -eq 0 ]
