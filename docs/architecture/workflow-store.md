# Workflow store prototype

## Runtime decision

Python remains optional. The store, history and capacity modes use Python 3.9+ with the
standard `sqlite3` module and its backup API. By default jobs and approvals use only
their existing files.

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

## GitHub observation mode

Set `EA_WORKFLOW_HISTORY=1` in both the scheduler and approval listener environments.
Restart the listener after changing its environment. The PR pipeline inherits the setting.
The first new GitHub pick creates or upgrades `$EA_AGENT_DIR/state/workflows.db`.
Keep the state directory private and on local storage. Unset the variable in both
environments to stop recording. Existing history stays on disk.

Run this from the repository root, with `EA_AGENT_DIR` set to the agent data directory.

```sh
python3 -B scripts/workflow_history.py "${EA_AGENT_DIR:?}/state" compare
```

The command prints one JSON object per GitHub pick. It reads the ledger, queue, pipeline
files and any existing database without importing, migrating or replaying work.
`legacy` gives the queue location or pipeline result. A shared old filename with conflicting
ledger identities yields `unknown`. A completed file alone provides no proof of review readiness.
`observed` gives the last event, or `unknown` for missing history. An intent without a result
leaves the outcome unresolved. `history` includes UTC epoch seconds, failure categories and
full heads when available.

Each attempt uses the queue filename as its key under the lowercase owner/repo#number.
`cycle` is the reopen epoch for feedback, or the comment epoch for a later round on that reopen. `run` links the job to its scheduler receipt
and is null for direct handler runs. The policy fingerprint hashes the configuration dump
at selection. The observer stores no config contents, tracker text or approval credentials.
Repeated registration of one item is idempotent. Distinct picks remain visible even if they
race. Observation mode does not reserve capacity.

The observer appends events separately from leased controller transitions. It never
claims work or supplies authorization. The ledger, trusted ticket snapshot and live checks
retain their roles. A busy database or missing interpreter can leave gaps. Check the job
and listener logs for workflow warnings. Observer failures do not block the existing adapters.

## Workflow status

Run `scripts/jobs-ctl.sh workflows` or `/engineer-agent jobs workflows` with Python 3.9+
and SQLite. This reads local records without creating or upgrading the database, invoking
GitHub or starting jobs. History recording is optional.

- Each job header shows the latest scheduler receipt. Successful GitHub issue runs record
  `idle` for no pick, `deferred` for a capacity, branch or daily limit, and `picked` for a
  new item. Older receipts leave selection unknown. The scheduler streak counts consecutive
  error receipts since the last reset. Idle runs can clear it.
- Stage failures count recorded failure events by category across all retained GitHub
  attempts for that job. Two stops on one attempt count twice. A current file failure
  adds one when it differs from the observed result. Skipped claims, retries and missing
  results contribute zero. Legacy files retain only the latest result, so counts can
  understate failures. These are totals, independent of tick count and scheduler resets.
- Each issue row uses the queue filename as the attempt key. Age runs from the first
  observation in seconds. The PR comes from verified identity evidence. The checked SHA
  comes from the matching pipeline outcome, never the original PR tip alone. A dash
  means unavailable or inapplicable. A missing outcome remains unknown even if the queue
  item moved to completed. Explicit approval waits require an observation.
- Retry delays show the earliest retry in seconds. Job cadence, pauses and capacity
  still apply. Inspect `state/pr-pipeline/<item without .md>/` for details.

## GitHub capacity reservations

After checking the runtime above, drain existing workers and set `EA_WORKFLOW_CAPACITY=1`
in both the scheduler and approval listener. Restart both together. This covers all GitHub
Issues autopilot jobs sharing one local state directory, including approvals, handoffs and
resumed pipelines. Jira and manual tickets retain their existing guards. Avoid mixed
dispatch on the same branches. History recording is independent. Capacity mode requires
a writable `state/workflows.db` and fails closed if admission fails.

- Set `projects.<slug>.max_in_flight` for the project's total compute slots and
  `guards.max_in_flight` on each job for its share. Both default to one and must be
  positive integers. The daily pick cap still applies separately.
- Admission runs after selection and before queue creation or claim. A new pick skips
  busy capacity. Eligible feedback and approvals wait up to 30 seconds. Pending
  feedback gets priority over new work competing for the remaining slots. Active runs
  keep their reservations. Retry a deferred approval from its draft.
- SQLite serializes admission and handoff. A handoff must secure the target before
  changing project. Branch ownership spans projects using the same origin. Branches
  under the same `<prefix>/issue-<number>-` share ownership because the worker chooses
  the suffix. Other branch names match exactly.
- A pipeline holds the branch during CI polling and reacquires compute before fixes
  or verification. The pipeline watchdog bounds waits. Pinned browser devices are
  exclusive across projects. Unpinned sessions exclude all other browser sessions.
  The existing server locks apply independently.
- Schema v4 tracks local worker PIDs and unique reservation numbers. Each operation
  reclaims dead workers. A stale number cannot change a replacement reservation.
  A hung or reused PID can delay reclamation. Stop and reconcile affected workers
  before restarting dispatch. To disable, drain workers and unset the flag in both
  services. Keep the database for history and rollback.

## GitHub reconciliation

Enable `EA_WORKFLOW_CAPACITY=1` and `EA_WORKFLOW_RECONCILE=1` in the scheduler and
approval listener, then restart both. History is optional. Only new GitHub autopilot
attempts get a controller checkpoint in `state/pr-pipeline/<item>/recovery`. Older
items keep their existing watch for new commits.

Each scheduled implement-next or address-feedback run rotates through up to five
unfinished attempts before new-pick limits or selection. Pausing the job suspends
recovery. Normal hours, days and cadence apply. A forced run bypasses hours and
cadence and still honors pause. Running pipelines continue independently.

The sweep skips live owners. It checks the original claim, assignment, claimed board
status, PR identity, branch and remote tip before relaunch. A clean worker checkout
can leave a candidate for another verification read. Recovery never repeats the
implementation, creates a PR or releases a claim. A changed head requires the existing
push provenance check and a fresh run of the checks. Closed, merged and already
ready PRs end the watch.

API failures, CI timeouts, browser environment failures and interrupted checks get
up to three retries, due after 60, 120 and 240 seconds at the earliest. Each stage's
configured fix limit applies across retries. A normal code failure still waits for
a new push. Inspect `result` for the outcome and `recovery` for the phase, owner PID,
retry count, earliest retry epoch and trusted SHA. A reused PID can delay recovery.

A `held` result needs manual review. Inspect the draft, retained worktree and GitHub
before resolving it. Uncertain QA publication and ready writes are never replayed
automatically on the same head. A crash can leave a notification or announcement
unsent. Check GitHub before sending one manually.

To roll back, drain workers, unset `EA_WORKFLOW_RECONCILE` in both services and restart
them. Checkpoints remain on disk. Review pending retries and partial claims manually.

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
- Keep remote reads, writes and model runs outside transactions. The shell adapters
  dispatch jobs. Reservations alone cannot reconcile remote effects after interruption.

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

The Workflow store PR check exercises the runner-provided Python on Linux and macOS. Check the actual scheduler PATH separately before rollout.
