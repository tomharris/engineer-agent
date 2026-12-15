#!/bin/bash
# Real linked checkout, local commits, no network or agent.
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
export EA_AGENT_DIR="$tmp" EA_CONFIG_FILE="$tmp/engineer.yaml"
AGENT_DIR="$tmp" LOG_FILE="$tmp/log" PLUGIN_ROOT="$root"
. "$root/scripts/lib-paths.sh"
. "$root/scripts/lib-jobs.sh"
. "$root/scripts/lib-confined-run.sh"
log() { echo "$*" >> "$LOG_FILE"; }
repo="$tmp/repo"
IMPL_WT="$tmp/worktrees/test"
WT_BASE=main
IMPL_GH_KEY=org/issues#12
IMPL_VERIFIED=""
item=test.md
d="$PR_PIPELINE_DIR/test"
mkdir -p "$tmp/queue/"{drafts,completed} "$d"
printf -- '---\nstatus: drafted\n---\n' > "$tmp/queue/drafts/$item"
cat > "$EA_CONFIG_FILE" <<YAML
projects:
  web:
    path: "$repo"
    github:
      owner: org
      repos: ["web"]
YAML
autopilot_record "$item" web.auto ready "$IMPL_GH_KEY" github
git init -q -b main "$repo"
git -C "$repo" config user.email test@example.invalid
git -C "$repo" config user.name Test
git -C "$repo" config commit.gpgsign false
git -C "$repo" remote add origin git@github.com:org/web.git
git -C "$repo" commit -qm initial --allow-empty
git -C "$repo" worktree add -q --detach "$IMPL_WT" main
implementation_start "$item" web "$repo" "$IMPL_WT"
branch=engineer-agent/issue-12-fix
git -C "$IMPL_WT" checkout -qb "$branch"
echo changed > "$IMPL_WT/file"
git -C "$IMPL_WT" add file
git -C "$IMPL_WT" commit -qm change
sha="$(git -C "$IMPL_WT" rev-parse HEAD)"
gh() {
  [ "$*" = "api repos/org/web/pulls?state=open&head=org:$branch&per_page=2" ] || return 1
  [ "$filter" != outage ] || return 1
  jq -n --arg sha "$sha" --arg branch "$branch" '
    [{number:42,state:"open",body:"Closes: org/issues#12\r\nMore",
      head:{sha:$sha,ref:$branch,repo:{full_name:"Org/Web"}},
      base:{ref:"main",repo:{full_name:"org/web"}}}] | '"$filter"
}
autopilot_release() { touch "$tmp/released"; }
pr_pipeline_launch() { echo "$*" >> "$tmp/launched"; }

for filter in outage '[]' '.+.' '.[0].head.sha="wrong"' '.[0].base.ref="other"' \
    '.[0].head.repo.full_name="fork/web"' '.[0].base.repo.full_name="org/api"' \
    '.[0].head.ref="other"' '.[0].body="Closes: org/issues#123"' '.[0].state="closed"'; do
  (
    # Even an existing worker completion must never authorize a pipeline.
    cp "$tmp/queue/drafts/$item" "$tmp/queue/completed/$item"
    rc=0; autopilot_interrupted "$item" || rc=$?
    [ "$rc" = 4 ] && [ -e "$d/needs-reconciliation" ] || exit 1
    [ -e "$tmp/queue/drafts/$item" ] && [ ! -e "$tmp/queue/completed/$item" ] || exit 1
    [ ! -e "$tmp/released" ] && [ ! -e "$tmp/launched" ] || exit 1
    rm "$d/needs-reconciliation" "$d/worker-report.md"
  )
  echo "ok: held $filter"
done
filter=.
echo dirty >> "$IMPL_WT/file"
rc=0; implementation_verify "$item" || rc=$?
[ "$rc" = 4 ]
echo "ok: retain uncommitted work even when the PR matches"
echo changed > "$IMPL_WT/file"

printf 'reuse|%s|41|%s\n' "$branch" "$IMPL_GH_KEY" > "$d/feedback_branch"
echo org/web > "$d/feedback_repo"
rc=0; implementation_verify "$item" || rc=$?
[ "$rc" = 4 ]
echo "ok: feedback cannot complete against a replacement PR"
rm "$d/feedback_branch" "$d/feedback_repo"

autopilot_interrupted "$item"
[ "$(cat "$tmp/launched")" = "$item $sha" ]
[ ! -e "$tmp/released" ]
[ ! -e "$tmp/queue/drafts/$item" ]
grep -q "https://github.com/org/web/pull/42 at $sha" "$tmp/queue/completed/$item"
echo "ok: recovered verified PR without a completion file"
