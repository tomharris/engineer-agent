import sqlite3
import subprocess
import sys
import tempfile
import threading
import unittest
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parents[1] / "scripts"
sys.path.insert(0, str(SCRIPTS))
import workflow_store as ws

ISSUE = "Acme/Web#1"
POLICY = "a" * 64
HEAD = "b" * 40


class StoreTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.path = Path(tmp.name) / "workflows.db"
        self.now = 100

    def open(self):
        store = ws.Store(self.path, lambda: self.now)
        self.addCleanup(store.close)
        return store

    def test_new_and_reopened(self):
        store = self.open()
        self.assertIsNone(store.backup)
        first = store.start(ISSUE, "first", POLICY)
        second = store.start(ISSUE.lower(), "reopen-123", POLICY)
        self.assertNotEqual(first, second)
        self.assertEqual(store.db.execute("SELECT issue FROM workflows").fetchall(), [(ISSUE.lower(),)])
        lease = store.acquire(first, "worker", 10)
        store.transition(lease, "selected", "verified_pr", HEAD)
        self.assertEqual(self.open().history(first), [
            ("selected", None, 100, 0), ("verified_pr", HEAD, 100, 1)])
        self.assertEqual(store.db.execute("SELECT policy_sha256 FROM attempts WHERE id=?",
                                          (first,)).fetchone(), (POLICY,))

    def test_renew_release_and_lookup(self):
        store = self.open()
        self.assertIsNone(store.lookup(ISSUE, "first"))
        attempt = store.start(ISSUE, "first", POLICY)
        lease = store.acquire(attempt, "worker", 10)
        self.now += 5
        store.renew(lease, 20)
        self.assertEqual(self.open().lookup(ISSUE.lower(), "first")["expires"], 125)
        self.now += 6
        with self.assertRaises(ws.Conflict):
            store.acquire(attempt, "other", 10)
        store.renew(lease, 0)
        other = store.acquire(attempt, "other", 10)
        with self.assertRaises(ws.Conflict):
            store.renew(lease, 0)
        store.transition(other, "selected", "claim")

    def test_clock_rollback_cannot_revive_released_lease(self):
        store = self.open()
        attempt = store.start(ISSUE, "first", POLICY)
        lease = store.acquire(attempt, "worker", 10)
        store.renew(lease, 0)
        self.now = 99
        with self.assertRaisesRegex(ws.Conflict, "^stale lease$"):
            store.renew(lease, 10)
        self.assertEqual(store.acquire(attempt, "other", 10).generation, 2)

    def test_terminal_attempt_has_no_active_owner(self):
        store = self.open()
        attempt = store.start(ISSUE, "first", POLICY)
        lease = store.acquire(attempt, "worker", 10)
        store.transition(lease, "selected", "merged")
        state = self.open().lookup(ISSUE, "first")
        self.assertEqual((state["owner"], state["expires"]), (None, None))

    def test_event_fields(self):
        store = self.open()
        with self.assertRaises(ValueError):
            store.start(ISSUE, "first", "short")
        attempt = store.start(ISSUE, "first", POLICY)
        lease = store.acquire(attempt, "worker", 10)
        for stage, head in [("tracker text", None), ("verified_pr", "abcdef"),
                            ("verified_pr", None), ("ci", "z" * 40)]:
            with self.assertRaises(ValueError):
                store.transition(lease, "selected", stage, head)
        self.assertEqual(len(store.history(attempt)), 1)

    def test_expired_and_replaced_owner(self):
        store = self.open()
        attempt = store.start(ISSUE, "first", POLICY)
        old = store.acquire(attempt, "worker", 10)
        self.now += 10
        with self.assertRaises(ws.Conflict):
            store.transition(old, "selected", "claim")
        lease = store.acquire(attempt, "worker", 10)
        self.assertEqual(lease.generation, old.generation + 1)
        for invalid in [old, lease._replace(owner="other")]:
            with self.assertRaises(ws.Conflict):
                store.transition(invalid, "selected", "claim")
        store.transition(lease, "selected", "closed")
        with self.assertRaises(ws.Conflict):
            store.transition(lease, "closed", "claim")
        self.now += 10
        with self.assertRaises(ws.Conflict):
            store.acquire(attempt, "other", 10)

    def race(self, operation):
        barrier = threading.Barrier(2, timeout=10)

        def writer(i):
            with closing(ws.Store(self.path, lambda: self.now)) as store:
                barrier.wait()
                try:
                    return operation(store, i)
                except ws.Conflict:
                    return None

        with ThreadPoolExecutor(2) as pool:
            results = list(pool.map(writer, range(2)))
        self.assertEqual(results.count(None), 1)
        return next(result for result in results if result is not None)

    def test_concurrent_writers(self):
        attempt = self.race(lambda db, i: db.start(ISSUE, "first", POLICY))
        lease = self.race(lambda db, i: db.acquire(attempt, str(i), 10))
        self.race(lambda db, i: db.transition(lease, "selected", ("approval", "claim")[i]) or True)
        self.assertEqual(len(self.open().history(attempt)), 2)

    def test_process_exit_before_event(self):
        store = self.open()
        attempt = store.start(ISSUE, "first", POLICY)
        code = """
import os, sys
from workflow_store import Store
db = Store(sys.argv[1], lambda: 100)
lease = db.acquire(int(sys.argv[2]), 'worker', 10)
db.db.create_function("interrupt_writer", 0, lambda: os._exit(17))
db.db.execute('''CREATE TEMP TRIGGER interrupt BEFORE INSERT ON events
                 BEGIN SELECT interrupt_writer(); END''')
db.transition(lease, 'selected', 'claim')
"""
        child = subprocess.run([sys.executable, "-B", "-c", code, self.path, str(attempt)], cwd=SCRIPTS)
        self.assertEqual(child.returncode, 17)
        self.now += 10
        reopened = self.open()
        lease = reopened.acquire(attempt, "new", 10)
        reopened.transition(lease, "selected", "approval")
        self.assertEqual([row[0] for row in reopened.history(attempt)], ["selected", "approval"])

    def test_upgrade_backup_and_failure(self):
        with closing(sqlite3.connect(self.path)) as db:
            for sql in ws.MIGRATIONS[0]:
                db.execute(sql)
            db.execute("INSERT INTO workflows VALUES (1, 'acme/web#1', 100)")
            db.execute("INSERT INTO attempts VALUES (1,1,'first',?,'selected',NULL,100)", (POLICY,))
            db.execute("INSERT INTO events VALUES (1,1,'selected',NULL,100)")
            db.execute("PRAGMA user_version = 1")
            db.commit()
            db.execute("CREATE INDEX attempt_history ON events(stage)")
        with self.assertRaisesRegex(sqlite3.OperationalError, "index attempt_history already exists"):
            self.open()
        with closing(sqlite3.connect(self.path)) as db:
            self.assertEqual(db.execute("PRAGMA user_version").fetchone(), (1,))
            db.execute("DROP INDEX attempt_history")
        store = self.open()
        self.assertEqual(len(list(self.path.parent.glob("*.bak"))), 2)
        with closing(sqlite3.connect(store.backup)) as old:
            self.assertEqual(old.execute("PRAGMA user_version").fetchone(), (1,))
            self.assertEqual(old.execute("SELECT count(*) FROM events").fetchone(), (1,))
        self.assertEqual(store.history(1), [("selected", None, 100, 0)])
        self.assertEqual(store.acquire(1, "worker", 10).generation, 1)
        self.assertIsNone(self.open().backup)

    def test_unrelated_database_refused(self):
        with closing(sqlite3.connect(self.path)) as db:
            db.execute("PRAGMA user_version = 1")
        with self.assertRaises(ValueError):
            self.open()

    def test_future_schema_refused(self):
        with closing(sqlite3.connect(self.path)) as db:
            db.execute("PRAGMA user_version = 999")
        with self.assertRaises(ValueError):
            self.open()


if __name__ == "__main__":
    unittest.main()
