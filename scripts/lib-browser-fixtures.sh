# Only trusted configuration selects helpers. No report text crosses this boundary.
fixture_command() {
  local command
  command="$(_arc "$P.browser.fixtures.$1")"
  [ -n "$command" ] || return 1
  ( cd "$WT" && with_timeout 60 env -i "${SERVE_ENV[@]}" EA_FIXTURE_ID="$FIXTURE_ID" \
      EA_BROWSER_URL="$(_arc "$P.browser.url")" bash -c "$command" ) </dev/null >/dev/null 2>&1
}

fixture_prepare() {
  [ "$FIXTURE_RETRY" = 1 ] || return 0
  [ "$(remote_head)" = "$sha" ] || { BT="head moved before fixture retry"; return 1; }
  FIXTURE_ID="$(basename "$WT")"
  fixture_command probe && return 0
  FIXTURE_ACTIVE=1
  fixture_command setup && fixture_command probe && return 0
  BT="required browser fixtures unavailable"
  return 1
}

# Keep only ordinal, outcome and head. Free-form observations may include credentials.
# Sets DEFERRED to the positions of the criteria that need a deployed environment ("2, 5"). They do
# not block, but need at least one pass beside them.
browser_coverage() {
  local dir="$D/coverage/$sha" report verdict=unavailable
  case "$BT" in pass|fail|env) verdict="$BT" ;; esac
  mkdir -p "$dir" && report="$(mktemp "$dir/attempt.XXXXXXXX")" || return 1
  jq -Rn --arg head "$sha" --arg verdict "$verdict" '
    [inputs] as $lines |
    [$lines[] | capture("^CRITERION: (?<state>pass|fail|missing_fixture|untested|deferred)( |$)") | .state] as $criteria |
    (if $verdict=="env" or $verdict=="unavailable" then $verdict
     elif ($criteria | index("fail")) then "fail"
     elif ($criteria | index("missing_fixture") or index("untested"))
       or any($lines[]; test("not exercised: no local data"; "i")) then "missing"
     elif ($criteria | index("deferred")) and ($criteria | index("pass") | not) then "missing"
     else $verdict end) as $result |
    {head:$head, verdict:$result, criteria:$criteria}' < "$D/browser-report.md" > "$report" || return 1
  DEFERRED="$(jq -r '[.criteria | to_entries[] | select(.value == "deferred") | .key + 1] | join(", ")' "$report")" || return 1
  case "$BT" in pass|fail) BT="$(jq -er .verdict "$report")" || return 1 ;; esac
}
