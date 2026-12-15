#!/bin/bash
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1
if ! python3 -c 'import sqlite3, sys; assert sys.version_info >= (3, 9)' 2>/dev/null; then
  echo "SKIP: workflow prototype requires Python 3.9+ with sqlite3"
  exit 0
fi
python3 -B tests/workflow_store_test.py -v || exit 1
python3 -B tests/workflow_capacity_test.py -v || exit 1
exec python3 -B tests/workflow_history_test.py -v
