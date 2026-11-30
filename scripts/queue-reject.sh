#!/bin/bash
# queue-reject.sh <queue-item> — reject one draft: status, rejected_at, move to rejected/.
#
# The reason is the item's own rejected_reason, set by the caller, so no free text reaches argv.
# <queue-item> is reduced to a basename under drafts/. Exit 3 when it is not there.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
. "${SCRIPT_DIR}/lib-paths.sh"
. "${SCRIPT_DIR}/lib-queue.sh"

ITEM="$(basename -- "${1:-}")"
[[ "$ITEM" =~ ^[A-Za-z0-9._-]+\.md$ ]] || { echo "usage: queue-reject.sh <queue-item>" >&2; exit 2; }
DRAFT="${EA_AGENT_DIR}/queue/drafts/${ITEM}"
[ -f "$DRAFT" ] || { echo "queue-reject: ${ITEM} is not in drafts/" >&2; exit 3; }
reason="$(fm "$DRAFT" rejected_reason)"
queue_reject "$DRAFT" "${reason:-rejected via execute}"
