"""Summarize JSON lines from workflow_history.py compare."""
import json
import sys


def summarize(rows):
    report = dict(attempts=0, feedback=0, unknown=0, ready_seconds=[],
                  first_pass=0, interventions=0, recovered=0)
    merged = set()
    for row in rows:
        report["attempts"] += 1
        report["feedback"] += row["cycle"] is not None
        history = row["history"]
        if not history:
            report["unknown"] += 1
            continue
        names = [event["event"] for event in history]
        if "merged" in names:
            merged.add(row["issue"])
        report["interventions"] += sum(name in {"approved", "rejected", "held"} for name in names)
        if "ready" not in names:
            if names[-1].endswith("_intent"):
                report["unknown"] += 1
            continue
        index = names.index("ready")
        ready = history[index]
        before = history[:index]
        start = next((e["recorded_at"] for e in before if e["event"] == "queued"), None)
        if start is None or ready["recorded_at"] < start:
            report["unknown"] += 1
            continue
        report["ready_seconds"].append(ready["recorded_at"] - start)
        heads = [e.get("head") for e in before if e["event"] == "pipeline_started"]
        recovered = any(e["event"] in {"retry", "interrupted"} for e in before)
        report["recovered"] += recovered
        if (ready.get("head") and heads == [ready["head"]] and not recovered
                and not any(e.get("failure") for e in before)):
            report["first_pass"] += 1
    return dict(report, merged_issues=sorted(merged))


if __name__ == "__main__":
    print(json.dumps(summarize(map(json.loads, sys.stdin))))
