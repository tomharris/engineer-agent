import json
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

    def test_distinct_repos_and_cycles_survive_duplicate_pick(self):
        self.invoke("pick", "a.md", "Org/A#1", "web.auto", "tick1")
        self.invoke("pick", "a.md", "Org/A#1", "web.auto", "tick1")
        self.invoke("pick", "b.md", "Org/B#1", "web.auto", "tick2")
        self.invoke("pick", "c.md", "org/a#1@reopen-123", "web.fb", "tick3")
        self.invoke("pick", "d.md", "org/a#1@reopen-456", "web.fb", "tick4")
        self.assertEqual([(r["issue"], r["cycle"], r["run"]) for r in self.rows()], [
            ("org/a#1", None, "tick1"), ("org/b#1", None, "tick2"),
            ("org/a#1", 123, "tick3"), ("org/a#1", 456, "tick4")])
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
