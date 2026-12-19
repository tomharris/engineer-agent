#!/bin/bash
# delegate.sh — send one-off requests to an external coding agent (codex) under a supervised,
# read-only sandbox. See docs/architecture/external-agents.md.
#
#   delegate.sh ask "<question>" [--project P | --cwd DIR] [--session NAME]
#   delegate.sh review [--project P | --cwd DIR] [--base B | --commit SHA | --uncommitted] [instructions]
#   delegate.sh status|result|log <id>    delegate.sh list [--active]    delegate.sh sweep|setup
#
# Exit: 0 ok, 2 usage, 3 config/preflight/auth, 4 blocked (questions on stdout), 5 failed,
# 6 timeout/limit/budget, 7 cancelled.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib-paths.sh
. "${SCRIPT_DIR}/lib-paths.sh"
export EA_AGENT_DIR EA_CONFIG_FILE

PY="${EA_PYTHON:-python3}"
if ! "$PY" -c 'import sys; sys.exit(0 if sys.version_info >= (3, 9) else 1)' 2>/dev/null; then
  echo "delegate: python3 3.9+ is required" >&2
  exit 3
fi
# -I: ignore PYTHON* env and user site-packages.
exec "$PY" -I "${SCRIPT_DIR}/delegate.py" "$@"
