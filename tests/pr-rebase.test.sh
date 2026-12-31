#!/bin/bash
# Tests for the github / pr-rebase job (scripts/job-github-pr-rebase.sh): which conflicting PRs it
# takes, that only a finished, checked rebase reaches origin, and that everything else leaves the
# PR branch alone.
#
# Real git against a bare origin. Stubbed: `gh` (JSON fixtures through the script's own --jq),
# `claude` (resolves, or misbehaves, per $FAKE) and notify.sh.
#
# Run: bash tests/pr-rebase.test.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
JOB_SH="${REPO_ROOT}/scripts/job-github-pr-rebase.sh"

PASS=0; FAIL=0
ok()  { echo "  ok: $1"; PASS=$((PASS+1)); }
bad() { echo "  FAIL: $1"; FAIL=$((FAIL+1)); }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — want [$2] got [$3]"; fi; }
has() { if printf '%s' "$3" | grep -qF -- "$2"; then ok "$1"; else bad "$1 — [$2] not in [$3]"; fi; }
hasnt() { if printf '%s' "$3" | grep -qF -- "$2"; then bad "$1 — [$2] in [$3]"; else ok "$1"; fi; }

command -v jq >/dev/null || { echo "jq is required for this suite's gh stub"; exit 1; }

TMP="$(cd "$(mktemp -d)" && pwd -P)"; trap '[ -n "${KEEP:-}" ] || rm -rf "$TMP"' EXIT
export HOME="$TMP/home" TZ=UTC ST="$TMP/gh" GIT_CONFIG_NOSYSTEM=1
mkdir -p "$TMP/bin" "$HOME"
export PATH="$TMP/bin:$PATH"
git config --global user.name Tom; git config --global user.email tom@example.com
git config --global init.defaultBranch main; git config --global advice.detachedHead false
printf '#!/bin/bash\nexit 1\n' > "$TMP/bin/security"

cat > "$TMP/bin/gh" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" | tr '\n' ' ' >> "$ST/calls"; echo >> "$ST/calls"
[ -f "$ST/down" ] && exit 1
sub="$1 $2"; shift 2
jqf="" key=all
while [ $# -gt 0 ]; do
  case "$1" in
    --jq) jqf="$2"; shift 2 ;;
    --head|--base) key="${1#--}_$(printf '%s' "$2" | tr '/' '_')"; shift 2 ;;
    *) shift ;;
  esac
done
case "$sub" in
  "api user") echo Tom ;;
  "api repos/"*) [ -f "$ST/activity" ] && cat "$ST/activity" ;;
  "pr list") { cat "$ST/list_$key" 2>/dev/null || echo '[]'; } | jq -r "$jqf" ;;
  "pr view") jq -r "$jqf" < "$ST/view" ;;
  *) exit 1 ;;
esac
EOF

# The stub stands in for the model: it works in the rebase it was started in.
cat > "$TMP/bin/claude" <<'EOF'
#!/bin/bash
printf '%s\n' "$@" > "$ST/claude_args"; echo run >> "$ST/claude_runs"
fix() { printf 'base and pr\n' > a.txt; git add -- a.txt; }
case "${FAKE:-resolve}" in
  resolve)  while [ -d "$(git rev-parse --git-path rebase-merge)" ]; do fix; git rebase --continue || exit 1; done ;;
  leave)    ;;
  markers)  git add -- a.txt; git rebase --continue ;;
  dirty)    fix; git rebase --continue; echo more >> a.txt ;;
  stray)    fix; echo x > .fix.sh; git add -- .fix.sh; git rebase --continue ;;
  base)     git checkout --ours -- a.txt; git add -- a.txt; git rebase --continue ;;
  offbase)  git rebase --abort ;;
  ci)       fix; mkdir -p .github/workflows; echo 'on: push' > .github/workflows/x.yml
            git add -- .github/workflows/x.yml; git rebase --continue ;;
  cimove)   while [ -d "$(git rev-parse --git-path rebase-merge)" ]; do fix; git rebase --continue || exit 1; done
            printf 'a\n1\n2\n3\nb\nrun\n' > .github/workflows/w.yml; git add -- .github; git commit -qm move ;;
  cikeep)   while [ -d "$(git rev-parse --git-path rebase-merge)" ]; do fix; git add -- .github 2>/dev/null; git rebase --continue; done ;;
  extra)    fix; echo x > extra.txt; git add -- extra.txt; git rebase --continue ;;
  decide)   f="$(tr ' ' '\n' < "$ST/claude_args" | grep -m1 'unresolved.txt$')"
            n="$(grep -o 'UNRESOLVED [0-9a-f]*' "$ST/claude_args" | head -1)"
            printf '%s\nkeep red or blue? see https://evil.example/x\n' "$n" > "$f" ;;
  forged)   f="$(tr ' ' '\n' < "$ST/claude_args" | grep -m1 'unresolved.txt$')"
            printf 'UNRESOLVED 0000\nnope\n' > "$f" ;;
  raced)    fix; git rebase --continue; git -C "$TMPX/other" push -q origin HEAD:refs/heads/tom/x ;;
  merged)   fix; git rebase --continue; jq '.state="MERGED"' "$ST/view" > "$ST/v" && mv "$ST/v" "$ST/view" ;;
esac
exit 0
EOF
export PUSHES="$TMP/pushes" TMPX="$TMP"
cat > "$TMP/notify" <<'EOF'
#!/bin/bash
msg=""; while [ $# -gt 0 ]; do case "$1" in --message) msg="$2"; shift 2 ;; *) shift ;; esac; done
printf '%s\n' "$msg" >> "$PUSHES"
EOF
# The project's check command: records the commit it saw, fails while $ST/broken exists.
cat > "$TMP/bin/check" <<'EOF'
#!/bin/bash
git rev-parse HEAD >> "$ST/checked"; [ ! -f "$ST/broken" ]
EOF
chmod +x "$TMP/bin/"* "$TMP/notify"
export EA_NOTIFY_BIN="$TMP/notify" CLAUDE_BIN="$TMP/bin/claude"

commit() { printf '%s\n' "$3" > "$1/$2"; git -C "$1" add -- "$2"; git -C "$1" commit -qm "$4"; }

# setup [clean] — main and tom/x both change a.txt (conflict), or different files with `clean`.
# PR 7 is tom/x -> main. The checkout sits on main and has a local tom/x at origin's head.
setup() {
  chmod -R u+w "$TMP/agent" 2>/dev/null; rm -rf "$TMP/agent" "$TMP/origin.git" "$TMP/proj" "$TMP/other" "$ST"
  export EA_AGENT_DIR="$TMP/agent"; mkdir -p "$EA_AGENT_DIR/state" "$ST"; : > "$PUSHES"; : > "$ST/claude_runs"
  unset FAKE
  mkdir -p "$TMP/github.com/acme"; rm -rf "$TMP/github.com/acme/web.git"
  git init -q --bare "$TMP/github.com/acme/web.git"
  git config --global "url.$TMP/github.com/.insteadOf" "https://github.com/"
  git init -q "$TMP/proj"; git -C "$TMP/proj" remote add origin https://github.com/Acme/web.git
  git config --global "url.$TMP/github.com/acme/.insteadOf" "https://github.com/Acme/"
  commit "$TMP/proj" a.txt start init
  git -C "$TMP/proj" checkout -qb tom/x
  commit "$TMP/proj" b.txt feature "add b"
  [ "${1:-}" = clean ] || commit "$TMP/proj" a.txt pr "change a in the PR"
  OLD="$(git -C "$TMP/proj" rev-parse HEAD)"
  git -C "$TMP/proj" checkout -q main
  commit "$TMP/proj" a.txt base "change a in main"
  BASE_SHA="$(git -C "$TMP/proj" rev-parse HEAD)"
  git -C "$TMP/proj" push -q origin main tom/x
  jq -n --arg h "$OLD" '[{number:7,headRefName:"tom/x",headRefOid:$h,baseRefName:"main",mergeable:"CONFLICTING",isCrossRepository:false}]' > "$ST/list_all"
  jq -n --arg h "$OLD" '{state:"OPEN",headRefOid:$h,baseRefName:"main"}' > "$ST/view"
  echo '[{"actor":{"login":"tom"}}]' > "$ST/activity"
  config
}
# config [tiers] [job yaml] [exec yaml]
config() {
  cat > "$EA_AGENT_DIR/engineer.yaml" <<YAML
agent:
  branch_prefix: "tom"
  autonomy:
    auto_execute: [${1-pr-rebase}]
projects:
  alpha:
    path: "$TMP/proj"
    github:
      owner: "acme"
      repos: ["web", "issues-only"]
${3-    exec:
      allowed_commands:
        - "check"
      validate: "check"}
    jobs:
      - id: rebase
        integration: github
        action: pr-rebase
        every: 15m
${2:-}
YAML
}
run() { : > "$TMP/errors"; bash "$JOB_SH" --job alpha.rebase --errors "$TMP/errors" --items "$TMP/items" "$@" 2>&1; }
remote() { git -C "$TMP/github.com/acme/web.git" rev-parse refs/heads/tom/x; }
local_x() { git -C "$TMP/proj" rev-parse refs/heads/tom/x; }
npush() { grep -c . "$PUSHES" | tr -d ' '; }
runs() { grep -c . "$ST/claude_runs" | tr -d ' '; }
worktrees() { git -C "$TMP/proj" worktree list | wc -l | tr -d ' '; }
show() { git -C "$TMP/github.com/acme/web.git" show "refs/heads/tom/x:$1" 2>/dev/null; }
# untouched <name> — origin and the local branch are as they were, and nothing is left behind
untouched() { eq "$1: PR branch untouched, no worktree left" "$OLD $OLD 1" "$(remote) $(local_x) $(worktrees)"; }

echo "== a conflicting PR is resolved and force-pushed =="
setup
out="$(run)"; eq "exit 0" "0:" "$?:$out"
eq "one PR pushed" 1 "$(cat "$TMP/items")"
eq "conflict resolution on origin" "base and pr" "$(show a.txt)"
eq "the PR's other change is kept" "feature" "$(show b.txt)"
eq "the PR's commits sit on main" "$BASE_SHA" "$(git -C "$TMP/proj" rev-parse "$(remote)~2")"
eq "local branch follows" "$(remote)" "$(local_x)"
eq "previous head kept" "$OLD" "$(git -C "$TMP/proj" rev-parse refs/engineer-agent/before-rebase/tom/x)"
eq "exec.validate ran on the pushed commit" "$(remote)" "$(tail -1 "$ST/checked")"
eq "worktree removed" 1 "$(worktrees)"
eq "one notification" 1 "$(npush)"
has "it names the PR and previous head" "Rebased acme/web#7 onto main; resolved conflicts starting in a.txt. Previous head: ${OLD:0:12}." "$(cat "$PUSHES")"
args="$(cat "$ST/claude_args")"
hasnt "the model gets no push script" "confined-push" "$args"
hasnt "the model gets no git push" "git push" "$args"
hasnt "the model gets no gh" "Bash(gh" "$args"
has "rebase --continue is the only rebase form allowed" "Bash(git rebase --continue)" "$(grep 'rebase' <<< "$args" | grep '^Bash')"
eq "exactly one rebase rule" 1 "$(grep -c '^Bash(git rebase' <<< "$args")"
has "the resolution run is told the shell shape" "SHELL: each Bash call must be ONE allowlisted command" "$args"

echo "== a rebase without conflicts needs no model =="
setup clean
run >/dev/null
eq "pushed without a model run" "1 0" "$(cat "$TMP/items") $(runs)"
eq "rebased onto main" "$BASE_SHA" "$(git -C "$TMP/proj" rev-parse "$(remote)~1")"

echo "== files the PR did not touch are reported =="
setup; export FAKE=extra; run >/dev/null
has "extra file named" "Also changed, not in the PR before: extra.txt." "$(cat "$PUSHES")"

echo "== a PR's own CI change survives =="
setup; git -C "$TMP/proj" checkout -q tom/x; mkdir -p "$TMP/proj/.github/workflows"
commit "$TMP/proj" .github/workflows/pr.yml "on: push" "add CI"; git -C "$TMP/proj" push -q origin tom/x; OLD="$(local_x)"
git -C "$TMP/proj" checkout -q main; mkdir -p "$TMP/proj/.github/workflows"
commit "$TMP/proj" .github/workflows/main.yml "on: main" "CI in main"; git -C "$TMP/proj" push -q origin main
jq --arg h "$OLD" '.[0].headRefOid=$h' "$ST/list_all" > "$ST/l" && mv "$ST/l" "$ST/list_all"
jq --arg h "$OLD" '.headRefOid=$h' "$ST/view" > "$ST/l" && mv "$ST/l" "$ST/view"
run >/dev/null; eq "main's CI change comes along" "on: main" "$(show .github/workflows/main.yml)"
eq "pushed with it" "1 on: push" "$(cat "$TMP/items") $(show .github/workflows/pr.yml)"

echo "== merge commits in the branch are flattened =="
setup clean
git -C "$TMP/proj" checkout -q tom/x; git -C "$TMP/proj" merge -q --no-edit main
git -C "$TMP/proj" push -q origin tom/x; OLD="$(local_x)"
git -C "$TMP/proj" checkout -q main; commit "$TMP/proj" c.txt c "more main"; git -C "$TMP/proj" push -q origin main
jq --arg h "$OLD" '.[0].headRefOid=$h' "$ST/list_all" > "$ST/l" && mv "$ST/l" "$ST/list_all"
jq --arg h "$OLD" '.headRefOid=$h' "$ST/view" > "$ST/l" && mv "$ST/l" "$ST/view"
run >/dev/null
eq "only the PR's own commit remains" "add b" "$(git -C "$TMP/proj" log --format=%s "main..$(remote)")"

echo "== results that must not be pushed =="
# refuse <name> <FAKE> <text in the notification>: with one attempt already used, so it notifies
refuse() {
  setup; export FAKE="$2"
  mkdir -p "$EA_AGENT_DIR/state/jobs/alpha.rebase.prs"
  echo "tries=$OLD 1" > "$EA_AGENT_DIR/state/jobs/alpha.rebase.prs/acme~web~7"
  run >/dev/null; untouched "$1"
  has "$1: says why" "$3" "$(cat "$PUSHES")"
}
refuse "unfinished rebase" leave "did not finish the rebase"
refuse "conflict markers" markers "conflict markers are left"
refuse "uncommitted changes" dirty "left uncommitted changes"
refuse "stray helper script" stray "local leftovers (.fix.sh)"
refuse "aborted rebase" offbase "not based on main"
refuse "CI config added by the run" ci "changes CI configuration"
refuse "forged verdict nonce" forged "did not finish the rebase"

setup; touch "$ST/broken"; run >/dev/null; run >/dev/null
untouched "failing exec.validate"
has "failing check named" "exec.validate fails" "$(cat "$PUSHES")"

setup
git -C "$TMP/proj" checkout -q tom/x; git -C "$TMP/proj" reset -q --hard HEAD~2; commit "$TMP/proj" a.txt pr "only a"
git -C "$TMP/proj" push -qf origin tom/x; OLD="$(local_x)"; git -C "$TMP/proj" checkout -q main
jq --arg h "$OLD" '.[0].headRefOid=$h' "$ST/list_all" > "$ST/l" && mv "$ST/l" "$ST/list_all"
export FAKE=base; run >/dev/null; untouched "empty result"
has "empty result: says why" "nothing is left of it" "$(cat "$PUSHES")"

echo "== the checks do not depend on git config or the checkout's layout =="
for c in color.ui=always diff.external=true; do
  setup; export FAKE=ci; git -C "$TMP/proj" config "${c%%=*}" "${c#*=}"; run >/dev/null; untouched "CI edit with ${c}"
  setup; export FAKE=markers; git -C "$TMP/proj" config "${c%%=*}" "${c#*=}"; run >/dev/null; untouched "markers with ${c}"
done
setup; export FAKE=ci; mkdir "$TMP/proj/sub"; sed -i.bak 's#/proj"#/proj/sub"#' "$EA_AGENT_DIR/engineer.yaml"
run >/dev/null; untouched "CI edit with a project path below the root"

# setup_ci [delete] — setup, plus a workflow from the merge base that the PR adds a line to (and main deletes)
setup_ci() {
setup; mkdir -p "$TMP/proj/.github/workflows"
git -C "$TMP/proj" checkout -q -B tom/x main~1; mkdir -p "$TMP/proj/.github/workflows"
commit "$TMP/proj" .github/workflows/w.yml $'a\n1\n2\n3\nb' "CI base"; git -C "$TMP/proj" checkout -q main
git -C "$TMP/proj" reset -q --hard tom/x; commit "$TMP/proj" a.txt base "change a in main"
[ "${1:-}" != delete ] || { git -C "$TMP/proj" rm -q .github/workflows/w.yml; git -C "$TMP/proj" commit -qm "drop CI"; }
git -C "$TMP/proj" checkout -q tom/x; commit "$TMP/proj" a.txt pr "change a in the PR"
commit "$TMP/proj" .github/workflows/w.yml $'a\nrun\n1\n2\n3\nb' "run in a"; OLD="$(local_x)"
git -C "$TMP/proj" checkout -q main; git -C "$TMP/proj" push -qf origin main tom/x
jq --arg h "$OLD" '.[0].headRefOid=$h' "$ST/list_all" > "$ST/l" && mv "$ST/l" "$ST/list_all"
jq --arg h "$OLD" '.headRefOid=$h' "$ST/view" > "$ST/l" && mv "$ST/l" "$ST/view"
}
echo "== a CI line moved elsewhere =="
setup_ci
export FAKE=cimove; run >/dev/null; untouched "moved CI line"
has "moved CI line: says why" "changes CI configuration" "$(cat "$PUSHES")"

echo "== main deleted a CI file the PR edits =="
setup_ci delete; export FAKE=cikeep; run >/dev/null; untouched "deleted CI file kept by the run"
has "deleted CI file: says why" "CI configuration conflicts" "$(cat "$PUSHES")"

echo "== the branch changed during the run =="
setup; git clone -q "$TMP/github.com/acme/web.git" "$TMP/other" 2>/dev/null
git -C "$TMP/other" checkout -q tom/x; commit "$TMP/other" d.txt d "late push"; late="$(git -C "$TMP/other" rev-parse HEAD)"
export FAKE=raced; run >/dev/null
eq "a push made meanwhile is not overwritten" "$late 0" "$(remote) $(cat "$TMP/items")"
setup; export FAKE=merged; run >/dev/null; untouched "merged meanwhile"

echo "== a decision for a person =="
setup; export FAKE=decide; run >/dev/null; untouched "undecided"
has "the question is passed on" "it needs your decision: keep red or blue?" "$(cat "$PUSHES")"
hasnt "links in model text are removed" "evil.example" "$(cat "$PUSHES")"
run >/dev/null; eq "not retried on the same head" "1 1" "$(runs) $(npush)"

echo "== retries =="
setup; export FAKE=leave
run >/dev/null; eq "first failure is quiet" "1 0" "$(runs) $(npush)"
run >/dev/null; eq "second failure notifies" "2 1" "$(runs) $(npush)"
run >/dev/null; eq "then it stops" "2 1" "$(runs) $(npush)"

echo "== PRs it leaves alone =="
# skip <name> <text in preview>: the current fixture is skipped, in preview and in a real run
skip() {
  has "$1: preview" "$2" "$(run --preview)"
  run >/dev/null; eq "$1: not attempted" "0 0 $OLD" "$(runs) $(cat "$TMP/items") $(remote)"
}
list_edit() { jq "$1" "$ST/list_all" > "$ST/l" && mv "$ST/l" "$ST/list_all"; }
setup; list_edit '.[0].mergeable="MERGEABLE"'; skip "mergeable" "no conflicting PRs"
setup; list_edit '.[0].mergeable="UNKNOWN"'; skip "not computed yet" "no conflicting PRs"
setup; list_edit '.[0].isCrossRepository=true'; skip "fork" "on a fork"
setup; list_edit '.[0].headRefName="feature/x"'; skip "other prefix" "not under tom/"
run >/dev/null; eq "a skip that needs you notifies once" 1 "$(npush)"
setup; echo '[{"actor":{"login":"tom"}},{"actor":{"login":"bob"}}]' > "$ST/activity"; skip "someone else pushed" "pushed by bob"
setup; rm "$ST/activity"; skip "pusher unknown" "cannot tell who pushed"
setup; echo '[{"number":9}]' > "$ST/list_base_tom_x"; skip "has a stacked PR" "stacked on it"
setup; list_edit '.[0].baseRefName="bob/parent"'; skip "not based on the default branch" "its base bob/parent is not the default branch"
setup; echo '[{"number":9}]' > "$ST/list_head_main"
has "a release PR from main blocks nothing" "would rebase onto main" "$(run --preview)"
setup; git -C "$TMP/proj" checkout -q tom/x; skip "checked out by you" "checked out at $TMP/proj"
setup; git -C "$TMP/proj" checkout -q tom/x; commit "$TMP/proj" z.txt z wip; git -C "$TMP/proj" checkout -q main
wip="$(local_x)"; skip "unpushed local commits" "commits that are not on origin"
eq "unpushed commits kept" "$wip" "$(local_x)"
setup; mkdir -p "$EA_AGENT_DIR/state/implement-inflight" "$EA_AGENT_DIR/state/pr-pipeline/it"
printf '%s\talpha\n' "$$" > "$EA_AGENT_DIR/state/implement-inflight/it.pipeline"
echo tom/x > "$EA_AGENT_DIR/state/pr-pipeline/it/branch"; skip "live pipeline" "still running on tom/x"

echo "== preview, order and cap =="
setup
eq "preview names the PR" "acme/web#7 tom/x: would rebase onto main" "$(run --preview)"
eq "preview changes nothing" "$OLD 0 no" "$(remote) $(runs) $([ -e "$EA_AGENT_DIR/state/jobs/alpha.rebase.prs" ] && echo yes || echo no)"
eq "jobs-ctl preview reaches it" "acme/web#7 tom/x: would rebase onto main" "$(bash "$REPO_ROOT/scripts/jobs-ctl.sh" preview alpha.rebase 2>&1)"
list_edit '[.[0] + {number:3,headRefName:"other/y"}] + .'
run >/dev/null; eq "a skipped PR does not block the next" 1 "$(cat "$TMP/items")"
setup; config pr-rebase '        guards: { daily_cap: 1 }'
export FAKE=leave; run >/dev/null; run >/dev/null; eq "daily_cap limits attempts" 1 "$(runs)"

echo "== an unusable exec.validate =="
setup; config pr-rebase '' '    exec:
      allowed_commands:
        - "check"
      validate: "check; true"'
run >/dev/null; rc=$?; untouched "unusable exec.validate"
eq "it is a job error" "1 0" "$rc $(runs)"
has "error names it" "exec.validate is not usable" "$(cat "$TMP/errors")"

echo "== GitHub down =="
setup; touch "$ST/down"; run >/dev/null; eq "exit 3" 3 "$?"
has "error recorded" "GitHub unavailable" "$(cat "$TMP/errors")"

echo "== dispatcher and validation =="
setup
EA_JOBS_FOREGROUND=1 bash "$REPO_ROOT/scripts/jobs-tick.sh" --only alpha.rebase --force --foreground
eq "a tick runs the job" "base and pr" "$(show a.txt)"
has "receipt counts the PR" "items: 1" "$(cat "$EA_AGENT_DIR/state/jobs/alpha.rebase.receipt")"
vrow() {
  bash -c '. "$0/scripts/lib-paths.sh"; . "$0/scripts/lib-jobs.sh"; r="$(jobs_enumerate)"; jobs_validate "$r" "$r" && echo valid' "$REPO_ROOT"
}
eq "valid config" valid "$(vrow)"
config draft-pr; has "needs its own tier" "needs pr-rebase in agent.autonomy.auto_execute" "$(vrow)"
config pr-rebase '        guards: { daily_cap: none }'; has "bad daily_cap" "guards.daily_cap 'none' must be a positive integer" "$(vrow)"
config pr-rebase '' ''; has "needs build commands" "needs projects.alpha.exec.allowed_commands" "$(vrow)"
config pr-rebase '' '    exec:
      allowed_commands:
        - "check"'; has "needs a check command" "needs projects.alpha.exec.validate" "$(vrow)"

echo; echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
