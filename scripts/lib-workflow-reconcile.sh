# GitHub only. The job lock serializes sweeps, capacity owns the branch.
recovery_enabled() {
  [ "${EA_WORKFLOW_RECONCILE:-}" = 1 ] && [ "${EA_WORKFLOW_CAPACITY:-}" = 1 ]
}

# Atomic snapshot: phase, owner PID, retries, earliest retry, trusted SHA.
recovery_begin() {
  local owner tmp
  owner="$(self_pid)"
  tmp="$1/recovery.$owner"
  mkdir -p "$1" && printf 'claim %s 0 0 -\n' "$owner" > "$tmp" || return 1
  # A repeated approval cannot overwrite an interrupted attempt.
  ln "$tmp" "$1/recovery" 2>/dev/null || { rm -f "$tmp"; return 1; }
  rm -f "$tmp"
}

recovery_write() {
  local file="$1/recovery"
  printf '%s %s %s %s %s\n' "$2" "$3" "$4" "$5" "$6" > "$file.$$" && mv "$file.$$" "$file"
}

recovery_defer() {
  local dir="$1" count="$2" head="$3" delay
  case "$count" in 0) delay=60 ;; 1) delay=120 ;; 2) delay=240 ;; *) return 1 ;; esac
  recovery_write "$dir" "${4:-retry}" 0 "$((count+1))" "$(( $(jobs_now) + delay ))" "$head"
}

recovery_finish() {
  printf '%s\t%s\n' "$2" "$3" > "$1/result.tmp" && mv "$1/result.tmp" "$1/result" &&
    recovery_write "$1" done 0 0 0 - && workflow_event "${1##*/}.md" "$2"
}

recovery_claim() {
  bash "$PLUGIN_ROOT/scripts/gh-claim.sh" observe --item "$2" --job "$3" --rule "$4" --key "$5" \
    --run-id "${1%.md}" >>"$LOG_FILE" 2>&1
}

# Only a clean checkout inspected by the controller supplies a candidate.
recovery_confirm() {
  local IMPL_REPO IMPL_BASE IMPL_GH_KEY="$3" IMPL_REASON IMPL_VERIFIED branch head mode pr
  IFS="	" read -r IMPL_REPO IMPL_BASE branch head mode pr < "$PR_PIPELINE_DIR/${1%.md}/candidate" || return
  [ "$IMPL_REPO" = "$2" ] && [[ "$head" =~ ^[a-f0-9]{40}$ ]] || return 1
  implementation_confirm "$1" "$branch" "$head" "$mode" "$pr"
}

recovery_observe() {
  local item="$1" path="$2" repo="$3" d="$PR_PIPELINE_DIR/${1%.md}"
  local phase pid count due trusted row job rule key tracker br source number base initial pr state tip out verdict rc=0
  local claim_checked=0 common wt source_repo completed="$EA_AGENT_DIR/queue/completed/$item" draft="$EA_AGENT_DIR/queue/drafts/$item"
  local RECOVERY_SWEEP=1 t="${EA_POLL_CMD_TIMEOUT:-30}"
  read -r phase pid count due trusted < "$d/recovery" || return
  [[ "$pid" =~ ^[0-9]+$ && "$count" =~ ^[0-3]$ && "$due" =~ ^[0-9]+$ ]] || return
  [ "$pid" = 0 ] || ! kill -0 "$pid" 2>/dev/null || return 0
  [ "$(jobs_now)" -ge "$due" ] || return 0
  row="$(autopilot_lookup "$item")" || return
  IFS="	" read -r job rule key tracker <<< "$row"
  [ "$tracker" = github ] || return 0
  source="$completed"
  [ -f "$draft" ] && source="$draft"
  if [ ! -f "$source" ]; then
    recovery_write "$d" done 0 0 0 -
    return
  fi
  if [ ! -s "$d/verified-pr" ] || [ ! -s "$completed" ]; then
    recovery_claim "$item" "$source" "$job" "$rule" "$key" || rc=$?
    if [ "$rc" = 3 ] || [ ! -s "$d/candidate" ]; then
      recovery_finish "$d" held "incomplete implementation or claim, inspect before retrying"
      return
    fi
    [ "$rc" = 0 ] || return 1
    claim_checked=1
    recovery_confirm "$item" "$repo" "$key" || return 1
  fi
  if [ -f "$d/needs-reconciliation" ]; then
    wt="$(head -1 "$d/needs-reconciliation")"
    if [[ "$wt" = "$EA_AGENT_DIR/worktrees/${item%.md}-"* ]] &&
       common="$(repo_common_dir "$path")" && agent_worktree_idle "$wt" "$common"; then
      teardown_run_worktree "$path" "$wt"
    fi
    rm -f "$d/needs-reconciliation"
  fi
  IFS="	" read -r source_repo number base initial < "$d/verified-pr" || return
  br="$(head -1 "$d/branch")"
  [[ "$repo" = "$source_repo" && "$number" =~ ^[1-9][0-9]*$ && "$initial" =~ ^[a-f0-9]{40}$ && "$br" =~ ^[A-Za-z0-9._/-]+$ ]] || return
  [ "$phase" != claim ] || trusted="$initial"
  [[ "$trusted" =~ ^[a-f0-9]{40}$ ]] || return
  pr="$(with_timeout "$t" gh api "repos/$repo/pulls/$number" 2>>"$LOG_FILE")" || return 1
  state="$(printf '%s' "$pr" | jq -er --arg repo "$repo" --arg base "$base" --arg br "$br" --argjson n "$number" '
    if .number != $n then "ambiguous"
    elif .state == "closed" then (if .merged then "merged" else "closed" end)
    elif .state != "open" or .base.ref != $base or .head.ref != $br or
      (.head.repo.full_name | ascii_downcase) != $repo or (.base.repo.full_name | ascii_downcase) != $repo
      then "ambiguous"
    elif .draft == false then "ready"
    elif .draft == true then .head.sha else "ambiguous" end')" || return 1
  case "$state" in
    closed|merged|ready) recovery_finish "$d" "$state" "observed PR #$number"; return ;;
    ambiguous) recovery_finish "$d" held "PR identity changed"; return ;;
  esac
  case "$phase" in
    publishing|ready) recovery_finish "$d" held "publication outcome uncertain"; return ;;
    claim|pending|running|stopped|retry) ;;
    *) return 0 ;;
  esac
  out="$(with_timeout "$t" git -C "$path" ls-remote origin "refs/heads/$br" 2>>"$LOG_FILE")" || return 1
  tip="${out%%	*}"
  [[ "$tip" =~ ^[a-f0-9]{40}$ && "$tip" = "$state" ]] || return 1
  if [ "$phase" = stopped ]; then
    if [ -s "$d/held_by" ]; then
      [ -z "$(branch_holder "$path" "$br")" ] || return 0
    elif [ "$tip" = "$(cat "$d/stopped_head" 2>/dev/null)" ]; then return 0; fi
  fi
  [ "$claim_checked" = 1 ] || recovery_claim "$item" "$source" "$job" "$rule" "$key" || rc=$?
  case "$rc" in
    0) ;;
    3) recovery_finish "$d" held "claim changed"; return ;;
    *) return 1 ;;
  esac
  if [ "$trusted" != "$tip" ]; then
    verdict="$(resume_push_verdict "$repo" "$br" "$trusted" "$tip")"
    case "$verdict" in
      ok) count=0 ;;
      untrusted\ *) recovery_finish "$d" held "untrusted push" || return 1
        "${EA_NOTIFY_BIN:-$PLUGIN_ROOT/scripts/notify.sh}" --fyi --title engineer-agent --priority urgent \
          --message "Untrusted push on $br, holding $item" >>"$LOG_FILE" 2>&1 || true
        return ;;
      *) return 1 ;;
    esac
  fi
  if [ "$phase" = running ]; then
    recovery_defer "$d" "$count" "$tip" || recovery_finish "$d" held "interruption limit reached"
    return
  fi
  [ ! -f "$draft" ] || reconcile_queue_move "$item"
  recovery_write "$d" pending 0 "$count" "$(( $(jobs_now) + 60 ))" "$tip" || return
  pr_pipeline_launch "$item" "$tip"
}

# Rotate through the ledger so a busy project cannot starve older attempts.
recovery_sweep() {
  local job="$1" path="$2" repo="$3" cursor="$PR_PIPELINE_DIR/.$1.cursor"
  local item d last n=0 phase pid count due trusted AGENT_DIR="$EA_AGENT_DIR"
  last="$(cat "$cursor" 2>/dev/null)"
  while IFS= read -r item; do
    [[ "$item" =~ ^[A-Za-z0-9._-]+\.md$ ]] || continue
    d="$PR_PIPELINE_DIR/${item%.md}"
    [ -s "$d/recovery" ] && read -r phase pid count due trusted < "$d/recovery" || continue
    [ "$phase" != done ] && [ "$(autopilot_pipeline_job "$item")" = "$job" ] || continue
    printf '%s\n' "$item" > "$cursor"
    if ! recovery_observe "$item" "$path" "$repo"; then
      recovery_defer "$d" "$count" "$trusted" "$phase" || recovery_finish "$d" held "observation retry limit reached"
    fi
    n=$((n+1)); [ "$n" -lt 5 ] || break
  done < <(awk -F'\t' -v last="$last" '$5=="github" {print ($1>last ? 0 : 1), $1}' "$AUTOPILOT_LEDGER" | sort -u | cut -d' ' -f2)
}
