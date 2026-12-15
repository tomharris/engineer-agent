"""Local worker reservations. A monotonically increasing token fences stale callers."""

import os
import re
import sqlite3
import sys
import time
from contextlib import closing

from workflow_store import Conflict, Store


def target(project, job, project_limit, job_limit, repo, branch):
    if not project or not job or not repo or not branch or min(project_limit, job_limit) < 1:
        raise ValueError("invalid reservation target")
    # New implementations choose their own suffix after admission.
    family = re.match(r".*/issue-[0-9]+-", branch)
    return project, job, project_limit, job_limit, repo.lower() + ":" + (family[0] if family else branch)


class Capacity(Store):
    def _reap(self):
        for (pid,) in self.db.execute("SELECT DISTINCT pid FROM reservations").fetchall():
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                self.db.execute("DELETE FROM reservations WHERE pid=?", (pid,))

    def _get(self, token):
        self._reap()
        row = self.db.execute("""SELECT state, feedback, project, job, project_limit, job_limit, branch
                                 FROM reservations WHERE token=?""", (token,)).fetchone()
        if not row:
            raise Conflict("stale reservation")
        return row

    def request(self, pid, feedback, *args):
        if pid <= 0:
            raise ValueError("invalid worker")
        with self._write():
            self._reap()
            return self.db.execute(
                """INSERT INTO reservations(pid, feedback, project, job, project_limit, job_limit, branch)
                   VALUES (?, ?, ?, ?, ?, ?, ?)""", (pid, feedback, *target(*args))).lastrowid

    def _available(self, token, project, job, project_limit, job_limit, branch, feedback=True):
        used, same_job, owned = self.db.execute(
            """SELECT count(CASE WHEN project=? AND state='running' THEN 1 END),
                      count(CASE WHEN job=? AND state='running' THEN 1 END),
                      count(CASE WHEN branch=? AND state!='pending' THEN 1 END)
               FROM reservations WHERE token!=?""", (project, job, branch, token)).fetchone()
        if used >= project_limit or same_job >= job_limit or owned:
            return False
        if feedback:
            return True
        pending = self.db.execute(
            """SELECT token, project, job, project_limit, job_limit, branch FROM reservations
               WHERE project=? AND feedback AND state='pending'""", (project,))
        free = project_limit - used
        for row in pending:
            if self._available(*row):
                free -= 1
                if free == 0 or row[-1] == branch:
                    return False
        return True

    def admit(self, token):
        with self._write():
            state, feedback, *dest = self._get(token)
            if state not in ("pending", "ci"):
                raise Conflict("already running")
            if not self._available(token, *dest, feedback=feedback):
                return False
            self.db.execute("UPDATE reservations SET state='running' WHERE token=?", (token,))
            return True

    def transfer(self, token, *args):
        dest = target(*args)
        with self._write():
            state, feedback, *_ = self._get(token)
            if state != "running":
                raise Conflict("inactive reservation")
            if not self._available(token, *dest, feedback=feedback):
                return False
            self.db.execute("""UPDATE reservations SET project=?, job=?, project_limit=?,
                               job_limit=?, branch=? WHERE token=?""", (*dest, token))
            return True

    def wait_ci(self, token):
        with self._write():
            if self._get(token)[0] != "running":
                raise Conflict("inactive reservation")
            self.db.execute("UPDATE reservations SET state='ci', device=NULL WHERE token=?", (token,))

    def device(self, token, name):
        with self._write():
            if self._get(token)[0] != "running":
                raise Conflict("inactive reservation")
            # An unpinned session can use any connected device.
            if name and self.db.execute(
                """SELECT 1 FROM reservations WHERE token!=? AND device IS NOT NULL
                   AND (device='default' OR ?='default')""", (token, name)
            ).fetchone():
                return False
            try:
                self.db.execute("UPDATE reservations SET device=? WHERE token=?", (name or None, token))
            except sqlite3.IntegrityError:
                return False
            return True

    def release(self, token):
        with self._write():
            self._get(token)
            self.db.execute("DELETE FROM reservations WHERE token=?", (token,))


def main(db, action, key, *args):
    if action in ("start", "transfer"):
        project, job, limit, cap, repo, branch, kind, wait = args
        dest = project, job, int(limit), int(cap), repo, branch
        if action == "transfer":
            return 0 if db.transfer(int(key), *dest) else 3
        token = db.request(int(key), kind == "address-feedback", *dest)
    else:
        token = int(key)
        if action == "release":
            db.release(token)
            return 0
        if action == "ci":
            db.wait_ci(token)
            return 0
        wait = args[-1]
    deadline = time.monotonic() + int(wait)
    while True:
        if action == "device":
            if db.device(token, args[0]):
                return 0
        elif db.admit(token):
            if action == "start":
                print(token)
            return 0
        if time.monotonic() >= deadline:
            if action == "start":
                db.release(token)
            return 3
        time.sleep(1)


if __name__ == "__main__":
    with closing(Capacity(sys.argv[1])) as store:
        sys.exit(main(store, *sys.argv[2:]))
