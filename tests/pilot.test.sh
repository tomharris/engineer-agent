#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
actual="$(python3 -B scripts/workflow_pilot.py <<'JSON'
{"item":"one.md","issue":"a/b#1","cycle":null,"history":[{"event":"queued","recorded_at":5},{"event":"pipeline_started","head":"abc"},{"event":"ready","head":"abc","recorded_at":22},{"event":"merged"}]}
{"item":"two.md","issue":"a/b#1","cycle":100,"history":[{"event":"queued","recorded_at":100},{"event":"approved"},{"event":"retry"},{"event":"pipeline_started","head":"abc"},{"event":"ready","head":"def","recorded_at":150}]}
{"item":"three.md","issue":"a/b#2","cycle":null,"history":[]}
JSON
)"
jq -e '. == {"attempts":3,"feedback":1,"unknown":1,"ready_seconds":[17,50],"first_pass":1,"interventions":1,"recovered":1,"merged_issues":["a/b#1"]}' <<< "$actual"
