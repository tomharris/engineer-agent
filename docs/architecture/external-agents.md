# Delegation to external coding agents

Status: phases 1 and 2 implemented (`ask`, `review`, `task`, codex engine, `reply`/`resume`/
`wait`/`cancel`/`publish`/`discard`, `status`/`result`/`log`/`list`/`sweep`/`setup`, sweep in the
jobs tick). The slash command and other engines are design only.

Send work to another coding agent (first target: OpenAI models through the `codex` CLI):
one-off requests (a question, a second-opinion review) and spec-driven tasks run to a verified
finish. One broker owns every launch. The harness is a pluggable **engine**; the broker owns
state, sandbox policy, verification, git and limits, so engines are interchangeable and
comparable on the same specs.

## Goals

- **One-off** (`ask`, `review`): synchronous, read-only, answer in seconds to minutes.
- **Task** (`task`): a spec in, a verified local branch out, unattended, survives crashes.
- **Two-way**: the agent can stop with questions; a reply resumes the same thread.
- **Cheap for the caller**: the calling Claude session reads a short result, never the event stream.
- **Same invariants as confined `claude -p` runs**: sandbox shape decided in bash, exit code never
  trusted, pushes only through `confined-push.sh`, no external write outside the gate.

Non-goals for v1: mid-turn steering, cloud execution (`codex --cloud`), the agent posting
anywhere, use as a queue executor (phase 4).

## Engines

| | `codex` CLI | `opencode` | Claude Code via gateway | Own harness |
|---|---|---|---|---|
| Auth for ChatGPT models | ChatGPT plan or API key | API key (plan login unverified) | API key only, through an Anthropic→OpenAI proxy | API key |
| Containment | OS sandbox (Landlock / Seatbelt), verified below | Permission rules only | Existing `--allowedTools` confinement | Ours to build |
| Model fit | Harness the models are tuned on (`apply_patch`, shell tool) | Generic tools | Claude tool schemas, translated | Generic |
| Headless | `exec --json`, `exec resume`, `--output-schema` | `run --format json`, `--session`, `serve` HTTP | `-p` stream-json | — |
| Structured result | Native schema | Parse final text | Parse final text | Native |
| Reuse here | New launcher | New launcher | `lib-confined-run.sh` almost as is (`claude-local` is the precedent) | Everything new |
| Cost signal | Tokens only | Tokens + USD | `total_cost_usd` priced as Claude (wrong) | Tokens |

**Recommendation: build the engine seam, ship `codex` first.** It is the only engine with an OS
sandbox, plan auth and native structured output, and the one the models are tuned for.
`claude-gateway` is the cheapest second engine because confinement already exists; add it if a
bake-off (same specs, bash verification, tokens, wall time; recorded per engine in the ledger)
shows it competitive. `opencode` only if a provider codex lacks is needed. An own harness is
rejected: it rebuilds the sandbox, the part that must not be wrong.

Engine contract (`scripts/delegate_<engine>.py`; codex is the only one):

```
render(settings) / sync_home       the engine's own config home, from engineer.yaml
preflight(...) / probe(mode, cwd)  version, required flags, model-visible policy, auth
ask_argv / review_argv / task_argv / forget_argv   launch commands, each through check_argv
parse_turn(events, stderr, last)   {thread_id, completed, final_text, usage{input_tokens,
                                   cached_input_tokens, output_tokens, reasoning_output_tokens},
                                   error_class: none|transient|limit|auth|config|other, error}
summarize_event(line)              one line per event for `log`
```

The broker launches each turn in its own process group and owns timeouts and kill. A spec
derived from untrusted text (a ticket) requires `os` containment, or the confined allowlist
shape, before an unattended task may run.

## Codex engine

### Transport

`codex exec --json` per turn, `codex exec resume <thread_id>` for every later turn. Not the
app-server: it is marked experimental, its protocol at 0.179 is large and moving, and a
long-lived daemon is one more process to supervise. Its gains (`turn/steer`, `turn/interrupt`,
native `request_user_input`) are behind the adapter seam if steering is later needed. Startup is a
few seconds per turn; prompt cache survives `resume`. Observed events:

```
{"type":"thread.started","thread_id":"<uuid>"}
{"type":"turn.started"}
{"type":"item.completed","item":{"type":"agent_message","text":"…","phase":"final_answer"}}
{"type":"turn.completed","usage":{"input_tokens":…,"cached_input_tokens":…,"output_tokens":…,"reasoning_output_tokens":…}}
```

### Dedicated `CODEX_HOME`

engineer-agent owns `CODEX_HOME=$EA_AGENT_DIR/delegate/codex-home` (outside `/tmp`: codex
refuses to install its helper binaries under the system temp dir). Every launch re-renders its
`config.toml` and one profile per mode (`ea-ask`, `ea-review`, `ea-task`) from engineer.yaml,
writing only what changed. This replaces `--ignore-user-config` plus `-c` overrides, which the
CLI marks deprecated.

- **Profiles are a top-level flag**: `codex -p ea-ask exec …`. `exec resume` and `exec review`
  have no `-p` of their own, but the top-level one applies to them.
- **A missing profile silently falls back to the base config** (verified), so the base is the
  most restrictive: read-only, approval `never`.
- **`--strict-config` on every launch**: an unknown key in a rendered file fails the launch with
  `unknown configuration field` instead of being ignored. `codex debug` does not take it.

Checked with `codex debug prompt-input` (renders the model-visible prompt, no model call): the
isolated home drops the user's `~/.codex/AGENTS.md`, user MCP servers (devrag) and the user skill
catalog (about 10k characters of prompt per fresh thread), and the model sees "Approval policy is
currently never". Sessions, history and SQLite state are also isolated, so retention can delete
freely and nothing contends with interactive codex.

```toml
# $CODEX_HOME/config.toml (rendered; never hand-edited)
model = "<agent.delegate.codex.model>"
approval_policy = "never"          # exec otherwise rejects approval requests silently
sandbox_mode = "read-only"
[history]
persistence = "none"
[features]
memories = false                   # NO_MEMORY_RULE, enforced by config
[sandbox_workspace_write]
network_access = false
exclude_slash_tmp = true           # /tmp is writable otherwise (verified)
exclude_tmpdir_env_var = true

# ea-task.config.toml
sandbox_mode = "workspace-write"
model_reasoning_effort = "high"
```

Auth is a one-time `CODEX_HOME=… codex login` from setup; never a symlink to the user's
`auth.json`, since two homes would refresh one file under two different locks.

**Auth is the ChatGPT plan** (user decision, 2026-12-19). Consequences:

- Usage limits are shared with the user's interactive codex. A `limit` error parks the job
  `deferred` with `retry_after`, pushes once, and never retries in a loop; `max_concurrent`
  defaults to 1 for codex.
- Usage is tokens only. Limits are token and wall-clock caps; `workflow_spend.py` (USD) does not
  apply.
- No API key exists anywhere in the design. `env -i` keeps `OPENAI_API_KEY` out of the launch
  env, and preflight requires `codex login status` to report ChatGPT, so codex cannot silently
  switch to API billing.
- Engines that need an API key (`claude-gateway`, `opencode` today) would bill separately from the
  plan, which weighs against adding them.

Per launch: an allowlisted environment (`ENV_PASS`: `HOME`, `USER`, `PATH`, locale, `TMPDIR`, CA
bundle and proxy variables) plus `CODEX_HOME`, so `GH_TOKEN`, Slack, Jira and API-key variables
never reach codex; prompt on stdin from a file; `--no-subagents` on fresh `ask` threads (the
default prompt carries `spawn_agent` tools; resume keeps the thread's choice); `-o` for the final
message; `--output-schema` for `ask`. `check_argv` refuses `--dangerously-*`, `--trust`,
`--cloud`, `--remote`, `--full-auto`, `--yolo`, `-c`/`--config`, `--enable`/`--disable`,
`-s`/`--sandbox`, `--add-dir`, `--approve-for-me` and anything containing `danger`; tests assert
no launch carried one.

| Mode | Profile / sandbox | cwd | Network | Thread |
|---|---|---|---|---|
| `ask` | `ea-ask` / `read-only` | given dir (default: project checkout) | off | persisted (enables `reply`) |
| `review` | `ea-review` / `read-only` (`codex exec review --base`) | project checkout | off | `--ephemeral` |
| `task` | `ea-task` / `workspace-write` | fresh worktree (`create_run_worktree`) | off | persisted |

Verified with `codex sandbox` on Linux, in a linked worktree under `workspace-write`: file edits
succeed, `git add`/`commit` fail (the gitdir under `.git/worktrees/` is read-only), network is
blocked, and writes outside cwd fail once the `exclude_*` keys are set. So **the agent edits
files; bash owns git**. Do not add the gitdir to `writable_roots`: it shares objects and refs with
the user's checkout. Dependencies come from `exec.worktree_setup`, run in bash before the first
turn, as for confined runs. `codex debug prompt-input` for `ea-task` in a worktree reads
"`sandbox_mode` is `workspace-write`", "Network access is restricted." and "The writable root is
`<worktree>`." (0.179.0); the task probe requires all three, with the worktree as the only root.

`codex sandbox --permission-profile :workspace --cd <wt> -- <cmd>` (the built-in profile; it
needs `--cd`) runs a command with the worktree and `/tmp` writable, everything else read-only
(the worktree's `.git` file and the gitdir included) and no network (verified on Linux). Task
verification runs its checks in it.

## Broker

```
scripts/delegate.sh          entry point: sources lib-paths.sh, execs python3 -I delegate.py
scripts/delegate.py          CLI, config, job store, slots, watchdog, sessions, ledger, sweep
scripts/delegate_codex.py    codex engine
scripts/delegate-task.sh     bash side of a task: worktree, verification, commit, cleanup (never
                             model-run)
scripts/lib-stray.sh         stray-file and build-artifact patterns, shared with confined-push.sh
schemas/delegate-result.json result contract
-- phase 3 --
commands/delegate.md         /engineer-agent delegate … (thin wrapper)
skills/delegate/SKILL.md     when to delegate, spec template, how to check the result
```

**Why Python for the broker.** It parses JSONL events and checks a JSON schema (jq is only a
soft dependency here), detects stalls by output growth (`with_timeout` is wall-clock only), and
needs locks that free themselves when a holder dies: `fcntl.flock` works on macOS and Linux, while
macOS has no `flock(1)`, and `mkdir`/`ln` locks need stale-holder recovery. Cancelling means
killing codex's process group and then recording the state. This follows `workflow_*.py` and
`evidence.py`: standard library only, Python 3.9+. Config still comes through `lib-yaml.sh`
(`yaml_dump`), not PyYAML. Every codex flag and config key is fixed in code before launch, the
same as for confined runs.

### Job store

Filesystem, one directory per job, under `$EA_AGENT_DIR/delegate/` (never `~/.claude/`):

```
delegate/codex-home/         rendered config.toml + ea-*.config.toml, codex auth and sessions
delegate/jobs/<id>/          id = dg-<utc>-<8 hex>, validated
  request.json               broker-written, immutable: engine, mode, project, cwd, model, effort,
                             session, target; tasks: project_path, base, checks, detached
  spec.md                    caller's request (untrusted when it came from a ticket)
  state.json                 {state, attempt, thread_id, threads, pid, pgid, proc_start,
                             runner_pid, runner_start, reason, usage, updated, updated_epoch};
                             tasks add branch, worktree, admin, base, base_sha, fixes, commit,
                             published, notified; tmp + rename
  lock                       flock: one runner per job; free ⇒ no live runner
  attempts/<n>/              argv.json prompt.md events.jsonl stderr.log last.txt turn.json
                             verify/ (changed.z, check-<i>.log, digest.txt) for tasks
  final.txt result.json      the last turn's final message and validated result
  prompt.md commit-msg.txt   a task's first prompt and bash-written commit message
  next-prompt.md runner.log  a detached runner's prompt and log
  output.txt                 a task run's stdout, which `wait` prints
  task.log                   delegate-task.sh: fetch, worktree_setup, checks
delegate/worktrees/<id>/     a task's worktree (outside worktrees/, so worktree-sweep.sh never
                             touches it; sweep and discard own it)
delegate/sessions/<key>.json warm `ask --session` thread: engine, name, cwd, thread_id, turns
delegate/sessions/<key>.lock flock: one ask per session at a time
delegate/slots/codex/<n>.lock  flock concurrency slots, n < max_concurrent
delegate/engines/codex/preflight.json  cached flag checks per (binary, version, rendering)
delegate/ledger.tsv          append-only: ts, id, engine, model, mode, project, input, cached,
                             output, reasoning, seconds, outcome, estimated
```

Files, not `workflow_store.py`: jobs are independent and single-writer (the job lock), and
readable with `cat`. SQLite earns its keep for cross-job leases and spend, which v1 does not need.

States:

```
queued → running → verifying ─┬→ succeeded            (terminal)
            ↑                 ├→ running (fix turn)    (failed verifications < max_attempts)
            │                 └→ failed               (terminal)
            ├── blocked      (agent asked; `reply` → queued → running)
            ├── interrupted  (runner died; `resume` → queued → running)
            ├── deferred | timeout | over_budget  (`resume` → queued → running)
            └── cancelled    (terminal)
```

`succeeded`, `failed` and `cancelled` are absorbing. Only the process holding `lock` writes
`state.json`. `ask` and `review` jobs are never resumed; a blocked `ask` is answered with a
follow-up `ask --session`.

### Running a task to completion

`delegate.sh task --project P --spec FILE [--base B] [--accept CMD]… [--detach]`:

1. **Before the job**: flag and login preflight, then the `ea-task` probe in the project checkout,
   so a bad policy is refused before anything is created.
2. **Prepare** (`delegate-task.sh prepare`, bash): `create_run_worktree` at
   `delegate/worktrees/<id>` from `origin/<base>` (a base the remote lacks fails; a failed fetch
   proceeds from the local ref and records `stale`), `checkout -b <agent.branch_prefix>/<id>`
   with hooks off, then `exec.worktree_setup`. The registered gitdir (`worktree_admin`) is
   recorded as `admin`. A failure removes the worktree and branch (exit 3).
3. **Turn**: prompt = fixed preamble (bash) + checks + `spec.md`. The preamble says to edit files
   only (git fails in the sandbox) and to report questions through the result, not
   `request_user_input` (unavailable in `exec`). Every turn probes `ea-task` in the worktree first.
   The codex slot is held only while codex runs.
4. **Result**: malformed → fix turn with the parse error; `blocked` → state `blocked`, questions
   on stdout (exit 4); `failed` → `failed`, worktree kept; `done` → verify. Every field is a claim:
   bash uses `status` only to choose among these.
5. **Verify** (`delegate-task.sh verify`, bash), never trusting `result.json`:
   - changed paths from `git status -z` through the registered gitdir; untracked build artifacts
     (`__pycache__/`, `*.pyc`, tool caches: `artifact_path`) are left out;
   - none → "no changes"; new root dotfile scripts or merge/editor leftovers (`stray_kind`, the
     patterns `confined-push.sh` refuses), or any change under a `.codex/` directory, → listed for
     the agent to delete. The verification sandbox and later turns would otherwise run under the
     agent's own codex config layer;
   - the changed paths are **staged before any check runs**, so a check (agent-written code)
     cannot change what is committed;
   - `exec.validate` (snapshotted into `request.json`) then each `--accept` command, `env -i`, a
     fresh `TMPDIR`, `timeouts.verify` each, inside `codex sandbox :workspace` unless
     `task.verify_sandbox: false`. Before the first check a probe confirms the sandbox runs and
     that a write outside the worktree fails; otherwise the job fails (exit 3) naming the opt-out.
6. **Pass**: `git commit --no-verify` of the index with the bash-written message (the spec's first
   line), hooks and fsmonitor off; state `succeeded` with `commit`. The branch stays local.
7. **Fail**: the index is reset, and the thread is resumed with a bash-written digest (the failing
   command and the last 80 lines of its output). After `task.max_attempts` failed verifications:
   `failed`, digest on stdout, worktree kept.
8. **Publish** (`delegate.sh publish <id>`, run by the user): the branch must still point at the
   verified `commit`; then `confined-push.sh <branch>` from the project checkout with
   `EA_PUSH_BASE=<base>`. `discard <id>` removes the worktree and branch instead.

`--detach` does steps 1–2 in the foreground, then hands the job lock to a runner started in its
own session (`_run`, `pass_fds`), so the job is never unlocked in between and `sweep` cannot
mistake it for a dead one. `wait [--timeout S] <id>` polls and exits with the job's code. A
detached job pushes once per state (`notified`): blocked, finished, or interrupted by `sweep`. The
push names the job only; no model text leaves.

```json
{"status": "done|blocked|failed", "summary": "…", "files_changed": ["…"],
 "checks_run": [{"command": "…", "passed": true}], "questions": ["…"]}
```

### Robustness

- **Watchdog**: stall timeout on growth of `events.jsonl` + `stderr.log` (`timeouts.stall`,
  default 300s; `timeouts.task_stall`, default 900s, for task turns, whose test runs are silent)
  plus a wall-clock cap per turn and mode. On expiry: snapshot the descendant tree, TERM the
  process group and the tree, KILL survivors after 10s; state `timeout`. Liveness is the advancing
  file, not "pid is up". Verification runs in its own group under the same cancel check.
- **Signals**: TERM/INT/HUP to the broker kill codex's group (or the verification group) the same
  way and end the job `cancelled` (exit 7). `cancel <id>` sends TERM to a live runner whose pid
  still has its recorded start time and waits for its lock; a job with no runner is marked
  `cancelled` directly.
- **Crash recovery**: codex runs in its own session, so a SIGKILLed broker leaves it running.
  `delegate.sh sweep` takes each `queued`/`running` job's lock and reads its state under it; a
  free lock means its runner died, so it marks the job `interrupted` and kills the recorded group
  only if that pid still has the start time (`ps -o lstart=`) recorded at launch. A reused pid,
  or a state without `proc_start`, is never signalled. A runner killed mid-turn never recorded the
  thread that turn started, so sweep reads it from that attempt's `events.jsonl`; `resume` then
  continues the thread. `jobs-tick.sh` runs `sweep` every `EA_DELEGATE_SWEEP_EVERY` (15m) once
  `delegate/jobs/` exists, and `wait` reaps the same way.
- **Failure classes** from `turn.json.error_class`, checked only when no `turn.completed` arrived
  (the exit code is ignored): `transient` retries the turn with backoff 5/20/60s; `limit` →
  `deferred`, no retry; `auth` and `config` fail fast (exit 3) naming the fix; `other` fails,
  except that an unresumable session thread is replaced by a fresh one once.
- **Preflight**: every flag the launcher uses appears in the matching `--help` (cached per
  binary, version and rendering). On every launch, `codex debug prompt-input` for the launch
  profile, run in the launch cwd, must show a read-only sandbox and "Approval policy is currently
  never". Codex layers a trusted project's `.codex/config.toml` over `CODEX_HOME`, and verified on
  0.179.0 that layer can set `danger-full-access`, or drop codex's permissions block
  (`include_permissions_instructions = false`) and supply its own text via
  `developer_instructions`. An untrusted layer is ignored entirely. Trust lives only in the
  rendered `config.toml`, so the primary guard is direct: the rendered files must be
  byte-identical to the rendering after preflight and again before each spawn (codex has no
  structured dump of the effective policy; `codex doctor` takes no `-p`). The probe (about 0.6s)
  is the second check. The policy is read only from codex's own `<permissions instructions>` part
  of a developer message, and that block and its two policy sentences must each occur exactly once
  in the whole prompt, so `AGENTS.md` or developer text can neither quote nor add one. System
  config (`/etc/codex`) is the administrator's and out of scope. The probe also digests
  `.codex/config.toml` and `.codex/rules/` in the cwd and every ancestor, before and after; the
  launcher recomputes it before each spawn (after the slot wait), and any change fails the job
  (exit 3). `setup` probes both read-only profiles in the broker's own directory. `ea-task` is
  probed in the project checkout before the job and in the worktree before every turn (a task
  outlives any one probe), and must show workspace-write, network restricted and the worktree as
  the only writable root. `codex login status` must report ChatGPT on every run. Any miss refuses with the reason; there is no fallback engine.
- **Concurrency**: `max_concurrent` flock slots per engine, held only while codex runs (a task
  releases its slot during verification); a job waits `queued` up to `slot_wait`. One `ask` per
  session at a time.
- **Retention**: `sweep` deletes jobs not `queued`, `running` or `verifying`, and sessions idle past
  `retention_days`, then `codex delete --force`s their threads (without `--force` it refuses when
  there is no terminal to confirm on) unless a live session still uses one.
  Sessions are decided first, each under its lock: a locked (in-use) or fresh session's thread is
  never deleted, even when an expired job names it. Session lock files are kept, since unlinking
  one races its waiters. A task job is removed only when `delegate-task.sh cleanup` can remove its
  worktree and branch: no uncommitted work other than build artifacts, and no commit on no
  remote ref. Otherwise sweep keeps it and reports "kept N task(s) holding work"; `publish` or
  `discard` releases it.

### Efficiency

- **Caller context**: `delegate.sh` prints only the answer (`summary` and questions) on stdout
  and one `job: <id>` line on stderr. `result --full` and `log` are opt-in. Phase 3's skill tells
  Claude to run tasks detached and `wait`.
- **Small prompt**: the isolated `CODEX_HOME` removes about 10k characters per fresh thread.
- **Warm sessions**: `ask --session <name>` resumes one thread per name and cwd so a series of
  questions pays the prefix once; rotate after `session.max_turns` (default 20) or 24h.
- **Effort per mode**: `ask: low`, `review: medium`, `task: high` defaults, in the profiles.
- **Fix turns resume** rather than restart: the thread already holds the code it wrote.
- **Limits**: `daily_tokens` caps input + output + estimated tokens per UTC day across jobs,
  summed from the ledger before the slot wait and again after a slot is acquired (`over_budget`,
  exit 6), so neither jobs queued behind a spender nor delegation as a whole can use up the plan
  the user also works from. Usage that codex does not report is charged, not ignored: a turn that
  started a thread but reported no non-zero usage (`codex exec review` always reports zeros, as do
  turns that die before `turn.completed`) adds `unreported_tokens` (250000) to the ledger's
  `estimated` column. A turn that never started a thread (login, config) is charged nothing.
  `task.max_tokens` caps a task's input + output + estimated tokens across its turns, checked
  between turns (`over_budget`, exit 6); mid-turn the wall-clock cap is the bound.

## Trust

- Spec text may come from a ticket: it shapes code inside the sandbox, never the engine, sandbox,
  model, limits or verification commands, which come from config and `request.json`.
- Agent output is untrusted: bash never executes it; anything posted later goes through the gate
  and `_neutral`.
- Engine credentials stay in the engine's home; engineer.yaml names nothing secret.
- **The read-only sandbox limits writes and network, not reads.** Codex can read any file the
  user can, and what it reads goes to the model provider. Don't point `ask`/`review` at a cwd
  whose secrets matter more than the answer, and keep secrets out of world-readable paths.
- **Verification runs agent-written code** (tests, build scripts) under the user's account,
  inside `codex sandbox` by default: no network, writes only in the worktree and `/tmp`, reads
  unrestricted. With `verify_sandbox: false` it runs with `env -i` and a timeout only, like
  `contract_checks`; set that only for projects whose checks need Docker or the network.
- **Nothing a task writes steers bash's git**: every call names the registered gitdir
  (`--git-dir=<admin> --work-tree=<wt>`, never the worktree's own `.git`), with
  `core.hooksPath=/dev/null`, `core.fsmonitor=false`, `--literal-pathspecs` and `--no-verify`.
- **Nor a human's git in a kept worktree**: after every run of turns, before verify and when a
  dead runner is reaped, `delegate.py` seals the worktree. It rewrites `<wt>/.git` to
  `gitdir: <admin>` and deletes what could make git read agent-written config (`core.fsmonitor`
  runs code):
  - every other `.git` (file, dir or symlink, submodules included);
  - every directory holding a `HEAD` entry of any type. git's repository test needs one, and
    `objects/`, `refs/` and `commondir` may be symlinks;
  - untracked symlinks that lead out of the worktree, by their text or once resolved (`esc/..`
    with `esc` a link out).

  The walk opens each directory component by component relative to directory fds, never
  following a symlink, so a lingering agent process cannot redirect a delete. It also overrides
  read-only modes the agent set. A tracked `HEAD`-holding fixture is kept only if git reports no
  change and its full listing has no untracked or ignored extras. Any other outcome fails
  closed: a changed fixture, an unreadable directory or any error. Verification does not run,
  and `status` warns not to use the worktree.
  `git config --global safe.bareRepository explicit` also stops git discovering bare repositories.
- Review a task's branch before `publish`: codex can read anything the user can, so it could
  write such content into the change.
- Not added to `lib-poll-allowlist.sh`; watch collection and drafting are unchanged.
- One confined caller: an implement-next job with `adversary: codex` runs `review` through
  `scripts/codex-adversary.sh`, which pins the worktree, base and charge from bash
  (`docs/architecture/scheduled-jobs.md`).

## Config

Implemented keys (defaults in parentheses; `config/engineer.example.yaml` has the block):

```yaml
agent:
  delegate:
    slot_wait: 900                     # seconds a job waits for a slot
    retention_days: 14
    timeouts: { ask: 600, review: 1200, stall: 300 }
    session: { max_turns: 20, max_age_hours: 24 }
    engines:
      codex:
        enabled: false                 # required true
        bin: codex
        model: gpt-6.3-astra           # required; ^[A-Za-z0-9][A-Za-z0-9._:-]{0,63}$
        effort: { ask: low, review: medium, task: high }   # minimal|low|medium|high|xhigh
        max_concurrent: 1
        daily_tokens: 0                # 0 = no cap
        unreported_tokens: 250000      # charged per model turn that reports no usage
```

Tasks add:

```yaml
agent:
  branch_prefix: engineer-agent        # tasks commit on <branch_prefix>/<job-id>
  delegate:
    timeouts: { task: 5400, task_stall: 900, verify: 1800 }   # per turn; per turn; per check
    task: { max_attempts: 3, max_tokens: 0, verify_sandbox: true }
projects:
  <slug>:
    exec: { worktree_setup: "…", validate: "…" }   # setup before the first turn; first check
```

## CLI

Implemented:

```
delegate.sh ask [--project P | --cwd DIR] [--session NAME] <question… | ->
delegate.sh review [--project P | --cwd DIR] [--base B | --commit SHA | --uncommitted] [instructions… | -]
delegate.sh task --project P --spec FILE|- [--base B] [--accept CMD]… [--detach]
delegate.sh reply [--detach] <id> <answer… | ->    delegate.sh resume [--detach] <id>
delegate.sh wait [--timeout S] <id>    delegate.sh cancel|publish|discard <id>
delegate.sh status|result [--full]|log [--raw] <id>
delegate.sh list [--active]    delegate.sh sweep    delegate.sh setup
```

`review` with no target uses the checkout's remote-tracking `origin/HEAD` ref as given
(`origin/main`, never the local `main`). codex rejects a target flag together with custom
instructions, so a review with instructions passes no target flag and names the target in the
stdin prompt (`review_prompt`). Resumed asks keep `--skip-git-repo-check`. `--accept` commands come from the
caller, never from the spec; each is one line, at most 20. A spec is at most 256 KiB.

Exit codes: 0 succeeded, 2 usage, 3 config/preflight/login, 4 blocked (questions on stdout),
5 failed (agent failure, malformed result, crash), 6 timeout/usage limit/token cap/no slot,
7 cancelled.

## Phases

1. Done: broker, codex engine, rendered `CODEX_HOME`, `ask` / `review`, sessions, watchdog,
   preflight, ledger and daily cap, `sweep`. `tests/delegate.test.sh` drives a PATH-shim `codex`
   through success, blocked, malformed and schema-violating results, crash, usage limit, auth,
   transient retries, stall, wall clock, cancel, slots, the token cap, session resume and
   replacement, review targets, preflight refusals, the argv guard and sweep.
2. Done: `task` (worktree, sandboxed verify/commit loop, fix turns), `reply` / `resume` /
   `wait` / `cancel` / `publish` / `discard`, detached runners, `sweep` in the tick, ntfy pushes.
   `tests/delegate.test.sh` adds tasks through fix turns, exhausted attempts, stray files,
   blocked and reply, detach and wait, cancel, a killed runner and resume, the token cap, the
   verification sandbox, a rewritten `.git` and planted hooks, policy refusals, publish,
   discard and retention.
3. `/engineer-agent delegate` command and `delegate` skill (spec template: goal, context files,
   constraints, acceptance commands, out of scope).
4. Optional: `claude-gateway` engine and a bake-off; `projects.<slug>.exec.engine` for queue
   tickets behind `execute-item`, the controller still owning completion; app-server adapter if
   steering is needed.

## Open questions

- Exact `--json` shapes for plan usage-limit, auth and sandbox-denial errors (capture from real
  runs), and whether a usage-limit error carries a reset time for `retry_after`. Phase 1
  classifies by message text; a logged-out home prints `Error: Not logged in` on stderr.
- Headless auth under launchd on macOS: `auth.json` is file-based (`secret_auth_storage` off);
  confirm token refresh without a GUI session.
- macOS Seatbelt: confirm the Linux probe's gitdir, tmp and network behavior, for `exec` and for
  `codex sandbox :workspace` (verification).
- `opencode` with ChatGPT plan auth, if it ever becomes the second engine.
