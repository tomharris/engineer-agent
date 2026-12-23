import json
import os
import sqlite3
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[1] / "scripts/workflow_history.py"


class HistoryTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.state = Path(tmp.name) / "state"
        self.state.mkdir()
        self.ledger = self.state / "autopilot-items.tsv"

    def invoke(self, *args):
        return subprocess.check_output([sys.executable, "-B", SCRIPT, self.state, *args],
                                       input=b"policy", text=False).decode()

    def rows(self):
        return [json.loads(line) for line in self.invoke("compare").splitlines()]

    def status(self):
        return subprocess.check_output(
            ["bash", SCRIPT.with_name("jobs-ctl.sh"), "workflows"], text=True,
            env=dict(os.environ, EA_AGENT_DIR=str(self.state.parent), EA_NOW="1000")
        ).splitlines()

    def test_idle_tick_preserves_repeated_pipeline_failures(self):
        jobs = self.state / "jobs"
        jobs.mkdir()
        (jobs / "web.auto.receipt").write_text("status: ok\nitems: 0\nselection: idle\n")
        self.invoke("pick", "a.md", "org/a#1", "web.auto", "tick")
        for head in ("b", "c"):
            self.invoke("event", "a.md", "pipeline_started", head * 40)
            self.invoke("event", "a.md", "stopped", head * 40)
        pipeline = self.state / "pr-pipeline/a"
        pipeline.mkdir(parents=True)
        (pipeline / "verified-pr").write_text("org/a\t12\tmain\t" + "a"*40 + "\n")
        (pipeline / "result").write_text("stopped\tchecks failed\n")
        self.assertEqual(self.status(), [
            "web.auto scheduler=ok selection=idle streak=0 stage_failures=pipeline:2",
            "  org/a#1 a.md stage=stopped state=failed age=0s pr=org/a#12 checked=" +
            "c"*40 + " error=checks failed next=inspect pipeline"])

    def test_missing_result_and_approval_stay_distinct(self):
        self.ledger.write_text("old.md\tweb.auto\tready\torg/a#1\tgithub\n")
        completed = self.state.parent / "queue/completed/old.md"
        completed.parent.mkdir(parents=True)
        completed.touch()
        self.invoke("pick", "a.md", "org/a#2", "web.auto", "tick")
        self.invoke("event", "a.md", "awaiting_approval")
        self.assertEqual(self.status(), [
            "web.auto scheduler=unknown selection=unknown streak=0 stage_failures=-",
            "  org/a#1 old.md stage=completed state=unknown age=- pr=- checked=- error=- next=check evidence",
            "  org/a#2 a.md stage=awaiting_approval state=waiting_approval age=0s pr=- checked=- error=- next=review draft"])

    def test_legacy_retry_is_read_only(self):
        self.ledger.write_text("a.md\tweb.auto\tready\torg/a#1\tgithub\n")
        pipeline = self.state / "pr-pipeline/a"
        pipeline.mkdir(parents=True)
        (pipeline / "result").write_text("retry\tAPI unavailable\n")
        (pipeline / "recovery").write_text("retry 0 1 1060 -\n")
        self.assertEqual(self.status()[1],
            "  org/a#1 a.md stage=retry state=deferred age=- pr=- checked=- error=API unavailable next=retry in 60s")
        self.assertFalse((self.state / "workflows.db").exists())

    def test_resumed_pipeline_does_not_inherit_a_previous_result(self):
        self.invoke("pick", "a.md", "org/a#1", "web.auto", "tick")
        self.invoke("event", "a.md", "stopped", "b" * 40)
        self.invoke("event", "a.md", "pipeline_started", "c" * 40)
        pipeline = self.state / "pr-pipeline/a"
        pipeline.mkdir(parents=True)
        (pipeline / "result").write_text("stopped\told failure\n")
        with sqlite3.connect(self.state / "workflows.db") as db:
            db.execute("UPDATE observations SET recorded_at=900 WHERE event='queue_intent'")
        self.assertEqual(self.status()[1],
            "  org/a#1 a.md stage=pipeline_started state=unknown age=100s pr=- checked=- error=pipeline next=check evidence")

    def test_legacy_receipt_cannot_distinguish_idle_from_deferred(self):
        jobs = self.state / "jobs"
        jobs.mkdir()
        (jobs / "web.auto.receipt").write_text("status: ok\nitems: 0\n")
        self.assertEqual(self.status(), [
            "web.auto scheduler=ok selection=unknown streak=0 stage_failures=-"])

    def test_distinct_repos_and_cycles_survive_duplicate_pick(self):
        self.invoke("pick", "a.md", "Org/A#1", "web.auto", "tick1")
        self.invoke("pick", "a.md", "Org/A#1", "web.auto", "tick1")
        self.invoke("pick", "b.md", "Org/B#1", "web.auto", "tick2")
        self.invoke("pick", "c.md", "org/a#1@reopen-123", "web.fb", "tick3")
        self.invoke("pick", "d.md", "org/a#1@reopen-456", "web.fb", "tick4")
        self.invoke("pick", "e.md", "org/a#1@reopen-456-c789", "web.fb", "tick5")
        self.assertEqual([(r["issue"], r["cycle"], r["run"]) for r in self.rows()], [
            ("org/a#1", None, "tick1"), ("org/b#1", None, "tick2"),
            ("org/a#1", 123, "tick3"), ("org/a#1", 456, "tick4"),
            ("org/a#1", 789, "tick5")])
        self.assertEqual([e["event"] for e in self.rows()[0]["history"]], ["queue_intent"])

    def test_legacy_comparison_does_not_create_database_or_replay(self):
        self.ledger.write_text("old.md\tweb.auto\tready\torg/a#1\tgithub\n")
        before = self.ledger.read_bytes()
        self.assertEqual(self.rows(), [dict(item="old.md", job="web.auto", issue="org/a#1",
                                            run=None, cycle=None, legacy="unknown",
                                            observed="unknown", history=[])])
        self.assertEqual(list(self.state.iterdir()), [self.ledger])
        self.assertEqual(self.ledger.read_bytes(), before)

    def test_legacy_filename_collision_does_not_attribute_completion(self):
        self.ledger.write_text("old.md\tweb.auto\tready\torg/a#1\tgithub\n"
                               "old.md\tapi.auto\tready\torg/b#1\tgithub\n")
        completed = self.state.parent / "queue/completed/old.md"
        completed.parent.mkdir(parents=True)
        completed.touch()
        self.assertEqual([(r["issue"], r["legacy"]) for r in self.rows()],
                         [("org/a#1", "unknown"), ("org/b#1", "unknown")])

    def test_reports_pending_retry_and_reconciled_outcome(self):
        self.invoke("pick", "a.md", "org/a#1", "web.auto", "tick")
        pipeline = self.state / "pr-pipeline/a"
        pipeline.mkdir(parents=True)
        for status in ("retry", "held", "closed", "merged"):
            self.invoke("event", "a.md", status)
            (pipeline / "result").write_text(status + "\treconciled\n")
            row, = self.rows()
            self.assertEqual((row["legacy"], row["observed"]), (status, status))

    def test_reports_failure_alongside_legacy_evidence(self):
        self.ledger.write_text("a.md\tweb.auto\tready\torg/a#1\tgithub\n")
        self.invoke("pick", "a.md", "org/a#1", "web.auto", "tick")
        self.invoke("event", "a.md", "claim_failed")
        draft = self.state.parent / "queue/drafts/a.md"
        draft.parent.mkdir(parents=True)
        draft.touch()
        row, = self.rows()
        self.assertEqual((row["legacy"], row["observed"]), ("drafts", "claim_failed"))
        self.assertEqual(row["history"][-1]["failure"], "claim")


if __name__ == "__main__":
    unittest.main()
