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
ACTIVE = ("queued", "running")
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

CANCEL = {"signal": None}


class Fail(Exception):
    def __init__(self, code, message):
        Exception.__init__(self, message)
        self.code = code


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
                     for m, d in (("ask", 600), ("review", 1200), ("task", 5400), ("stall", 300))},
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

    @classmethod
    def create(cls, root, request, spec):
        stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
        job = cls(root, "dg-%s-%s" % (stamp, secrets.token_hex(4)))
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
    """What one job does per attempt; subclassed per mode."""
    mode = None
    stdin = True

    def argv(self, adir, n):
        raise NotImplementedError

    def on_other_error(self, turn):
        return False

    def finish(self, job, turn):
        raise NotImplementedError


def execute(ctx, eng, job, plan, cwd, prompt):
    s = eng["settings"]
    lock = job.lock()
    if lock is None:
        die(EXIT_FAILED, "job %s is busy" % job.id)
    cap = eng["codex"]["daily_tokens"]

    def refuse_over_cap():
        job.write_state(state="over_budget", reason="daily_tokens %d reached" % cap)
        die(EXIT_LIMIT, "codex daily_tokens (%d) reached for %s UTC" % (cap, today_utc()))

    if over_cap(ctx.root, cap):
        refuse_over_cap()
    try:
        slot = acquire_slot(ctx.root, "codex", eng["codex"]["max_concurrent"], s["slot_wait"],
                            lambda: job.write_state(state="queued", reason="waiting for a codex slot"))
    except Fail as f:
        job.write_state(state="cancelled", reason=str(f))
        raise
    if slot is None:
        job.write_state(state="timeout", reason="no codex slot within %ss" % s["slot_wait"])
        die(EXIT_LIMIT, "no free codex slot within %ss" % int(s["slot_wait"]))
    if over_cap(ctx.root, cap):  # spent by the jobs we waited behind
        flock_release(slot)
        refuse_over_cap()
    started = time.monotonic()
    totals = {"input": 0, "cached": 0, "output": 0, "reasoning": 0, "estimated": 0}
    outcome, code, message, out = "failed", EXIT_FAILED, "", ""
    try:
        transient = 0
        n = 0
        while True:
            n += 1
            adir = job.attempt_dir(n)
            (adir / "prompt.md").write_text(prompt)
            job.write_state(state="running", attempt=n, reason="")
            try:
                argv = plan.argv(adir, n)
                codex.verify_home(eng["home"], eng["files"])
                codex.recheck_layers(eng["layers"], cwd)
                reason, _ = run_process(job, adir, argv, cwd, eng["env"],
                                        adir / "prompt.md" if plan.stdin else None,
                                        s["timeouts"][plan.mode], s["timeouts"]["stall"])
            except (OSError, codex.EngineError) as e:
                outcome, code, message = "failed", EXIT_CONFIG, "cannot launch codex: %s" % e
                break
            turn = codex.parse_turn(adir / "events.jsonl", adir / "stderr.log", adir / "last.txt")
            (adir / "turn.json").write_text(json.dumps(turn, indent=2, sort_keys=True) + "\n")
            if turn["thread_id"]:
                st = job.state()
                if turn["thread_id"] not in st.get("threads", []):
                    job.write_state(threads=st.get("threads", []) + [turn["thread_id"]],
                                    thread_id=turn["thread_id"])
            for k, src in (("input", "input_tokens"), ("cached", "cached_input_tokens"),
                           ("output", "output_tokens"), ("reasoning", "reasoning_output_tokens")):
                totals[k] += (turn["usage"] or {}).get(src, 0)
            if turn["thread_id"] and not turn["usage_reported"]:
                totals["estimated"] += eng["codex"]["unreported_tokens"]
            if reason == "cancelled":
                outcome, code, message = "cancelled", EXIT_CANCELLED, "cancelled"
                break
            if reason in ("stall", "wall"):
                what = ("no output for %ss" % int(s["timeouts"]["stall"]) if reason == "stall"
                        else "over %ss" % int(s["timeouts"][plan.mode]))
                outcome, code, message = "timeout", EXIT_LIMIT, "codex killed: " + what
                break
            if turn["completed"]:
                outcome, code, out, message = plan.finish(job, turn)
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
                continue
            if cls == "other" and plan.on_other_error(turn):
                continue
            outcome, code, message = "failed", EXIT_FAILED, "codex failed: " + err
            break
    except Fail as f:
        outcome, code, message = ("cancelled" if f.code == EXIT_CANCELLED else "failed",
                                  f.code, str(f))
    finally:
        job.write_state(state=outcome, reason=message.splitlines()[0][:300] if message else "",
                        usage=totals)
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

    def finish(self, job, turn):
        """(outcome, exit code, stdout text, stderr message)."""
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

    def finish(self, job, turn):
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
    ctx.preflight(eng, [(codex.profile_name("ask"), cwd)])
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
    ctx.preflight(eng, [(codex.profile_name("review"), cwd)])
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
    for k in ("state", "reason", "attempt", "thread_id", "updated"):
        if s.get(k) not in (None, ""):
            print("%s: %s" % (k, s[k]))
    if s.get("usage"):
        print("usage: %s" % " ".join("%s=%s" % kv for kv in sorted(s["usage"].items())))
    return EXIT_OK


def cmd_result(ctx, a):
    job = load_job(ctx, a.id)
    result, final = job.dir / "result.json", job.dir / "final.txt"
    if a.full:
        for p in (result, final):
            if p.is_file():
                print("== %s" % p.name)
                print(p.read_text().rstrip("\n"))
        return EXIT_OK
    if result.is_file():
        print(render_result(json.loads(result.read_text())))
    elif final.is_file():
        print(final.read_text().rstrip("\n"))
    else:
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
    interrupted = removed = forgotten = 0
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
            if st.get("state") in ACTIVE:
                if st.get("pgid") and _same_process(st["pgid"], st.get("proc_start")):
                    kill_tree(st["pgid"], st["pgid"])
                job.write_state(state="interrupted", pid=None, pgid=None,
                                reason="runner exited without finishing")
                interrupted += 1
            elif st.get("updated_epoch", 0) < cutoff:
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
    print("interrupted %d, removed %d, forgot %d codex thread(s)" % (interrupted, removed, forgotten))
    return EXIT_OK


def cmd_setup(ctx, a):
    eng = ctx.engine(require_enabled=False)
    print("CODEX_HOME: %s" % eng["home"])
    if not eng["codex"]["enabled"]:
        print("codex delegation is off (agent.delegate.engines.codex.enabled)")
    version = ctx.preflight(eng, [(codex.profile_name(m), str(ctx.root))
                                  for m in ("ask", "review")])
    print("ready: %s, model %s" % (version, eng["codex"]["model"]))
    return EXIT_OK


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
    ls = sub.add_parser("list")
    ls.add_argument("--active", action="store_true")
    sub.add_parser("sweep")
    sub.add_parser("setup", help="render CODEX_HOME and run preflight")
    return p


COMMANDS = {"ask": cmd_ask, "review": cmd_review, "status": cmd_status, "result": cmd_result,
            "log": cmd_log, "list": cmd_list, "sweep": cmd_sweep, "setup": cmd_setup}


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
