# lib-stray.sh — stray_kind <path>: why a file a branch adds looks like a local leftover rather than
# part of the change (prints the reason, returns 0), or returns 1. Shared by confined-push.sh and
# delegate-task.sh. Narrow on purpose: root-level dotfile scripts and merge/editor leftovers.
stray_kind() {
  case "$1" in
    */*) ;;
    .*.sh|.*.bash|.*.zsh|.*.py|.*.rb|.*.pl) echo "root dotfile script"; return 0 ;;
  esac
  case "${1##*/}" in
    *.orig|*.rej|*.bak|*.swp|*~|.DS_Store) echo "merge/editor leftover"; return 0 ;;
  esac
  return 1
}

# artifact_path <path> — true for a build or test-run artifact that is never part of a change, even
# when the project ignores none: bytecode and tool caches a run in the worktree leaves behind.
artifact_path() {
  case "/$1" in
    */__pycache__/*|*.pyc|*.pyo|*/.pytest_cache/*|*/.mypy_cache/*|*/.ruff_cache/*) return 0 ;;
  esac
  return 1
}
