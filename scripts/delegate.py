#!/usr/bin/env python3
"""delegate.py — send one-off requests to an external coding agent (engine) and supervise them.

Run through scripts/delegate.sh, which sources lib-paths.sh. See
docs/architecture/external-agents.md. Python 3.9+, standard library only.
"""
import argparse
import fcntl
import hashlib
import json
import os
import re
import secrets
import shutil
import signal
import stat
import subprocess
import sys
import time
from datetime import datetime, timezone
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.dont_write_bytecode = True  # the plugin dir may be read-only; keep it clean
sys.path.insert(0, str(HERE))
import delegate_codex as codex  # noqa: E402

EXIT_OK, EXIT_USAGE, EXIT_CONFIG, EXIT_BLOCKED, EXIT_FAILED, EXIT_LIMIT, EXIT_CANCELLED = \
    0, 2, 3, 4, 5, 6, 7
ACTIVE = ("queued", "running", "verifying")
TERMINAL = ("succeeded", "failed", "cancelled")
RESUMABLE = ("interrupted", "deferred", "timeout", "over_budget")
SCHEMA = HERE.parent / "schemas" / "delegate-result.json"
RESULT_KEYS = {"status", "summary", "files_changed", "checks_run", "questions"}
NAME_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$")
JOB_RE = re.compile(r"^dg-[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}$")
BRANCH_RE = re.compile(r"^[A-Za-z0-9._][A-Za-z0-9._/-]{0,199}$")
SHA_RE = re.compile(r"^[0-9a-fA-F]{7,40}$")

POLL = float(os.environ.get("EA_DELEGATE_POLL", "0.25"))
KILL_GRACE = float(os.environ.get("EA_DELEGATE_KILL_GRACE", "10"))
BACKOFF = tuple(s * float(os.environ.get("EA_DELEGATE_BACKOFF_SCALE", "1")) for s in (5, 20, 60))
MAX_RESULT_BYTES = 1 << 20
MAX_SPEC_BYTES = 256 << 10
MAX_CHECKS = 20

ASK_PREAMBLE = """You are answering a one-off request delegated by engineer-agent. Nobody is watching \
this run: do not ask for approval or use request_user_input. You are in a read-only sandbox with no \
network. Read files and run read-only commands as needed; do not try to modify anything.

Reply with the JSON object the output schema requires. Put the complete answer in "summary" \
(Markdown allowed) and set "status" to "done". If you cannot answer without information only the \
requester has, set "status" to "blocked" and list the questions in "questions". If the request \
cannot be done, set "status" to "failed" and say why in "summary". Use empty lists for \
"files_changed" and "checks_run" unless you have something true to report.

Request:
"""

TASK_PREAMBLE = """You are implementing a task delegated by engineer-agent. Nobody is watching \
this run: do not ask for approval or use request_user_input. If you cannot continue without \
information only the requester has, stop and report it as described below.

You are in a git worktree. The sandbox lets you edit files in this worktree and nowhere else, with \
no network. Edit files directly. Do not run git add, git commit or any other command that changes \
git state: they fail in this sandbox, and engineer-agent commits your work after checking it.

When you report the work done, engineer-agent runs these checks from the worktree root and accepts \
the work only if every one exits 0:
{checks}
Run them yourself before finishing when you can, and fix what they report.

Reply with the JSON object the output schema requires. Set "status" to "done" when the work is \
complete, to "blocked" with your questions in "questions" when you need answers to continue, or to \
"failed" with the reason in "summary" when the task cannot be done. Summarize what you changed in \
"summary", list the paths in "files_changed" and the checks you ran in "checks_run".

Task:
"""
NO_CHECKS = ("- (none configured: any non-empty change is accepted, so check your own work "
             "carefully)")
FIX_PROMPT = """engineer-agent checked your work and did not accept it.

%s
Fix this in the worktree, then reply with the result object again.
"""
REPLY_PROMPT = """The requester answered your questions:

%s

Continue the task, then reply with the result object.
"""
RESUME_PROMPT = ("Your previous turn ended before it finished. Check the worktree's current "
                 "state, continue the task, then reply with the result object.\n")

CANCEL = {"signal": None}


class Fail(Exception):
    """outcome/reason, when given, are the job state and reason to record."""
    def __init__(self, code, message, outcome=None, reason=None):
        Exception.__init__(self, message)
        self.code, self.outcome, self.reason = code, outcome, reason


def die(code, message):
    raise Fail(code, message)


def now_iso():
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def today_utc():
    return datetime.now(timezone.utc).strftime("%Y-%m-%d")


def atomic_write(path, text, mode=0o600):
    path = Path(path)
    tmp = path.parent / (".%s.%d.tmp" % (path.name, os.getpid()))
    with open(tmp, "w") as f:
        f.write(text)
    os.chmod(tmp, mode)
    os.replace(tmp, path)


# ---------------------------------------------------------------- config

def load_config(path):
    """Flatten engineer.yaml with lib-yaml.sh (the repo's one YAML reader; no PyYAML)."""
    if not Path(path).is_file():
        die(EXIT_CONFIG, "no config at %s; run /engineer-agent setup" % path)
    try:
        p = subprocess.run(["bash", "-c", '. "$1"; yaml_dump "$2"', "_",
                            str(HERE / "lib-yaml.sh"), str(path)],
                           stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                           stderr=subprocess.PIPE, timeout=30)
    except (OSError, subprocess.TimeoutExpired) as e:
        die(EXIT_CONFIG, "cannot read %s: %s" % (path, e))
    flat = {}
    for line in p.stdout.decode("utf-8", "replace").splitlines():
        if line.endswith("{}") or "[]" in line.split("=", 1)[0]:
            continue
        m = re.match(r"^([^=]+)=(.*)$", line)
        if m:
            flat[m.group(1)] = m.group(2)
    return flat


def _num(flat, key, default, minimum=0.0):
    raw = flat.get(key)
    if raw in (None, ""):
        return default
    try:
        v = float(raw)
    except ValueError:
        die(EXIT_CONFIG, "%s must be a number, got %r" % (key, raw))
    if v < minimum:
        die(EXIT_CONFIG, "%s must be >= %s" % (key, minimum))
    return v


def settings(flat):
    a = "agent.delegate."
    e = a + "engines.codex."
    s = {
        "timeouts": {m: _num(flat, a + "timeouts." + m, d, 1)
                     for m, d in (("ask", 600), ("review", 1200), ("task", 5400), ("stall", 300),
                                  ("task_stall", 900), ("verify", 1800))},
        "task": {
            "max_attempts": int(_num(flat, a + "task.max_attempts", 3, 1)),
            "max_tokens": int(_num(flat, a + "task.max_tokens", 0)),
            "verify_sandbox": flat.get(a + "task.verify_sandbox", "true").lower()
            not in ("false", "no", "off", "0"),
        },
        "branch_prefix": flat.get("agent.branch_prefix") or "engineer-agent",
        "slot_wait": _num(flat, a + "slot_wait", 900),
        "session_max_turns": int(_num(flat, a + "session.max_turns", 20, 1)),
        "session_max_age": _num(flat, a + "session.max_age_hours", 24, 0) * 3600,
        "retention": _num(flat, a + "retention_days", 14) * 86400,
        "codex": {
            "enabled": flat.get(e + "enabled", "").lower() in ("true", "yes", "on", "1"),
            "bin": flat.get(e + "bin") or "codex",
            "model": flat.get(e + "model", ""),
            "effort": {m: flat.get(e + "effort." + m) or d
                       for m, d in (("ask", "low"), ("review", "medium"), ("task", "high"))},
            "max_concurrent": int(_num(flat, e + "max_concurrent", 1, 1)),
            "daily_tokens": int(_num(flat, e + "daily_tokens", 0)),
            "unreported_tokens": int(_num(flat, e + "unreported_tokens", 250000)),
        },
    }
    return s


def project_path(flat, slug):
    if not NAME_RE.match(slug):
        die(EXIT_USAGE, "invalid project name %r" % slug)
    path = flat.get("projects.%s.path" % slug)
    if not path:
        die(EXIT_CONFIG, "project %r has no path in engineer.yaml" % slug)
    return path


def resolve_cwd(flat, project, cwd):
    if project and cwd:
        die(EXIT_USAGE, "give --project or --cwd, not both")
    path = project_path(flat, project) if project else (cwd or os.getcwd())
    real = os.path.realpath(os.path.expanduser(path))
    if not os.path.isdir(real):
        die(EXIT_CONFIG, "working directory %s does not exist" % path)
    return real


def resolve_bin(name):
    if "/" in name:
        path = os.path.abspath(os.path.expanduser(name))
    else:
        path = shutil.which(name) or ""
    if not path or not os.access(path, os.X_OK):
        die(EXIT_CONFIG, "codex binary %r not found" % name)
    return path


# ---------------------------------------------------------------- locks, ledger

def flock_try(path):
    """An exclusive lock released when this process exits, however it exits."""
    fd = os.open(str(path), os.O_RDWR | os.O_CREAT, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        os.close(fd)
        return None
    return fd


def flock_wait(path, wait, on_wait=None):
    deadline = time.monotonic() + wait
    waited = False
    while True:
        fd = flock_try(path)
        if fd is not None:
            return fd
        check_cancel()
        if time.monotonic() >= deadline:
            return None
        if on_wait and not waited:
            on_wait()
            waited = True
        time.sleep(min(1.0, POLL * 4))


def flock_release(fd):
    if fd is not None:
        os.close(fd)


def acquire_slot(root, engine, count, wait, on_wait):
    d = root / "slots" / engine
    d.mkdir(parents=True, exist_ok=True)
    deadline = time.monotonic() + wait
    waited = False
    while True:
        for n in range(count):
            fd = flock_try(d / ("%d.lock" % n))
            if fd is not None:
                return fd
        check_cancel()
        if time.monotonic() >= deadline:
            return None
        if not waited:
            on_wait()
            waited = True
        time.sleep(min(1.0, POLL * 4))


# estimated: unreported_tokens charged per model turn that reported no usage.
LEDGER_FIELDS = ("ts", "id", "engine", "model", "mode", "project", "input", "cached", "output",
                 "reasoning", "seconds", "outcome", "estimated")


def ledger_append(root, row):
    path = root / "ledger.tsv"
    line = "\t".join(str(row.get(k, "")).replace("\t", " ").replace("\n", " ")
                     for k in LEDGER_FIELDS) + "\n"
    fd = os.open(str(path), os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        os.write(fd, line.encode())
    finally:
        os.close(fd)


def tokens_today(root, engine):
    total, day = 0, today_utc()
    try:
        with open(root / "ledger.tsv") as f:
            for line in f:
                c = line.rstrip("\n").split("\t")
                if len(c) in (12, len(LEDGER_FIELDS)) and c[0].startswith(day) and c[2] == engine:
                    total += sum(_int_or_zero(v) for v in (c[6], c[8], c[12] if len(c) > 12 else ""))
    except OSError:
        pass
    return total


def _int_or_zero(v):
    try:
        return int(v)
    except ValueError:
        return 0


def over_cap(root, cap):
    return bool(cap) and tokens_today(root, "codex") >= cap


# ---------------------------------------------------------------- jobs

class Job:
    def __init__(self, root, job_id):
        if not JOB_RE.match(job_id):
            die(EXIT_USAGE, "invalid job id %r" % job_id)
        self.id = job_id
        self.dir = root / "jobs" / job_id

    @staticmethod
    def new_id():
        stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
        return "dg-%s-%s" % (stamp, secrets.token_hex(4))

    @classmethod
    def create(cls, root, request, spec, job_id=None):
        job = cls(root, job_id or cls.new_id())
        job.dir.mkdir(parents=True, mode=0o700)
        (job.dir / "attempts").mkdir()
        request = dict(request, id=job.id, created=now_iso())
        atomic_write(job.dir / "request.json", json.dumps(request, indent=2, sort_keys=True) + "\n")
        atomic_write(job.dir / "spec.md", spec)
        job.write_state(state="queued", attempt=0, threads=[], reason="")
        return job

    def exists(self):
        return (self.dir / "state.json").is_file()

    def request(self):
        return json.loads((self.dir / "request.json").read_text())

    def state(self):
        try:
            return json.loads((self.dir / "state.json").read_text())
        except (OSError, ValueError):
            return {}

    def write_state(self, **changes):
        s = self.state()
        s.update(changes)
        s["updated"] = now_iso()
        s["updated_epoch"] = int(time.time())
        atomic_write(self.dir / "state.json", json.dumps(s, indent=2, sort_keys=True) + "\n")
        return s

    def lock(self):
        return flock_try(self.dir / "lock")

    def attempt_dir(self, n):
        d = self.dir / "attempts" / str(n)
        d.mkdir(parents=True, exist_ok=True)
        return d


# ---------------------------------------------------------------- process supervision

def on_signal(signum, _frame):
    CANCEL["signal"] = signum


def check_cancel():
    if CANCEL["signal"] is not None:
        raise Fail(EXIT_CANCELLED, "cancelled by signal %d" % CANCEL["signal"])


def descendants(pid):
    found, stack = [], [pid]
    while stack:
        p = stack.pop()
        try:
            r = subprocess.run(["pgrep", "-P", str(p)], stdout=subprocess.PIPE,
                               stderr=subprocess.DEVNULL, timeout=5)
        except (OSError, subprocess.TimeoutExpired):
            continue
        for c in r.stdout.decode().split():
            if c.isdigit():
                found.append(int(c))
                stack.append(int(c))
    return found


def alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except OSError:
        return False


def kill_tree(proc_pid, pgid, popen=None):
    """TERM the group and every descendant (snapshotted first: a dead parent's children
    reparent and can no longer be found), KILL survivors after the grace period."""
    tree = descendants(proc_pid)
    for sig in (signal.SIGTERM, signal.SIGKILL):
        try:
            os.killpg(pgid, sig)
        except OSError:
            pass
        for p in tree:
            try:
                os.kill(p, sig)
            except OSError:
                pass
        deadline = time.monotonic() + (KILL_GRACE if sig == signal.SIGTERM else 2)
        while time.monotonic() < deadline:
            if popen is not None:
                popen.poll()
            if not alive(proc_pid) and not any(alive(p) for p in tree):
                break
            time.sleep(0.1)
        else:
            continue
        break
    if popen is not None:
        try:
            popen.wait(timeout=5)
        except subprocess.TimeoutExpired:
            pass


def run_process(job, adir, argv, cwd, env, stdin_path, wall, stall):
    """Run one engine turn under the watchdog. Returns None, 'stall', 'wall' or 'cancelled'.
    Liveness is output growth, not 'the pid is up'."""
    events, stderr = adir / "events.jsonl", adir / "stderr.log"
    (adir / "argv.json").write_text(json.dumps(argv) + "\n")
    stdin = open(stdin_path, "rb") if stdin_path else open(os.devnull, "rb")
    with stdin, open(events, "wb") as out, open(stderr, "wb") as err:
        proc = subprocess.Popen(argv, cwd=cwd, env=env, stdin=stdin, stdout=out, stderr=err,
                                start_new_session=True)
    job.write_state(state="running", pid=proc.pid, pgid=proc.pid, proc_start=proc_start(proc.pid))
    start = last = time.monotonic()
    beat, size = start, -1
    reason = None
    while proc.poll() is None:
        now = time.monotonic()
        try:
            cur = events.stat().st_size + stderr.stat().st_size
        except OSError:
            cur = size
        if cur != size:
            size, last = cur, now
            if now - beat >= 15:
                job.write_state(heartbeat=now_iso())
                beat = now
        if CANCEL["signal"] is not None:
            reason = "cancelled"
        elif now - last > stall:
            reason = "stall"
        elif now - start > wall:
            reason = "wall"
        if reason:
            kill_tree(proc.pid, proc.pid, proc)
            break
        time.sleep(POLL)
    job.write_state(pid=None, pgid=None, proc_start=None)
    return reason, time.monotonic() - start


def proc_start(pid):
    """Start time of pid as ps reports it (Linux and BSD), to tell a reused pid apart."""
    try:
        p = subprocess.run(["ps", "-o", "lstart=", "-p", str(pid)], stdout=subprocess.PIPE,
                           stderr=subprocess.DEVNULL, timeout=5)
    except (OSError, subprocess.TimeoutExpired):
        return None
    return p.stdout.decode().strip() or None


# ---------------------------------------------------------------- results

def validate_result(obj):
    """Checks the delegate-result schema by hand (no jsonschema in the standard library)."""
    if not isinstance(obj, dict) or set(obj) != RESULT_KEYS:
        return "result keys are not %s" % sorted(RESULT_KEYS)
    if obj["status"] not in ("done", "blocked", "failed"):
        return "bad status"
    if not isinstance(obj["summary"], str):
        return "summary is not a string"
    for k in ("files_changed", "questions"):
        if not isinstance(obj[k], list) or not all(isinstance(x, str) for x in obj[k]):
            return "%s is not a list of strings" % k
    for c in obj["checks_run"] if isinstance(obj["checks_run"], list) else [None]:
        if not isinstance(c, dict) or set(c) != {"command", "passed"} \
                or not isinstance(c["command"], str) or not isinstance(c["passed"], bool):
            return "bad checks_run entry"
    return None


def parse_result(text):
    if text is None:
        return None, "no final message"
    if len(text.encode()) > MAX_RESULT_BYTES:
        return None, "final message over %d bytes" % MAX_RESULT_BYTES
    try:
        obj = json.loads(text)
    except ValueError:
        return None, "final message is not JSON"
    # A lone surrogate (JSON "\ud800") cannot be written to a file or stdout.
    obj = json.loads(json.dumps(obj, ensure_ascii=False).encode("utf-8", "replace"))
    err = validate_result(obj)
    return (None, err) if err else (obj, None)


# ---------------------------------------------------------------- sessions

class Session:
    def __init__(self, root, engine, name, cwd):
        if not NAME_RE.match(name):
            die(EXIT_USAGE, "invalid session name %r" % name)
        key = hashlib.sha256(("%s\0%s\0%s" % (engine, name, cwd)).encode()).hexdigest()[:20]
        d = root / "sessions"
        d.mkdir(parents=True, exist_ok=True)
        self.path, self.lock_path = d / (key + ".json"), d / (key + ".lock")
        self.engine, self.name, self.cwd = engine, name, cwd

    def read(self):
        try:
            return json.loads(self.path.read_text())
        except (OSError, ValueError):
            return None

    def usable_thread(self, max_turns, max_age):
        s = self.read()
        if not s or not s.get("thread_id") or s.get("turns", 0) >= max_turns:
            return None
        if time.time() - s.get("created_epoch", 0) > max_age:
            return None
        return s["thread_id"]

    def record(self, thread_id, resumed):
        s = self.read() if resumed else None
        if not s or s.get("thread_id") != thread_id:
            s = {"engine": self.engine, "name": self.name, "cwd": self.cwd,
                 "thread_id": thread_id, "turns": 0, "created_epoch": int(time.time())}
        s["turns"] = s.get("turns", 0) + 1
        s["last_used_epoch"] = int(time.time())
        atomic_write(self.path, json.dumps(s, indent=2, sort_keys=True) + "\n")


# ---------------------------------------------------------------- engine context

class Context:
    def __init__(self):
        agent_dir = os.environ.get("EA_AGENT_DIR")
        if not agent_dir:
            die(EXIT_CONFIG, "EA_AGENT_DIR is not set; run through scripts/delegate.sh")
        self.agent_dir = Path(agent_dir)
        self.root = self.agent_dir / "delegate"
        self.config_file = os.environ.get("EA_CONFIG_FILE", str(self.agent_dir / "engineer.yaml"))
        self._flat = None

    @property
    def flat(self):
        if self._flat is None:
            self._flat = load_config(self.config_file)
        return self._flat

    def settings(self):
        return settings(self.flat)

    def engine(self, require_enabled=True):
        s = self.settings()
        c = s["codex"]
        if require_enabled and not c["enabled"]:
            die(EXIT_CONFIG, "codex delegation is off; set agent.delegate.engines.codex.enabled: true")
        self.root.mkdir(parents=True, exist_ok=True, mode=0o700)
        home = codex.home_dir(self.agent_dir)
        try:
            files = codex.render(c)
        except codex.EngineError as e:
            die(EXIT_CONFIG, str(e))
        digest = codex.sync_home(home, files)
        bin_path = resolve_bin(c["bin"])
        env = codex.child_env(home, os.environ)
        return {"settings": s, "codex": c, "home": home, "bin": bin_path, "env": env,
                "digest": digest, "files": files}

    def preflight(self, eng, probes):
        cache = self.root / "engines" / "codex" / "preflight.json"
        try:
            version, eng["layers"] = codex.preflight(eng["bin"], eng["home"], eng["env"], cache,
                                                     eng["digest"], probes)
            codex.verify_home(eng["home"], eng["files"])
            return version
        except codex.EngineError as e:
            die(EXIT_CONFIG, str(e))


# ---------------------------------------------------------------- running a job

class Plan:
    """What one job does per turn; subclassed per mode."""
    mode = None
    stdin = True

    def argv(self, adir, n):
        raise NotImplementedError

    def stall(self, s):
        return s["timeouts"]["stall"]

    def before_spawn(self, cwd):
        pass

    def on_thread(self, thread_id):
        pass

    def retry_prompt(self, prompt):
        return prompt

    def on_other_error(self, turn):
        return False

    def over_budget(self, job, totals):
        return None

    def finish(self, job, turn, adir):
        """(outcome, exit code, stdout text, stderr message), or ("next", prompt) for another
        turn. Runs without the slot."""
        raise NotImplementedError


def take_slot(ctx, eng, job):
    """A codex slot, after the daily cap allows one; checked again once the slot is held, since
    the jobs waited behind may have spent the budget."""
    s, cap = eng["settings"], eng["codex"]["daily_tokens"]

    def refuse():
        raise Fail(EXIT_LIMIT, "codex daily_tokens (%d) reached for %s UTC" % (cap, today_utc()),
                   "over_budget", "daily_tokens %d reached" % cap)

    if over_cap(ctx.root, cap):
        refuse()
    try:
        slot = acquire_slot(ctx.root, "codex", eng["codex"]["max_concurrent"], s["slot_wait"],
                            lambda: job.write_state(state="queued", reason="waiting for a codex slot"))
    except Fail as f:
        f.outcome = "cancelled"
        raise
    if slot is None:
        raise Fail(EXIT_LIMIT, "no free codex slot within %ss" % int(s["slot_wait"]),
                   "timeout", "no codex slot within %ss" % s["slot_wait"])
    if over_cap(ctx.root, cap):
        flock_release(slot)
        refuse()
    return slot


USAGE_KEYS = (("input", "input_tokens"), ("cached", "cached_input_tokens"),
              ("output", "output_tokens"), ("reasoning", "reasoning_output_tokens"))


def execute(ctx, eng, job, plan, cwd, prompt, lock=None):
    """Run turns until plan.finish settles the job. The slot is held only while codex runs."""
    s = eng["settings"]
    if lock is None:
        lock = job.lock()
        if lock is None:
            die(EXIT_FAILED, "job %s is busy" % job.id)
    st0 = job.state()
    prior = st0.get("usage") or {}
    job.write_state(runner_pid=os.getpid(), runner_start=proc_start(os.getpid()))
    try:
        slot = take_slot(ctx, eng, job)
    except Fail as f:
        job.write_state(state=f.outcome, reason=f.reason or str(f))
        flock_release(lock)
        raise
    started = time.monotonic()
    totals = {"input": 0, "cached": 0, "output": 0, "reasoning": 0, "estimated": 0}
    outcome, code, message, out = "failed", EXIT_FAILED, "", ""
    try:
        transient = 0
        n = st0.get("attempt", 0)
        while True:
            if slot is None:
                slot = take_slot(ctx, eng, job)
            n += 1
            adir = job.attempt_dir(n)
            (adir / "prompt.md").write_text(prompt)
            job.write_state(state="running", attempt=n, reason="")
            try:
                argv = plan.argv(adir, n)
                codex.verify_home(eng["home"], eng["files"])
                plan.before_spawn(cwd)
                codex.recheck_layers(eng["layers"], cwd)
                reason, _ = run_process(job, adir, argv, cwd, eng["env"],
                                        adir / "prompt.md" if plan.stdin else None,
                                        s["timeouts"][plan.mode], plan.stall(s))
            except (OSError, codex.EngineError) as e:
                outcome, code, message = "failed", EXIT_CONFIG, "cannot launch codex: %s" % e
                break
            turn = codex.parse_turn(adir / "events.jsonl", adir / "stderr.log", adir / "last.txt")
            (adir / "turn.json").write_text(json.dumps(turn, indent=2, sort_keys=True) + "\n")
            if turn["thread_id"]:
                plan.on_thread(turn["thread_id"])
                st = job.state()
                if turn["thread_id"] not in st.get("threads", []):
                    job.write_state(threads=st.get("threads", []) + [turn["thread_id"]],
                                    thread_id=turn["thread_id"])
            for k, src in USAGE_KEYS:
                totals[k] += (turn["usage"] or {}).get(src, 0)
            if turn["thread_id"] and not turn["usage_reported"]:
                totals["estimated"] += eng["codex"]["unreported_tokens"]
            if reason == "cancelled":
                outcome, code, message = "cancelled", EXIT_CANCELLED, "cancelled"
                break
            if reason in ("stall", "wall"):
                what = ("no output for %ss" % int(plan.stall(s)) if reason == "stall"
                        else "over %ss" % int(s["timeouts"][plan.mode]))
                outcome, code, message = "timeout", EXIT_LIMIT, "codex killed: " + what
                break
            if turn["completed"]:
                flock_release(slot)
                slot = None
                step = plan.finish(job, turn, adir)
                if step[0] == "next":
                    prompt, transient = step[1], 0
                    over = plan.over_budget(job, _sum_usage(prior, totals))
                    if over:
                        outcome, code, message = "over_budget", EXIT_LIMIT, over
                        break
                    continue
                outcome, code, out, message = step
                break
            cls, err = turn["error_class"], turn["error"]
            if cls in ("auth", "config"):
                outcome, code = "failed", EXIT_CONFIG
                message = "codex %s error: %s" % (cls, err)
                if cls == "auth":
                    message += "\nRun: CODEX_HOME='%s' codex login --device-auth" % eng["home"]
                break
            if cls == "limit":
                outcome, code, message = "deferred", EXIT_LIMIT, "codex usage limit: " + err
                break
            if cls == "transient" and transient < len(BACKOFF):
                job.write_state(reason="transient: " + err)
                delay = BACKOFF[transient]
                transient += 1
                end = time.monotonic() + delay
                while time.monotonic() < end:
                    check_cancel()
                    time.sleep(min(POLL, max(0.0, end - time.monotonic())))
                prompt = plan.retry_prompt(prompt)
                continue
            if cls == "other" and plan.on_other_error(turn):
                continue
            outcome, code, message = "failed", EXIT_FAILED, "codex failed: " + err
            break
    except Fail as f:
        outcome = f.outcome or ("cancelled" if f.code == EXIT_CANCELLED else "failed")
        code, message = f.code, str(f)
    finally:
        try:
            if plan.mode == "task":  # before the state: `wait` prints it as soon as the job settles
                atomic_write(job.dir / "output.txt", out)
        finally:
            job.write_state(state=outcome, reason=message.splitlines()[0][:300] if message else "",
                            usage=_sum_usage(prior, totals), runner_pid=None, runner_start=None)
            req = job.request()
            ledger_append(ctx.root, {"ts": now_iso(), "id": job.id, "engine": "codex",
                                     "model": req.get("model"), "mode": req.get("mode"),
                                     "project": req.get("project") or "-",
                                     "input": totals["input"], "cached": totals["cached"],
                                     "output": totals["output"], "reasoning": totals["reasoning"],
                                     "seconds": int(time.monotonic() - started), "outcome": outcome,
                                     "estimated": totals["estimated"]})
            flock_release(slot)
            flock_release(lock)
    return code, out, message


def _sum_usage(a, b):
    return {k: int(a.get(k, 0) or 0) + int(b.get(k, 0) or 0) for k in set(a) | set(b)}


def report(code, out, err):
    """Agent text to stdout, broker diagnostics to stderr."""
    if out:
        sys.stdout.write(out.rstrip("\n") + "\n")
    if err:
        sys.stderr.write("delegate: %s\n" % err)
    return code


class AskPlan(Plan):
    mode = "ask"

    def __init__(self, eng, session, thread_id):
        self.eng, self.session, self.thread_id = eng, session, thread_id
        self.resumed = bool(thread_id)

    def argv(self, adir, n):
        return codex.ask_argv(self.eng["bin"], adir / "last.txt", SCHEMA,
                              self.thread_id if self.resumed else None)

    def on_other_error(self, turn):
        # A session thread that cannot be resumed (deleted, corrupt) is replaced once.
        if self.resumed:
            self.resumed = False
            return True
        return False

    def finish(self, job, turn, adir):
        if self.session is not None:
            tid = turn["thread_id"] or (self.thread_id if self.resumed else None)
            if tid:
                self.session.record(tid, self.resumed)
        text = turn["final_text"]
        if text is not None:
            atomic_write(job.dir / "final.txt", text)
        obj, err = parse_result(text)
        if obj is None:
            job.write_state(result_error=err)
            return "failed", EXIT_FAILED, text or "", "malformed result: %s" % err
        atomic_write(job.dir / "result.json", json.dumps(obj, indent=2, sort_keys=True) + "\n")
        if obj["status"] == "blocked":
            return "blocked", EXIT_BLOCKED, render_result(obj), "blocked: codex needs answers"
        if obj["status"] == "failed":
            return "failed", EXIT_FAILED, render_result(obj), "codex reported failure"
        return "succeeded", EXIT_OK, render_result(obj), ""


class ReviewPlan(Plan):
    mode = "review"

    def __init__(self, eng, target, has_prompt):
        self.eng, self.target, self.has_prompt = eng, target, has_prompt
        self.stdin = has_prompt

    def argv(self, adir, n):
        return codex.review_argv(self.eng["bin"], adir / "last.txt", self.target, self.has_prompt)

    def finish(self, job, turn, adir):
        text = (turn["final_text"] or "").strip()
        if not text:
            return "failed", EXIT_FAILED, "", "review produced no output"
        atomic_write(job.dir / "final.txt", text + "\n")
        return "succeeded", EXIT_OK, text, ""


def render_result(obj):
    out = obj["summary"].rstrip()
    if obj["questions"]:
        out += "\n\nQuestions:\n" + "\n".join("- " + q for q in obj["questions"])
    return out


# ---------------------------------------------------------------- tasks

TASK_SH = HERE / "delegate-task.sh"


def run_supervised(argv, env, cwd, timeout, out_path):
    """Run a bash helper in its own group, killing it on cancel or timeout. Returns
    (rc, stdout); rc 124 on timeout."""
    with open(out_path, "wb") as out, open(str(out_path) + ".err", "wb") as err:
        proc = subprocess.Popen(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL, stdout=out,
                                stderr=err, start_new_session=True)
    deadline = time.monotonic() + timeout
    while proc.poll() is None:
        if CANCEL["signal"] is not None or time.monotonic() > deadline:
            kill_tree(proc.pid, proc.pid, proc)
            check_cancel()
            return 124, ""
        time.sleep(POLL)
    text = Path(out_path).read_text(errors="replace")
    return proc.returncode, text


def task_env(ctx, eng, job):
    """The scrubbed codex env plus what delegate-task.sh needs: no tokens reach the checks."""
    env = dict(eng["env"])
    env.update(EA_AGENT_DIR=str(ctx.agent_dir), DG_LOG=str(job.dir / "task.log"),
               EA_CODEX_BIN=eng["bin"])
    return env


_DIR_FLAGS = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW


def _rm_at(pfd, name):
    """Remove name under the open directory pfd without following any symlink, so a link swapped
    in by a lingering agent process cannot redirect the delete outside the worktree."""
    st = os.stat(name, dir_fd=pfd, follow_symlinks=False)
    if not stat.S_ISDIR(st.st_mode):
        os.unlink(name, dir_fd=pfd)
        return
    fd = os.open(name, _DIR_FLAGS, dir_fd=pfd)
    try:
        os.fchmod(fd, 0o700)
        for entry in list(os.scandir(fd)):
            _rm_at(fd, entry.name)
    finally:
        os.close(fd)
    os.rmdir(name, dir_fd=pfd)


def _open_rel(root, rel):
    """Open directory rel under root one component at a time, never following a symlink."""
    fd = os.dup(root)
    for part in [] if rel == "." else rel.split("/"):
        try:
            nfd = os.open(part, _DIR_FLAGS, dir_fd=fd)
        finally:
            os.close(fd)
        fd = nfd
    return fd


def _lexists(dfd, name):
    try:
        os.stat(name, dir_fd=dfd, follow_symlinks=False)
        return True
    except FileNotFoundError:
        return False


def _listing(dfd, top):
    """Every non-directory path under the open directory dfd, relative to the worktree."""
    out = []
    for entry in list(os.scandir(dfd)):
        rel = top + "/" + entry.name
        if stat.S_ISDIR(os.stat(entry.name, dir_fd=dfd, follow_symlinks=False).st_mode):
            fd = os.open(entry.name, _DIR_FLAGS, dir_fd=dfd)
            try:
                out += _listing(fd, rel)
            finally:
                os.close(fd)
        else:
            out.append(rel)
    return out


class _Git:
    def __init__(self, wt, admin):
        self.base = ["git", "--literal-pathspecs", "--git-dir=" + admin, "--work-tree=" + wt,
                     "-c", "core.fsmonitor=false", "-c", "core.hooksPath=/dev/null"]

    def __call__(self, *args):
        try:
            return subprocess.run(self.base + list(args), capture_output=True, timeout=60,
                                  stdin=subprocess.DEVNULL, check=True).stdout
        except (OSError, subprocess.SubprocessError) as e:
            raise OSError("git %s failed: %s" % (args[0], e))

    def tracked(self, rel):
        return set(p for p in self("ls-files", "-z", "--", rel).decode(errors="surrogateescape")
                   .split("\0") if p)

    def changed(self, rel):
        """A tracked file under rel differs. Extra files, ignored ones included, are the
        listing's job: status hides ignored files."""
        return bool(self("status", "--porcelain=v1", "-z", "--untracked-files=no",
                         "--ignore-submodules=all", "--", rel))


def _keep_tracked(git, rel, listing):
    """True for a path the base commit tracks and the agent left exactly as it was (a test
    fixture). Raises when tracked but changed: deleting it would commit the deletion."""
    tracked = git.tracked(rel)
    if not tracked:
        return False
    if git.changed(rel) or (listing is not None and set(listing) - tracked):
        raise OSError("tracked %s was changed" % rel)
    return True


def _escapes(wt_real, top, target):
    """Out of the worktree by its text or, through other symlinks (esc/.. with esc a link out),
    once resolved."""
    def inside(t):
        return t == wt_real or t.startswith(wt_real + "/")
    lexical = os.path.normpath(os.path.join(wt_real, top, target))
    return not inside(lexical) or not inside(os.path.realpath(os.path.join(wt_real, top, target)))


def seal_worktree(wt, admin):
    """Point <wt>/.git at the registered gitdir and delete what could make a human's git in a
    kept worktree read agent-written config: every other .git, every directory holding a HEAD
    entry (git's repository test needs one; objects/, refs/ and commondir may be symlinks), and
    untracked symlinks leading out of the worktree. Fails closed: any unreadable directory or
    other error raises OSError (or RecursionError)."""
    git, wt_real = _Git(wt, admin), os.path.realpath(wt)
    root = os.open(wt, _DIR_FLAGS)
    removed = []
    try:
        want = ("gitdir: %s\n" % admin).encode()
        try:
            st = os.stat(".git", dir_fd=root, follow_symlinks=False)
            same = stat.S_ISREG(st.st_mode) and _read_at(root, ".git") == want
        except FileNotFoundError:
            same = False
        if not same:
            if _lexists(root, ".git"):
                _rm_at(root, ".git")
            fd = os.open(".git", os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o644,
                         dir_fd=root)
            with os.fdopen(fd, "wb") as f:
                f.write(want)
        pending = ["."]
        while pending:
            top = pending.pop()
            dfd = _open_rel(root, top)
            try:
                dmode = stat.S_IMODE(os.fstat(dfd).st_mode)
                if dmode & 0o700 != 0o700:
                    os.fchmod(dfd, dmode | 0o700)
                for entry in list(os.scandir(dfd)):
                    n = entry.name
                    rel = n if top == "." else top + "/" + n
                    if rel == ".git":
                        continue
                    mode = os.stat(n, dir_fd=dfd, follow_symlinks=False).st_mode
                    doomed = n == ".git"
                    if not doomed and stat.S_ISLNK(mode):
                        doomed = _escapes(wt_real, top, os.readlink(n, dir_fd=dfd)) \
                            and not _keep_tracked(git, rel, None)
                    elif not doomed and stat.S_ISDIR(mode):
                        fd = os.open(n, _DIR_FLAGS, dir_fd=dfd)
                        try:
                            if _lexists(fd, "HEAD"):
                                doomed = not _keep_tracked(git, rel, _listing(fd, rel))
                        finally:
                            os.close(fd)
                        if not doomed:
                            pending.append(rel)
                    if doomed:
                        _rm_at(dfd, n)
                        removed.append(rel)
            finally:
                os.close(dfd)
        return removed
    finally:
        os.close(root)


def _read_at(dfd, name):
    fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=dfd)
    with os.fdopen(fd, "rb") as f:
        return f.read(4096)


def seal(job):
    """seal_worktree once codex has stopped writing. Returns an error message or None; a failure
    is kept in the job's state for status to warn about."""
    st = job.state()
    if not (st.get("admin") and os.path.isdir(st.get("worktree", ""))):
        return None
    try:
        removed = seal_worktree(st["worktree"], st["admin"])
    except (OSError, RecursionError) as e:
        err = "could not seal %s: %s" % (st["worktree"], e)
        job.write_state(seal_error=err)
        return err
    if removed:
        with open(job.dir / "task.log", "a") as log:
            log.write("seal: removed %s\n" % ", ".join(removed))
    job.write_state(seal_error=None)
    return None


def notify(ctx, job, title, message):
    """One ntfy push per (job, condition), only for detached jobs: a foreground caller already
    has the answer. Carries no model text."""
    st = job.state()
    key = "%s:%s" % (st.get("state"), st.get("attempt"))
    if not job.request().get("detached") or st.get("notified") == key:
        return
    bin_path = os.environ.get("EA_NOTIFY_BIN") or str(HERE / "notify.sh")
    try:
        subprocess.run([bin_path, "--title", title, "--message", message, "--priority", "normal",
                        "--tags", "robot", "--fyi"], stdin=subprocess.DEVNULL,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=30)
    except (OSError, subprocess.TimeoutExpired):
        return
    job.write_state(notified=key)


class TaskPlan(Plan):
    mode = "task"

    def __init__(self, ctx, eng, job):
        self.ctx, self.eng, self.job = ctx, eng, job
        self.thread_id = job.state().get("thread_id")

    def argv(self, adir, n):
        return codex.task_argv(self.eng["bin"], adir / "last.txt", SCHEMA, self.thread_id)

    def stall(self, s):
        return s["timeouts"]["task_stall"]

    def before_spawn(self, cwd):
        # Every turn: a task outlives any one probe, and the user's ~/.codex is an ancestor.
        self.eng["layers"][cwd] = codex.probe(self.eng["bin"], self.eng["home"], self.eng["env"],
                                              "task", cwd)

    def on_thread(self, thread_id):
        self.thread_id = thread_id

    def retry_prompt(self, prompt):
        return RESUME_PROMPT if self.thread_id else prompt

    def over_budget(self, job, usage):
        cap = self.eng["settings"]["task"]["max_tokens"]
        spent = sum(int(usage.get(k, 0)) for k in ("input", "output", "estimated"))
        if cap and spent >= cap:
            return "task.max_tokens (%d) reached after %d tokens" % (cap, spent)
        return None

    def retry_or_fail(self, job, prompt, message, out=""):
        fixes = job.state().get("fixes", 0) + 1
        job.write_state(fixes=fixes)
        limit = self.eng["settings"]["task"]["max_attempts"]
        if fixes >= limit or not self.thread_id:
            return "failed", EXIT_FAILED, out, "%s (attempt %d of %d)" % (message, fixes, limit)
        return "next", prompt

    def finish(self, job, turn, adir):
        text = turn["final_text"]
        if text is not None:
            atomic_write(job.dir / "final.txt", text)
        obj, err = parse_result(text)
        if obj is None:
            job.write_state(result_error=err)
            return self.retry_or_fail(
                job, FIX_PROMPT % ("Your final message was not a valid result object (%s). Reply "
                                   "with only the JSON object the output schema requires.\n" % err),
                "malformed result: %s" % err)
        atomic_write(job.dir / "result.json", json.dumps(obj, indent=2, sort_keys=True) + "\n")
        if obj["status"] == "blocked":
            job.write_state(state="blocked")
            notify(self.ctx, job, "codex task blocked",
                   "%s has %d question(s): delegate.sh result %s, then reply"
                   % (job.id, len(obj["questions"]), job.id))
            return "blocked", EXIT_BLOCKED, render_result(obj), "blocked: codex needs answers"
        if obj["status"] == "failed":
            return "failed", EXIT_FAILED, render_result(obj), "codex reported failure"
        job.write_state(state="verifying", reason="")
        err = seal(job)
        if err:
            return "failed", EXIT_CONFIG, "", "verification could not run: " + err
        st, s = job.state(), self.eng["settings"]
        checks = job.request().get("checks") or []
        argv = ["bash", str(TASK_SH), "verify", st["worktree"], st["admin"], str(adir / "verify"),
                str(int(s["timeouts"]["verify"])), "1" if s["task"]["verify_sandbox"] else "0",
                str(job.dir / "commit-msg.txt")] + checks
        (adir / "verify").mkdir(exist_ok=True)
        rc, stdout = run_supervised(argv, task_env(self.ctx, self.eng, job), st["worktree"],
                                    s["timeouts"]["verify"] * (len(checks) + 1) + 300,
                                    adir / "verify.out")
        if rc == 0 and stdout.strip():
            sha = stdout.strip().splitlines()[-1]
            job.write_state(commit=sha)
            return "succeeded", EXIT_OK, render_task(obj, st, sha), ""
        if rc in (10, 11, 12):
            try:
                digest = (adir / "verify" / "digest.txt").read_text(errors="replace")
            except OSError:
                digest = "verification failed (exit %d)\n" % rc
            return self.retry_or_fail(job, FIX_PROMPT % digest,
                                      "verification failed: " + digest.splitlines()[0],
                                      out=digest.rstrip())
        reason = (stdout.strip().splitlines() or ["delegate-task.sh verify exit %d" % rc])[-1]
        return "failed", EXIT_CONFIG, "", "verification could not run: " + reason


def render_task(obj, st, sha):
    return "%s\n\nbranch: %s\ncommit: %s\nworktree: %s" % (obj["summary"].rstrip(), st["branch"],
                                                           sha, st["worktree"])


def run_task(ctx, eng, job, lock, prompt):
    st = job.state()
    if not os.path.isdir(st.get("worktree", "")):
        flock_release(lock)
        die(EXIT_FAILED, "job %s has no worktree at %s" % (job.id, st.get("worktree")))
    eng.setdefault("layers", {})
    try:
        code, out, message = execute(ctx, eng, job, TaskPlan(ctx, eng, job), st["worktree"],
                                     prompt, lock=lock)
    finally:
        seal(job)
    st = job.state()
    if st.get("state") != "blocked":
        notify(ctx, job, "codex task %s" % st.get("state"),
               "%s: delegate.sh result %s" % (job.id, job.id))
    return code, out, message


def spawn_runner(ctx, job, lock, prompt):
    """Detach a runner that inherits the job lock, so the job is never unlocked between this
    process and the runner (sweep would take a free lock for a dead runner)."""
    atomic_write(job.dir / "next-prompt.md", prompt)
    log = open(job.dir / "runner.log", "ab")
    with log:
        subprocess.Popen([sys.executable, "-I", str(HERE / "delegate.py"), "_run", job.id,
                          "--lock-fd", str(lock)], cwd=str(ctx.root), stdin=subprocess.DEVNULL,
                         stdout=log, stderr=log, start_new_session=True, pass_fds=(lock,))
    flock_release(lock)


def go(ctx, eng, job, lock, prompt, detach):
    if detach:
        spawn_runner(ctx, job, lock, prompt)
        print("running detached: delegate.sh wait %s" % job.id)
        return EXIT_OK
    return report(*run_task(ctx, eng, job, lock, prompt))


def commit_message(spec, job_id):
    title = ""
    for line in spec.splitlines():
        line = re.sub(r"[\x00-\x1f\x7f]", "", line).strip().lstrip("#").strip()
        if line:
            title = line
            break
    title = title[:72] or "Delegated task"
    return "%s\n\nDelegated by engineer-agent (job %s).\n" % (title, job_id)


# ---------------------------------------------------------------- commands

def read_text_arg(parts):
    if parts == ["-"]:
        return sys.stdin.read()
    return " ".join(parts)


def cmd_ask(ctx, a):
    question = read_text_arg(a.question)
    if not question.strip():
        die(EXIT_USAGE, "ask needs a question")
    eng = ctx.engine()
    cwd = resolve_cwd(ctx.flat, a.project, a.cwd)
    ctx.preflight(eng, [("ask", cwd)])
    s = eng["settings"]
    session, thread_id, slock = None, None, None
    if a.session:
        session = Session(ctx.root, "codex", a.session, cwd)
        slock = flock_wait(session.lock_path, s["slot_wait"])
        if slock is None:
            die(EXIT_LIMIT, "session %s is busy" % a.session)
        thread_id = session.usable_thread(s["session_max_turns"], s["session_max_age"])
    try:
        job = Job.create(ctx.root, {"engine": "codex", "mode": "ask", "project": a.project,
                                    "cwd": cwd, "model": eng["codex"]["model"],
                                    "effort": eng["codex"]["effort"]["ask"],
                                    "session": a.session, "resume_thread": thread_id},
                         question)
        sys.stderr.write("job: %s\n" % job.id)
        return report(*execute(ctx, eng, job, AskPlan(eng, session, thread_id), cwd,
                               ASK_PREAMBLE + question.strip() + "\n"))
    finally:
        flock_release(slock)


def default_base(cwd):
    try:
        p = subprocess.run(["git", "-C", cwd, "symbolic-ref", "--short", "refs/remotes/origin/HEAD"],
                           stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, timeout=10)
    except (OSError, subprocess.TimeoutExpired):
        return None
    ref = p.stdout.decode().strip()
    return ref if p.returncode == 0 and ref else None


def cmd_review(ctx, a):
    targets = [t for t in (("base", a.base), ("commit", a.commit)) if t[1]]
    if a.uncommitted:
        targets.append(("uncommitted", None))
    if len(targets) > 1:
        die(EXIT_USAGE, "give one of --base, --commit, --uncommitted")
    eng = ctx.engine()
    cwd = resolve_cwd(ctx.flat, a.project, a.cwd)
    if not targets:
        base = default_base(cwd)
        if not base:
            die(EXIT_USAGE, "no origin/HEAD in %s; pass --base, --commit or --uncommitted" % cwd)
        targets = [("base", base)]
    kind, value = targets[0]
    if kind == "base" and (not BRANCH_RE.match(value) or ".." in value):
        die(EXIT_USAGE, "invalid base branch %r" % value)
    if kind == "commit" and not SHA_RE.match(value):
        die(EXIT_USAGE, "invalid commit %r" % value)
    instructions = read_text_arg(a.instructions) if a.instructions else ""
    ctx.preflight(eng, [("review", cwd)])
    job = Job.create(ctx.root, {"engine": "codex", "mode": "review", "project": a.project,
                                "cwd": cwd, "model": eng["codex"]["model"],
                                "effort": eng["codex"]["effort"]["review"],
                                "target": [kind, value]}, instructions)
    sys.stderr.write("job: %s\n" % job.id)
    has_prompt = bool(instructions.strip())
    plan = ReviewPlan(eng, (kind, value), has_prompt)
    prompt = codex.review_prompt((kind, value), instructions) if has_prompt else ""
    return report(*execute(ctx, eng, job, plan, cwd, prompt))


def load_job(ctx, job_id):
    job = Job(ctx.root, job_id)
    if not job.exists():
        die(EXIT_USAGE, "no job %s" % job_id)
    return job


def cmd_status(ctx, a):
    job = load_job(ctx, a.id)
    s, r = job.state(), job.request()
    for k in ("id", "mode", "project", "cwd", "model", "session"):
        if r.get(k):
            print("%s: %s" % (k, r[k]))
    for k in ("state", "reason", "attempt", "thread_id", "branch", "commit", "published",
              "worktree", "base", "updated"):
        if s.get(k) not in (None, ""):
            print("%s: %s" % (k, s[k]))
    if s.get("seal_error"):
        print("warning: %s; do not run git in that worktree, discard it" % s["seal_error"])
    if s.get("usage"):
        print("usage: %s" % " ".join("%s=%s" % kv for kv in sorted(s["usage"].items())))
    return EXIT_OK


def show_result(job):
    result, final = job.dir / "result.json", job.dir / "final.txt"
    if result.is_file():
        print(render_result(json.loads(result.read_text())))
    elif final.is_file():
        print(final.read_text().rstrip("\n"))
    else:
        return False
    return True


def cmd_result(ctx, a):
    job = load_job(ctx, a.id)
    if a.full:
        for p in (job.dir / "result.json", job.dir / "final.txt"):
            if p.is_file():
                print("== %s" % p.name)
                print(p.read_text().rstrip("\n"))
        return EXIT_OK
    if not show_result(job):
        die(EXIT_FAILED, "job %s has no result (state %s)" % (job.id, job.state().get("state")))
    return EXIT_OK


def cmd_log(ctx, a):
    job = load_job(ctx, a.id)
    attempts = sorted((p for p in (job.dir / "attempts").iterdir() if p.name.isdigit()),
                      key=lambda p: int(p.name))
    for adir in attempts:
        print("== attempt %s" % adir.name)
        try:
            with open(adir / "events.jsonl", "rb") as f:
                for raw in f:
                    line = raw.decode("utf-8", "replace").rstrip("\n") if a.raw \
                        else codex.summarize_event(raw)
                    if line:
                        print(line)
        except OSError:
            pass
    return EXIT_OK


def cmd_list(ctx, a):
    jobs_dir = ctx.root / "jobs"
    if not jobs_dir.is_dir():
        return EXIT_OK
    for d in sorted(jobs_dir.iterdir(), reverse=True):
        if not JOB_RE.match(d.name):
            continue
        job = Job(ctx.root, d.name)
        s = job.state()
        if a.active and s.get("state") not in ACTIVE:
            continue
        try:
            r = job.request()
        except (OSError, ValueError):
            r = {}
        print("%s  %-11s %-6s %-14s %s" % (job.id, s.get("state", "?"), r.get("mode", "?"),
                                           r.get("project") or "-", s.get("updated", "")))
    return EXIT_OK


def _same_process(pid, started):
    """pid is still the process the runner launched; unknown identity never matches."""
    return bool(pid and started and alive(pid) and proc_start(pid) == started)


def cmd_sweep(ctx, a):
    """Mark jobs whose runner died interrupted (killing an orphaned codex group), then delete
    finished jobs and idle sessions past retention_days along with their codex threads."""
    s = ctx.settings()
    jobs_dir = ctx.root / "jobs"
    bin_path = None
    try:
        bin_path = resolve_bin(s["codex"]["bin"])
    except Fail:
        pass
    cutoff = time.time() - s["retention"]
    interrupted = removed = forgotten = kept = 0
    sessions_dir = ctx.root / "sessions"
    # Sessions first, each decided under its lock: a busy or fresh session's thread is live, and
    # nothing below may delete a live thread. Lock files stay: unlinking one races its waiters.
    live_threads, doomed_threads = set(), []
    for p in sorted(sessions_dir.glob("*.json")) if sessions_dir.is_dir() else []:
        fd = flock_try(p.with_suffix(".lock"))
        try:
            try:
                sess = json.loads(p.read_text())
            except (OSError, ValueError):
                continue
            thread = sess.get("thread_id")
            if fd is not None and sess.get("last_used_epoch", 0) < cutoff:
                if thread:
                    doomed_threads.append(thread)
                p.unlink()
            elif thread:
                live_threads.add(thread)
        finally:
            flock_release(fd)
    for d in sorted(jobs_dir.iterdir()) if jobs_dir.is_dir() else []:
        if not JOB_RE.match(d.name):
            continue
        job = Job(ctx.root, d.name)
        fd = job.lock()
        if fd is None:
            continue  # a live runner holds it
        try:
            st = job.state()  # under the lock: a runner's last write is in
            if reap(job):
                interrupted += 1
                notify(ctx, job, "codex task interrupted",
                       "%s: its runner died; delegate.sh resume %s" % (job.id, job.id))
            elif st.get("updated_epoch", 0) < cutoff:
                rc, why = cleanup_task(ctx, job)
                if rc != 0:
                    kept += 1
                    continue
                doomed_threads += st.get("threads", [])
                shutil.rmtree(job.dir, ignore_errors=True)
                removed += 1
        finally:
            flock_release(fd)
    doomed_threads = [t for t in doomed_threads if t not in live_threads]
    if doomed_threads and bin_path:
        env = codex.child_env(codex.home_dir(ctx.agent_dir), os.environ)
        for t in sorted(set(doomed_threads)):
            try:
                rc = subprocess.run(codex.forget_argv(bin_path, t), env=env,
                                    stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                    stderr=subprocess.DEVNULL, timeout=30).returncode
            except (OSError, subprocess.TimeoutExpired, codex.EngineError):
                rc = 1
            forgotten += rc == 0
    print("interrupted %d, removed %d, forgot %d codex thread(s)" % (interrupted, removed, forgotten)
          + (", kept %d task(s) holding work" % kept if kept else ""))
    return EXIT_OK


def cmd_setup(ctx, a):
    eng = ctx.engine(require_enabled=False)
    print("CODEX_HOME: %s" % eng["home"])
    if not eng["codex"]["enabled"]:
        print("codex delegation is off (agent.delegate.engines.codex.enabled)")
    version = ctx.preflight(eng, [(m, str(ctx.root)) for m in ("ask", "review")])
    print("ready: %s, model %s" % (version, eng["codex"]["model"]))
    return EXIT_OK


def read_spec(path):
    try:
        data = sys.stdin.buffer.read(MAX_SPEC_BYTES + 1) if path == "-" else \
            open(os.path.expanduser(path), "rb").read(MAX_SPEC_BYTES + 1)
    except OSError as e:
        die(EXIT_USAGE, "cannot read spec %s: %s" % (path, e))
    if len(data) > MAX_SPEC_BYTES:
        die(EXIT_USAGE, "spec is over %d bytes" % MAX_SPEC_BYTES)
    spec = data.decode("utf-8", "replace")
    if not spec.strip():
        die(EXIT_USAGE, "task needs a non-empty spec")
    return spec


def check_list(flat, project, accepts):
    if len(accepts) > MAX_CHECKS:
        die(EXIT_USAGE, "at most %d --accept commands" % MAX_CHECKS)
    for c in accepts:
        if not c.strip() or "\0" in c or "\n" in c:
            die(EXIT_USAGE, "invalid --accept command %r" % c)
    validate = flat.get("projects.%s.exec.validate" % project, "").strip()
    return ([validate] if validate else []) + list(accepts)


def cmd_task(ctx, a):
    spec = read_spec(a.spec)
    if a.base and (not BRANCH_RE.match(a.base) or ".." in a.base):
        die(EXIT_USAGE, "invalid base branch %r" % a.base)
    eng = ctx.engine()
    s = eng["settings"]
    project_path = resolve_cwd(ctx.flat, a.project, None)
    checks = check_list(ctx.flat, a.project, a.accept or [])
    if not BRANCH_RE.match(s["branch_prefix"] + "/x"):
        die(EXIT_CONFIG, "invalid agent.branch_prefix %r" % s["branch_prefix"])
    ctx.preflight(eng, [("task", project_path)])
    job_id = Job.new_id()
    wt_root = ctx.root / "worktrees"
    wt_root.mkdir(parents=True, exist_ok=True, mode=0o700)
    worktree = os.path.join(os.path.realpath(str(wt_root)), job_id)
    branch = "%s/%s" % (s["branch_prefix"], job_id)
    job = Job.create(ctx.root, {"engine": "codex", "mode": "task", "project": a.project,
                                "project_path": project_path, "model": eng["codex"]["model"],
                                "effort": eng["codex"]["effort"]["task"], "base": a.base,
                                "checks": checks, "detached": bool(a.detach)}, spec, job_id)
    lock = job.lock()
    sys.stderr.write("job: %s\n" % job.id)
    job.write_state(branch=branch, worktree=worktree)
    atomic_write(job.dir / "commit-msg.txt", commit_message(spec, job.id))
    argv = ["bash", str(TASK_SH), "prepare", a.project, job.id, worktree, branch] + \
        ([a.base] if a.base else [])
    env = dict(os.environ, DG_LOG=str(job.dir / "task.log"))
    try:
        rc, out = run_supervised(argv, env, project_path, 1800, job.dir / "prepare.out")
    except Fail as f:
        job.write_state(state="cancelled", reason=str(f))
        raise
    info = dict(l.split("=", 1) for l in out.splitlines() if "=" in l)
    if rc != 0 or not info.get("admin"):
        err = Path(str(job.dir / "prepare.out") + ".err").read_text(errors="replace").strip()
        job.write_state(state="failed", reason=(err.splitlines() or ["prepare failed"])[-1][:300])
        cleanup_task(ctx, job, force=True)
        die(EXIT_CONFIG, "could not prepare a worktree: %s" % (err or "exit %d" % rc))
    job.write_state(base=info.get("base"), base_sha=info.get("base_sha"), admin=info["admin"],
                    setup=info.get("setup"), stale=info.get("stale") == "1")
    if info.get("setup") == "failed":
        sys.stderr.write("delegate: exec.worktree_setup failed; see %s\n" % (job.dir / "task.log"))
    checks_text = "\n".join("- `%s`" % c for c in checks) or NO_CHECKS
    prompt = TASK_PREAMBLE.format(checks=checks_text) + spec.strip() + "\n"
    atomic_write(job.dir / "prompt.md", prompt)
    return go(ctx, eng, job, lock, prompt, a.detach)


def task_job(ctx, job_id, states):
    job = load_job(ctx, job_id)
    if job.request().get("mode") != "task":
        die(EXIT_USAGE, "job %s is not a task" % job.id)
    lock = job.lock()
    if lock is None:
        die(EXIT_FAILED, "job %s is busy" % job.id)
    st = job.state().get("state")
    if st not in states:
        flock_release(lock)
        die(EXIT_USAGE, "job %s is %s, not %s" % (job.id, st, " or ".join(states)))
    return job, lock


def cmd_reply(ctx, a):
    answer = read_text_arg(a.answer)
    if not answer.strip():
        die(EXIT_USAGE, "reply needs an answer")
    job, lock = task_job(ctx, a.id, ("blocked",))
    if not job.state().get("thread_id"):
        flock_release(lock)
        die(EXIT_FAILED, "job %s has no codex thread to resume" % job.id)
    eng = ctx.engine()
    ctx.preflight(eng, [])
    job.write_state(state="queued", reason="reply")
    return go(ctx, eng, job, lock, REPLY_PROMPT % answer.strip(), a.detach)


def cmd_resume(ctx, a):
    job, lock = task_job(ctx, a.id, RESUMABLE)
    eng = ctx.engine()
    ctx.preflight(eng, [])
    if job.state().get("thread_id"):
        prompt = RESUME_PROMPT
    else:
        prompt = (job.dir / "prompt.md").read_text()
    job.write_state(state="queued", reason="resume")
    return go(ctx, eng, job, lock, prompt, a.detach)


def cmd_run(ctx, a):
    """The detached runner (spawn_runner); holds the job lock it inherited."""
    job = load_job(ctx, a.id)
    try:
        fcntl.flock(a.lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        die(EXIT_FAILED, "runner for %s does not hold its lock" % job.id)
    prompt = (job.dir / "next-prompt.md").read_text()
    try:
        eng = ctx.engine()
        ctx.preflight(eng, [])
    except Fail as f:
        job.write_state(state="failed", reason=str(f)[:300])
        notify(ctx, job, "codex task failed", "%s: delegate.sh status %s" % (job.id, job.id))
        raise
    return report(*run_task(ctx, eng, job, a.lock_fd, prompt))


STATE_EXIT = {"succeeded": EXIT_OK, "blocked": EXIT_BLOCKED, "failed": EXIT_FAILED,
              "interrupted": EXIT_FAILED, "cancelled": EXIT_CANCELLED}


def reap(job):
    """Mark an active job whose runner died interrupted, killing its orphaned codex group only if
    the pid still has its recorded start time. Call with the job lock held."""
    st = job.state()
    if st.get("state") not in ACTIVE:
        return False
    if st.get("pgid") and _same_process(st["pgid"], st.get("proc_start")):
        kill_tree(st["pgid"], st["pgid"])
    changes = {}
    # A runner killed mid-turn never recorded the thread that turn started; resume needs it.
    if st.get("attempt"):
        tid = codex.parse_turn(job.dir / "attempts" / str(st["attempt"]) / "events.jsonl",
                               os.devnull, os.devnull)["thread_id"]
        if tid and tid not in st.get("threads", []):
            changes = {"thread_id": tid, "threads": st.get("threads", []) + [tid]}
    job.write_state(state="interrupted", pid=None, pgid=None, runner_pid=None,
                    reason="runner exited without finishing", **changes)
    seal(job)
    return True


def cmd_wait(ctx, a):
    job = load_job(ctx, a.id)
    deadline = time.monotonic() + a.timeout if a.timeout else None
    while True:
        st = job.state().get("state")
        if st not in ACTIVE:
            break
        fd = job.lock()
        if fd is not None:
            try:
                reap(job)
            finally:
                flock_release(fd)
            continue
        if deadline is not None and time.monotonic() > deadline:
            sys.stderr.write("delegate: %s is still %s\n" % (job.id, st))
            return EXIT_LIMIT
        check_cancel()
        time.sleep(min(1.0, POLL * 4))
    s = job.state()
    output = job.dir / "output.txt"
    text = output.read_text() if output.is_file() else ""
    if text.strip():
        print(text.rstrip("\n"))
    else:
        show_result(job)
    if s.get("state") != "succeeded" and s.get("reason"):
        sys.stderr.write("delegate: %s %s: %s\n" % (job.id, s.get("state"), s["reason"]))
    return STATE_EXIT.get(s.get("state"), EXIT_LIMIT)


def cmd_cancel(ctx, a):
    job = load_job(ctx, a.id)
    st = job.state()
    if st.get("state") in TERMINAL:
        print("%s is already %s" % (job.id, st.get("state")))
        return EXIT_OK
    fd = job.lock()
    if fd is not None:  # no runner: a blocked, deferred or interrupted job, or a dead runner
        try:
            reap(job)
            job.write_state(state="cancelled", reason="cancelled by delegate.sh cancel")
        finally:
            flock_release(fd)
    else:
        pid, started = st.get("runner_pid"), st.get("runner_start")
        if not _same_process(pid, started):
            die(EXIT_FAILED, "job %s is busy and its runner cannot be identified" % job.id)
        os.kill(pid, signal.SIGTERM)
        fd = flock_wait(job.dir / "lock", KILL_GRACE + 60)
        flock_release(fd)
        if fd is None:
            die(EXIT_FAILED, "runner of %s did not stop" % job.id)
    print("%s %s" % (job.id, job.state().get("state")))
    return EXIT_OK


def cmd_publish(ctx, a):
    job, lock = task_job(ctx, a.id, ("succeeded",))
    try:
        st, req = job.state(), job.request()
        try:
            head = subprocess.run(["git", "-C", req["project_path"], "rev-parse", "--verify", "-q",
                                   "refs/heads/%s" % st["branch"]], stdout=subprocess.PIPE,
                                  stderr=subprocess.DEVNULL, timeout=30).stdout.decode().strip()
        except (OSError, subprocess.TimeoutExpired):
            head = ""
        if not st.get("commit") or head != st["commit"]:
            die(EXIT_FAILED, "%s no longer points at the verified commit %s; refusing"
                % (st["branch"], st.get("commit")))
        env = dict(os.environ, EA_PUSH_BASE=st.get("base") or "")
        try:
            p = subprocess.run(["bash", str(HERE / "confined-push.sh"), st["branch"]],
                               cwd=req["project_path"], env=env, stdin=subprocess.DEVNULL,
                               timeout=300)
        except subprocess.TimeoutExpired:
            die(EXIT_LIMIT, "push timed out")
        if p.returncode != 0:
            die(EXIT_FAILED, "push failed (exit %d)" % p.returncode)
        job.write_state(published=st["commit"])
        print("pushed %s (%s)" % (st["branch"], st["commit"][:12]))
        return EXIT_OK
    finally:
        flock_release(lock)


def cmd_discard(ctx, a):
    job, lock = task_job(ctx, a.id, TERMINAL + RESUMABLE + ("blocked",))
    try:
        st = job.state()
        rc, out = cleanup_task(ctx, job, force=True)
        if rc != 0:
            die(EXIT_FAILED, "could not discard %s: %s" % (job.id, out or "exit %d" % rc))
        if st.get("state") not in TERMINAL:
            job.write_state(state="cancelled", reason="discarded")
        job.write_state(discarded=True)
        print("discarded %s (worktree and %s removed)" % (job.id, st.get("branch")))
        return EXIT_OK
    finally:
        flock_release(lock)


def cleanup_task(ctx, job, force=False):
    """Remove a task's worktree and branch unless they hold work (see delegate-task.sh cleanup).
    Returns (rc, reason)."""
    st, req = job.state(), job.request()
    if not st.get("branch") or not req.get("project_path") or st.get("discarded"):
        return 0, ""
    argv = ["bash", str(TASK_SH), "cleanup", req["project_path"], st.get("worktree", ""),
            st["branch"]] + (["--force"] if force else [])
    env = dict(os.environ, DG_LOG=str(job.dir / "task.log"))
    try:
        p = subprocess.run(argv, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                           stderr=subprocess.STDOUT, timeout=120)
    except (OSError, subprocess.TimeoutExpired) as e:
        return 1, str(e)
    return p.returncode, p.stdout.decode("utf-8", "replace").strip()


def parser():
    p = argparse.ArgumentParser(prog="delegate.sh", description=__doc__.splitlines()[0])
    sub = p.add_subparsers(dest="cmd", required=True)
    ask = sub.add_parser("ask", help="one-off read-only question")
    ask.add_argument("--project")
    ask.add_argument("--cwd")
    ask.add_argument("--session")
    ask.add_argument("question", nargs="+", help="question text, or - for stdin")
    rv = sub.add_parser("review", help="read-only code review")
    rv.add_argument("--project")
    rv.add_argument("--cwd")
    rv.add_argument("--base")
    rv.add_argument("--commit")
    rv.add_argument("--uncommitted", action="store_true")
    rv.add_argument("instructions", nargs="*", help="custom instructions, or - for stdin")
    for name in ("status", "result", "log"):
        c = sub.add_parser(name)
        c.add_argument("id")
        if name == "result":
            c.add_argument("--full", action="store_true")
        if name == "log":
            c.add_argument("--raw", action="store_true")
    tk = sub.add_parser("task", help="spec-driven task in a fresh worktree, verified and committed")
    tk.add_argument("--project", required=True)
    tk.add_argument("--spec", required=True, help="spec file, or - for stdin")
    tk.add_argument("--base")
    tk.add_argument("--accept", action="append", help="acceptance command (repeatable)")
    tk.add_argument("--detach", action="store_true")
    rp = sub.add_parser("reply", help="answer a blocked task's questions")
    rp.add_argument("--detach", action="store_true")
    rp.add_argument("id")
    rp.add_argument("answer", nargs="+", help="answer text, or - for stdin")
    rs = sub.add_parser("resume", help="continue an interrupted, deferred or timed-out task")
    rs.add_argument("--detach", action="store_true")
    rs.add_argument("id")
    wt = sub.add_parser("wait", help="wait for a job to stop running")
    wt.add_argument("--timeout", type=float, default=0)
    wt.add_argument("id")
    for name in ("cancel", "publish", "discard"):
        sub.add_parser(name).add_argument("id")
    run = sub.add_parser("_run", help=argparse.SUPPRESS)
    run.add_argument("id")
    run.add_argument("--lock-fd", type=int, required=True)
    ls = sub.add_parser("list")
    ls.add_argument("--active", action="store_true")
    sub.add_parser("sweep")
    sub.add_parser("setup", help="render CODEX_HOME and run preflight")
    return p


COMMANDS = {"ask": cmd_ask, "review": cmd_review, "status": cmd_status, "result": cmd_result,
            "log": cmd_log, "list": cmd_list, "sweep": cmd_sweep, "setup": cmd_setup,
            "task": cmd_task, "reply": cmd_reply, "resume": cmd_resume, "wait": cmd_wait,
            "cancel": cmd_cancel, "publish": cmd_publish, "discard": cmd_discard, "_run": cmd_run}


def main(argv):
    for sig in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(sig, on_signal)
    a = parser().parse_args(argv)
    try:
        return COMMANDS[a.cmd](Context(), a)
    except Fail as f:
        sys.stderr.write("delegate: %s\n" % f)
        return f.code


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
