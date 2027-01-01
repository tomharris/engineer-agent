#!/bin/bash
# lib-jira-api.sh — Jira Cloud REST over curl, shared by poll-jira.sh and lib-assign-rules.sh.
#
# Caller sets JIRA_SITE (host, no scheme), JIRA_API_BASE, JIRA_EMAIL, JIRA_TOKEN and TMPD.
#
# The credential goes to curl on STDIN via `--config -`, never in argv: an argv credential is
# readable by any other process on the box via `ps`, and this runs unattended.

# _jira_curl <out> <method> <url> [body] — writes the body to <out>, prints the HTTP status. A GET
# that gets no response, 429 or a gateway error is retried (EA_JIRA_ATTEMPTS, default 3): it is
# safe to repeat, as is a read sent as POST (jira_search sets _JIRA_READ). Writes are not, since
# Jira may have applied one whose response was lost.
_jira_curl() {
  local code try=1
  while :; do
    code="$(_jira_curl_once "$@")"
    { [ "$2" = GET ] || [ "${_JIRA_READ:-}" = 1 ]; } && [ "$try" -lt "${EA_JIRA_ATTEMPTS:-3}" ] || break
    case "$code" in 000|429|502|503|504) ;; *) break ;; esac
    try=$((try + 1)); sleep "${EA_JIRA_RETRY_DELAY:-2}"
  done
  printf '%s' "$code"
}

_jira_curl_once() {
  local out="$1" method="$2" url="$3" body="${4:-}" code
  if [ -n "$body" ]; then
    code="$(printf 'user = "%s:%s"\n' "$JIRA_EMAIL" "$JIRA_TOKEN" \
      | curl -sS --config - -o "$out" -w '%{http_code}' \
             -X "$method" -H 'Content-Type: application/json' -H 'Accept: application/json' \
             --max-time 60 --data-binary "$body" "$url" 2>"$TMPD/curlerr")"
  else
    code="$(printf 'user = "%s:%s"\n' "$JIRA_EMAIL" "$JIRA_TOKEN" \
      | curl -sS --config - -o "$out" -w '%{http_code}' \
             -X "$method" -H 'Accept: application/json' --max-time 60 "$url" 2>"$TMPD/curlerr")"
  fi
  printf '%s' "${code:-000}"
}

# jira_api <out> <method> <path-under-api-base> [body]
jira_api() { _jira_curl "$1" "$2" "https://${JIRA_SITE}${JIRA_API_BASE}${3}" "${4:-}"; }

# jira_site_api <out> <method> <path-from-site-root> — for endpoints outside the versioned API
# (e.g. /rest/dev-status/...).
jira_site_api() { _jira_curl "$1" "$2" "https://${JIRA_SITE}${3}" "${4:-}"; }

# jira_search <out> <jql> <maxResults> <fields-json> [nextPageToken] — one page of /search/jql.
jira_search() {
  local out="$1" jql="$2" mx="$3" fields="$4" token="${5:-}" body _JIRA_READ=1
  body="$(jq -nc --arg jql "$jql" --argjson mx "$mx" --argjson f "$fields" --arg tok "$token" \
    '{jql: $jql, maxResults: $mx, fields: $f} + (if $tok == "" then {} else {nextPageToken: $tok} end)')"
  jira_api "$out" POST "/search/jql" "$body"
}

# jira_error_text <file> — Jira's errorMessages and field errors from a response, one line,
# printable ASCII, at most 300 chars. Empty when there are none.
jira_error_text() {
  jq -r '[.errorMessages[]?, ((.errors // {}) | to_entries[] | "\(.key): \(.value)")] | join("; ")' "$1" 2>/dev/null \
    | LC_ALL=C tr -c '[:print:]' ' ' | cut -c1-300
}

# jira_transition_by_name <key> <name> — by target status name, then transition name,
# case-insensitively. rc 0 done, 4 no such transition from the current status, 1 API error
# (JIRA_HTTP holds the status, JIRA_ERR Jira's reason).
jira_transition_by_name() {
  local key="$1" id
  JIRA_ERR=""
  JIRA_HTTP="$(jira_api "$TMPD/tr.json" GET "/issue/${key}/transitions")"
  [ "$JIRA_HTTP" = 200 ] || { JIRA_ERR="$(jira_error_text "$TMPD/tr.json")"; return 1; }
  id="$(jq -r --arg n "$2" '($n | ascii_downcase) as $n
    | ([.transitions[]? | select((.to.name // "" | ascii_downcase) == $n)] + [.transitions[]? | select((.name // "" | ascii_downcase) == $n)])
    | .[0].id // empty' "$TMPD/tr.json")"
  [ -n "$id" ] || return 4
  JIRA_HTTP="$(jira_api "$TMPD/trp.json" POST "/issue/${key}/transitions" "$(jq -nc --arg id "$id" '{transition: {id: $id}}')")"
  [ "$JIRA_HTTP" = 204 ] || [ "$JIRA_HTTP" = 200 ] || { JIRA_ERR="$(jira_error_text "$TMPD/trp.json")"; return 1; }
}

# jira_add_comment <key> <body-file> — plain-text comment (API v2 body). rc 0 on 201.
jira_add_comment() {
  JIRA_HTTP="$(jira_api "$TMPD/comment.json" POST "/issue/$1/comment" "$(jq -Rsc '{body: .}' < "$2")")"
  [ "$JIRA_HTTP" = 201 ]
}

# jira_add_attachment <key> <file> <name> — uploads <file> as <name> (multipart; the credential still
# goes on stdin). rc 0 on 200; JIRA_HTTP holds the status.
jira_add_attachment() {
  JIRA_HTTP="$(printf 'user = "%s:%s"\n' "$JIRA_EMAIL" "$JIRA_TOKEN" \
    | curl -sS --config - -o "$TMPD/attachment.json" -w '%{http_code}' -X POST \
           -H 'X-Atlassian-Token: no-check' -H 'Accept: application/json' --max-time 60 \
           -F "file=@$2;filename=$3;type=text/plain" \
           "https://${JIRA_SITE}${JIRA_API_BASE}/issue/$1/attachments" 2>"$TMPD/curlerr")"
  [ "${JIRA_HTTP:-000}" = 200 ]
}

# jira_get_issue <key> <out> — the fields the cr-qa job reads, with the changelog for the
# authorship check. rc 0 on 200; JIRA_HTTP holds the status.
jira_get_issue() {
  JIRA_HTTP="$(jira_api "$2" GET "/issue/$1?fields=summary,description,comment,attachment,creator,status&expand=changelog")"
  [ "$JIRA_HTTP" = 200 ]
}

# jira_download_attachment <id> <out> — attachment bytes (≤1 MiB). The content endpoint redirects
# to a signed media URL; curl does not resend the credential to another host. rc 0 on 200.
jira_download_attachment() {
  JIRA_HTTP="$(printf 'user = "%s:%s"\n' "$JIRA_EMAIL" "$JIRA_TOKEN" \
    | curl -sS --config - -L --max-filesize 1048576 --max-time 60 -o "$2" -w '%{http_code}' \
           "https://${JIRA_SITE}${JIRA_API_BASE}/attachment/content/$1" 2>"$TMPD/curlerr")"
  [ "${JIRA_HTTP:-000}" = 200 ]
}
