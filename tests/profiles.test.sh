#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
python3 -c 'import yaml' || { echo "SKIP: profiles require PyYAML"; exit 0; }
fixture=tests/fixtures/profiles.yaml
preview="$(python3 scripts/job_profiles.py < "$fixture")"
python3 -c '
import sys, yaml
jobs = yaml.safe_load(sys.stdin)["projects"]
assert jobs["api"]["jobs"] == [dict(id="build", integration="github-issues", action="implement-next",
    every="10m", trusted_authors=["alice","bob"], budget_usd=5, guards={"daily_cap":2},
    board={"owner":"demo","number":1}, after_pr={"mark_ready":False},
    rules=[dict(name="ready",query="label:ready",claim={"assign":"self"})])]
assert jobs["web"]["jobs"][0]["trusted_authors"] == ["alice"]
assert jobs["legacy"]["jobs"] == [dict(id="watch",integration="github-issues",action="watch",every="1h")]
' <<<"$preview"
for change in 's/\[alice\]/[mallory]/' 's/10m/10s/' 's/profile: standard/profile: absent/' 's/        profile: standard/        profile: standard\n        budget_usd: 9/'; do
  if sed "$change" "$fixture" | python3 scripts/job_profiles.py; then exit 1; fi
done
