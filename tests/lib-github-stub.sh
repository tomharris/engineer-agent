#!/bin/bash
# Stateful `gh` stub for the github-issues implement-next suites (sourced, not run: run-all.sh only
# runs *.test.sh). gh_stub_install <bin-dir> writes the stub; mkissue writes fixtures.
#
# State under $ST (owner/repo is always acme/web):
#   issues/<N>.json   GraphQL Issue node fixture (search + fetch)
#   <N>.assignees     comma-separated logins            <N>.status   board status ("" = not on board)
#   <N>.state         OPEN | CLOSED                     search       issue numbers every search returns (paged by -F n)
#   <N>.archived      present = its board item is archived (reported only if the query asks)
#   board_queries     board filters asked for (logged)  board_fail   board query errors
#   board_lies        board returns every issue, whatever the filter
#   flaky             "<n> <query fragment>": the next n matching GraphQL calls fail with the stderr in
#                     flaky_err and no body; every matching call adds a line to flaky_calls
#   race_on_assign    an assign also adds "other"       me           own login (default tom)
# Writes are logged to $REQ_LOG as "<VERB> <what>".

gh_stub_install() {
  cat > "$1/gh" <<'EOF'
#!/bin/bash
capture() {
  [ -z "${EA_CAPTURE:-}" ] || cp -R "$EA_AGENT_DIR" "$EA_CAPTURE/$1"
}
[ "$1" = api ] || exit 1
shift
method=GET; path=""; query=""
while [ $# -gt 0 ]; do
  case "$1" in
    -X) method="$2"; shift 2 ;;
    -f|-F) k="${2%%=*}"; v="${2#*=}"
           case "$k" in query) query="$v" ;; "ids[]") F_ids="${F_ids:+$F_ids }$v" ;; *) printf -v "F_${k%\[\]}" "%s" "$v" ;; esac; shift 2 ;;
    --jq) jqf="$2"; shift 2 ;;
    *) path="$1"; shift ;;
  esac
done
me="$(cat "$ST/me" 2>/dev/null || echo tom)"
node() {  # node <N> — the fixture with live assignees/board/state
  local arch=null
  case "$query" in *isArchived*) [ -f "$ST/$1.archived" ] && arch=true || arch=false ;; esac
  jq --arg a "$(cat "$ST/$1.assignees")" --arg s "$(cat "$ST/$1.status")" --arg st "$(cat "$ST/$1.state")" --argjson arch "$arch" '
    .state = $st
    | .assignees = {totalCount: ($a | split(",") | map(select(. != "")) | length), nodes: ($a | split(",") | map(select(. != "")) | map({login: .}))}
    | .projectItems = {nodes: (if $s == "" then [] else [{id: "PI_\(.number)", project: {id: "PVT_1", number: 3, owner: {login: "acme"}}, status: {name: $s}} + (if $arch == null then {} else {isArchived: $arch} end)] end)}' \
    "$ST/issues/$1.json"
}
opt_name() { case "$1" in o1) echo Todo ;; o2) echo "In Progress" ;; o3) echo Ready ;; esac; }
if [ "$path" = user ]; then echo "$me"; exit 0; fi
case "$path" in
  repos/acme/web/pulls/9)
    jq -n --arg br "$(cat "$ST/pushed")" --arg base "$(cat "$ST/base")" '
      {state:"open",draft:true,number:9,base:{repo:{full_name:"acme/web"},ref:$base},
       head:{repo:{full_name:"acme/web"},ref:$br,sha:("b"*40)}}'
    exit ;;
  repos/acme/web/pulls\?*)
    [ ! -f "$ST/pr_outage" ] || exit 1
    jq -n --arg br "$(cat "$ST/pushed")" --arg base "$(cat "$ST/base")" '
      [{state:"open", number:9, body:"Closes: acme/web#1",
        base:{repo:{full_name:"acme/web"},ref:$base},
        head:{repo:{full_name:"acme/web"},ref:$br,sha:("b"*40)}}]'
    exit ;;
  repos/acme/web/activity\?*)   # $ST/activity: the branch's activity JSON; absent = API error
    printf '%s\n' "$path" >> "$ST/activity_reqs"
    [ -f "$ST/activity" ] && { cat "$ST/activity"; exit 0; }; exit 1 ;;
esac
if [ "$path" = graphql ]; then
  if [ -s "$ST/flaky" ]; then
    read -r n frag < "$ST/flaky"
    case "$query" in *"$frag"*)
      echo call >> "$ST/flaky_calls"
      if [ "$n" -gt 0 ]; then echo "$((n-1)) $frag" > "$ST/flaky"; cat "$ST/flaky_err" >&2; exit 1; fi ;;
    esac
  fi
  case "$query" in
    *"search(query"*)
      [ -f "$ST/search_fail" ] && { echo '{"errors":[{"message":"boom"}]}'; exit 1; }
      printf '%s\n' "${F_q}" >> "$ST/queries"
      # Pages of $F_n; the cursor is the offset of the next page.
      for n in $(cat "$ST/search"); do node "$n"; done \
        | jq -s --argjson off "${F_after:-0}" --argjson size "${F_n:-100}" '
            {data: {search: {nodes: .[$off:$off+$size],
              pageInfo: {hasNextPage: (length > $off + $size), endCursor: "\($off + $size)"}}}}' ;;
    *"items(first"*)   # board items: OPEN, unarchived fixtures whose status is in the filter, by number
      [ -f "$ST/board_fail" ] && { echo '{"errors":[{"message":"board boom"}]}'; exit 1; }
      printf '%s\n' "$F_bq" >> "$ST/board_queries"
      want="${F_bq#*:}"; want="${want% is:issue is:open}"
      for f in "$ST"/issues/*.json; do
        n="$(basename "$f" .json)"
        [ -f "$ST/board_lies" ] || { [ "$(cat "$ST/$n.state")" = OPEN ] && [ ! -f "$ST/$n.archived" ] \
          && printf '%s' ",$want," | grep -qF ",\"$(cat "$ST/$n.status")\","; } || continue
        echo "$n"
      done | sort -n | jq -R '{content: {id: "I_\(.)"}}' \
        | jq -s --argjson off "${F_after:-0}" --argjson size "${F_n:-100}" '
            {data: {repositoryOwner: {projectV2: {items: {nodes: .[$off:$off+$size],
              pageInfo: {hasNextPage: (length > $off + $size), endCursor: "\($off + $size)"}}}}}}' ;;
    *"nodes(ids"*)
      printf '%s\n' "$F_ids" >> "$ST/fetched_ids"
      for i in $F_ids; do node "${i#I_}"; done | jq -s '{data: {nodes: .}}' ;;
    *"repositoryOwner"*)
      echo '{"data":{"repositoryOwner":{"projectV2":{"id":"PVT_1","field":{"id":"F_1","options":[{"id":"o1","name":"Todo"},{"id":"o2","name":"In Progress"},{"id":"o3","name":"Ready"}]}}}}}' ;;
    *"addProjectV2ItemById"*)
      n="${F_c#I_}"; echo Todo > "$ST/$n.status"; echo "ADD $n" >> "$REQ_LOG"
      jq -n --arg n "$n" '{data: {addProjectV2ItemById: {item: {id: "PI_\($n)"}}}}' ;;
    *"updateProjectV2ItemFieldValue"*)
      n="${F_i#PI_}"; opt_name "${F_o}" > "$ST/$n.status"; echo "STATUS $n $(cat "$ST/$n.status")" >> "$REQ_LOG"
      if [ "$F_o" = o2 ]; then capture status; else capture rollback; fi
      echo '{"data":{"updateProjectV2ItemFieldValue":{"projectV2Item":{"id":"x"}}}}' ;;
    *"node(id"*)
      node "${F_id#I_}" | jq '{data: {node: {projectItems: (.projectItems | .nodes |= map(.project = {id: .project.id}))}}}' ;;
    *"repository(owner"*)
      # Comments come back only if the query asks for them. Not `$(case … in pat) …)`: bash 3.2
      # misparses a case pattern inside $().
      c=false; case "$query" in *"comments("*) c=true ;; esac
      node "${F_n}" | jq --argjson c "$c" \
        '{data: {repository: {issue: (if $c then . else del(.comments) end)}}}' ;;
    *) echo '{"errors":[{"message":"unknown query"}]}'; exit 1 ;;
  esac
  exit 0
fi
n="$(printf '%s' "$path" | sed -nE 's#^repos/acme/web/issues/([0-9]+).*#\1#p')"
case "$method $path" in
  "GET repos/acme/web/issues/"*)
    jq -n --arg a "$(cat "$ST/$n.assignees")" --arg st "$(cat "$ST/$n.state" | tr '[:upper:]' '[:lower:]')" --arg n "$n" \
      '{state: $st, node_id: "I_\($n)", assignees: ($a | split(",") | map(select(. != "")) | map({login: .}))}' ;;
  "POST repos/acme/web/issues/"*"/assignees")
    echo "ASSIGN $n ${F_assignees}" >> "$REQ_LOG"
    a="$(cat "$ST/$n.assignees")"; [ -f "$ST/race_on_assign" ] && a="${a:+$a,}other"
    echo "${a:+$a,}${F_assignees}" > "$ST/$n.assignees"; capture assign; echo '{}' ;;
  "DELETE repos/acme/web/issues/"*"/assignees")
    echo "UNASSIGN $n ${F_assignees}" >> "$REQ_LOG"
    tr ',' '\n' < "$ST/$n.assignees" | grep -vxF "${F_assignees}" | paste -sd, - > "$ST/$n.assignees.tmp"
    mv "$ST/$n.assignees.tmp" "$ST/$n.assignees"; capture unassign; echo '{}' ;;
  *) echo '{"message":"Not Found"}'; exit 1 ;;
esac
EOF
  chmod +x "$1/gh"
}

# mkissue <N> [author] [labels csv] [jq filter applied to the fixture]
mkissue() {
  mkdir -p "$ST/issues"
  jq -n --argjson n "$1" --arg au "${2:-lead}" --arg l "${3:-}" '
    {id: "I_\($n)", number: $n, title: "Fix thing \($n)", body: "Do it.\n- [ ] works", url: "https://github.com/acme/web/issues/\($n)",
     createdAt: "2025-11-01T10:00:00Z", updatedAt: "2025-11-01T10:00:00Z",
     repository: {nameWithOwner: "acme/web"}, author: {login: $au},
     labels: {nodes: ($l | split(",") | map(select(. != "")) | map({name: .}))},
     milestone: null, issueType: {name: "Bug"},
     closedByPullRequestsReferences: {totalCount: 0}, linkedBranches: {totalCount: 0},
     xrefs: {totalCount: 0, nodes: []}, blockedBy: {totalCount: 0, nodes: []},
     userContentEdits: {totalCount: 0, nodes: []}, edits: {totalCount: 0, nodes: []}}' \
    | jq "${4:-.}" > "$ST/issues/$1.json"
  : > "$ST/$1.assignees"; echo OPEN > "$ST/$1.state"; echo "${GH_STUB_STATUS-Ready}" > "$ST/$1.status"
}
