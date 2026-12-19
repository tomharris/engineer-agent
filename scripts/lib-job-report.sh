#!/bin/bash
# Shared by jobs-ctl list and queue-status. Requires lib-jobs.sh.

# pause_note <key> <resume_hours>
pause_note() {
  local end
  [ "$(job_pause_kind "$1")" = manual ] && { echo "manually paused; resume manually"; return; }
  end="$(job_pause_ends_at "$1" "$2")"
  if [ -n "$end" ]; then echo "auto-paused; resumes $(fmt_epoch "$end")"; else echo "auto-paused; resume manually"; fi
}

fmt_epoch() { [ -n "$1" ] && _jobs_local "$1" '%Y-%m-%d %H:%M' || printf -- '-'; }

job_first_error() {
  awk '/^errors:/ {f=1; next} f && /^  - / {sub(/^  - "?/, ""); sub(/"$/, ""); print; exit}' \
    "$(job_path "$1" receipt)" 2>/dev/null
}

job_table_row() {
  local slug idx id integ action every hours days rest key state reason rstat first_error last next wsrc
  IFS='|' read -r slug idx id integ action every hours days rest <<< "$1"
  key="$2"; state="$3"; reason="$4"; rstat="$5"; first_error="$6"
  if [ "$state" = idle ] && [ -f "$(job_path "$key" lock)" ] && kill -0 "$(cat "$(job_path "$key" lock)")" 2>/dev/null; then
    state=running
  fi
  last="$(job_last_run "$key")"
  next="-"
  if [ "$state" = idle ] || [ "$state" = running ]; then
    if [ -n "$last" ]; then next="$(fmt_epoch "$((last + $(jobs_duration_seconds "$every")))")"
    else next="next tick"; fi
  fi
  printf '%-32s %-16s %-6s %-12s %-26s %s\n' "$key" "${integ}:${action}" "$every" "$state" \
    "$(fmt_epoch "$last")${rstat:+ ($rstat)}" "$next"
  [ "$state" = invalid ] && printf '    invalid: %s\n' "$reason"
  wsrc="$(jobs_window_source "$slug" "$idx")"
  case "$wsrc" in
    always) printf '    window: always (job)\n' ;;
    job|default) printf '    window: %s %s (%s)\n' "${hours:+${hours}h}" "${days:-every day}" "$wsrc" | sed 's/:  /: /' ;;
  esac
  [ "$state" = paused ] && printf '    %s\n' "$(pause_note "$key" "$(job_auto_resume_hours "$slug" "$idx")")"
  if [ "$state" != invalid ] && [ "$action" = watch ] && ! reason="$(jobs_watch_preflight "$integ")"; then
    printf '    unavailable: %s\n' "$reason"
  fi
  if [ -n "$rstat" ] && [ "$rstat" != ok ]; then
    printf '    last error: %s\n' "$first_error"
  fi
}

# Populate JOB_ROWS, JOB_DISCOVERY_ROWS, health counts and diagnostics in one pass.
# Only human-readable reports need the table and its credential preflights.
jobs_report() {
  local mode="$1" row slug id integ action key state reason rstat first_error health e
  local nl=$'\n'
  jobs_cfg_load
  JOB_ROWS="$(jobs_enumerate)"
  J_OK=0; J_PARTIAL=0; J_ERROR=0; J_PAUSED=0; J_INVALID=0; J_NEVER=0
  JOB_PROBLEMS=""; JOB_DISCOVERY_ROWS=""; JOB_TABLE=""
  [ -n "$JOB_ROWS" ] || return 0
  if [ "$mode" = table ]; then
    printf -v JOB_TABLE '%-32s %-16s %-6s %-12s %-26s %s' JOB KIND EVERY STATE "LAST RUN" "NEXT DUE"
  fi
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    IFS='|' read -r slug _ id integ action _ <<< "$row"
    key="$(job_key "$slug" "$id")"
    rstat="$(job_receipt_field "$key" status)"
    if ! reason="$(jobs_validate "$row" "$JOB_ROWS")"; then
      state=invalid
    elif job_is_paused "$key"; then
      state=paused
    else
      state=idle
    fi
    first_error=""
    if [ "$state" = paused ] || { [ -n "$rstat" ] && [ "$rstat" != ok ]; }; then
      first_error="$(job_first_error "$key")"
    fi
    if [ "$mode" = table ]; then
      JOB_TABLE="${JOB_TABLE}${nl}$(job_table_row "$row" "$key" "$state" "$reason" "$rstat" "$first_error")"
    fi

    # Running and idle jobs report health from their last receipt.
    health="$state"
    if [ "$state" = idle ]; then
      case "$rstat" in
        ok|partial|error) health="$rstat" ;;
        *) health=never ;;
      esac
    fi
    if [ "$action" = watch ]; then
      JOB_DISCOVERY_ROWS="${JOB_DISCOVERY_ROWS}${slug}|${integ}|${key}|${state}|${rstat}${nl}"
    fi
    case "$health" in
      ok) J_OK=$((J_OK+1)) ;;
      partial) J_PARTIAL=$((J_PARTIAL+1)) ;;
      error) J_ERROR=$((J_ERROR+1)) ;;
      paused) J_PAUSED=$((J_PAUSED+1)) ;;
      invalid) J_INVALID=$((J_INVALID+1)) ;;
      never) J_NEVER=$((J_NEVER+1)) ;;
    esac
    case "$health" in
      ok|never) ;;
      invalid) JOB_PROBLEMS="${JOB_PROBLEMS}${key} invalid: $reason${nl}" ;;
      *) e="$first_error"
         [ -n "$e" ] || e="$(cat "$(job_path "$key" paused)" 2>/dev/null)"
         JOB_PROBLEMS="${JOB_PROBLEMS}${key} ${health}: ${e:-no error recorded}${nl}" ;;
    esac
  done <<< "$JOB_ROWS"
}
