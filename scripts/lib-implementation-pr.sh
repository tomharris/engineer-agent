# GitHub autopilot only. The controller owns completion. IMPL_* is scoped to
# autopilot_implement so the watchdog trap can use the same evidence as normal exit.
implementation_start() {
  local item="$1" project="$2" path="$3" wt="$4" common job EA_JOBS_CFG=""
  job="$(autopilot_pipeline_job "$item")" || return 1
  jobs_cfg_load
  [ "${job%.*}" = "$project" ] || return 1
  IMPL_REPO="$(git -C "$path" config --get remote.origin.url | sed -E 's#^(git@[^:]+:|https?://[^/]+/|ssh://[^/]+/)##; s#\.git$##' | tr '[:upper:]' '[:lower:]')" || return 1
  [[ "$IMPL_REPO" =~ ^[a-z0-9._-]+/[a-z0-9._-]+$ ]] && _ar_member "$IMPL_REPO" "$(gr_project_repos "$project")" 0 || return 1
  if [ -s "$PR_PIPELINE_DIR/${item%.md}/feedback_repo" ]; then
    [ "$(cat "$PR_PIPELINE_DIR/${item%.md}/feedback_repo")" = "$IMPL_REPO" ] || return 1
  fi
  common="$(repo_common_dir "$path")" || return 1
  IMPL_ADMIN="$(worktree_admin "$common" "$(cd "$wt" && pwd -P)")" || return 1
  IMPL_START="$(git --git-dir="$IMPL_ADMIN" rev-parse HEAD)" || return 1
  [[ "$IMPL_START" =~ ^[0-9a-f]{40}$ ]] || return 1
  IMPL_PREFIX="$(_arc agent.branch_prefix)"
  IMPL_PATH="$path"
  IMPL_BASE="$WT_BASE"
  IMPL_REFS="$(implementation_refs)" || IMPL_REFS=""
  IMPL_ACTIVE=1
}

# Return 1 only for a clean, unchanged checkout with no completion report.
# All uncertain outcomes retain the claim and worktree (rc 4).
implementation_verify() {
  local item="$1" d="${PR_PIPELINE_DIR}/${1%.md}" head branch row mode expected pr issue status
  local completed="${AGENT_DIR}/queue/completed/$1"
  IMPL_REASON="cannot inspect the worker report or checkout"
  mkdir -p "$d" || return 4
  if [ -e "$completed" ]; then
    mv "$completed" "$d/worker-report.md" || return 4
  fi
  head="$(git --git-dir="$IMPL_ADMIN" rev-parse HEAD)" || return 4
  [[ "$head" =~ ^[0-9a-f]{40}$ ]] || return 4
  status="$(git --git-dir="$IMPL_ADMIN" --work-tree="$IMPL_WT" -c core.fsmonitor=false status --porcelain --ignore-submodules=all)" || return 4
  IMPL_REASON="uncommitted work remains"
  [ -z "$status" ] || return 4
  if [ -e "$d/disposition" ]; then
    IMPL_REASON="blocked report conflicts with implementation evidence"
    [ "$head" = "$IMPL_START" ] && [ ! -e "$d/worker-report.md" ] || return 4
    implementation_block "$item"; return $?
  fi
  if [ "$head" = "$IMPL_START" ]; then
    IMPL_REASON="worker reported completion without a new commit"
    [ ! -e "$d/worker-report.md" ] || return 4
    return 1
  fi
  IMPL_REASON="unexpected implementation branch or feedback target"
  branch="$(git --git-dir="$IMPL_ADMIN" symbolic-ref --quiet --short HEAD)" || return 4
  [[ "$branch" =~ ^[A-Za-z0-9._/-]+$ && "$branch" = "${IMPL_PREFIX:-engineer-agent}/"?* ]] || return 4
  if [ -e "$d/feedback_branch" ]; then
    row="$(feedback_branch_row "$item")" || return 4
    IFS='|' read -r mode expected pr issue <<< "$row"
    [ "$branch" = "$expected" ] && [ "$issue" = "$IMPL_GH_KEY" ] || return 4
    if [ "$mode" = reuse ]; then
      [ "$(cat "$d/feedback_repo" 2>/dev/null)" = "$IMPL_REPO" ] || return 4
    fi
  else
    [[ "$branch" = "${IMPL_PREFIX:-engineer-agent}/issue-${IMPL_GH_KEY##*#}-"?* ]] || return 4
  fi
  if recovery_enabled && [ -e "$d/recovery" ]; then
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$IMPL_REPO" "$IMPL_BASE" "$branch" "$head" "${mode:-new}" "${pr:--}" > "$d/candidate.tmp" &&
      mv "$d/candidate.tmp" "$d/candidate" || return 4
  fi
  implementation_confirm "$item" "$branch" "$head" "${mode:-new}" "${pr:-}"
}

implementation_confirm() {
  local item="$1" branch="$2" head="$3" mode="$4" pr="$5" pulls number d="${PR_PIPELINE_DIR}/${1%.md}"
  local completed="${AGENT_DIR}/queue/completed/$1" draft="${AGENT_DIR}/queue/drafts/$1"
  # One REST snapshot supplies both the pushed SHA and PR identity. Two
  # results suffice to detect ambiguity. A reused PR was linked at selection.
  IMPL_REASON="GitHub PR lookup failed for $IMPL_REPO/$branch"
  pulls="$(with_timeout 30 gh api "repos/$IMPL_REPO/pulls?state=open&head=${IMPL_REPO%/*}:$branch&per_page=2" 2>>"$LOG_FILE")" || return 4
  IMPL_REASON="expected one open PR for $IMPL_GH_KEY from $IMPL_REPO/$branch at $head into $IMPL_BASE"
  number="$(printf '%s' "$pulls" | jq -er --arg repo "$IMPL_REPO" --arg base "$IMPL_BASE" \
    --arg branch "$branch" --arg sha "$head" --arg key "$IMPL_GH_KEY" --arg mode "${mode:-new}" --arg pr "${pr:-}" '
    select(type == "array" and length == 1) | .[0]
    | select(.state == "open" and (.base.repo.full_name | ascii_downcase) == $repo
      and (.head.repo.full_name | ascii_downcase) == $repo and .base.ref == $base
      and .head.ref == $branch and .head.sha == $sha)
    | select(if $mode == "reuse" then (.number | tostring) == $pr
      else (.body // "" | split("\n") | any(ascii_downcase | rtrimstr("\r") == ("closes: " + ($key | ascii_downcase)))) end)
    | .number' 2>>"$LOG_FILE")" || return 4
  [[ "$number" =~ ^[1-9][0-9]*$ ]] || return 4
  IMPL_REASON="cannot persist verified completion"
  printf '%s\n' "$branch" > "$d/branch" &&
    printf '%s\t%s\t%s\t%s\n' "$IMPL_REPO" "$number" "$IMPL_BASE" "$head" > "$d/verified-pr" &&
    cp "$draft" "$d/completion.tmp" &&
    fm_set "$d/completion.tmp" status completed &&
    printf '\nVerified PR https://github.com/%s/pull/%s at %s\n' "$IMPL_REPO" "$number" "$head" >> "$d/completion.tmp" &&
    mv "$d/completion.tmp" "$completed" || return 4
  IMPL_VERIFIED="$head"
  workflow_event "$item" verified_pr "$head"
  log "verified ${IMPL_REPO}#${number} at ${head} for ${item}"
}

implementation_finish() {
  local rc=0 IMPL_REASON=""
  implementation_verify "$1" || rc=$?
  if [ "$rc" = 4 ]; then
    workflow_event "$1" unverified
    log "WARN: cannot verify PR for $1 ($IMPL_REASON); retaining claim and worktree $IMPL_WT"
    if recovery_enabled && [ -e "$PR_PIPELINE_DIR/${1%.md}/recovery" ]; then
      recovery_defer "$PR_PIPELINE_DIR/${1%.md}" 0 - claim || return 4
    fi
    inflight_end "$1"
    printf '%s\n' "$IMPL_WT" > "$PR_PIPELINE_DIR/${1%.md}/needs-reconciliation"
  fi
  IMPL_ACTIVE=0
  return "$rc"
}

implementation_refs() {
  set -o pipefail
  with_timeout 30 git -C "$IMPL_PATH" ls-remote origin "refs/heads/${IMPL_PREFIX:-engineer-agent}/*" "refs/pull/*/head" |
    LC_ALL=C sort | shasum -a 256 | cut -d' ' -f1
}

implementation_block() {
  local item="$1" d="$PR_PIPELINE_DIR/${1%.md}" dir="$EA_AGENT_DIR/state/blocked" job file digest refs
  IMPL_REASON="cannot confirm unchanged remote branches or claim ownership"
  [ -n "$IMPL_REFS" ] && refs="$(implementation_refs)" && [ "$refs" = "$IMPL_REFS" ] &&
    _autopilot_claim_cmd observe "$item" || return 4
  IMPL_REASON="cannot persist worker disposition"
  job="$(autopilot_lookup "$item" | cut -f1)" || return 4
  digest="$(cat "$d/inputs")" || return 4
  [[ "$digest" =~ ^[a-f0-9]{64}$ ]] || return 4
  file="$dir/$job-${IMPL_GH_KEY/\//_}.json"
  mkdir -p "$dir" || return 4
  jq -ces --arg digest "$digest" --arg item "$item" '
    def short: type=="string" and length>0 and length<=256 and (test("[[:cntrl:]]")|not);
    def entries: type=="array" and length>0 and length<=8 and all(.[]; short);
    select(length==1) | .[0] |
    select((.reason | IN("clarification","dependency","manual","satisfied"))
      and (.input | short) and (.unmet | entries) and (.evidence | entries)) |
    {reason,input,unmet,evidence,$digest,$item}' "$d/disposition" > "$d/blocked.tmp" &&
    mv "$d/blocked.tmp" "$file" && touch "$d/blocked" || return 4
  return 1
}
