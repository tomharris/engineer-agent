import os
import subprocess
import sys
import tempfile
import threading
import unittest
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "scripts"))
from workflow_capacity import Capacity, Conflict

WEB = ("web", "web.auto", 1, 1, "acme/web", "ea/issue-1-title")
API = ("api", "api.auto", 1, 1, "acme/api", "ea/issue-1-title")


class CapacityTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.path = Path(tmp.name) / "workflows.db"
        self.store = Capacity(self.path)
        self.addCleanup(self.store.close)

    def request(self, target=WEB, feedback=False):
        return self.store.request(os.getpid(), feedback, *target)

    def test_two_jobs_race_for_one_project_slot(self):
        barrier = threading.Barrier(2)

        def race(job):
            with closing(Capacity(self.path)) as db:
                token = db.request(os.getpid(), False, "web", job, 1, 1, "acme/web", job)
                barrier.wait()
                return db.admit(token)

        with ThreadPoolExecutor(2) as pool:
            self.assertEqual(sorted(pool.map(race, ["web.one", "web.two"])), [False, True])

    def test_dead_owner_cannot_transition_after_replacement(self):
        with subprocess.Popen([sys.executable, "-c", "input()"], stdin=subprocess.PIPE) as worker:
            token = self.store.request(worker.pid, False, *WEB)
            self.assertTrue(self.store.admit(token))
            worker.communicate(b"exit\n")
        self.assertTrue(self.store.admit(self.request()))
        with self.assertRaisesRegex(Conflict, "stale reservation"):
            self.store.wait_ci(token)

    def test_ci_keeps_branch_and_must_reacquire_compute(self):
        first = self.request()
        self.assertTrue(self.store.admit(first))
        self.store.wait_ci(first)
        self.assertFalse(self.store.admit(self.request((*WEB[:-1], "ea/issue-1-other"))))
        second = self.request((*WEB[:-1], "ea/issue-2-new"))
        self.assertTrue(self.store.admit(second))
        self.assertFalse(self.store.admit(first))
        self.store.release(second)
        self.assertTrue(self.store.admit(first))

    def test_busy_handoff_preserves_source_until_transfer(self):
        source, target = self.request(), self.request(API)
        self.assertTrue(self.store.admit(source))
        self.assertTrue(self.store.admit(target))
        self.assertFalse(self.store.transfer(source, *API))
        self.assertFalse(self.store.admit(self.request()))
        self.store.release(target)
        self.assertTrue(self.store.transfer(source, *API))
        self.assertTrue(self.store.admit(self.request()))
        self.assertFalse(self.store.admit(self.request(API)))

    def test_job_limit_applies_even_with_spare_project_capacity(self):
        normal = self.request(("web", "web.auto", 2, 1, "acme/web", "a"))
        feedback = self.request(("web", "web.feedback", 2, 1, "acme/web", "b"), True)
        self.assertTrue(self.store.admit(normal))
        self.assertTrue(self.store.admit(feedback))
        self.store.release(feedback)
        self.assertFalse(self.store.admit(self.request(("web", "web.auto", 2, 1, "acme/web", "c"))))

    def test_last_slot_goes_to_waiting_feedback(self):
        normal = self.request()
        feedback = self.request(("web", "web.feedback", 1, 1, "acme/web", "b"), True)
        self.assertFalse(self.store.admit(normal))
        self.assertTrue(self.store.admit(feedback))

    def test_unpinned_browser_excludes_pinned_devices(self):
        first, second = self.request(), self.request(API)
        self.assertTrue(self.store.admit(first))
        self.assertTrue(self.store.admit(second))
        self.assertTrue(self.store.device(first, "default"))
        self.assertFalse(self.store.device(second, "chrome"))

    def test_device_shared_across_projects(self):
        first, second = self.request(), self.request(API)
        self.assertTrue(self.store.admit(first))
        self.assertTrue(self.store.admit(second))
        self.assertTrue(self.store.device(first, "chrome"))
        self.assertFalse(self.store.device(second, "chrome"))
        self.assertTrue(self.store.device(first, ""))
        self.assertTrue(self.store.device(second, "chrome"))


if __name__ == "__main__":
    unittest.main()
