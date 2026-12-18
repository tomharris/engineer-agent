import tempfile
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from threading import Barrier

from workflow_spend import reserve, settle, status


class Spend(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.path = Path(tmp.name) / "spend.db"
        self.limits = {"global": "5", "project": "4", "workflow": "3"}

    def admit(self, amount="2", issue="a/b#1", project="api", now=0):
        return reserve(self.path, self.limits, issue, project, "fix", amount, lambda: now)

    def test_simultaneous_retries(self):
        gate = Barrier(2)

        def run(_):
            gate.wait()
            return bool(self.admit())

        with ThreadPoolExecutor(2) as pool:
            self.assertEqual(sorted(pool.map(run, range(2))), [False, True])

    def test_unknown_is_charged_across_handoff_and_midnight(self):
        self.admit("3")
        self.assertIsNone(self.admit("1", project="web", now=86400))
        self.assertIn("workflow a/b#1 spent=0 unknown=3 remaining=0", status(self.path, self.limits, 86400))

    def test_zero_frees_retry_and_reported_cost_counts(self):
        settle(self.path, self.admit("3"), "0")
        settle(self.path, self.admit("3"), "1.25")
        self.assertIsNone(self.admit())
        self.assertIn("workflow a/b#1 spent=1.25 unknown=0 remaining=1.75", status(self.path, self.limits, 0))

    def test_project_and_global_reset_at_utc_midnight(self):
        self.admit("3")
        self.assertIsNone(self.admit("2", "a/b#2"))
        self.admit("2", "a/b#2", "web")
        self.assertIsNone(self.admit("1", "a/b#3", "other", 86399))
        self.assertEqual(self.admit("2", "a/b#3", now=86400), 3)


unittest.main()
