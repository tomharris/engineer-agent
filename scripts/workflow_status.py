"""Read-only GitHub workflow status for jobs-ctl."""

import json
import re
import sqlite3
import sys
from collections import Counter, defaultdict
from pathlib import Path

from workflow_history import FAILURES, RESULTS, attempts

OUTCOMES = {
    "awaiting_approval": ("waiting_approval", "review draft"),
    "retry": ("deferred", "await retry"),
    "claim_skipped": ("skipped", "check eligibility"),
    "passed": ("passed", "review draft PR"),
    "ready": ("ready", "review PR"),
    "merged": ("merged", "-"),
    "closed": ("closed", "-"),
    "rejected": ("rejected", "-"),
    "released": ("released", "-"),
}


def first_line(path):
    try:
        with path.open(errors="replace") as stream:
            return stream.readline().strip()
    except FileNotFoundError:
        return ""


def describe(row, pipeline, reason, now, failures):
    history = row["history"]
    stage = row["observed"]
    evidence = row["legacy"]
    error = checked = pr = age = "-"
    if history:
        age = f"{max(0, now - history[0]['recorded_at'])}s"
    failed = [e for e in history if e["failure"] and e["event"] != "claim_skipped"]
    failures.update(e["failure"] for e in failed)
    if failed:
        error = failed[-1]["failure"]
        if stage == "released":
            stage = failed[-1]["event"]

    # A previous result can remain on disk during a resumed run.
    pending = stage in ("pipeline_started", "pipeline_intent", "ready_intent", "head_moved")
    if evidence == "unverified" or (evidence in RESULTS and not pending):
        if evidence != stage and evidence in FAILURES:
            failures[FAILURES[evidence]] += 1
        stage = evidence
        if stage in FAILURES or stage == "retry":
            error = reason or FAILURES.get(stage, stage)
    elif stage == "unknown":
        stage = evidence

    due = 0
    if pipeline:
        verified = first_line(pipeline / "verified-pr").split("\t")
        if len(verified) == 4 and verified[1].isdigit():
            pr = f"{verified[0]}#{verified[1]}"
        recovery = first_line(pipeline / "recovery").split()
        if len(recovery) == 5 and recovery[1] == "0" and recovery[3].isdigit():
            due = int(recovery[3])
    if due:
        stage = "retry"
    if stage in RESULTS and stage == row["observed"]:
        checked = history[-1]["head"] or "-"
    status, action = OUTCOMES.get(stage, ("unknown", "check evidence"))
    if stage in FAILURES and stage != "claim_skipped":
        status, action = "failed", "inspect " + FAILURES[stage]
    if due:
        action = f"retry in {max(0, due - now)}s"
    return (f"  {row['issue']} {row['item']} stage={stage} state={status} age={age} "
            f"pr={pr} checked={checked} error={error} next={action}")


def report(state, now):
    for path in sorted((state / "blocked").glob("*.json")):
        block = json.loads(path.read_text())
        print(f"{path.stem} blocked={block['reason']} next={json.dumps(block['input'])}")
    jobs = state / "jobs"
    grouped = defaultdict(list)
    for path in jobs.glob("*.receipt"):
        grouped[path.stem] = []
    for row, unique, reason in attempts(state, state / "workflows.db"):
        grouped[row["job"]].append((row, unique, reason))
    if not grouped:
        print("No scheduler receipts or GitHub attempts.")
    for job, rows in sorted(grouped.items()):
        if not re.fullmatch(r"[\w.-]+", job):
            continue
        path = jobs / (job + ".receipt")
        fields = {}
        if path.is_file():
            for line in path.read_text(errors="replace").splitlines():
                key, _, value = line.partition(": ")
                fields[key] = value
        scheduler = fields.get("status", "unknown")
        selection = fields.get("selection", "unknown")
        streak = first_line(jobs / (job + ".failures")) or "0"
        failures = Counter()
        details = []
        for row, unique, reason in rows:
            pipeline = state / "pr-pipeline" / row["item"][:-3] if unique else None
            details.append(describe(row, pipeline, reason, now, failures))
        counts = ",".join(f"{key}:{n}" for key, n in sorted(failures.items())) or "-"
        print(f"{job} scheduler={scheduler} selection={selection} streak={streak} stage_failures={counts}")
        for detail in details:
            print(detail)


if __name__ == "__main__":
    try:
        report(Path(sys.argv[1]), int(sys.argv[2]))
    except (sqlite3.Error, OSError, ValueError) as exc:
        sys.exit(f"Cannot read workflow status: {exc}")
