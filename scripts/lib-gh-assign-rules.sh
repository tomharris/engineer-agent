#!/bin/bash
# lib-gh-assign-rules.sh — which GitHub issue a `github-issues` / `implement-next` job may pick.
#
# The GitHub twin of lib-assign-rules.sh, sharing its config accessors and invariants: rules are
# ordered, the first rule with an eligible issue wins, `query` decides what is FETCHED and `require`
# is re-checked here against the fetched fields. Ticket text is only ever the left side of a
# comparison. Every pick must also be in one of the project's github.repos, whatever the query says.
#
# Read-only: search and reads via `gh api graphql`; gh-claim.sh does the writes.
#
# Requires lib-paths.sh (with_timeout), lib-jobs.sh (which sources lib-assign-rules.sh), lib-time.sh
# and lib-queue.sh; gh and jq at selection time. Callers set TMPD.

GR_RULE_KEYS="name query require ready_check claim on_fail"
GR_REQ_LISTS="labels_any labels_none milestones issue_types project_statuses title_prefixes"
GR_REQ_SCALARS="assignee min_age min_quiet no_open_blockers no_linked_pr has_acceptance_criteria min_body_chars reopened_with_feedback"
GR_CLAIM_KEYS="assign project_status"
GR_ONFAIL_KEYS="unassign project_status"
GR_PAGE_SIZE="${GR_PAGE_SIZE:-100}"
# GitHub search serves at most 1000 results.
GR_MAX_PAGES="${GR_MAX_PAGES:-10}"
GR_GH_TIMEOUT="${EA_POLL_CMD_TIMEOUT:-120}"

_gr_lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

# gr_job_action <slug> <idx> — implement-next | address-feedback.
gr_job_action() { _arc "projects.$1.job.$2.action"; }

# gr_board <slug> <idx> — prints "<owner>\t<number>\t<status field>" for the job's board, or nothing.
gr_board() {
  local p="projects.$1.job.$2.board" o n f
  o="$(_arc "$p.owner")"; n="$(_arc "$p.number")"; f="$(_arc "$p.status_field")"
  [ -n "$o$n" ] || return 0
  printf '%s\t%s\t%s\n' "$o" "$n" "${f:-Status}"
}

# gr_project_repos <slug> — the project's repos as lowercased owner/name, one per line.
gr_project_repos() {
  local owner r
  owner="$(_arc "projects.$1.github.owner")"
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    case "$r" in */*) _gr_lower "$r" ;; *) _gr_lower "${owner}/${r}" ;; esac
    echo
  done < <(_arcl "projects.$1.github.repos")
}

# gr_assignee_mode <rule-prefix> — explicit require.assignee, else `empty` only when the query
# itself says `no:assignee`, else `me`. `any` is never inferred.
gr_assignee_mode() {
  local v q
  v="$(_arc "$1.require.assignee")"
  [ -n "$v" ] && { printf '%s' "$v"; return 0; }
  q="$(_gr_lower "$(_arc "$1.query")")"
  if [[ "$q" =~ (^|[[:space:]])no:assignee($|[[:space:]]) ]]; then printf 'empty'; else printf 'me'; fi
}

# gr_validate <slug> <idx> — prints a reason and returns 1 if the job's rules must not be used.
gr_validate() {
  local slug="$1" idx="$2" n j p name names="" k v board="" bp
  jobs_cfg_load
  bp="projects.${slug}.job.${idx}.board"
  _ar_check_keys "$bp" "owner number status_field" "board" || return 1
  if [ -n "$(_arc "$bp.owner")$(_arc "$bp.number")" ]; then
    [[ "$(_arc "$bp.owner")" =~ ^[A-Za-z0-9][A-Za-z0-9-]*$ ]] || { echo "board.owner '$(_arc "$bp.owner")' must be a GitHub user or org login"; return 1; }
    [[ "$(_arc "$bp.number")" =~ ^[1-9][0-9]*$ ]] || { echo "board.number '$(_arc "$bp.number")' must be a positive integer"; return 1; }
    board=1
  fi
  n="$(_arc "projects.${slug}.job.${idx}.rule_count")"
  [ "${n:-0}" -gt 0 ] 2>/dev/null || { echo "github-issues:implement-next needs at least one entry in rules"; return 1; }
  j=0
  while [ "$j" -lt "$n" ]; do
    p="$(ar_prefix "$slug" "$idx" "$j")"
    name="$(_arc "$p.name")"
    [[ "$name" =~ ^[a-z0-9-]+$ ]] || { echo "rules[${j}].name '${name}' must match ^[a-z0-9-]+\$"; return 1; }
    _ar_in "$name" "$names" && { echo "duplicate rule name '${name}'"; return 1; }
    names="$names $name"
    _ar_check_keys "$p" "$GR_RULE_KEYS" "rule ${name}" || return 1
    [ -n "$(_arc "$p.query")" ] || { echo "rule ${name}: query is required"; return 1; }

    _ar_check_keys "$p.require" "$GR_REQ_LISTS $GR_REQ_SCALARS" "rule ${name} require" || return 1
    for k in $GR_REQ_LISTS; do
      _ar_is_scalar "$p.require.$k" && { echo "rule ${name}: require.${k} must be a list"; return 1; }
    done
    for k in $GR_REQ_SCALARS; do
      _ar_is_list "$p.require.$k" && { echo "rule ${name}: require.${k} must be a single value"; return 1; }
    done
    v="$(_arc "$p.require.assignee")"
    [ -z "$v" ] || _ar_in "$v" "empty me any" || { echo "rule ${name}: require.assignee '${v}' must be empty, me or any"; return 1; }
    for k in min_age min_quiet; do
      v="$(_arc "$p.require.$k")"
      [ -z "$v" ] || [ -n "$(jobs_duration_seconds "$v")" ] || { echo "rule ${name}: require.${k} '${v}' must look like 30m, 2h or 1d"; return 1; }
    done
    for k in no_open_blockers no_linked_pr has_acceptance_criteria reopened_with_feedback; do
      v="$(_arc "$p.require.$k")"
      _ar_bool "$v" || { echo "rule ${name}: require.${k} '${v}' must be true or false"; return 1; }
    done
    v="$(_arc "$p.require.min_body_chars")"
    [ -z "$v" ] || [[ "$v" =~ ^[0-9]+$ ]] || { echo "rule ${name}: require.min_body_chars '${v}' must be an integer"; return 1; }
    # address-feedback picks issues it (or implement-next) already handled, keyed per reopen cycle,
    # so the predicate is mandatory there and meaningless elsewhere. no_linked_pr would reject
    # every candidate: the merged PR still counts.
    if [ "$(gr_job_action "$slug" "$idx")" = address-feedback ]; then
      [ "$(_arc "$p.require.reopened_with_feedback")" = true ] || { echo "rule ${name}: address-feedback rules need require.reopened_with_feedback: true"; return 1; }
      [ "$(_arc "$p.require.no_linked_pr")" != true ] || { echo "rule ${name}: require.no_linked_pr cannot be used with address-feedback"; return 1; }
    else
      [ -z "$(_arc "$p.require.reopened_with_feedback")" ] || { echo "rule ${name}: require.reopened_with_feedback is only for address-feedback jobs"; return 1; }
    fi
    if [ -z "$board" ]; then
      [ -z "$(_arcl "$p.require.project_statuses")" ] || { echo "rule ${name}: require.project_statuses needs the job's board (owner, number)"; return 1; }
      for k in claim on_fail; do
        [ -z "$(_arc "$p.$k.project_status")" ] || { echo "rule ${name}: ${k}.project_status needs the job's board (owner, number)"; return 1; }
      done
    fi

    v="$(_arc "$p.ready_check")"
    _ar_bool "$v" || { echo "rule ${name}: ready_check '${v}' must be true or false"; return 1; }
    [ "$v" = true ] && { echo "rule ${name}: ready_check is not built yet; remove it or set it to false"; return 1; }

    _ar_check_keys "$p.claim" "$GR_CLAIM_KEYS" "rule ${name} claim" || return 1
    v="$(_arc "$p.claim.assign")"
    [ -z "$v" ] || _ar_in "$v" "self none" || { echo "rule ${name}: claim.assign '${v}' must be self or none"; return 1; }
    _ar_check_keys "$p.on_fail" "$GR_ONFAIL_KEYS" "rule ${name} on_fail" || return 1
    v="$(_arc "$p.on_fail.unassign")"
    _ar_bool "$v" || { echo "rule ${name}: on_fail.unassign '${v}' must be true or false"; return 1; }
    j=$((j+1))
  done
  return 0
}

# gr_graphql <out> <query> [gh -f/-F args...] — rc 0 only for a response with data and no errors.
# A query that fails transiently is retried (EA_GH_ATTEMPTS, default 3). A mutation never is: GitHub
# may have applied one whose response was lost.
gr_graphql() {
  local out="$1" q="$2" try=1 max="${EA_GH_ATTEMPTS:-3}" rc; shift 2
  case "$q" in mutation*) max=1 ;; esac
  while :; do
    rc=0
    with_timeout "$GR_GH_TIMEOUT" gh api graphql -f query="$q" "$@" > "$out" 2>"$TMPD/gh.err" || rc=$?
    if [ "$rc" = 0 ]; then
      jq -e '(.errors // []) == [] and .data != null' "$out" >/dev/null 2>&1 && return 0
    fi
    [ "$try" -lt "$max" ] && _gr_transient "$out" "$rc" || return 1
    try=$((try + 1)); sleep "${EA_GH_RETRY_DELAY:-2}"
  done
}

# _gr_transient <out> <rc> — rc 0 when a failed gr_graphql call is worth repeating. gh exits 4 when
# it is not logged in. A call killed by the timeout (124) has already used up the wait.
_gr_transient() {
  local msg
  case "$2" in 4|124|126|127) return 1 ;; esac
  msg="$(jq -r '[.errors[]?.message] | join("; ")' "$1" 2>/dev/null)"
  if [ -n "$msg" ]; then
    printf '%s' "$msg" | grep -qiE 'something went wrong|timed? ?out'
  else
    ! grep -qE 'HTTP 4[0-9][0-9]' "$TMPD/gh.err" 2>/dev/null
  fi
}

# gr_graphql_error <out> — why the last gr_graphql failed: GitHub's messages, else what gh printed.
# One line, printable ASCII, at most 300 chars.
gr_graphql_error() {
  local msg
  msg="$(jq -r '[.errors[]?.message] | join("; ")' "$1" 2>/dev/null)"
  [ -n "$msg" ] || msg="$(cat "$TMPD/gh.err" 2>/dev/null)"
  printf '%s' "${msg:-no response from gh}" | LC_ALL=C tr -c '[:print:]' ' ' | cut -c1-300
}

# _gr_fields <slug> <idx> — the Issue selection set this job's rules need. Optional parts are
# included only when a rule uses them, so a GHES without (say) issue types still serves the rest.
_gr_fields() {
  local slug="$1" idx="$2" n j p types=0 linked=0 blockers=0 reopen=0 board
  n="$(_arc "projects.${slug}.job.${idx}.rule_count")"; j=0
  while [ "$j" -lt "${n:-0}" ]; do
    p="$(ar_prefix "$slug" "$idx" "$j")"
    [ -n "$(_arcl "$p.require.issue_types")" ] && types=1
    [ "$(_arc "$p.require.no_linked_pr")" = true ] && linked=1
    [ "$(_arc "$p.require.no_open_blockers")" = true ] && blockers=1
    [ "$(_arc "$p.require.reopened_with_feedback")" = true ] && reopen=1
    j=$((j+1))
  done
  board="$(gr_board "$slug" "$idx")"
  printf '%s' 'id number title body url state createdAt updatedAt
    repository { nameWithOwner }
    author { login }
    assignees(first: 20) { totalCount nodes { login } }
    labels(first: 50) { nodes { name } }
    milestone { title }'
  [ "$types" = 1 ] && printf '%s' ' issueType { name }'
  [ -n "$board" ] && printf '%s' ' projectItems(first: 50) { pageInfo { hasNextPage } nodes { id isArchived project { id number owner { ... on Organization { login } ... on User { login } } } status: fieldValueByName(name: $field) { ... on ProjectV2ItemFieldSingleSelectValue { name } } } }'
  [ "$linked" = 1 ] && printf '%s' ' closedByPullRequestsReferences(first: 1, includeClosedPrs: false) { totalCount } linkedBranches(first: 1) { totalCount } xrefs: timelineItems(itemTypes: [CROSS_REFERENCED_EVENT], last: 100) { totalCount nodes { ... on CrossReferencedEvent { source { ... on PullRequest { state } } } } }'
  [ "$blockers" = 1 ] && printf '%s' ' blockedBy(first: 50) { totalCount nodes { state closedAt } }'
  [ "$reopen" = 1 ] && printf '%s' " $GR_REOPEN_FIELDS comments(last: 100) { totalCount nodes { createdAt body author { login } } }"
  return 0
}

# Close/reopen history, shared by selection and the feedback fetch.
GR_REOPEN_FIELDS='reopens: timelineItems(itemTypes: [CLOSED_EVENT, REOPENED_EVENT], last: 50) { nodes { __typename ... on ClosedEvent { createdAt } ... on ReopenedEvent { createdAt actor { login } } } }'

# gr_search_query <slug> <rule-prefix> — the rule's query, restricted to open issues and, when it
# names no repo/org/user, to the project's repos (multiple repo: qualifiers are OR in search).
gr_search_query() {
  local q r
  q="$(_arc "$2.query")"
  if ! [[ " $(_gr_lower "$q")" =~ [[:space:]](repo|org|user): ]]; then
    while IFS= read -r r; do [ -n "$r" ] && q="$q repo:$r"; done < <(gr_project_repos "$1")
  fi
  printf '%s is:issue is:open' "$q"
}

# _gr_board_ids <slug> <idx> <rule-prefix> <out> — node ids of the open issues on the job's board in
# one of the rule's project_statuses (the board filter leaves out archived items), one per line.
# rc 0 done, 1 no prefilter (no board or statuses, a value it cannot quote, or more than
# GR_MAX_PAGES pages), 2 the board query failed (message printed).
_gr_board_ids() {
  local slug="$1" idx="$2" p="$3" out="$4" bo bn bf s f="" after="" page=0 more=true
  local -a vars
  IFS="	" read -r bo bn bf <<< "$(gr_board "$slug" "$idx")"
  [ -n "${bn:-}" ] || return 1
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    case "$s" in *'"'*) return 1 ;; esac
    f="${f:+$f,}\"$s\""
  done < <(_arcl "$p.require.project_statuses")
  [ -n "$f" ] || return 1
  case "$bf" in *'"'*) return 1 ;; esac
  f="\"$bf\":$f is:issue is:open"
  : > "$out"
  while [ "$more" = true ]; do
    [ "$page" -lt "$GR_MAX_PAGES" ] || return 1
    page=$((page+1))
    vars=(-f "o=$bo" -F "b=$bn" -f "bq=$f" -F "n=$GR_PAGE_SIZE")
    [ -n "$after" ] && vars+=(-f "after=$after")
    gr_graphql "$TMPD/board.json" "query(\$o: String!, \$b: Int!, \$bq: String!, \$n: Int!, \$after: String) { repositoryOwner(login: \$o) {
        ... on Organization { projectV2(number: \$b) { items(first: \$n, after: \$after, query: \$bq) { pageInfo { hasNextPage endCursor } nodes { content { ... on Issue { id } } } } } }
        ... on User { projectV2(number: \$b) { items(first: \$n, after: \$after, query: \$bq) { pageInfo { hasNextPage endCursor } nodes { content { ... on Issue { id } } } } } } } }" "${vars[@]}" \
      || { echo "board ${bo}/${bn}: query failed: $(gr_graphql_error "$TMPD/board.json")"; return 2; }
    jq -e '.data.repositoryOwner.projectV2.items.nodes | type == "array"' "$TMPD/board.json" >/dev/null 2>&1 \
      || { echo "board ${bo}/${bn}: unrecognised response (no such board?)"; return 2; }
    jq -r '.data.repositoryOwner.projectV2.items.nodes[].content.id? // empty' "$TMPD/board.json" >> "$out"
    more="$(jq -r '.data.repositoryOwner.projectV2.items.pageInfo.hasNextPage == true' "$TMPD/board.json")"
    after="$(jq -r '.data.repositoryOwner.projectV2.items.pageInfo.endCursor // ""' "$TMPD/board.json")"
    [ -n "$after" ] || more=false
  done
  return 0
}

# _GR_OWN_JQ — defines own: a comment engineer-agent posted. Those carry model text under a trusted
# login, so only the text tells them apart: EA_OWN_COMMENT_PREFIX, or investigate-ticket's provenance
# line, which can follow an archive header. A quoted line ("> ...") does not match.
_GR_OWN_JQ='def own: (.body // "") | startswith("engineer-agent: ") or test("(^|\n)_Investigation by engineer-agent ");'

# _gr_facts <issue-json> <board-owner> <board-number> — "name<TAB>value" lines; lists repeat the name.
_gr_facts() {
  jq -r --arg bo "$(_gr_lower "$2")" --arg bn "$3" "$_GR_OWN_JQ"'
    def l(n; v): "\(n)\t\(v)";
    l("repo"; .repository.nameWithOwner // "" | ascii_downcase),
    l("number"; .number // ""), l("state"; .state // ""),
    l("title"; .title // "" | gsub("[\t\n\r]"; " ")),
    l("created"; .createdAt // ""), l("updated"; .updatedAt // ""),
    l("assignee_count"; .assignees.totalCount // 0),
    (.assignees.nodes[]?.login // empty | l("assignee"; ascii_downcase)),
    (.labels.nodes[]?.name // empty | l("label"; .)),
    l("milestone"; .milestone.title // ""),
    l("type"; .issueType.name // ""),
    l("board_status"; if $bn == "" then "" else
        ([.projectItems.nodes[]? | select((.isArchived | not) and (.project.number | tostring) == $bn and ((.project.owner.login // "") | ascii_downcase) == $bo)
          | .status.name // ""] | first // "") end),
    l("body_len"; (.body // "" | gsub("^\\s+|\\s+$"; "") | length)),
    l("has_ac"; (.body // "" | test("acceptance criteria"; "i")
                 or test("(^|\n)\\s*([-*#]+\\s*)?\\[[ xX]?\\]")
                 or test("(^|\n)\\s*AC\\s*[:-]"))),
    l("open_blockers"; if .blockedBy == null then "unknown"
        elif (.blockedBy.totalCount // 0) > (.blockedBy.nodes | length) then "unknown"
        else [.blockedBy.nodes[] | select(.state == "OPEN")] | length end),
    l("linked"; if .closedByPullRequestsReferences == null or .xrefs == null then "unknown"
        elif (.xrefs.totalCount // 0) > (.xrefs.nodes | length) then "unknown"
        else "\(.closedByPullRequestsReferences.totalCount) \(.linkedBranches.totalCount // 0) \([.xrefs.nodes[]? | select(.source.state? == "OPEN")] | length)" end),
    (([.reopens.nodes[]? | select(.__typename == "ReopenedEvent") | .createdAt] | max // "") as $r
     | ([.reopens.nodes[]? | select(.__typename == "ClosedEvent" and .createdAt <= $r) | .createdAt] | max // $r) as $w
     | l("reopened_at"; $r),
       l("closed_after_reopen"; $r != "" and ([.reopens.nodes[]? | select(.__typename == "ClosedEvent" and .createdAt > $r)] | length) > 0),
       l("feedback_count"; if $r == "" then 0 else [.comments.nodes[]? | select(.createdAt > $w and (own | not))] | length end))
  ' "$1"
}

# gr_eval <issue-json> <rule-prefix> <slug> <idx> — 0 if eligible; else prints the first failed
# predicate. Uses GR_MY_LOGIN for `assignee: me`.
gr_eval() {
  local file="$1" p="$2" slug="$3" idx="$4" facts v want now ts age x hit bo bn a b c
  IFS="	" read -r bo bn _ <<< "$(gr_board "$slug" "$idx")"
  facts="$(_gr_facts "$file" "${bo:-}" "${bn:-}")" || { echo "unreadable issue JSON"; return 1; }
  now="$(jobs_now)"

  v="$(_ar_fact "$facts" repo)"
  _ar_member "$v" "$(gr_project_repos "$slug")" 0 || { echo "repo: ${v} is not one of the project's github.repos"; return 1; }
  [ "$(_ar_fact "$facts" state)" = OPEN ] || { echo "state: not open"; return 1; }

  case "$(gr_assignee_mode "$p")" in
    empty) [ "$(_ar_fact "$facts" assignee_count)" = 0 ] || { echo "assignee: already assigned"; return 1; } ;;
    me)    [ -n "${GR_MY_LOGIN:-}" ] && _ar_member "$(_gr_lower "$GR_MY_LOGIN")" "$(_ar_factl "$facts" assignee)" 0 \
             || { echo "assignee: not assigned to me"; return 1; } ;;
  esac

  for x in "issue_types type" "milestones milestone" "project_statuses board_status"; do
    want="$(_arcl "$p.require.${x% *}")"
    [ -z "$want" ] && continue
    v="$(_ar_fact "$facts" "${x#* }")"
    [ -n "$v" ] || { echo "${x% *}: none set"; return 1; }
    _ar_member "$v" "$want" 1 || { echo "${x% *}: '${v}' not in list"; return 1; }
  done

  want="$(_arcl "$p.require.title_prefixes")"
  if [ -n "$want" ]; then
    v="$(_gr_lower "$(_ar_fact "$facts" title)")"; hit=0
    while IFS= read -r x; do
      x="$(_gr_lower "$x")"
      [ -n "$x" ] && [ "${v:0:${#x}}" = "$x" ] && hit=1
    done <<< "$want"
    [ "$hit" = 1 ] || { echo "title_prefixes: title does not start with any"; return 1; }
  fi

  want="$(_arcl "$p.require.labels_any")"
  if [ -n "$want" ]; then
    hit=0
    while IFS= read -r x; do [ -n "$x" ] && _ar_member "$x" "$want" 1 && hit=1; done < <(_ar_factl "$facts" label)
    [ "$hit" = 1 ] || { echo "labels_any: no matching label"; return 1; }
  fi
  want="$(_arcl "$p.require.labels_none")"
  if [ -n "$want" ]; then
    while IFS= read -r x; do
      [ -n "$x" ] && _ar_member "$x" "$want" 1 && { echo "labels_none: has label '${x}'"; return 1; }
    done < <(_ar_factl "$facts" label)
  fi

  for x in "min_age created" "min_quiet updated"; do
    v="$(_arc "$p.require.${x% *}")"
    [ -z "$v" ] && continue
    ts="$(epoch_of_iso "$(_ar_fact "$facts" "${x#* }")")"
    [ -n "$ts" ] || { echo "${x% *}: unparseable ${x#* } timestamp"; return 1; }
    age=$(( now - ts ))
    [ "$age" -ge "$(jobs_duration_seconds "$v")" ] || { echo "${x% *}: ${x#* } only ${age}s ago (< ${v})"; return 1; }
  done

  v="$(_arc "$p.require.min_body_chars")"
  if [ -n "$v" ]; then
    x="$(_ar_fact "$facts" body_len)"
    [ "${x:-0}" -ge "$v" ] || { echo "min_body_chars: ${x:-0} < ${v}"; return 1; }
  fi
  if [ "$(_arc "$p.require.has_acceptance_criteria")" = true ]; then
    [ "$(_ar_fact "$facts" has_ac)" = true ] || { echo "has_acceptance_criteria: none found in body"; return 1; }
  fi
  if [ "$(_arc "$p.require.no_open_blockers")" = true ]; then
    x="$(_ar_fact "$facts" open_blockers)"
    [ "$x" != unknown ] || { echo "no_open_blockers: blockers unavailable"; return 1; }
    [ "$x" = 0 ] || { echo "no_open_blockers: ${x} open blocker(s)"; return 1; }
  fi
  if [ "$(_arc "$p.require.no_linked_pr")" = true ]; then
    x="$(_ar_fact "$facts" linked)"
    [ "$x" != unknown ] || { echo "no_linked_pr: linked PRs unavailable"; return 1; }
    read -r a b c <<< "$x"
    [ "$x" = "0 0 0" ] || { echo "no_linked_pr: ${a} closing PR(s), ${b} branch(es), ${c} open referencing PR(s)"; return 1; }
  fi
  if [ "$(_arc "$p.require.reopened_with_feedback")" = true ]; then
    [ -n "$(_ar_fact "$facts" reopened_at)" ] || { echo "reopened_with_feedback: never reopened"; return 1; }
    [ "$(_ar_fact "$facts" closed_after_reopen)" = false ] || { echo "reopened_with_feedback: closed again since the last reopen"; return 1; }
    [ "$(_ar_fact "$facts" feedback_count)" -gt 0 ] 2>/dev/null || { echo "reopened_with_feedback: no comment since it was closed"; return 1; }
  fi
  return 0
}

# gr_reopen_epoch <issue-json> — epoch of the latest ReopenedEvent (search node or the
# .data.repository.issue of a fetch); empty when never reopened.
gr_reopen_epoch() {
  local r
  r="$(jq -r '(.data.repository.issue // .) | [.reopens.nodes[]? | select(.__typename == "ReopenedEvent") | .createdAt] | max // ""' "$1" 2>/dev/null)"
  [ -n "$r" ] && epoch_of_iso "$r"
}

# gr_queue_sid <issue-json> <owner/repo#N> <action> — the queue identity. address-feedback keys
# each reopen cycle separately (<sid>@reopen-<epoch>) so a handled issue can be picked again
# after it is reopened. Empty: no reopen to key on. gr_feedback_next adds the follow-up suffix.
gr_queue_sid() {
  local e
  [ "$3" = address-feedback ] || { printf '%s' "$2"; return 0; }
  e="$(gr_reopen_epoch "$1")"
  [[ "$e" =~ ^[0-9]+$ ]] && printf '%s@reopen-%s' "$2" "$e"
}

# gr_feedback_through <item> — epoch of the newest comment a feedback item covered, recorded by bash
# at the pick. An item from before that record is dated by its queue filename (UTC); else empty.
gr_feedback_through() {
  local v
  v="$(cat "${EA_AGENT_DIR}/state/pr-pipeline/${1%.md}/feedback_through" 2>/dev/null)"
  if ! [[ "$v" =~ ^[0-9]+$ ]] && [[ "$1" =~ ^([0-9]{4})([0-9]{2})([0-9]{2})-([0-9]{2})([0-9]{2})([0-9]{2})- ]]; then
    v="$(epoch_of_iso "${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]}T${BASH_REMATCH[4]}:${BASH_REMATCH[5]}:${BASH_REMATCH[6]}Z")"
  fi
  [[ "$v" =~ ^[0-9]+$ ]] && printf '%s' "$v"
}

# gr_feedback_prior <reopen-sid> — "<queue-dir>|<item>|<through epoch>" for the item that decides
# this reopen: a live one if any, else the one covering the newest comment. Nothing when unhandled.
gr_feedback_prior() {
  local f sid dir item through best="" top=-1
  while IFS= read -r f; do
    sid="$(fm "$f" source_id)"
    case "$sid" in
      "$1") ;;
      "$1"-c*) [[ "${sid#"$1"-c}" =~ ^[0-9]+$ ]] || continue ;;
      *) continue ;;
    esac
    [ "$(type_family "$(fm "$f" type)")" = "$(type_family ticket)" ] || continue
    dir="$(basename "$(dirname "$f")")" item="$(basename "$f")"
    case "$dir" in incoming|drafts) printf '%s|%s|\n' "$dir" "$item"; return 0 ;; esac
    through="$(gr_feedback_through "$item")"
    if [ "${through:-0}" -gt "$top" ]; then top="${through:-0}" best="${dir}|${item}|${through}"; fi
  done < <(queue_items)
  [ -z "$best" ] || printf '%s\n' "$best"
}

# gr_feedback_next <issue-json> <owner/repo#N> <trusted-logins newline list> — "<sid>|<since>" for
# the feedback to handle now (rc 0), or why there is none (rc 1). The first run of a reopen has the
# plain reopen sid and no <since>. Once that run is completed, a newer comment by a trusted author
# is new work: <sid>-c<epoch of the newest one>, covering the comments after <since> (ISO).
gr_feedback_next() {
  local base dir item through day newest pid
  base="$(gr_queue_sid "$1" "$2" address-feedback)"
  [ -n "$base" ] || { echo "reopened_with_feedback: never reopened"; return 1; }
  IFS='|' read -r dir item through <<< "$(gr_feedback_prior "$base")"
  [ -n "$dir" ] || { printf '%s|\n' "$base"; return 0; }
  day="$(iso_of_epoch "${base##*@reopen-}")"; day="${day%%T*}"
  case "$dir" in
    completed) ;;
    rejected) echo "feedback from the ${day} reopen was rejected"; return 1 ;;
    *) echo "feedback from the ${day} reopen is already queued (${dir})"; return 1 ;;
  esac
  newest=""
  [ -z "$through" ] || newest="$(jq -r --arg t "$3" --arg since "$(iso_of_epoch "$through")" "$_GR_FEEDBACK_JQ"'
    | ($t | ascii_downcase | split("\n") | map(select(. != ""))) as $ok
    | [$fb[] | select((.author.login // "" | ascii_downcase) as $l | $l != "" and ($ok | index($l)) != null) | .createdAt]
    | max // ""' "$1" 2>/dev/null)"
  newest="$(epoch_of_iso "$newest")"
  [[ "$newest" =~ ^[0-9]+$ ]] || { echo "feedback from the ${day} reopen already handled (${item%.md}); no newer trusted comment"; return 1; }
  # The earlier run's pipeline may still be pushing to the same PR branch.
  pid="$(head -1 "${EA_AGENT_DIR}/state/pr-pipeline/${item%.md}/lock/pid" 2>/dev/null)"
  if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then
    echo "new feedback waits for the PR pipeline of ${item%.md}"; return 1
  fi
  printf '%s-c%s|%s\n' "$base" "$newest" "$(iso_of_epoch "$through")"
}

# gr_init — rc 1 with GR_ERR set when gh/jq are missing. Call directly, not in $(...).
gr_init() {
  command -v jq >/dev/null 2>&1 || { GR_ERR="jq not found"; return 1; }
  command -v gh >/dev/null 2>&1 || { GR_ERR="gh not found"; return 1; }
}

# gr_my_login — the gh token owner's login, cached in state/github-login.
gr_my_login() {
  local f="${EA_AGENT_DIR}/state/github-login" l
  if [ -s "$f" ]; then cat "$f"; return 0; fi
  l="$(with_timeout "$GR_GH_TIMEOUT" gh api user --jq .login 2>/dev/null)"
  [[ "$l" =~ ^[A-Za-z0-9][A-Za-z0-9-]*$ ]] || return 1
  mkdir -p "$(dirname "$f")"
  printf '%s' "$l" > "$f"
  printf '%s' "$l"
}

# _gr_kind_skip <issue-json> <slug> — rc 1 with a reason when the kind ladder makes this an
# investigation, or when only a Form B judgment could tell (unattended picks never guess).
_gr_kind_skip() {
  local out
  command -v ticket_kind_classify >/dev/null 2>&1 || return 0
  jq -r '.labels.nodes[]?.name // empty' "$1" > "$TMPD/kind.labels"
  _arcl "projects.$2.investigation.github_labels"  > "$TMPD/kind.ghl"
  _arcl "projects.$2.investigation.title_keywords" > "$TMPD/kind.kw"
  out="$(ticket_kind_classify --tracker github --title "$(jq -r '.title // ""' "$1")" \
          --labels-file "$TMPD/kind.labels" --github-labels-file "$TMPD/kind.ghl" --title-keywords-file "$TMPD/kind.kw")"
  if [ "$(printf '%s' "$out" | cut -f1)" = ticket-investigation ]; then
    echo "investigation kind ($(printf '%s' "$out" | cut -f3)); implement-next only implements"; return 1
  fi
  if [ "$(printf '%s' "$out" | cut -f4)" = 1 ]; then
    echo "title may be an investigation (leading '$(printf '%s' "$out" | cut -f5)'); queue it with add-ticket --implement"; return 1
  fi
}

# _gr_rejection_expired <issue-json> <source_id> <queue-dir> — rc 0 when every queue item for the
# issue is a "blocked:" rejection, every listed blocker is closed, and one closed after each item's
# rejected_at. The last test stops a re-rejected issue from being picked in a loop. Unknown =
# absorbing. Blocker links have no trust check, so the job never runs a re-pick unattended.
_gr_rejection_expired() {
  local f since closed reason
  [ "$3" = rejected ] || return 1     # queue_lookup returns rejected/ only when no other dir matches
  closed="$(jq -r '.blockedBy | if . == null or (.totalCount // 0) > (.nodes | length)
      or ([.nodes[] | select(.state != "CLOSED")] | length) > 0 then ""
    else [.nodes[].closedAt // empty] | max // "" end' "$1" 2>/dev/null)"
  closed="$(epoch_of_iso "$closed")"
  [[ "$closed" =~ ^[0-9]+$ ]] || return 1
  while IFS= read -r f; do
    [ "$(fm "$f" source_id)" = "$2" ] || continue
    [ "$(type_family "$(fm "$f" type)")" = "$(type_family ticket)" ] || continue
    reason="$(fm "$f" rejected_reason)"
    case "$(_gr_lower "$reason")" in blocked:*) ;; *) return 1 ;; esac
    since="$(epoch_of_iso "$(fm "$f" rejected_at)")"
    [[ "$since" =~ ^[0-9]+$ ]] && [ "$closed" -gt "$since" ] || return 1
  done < <(queue_items rejected)
}

# gr_select <slug> <idx> — prints "<rule>\t<owner/repo#N>" (rc 0), nothing (rc 1) when none is
# eligible, or a reason (rc 2) on error. A failed search aborts rather than falling through.
# AR_TRACE=1 logs every verdict to stderr; AR_EVAL_ALL=1 keeps evaluating after the pick.
gr_select() {
  local slug="$1" idx="$2" n j p name q count k sid action trusted pick="" reason need_me=0 hit fields board bo bn bf after page more on_board
  local -a vars
  jobs_cfg_load
  n="$(_arc "projects.${slug}.job.${idx}.rule_count")"
  j=0
  while [ "$j" -lt "${n:-0}" ]; do
    [ "$(gr_assignee_mode "$(ar_prefix "$slug" "$idx" "$j")")" = me ] && need_me=1
    j=$((j+1))
  done
  if [ "$need_me" = 1 ] && [ -z "${GR_MY_LOGIN:-}" ]; then
    GR_MY_LOGIN="$(gr_my_login)" || { echo "could not resolve own GitHub login (gh api user)"; return 2; }
  fi
  fields="$(_gr_fields "$slug" "$idx")"
  board="$(gr_board "$slug" "$idx")"
  action="$(gr_job_action "$slug" "$idx")"
  trusted="$(_arcl "projects.${slug}.job.${idx}.trusted_authors")"
  IFS="	" read -r bo bn bf <<< "$board"

  j=0
  while [ "$j" -lt "${n:-0}" ]; do
    p="$(ar_prefix "$slug" "$idx" "$j")"
    name="$(_arc "$p.name")"
    q="$(gr_search_query "$slug" "$p")"
    # The board filters by status server-side; the search still decides query semantics and order.
    on_board=0
    if [ -n "$board" ]; then
      reason="$(_gr_board_ids "$slug" "$idx" "$p" "$TMPD/board.ids")"
      case $? in
        0) on_board=1
           _ar_trace "rule ${name}: $(grep -c . "$TMPD/board.ids") open issue(s) on the board in project_statuses"
           [ -s "$TMPD/board.ids" ] || { j=$((j+1)); continue; } ;;
        2) echo "rule ${name}: ${reason}"; return 2 ;;
      esac
    fi
    after=""; page=0; more=true
    while [ "$more" = true ] && [ "$page" -lt "$GR_MAX_PAGES" ]; do
      page=$((page+1))
      vars=(-f "q=$q" -F "n=$GR_PAGE_SIZE")
      [ -n "$after" ] && vars+=(-f "after=$after")
      if [ "$on_board" = 1 ]; then
        gr_graphql "$TMPD/rule.json" "query(\$q: String!, \$n: Int!, \$after: String) { search(query: \$q, type: ISSUE, first: \$n, after: \$after) { pageInfo { hasNextPage endCursor } nodes { ... on Issue { id } } } }" "${vars[@]}" \
          || { echo "rule ${name}: search failed: $(gr_graphql_error "$TMPD/rule.json")"; return 2; }
      elif [ -n "$board" ]; then
        vars+=(-f "field=$bf")
        gr_graphql "$TMPD/rule.json" "query(\$q: String!, \$n: Int!, \$after: String, \$field: String!) { search(query: \$q, type: ISSUE, first: \$n, after: \$after) { pageInfo { hasNextPage endCursor } nodes { ... on Issue { $fields } } } }" "${vars[@]}" \
          || { echo "rule ${name}: search failed: $(gr_graphql_error "$TMPD/rule.json")"; return 2; }
      else
        gr_graphql "$TMPD/rule.json" "query(\$q: String!, \$n: Int!, \$after: String) { search(query: \$q, type: ISSUE, first: \$n, after: \$after) { pageInfo { hasNextPage endCursor } nodes { ... on Issue { $fields } } } }" "${vars[@]}" \
          || { echo "rule ${name}: search failed: $(gr_graphql_error "$TMPD/rule.json")"; return 2; }
      fi
      count="$(jq -r '.data.search.nodes | length' "$TMPD/rule.json" 2>/dev/null)"
      [[ "$count" =~ ^[0-9]+$ ]] || { echo "rule ${name}: unrecognised search response"; return 2; }
      more="$(jq -r '.data.search.pageInfo.hasNextPage == true' "$TMPD/rule.json")"
      after="$(jq -r '.data.search.pageInfo.endCursor // ""' "$TMPD/rule.json")"
      [ -n "$after" ] || more=false
      if [ "$on_board" = 1 ]; then
        vars=(-f "field=$bf")
        while IFS= read -r k; do vars+=(-f "ids[]=$k"); done \
          < <(jq -r '.data.search.nodes[].id? // empty' "$TMPD/rule.json" | grep -Fx -f "$TMPD/board.ids")
        _ar_trace "rule ${name}: page ${page}: ${count} matched the query, $(( (${#vars[@]} - 2) / 2 )) on the board"
        [ "${#vars[@]}" -gt 2 ] || continue
        gr_graphql "$TMPD/rule.json" "query(\$ids: [ID!]!, \$field: String!) { nodes(ids: \$ids) { ... on Issue { $fields } } }" "${vars[@]}" \
          || { echo "rule ${name}: issue fetch failed: $(gr_graphql_error "$TMPD/rule.json")"; return 2; }
        jq '{data: {search: {nodes: .data.nodes}}}' "$TMPD/rule.json" > "$TMPD/rule.tmp" && mv "$TMPD/rule.tmp" "$TMPD/rule.json"
        count="$(jq -r '.data.search.nodes | length' "$TMPD/rule.json" 2>/dev/null)"
        [[ "$count" =~ ^[0-9]+$ ]] || { echo "rule ${name}: unrecognised issue fetch response"; return 2; }
      elif [ "$page" = 1 ]; then _ar_trace "rule ${name}: ${count} fetched"; else _ar_trace "rule ${name}: page ${page}: ${count} fetched"; fi
      k=0
      while [ "$k" -lt "$count" ]; do
        jq ".data.search.nodes[$k]" "$TMPD/rule.json" > "$TMPD/issue.json"
        k=$((k+1))
        sid="$(jq -r '"\(.repository.nameWithOwner // "")#\(.number // "")"' "$TMPD/issue.json")"
        [[ "$sid" =~ ^[A-Za-z0-9-]+/[A-Za-z0-9._-]+#[0-9]+$ ]] || { _ar_trace "  ?  skip  not an issue"; continue; }
        if [ "$action" = address-feedback ]; then
          reason="$(gr_feedback_next "$TMPD/issue.json" "$sid" "$trusted")" || { _ar_trace "  ${sid}  skip  ${reason}"; continue; }
        fi
        if gr_blocked "$slug" "$idx" "$sid"; then
          _ar_trace "  ${sid}  skip  waiting for changed inputs"
          continue
        fi
        if [ "$action" = implement-next ]; then
          hit="$(queue_lookup ticket "$sid")"
          if [ -n "$hit" ] && ! _gr_rejection_expired "$TMPD/issue.json" "$sid" "${hit%%	*}"; then
            _ar_trace "  ${sid}  skip  already queued (${hit%%	*})"
            continue
          fi
        fi
        if reason="$(gr_eval "$TMPD/issue.json" "$p" "$slug" "$idx")" && reason="$(_gr_kind_skip "$TMPD/issue.json" "$slug")"; then
          if [ -z "$pick" ]; then
            pick="$(printf '%s\t%s' "$name" "$sid")"
            _ar_trace "  ${sid}  PICK"
            [ "${AR_EVAL_ALL:-0}" = 1 ] || { printf '%s\n' "$pick"; return 0; }
          else
            _ar_trace "  ${sid}  eligible"
          fi
        else
          _ar_trace "  ${sid}  skip  ${reason}"
        fi
      done
    done
    j=$((j+1))
  done
  [ -n "$pick" ] || return 1
  printf '%s\n' "$pick"
}

# Comments with their edit history, shared by both fetches below.
GR_COMMENT_FIELDS='comments(last: 100) { totalCount nodes { createdAt body author { login }
        userContentEdits(first: 20) { totalCount nodes { editor { login } } } } }'

# Fetch rule inputs and the text/edit history together. GraphQL merges overlapping
# selections (comments and reopen history) into a single response.
gr_issue_fetch() {
  local out="$1" repo="$2" num="$3" slug="$4" idx="$5" board decl="" extra=""
  local -a vars
  vars=(-f "o=${repo%%/*}" -f "r=${repo#*/}" -F "n=$num")
  board="$(gr_board "$slug" "$idx")"
  if [ -n "$board" ]; then
    decl=', $field: String!'
    vars+=(-f "field=$(printf '%s' "$board" | cut -f3)")
  fi
  if [ "$(gr_job_action "$slug" "$idx")" = address-feedback ]; then
    extra='feedbackPrs: closedByPullRequestsReferences(first: 10, includeClosedPrs: true) { nodes {
        number state merged isCrossRepository headRefName createdAt
        repository { nameWithOwner } headRepository { nameWithOwner } } }
      refPrs: timelineItems(itemTypes: [CROSS_REFERENCED_EVENT], last: 50) { nodes { ... on CrossReferencedEvent {
        source { ... on PullRequest { number state merged isCrossRepository headRefName createdAt
          repository { nameWithOwner } headRepository { nameWithOwner } } } } } }'
  fi
  gr_graphql "$out" "query(\$o: String!, \$r: String!, \$n: Int!$decl) { repository(owner: \$o, name: \$r) { issue(number: \$n) {
      $(_gr_fields "$slug" "$idx")
      userContentEdits(first: 100) { totalCount nodes { editor { login } } }
      edits: timelineItems(itemTypes: [RENAMED_TITLE_EVENT, LABELED_EVENT, UNLABELED_EVENT], first: 100) {
        totalCount nodes { __typename ... on RenamedTitleEvent { actor { login } } ... on LabeledEvent { actor { login } } ... on UnlabeledEvent { actor { login } } } }
      $GR_COMMENT_FIELDS
      cycle: timelineItems(itemTypes: [REOPENED_EVENT], last: 1) { nodes { ... on ReopenedEvent { createdAt } } }
      $extra
    } } }" "${vars[@]}"
}

# Bind approval to the fetched content, trust inputs and feedback target. Board
# and assignment facts are checked against current predicates independently.
gr_pick_digest() {
  jq -ceS --arg trusted "$(_arcl "projects.$2.job.$3.trusted_authors")" '
    .data.repository.issue | select(.id != null) |
    {id, title, body, author, labels, comments, edits, userContentEdits,
     reopens, feedbackPrs, refPrs, trusted:$trusted}' "$1" |
    shasum -a 256 | cut -d' ' -f1
}

# Search-only qualifiers cannot all be reproduced from issue fields. Check
# membership by immutable ID within the same bounded window used by selection.
gr_query_contains() {
  local q="$1" id="$2" page=0 after="" file="$TMPD/membership.json"
  local -a vars
  while [ "$page" -lt "$GR_MAX_PAGES" ]; do
    vars=(-f "q=$q" -F "n=$GR_PAGE_SIZE")
    [ -z "$after" ] || vars+=(-f "after=$after")
    gr_graphql "$file" 'query($q: String!, $n: Int!, $after: String) {
      search(query: $q, type: ISSUE, first: $n, after: $after) {
        pageInfo { hasNextPage endCursor } nodes { ... on Issue { id } }
      } }' "${vars[@]}" || return 1
    jq -e '.data.search | (.nodes|type) == "array" and (.pageInfo.hasNextPage|type) == "boolean"' "$file" >/dev/null || return 1
    jq -e --arg id "$id" 'any(.data.search.nodes[]; .id == $id)' "$file" >/dev/null && return 0
    jq -e '.data.search.pageInfo.hasNextPage' "$file" >/dev/null || return 5
    after="$(jq -er '.data.search.pageInfo.endCursor // empty' "$file")" || return 1
    page=$((page+1))
  done
  return 5
}

# gr_untrusted_reason <issue-json (gr_issue_fetch)> <trusted-logins newline list> — empty when the
# author and every editor of the title, body and labels is trusted. Logins only, never names.
gr_untrusted_reason() {
  [ -n "$2" ] || { echo "no trusted_authors configured"; return 0; }
  jq -r --arg t "$2" '
    ($t | ascii_downcase | split("\n") | map(select(. != ""))) as $ok
    | .data.repository.issue as $i
    | def trusted(l): (l // "" | ascii_downcase) as $l | $l != "" and ($ok | index($l)) != null;
      if (trusted($i.author.login) | not) then "created by \($i.author.login // "(deleted user)"), not a trusted author"
      elif ($i.userContentEdits.totalCount // 0) > ($i.userContentEdits.nodes | length) then "edit history truncated; cannot verify edits"
      elif ($i.edits.totalCount // 0) > ($i.edits.nodes | length) then "edit history truncated; cannot verify edits"
      else [($i.userContentEdits.nodes[]? | .editor.login), ($i.edits.nodes[]? | .actor.login)
            | select(trusted(.) | not)] as $bad
           | if ($bad | length) == 0 then empty
             else "edited by \($bad[0] // "(deleted user)"), not a trusted author" end
      end' "$1"
}

# --- address-feedback -----------------------------------------------------------------------------
# One fetch feeds the queue item, both trust checks and the branch decision, so the model reads
# exactly the text that was checked and the branch comes from GitHub's PR fields, never issue text.

# _GR_FEEDBACK_JQ — defines $r (latest reopen), $w (the close it undid; $r if none is known; $since
# when that is later) and $fb (comments after $w) on the issue: a fetch or a search node. Needs
# --arg since: "", or the ISO time an earlier run of this reopen covered. The window starts at the close, not the reopen: GitHub's
# "Reopen with comment" stamps the comment at, or a second before, the reopen. Our own comments
# (_GR_OWN_JQ) are dropped first.
_GR_FEEDBACK_JQ="$_GR_OWN_JQ"'
  ((.data.repository.issue // .) | ([.comments.nodes[]? | select(own)] | length) as $n
    | if $n == 0 then . else .comments.nodes |= map(select(own | not)) | .comments.totalCount -= $n end) as $i
  | ([$i.reopens.nodes[]? | select(.__typename == "ReopenedEvent")] | max_by(.createdAt)) as $ev
  | ($ev.createdAt // "") as $r
  | ([$i.reopens.nodes[]? | select(.__typename == "ClosedEvent" and .createdAt <= $r) | .createdAt] | max // $r) as $c
  | ([$c, $since] | max) as $w
  | [$i.comments.nodes[]? | select($r != "" and .createdAt > $w)] as $fb'

# gr_feedback_state <fetch-json> [since] — "ok", or why the issue is no longer eligible (re-checked on the
# fetch: the issue may have changed since selection).
gr_feedback_state() {
  jq -r --arg since "${2:-}" "$_GR_FEEDBACK_JQ"'
    | if $r == "" then "never reopened"
      elif ($i.state // "") != "OPEN" then "not open"
      elif ([$i.reopens.nodes[]? | select(.__typename == "ClosedEvent" and .createdAt > $r)] | length) > 0 then "closed again since the last reopen"
      elif ($fb | length) == 0 then (if $since == "" then "no comment since it was closed" else "no comment since \($since)" end)
      else "ok" end' "$1" 2>/dev/null || echo "unreadable issue JSON"
}

# gr_feedback_untrusted_reason <fetch-json> <trusted-logins newline list> [since] — empty when the reopener
# and every author and editor of a comment since the close the reopen undid is trusted. A truncated comment list
# that may hide part of the feedback fails closed.
gr_feedback_untrusted_reason() {
  [ -n "$2" ] || { echo "no trusted_authors configured"; return 0; }
  jq -r --arg t "$2" --arg since "${3:-}" "$_GR_FEEDBACK_JQ"'
    | ($t | ascii_downcase | split("\n") | map(select(. != ""))) as $ok
    | def trusted(l): (l // "" | ascii_downcase) as $l | $l != "" and ($ok | index($l)) != null;
      if (trusted($ev.actor.login) | not) then "reopened by \($ev.actor.login // "(deleted user)"), not a trusted author"
      elif ($i.comments.totalCount // 0) > ($i.comments.nodes | length)
           and (($i.comments.nodes[0].createdAt // "") > $w) then "comment history truncated; cannot verify feedback"
      elif ([$fb[] | select((.userContentEdits.totalCount // 0) > (.userContentEdits.nodes | length))] | length) > 0
        then "comment edit history truncated; cannot verify edits"
      else [($fb[] | .author.login, (.userContentEdits.nodes[]? | .editor.login)) | select(trusted(.) | not)] as $bad
           | if ($bad | length) == 0 then empty
             else "feedback comment by \($bad[0] // "(deleted user)"), not a trusted author" end
      end' "$1"
}

# gr_feedback_newest <fetch-json> [since] — epoch of the newest feedback comment.
gr_feedback_newest() {
  epoch_of_iso "$(jq -r --arg since "${2:-}" "$_GR_FEEDBACK_JQ"' | [$fb[].createdAt] | max // ""' "$1" 2>/dev/null)"
}

# gr_feedback_md <fetch-json> [since] — the feedback comments as markdown, oldest first.
gr_feedback_md() {
  jq -r --arg since "${2:-}" "$_GR_FEEDBACK_JQ"'
    | "Reopened \($r) by @\($ev.actor.login // "unknown"). Comments since \(if $since == "" then "it was closed" else "the last feedback run" end) (\($w)):\n",
      ($fb | sort_by(.createdAt)[] | "### @\(.author.login // "unknown") — \(.createdAt)\n\n\(.body // "")\n")' "$1"
}

# gr_trusted_comments_md <fetch-json> <trusted-logins newline list> [since] — the issue's comments as a
# "## Comments" markdown section: only those whose author and every editor is trusted. Untrusted and
# unfetched comments are counted, never shown, so a reader knows context is missing. Comments that
# gr_feedback_md prints are left out. Prints nothing when there are none.
gr_trusted_comments_md() {
  jq -r --arg t "$2" --arg since "${3:-}" "$_GR_FEEDBACK_JQ"'
    | ($t | ascii_downcase | split("\n") | map(select(. != ""))) as $ok
    | def trusted(l): (l // "" | ascii_downcase) as $l | $l != "" and ($ok | index($l)) != null;
      (($i.comments.nodes // []) - $fb | sort_by(.createdAt)) as $all
    | [$all[] | select(trusted(.author.login)
                       and (.userContentEdits.totalCount // 0) <= (.userContentEdits.nodes // [] | length)
                       and all(.userContentEdits.nodes[]?; trusted(.editor.login)))] as $kept
    | (($all | length) - ($kept | length)) as $untrusted
    | (($i.comments.totalCount // 0) - ($i.comments.nodes // [] | length)) as $unfetched
    | if ($all | length) == 0 and $unfetched <= 0 then empty else
        "\n## Comments",
        ($kept[] | "\n### @\(.author.login) — \(.createdAt)\n\n\(.body // "")"),
        (if $untrusted > 0 then "\n_\($untrusted) comment(s) by accounts outside trusted_authors omitted._" else empty end),
        (if $unfetched > 0 then "\n_\($unfetched) earlier comment(s) not fetched._" else empty end)
      end' "$1"
}

# gr_feedback_branch <fetch-json> <slug> <branch-prefix> — "<mode>|<branch>|<original PR>|<PR repo>"
# (not tab: `read` collapses the empty branch field), where mode is "reuse" for the newest
# still-open, same-repo, non-fork PR on a branch under the prefix (confined-push.sh can push nothing
# else), else "new" with an empty branch. The PR number is the newest referencing PR in the
# project's repos, or empty. Referencing means a closing reference, or a mention from a PR on one of
# our own branches: a PR against a non-default base_branch is linked only by the mention. A reuse
# candidate is not yet trusted: see gr_branch_pusher_verdict.
gr_feedback_branch() {
  local repos row mode br pr prrepo
  repos="$(gr_project_repos "$2")"
  row="$(jq -r --arg repos "$repos" --arg pre "$3/" '
    ($repos | split("\n") | map(select(. != ""))) as $ok
    | def ours: (.isCrossRepository | not)
        and ((.headRepository.nameWithOwner // "") | ascii_downcase) == ((.repository.nameWithOwner // "") | ascii_downcase)
        and ((.headRefName // "") | startswith($pre));
      .data.repository.issue as $i
    # Closing references, plus mentioning PRs on one of our own branches (a base_branch job PR,
    # whose closing keyword GitHub ignores). Any other mention is not a PR this issue follows up.
    | [($i.feedbackPrs.nodes[]?), ($i.refPrs.nodes[]? | .source | select(.number? != null) | select(ours))]
    | map(select(((.repository.nameWithOwner // "") | ascii_downcase) as $n | $ok | index($n) != null))
    | unique_by([(.repository.nameWithOwner // "" | ascii_downcase), .number])
    | sort_by(.createdAt) | reverse as $prs
    | ([$prs[] | select(.state == "OPEN" and (.merged | not) and ours)] | first) as $open
    | if $open then "reuse|\($open.headRefName)|\($open.number)|\($open.repository.nameWithOwner | ascii_downcase)"
      else "new||\($prs[0].number // "")|" end' "$1" 2>/dev/null)" || return 1
  IFS="|" read -r mode br pr prrepo <<< "$row"
  [[ "$pr" =~ ^[0-9]*$ ]] || pr=""
  if [ "$mode" = reuse ] && ! { [[ "$br" =~ ^[A-Za-z0-9._/-]+$ ]] && [[ "$br" != *..* ]]; }; then
    mode=new br=""
  fi
  [[ "$prrepo" =~ ^[a-z0-9._-]+/[a-z0-9._-]+$ ]] || prrepo=""
  [ "$mode" = reuse ] && [ -n "$prrepo" ] || { mode=new br=""; }
  printf '%s|%s|%s|%s\n' "$mode" "$br" "$pr" "$prrepo"
}

# gr_branch_pusher_verdict <owner/repo> <branch> — "ok" when the repository activity API names the
# gh user as the actor of every push, creation and force push on the branch; otherwise why not.
# A reused branch is checked out and built in an unattended run, and the prefix only constrains
# what confined-push.sh pushes, not what others can push, so its code is trusted only when every
# write to it was ours. Commit author fields can be forged; the pusher cannot. Unknown fails closed.
gr_branch_pusher_verdict() {
  local me acts
  me="$(gr_my_login)" || { echo "own GitHub login unknown"; return 0; }
  acts="$(with_timeout "$GR_GH_TIMEOUT" gh api "repos/$1/activity?ref=refs/heads/$2&per_page=100" 2>/dev/null)" \
    || { echo "branch activity unavailable"; return 0; }
  printf '%s' "$acts" | jq -r --arg me "$(_gr_lower "$me")" '
    if type != "array" then "branch activity unreadable"
    elif length == 0 then "no branch activity recorded"
    elif length >= 100 then "branch activity truncated"
    else ([.[] | (.actor.login // "") | ascii_downcase | select(. != $me)] | first) as $o
      | if $o == null then "ok" elif $o == "" then "pushed by an unknown user" else "pushed by \($o)" end
    end' 2>/dev/null || echo "branch activity unreadable"
}

# Ignore assignment, board transitions, updatedAt and untrusted comments.
gr_block_digest() {
  jq -ceS --arg trusted "$(_arcl "projects.$2.job.$3.trusted_authors")" "$_GR_OWN_JQ"'
    ($trusted | ascii_downcase | split("\n")) as $ok |
    def trusted: (.login // "" | ascii_downcase) as $l | $l != "" and ($ok | index($l)) != null;
    .data.repository.issue | select(.id) |
    {id,title,body,labels,blockedBy,cycle,reopens,feedbackPrs,refPrs,
     comments:[.comments.nodes[]? | select((.author | trusted)
       and (own | not)
       and (.userContentEdits.totalCount // 0) <= (.userContentEdits.nodes // [] | length)
       and all(.userContentEdits.nodes[]?; .editor | trusted))]}' "$1" | shasum -a 256 | cut -d' ' -f1
}

gr_blocked() {
  local file="$EA_AGENT_DIR/state/blocked/$1.$(_arc "projects.$1.job.$2.id")-${3/\//_}.json" digest
  [ -f "$file" ] || return 1
  gr_issue_fetch "$TMPD/current.json" "${3%#*}" "${3##*#}" "$1" "$2" || return 0
  digest="$(gr_block_digest "$TMPD/current.json" "$1" "$2")" || return 0
  [ "$digest" = "$(jq -r .digest "$file")" ] && return 0
  return 1
}
