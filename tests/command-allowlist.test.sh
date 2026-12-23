#!/bin/bash
# Tests for the allowed-tools frontmatter of commands/*.md: no blanket shell or
# file-write access, and every plugin script a command tells Claude to run is pre-approved in the form it is written.
#
# Run: bash tests/command-allowlist.test.sh
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

PASS=0; FAIL=0
ok()  { echo "  ok: $1"; PASS=$((PASS+1)); }
bad() { echo "  FAIL: $1"; FAIL=$((FAIL+1)); }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — want [$2] got [$3]"; fi; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

frontmatter() { awk '/^---$/ { n++; next } n == 1' "$1"; }
body()        { awk '/^---$/ && n < 2 { n++; next } n >= 2' "$1"; }
bash_rules()  { frontmatter "$1" | sed 's/\\"/'"'"'/g' | grep -oE '"Bash[^"]*"' | tr -d '"'; }

# Rules that approve any command, or any command of an interpreter or of git/gh as a whole.
blanket_rules() {
  bash_rules "$1" | grep -E '^Bash$|^Bash\(((bash|sh|zsh|env|eval|xargs|sudo|python3?|node|git|gh)?[ :]*\*+)\)$'
}

# File-write rules that are not confined to the data directory. Write(path) rules are not valid.
unscoped_writes() {
  frontmatter "$1" | grep -oE '"(Write|Edit|MultiEdit|NotebookEdit)[^"]*"' | tr -d '"' \
    | grep -vE '^Edit\(~/\.local/share/engineer-agent/[a-z]'
}

# Plugin scripts invoked in fenced bash blocks, as "bash <name>" or "<name>".
invoked_scripts() {
  body "$1" | awk '/^ *```bash/ { b = 1; next } /^ *```/ { b = 0 } b' \
    | grep -oE '(bash )?"?\$\{CLAUDE_PLUGIN_ROOT\}/scripts/[a-z0-9-]+\.sh"?' \
    | sed 's|\${CLAUDE_PLUGIN_ROOT}/scripts/||' | sort -u
}

unapproved_scripts() {
  local inv form name
  invoked_scripts "$1" | while IFS= read -r inv; do
    case "$inv" in
      'bash '*) form='bash '; name="${inv#bash }" ;;
      *) form=''; name="$(printf '%s' "$inv" | tr -d '"')" ;;
    esac
    bash_rules "$1" | grep -qF "Bash(${form}\${CLAUDE_PLUGIN_ROOT}/scripts/${name}" || echo "$inv"
  done
}

missing_scripts() {
  local s
  bash_rules "$1" | grep -oE 'scripts/[a-z0-9-]+\.sh' | sort -u | while IFS= read -r s; do
    [ -f "$REPO_ROOT/$s" ] || echo "$s"
  done
}

echo "== the checks catch bad commands"
cat > "$TMP/bad.md" <<'MD'
---
allowed-tools: ["Read", "Write", "Edit(**)", "Edit(~/.local/share/engineer-agent/queue/**)", "Bash", "Bash(*)", "Bash(git:*)", "Bash(gh pr view:*)",
  "Bash(${CLAUDE_PLUGIN_ROOT}/scripts/gone.sh:*)"]
---
```bash
${CLAUDE_PLUGIN_ROOT}/scripts/notify.sh x
bash "${CLAUDE_PLUGIN_ROOT}/scripts/gone.sh" x
```
MD
eq "blanket rules are reported" "Bash Bash(*) Bash(git:*)" "$(blanket_rules "$TMP/bad.md" | paste -sd' ' -)"
eq "unscoped writes are reported" "Write Edit(**)" "$(unscoped_writes "$TMP/bad.md" | paste -sd' ' -)"
eq "unapproved scripts are reported" 'bash "gone.sh",notify.sh' "$(unapproved_scripts "$TMP/bad.md" | LC_ALL=C sort | paste -sd, -)"
eq "rules for absent scripts are reported" "scripts/gone.sh" "$(missing_scripts "$TMP/bad.md")"

for f in "$REPO_ROOT"/commands/*.md; do
  c="$(basename "$f" .md)"
  echo "== $c"
  eq "$c declares Bash rules" yes "$([ -n "$(bash_rules "$f")" ] && echo yes || echo no)"
  eq "$c has no blanket Bash rule" "" "$(blanket_rules "$f")"
  eq "$c writes only under the data directory" "" "$(unscoped_writes "$f")"
  eq "$c pre-approves the scripts it runs" "" "$(unapproved_scripts "$f")"
  eq "$c names only scripts that exist" "" "$(missing_scripts "$f")"
done

echo; echo "passed: $PASS  failed: $FAIL"
[ "$FAIL" -eq 0 ]
