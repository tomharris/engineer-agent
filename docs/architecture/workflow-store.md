# Workflow store prototype

## Runtime decision

Keep Python optional for now. Only the prototype needs Python 3.9+ with the standard
`sqlite3` module and its backup API. The dispatcher, job handlers and approval listener never
open this database. There is no import of queue items or replay of past picks.

On Linux, the prototype suite passed with Python 3.12.3 and SQLite 3.45.1. A cron job can
have a different PATH from an interactive shell. On macOS, check the interpreter available
to the LaunchAgent without assuming developer tools are installed. Before using this for
dispatch, run the following checks in both scheduler environments, record the actual
interpreter paths and versions, and decide how installation will handle a missing runtime.
A skipped suite leaves that environment unverified.

```sh
command -v python3
python3 -c 'import sys, sqlite3; print(sys.executable, sys.version, sqlite3.sqlite_version); assert sys.version_info >= (3, 9) and hasattr(sqlite3.Connection, "backup")'
bash tests/workflow-store.test.sh
```

## Try it locally

Use a private directory on a local filesystem with SQLite locking. Run from the repository root.

```sh
sandbox="$(mktemp -d)"
python3 scripts/workflow_store.py "$sandbox/workflows.db"
PYTHONPATH=scripts python3 -B - "$sandbox/workflows.db" <<'PY'
import hashlib
import sys
from contextlib import closing
from workflow_store import Store

with closing(Store(sys.argv[1])) as db:
    policy = hashlib.sha256(b'example policy').hexdigest()
    attempt = db.start("example/web#42", "initial", policy)
    lease = db.acquire(attempt, "demo", 60)
    db.transition(lease, "selected", "approval")
    db.renew(lease, 0)
    print(db.history(attempt))
PY
```

## Contract

- `start` normalizes the issue key to lowercase. Attempt keys are unique within that issue.
  Supply a stable key for each attempt, including a distinct key for a feedback cycle.
  After a conflict or restart, `lookup(issue, key)` reads the current attempt without taking a lease.
- `acquire` grants one owner per attempt and increments the generation, even when the owner
  name is reused. `renew` sets the remaining lifetime in seconds. Zero clears the owner and expiry.
  The clock is sampled after acquiring the database write lock. An expired generation cannot
  renew, release or advance an attempt.
- `transition` checks ownership, generation, expiry and expected stage in the update.
  It appends the event in the same transaction. A conflict requires a fresh read.
  Closing or merging releases the lease and ends the attempt. The controller chooses the next stage and remains
  responsible for authorization and external evidence. A lease alone grants no tracker permissions.
- Events carry an attempt ID, stage, full Git object ID when known, timestamp and generation.
  Keep ticket text, prompts and logs outside this database. The caller computes the SHA-256
  fingerprint of the effective policy. A verified PR transition requires the full commit ID.
- Keep remote reads, writes and model runs outside transactions. This prototype does not
  dispatch jobs, reserve project capacity, or reconcile remote effects after interruption.

## Upgrade and rollback

Opening a store checks SQLite's application ID and schema version. A fresh database applies
all migrations. For an upgrade, the writer first takes a reserved lock with `BEGIN IMMEDIATE`
and backs up the committed state via a separate reader in the same directory. The CLI prints
the backup path after success. Each migration and its `user_version` update share one
transaction. An error rolls back the upgrade. Interrupted migrations may leave backups.
Only completed backups have the `.bak` suffix. Newer schemas are refused.

To roll back, stop all prototype clients. Preserve the current database and any journal or
WAL files together for investigation. Copy the matching pre-upgrade
`workflows.db.v<version>.<unique>.bak` to a **fresh directory** as `workflows.db`.
Set `restored_db` to the copied file’s path and check it before opening it with the previous code version.

```sh
python3 - "$restored_db" <<'PY'
import sqlite3, sys
from pathlib import Path
db = sqlite3.connect(Path(sys.argv[1]).resolve().as_uri() + "?mode=ro", uri=True)
assert db.execute("PRAGMA integrity_check").fetchall() == [("ok",)]
print(db.execute("PRAGMA user_version").fetchone()[0])
db.close()
PY
```

Confirm the printed version matches the backup.
Changes made after the backup stay in the preserved database. Opening the restored copy with
newer code would immediately upgrade it again.
