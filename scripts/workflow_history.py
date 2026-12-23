"""Passive GitHub observations. Never acquire a lease or modify controller stages."""

import hashlib
import json
import re
import sqlite3
import sys
import time
from collections import Counter
from contextlib import closing
from pathlib import Path

from workflow_store import Conflict, Store

EVENTS = {
    "queued", "awaiting_approval", "approved", "reject_intent", "rejected",
    "claim_intent", "claimed", "release_intent", "released", "implementation_intent",
    "verified_pr", "pipeline_intent", "pipeline_started", "ready_intent", "passed", "ready",
    "merged", "closed", "retry",
}
FAILURES = {
    "claim_skipped": "eligibility", "claim_failed": "claim", "release_failed": "release",
    "implementation_failed": "implementation", "interrupted": "interruption",
    "unverified": "pr_evidence", "stopped": "pipeline", "refused": "configuration",
    "held": "reconciliation", "head_moved": "stale_head", "reject_failed": "approval",
}


def pick(store, item, source, job, run):
    if not re.fullmatch(r"[A-Za-z0-9._-]+\.md", item):
        raise ValueError("invalid queue item")
    issue, _, cycle = source.partition("@reopen-")
    cycle = cycle.rpartition("-c")[2]
    policy = hashlib.sha256(sys.stdin.buffer.read()).hexdigest()
    try:
        store.start(issue, item, policy, pick=(job, run or None, int(cycle) if cycle else None))
    except Conflict:
        # A repeated notification for the same queue item is already recorded.
        return


def event(store, item, name, head=""):
    if name not in EVENTS and name not in FAILURES:
        raise ValueError("unknown observation")
    if head and not re.fullmatch(r"[0-9a-f]{40}([0-9a-f]{24})?", head):
        raise ValueError("invalid head")
    store.db.execute("""INSERT INTO observations(item, event, failure, head, recorded_at)
                        SELECT item, ?, ?, ?, ? FROM github_picks WHERE item = ?""",
                     (name, FAILURES.get(name), head or None, int(time.time()), item))


RESULTS = {"passed", "ready", "stopped", "refused", "retry", "held", "closed", "merged"}


def legacy(state, item):
    queue = state.parent / "queue"
    locations = [name for name in ("drafts", "completed", "rejected") if (queue / name / item).is_file()]
    pipeline = state / "pr-pipeline" / item[:-3]
    if (pipeline / "needs-reconciliation").exists():
        return "unverified", ""
    result = pipeline / "result"
    if result.is_file():
        with result.open() as stream:
            status, _, reason = stream.readline().strip().partition("\t")
        if status in RESULTS:
            return status, reason
    return (locations[0] if len(locations) == 1 else "unknown"), ""


def attempts(state, path):
    rows = {}
    observed = {}
    ledger = state / "autopilot-items.tsv"
    if ledger.is_file():
        for line in ledger.read_text().splitlines():
            fields = line.split("\t")
            if len(fields) == 5 and fields[4] == "github":
                item, job, _, issue, _ = fields
                if re.fullmatch(r"[A-Za-z0-9._-]+\.md", item):
                    rows[item, issue.lower(), job] = dict(
                        item=item, issue=issue.lower(), job=job, run=None, cycle=None, history=[])
    if path.is_file():
        with closing(sqlite3.connect(path.resolve().as_uri() + "?mode=ro", uri=True)) as db:
            db.row_factory = sqlite3.Row
            db.execute("BEGIN")
            if db.execute("SELECT 1 FROM sqlite_master WHERE name='github_picks'").fetchone():
                for row in db.execute("""SELECT p.item, w.issue, p.job, p.run, p.cycle
                                         FROM github_picks p JOIN attempts a ON a.id=p.attempt
                                         JOIN workflows w ON w.id=a.workflow ORDER BY p.attempt"""):
                    key = row["item"], row["issue"], row["job"]
                    rows[key] = observed[row["item"]] = dict(row, history=[])
                for row in db.execute("SELECT * FROM observations ORDER BY id"):
                    observed[row["item"]]["history"].append(dict(row))
    counts = Counter(row["item"] for row in rows.values())
    for row in rows.values():
        item = row["item"]
        unique = counts[item] == 1
        row["legacy"], reason = legacy(state, item) if unique else ("unknown", "")
        row["observed"] = row["history"][-1]["event"] if row["history"] else "unknown"
        yield row, unique, reason


def compare(state, path):
    for row, _, _ in attempts(state, path):
        print(json.dumps(row))


if __name__ == "__main__":
    state = Path(sys.argv[1])
    path = state / "workflows.db"
    action = sys.argv[2]
    if action == "compare":
        compare(state, path)
    elif action == "pick" or (action == "event" and path.exists()):
        with closing(Store(path, timeout=0.25)) as store:
            {"pick": pick, "event": event}[action](store, *sys.argv[3:])
