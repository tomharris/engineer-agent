#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
jq -ec '.[]' tests/fixtures/coordinated.json | while read -r row; do
  actual="$(jq -r -f docs/coordinated.jq <<<"$row")"
  test "$actual" = "$(jq -r '.[1]' <<<"$row")"
done
