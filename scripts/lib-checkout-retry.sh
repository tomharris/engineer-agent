# Only a single failed Actions job is eligible. Log text alone grants no authority.
checkout_failure() {
  local link
  [ ! -s "$D/contract.fail" ] && [ "$(awk 'END{print NR}' "$D/ci.fail")" = 1 ] || return 1
  link="$(cut -f3 "$D/ci.fail")"
  [[ "$link" = "https://github.com/$REPO/"* ]] || return 1
  [[ "${link#https://github.com/$REPO/}" =~ ^actions/runs/([0-9]+)/job/([0-9]+)$ ]] || return 1
  CHECKOUT_RUN="${BASH_REMATCH[1]}" CHECKOUT_JOB="${BASH_REMATCH[2]}"
  grep -Eiq 'GnuTLS recv error|TLS connection was non-properly terminated|connection reset by peer|RPC failed.*curl (18|56)|early EOF' "$D/ci-failure.log" &&
    grep -Eiq 'actions/checkout@|fetching the repository' "$D/ci-failure.log" &&
    ! grep -Eiq 'authentication|permission denied|repository not found|couldn.t find remote ref|not our ref|conflict|\b(401|403|404)\b|could not read Username' "$D/ci-failure.log"
}

checkout_api() {
  with_timeout "$GH_TIMEOUT" gh api "repos/$REPO/actions/$1" "${@:2}" 2>>"$LOG_FILE"
}

checkout_attempt() {
  checkout_api "runs/$1" | jq -er --arg repo "$REPO" --arg sha "$sha" --argjson pr "$PR" --argjson run "$1" '
    select(.id==$run and .repository.full_name==$repo and .head_sha==$sha
      and any(.pull_requests[]; .number==$pr) and .status=="completed")
    | [.run_attempt,.conclusion] | @tsv'
}

# A crash on either side of the POST leaves the same durable intent. Never
# submit it again. Wait for a newer completed attempt before trusting rollup.
checkout_reconcile() {
  local file="$D/checkout-$sha" run job before current outcome row deadline timeout
  CHECKOUT_OUTCOME=""
  [ -e "$file" ] || return 0
  read -r run job before < "$file" || stop "inspect incomplete checkout rerun intent"
  [[ "$run $job $before" =~ ^[0-9]+\ [0-9]+\ [0-9]+$ ]] || stop "invalid checkout rerun intent"
  timeout="$(jobs_duration_seconds "$(_arc "$P.ci.timeout")")"
  deadline=$(( $(date +%s) + ${timeout:-1800} ))
  while :; do
    row="$(checkout_attempt "$run")"
    read -r current outcome <<< "$row"
    if [[ "$current" =~ ^[0-9]+$ ]] && [ "$current" -gt "$before" ]; then
      CHECKOUT_OUTCOME="$outcome"
      break
    fi
    [ "$CHECKOUT_SUBMITTED" = "$sha" ] && [ "$(date +%s)" -lt "$deadline" ] ||
      transient "checkout rerun $run unconfirmed, inspect Actions"
    [ "$(remote_head)" = "$sha" ] || stop "head moved during checkout rerun"
    sleep "$POLL"
  done
  [ "$(remote_head)" = "$sha" ] || stop "head moved during checkout rerun"
}

checkout_retry() {
  local row attempt outcome file="$D/checkout-$sha" job
  [ "$(remote_head)" = "$sha" ] || stop "head moved before checkout rerun"
  job="$(checkout_api "jobs/$CHECKOUT_JOB")" || transient "inspect failed checkout job $CHECKOUT_JOB"
  jq -e --argjson id "$CHECKOUT_JOB" --argjson run "$CHECKOUT_RUN" --arg sha "$sha" '
    .id==$id and .run_id==$run and .head_sha==$sha and .conclusion=="failure"
    and ([.steps[] | select(.conclusion!="success" and .conclusion!="skipped")] |
      length==1 and .[0].conclusion=="failure" and (.[0].name|test("^(Run )?actions/checkout@|^Checkout( |$)";"i")))' \
    <<< "$job" >/dev/null || return 1
  [ ! -e "$file" ] || stop "checkout retry exhausted, inspect Actions run $CHECKOUT_RUN"
  [ "$(_arc "$P.rerun_checkout")" = true ] || stop "manually rerun failed checkout job $CHECKOUT_JOB"
  row="$(checkout_attempt "$CHECKOUT_RUN")" || transient "cannot verify checkout run $CHECKOUT_RUN"
  read -r attempt outcome <<< "$row"
  [[ "$attempt" =~ ^[1-9][0-9]*$ ]] && [ "$outcome" = failure ] &&
    [ "$attempt" = "$(jq -r .run_attempt <<< "$job")" ] &&
    [ "$(remote_head)" = "$sha" ] &&
    [ "$(with_timeout "$GH_TIMEOUT" gh pr view "$PR" --repo "$REPO" --json headRefOid --jq .headRefOid)" = "$sha" ] ||
    stop "checkout run or PR head changed"
  ( set -C; printf '%s %s %s\n' "$CHECKOUT_RUN" "$CHECKOUT_JOB" "$attempt" > "$file" ) ||
    stop "cannot reserve checkout retry"
  checkout_api "jobs/$CHECKOUT_JOB/rerun" -X POST >/dev/null ||
    transient "checkout rerun unconfirmed, inspect job $CHECKOUT_JOB before manual rerun"
  CHECKOUT_SUBMITTED="$sha"
}
