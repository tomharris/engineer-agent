#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
check() {
  local result
  result="$(printf '%s\n' "$2" | bash scripts/readiness.sh org/api "$3")"
  jq -e --arg expected "$1" '.decision==$expected and (.rationale|length)>0 and (.verification|length)>0' <<<"$result" >/dev/null
}
clear='Repository: org/api
Scope: single
Dependencies: ready
Acceptance: invalid requests return 400
Verification: run request specs'
check implement "$clear" trusted
check clarify "${clear/Acceptance:/Missing:}" trusted
check manual "${clear/api/web}" trusted
check blocked "${clear/ready/pending}" trusted
check split "${clear/single/multiple}" trusted
check manual "$clear" unavailable
check clarify "$clear
Scope: single" trusted
