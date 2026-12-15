"""Local workflow persistence prototype. No scheduler or tracker dependencies."""

import os
import re
import sqlite3
import tempfile
import time
from contextlib import closing, contextmanager
from pathlib import Path
from typing import NamedTuple


class Conflict(Exception):
    """Another writer won, the lease expired, or the expected state changed."""


class Lease(NamedTuple):
    attempt: int
    owner: str
    generation: int


# Each version is a sequence of individual statements. executescript would
# implicitly commit the enclosing migration transaction on older Python.
APPLICATION_ID = 0x45415746  # EAWF
MIGRATIONS = (
    (
        f"PRAGMA application_id = {APPLICATION_ID}",
        """CREATE TABLE workflows (
            id INTEGER PRIMARY KEY,
            issue TEXT NOT NULL UNIQUE,
            created_at INTEGER NOT NULL
        )""",
        """CREATE TABLE attempts (
            id INTEGER PRIMARY KEY,
            workflow INTEGER NOT NULL REFERENCES workflows(id),
            attempt_key TEXT NOT NULL,
            policy_sha256 TEXT NOT NULL CHECK(length(policy_sha256) = 64),
            stage TEXT NOT NULL DEFAULT 'selected',
            head TEXT CHECK(length(head) IN (40, 64)),
            updated_at INTEGER NOT NULL,
            UNIQUE(workflow, attempt_key)
        )""",
        """CREATE TABLE events (
            id INTEGER PRIMARY KEY,
            attempt INTEGER NOT NULL REFERENCES attempts(id),
            stage TEXT NOT NULL,
            head TEXT CHECK(length(head) IN (40, 64)),
            recorded_at INTEGER NOT NULL
        )""",
    ),
    (
        "ALTER TABLE attempts ADD COLUMN owner TEXT",
        "ALTER TABLE attempts ADD COLUMN generation INTEGER NOT NULL DEFAULT 0",
        "ALTER TABLE attempts ADD COLUMN expires INTEGER",
        "ALTER TABLE events ADD COLUMN generation INTEGER NOT NULL DEFAULT 0",
        "CREATE INDEX attempt_history ON events(attempt, id)",
    ),
    (
        """CREATE TABLE github_picks (
            attempt INTEGER PRIMARY KEY REFERENCES attempts(id),
            item TEXT NOT NULL UNIQUE,
            job TEXT NOT NULL,
            run TEXT,
            cycle INTEGER
        )""",
        """CREATE TABLE observations (
            id INTEGER PRIMARY KEY,
            item TEXT NOT NULL REFERENCES github_picks(item),
            event TEXT NOT NULL,
            failure TEXT,
            head TEXT,
            recorded_at INTEGER NOT NULL
        )""",
        "CREATE INDEX item_history ON observations(item, id)",
    ),
    (
        """CREATE TABLE reservations (
            token INTEGER PRIMARY KEY AUTOINCREMENT,
            pid INTEGER NOT NULL,
            feedback INTEGER NOT NULL,
            project TEXT NOT NULL,
            job TEXT NOT NULL,
            project_limit INTEGER NOT NULL,
            job_limit INTEGER NOT NULL,
            branch TEXT NOT NULL,
            state TEXT NOT NULL DEFAULT 'pending',
            device TEXT
        )""",
        "CREATE UNIQUE INDEX branch_owner ON reservations(branch) WHERE state != 'pending'",
        "CREATE UNIQUE INDEX device_owner ON reservations(device)",
    ),
)

STAGES = {
    "selected", "approval", "claim", "implementation", "verified_pr", "ci",
    "verification", "ready", "waiting", "intervention", "merged", "closed",
}


def _backup(path, version):
    # A separate reader sees the pre-migration snapshot while BEGIN IMMEDIATE
    # excludes competing writers. Never replace a previous backup on retry.
    fd, name = tempfile.mkstemp(dir=path.parent, prefix=f"{path.name}.v{version}.")
    os.close(fd)
    try:
        with closing(sqlite3.connect(str(path))) as reader, closing(sqlite3.connect(name)) as dest:
            reader.backup(dest)
        os.rename(name, name + ".bak")
    except BaseException:
        os.unlink(name)
        raise
    return Path(name + ".bak")


class Store:
    """One connection per owner. All times are UTC epoch seconds."""

    def __init__(self, path, clock=time.time, timeout=10):
        path = Path(path)
        self.clock = clock
        self.backup = None
        self.db = sqlite3.connect(str(path), isolation_level=None, timeout=timeout)
        try:
            self.db.execute("PRAGMA foreign_keys = ON")
            with self._write():
                version = self.db.execute("PRAGMA user_version").fetchone()[0]
                if not 0 <= version <= len(MIGRATIONS):
                    raise ValueError("unsupported workflow schema")
                app_id = self.db.execute("PRAGMA application_id").fetchone()[0]
                if app_id != (APPLICATION_ID if version else 0):
                    raise ValueError("unrecognized workflow database")
                if version == 0 and self.db.execute("SELECT 1 FROM sqlite_master").fetchone():
                    raise ValueError("unrecognized nonempty database")
                if 0 < version < len(MIGRATIONS):
                    self.backup = _backup(path, version)
                for index in range(version, len(MIGRATIONS)):
                    for statement in MIGRATIONS[index]:
                        self.db.execute(statement)
                    self.db.execute(f"PRAGMA user_version = {index + 1}")
        except BaseException:
            self.close()
            raise

    def close(self):
        self.db.close()

    @contextmanager
    def _write(self):
        self.db.execute("BEGIN IMMEDIATE")
        try:
            yield
            self.db.commit()
        except BaseException:
            self.db.rollback()
            raise

    def start(self, issue, key, policy_sha256, *, pick=None):
        """Create an attempt exactly once per canonical issue and caller key."""
        if not re.fullmatch(r"[A-Za-z0-9-]+/[A-Za-z0-9._-]+#[1-9][0-9]*", issue):
            raise ValueError("expected owner/repo#number")
        if not key or not re.fullmatch("[0-9a-f]{64}", policy_sha256):
            raise ValueError("expected an attempt key and SHA-256 policy fingerprint")
        with self._write():
            now = int(self.clock())
            self.db.execute("INSERT OR IGNORE INTO workflows(issue, created_at) VALUES (?, ?)",
                            (issue.lower(), now))
            workflow = self.db.execute("SELECT id FROM workflows WHERE issue = ?",
                                       (issue.lower(),)).fetchone()[0]
            try:
                attempt = self.db.execute(
                    """INSERT INTO attempts(workflow, attempt_key, policy_sha256, updated_at)
                       VALUES (?, ?, ?, ?)""", (workflow, key, policy_sha256, now)
                ).lastrowid
            except sqlite3.IntegrityError as exc:
                raise Conflict("duplicate attempt") from exc
            self._record(attempt)
            if pick is not None:
                self.db.execute("INSERT INTO github_picks VALUES (?, ?, ?, ?, ?)",
                                (attempt, key, *pick))
                self.db.execute("""INSERT INTO observations(item, event, recorded_at)
                                   VALUES (?, 'queue_intent', ?)""", (key, now))
            return attempt

    def _record(self, attempt):
        # Deliberately no payload, issue body, error text, or arbitrary metadata.
        self.db.execute(
            """INSERT INTO events(attempt, stage, head, recorded_at, generation)
               SELECT id, stage, head, updated_at, generation FROM attempts WHERE id = ?""",
            (attempt,)
        )

    def acquire(self, attempt, owner, ttl):
        if not owner or type(ttl) is not int or ttl <= 0:
            raise ValueError("expected owner and positive lease seconds")
        with self._write():
            now = int(self.clock())
            result = self.db.execute(
                """UPDATE attempts SET owner = ?, generation = generation + 1, expires = ?
                   WHERE id = ? AND (expires IS NULL OR expires <= ?)
                   AND stage NOT IN ('merged', 'closed')""",
                (owner, now + ttl, attempt, now)
            )
            if result.rowcount != 1:
                raise Conflict("attempt unavailable")
            generation = self.db.execute("SELECT generation FROM attempts WHERE id = ?",
                                         (attempt,)).fetchone()[0]
            return Lease(attempt, owner, generation)

    def renew(self, lease, ttl):
        """Set a fresh expiry from now. A zero TTL releases the lease."""
        if type(ttl) is not int or ttl < 0:
            raise ValueError("expected nonnegative lease seconds")
        with self._write():
            now = int(self.clock())
            result = self.db.execute(
                """UPDATE attempts SET owner = ?, expires = ?
                   WHERE id = ? AND owner = ? AND generation = ? AND expires > ?
                   AND stage NOT IN ('merged', 'closed')""",
                (lease.owner if ttl else None, now + ttl if ttl else None, *lease, now)
            )
            if result.rowcount != 1:
                raise Conflict("stale lease")

    def transition(self, lease, expected, stage, head=None):
        """Compare and set the stage and append evidence in the same transaction."""
        if stage not in STAGES or stage == expected:
            raise ValueError("expected a distinct workflow stage")
        if head is not None and not re.fullmatch("[0-9a-f]{40}([0-9a-f]{24})?", head):
            raise ValueError("expected a full Git object ID")
        if stage == "verified_pr" and head is None:
            raise ValueError("PR verification requires a full head")
        with self._write():
            now = int(self.clock())
            result = self.db.execute(
                """UPDATE attempts SET stage = ?, head = coalesce(?, head), updated_at = ?
                   WHERE id = ? AND owner = ? AND generation = ? AND expires > ?
                   AND stage = ? AND stage NOT IN ('merged', 'closed')""",
                (stage, head, now, *lease, now, expected)
            )
            if result.rowcount != 1:
                raise Conflict("stale lease or stage")
            if stage in ("merged", "closed"):
                self.db.execute("UPDATE attempts SET owner = NULL, expires = NULL WHERE id = ?",
                                (lease.attempt,))
            self._record(lease.attempt)

    def lookup(self, issue, key):
        """Read current state after a restart without claiming ownership."""
        cursor = self.db.execute(
            """SELECT a.* FROM attempts a JOIN workflows w ON a.workflow = w.id
               WHERE w.issue = ? AND a.attempt_key = ?""", (issue.lower(), key)
        )
        row = cursor.fetchone()
        return dict(zip((column[0] for column in cursor.description), row)) if row else None

    def history(self, attempt):
        return self.db.execute(
            """SELECT stage, head, recorded_at, generation FROM events
               WHERE attempt = ? ORDER BY id""", (attempt,)
        ).fetchall()


if __name__ == "__main__":
    import argparse

    parser = argparse.ArgumentParser(description="Initialize or upgrade a prototype workflow database")
    parser.add_argument("path")
    args = parser.parse_args()
    with closing(Store(args.path)) as store:
        print(f"SQLite {sqlite3.sqlite_version}, schema {len(MIGRATIONS)}")
        if store.backup:
            print(f"Pre-upgrade backup {store.backup}")
