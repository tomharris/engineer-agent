"""Codex engine for delegate.py: CODEX_HOME rendering, preflight, argv and event parsing.

The broker owns processes, state and limits; this module only knows codex. Every flag and config
key comes from here, never from the request or the model.
"""
import hashlib
import json
import os
import re
import subprocess
import tempfile
import time
from pathlib import Path

NAME = "codex"
EFFORTS = ("minimal", "low", "medium", "high", "xhigh")
MODEL_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._:-]{0,63}$")

# Never in argv. All configuration goes through the rendered CODEX_HOME, so -c/--enable/--disable
# are refused too: they could override the sandbox or approval policy after preflight checked them.
FORBIDDEN = {
    "--dangerously-bypass-approvals-and-sandbox", "--dangerously-bypass-hook-trust", "--trust",
    "--cloud", "--remote", "--full-auto", "--yolo", "-c", "--config", "--enable", "--disable",
    "-s", "--sandbox", "--add-dir", "--approve-for-me",
}

# Help text that must name each flag. Missing → refuse (no fallback).
REQUIRED_FLAGS = (
    (("--help",), ("--profile",)),
    (("exec", "--help"), ("--json", "--output-schema", "--output-last-message", "--ephemeral",
                          "--skip-git-repo-check", "--no-subagents", "--strict-config")),
    (("exec", "resume", "--help"), ("--json", "--output-schema", "--output-last-message",
                                    "--strict-config", "--skip-git-repo-check")),
    (("exec", "review", "--help"), ("--json", "--output-last-message", "--ephemeral", "--base",
                                    "--uncommitted", "--commit", "--strict-config")),
    (("sandbox", "--help"), ("--permission-profile", "--cd")),
    (("delete", "--help"), ("--force",)),
)

HEADER = "# Rendered by engineer-agent (scripts/delegate_codex.py) from engineer.yaml. Edits are overwritten.\n"

# The base config is the most restrictive: a missing profile silently falls back to it.
BASE_TEMPLATE = HEADER + """model = "{model}"
approval_policy = "never"
sandbox_mode = "read-only"

[history]
persistence = "none"

[features]
memories = false

[sandbox_workspace_write]
network_access = false
exclude_slash_tmp = true
exclude_tmpdir_env_var = true
"""

PROFILE_SANDBOX = {"ask": "read-only", "review": "read-only", "task": "workspace-write"}

# Passed through to codex; everything else (tokens, API keys) is dropped.
ENV_PASS = ("HOME", "USER", "LOGNAME", "PATH", "LANG", "LC_ALL", "TMPDIR", "SSL_CERT_FILE",
            "SSL_CERT_DIR", "HTTPS_PROXY", "https_proxy", "HTTP_PROXY", "http_proxy", "NO_PROXY",
            "no_proxy", "ALL_PROXY", "all_proxy")

AUTH_RE = re.compile(r"not logged in|\b401\b|unauthori[sz]ed|codex login|refresh token|"
                     r"token (?:has )?expired|authentication", re.I)
CONFIG_RE = re.compile(r"error loading config|unknown configuration field|invalid --profile", re.I)
LIMIT_RE = re.compile(r"usage limit|rate.?limit|\b429\b|quota|too many requests|limit reached", re.I)
TRANSIENT_RE = re.compile(r"\b5\d\d\b|stream (?:disconnected|error|closed)|connection "
                          r"(?:reset|refused|closed|error)|timed? ?out|network|temporar|"
                          r"unavailable|overloaded|unexpected eof", re.I)


class EngineError(Exception):
    """A preflight or configuration failure (exit 3)."""


def home_dir(agent_dir):
    return Path(agent_dir) / "delegate" / "codex-home"


def profile_name(mode):
    return "ea-" + mode


def render(settings):
    """{filename: text} for CODEX_HOME. settings: model, effort{ask,review,task}."""
    model = settings["model"]
    if not MODEL_RE.match(model or ""):
        raise EngineError("agent.delegate.engines.codex.model is missing or invalid")
    files = {"config.toml": BASE_TEMPLATE.format(model=model)}
    for mode, sandbox in PROFILE_SANDBOX.items():
        effort = settings["effort"][mode]
        if effort not in EFFORTS:
            raise EngineError("agent.delegate.engines.codex.effort.%s must be one of %s"
                              % (mode, ", ".join(EFFORTS)))
        files[profile_name(mode) + ".config.toml"] = (
            HEADER + 'model_reasoning_effort = "%s"\nsandbox_mode = "%s"\n' % (effort, sandbox))
    return files


def sync_home(home, files):
    """Write the rendered files when they differ. Returns a digest of the rendering."""
    home = Path(home)
    home.mkdir(parents=True, exist_ok=True)
    os.chmod(home, 0o700)
    digest = hashlib.sha256()
    for name in sorted(files):
        text = files[name]
        digest.update(name.encode() + b"\0" + text.encode() + b"\0")
        path = home / name
        try:
            if path.read_text() == text:
                continue
        except OSError:
            pass
        tmp = home / (".%s.%d.tmp" % (name, os.getpid()))
        tmp.write_text(text)
        os.chmod(tmp, 0o600)
        os.replace(tmp, path)
    return digest.hexdigest()


def child_env(home, environ):
    env = {k: environ[k] for k in ENV_PASS if environ.get(k)}
    env["CODEX_HOME"] = str(home)
    env["NO_COLOR"] = "1"
    return env


def _run(argv, env, cwd=None, timeout=30):
    try:
        p = subprocess.run(argv, env=env, cwd=cwd, stdin=subprocess.DEVNULL,
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=timeout)
    except OSError as e:
        if cwd:
            raise EngineError("cannot launch codex in %s: %s" % (cwd, e))
        return 127, str(e)
    except subprocess.TimeoutExpired as e:
        return 127, str(e)
    return p.returncode, p.stdout.decode("utf-8", "replace")


PERMS_TAG = "<permissions instructions>"
PERMS_RE = re.compile(r"<permissions instructions>(.*)</permissions instructions>", re.S)
SANDBOX_RE = re.compile(r"`sandbox_mode` is `([a-z-]+)`")
APPROVAL_RE = re.compile(r"Approval policy is currently ([a-z-]+)\.")
ROOT_RE = re.compile(r"The writable root is `([^`]+)`\.")
ROOTS_RE = re.compile(r"writable roots? (?:is|are)", re.I)
NETWORK_RESTRICTED = "Network access is restricted."


def _strings(o):
    if isinstance(o, str):
        yield o
    elif isinstance(o, dict):
        for v in o.values():
            yield from _strings(v)
    elif isinstance(o, list):
        for v in o:
            yield from _strings(v)


def prompt_policy(text):
    """{sandbox, approval, network_restricted, roots} from `debug prompt-input` JSON, or None.
    roots is None when the block names writable roots in a form other than one root. Read only from codex's
    own permissions block: a whole developer-message part, and the only block and policy sentences
    anywhere in the prompt, so other text can neither quote nor add one. Prompt text alone can be
    shaped by a trusted project layer (include_permissions_instructions = false plus
    developer_instructions); verify_home is what keeps every project untrusted."""
    try:
        items = json.loads(text)
    except ValueError:
        return None
    if not isinstance(items, list):
        return None
    strings = list(_strings(items))
    for pattern in (re.compile(re.escape(PERMS_TAG)), SANDBOX_RE, APPROVAL_RE):
        if sum(len(pattern.findall(s)) for s in strings) != 1:
            return None
    for item in items:
        if not isinstance(item, dict) or item.get("role") != "developer":
            continue
        for part in item.get("content") or []:
            m = PERMS_RE.fullmatch(part.get("text", "").strip()) if isinstance(part, dict) else None
            if m:
                block = m.group(1)
                sb, ap = SANDBOX_RE.findall(block), APPROVAL_RE.findall(block)
                if len(sb) != 1 or len(ap) != 1:
                    return None
                roots = ROOT_RE.findall(block)
                mentions = len(ROOTS_RE.findall(block))
                return {"sandbox": sb[0], "approval": ap[0],
                        "network_restricted": NETWORK_RESTRICTED in block,
                        "roots": roots if len(roots) == mentions else None}
    return None


def policy_ok(mode, policy, cwd):
    """ask/review: read-only. task: workspace-write limited to cwd itself, network off."""
    if not policy or policy["approval"] != "never" or policy["sandbox"] != PROFILE_SANDBOX[mode]:
        return False
    if mode != "task":
        return True
    return policy["network_restricted"] and policy["roots"] == [os.path.realpath(cwd)]


def project_layers(cwd):
    """Digest of the policy files (config.toml, rules/) of every .codex/ from cwd up to /, where
    codex finds a trusted project's layers. A probe's verdict holds only while this is unchanged.
    Not the whole tree: ~/.codex is an ancestor of most projects and holds gigabytes of sessions."""
    h = hashlib.sha256()
    d = Path(cwd)
    for top in [p / ".codex" for p in [d] + list(d.parents)]:
        paths = [top / "config.toml"]
        try:
            paths += sorted((top / "rules").iterdir())
        except OSError:
            pass
        for path in paths:
            try:
                data = path.read_bytes()
            except FileNotFoundError:
                continue
            except OSError as e:
                data = b"E%d" % (e.errno or 0)
            h.update(str(path).encode() + b"\0" + hashlib.sha256(data).digest())
    return h.hexdigest()


def probe(bin_path, home, env, mode, cwd):
    """Raise unless codex tells the model, for mode's profile in cwd, the policy policy_ok wants.
    Returns the project_layers digest the verdict holds for."""
    profile = profile_name(mode)
    before = project_layers(cwd)
    rc, text = _run([bin_path, "-p", profile, "debug", "prompt-input", "preflight"], env,
                    cwd=cwd, timeout=60)
    if rc != 0 or not policy_ok(mode, prompt_policy(text), cwd) or project_layers(cwd) != before:
        want = ("a workspace-write sandbox limited to the worktree, network off," if mode == "task"
                else "a read-only sandbox")
        raise EngineError("CODEX_HOME %s profile %s does not yield %s with approval policy never "
                          "in %s; refusing" % (home, profile, want, cwd))
    return before


def preflight(bin_path, home, env, cache_path, digest, probes):
    """Raise EngineError unless codex has every flag we use, each (mode, cwd) in probes passes
    probe(), and the home is logged in with a ChatGPT plan.
    Only the flag check is cached (per binary, version, rendering): the prompt probe runs in the
    launch cwd every time, since a trusted project's .codex/config.toml can widen the sandbox.
    Returns (version, {cwd: project_layers digest}) for the launcher to recheck."""
    rc, out = _run([bin_path, "--version"], env)
    if rc != 0:
        raise EngineError("codex not runnable at %s: %s" % (bin_path, out.strip()[:200]))
    version = out.strip()
    key = "%s|%s|%s" % (bin_path, version, digest)
    cached = {}
    try:
        cached = json.loads(Path(cache_path).read_text())
    except (OSError, ValueError):
        pass
    if cached.get("key") != key:
        for args, flags in REQUIRED_FLAGS:
            rc, text = _run([bin_path] + list(args), env)
            missing = [f for f in flags if f not in text]
            if rc != 0 or missing:
                raise EngineError("%s (%s) lacks %s in `codex %s`; engineer-agent needs it"
                                  % (bin_path, version, ", ".join(missing) or "a working",
                                     " ".join(args)))
        Path(cache_path).parent.mkdir(parents=True, exist_ok=True)
        fd, tmp = tempfile.mkstemp(dir=str(Path(cache_path).parent), prefix=".preflight-")
        try:
            with os.fdopen(fd, "w") as f:
                f.write(json.dumps({"key": key, "version": version, "checked": int(time.time())}))
            os.replace(tmp, cache_path)
        except BaseException:
            try:
                os.unlink(tmp)
            except OSError:
                pass
            raise
    layers = {}
    for mode, cwd in probes:
        layers[cwd] = probe(bin_path, home, env, mode, cwd)
    rc, text = _run([bin_path, "login", "status"], env)
    if rc != 0 or "chatgpt" not in text.lower():
        raise EngineError("codex home %s is not logged in with a ChatGPT plan (%s). Run: "
                          "CODEX_HOME='%s' codex login --device-auth"
                          % (home, text.strip()[:120] or "no status", home))
    return version, layers


def verify_home(home, files):
    """Raise unless CODEX_HOME's rendered files are byte-identical to the rendering. Codex only
    applies a project's .codex layers when config.toml trusts that project, and ours never does."""
    for name in sorted(files):
        try:
            same = (Path(home) / name).read_text() == files[name]
        except OSError:
            same = False
        if not same:
            raise EngineError("CODEX_HOME %s no longer matches its rendering; refusing" % name)


def recheck_layers(layers, cwd):
    if project_layers(cwd) != layers[cwd]:
        raise EngineError("project .codex config under %s changed after preflight; refusing" % cwd)


def check_argv(argv):
    bad = [a for a in argv if a in FORBIDDEN or "danger" in a]
    if bad:
        raise EngineError("refusing to launch codex with %s" % ", ".join(bad))
    return argv


def ask_argv(bin_path, out_file, schema, thread_id=None, fresh_opts=()):
    head = [bin_path, "-p", profile_name("ask"), "exec"]
    tail = ["--json", "--strict-config", "--output-schema", str(schema), "-o", str(out_file), "-"]
    if thread_id:
        return check_argv(head + ["resume", thread_id, "--skip-git-repo-check"] + tail)
    return check_argv(head + ["--skip-git-repo-check", "--no-subagents"] + list(fresh_opts) + tail)


def task_argv(bin_path, out_file, schema, thread_id=None):
    head = [bin_path, "-p", profile_name("task"), "exec"]
    tail = ["--json", "--strict-config", "--output-schema", str(schema), "-o", str(out_file), "-"]
    if thread_id:
        return check_argv(head + ["resume", thread_id] + tail)
    return check_argv(head + ["--no-subagents"] + tail)


REVIEW_TARGETS = {
    "base": "the changes on the current branch against the base branch `%s` (from their merge "
            "base to HEAD)",
    "commit": "the changes introduced by commit `%s`",
    "uncommitted": "the staged, unstaged and untracked changes in the working tree",
}


def review_prompt(target, instructions):
    """codex rejects a target flag together with custom instructions, so a review with
    instructions names its target in the prompt instead."""
    kind, value = target
    what = REVIEW_TARGETS[kind] % value if value is not None else REVIEW_TARGETS[kind]
    return "Review %s.\n\nAdditional instructions:\n%s\n" % (what, instructions.strip())


def review_argv(bin_path, out_file, target, has_prompt):
    """target: ("base", branch) | ("commit", sha) | ("uncommitted", None). With has_prompt the
    target travels in the stdin prompt (review_prompt)."""
    kind, value = target
    argv = [bin_path, "-p", profile_name("review"), "exec", "review", "--json", "--strict-config",
            "--ephemeral", "-o", str(out_file)]
    if has_prompt:
        argv.append("-")
    else:
        argv.append("--" + kind)
        if value is not None:
            argv.append(value)
    return check_argv(argv)


def forget_argv(bin_path, thread_id):
    # Without --force, delete refuses when it has no terminal to confirm on.
    return check_argv([bin_path, "delete", "--force", thread_id])


def parse_turn(events_path, stderr_path, last_path):
    """Normalize one turn's output. Never trusts the exit code."""
    turn = {"thread_id": None, "completed": False, "final_text": None, "error_class": "none",
            "error": None, "usage": None, "usage_reported": False}
    messages, last_agent = [], None
    try:
        with open(events_path, "rb") as f:
            for raw in f:
                try:
                    ev = json.loads(raw)
                except ValueError:
                    continue
                if not isinstance(ev, dict):
                    continue
                t = ev.get("type")
                if t == "thread.started" and isinstance(ev.get("thread_id"), str):
                    turn["thread_id"] = ev["thread_id"]
                elif t == "turn.completed":
                    turn["completed"] = True
                    u = ev.get("usage") if isinstance(ev.get("usage"), dict) else {}
                    turn["usage"] = {k: _int(u.get(k)) for k in
                                     ("input_tokens", "cached_input_tokens", "output_tokens",
                                      "reasoning_output_tokens")}
                    # `exec review` reports all zeros.
                    turn["usage_reported"] = any(turn["usage"].values())
                elif t == "turn.failed":
                    err = ev.get("error")
                    messages.append(str(err.get("message") if isinstance(err, dict) else err))
                elif t == "error":
                    messages.append(str(ev.get("message")))
                elif t == "item.completed":
                    item = ev.get("item")
                    if isinstance(item, dict) and item.get("type") == "agent_message" \
                            and isinstance(item.get("text"), str):
                        last_agent = item["text"]
    except OSError:
        pass
    try:
        text = Path(last_path).read_text(errors="replace")
        turn["final_text"] = text if text.strip() else last_agent
    except OSError:
        turn["final_text"] = last_agent
    if turn["completed"]:
        return turn
    tail = ""
    try:
        with open(stderr_path, "rb") as f:
            f.seek(max(0, os.path.getsize(stderr_path) - 4096))
            tail = f.read().decode("utf-8", "replace")
    except OSError:
        pass
    text = "\n".join(messages + [tail])
    for cls, rx in (("config", CONFIG_RE), ("auth", AUTH_RE), ("limit", LIMIT_RE),
                    ("transient", TRANSIENT_RE)):
        if rx.search(text):
            turn["error_class"] = cls
            break
    else:
        turn["error_class"] = "other"
    lines = tail.strip().splitlines()
    detail = messages[-1] if messages else (lines[-1] if lines else "")
    turn["error"] = (detail or "turn ended without turn.completed")[:500]
    return turn


def _int(v):
    return v if isinstance(v, int) and v >= 0 else 0


def summarize_event(raw):
    """One short line per event for `delegate.sh log`."""
    try:
        ev = json.loads(raw)
    except ValueError:
        return None
    if not isinstance(ev, dict):
        return None
    t = str(ev.get("type"))
    item = ev.get("item") if isinstance(ev.get("item"), dict) else {}
    detail = ""
    if item:
        it = str(item.get("type"))
        body = item.get("command") or item.get("text") or item.get("path") or ""
        detail = "%s %s" % (it, " ".join(str(body).split()))
    elif t in ("turn.failed", "error"):
        err = ev.get("error")
        detail = str(err.get("message") if isinstance(err, dict) else ev.get("message"))
    elif t == "turn.completed":
        detail = json.dumps(ev.get("usage"), sort_keys=True)
    elif t == "thread.started":
        detail = str(ev.get("thread_id"))
    line = ("%s %s" % (t, detail)).strip()
    return line[:200]
