# GitHub dispatch only. The worker owns the reservation across short Python calls.
CAPACITY_TOKEN=""

capacity_cmd() {
  python3 -B "$PLUGIN_ROOT/scripts/workflow_capacity.py" "$EA_AGENT_DIR/state/workflows.db" "$@"
}

# capacity_reserve <job> <issue> [branch] [wait seconds] [start|transfer]
capacity_reserve() {
  local job="$1" key="$2" branch="${3:-}" wait="${4:-0}" action="${5:-start}"
  local slug idx integration kind limit cap repo path prefix pid EA_JOBS_CFG=""
  command -v jobs_enumerate >/dev/null 2>&1 || . "$PLUGIN_ROOT/scripts/lib-jobs.sh"
  jobs_cfg_load || return 1
  IFS='|' read -r slug idx integration kind <<< "$(_job_locate "$job")"
  [ "$integration" = github-issues ] || return 1
  limit="$(yaml_project_scalar "$slug" max_in_flight)"
  cap="$(_jcfg "projects.$slug.job.$idx.max_in_flight")"
  path="$(yaml_project_scalar "$slug" path)"
  repo="$(git -C "$path" config --get remote.origin.url | sed -E 's#^(git@[^:]+:|https?://[^/]+/|ssh://[^/]+/)##; s#\.git$##')" || return 1
  prefix="$(_jcfg agent.branch_prefix)"
  branch="${branch:-${prefix:-engineer-agent}/issue-${key##*#}-}"
  local dest=( "$slug" "$job" "${limit:-1}" "${cap:-1}" "$repo" "$branch" "$kind" "$wait" )
  if [ "$action" = transfer ]; then
    capacity_cmd transfer "$CAPACITY_TOKEN" "${dest[@]}"
  else
    pid="$(self_pid)"
    CAPACITY_TOKEN="$(capacity_cmd start "$pid" "${dest[@]}")"
  fi
}

capacity_release() {
  [ -n "$CAPACITY_TOKEN" ] || return 0
  capacity_cmd release "$CAPACITY_TOKEN" || log "failed to release workflow reservation $CAPACITY_TOKEN"
  CAPACITY_TOKEN=""
}
