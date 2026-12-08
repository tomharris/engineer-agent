#!/bin/bash
# pr-feedback.sh — list a PR's open reviewer feedback for /engineer-agent vet-feedback.
#
# Read-only. Fetches inline review comments, review bodies and PR conversation comments (all
# paginated), and drops bots, the PR author's own comments, empty review bodies and comments in
# resolved review threads. Uses `gh --jq` only (no jq dependency).
#
# Usage: pr-feedback.sh <owner/repo> <pr-number>
# Output: two "# " header lines, then a TSV header and one row per comment, oldest first:
#   kind  id  thread  login  created_at  since  where  thread_state  author_replied  url  body
#   kind:           inline | review | conversation
#   thread:         root comment id of an inline thread (reply target); the id itself otherwise
#   since:          new (after the head commit's date) | old | ? (no commit date)
#   where:          path:line for inline; review state for review; empty for conversation
#   thread_state:   open | outdated | unknown (thread lookup failed) | n/a (not inline)
#   author_replied: yes when the PR author posted later in the same thread (inline) or later on
#                   the PR (review / conversation)
#   body:           tabs/newlines escaped by @tsv, so each comment is one row
# Exit: 0 ok, 2 usage, 3 a fetch failed (nothing printed: a partial list would hide feedback).
set -uo pipefail

R="${1:-}"; N="${2:-}"
case "$R" in */*) ;; *) R="" ;; esac
case "$N" in ''|*[!0-9]*) N="" ;; esac
[ -n "$R" ] && [ -n "$N" ] || { echo "usage: pr-feedback.sh <owner/repo> <pr-number>" >&2; exit 2; }
OWNER="${R%%/*}"; NAME="${R#*/}"

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
fail() { echo "pr-feedback.sh: $1 failed for ${R}#${N}" >&2; exit 3; }

gh pr view "$N" --repo "$R" --json author,commits \
  --jq '[.author.login, (.commits[-1].committedDate // "")] | @tsv' > "$TMP/meta" || fail "pr view"
IFS="$(printf '\t')" read -r AUTHOR LAST_COMMIT < "$TMP/meta"
[ -n "$AUTHOR" ] || fail "pr view"

gh api --paginate "repos/$R/pulls/$N/comments?per_page=100" --jq '.[] | ["inline", (.id|tostring),
  ((.in_reply_to_id // .id)|tostring), .user.login, .user.type, .created_at,
  (.path + ":" + ((.line // .original_line // "")|tostring)), .html_url, (.body // "")] | @tsv' \
  > "$TMP/inline" || fail "inline comments"
gh api --paginate "repos/$R/pulls/$N/reviews?per_page=100" --jq '.[] | select(.state != "PENDING")
  | ["review", (.id|tostring), (.id|tostring), .user.login, .user.type, (.submitted_at // ""),
  .state, .html_url, (.body // "")] | @tsv' > "$TMP/review" || fail "reviews"
gh api --paginate "repos/$R/issues/$N/comments?per_page=100" --jq '.[] | ["conversation",
  (.id|tostring), (.id|tostring), .user.login, .user.type, .created_at, "", .html_url,
  (.body // "")] | @tsv' > "$TMP/conversation" || fail "conversation comments"

# Thread state keyed by the thread's first comment id. A failed lookup keeps every comment
# (thread_state=unknown) rather than guessing which are resolved.
THREADS=ok
gh api graphql --paginate -f owner="$OWNER" -f name="$NAME" -F number="$N" -f query='
  query($owner: String!, $name: String!, $number: Int!, $endCursor: String) {
    repository(owner: $owner, name: $name) { pullRequest(number: $number) {
      reviewThreads(first: 100, after: $endCursor) {
        pageInfo { hasNextPage endCursor }
        nodes { isResolved isOutdated comments(first: 1) { nodes { databaseId } } } } } } }' \
  --jq '.data.repository.pullRequest.reviewThreads.nodes[]
    | [(.comments.nodes[0].databaseId|tostring),
       (if .isResolved then "resolved" elif .isOutdated then "outdated" else "open" end)] | @tsv' \
  > "$TMP/threads" 2>/dev/null || { THREADS=unknown; : > "$TMP/threads"; }

echo "# pr=${R}#${N} author=${AUTHOR} last_commit=${LAST_COMMIT:-?} threads=${THREADS}"
cat "$TMP/inline" "$TMP/review" "$TMP/conversation" | awk -F'\t' -v OFS='\t' \
  -v author="$AUTHOR" -v last="$LAST_COMMIT" -v threads="$THREADS" -v tfile="$TMP/threads" '
  BEGIN { while ((getline l < tfile) > 0) { split(l, t, "\t"); state[t[1]] = t[2] } }
  { kind[NR] = $1; id[NR] = $2; root[NR] = $3; login[NR] = $4; type[NR] = $5; at[NR] = $6
    where[NR] = $7; url[NR] = $8; body[NR] = $9; n = NR
    if ($4 == author) {
      if ($1 == "inline") { if ($6 > a_thread[$3]) a_thread[$3] = $6 }
      else if ($6 > a_top) a_top = $6
    } }
  END {
    for (i = 1; i <= n; i++) {
      if (type[i] == "Bot" || login[i] ~ /\[bot\]$/) { bots++; continue }
      if (login[i] == author) { own++; continue }
      if (kind[i] == "review" && body[i] == "") { empty++; continue }
      ts = "n/a"
      if (kind[i] == "inline") {
        ts = (threads == "unknown") ? "unknown" : ((root[i] in state) ? state[root[i]] : "open")
        if (ts == "resolved") { resolved++; continue }
        replied = (a_thread[root[i]] > at[i]) ? "yes" : "no"
      } else replied = (a_top > at[i]) ? "yes" : "no"
      since = (last == "") ? "?" : ((at[i] > last) ? "new" : "old")
      rows[++k] = at[i] "\t" kind[i] OFS id[i] OFS root[i] OFS login[i] OFS at[i] OFS since OFS \
        where[i] OFS ts OFS replied OFS url[i] OFS body[i]
    }
    fflush()
    printf "# skipped bots=%d own=%d resolved=%d empty_reviews=%d\n", bots, own, resolved, empty
    print "kind", "id", "thread", "login", "created_at", "since", "where", "thread_state",
      "author_replied", "url", "body"
    for (i = 1; i <= k; i++) print rows[i] | "sort -t \"\t\" -k1,1 -s | cut -f2-"
  }'
