#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
d="$(mktemp -d)"
trap 'rm -rf "$d"' EXIT
head=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
mkdir "$d/contract"
echo checked > "$d/contract/schema.out"
echo pass > "$d/ci.tsv"
echo '[{"criterion":"API","stage":"contract/schema","path":"api/*"},{"criterion":"UI","stage":"browser","path":"web/*"}]' > "$d/policy"
run() {
  python3 scripts/evidence.py "$d/policy" "$d" "$head" "$@"
}
printf 'api/spec\0' > "$d/paths"
run "$head" ci contract/schema
jq -e '.head=="aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" and .criteria==[{"criterion":"API","kind":"automated","artifact":"contract/schema.out"}]' "$d/evidence/$head/report.json"
if run "$head" ci; then exit 1; fi
jq -e '.criteria[0].kind=="unverified"' "$d/evidence/$head/report.json"
printf 'web/index\0' > "$d/paths"
if run "$head" ci; then exit 1; fi
echo pass > "$d/browser-report.md"
run "$head" ci browser
if run bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb ci browser; then exit 1; fi
