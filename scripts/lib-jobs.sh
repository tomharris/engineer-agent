#!/bin/bash
# lib-jobs.sh — scheduled jobs: config enumeration, validation, due/window checks, per-job state.
#
# A job is (project, integration, action, every). scripts/jobs-tick.sh runs every minute and asks
# this library which jobs are due; everything a job needs to be safe to run unattended — its lock,
# receipt, failure streak and pause marker — lives under state/jobs/<project>.<id>.*.
#
# Config comes from `ea-config.sh dump` (projects.<slug>.job.<N>.*), which only SHAPES the data.
# Semantic validation is here so the dispatcher, `jobs-ctl.sh list` and `status` agree on which
# jobs are runnable and why the rest are not.
#
# Requires lib-paths.sh (EA_AGENT_DIR).

JOBS_STATE_DIR="${EA_AGENT_DIR}/state/jobs"
JOBS_MIN_EVERY=60
JOBS_DAYS="mon tue wed thu fri sat sun"
# `reactions` (trigger emoji) is specified but not built yet.
JOBS_SLACK_WATCH_SUPPORTED="channels mentions my-threads"

_jobs_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib-assign-rules.sh
. "${_jobs_script_dir}/lib-assign-rules.sh"
# shellcheck source=lib-gh-assign-rules.sh
. "${_jobs_script_dir}/lib-gh-assign-rules.sh"
# shellcheck source=lib-time.sh
. "${_jobs_script_dir}/lib-time.sh"

# jobs_now — epoch; EA_NOW overrides for tests.
jobs_now() { printf '%s' "${EA_NOW:-$(date +%s)}"; }

# _jobs_local <epoch> <fmt> — format an epoch in the MACHINE LOCAL timezone (spec decision).
_jobs_local() {
  if date -d "@$1" +%s >/dev/null 2>&1; then LC_ALL=C date -d "@$1" "+$2"
  else LC_ALL=C date -r "$1" "+$2"; fi
}

# jobs_duration_seconds <5m|30s|2h|1d> — prints seconds, or nothing if malformed.
jobs_duration_seconds() {
  local v="${1:-}" n u
  [[ "$v" =~ ^([0-9]+)([smhd])$ ]] || return 0
  n="${BASH_REMATCH[1]}"; u="${BASH_REMATCH[2]}"
  n=$((10#$n))
  case "$u" in s) echo "$n" ;; m) echo $((n*60)) ;; h) echo $((n*3600)) ;; d) echo $((n*86400)) ;; esac
}

# jobs_autonomy_allows <tier> — rc 0 if the tier is in agent.autonomy.auto_execute (deny-by-default).
jobs_autonomy_allows() {
  jobs_cfg_load
  grep -qxF "agent.autonomy.auto_execute[]=$1" <<< "$EA_JOBS_CFG"
}

jobs_cfg_load() {
  [ -n "${EA_JOBS_CFG:-}" ] && return 0
  EA_JOBS_CFG="$("${_jobs_script_dir}/ea-config.sh" dump 2>/dev/null)"
}
_jcfg()  { awk -F= -v k="$1" '$1==k {sub(/^[^=]*=/,""); gsub(/\|/,"?"); print; exit}' <<< "$EA_JOBS_CFG"; }
_jcfgl() { printf '%s\n' "$EA_JOBS_CFG" | awk -v p="$1[]=" 'index($0,p)==1 {print substr($0,length(p)+1)}' | tr '|' '?' | paste -sd, -; }

JOBS_DEFAULT_WINDOW="agent.jobs.default_window"

# base_branch_valid <name> — rc 0 when <name> is a branch name that is safe to fetch, check out and
# name in a prompt: a narrow charset plus git's ref-format rules, checked in bash so validation does
# not depend on the git binary.
base_branch_valid() {
  [[ "$1" =~ ^[A-Za-z0-9_][A-Za-z0-9._/-]*$ ]] || return 1
  case "$1" in *..*|*//*|*/.*|*/-*|*/|*.|*.lock|*.lock/*|HEAD) return 1 ;; esac
  return 0
}

# jobs_window_source <slug> <idx> — where the job's effective hours/days come from:
#   always   `window: always`, runs around the clock whatever the default says
#   job      its own hours and/or days (the whole default is ignored, not merged field by field)
#   default  agent.jobs.default_window
#   none     no window anywhere
jobs_window_source() {
  local p="projects.$1.job.$2"
  jobs_cfg_load
  if [ "$(_jcfg "${p}.window")" = always ]; then echo always
  elif [ -n "$(_jcfg "${p}.hours")$(_jcfgl "${p}.days")" ]; then echo job
  elif [ -n "$(_ar_children "$JOBS_DEFAULT_WINDOW")" ]; then echo default
  else echo none; fi
}

# jobs_enumerate — one '|'-separated row per configured job (not tab: `read` collapses empty
# tab-separated fields, shifting every column after an unset `hours`):
#   slug idx id integration action every hours days watch supported budget_usd pause_after
# hours/days are the EFFECTIVE window (jobs_window_source), so every consumer applies the default.
jobs_enumerate() {
  jobs_cfg_load
  local slug n i p h d
  while IFS= read -r slug; do
    [ -n "$slug" ] || continue
    n="$(_jcfg "projects.${slug}.job_count")"
    [ "${n:-0}" -gt 0 ] 2>/dev/null || continue
    i=0
    while [ "$i" -lt "$n" ]; do
      p="projects.${slug}.job.${i}"
      h="$(_jcfg "${p}.hours")"; d="$(_jcfgl "${p}.days")"
      if [ -z "$h$d" ] && [ "$(_jcfg "${p}.window")" != always ]; then
        h="$(_jcfg "${JOBS_DEFAULT_WINDOW}.hours")"; d="$(_jcfgl "${JOBS_DEFAULT_WINDOW}.days")"
      fi
      printf '%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s|%s\n' "$slug" "$i" \
        "$(_jcfg "${p}.id")" "$(_jcfg "${p}.integration")" "$(_jcfg "${p}.action")" \
        "$(_jcfg "${p}.every")" "$h" "$d" \
        "$(_jcfgl "${p}.watch")" "$(_jcfg "${p}.supported")" \
        "$(_jcfg "${p}.budget_usd")" "$(_jcfg "${p}.pause_after_failures")"
      i=$((i+1))
    done
  done < <(printf '%s\n' "$EA_JOBS_CFG" | awk 'index($0,"project[]=")==1 {print substr($0,11)}')
}

# jobs_watch_collector <integration> — the Phase A collector a watch job runs, or nothing.
jobs_watch_collector() {
  case "$1" in
    github)        printf 'poll-github-prs.sh' ;;
    github-issues) printf 'poll-github-issues.sh' ;;
    jira)          printf 'poll-jira.sh' ;;
    slite)         printf 'poll-slite.sh' ;;
    slack)         printf 'poll-slack.sh' ;;
  esac
}

# jobs_watch_preflight <integration> — rc 0 if the collector could run; else prints why, rc 3.
# Not part of jobs_validate: it resolves credentials (a Keychain call on macOS), too costly for
# every job on every tick. Runs once per job run and on `jobs-ctl list`.
jobs_watch_preflight() {
  local c out rc
  c="$(jobs_watch_collector "$1")"; [ -n "$c" ] || return 0
  out="$(bash "${_jobs_script_dir}/${c}" --check 2>&1 >/dev/null)"; rc=$?
  [ "$rc" -eq 0 ] && return 0
  printf '%s\n' "$out" | tail -1 | sed -E 's/^poll-[a-z-]+: //; s/; skipping$//'
  return 3
}

# jobs_unrouted_owner <integration> — key of the one watch job that re-emits that integration's
# stranded _unrouted items: the first key among its valid, unpaused watch jobs. Empty if none.
# Without one owner every project's job would re-emit them, or none would.
jobs_unrouted_owner() {
  local rows row slug idx id integ action rest
  rows="$(jobs_enumerate)"
  while IFS= read -r row; do
    IFS='|' read -r slug idx id integ action rest <<< "$row"
    [ "$integ" = "$1" ] && [ "$action" = watch ] || continue
    jobs_validate "$row" "$rows" >/dev/null || continue
    job_is_paused "$(job_key "$slug" "$id")" && continue
    job_key "$slug" "$id"; echo
  done <<< "$rows" | LC_ALL=C sort | head -1
}

# jobs_validate_watch_source <slug> <integration> — the collector would skip an unconfigured source
# and report ok forever, so reject the job with ea-config's skip reason instead.
jobs_validate_watch_source() {
  local st src
  jobs_cfg_load
  case "$2" in github-issues) src=github_issues ;; *) src="$2" ;; esac
  st="$(_jcfg "projects.$1.source.${src}")"
  case "$st" in
    configured) return 0 ;;
    skipped:*) echo "$2:watch: ${st#skipped:}"; return 1 ;;
    *) echo "$2:watch: source state unknown"; return 1 ;;
  esac
}

# jobs_validate <row> — prints a reason and returns 1 if the job must not run; silent 0 if valid.
# Needs the full enumeration to detect duplicate ids, so pass it as $2.
jobs_validate() {
  local row="$1" all="$2" slug idx id integ action every hours days watch sup budget pause secs d w
  IFS='|' read -r slug idx id integ action every hours days watch sup budget pause <<< "$row"
  [[ "$id" =~ ^[a-z0-9-]+$ ]] || { echo "id '${id}' must match ^[a-z0-9-]+\$"; return 1; }
  [ "$(printf '%s\n' "$all" | awk -F'|' -v s="$slug" -v i="$id" '$1==s && $3==i' | wc -l | tr -d ' ')" -eq 1 ] \
    || { echo "duplicate job id '${id}' in project ${slug}"; return 1; }
  case "${integ}:${action}" in
    jira:implement-next)
      ar_validate "$slug" "$idx" || return 1
      jobs_validate_implement "$slug" "$idx" jira || return 1 ;;
    github-issues:implement-next|github-issues:address-feedback)
      gr_validate "$slug" "$idx" || return 1
      jobs_validate_implement "$slug" "$idx" github-issues || return 1 ;;
    slack:cr-qa)
      jobs_validate_cr_qa "$slug" "$idx" || return 1 ;;
    github:pr-watch)
      jobs_validate_pr_watch "$slug" "$idx" || return 1 ;;
    github:pr-rebase)
      jobs_validate_pr_rebase "$slug" "$idx" || return 1 ;;
    github:watch|github-issues:watch|jira:watch|slite:watch)
      jobs_validate_watch_source "$slug" "$integ" || return 1 ;;
  esac
  [ "$sup" = "1" ] || { echo "unsupported integration/action '${integ}:${action}'"; return 1; }
  secs="$(jobs_duration_seconds "$every")"
  [ -n "$secs" ] || { echo "every '${every}' must look like 30s, 5m, 2h or 1d"; return 1; }
  [ "$secs" -ge "$JOBS_MIN_EVERY" ] || { echo "every '${every}' is below the 1m floor"; return 1; }
  jobs_cfg_load
  local bb; bb="$(_jcfg "projects.${slug}.job.${idx}.base_branch")"
  if [ -n "$bb" ]; then
    case "${integ}:${action}" in
      jira:implement-next|github-issues:implement-next|github-issues:address-feedback)
        base_branch_valid "$bb" || { echo "base_branch '${bb}' is not a valid branch name"; return 1; } ;;
      *) echo "base_branch applies only to implement-next and address-feedback jobs"; return 1 ;;
    esac
  fi
  case "$(_jcfg "projects.${slug}.job.${idx}.adversary")" in
    "") ;;
    agent|codex)
      case "${integ}:${action}" in
        jira:implement-next|github-issues:implement-next|github-issues:address-feedback) ;;
        *) echo "adversary applies only to implement-next and address-feedback jobs"; return 1 ;;
      esac ;;
    *) echo "adversary '$(_jcfg "projects.${slug}.job.${idx}.adversary")' must be agent or codex"; return 1 ;;
  esac
  local win wpre=""; win="$(_jcfg "projects.${slug}.job.${idx}.window")"
  case "$win" in
    "") ;;
    always) [ -z "$(_jcfg "projects.${slug}.job.${idx}.hours")$(_jcfgl "projects.${slug}.job.${idx}.days")" ] \
              || { echo "window 'always' cannot be combined with hours/days"; return 1; } ;;
    *) echo "window '${win}' must be 'always' (or omitted)"; return 1 ;;
  esac
  case "$(jobs_window_source "$slug" "$idx")" in
    default|none)
      _ar_check_keys "$JOBS_DEFAULT_WINDOW" "hours days" "$JOBS_DEFAULT_WINDOW" || return 1
      wpre="${JOBS_DEFAULT_WINDOW}." ;;
  esac
  if [ -n "$hours" ]; then
    if [[ "$hours" =~ ^([0-9]{1,2})-([0-9]{1,2})$ ]]; then
      [ $((10#${BASH_REMATCH[1]})) -lt $((10#${BASH_REMATCH[2]})) ] && [ $((10#${BASH_REMATCH[2]})) -le 24 ] \
        || { echo "${wpre}hours '${hours}' must be start-end with 0 <= start < end <= 24"; return 1; }
    else
      echo "${wpre}hours '${hours}' must look like 9-17"; return 1
    fi
  fi
  if [ -n "$days" ]; then
    for d in ${days//,/ }; do
      case " $JOBS_DAYS " in *" $d "*) ;; *) echo "${wpre}days entry '${d}' must be one of: ${JOBS_DAYS}"; return 1 ;; esac
    done
  fi
  if [ -n "$budget" ] && ! [[ "$budget" =~ ^[0-9]+(\.[0-9]+)?$ ]]; then
    echo "budget_usd '${budget}' must be a number"; return 1
  fi
  if [ -n "$pause" ] && ! [[ "$pause" =~ ^[1-9][0-9]*$ ]]; then
    echo "guards.pause_after_failures '${pause}' must be a positive integer"; return 1
  fi
  jobs_cfg_load
  local resume; resume="$(_jcfg "projects.${slug}.job.${idx}.auto_resume_after_hours")"
  if [ -n "$resume" ] && ! [[ "$resume" =~ ^[0-9]+$ ]]; then
    echo "guards.auto_resume_after_hours '${resume}' must be a non-negative integer"; return 1
  fi
  if [ "${integ}:${action}" = "slack:watch" ]; then
    for w in ${watch//,/ }; do
      case " $JOBS_SLACK_WATCH_SUPPORTED " in *" $w "*) ;; *) echo "watch source '${w}' is not supported yet (supported: ${JOBS_SLACK_WATCH_SUPPORTED})"; return 1 ;; esac
    done
    jobs_cfg_load
    case ",${watch}," in
      *,mentions,*) [ -n "$(_jcfg agent.slack.user_id)" ] || { echo "watch source 'mentions' needs agent.slack.user_id"; return 1; } ;;
    esac
    d="$(_jcfg "projects.${slug}.job.${idx}.thread_ttl")"
    [ -z "$d" ] || [ -n "$(jobs_duration_seconds "$d")" ] || { echo "thread_ttl '${d}' must look like 12h or 7d"; return 1; }
  fi
  return 0
}

# jobs_validate_implement <slug> <idx> <jira|github-issues> — guards and the sandbox prerequisite.
# Deny-by-default: the allowlist check uses the same reader and charset as
# run_ticket_implementation, so a job that validates here cannot be refused there for a missing
# build list.
jobs_validate_implement() {
  local slug="$1" idx="$2" tracker="$3" v c ok=0 re what
  for v in max_in_flight daily_cap; do
    c="$(_jcfg "projects.${slug}.job.${idx}.${v}")"
    [ -z "$c" ] || [[ "$c" =~ ^[1-9][0-9]*$ ]] || { echo "guards.${v} '${c}' must be a positive integer"; return 1; }
  done
  case "$tracker" in
    jira) re='^[A-Za-z0-9:_-]+$'; what="a Jira accountId" ;;
    *)    re='^[A-Za-z0-9][A-Za-z0-9-]*(\[bot\])?$'; what="a GitHub login" ;;
  esac
  while IFS= read -r c; do
    [ -z "$c" ] || [[ "$c" =~ $re ]] || { echo "trusted_authors entry '${c}' is not ${what}"; return 1; }
  done < <(printf '%s\n' "$EA_JOBS_CFG" | awk -v p="projects.${slug}.job.${idx}.trusted_authors[]=" 'index($0,p)==1 {print substr($0,length(p)+1)}')
  [ "$(_jcfg "projects.${slug}.tracker")" = "$tracker" ] || { echo "${tracker}:implement-next needs a project with tracker ${tracker}"; return 1; }
  if [ "$tracker" = github-issues ]; then
    [ -n "$(gr_project_repos "$slug")" ] || { echo "github-issues:implement-next needs projects.${slug}.github.owner and github.repos"; return 1; }
  fi
  while IFS= read -r c; do
    [[ "$c" =~ ^[A-Za-z0-9._/-]+$ ]] && ok=1
  done < <(yaml_project_list "$slug" exec allowed_commands)
  [ "$ok" = 1 ] || { echo "${tracker}:implement-next needs projects.${slug}.exec.allowed_commands (build/test commands for the confined run)"; return 1; }
  jobs_validate_after_pr "$slug" "$idx"
}

# jobs_validate_pr_watch <slug> <idx> — the github/pr-watch job (scripts/job-github-pr-watch.sh).
jobs_validate_pr_watch() {
  local p="projects.$1.job.$2" v
  jobs_cfg_load
  [ -n "$(gr_project_repos "$1")" ] || { echo "github:pr-watch needs projects.$1.github.owner and github.repos"; return 1; }
  v="$(_jcfg "$p.stuck_after")"
  [ -z "$v" ] || [ -n "$(jobs_duration_seconds "$v")" ] || { echo "github:pr-watch stuck_after '${v}' must look like 30m or 2h"; return 1; }
  while IFS= read -r v; do
    [ -z "$v" ] || [[ "$v" =~ ^[A-Za-z0-9][A-Za-z0-9-]*(\[bot\])?$ ]] || { echo "ignore_authors entry '${v}' is not a GitHub login"; return 1; }
  done < <(_arcl "$p.ignore_authors")
}

# jobs_validate_pr_rebase <slug> <idx> — the github/pr-rebase job (scripts/job-github-pr-rebase.sh).
# The tier is required here, not checked at the push: without it a run could do nothing useful.
jobs_validate_pr_rebase() {
  local v c ok=0
  jobs_cfg_load
  jobs_autonomy_allows pr-rebase || { echo "github:pr-rebase force-pushes your PR branches, so it needs pr-rebase in agent.autonomy.auto_execute"; return 1; }
  [ -n "$(gr_project_repos "$1")" ] || { echo "github:pr-rebase needs projects.$1.github.owner and github.repos"; return 1; }
  v="$(_jcfg "projects.$1.job.$2.daily_cap")"
  [ -z "$v" ] || [[ "$v" =~ ^[1-9][0-9]*$ ]] || { echo "guards.daily_cap '${v}' must be a positive integer"; return 1; }
  while IFS= read -r c; do
    [[ "$c" =~ ^[A-Za-z0-9._/-]+$ ]] && ok=1
  done < <(yaml_project_list "$1" exec allowed_commands)
  [ "$ok" = 1 ] || { echo "github:pr-rebase needs projects.$1.exec.allowed_commands (build/test commands for the confined run)"; return 1; }
  [ -n "$(yaml_project_subscalar "$1" exec validate)" ] || { echo "github:pr-rebase needs projects.$1.exec.validate (the check a rebased branch must pass)"; return 1; }
}

# crqa_channels <job prefix> — the cr-qa job's channel IDs, one per line: `channel` is one ID or a list.
crqa_channels() { local v; v="$(_jcfg "$1.channel")"; if [ -n "$v" ]; then printf '%s\n' "$v"; else _jcfgl "$1.channel" | tr ',' '\n' | grep .; fi; }

# jobs_validate_cr_qa <slug> <idx> — the slack/cr-qa job (scripts/job-slack-cr-qa.sh). Unknown keys
# under reactions/security/qa/require are errors, as for after_pr.
jobs_validate_cr_qa() {
  local p="projects.$1.job.$2" v
  jobs_cfg_load   # callers may have enumerated in a subshell (jobs-ctl list)
  v="$(crqa_channels "$p")"
  [ -n "$v" ] || { echo "cr-qa needs channel"; return 1; }
  ! printf '%s\n' "$v" | grep -qvE '^[A-Z0-9]{2,}$' || { echo "cr-qa channel must be a Slack channel ID or a list of them"; return 1; }
  [ -n "$(_jcfgl "$p.trusted_slack_users")" ] || { echo "cr-qa needs trusted_slack_users"; return 1; }
  [ -n "$(_jcfgl "$p.trusted_authors")" ] || { echo "cr-qa needs trusted_authors"; return 1; }
  [ -n "$(_jcfg "$p.transition")" ] || { echo "cr-qa needs transition"; return 1; }
  [ "$(_jcfg "projects.$1.tracker")" = jira ] || { echo "cr-qa needs projects.$1.tracker: jira"; return 1; }
  [ -n "$(gr_project_repos "$1")" ] || { echo "cr-qa needs projects.$1.github.repos"; return 1; }
  _ar_check_keys "$p.reactions" "claim approve" "reactions" || return 1
  _ar_check_keys "$p.security" "command timeout" "security" || return 1
  _ar_check_keys "$p.qa" "timeout script_runner script_runners" "qa" || return 1
  _ar_check_keys "$p.require" "statuses" "require" || return 1
  ! _ar_is_scalar "$p.require.statuses" || { echo "cr-qa require.statuses must be a list"; return 1; }
  v="$(_jcfg "$p.security.command")"
  [ -n "$v" ] || { echo "cr-qa security.command is required"; return 1; }
  case "$v" in /*|"~/"*) ;; *) echo "cr-qa security.command '${v}' must be an absolute or ~/ path"; return 1 ;; esac
  v="$(_jcfg "$p.qa.script_runner")"
  case "$v" in ""|/*|"~/"*) ;; *) echo "cr-qa qa.script_runner '${v}' must be an absolute or ~/ path"; return 1 ;; esac
  _crqa_validate_runners "$p.qa" || return 1
  for v in security.timeout qa.timeout; do
    [ -z "$(_jcfg "$p.$v")" ] || [ -n "$(jobs_duration_seconds "$(_jcfg "$p.$v")")" ] \
      || { echo "cr-qa ${v} '$(_jcfg "$p.$v")' must look like 30s, 5m, 2h or 1d"; return 1; }
  done
}

# _crqa_validate_runners <job>.qa — qa.script_runners: name → {command, description, lock,
# lock_timeout, prepare, exports}. The plan picks among them by description, so several need one
# each. exports may not name what bash sets for the script or what changes how programs load.
_crqa_validate_runners() {
  local q="$1" n v count
  [ -n "$(_ar_children "$q.script_runners")" ] || return 0
  [ -z "$(_jcfg "$q.script_runner")" ] || { echo "cr-qa qa.script_runner and qa.script_runners are exclusive"; return 1; }
  count="$(_ar_children "$q.script_runners" | grep -c .)"
  while IFS= read -r n; do
    [[ "$n" =~ ^[a-z][a-z0-9_-]*$ ]] || { echo "cr-qa qa.script_runners name '${n}' must match [a-z][a-z0-9_-]*"; return 1; }
    _ar_check_keys "$q.script_runners.$n" "command description lock lock_timeout prepare exports" "qa.script_runners.$n" || return 1
    v="$(_jcfg "$q.script_runners.$n.command")"
    case "$v" in /*|"~/"*) ;; *) echo "cr-qa qa.script_runners.${n}.command '${v}' must be an absolute or ~/ path"; return 1 ;; esac
    [ "$count" = 1 ] || [ -n "$(_jcfg "$q.script_runners.$n.description")" ] \
      || { echo "cr-qa qa.script_runners.${n}.description is required when there is more than one runner"; return 1; }
    v="$(_jcfg "$q.script_runners.$n.lock")"
    [ -z "$v" ] || [[ "$v" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] \
      || { echo "cr-qa qa.script_runners.${n}.lock '${v}' must match [A-Za-z0-9][A-Za-z0-9._-]*"; return 1; }
    v="$(_jcfg "$q.script_runners.$n.lock_timeout")"
    [ -z "$v" ] || [ -n "$(jobs_duration_seconds "$v")" ] \
      || { echo "cr-qa qa.script_runners.${n}.lock_timeout '${v}' must look like 30s, 5m, 2h or 1d"; return 1; }
    v="$(_jcfg "$q.script_runners.$n.prepare")"
    case "$v" in ""|/*|"~/"*) ;; *) echo "cr-qa qa.script_runners.${n}.prepare '${v}' must be an absolute or ~/ path"; return 1 ;; esac
    ! _ar_is_scalar "$q.script_runners.$n.exports" || { echo "cr-qa qa.script_runners.${n}.exports must be a list"; return 1; }
    _ar_is_list "$q.script_runners.$n.exports" || continue
    [ -n "$v" ] || { echo "cr-qa qa.script_runners.${n}.exports needs prepare"; return 1; }
    while IFS= read -r v; do
      [[ "$v" =~ ^[A-Z][A-Z0-9_]*$ ]] || { echo "cr-qa qa.script_runners.${n}.exports name '${v}' must match [A-Z][A-Z0-9_]*"; return 1; }
      case "$v" in HOME|PATH|USER|LANG|TMPDIR|SSL_CERT_FILE|BASH_ENV|ENV|SHELLOPTS|BASHOPTS|IFS|CDPATH|PS4|LD_*|DYLD_*)
        echo "cr-qa qa.script_runners.${n}.exports may not name ${v}"; return 1 ;; esac
    done < <(_arcl "$q.script_runners.$n.exports")
  done < <(_ar_children "$q.script_runners")
}

# jobs_validate_after_pr <slug> <idx> — the optional after_pr block (scripts/pr-pipeline.sh).
# Unknown keys are errors: a mistyped `mark_redy` must not silently leave a PR in draft forever.
# contract_check_seconds <value> — a contract check's timeout in seconds: bare seconds or a
# duration (5m); empty for a malformed value. Absent => 600.
contract_check_seconds() {
  if [ -z "$1" ]; then echo 600
  elif [[ "$1" =~ ^[1-9][0-9]{0,5}$ ]]; then echo "$1"
  else jobs_duration_seconds "$1"; fi
}

# jobs_validate_contract_checks <slug> — projects.<slug>.contract_checks: a list of
# {name, paths, command, timeout}. after_pr runs them, so an after_pr job validates them.
jobs_validate_contract_checks() {
  local slug="$1" n i p v names=" "
  jobs_cfg_load
  [ -z "$(_arc "projects.${slug}.contract_checks_not_list")" ] || { echo "contract_checks must be a list"; return 1; }
  n="$(_arc "projects.${slug}.contract_check_count")"
  i=0
  while [ "$i" -lt "${n:-0}" ]; do
    p="projects.${slug}.contract_check.${i}"
    _ar_check_keys "$p" "name paths command timeout" "contract_checks[${i}]" || return 1
    v="$(_arc "$p.name")"
    [[ "$v" =~ ^[a-z0-9][a-z0-9_-]{0,63}$ ]] || { echo "contract_checks[${i}].name '${v}' must match [a-z0-9][a-z0-9_-]*"; return 1; }
    case "$names" in *" $v "*) echo "contract_checks: duplicate name '${v}'"; return 1 ;; esac
    names="${names}${v} "
    [ -n "$(_arc "$p.command")" ] || { echo "contract_checks[${i}].command is required"; return 1; }
    [ -n "$(_arcl "$p.paths" | grep .)" ] || { echo "contract_checks[${i}].paths needs at least one glob"; return 1; }
    v="$(_arc "$p.timeout")"
    [ -n "$(contract_check_seconds "$v")" ] || { echo "contract_checks[${i}].timeout '${v}' must be seconds or look like 5m"; return 1; }
    i=$((i+1))
  done
  return 0
}

jobs_validate_after_pr() {
  local p="projects.$1.job.$2.after_pr" k v
  [ -n "$(_ar_children "$p")" ] || return 0
  v="$(_arc "$p.rerun_checkout")"
  case "$v" in ""|true|false) ;; *) echo "after_pr.rerun_checkout must be true or false"; return 1 ;; esac
  jobs_validate_contract_checks "$1" || return 1
  _ar_check_keys "$p" "budget_usd max_runtime mark_ready ci browser security qa transition announce rerun_checkout" "after_pr" || return 1
  _ar_check_keys "$p.ci" "timeout fix_attempts logless" "after_pr.ci" || return 1
  v="$(_arc "$p.ci.logless")"
  case "$v" in ""|stop|fix) ;; *) echo "after_pr.ci.logless must be stop or fix"; return 1 ;; esac
  _ar_check_keys "$p.browser" "setup serve url ready_timeout setup_timeout instructions chrome_device lock lock_timeout fix_attempts fixtures smoke heal heal_timeout on_failed read_files" "after_pr.browser" || return 1
  _ar_check_keys "$p.browser.fixtures" "probe setup cleanup" "after_pr.browser.fixtures" || return 1
  if [ -n "$(_ar_children "$p.browser.fixtures")" ]; then
    for k in probe setup cleanup; do
      [ -n "$(_arc "$p.browser.fixtures.$k")" ] || { echo "browser.fixtures needs $k"; return 1; }
    done
  fi
  _ar_check_keys "$p.browser.smoke" "dependency device login" "after_pr.browser.smoke" || return 1
  _ar_check_keys "$p.browser.on_failed" "ticket_comment" "after_pr.browser.on_failed" || return 1
  _ar_check_keys "$p.security" "command fix_attempts review_last_fix timeout" "after_pr.security" || return 1
  _ar_check_keys "$p.qa" "document server auth unit repl script instructions" "after_pr.qa" || return 1
  _ar_check_keys "$p.qa.server" "setup serve url ready_timeout setup_timeout insecure lock lock_timeout" "after_pr.qa.server" || return 1
  _ar_check_keys "$p.qa.unit" "command timeout" "after_pr.qa.unit" || return 1
  _ar_check_keys "$p.qa.repl" "command timeout" "after_pr.qa.repl" || return 1
  _ar_check_keys "$p.qa.script" "enabled timeout" "after_pr.qa.script" || return 1
  _ar_check_keys "$p.announce" "channel" "after_pr.announce" || return 1
  [ -n "$(gr_project_repos "$1")" ] || { echo "after_pr needs projects.$1.github.owner and github.repos"; return 1; }
  v="$(_arc "$p.budget_usd")"
  [ -z "$v" ] || [[ "$v" =~ ^[0-9]+(\.[0-9]+)?$ ]] || { echo "after_pr.budget_usd '${v}' must be a number"; return 1; }
  for k in browser qa.server; do
    v="$(_arc "$p.$k.lock")"
    [ -z "$v" ] || [[ "$v" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || { echo "after_pr.${k}.lock '${v}' must match [A-Za-z0-9][A-Za-z0-9._-]*"; return 1; }
  done
  for k in max_runtime ci.timeout browser.ready_timeout browser.setup_timeout browser.lock_timeout browser.heal_timeout qa.server.ready_timeout qa.server.setup_timeout qa.server.lock_timeout qa.unit.timeout qa.repl.timeout qa.script.timeout security.timeout; do
    v="$(_arc "$p.$k")"
    [ -z "$v" ] || [ -n "$(jobs_duration_seconds "$v")" ] || { echo "after_pr.${k} '${v}' must look like 30m or 2h"; return 1; }
  done
  v="$(_arc "$p.ci.fix_attempts")"
  [ -z "$v" ] || [[ "$v" =~ ^[0-3]$ ]] || { echo "after_pr.ci.fix_attempts '${v}' must be 0-3"; return 1; }
  v="$(_arc "$p.browser.fix_attempts")"
  [ -z "$v" ] || [[ "$v" =~ ^[0-3]$ ]] || { echo "after_pr.browser.fix_attempts '${v}' must be 0-3"; return 1; }
  v="$(_arc "$p.browser.on_failed")"
  [ -z "$v" ] || { echo "after_pr.browser.on_failed must be a map (ticket_comment: true)"; return 1; }
  while IFS= read -r v; do
    [ -n "$v" ] || continue
    [[ "$v" =~ ^/[A-Za-z0-9._/-]+$ && "$v" != *..* && "$v" != */ ]] \
      || { echo "after_pr.browser.read_files '${v}' must be an absolute file path"; return 1; }
  done < <(_arcl "$p.browser.read_files")
  v="$(_arc "$p.browser.on_failed.ticket_comment")"
  _ar_bool "$v" || { echo "after_pr.browser.on_failed.ticket_comment '${v}' must be true or false"; return 1; }
  v="$(_arc "$p.mark_ready")"
  _ar_bool "$v" || { echo "after_pr.mark_ready '${v}' must be true or false"; return 1; }
  if [ -n "$(_ar_children "$p.security")" ]; then
    v="$(_arc "$p.security.command")"
    [ -n "$v" ] || { echo "after_pr.security.command is required"; return 1; }
    case "$v" in /*|"~/"*) ;; *) echo "after_pr.security.command '${v}' must be an absolute or ~/ path"; return 1 ;; esac
  fi
  v="$(_arc "$p.security.fix_attempts")"
  [ -z "$v" ] || [[ "$v" =~ ^[0-3]$ ]] || { echo "after_pr.security.fix_attempts '${v}' must be 0-3"; return 1; }
  v="$(_arc "$p.security.review_last_fix")"
  _ar_bool "$v" || { echo "after_pr.security.review_last_fix '${v}' must be true or false"; return 1; }
  v="$(_arc "$p.qa.document")"
  _ar_bool "$v" || { echo "after_pr.qa.document '${v}' must be true or false"; return 1; }
  if [ "$v" = true ] && { [ "$(_arc "projects.$1.qa.document_to")" != slite ] || [ -z "$(_arc "projects.$1.qa.document_parent")" ]; }; then
    echo "after_pr.qa.document needs projects.$1.qa.document_to: slite and document_parent"; return 1
  fi
  if [ -n "$(_arc "$p.transition")" ] && [ "$(_arc "projects.$1.job.$2.integration")" != jira ]; then
    echo "after_pr.transition needs a jira job"; return 1
  fi
  v="$(_arc "$p.announce.channel")"
  if [ -n "$v" ] && ! _arcl "projects.$1.slack.channels" | grep -qxF -- "$v"; then
    echo "after_pr.announce.channel '${v}' is not one of projects.$1.slack.channels"; return 1
  fi
  if [ -n "$(_ar_children "$p.qa.server")" ]; then
    [ -n "$(_arc "$p.qa.server.serve")" ] || { echo "after_pr.qa.server.serve is required"; return 1; }
    # Any host name is allowed: bash pins it to 127.0.0.1 (--resolve), so the checks stay local.
    [[ "$(_arc "$p.qa.server.url")" =~ ^https?://[A-Za-z0-9.-]+(:[0-9]+)?/?$ ]] \
      || { echo "after_pr.qa.server.url must be an http(s)://host[:port] origin (served locally)"; return 1; }
    v="$(_arc "$p.qa.server.insecure")"
    _ar_bool "$v" || { echo "after_pr.qa.server.insecure '${v}' must be true or false"; return 1; }
  fi
  if [ -n "$(_ar_children "$p.qa.unit")" ] && [ -z "$(_arc "$p.qa.unit.command")" ]; then
    echo "after_pr.qa.unit.command is required"; return 1
  fi
  if [ -n "$(_ar_children "$p.qa.repl")" ] && [ -z "$(_arc "$p.qa.repl.command")" ]; then
    echo "after_pr.qa.repl.command is required"; return 1
  fi
  v="$(_arc "$p.qa.script.enabled")"
  _ar_bool "$v" || { echo "after_pr.qa.script.enabled '${v}' must be true or false"; return 1; }
  if [ "$v" = true ] && [ -z "$(_ar_children "$p.qa.server")" ] && [ -z "$(_ar_children "$p.browser")" ]; then
    echo "after_pr.qa.script needs a server (after_pr.qa.server or after_pr.browser)"; return 1
  fi
  for k in $(_ar_children "$p.qa.auth"); do
    [[ "$k" =~ ^[a-z][a-z0-9_]{0,31}$ ]] || { echo "after_pr.qa.auth name '${k}' must match [a-z][a-z0-9_]*"; return 1; }
    v="$(_arc "$p.qa.auth.$k")"
    case "$v" in /*|"~/"*) ;; *) echo "after_pr.qa.auth.${k} '${v}' must be an absolute or ~/ path"; return 1 ;; esac
  done
  if [ -n "$(_ar_children "$p.qa.auth")" ] && [ -z "$(_ar_children "$p.qa.server")" ] && [ -z "$(_ar_children "$p.browser")" ]; then
    echo "after_pr.qa.auth needs a server (after_pr.qa.server or after_pr.browser)"; return 1
  fi
  if [ -n "$(_ar_children "$p.browser")" ]; then
    [ -n "$(_arc "$p.browser.serve")" ] || { echo "after_pr.browser.serve is required"; return 1; }
    [[ "$(_arc "$p.browser.url")" =~ ^https?://(localhost|127\.0\.0\.1)(:[0-9]+)?(/|$) ]] \
      || { echo "after_pr.browser.url must be an http://localhost[:port] URL (the branch is served locally)"; return 1; }
    v="$(_arc "$p.browser.chrome_device")"
    [ -z "$v" ] || [[ "$v" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] \
      || { echo "after_pr.browser.chrome_device '${v}' must be a Claude in Chrome deviceId (a UUID)"; return 1; }
  fi
  return 0
}

# job_record_pick <key> <item> / job_picks_today <key> — the daily_cap ledger, keyed by the
# MACHINE LOCAL date (spec decision), in state/jobs/<key>.picks.
job_record_pick() { mkdir -p "$JOBS_STATE_DIR"; printf '%s\t%s\n' "$(_jobs_local "$(jobs_now)" %Y-%m-%d)" "$2" >> "$(job_path "$1" picks)"; }
job_picks_today() {
  local f; f="$(job_path "$1" picks)"
  [ -f "$f" ] || { echo 0; return 0; }
  awk -F'\t' -v d="$(_jobs_local "$(jobs_now)" %Y-%m-%d)" '$1==d {n++} END {print n+0}' "$f"
}

# jobs_in_window <hours> <days-csv> <epoch> — 0 if the epoch's LOCAL time is inside the window.
# hours "9-17" means 09:00 inclusive to 17:00 exclusive. Empty means unrestricted.
jobs_in_window() {
  local hours="$1" days="$2" now="$3" h d
  if [ -n "$days" ]; then
    d="$(_jobs_local "$now" %a | tr '[:upper:]' '[:lower:]')"
    case ",${days}," in *",${d},"*) ;; *) return 1 ;; esac
  fi
  if [ -n "$hours" ]; then
    h=$((10#$(_jobs_local "$now" %H)))
    [ "$h" -ge $((10#${hours%-*})) ] && [ "$h" -lt $((10#${hours#*-})) ] || return 1
  fi
  return 0
}

job_key()  { printf '%s.%s' "$1" "$2"; }
job_path() { printf '%s/%s.%s' "$JOBS_STATE_DIR" "$1" "$2"; }   # job_path <key> <suffix>

job_last_run() { cat "$(job_path "$1" last-run)" 2>/dev/null || true; }

# jobs_is_due <key> <every_secs> <epoch>
jobs_is_due() {
  local last; last="$(job_last_run "$1")"
  [ -n "$last" ] || return 0
  [ "$3" -ge $((last + $2)) ]
}

job_is_paused() { [ -e "$(job_path "$1" paused)" ]; }

# The paused marker is "manual <iso>" (jobs-ctl pause) or "auto <iso>" (circuit breaker). A bare
# "<iso>" is an auto marker written before the prefix existed.
job_pause_kind() {
  case "$(cat "$(job_path "$1" paused)" 2>/dev/null)" in manual*) echo manual ;; *) echo auto ;; esac
}

# job_auto_resume_hours <slug> <idx> — guards.auto_resume_after_hours, default 24; 0 = never.
job_auto_resume_hours() {
  jobs_cfg_load
  local h; h="$(_jcfg "projects.$1.job.$2.auto_resume_after_hours")"
  echo "${h:-24}"
}

# job_pause_ends_at <key> <hours> — epoch an auto pause expires; empty for a manual pause, hours 0
# or an unparseable marker (all of which hold until resumed).
job_pause_ends_at() {
  local m e
  [ "$(job_pause_kind "$1")" = auto ] && [ "${2:-0}" -gt 0 ] || return 0
  m="$(cat "$(job_path "$1" paused)" 2>/dev/null)"
  e="$(epoch_of_iso "${m##* }")"
  [ -n "$e" ] && echo $(( e + $2 * 3600 ))
}

# job_pause_expire <key> <hours> <now> — drop an expired auto pause; rc 0 if it did. The failure
# streak stays, so a retry that fails again re-pauses at once.
job_pause_expire() {
  local end
  job_is_paused "$1" || return 1
  end="$(job_pause_ends_at "$1" "$2")"
  [ -n "$end" ] && [ "$3" -ge "$end" ] || return 1
  rm -f "$(job_path "$1" paused)"
}

# job_lock <key> — PID lock; reclaims a stale lock from a dead PID. Returns 1 if held.
job_lock() {
  local f pid; f="$(job_path "$1" lock)"
  mkdir -p "$JOBS_STATE_DIR"
  if [ -f "$f" ]; then
    pid="$(cat "$f" 2>/dev/null)"
    [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && return 1
  fi
  echo "${2:-$$}" > "$f"
}
job_unlock() { rm -f "$(job_path "$1" lock)"; }

# job_write_receipt <key> <run_id> <started_iso> <status> <items> <errors-file> [drafting] [selection]
# drafting: none | done | deferred (the poll held the lock) | incomplete
job_write_receipt() {
  local key="$1" f tmp e
  f="$(job_path "$key" receipt)"; tmp="${f}.tmp.$$"
  {
    printf 'run_id: "%s"\n' "$2"
    printf 'started_at: "%s"\n' "$3"
    printf 'finished_at: "%s"\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf 'status: %s\n' "$4"
    printf 'items: %s\n' "${5:-0}"
    printf 'drafting: %s\n' "${7:-none}"
    [ -z "${8:-}" ] || printf 'selection: %s\n' "$8"
    if [ -s "${6:-}" ]; then
      printf 'errors:\n'
      while IFS= read -r e; do
        [ -n "$e" ] || continue
        printf '  - "%s"\n' "$(printf '%s' "$e" | tr -d '"\\' | cut -c1-300)"
      done < "$6"
    else
      printf 'errors: []\n'
    fi
  } > "$tmp" && mv "$tmp" "$f"
}

# job_receipt_field <key> <field>
job_receipt_field() {
  awk -v k="$2" 'index($0, k ": ") == 1 { v = substr($0, length(k) + 3); gsub(/^"|"$/, "", v); print v; exit }' \
    "$(job_path "$1" receipt)" 2>/dev/null
}

# job_record_outcome <key> <status> <pause_after> — maintain the failure streak. Prints "first" on
# a streak's first failure and "paused" on the run that crosses the threshold (which wins when both
# apply), so the caller pushes at most two alerts per streak instead of one per run.
job_record_outcome() {
  local key="$1" status="$2" limit="${3:-3}" f n
  f="$(job_path "$key" failures)"
  if [ "$status" = "error" ]; then
    n=$(( $(cat "$f" 2>/dev/null || echo 0) + 1 ))
    echo "$n" > "$f"
    if [ "$n" -ge "$limit" ] && ! job_is_paused "$key"; then
      echo "auto $(iso_of_epoch "$(jobs_now)")" > "$(job_path "$key" paused)"
      echo paused
    elif [ "$n" -eq 1 ]; then
      echo first
    fi
  else
    rm -f "$f"
  fi
}

# jobs_kill_tree <pid> — TERM a process and every descendant (killing only the parent would orphan
# a `claude` grandchild).
jobs_kill_tree() {
  local c
  for c in $(pgrep -P "$1" 2>/dev/null); do jobs_kill_tree "$c"; done
  kill -TERM "$1" 2>/dev/null || true
}
