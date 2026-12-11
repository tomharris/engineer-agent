#!/bin/bash
# confined-push.sh [--no-verify] [<branch>] — the only push a confined ticket run is allowed.
#
# A `Bash(git push -u origin:*)` rule is a prefix match, so it still admits any refspec and flag
# after it (`HEAD:main --force`, `--delete`). This pushes exactly one local branch to the SAME
# name on origin, only under agent.branch_prefix, never the base branch, never forced: a
# non-fast-forward is refused by git. Exit 2 = refused here; otherwise git's own exit code.
#
# EA_PUSH_BASE, set by the bash that starts a confined run (a job's base_branch, a PR's base), is
# also refused, and is the base the stray-file check diffs against instead of origin/HEAD.
set -uo pipefail

PLUGIN_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
die() { echo "confined-push: $*" >&2; exit 2; }

nv=() br=""
while [ $# -gt 0 ]; do
  case "$1" in
    --no-verify) nv=(--no-verify); shift ;;
    -*) die "unsupported option '$1'" ;;
    *) [ -z "$br" ] || die "one branch only"; br="$1"; shift ;;
  esac
done
if [ -z "$br" ]; then
  br="$(git symbolic-ref --quiet --short HEAD)" || die "detached HEAD; name the branch to push"
fi

prefix="$("${PLUGIN_ROOT}/scripts/ea-config.sh" dump 2>/dev/null | awk -F= '$1=="agent.branch_prefix" {print $2; exit}')"
prefix="${prefix:-engineer-agent}"
[[ "$br" =~ ^[A-Za-z0-9._/-]+$ ]] || die "invalid branch name '${br}'"
case "$br" in "${prefix}/"?*) ;; *) die "'${br}' is not under agent.branch_prefix '${prefix}/'" ;; esac
default="$(git symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null | sed 's@^origin/@@')"
base="${EA_PUSH_BASE:-$default}"
[[ "$base" =~ ^[A-Za-z0-9._/-]*$ ]] && [[ "$base" != *..* ]] || die "invalid EA_PUSH_BASE '${base}'"
for b in "$default" "$base"; do
  [ -z "$b" ] || [ "$br" != "$b" ] || die "refusing to push the base branch"
done
git show-ref --verify --quiet "refs/heads/${br}" || die "no local branch '${br}'"

# Refuse files the branch ADDS vs its base that look like local leftovers swept up by a broad
# `git add` (a root `.cbf.sh` helper once reached a product PR). Narrow on purpose: root-level
# dotfile scripts, merge/editor leftovers, and anything matching an ignore rule (repo .gitignore,
# .git/info/exclude, global excludes). Skipped when the base ref is unknown.
if [ -n "$base" ] && git rev-parse --verify --quiet "refs/remotes/origin/${base}" >/dev/null; then
  added="$(git -c core.quotePath=false diff --name-only --diff-filter=A \
    "refs/remotes/origin/${base}...refs/heads/${br}" 2>/dev/null)"
  stray=""
  if [ -n "$added" ]; then
    while IFS= read -r f; do
      case "$f" in
        */*) ;;
        .*.sh|.*.bash|.*.zsh|.*.py|.*.rb|.*.pl) stray="${stray}  ${f} (root dotfile script)"$'\n'; continue ;;
      esac
      case "${f##*/}" in
        *.orig|*.rej|*.bak|*.swp|*~|.DS_Store) stray="${stray}  ${f} (merge/editor leftover)"$'\n' ;;
      esac
    done <<< "$added"
    while IFS= read -r f; do
      [ -n "$f" ] && stray="${stray}  ${f} (matches an ignore rule)"$'\n'
    done < <(printf '%s\n' "$added" | git check-ignore --no-index --stdin 2>/dev/null)
  fi
  if [ -n "$stray" ]; then
    printf 'confined-push: %s adds files that look like local leftovers, not part of the change:\n%s' "$br" "$stray" >&2
    die "remove them from the branch (git rm --cached -- <path>, then commit) and push again"
  fi
fi

exec git push ${nv[@]+"${nv[@]}"} -u origin "refs/heads/${br}:refs/heads/${br}"
