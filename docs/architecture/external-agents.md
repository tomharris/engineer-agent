# Delegation to external coding agents

Status: phase 1 implemented (`ask`, `review`, codex engine, `status`/`result`/`log`/`list`/
`sweep`/`setup`). Tasks, `reply`/`resume`/`cancel`, the slash command and other engines are
design only.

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
preflight(...)                     version, required flags, model-visible policy, auth
ask_argv / review_argv / forget_argv   launch commands, each through check_argv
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
turn, as for confined runs.

## Broker

```
scripts/delegate.sh          entry point: sources lib-paths.sh, execs python3 -I delegate.py
scripts/delegate.py          CLI, config, job store, slots, watchdog, sessions, ledger, sweep
scripts/delegate_codex.py    codex engine
schemas/delegate-result.json result contract
-- phase 2+ --
scripts/delegate-verify.sh   bash-side task verification and commit (never model-run)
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
                             session, target (phase 2: worktree, base, limits, acceptance)
  spec.md                    caller's request (untrusted when it came from a ticket)
  state.json                 {state, attempt, thread_id, threads, pid, pgid, proc_start,
                             reason, usage, updated, updated_epoch}; tmp + rename
  lock                       flock: one runner per job; free ⇒ no live runner
  attempts/<n>/              argv.json prompt.md events.jsonl stderr.log last.txt turn.json
  final.txt result.json      the last turn's final message and validated result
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
            ↑                 ├→ fixing → running      (attempt < max_attempts)
            │                 └→ failed               (terminal)
            ├── blocked      (agent asked; `reply` → running)
            ├── interrupted  (runner died; `resume` → running)
            ├── deferred     (usage limit; retry_after)
            └── cancelled | timeout | over_budget  (terminal)
```

Terminal states are absorbing. Only the runner holding `lock` writes `state.json`. Phase 1 jobs
(`ask`, `review`) end `succeeded`, `blocked`, `failed`, `deferred`, `timeout`, `over_budget`,
`cancelled` or, via `sweep`, `interrupted`.

### Running a task to completion

The runner (`delegate.sh task`, foreground or `--detach` via `nohup` + `setsid`) loops:

1. **Attempt 1**: prompt = fixed preamble (bash) + `spec.md` + the result contract. The preamble
   says to report questions through the result, not `request_user_input` (unavailable in `exec`).
2. **Verify** (`delegate-verify.sh`), never trusting `result.json`:
   - `turn.json` says completed and `result.json` parses against the schema;
   - worktree diff non-empty, no stray files (the patterns `confined-push.sh` refuses);
   - `exec.validate` and the request's acceptance commands, run by bash with `env -i` and a timeout.
3. **Pass**: bash stages changed paths explicitly and commits on `agent.branch_prefix/<id>` with a
   bash-written message. The branch stays local. Publishing is a separate gated step:
   `delegate.sh publish <id>` → `confined-push.sh`, or a queue item.
4. **Fail**: resume the thread with a bash-written failure digest (failing command, last 80 lines).
   Repeat to `task.max_attempts`, then `failed` with the worktree kept.
5. **`result.status == "blocked"`**: state `blocked`, questions stored, one ntfy push; `reply`
   resumes the thread with the answer.

```json
{"status": "done|blocked|failed", "summary": "…", "files_changed": ["…"],
 "checks_run": [{"command": "…", "passed": true}], "questions": ["…"]}
```

Every field is a claim. Bash uses `status` only to choose between verify and `blocked`.

### Robustness

- **Watchdog**: stall timeout on growth of `events.jsonl` + `stderr.log` (`timeouts.stall`,
  default 300s) plus a wall-clock cap per mode. On expiry: snapshot the descendant tree, TERM the
  process group and the tree, KILL survivors after 10s; state `timeout`. Liveness is the advancing
  file, not "pid is up". A long silent command inside a turn needs a stall timeout above its run
  time (phase 2 tasks).
- **Signals**: TERM/INT/HUP to the broker kill codex's group the same way and end the job
  `cancelled` (exit 7).
- **Crash recovery**: codex runs in its own session, so a SIGKILLed broker leaves it running.
  `delegate.sh sweep` takes each `queued`/`running` job's lock and reads its state under it; a
  free lock means its runner died, so it marks the job `interrupted` and kills the recorded group
  only if that pid still has the start time (`ps -o lstart=`) recorded at launch. A reused pid,
  or a state without `proc_start`, is never signalled.
  Phase 2 runs `sweep` from `jobs-tick.sh` and adds `resume`.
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
  (exit 3). `setup` probes both profiles in the broker's own directory. `codex login status`
  must report ChatGPT on every run. Any miss refuses with the reason; there is no fallback engine.
- **Concurrency**: `max_concurrent` flock slots per engine; a job waits `queued` up to
  `slot_wait`. One `ask` per session at a time.
- **Retention**: `sweep` deletes jobs not `queued`/`running` and sessions idle past
  `retention_days`, then `codex delete`s their threads unless a live session still uses one.
  Sessions are decided first, each under its lock: a locked (in-use) or fresh session's thread is
  never deleted, even when an expired job names it. Session lock files are kept, since unlinking
  one races its waiters.
  Phase 2: never a job whose kept worktree holds unpublished commits.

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
  Phase 2: `task.max_tokens` between turns; mid-turn the wall-clock cap is the bound.

## Trust

- Spec text may come from a ticket: it shapes code inside the sandbox, never the engine, sandbox,
  model, limits or verification commands, which come from config and `request.json`.
- Agent output is untrusted: bash never executes it; anything posted later goes through the gate
  and `_neutral`.
- Engine credentials stay in the engine's home; engineer.yaml names nothing secret.
- **The read-only sandbox limits writes and network, not reads.** Codex can read any file the
  user can, and what it reads goes to the model provider. Don't point `ask`/`review` at a cwd
  whose secrets matter more than the answer, and keep secrets out of world-readable paths.
- Not added to `lib-poll-allowlist.sh`; watch collection and drafting are unchanged.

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

Phase 2 adds `timeouts.task`, `task: { max_attempts, max_tokens }` and reuses
`projects.<slug>.exec.{worktree_setup, validate}`.

## CLI

Implemented:

```
delegate.sh ask [--project P | --cwd DIR] [--session NAME] <question… | ->
delegate.sh review [--project P | --cwd DIR] [--base B | --commit SHA | --uncommitted] [instructions… | -]
delegate.sh status|result [--full]|log [--raw] <id>
delegate.sh list [--active]    delegate.sh sweep    delegate.sh setup
```

`review` with no target uses the checkout's remote-tracking `origin/HEAD` ref as given
(`origin/main`, never the local `main`). codex rejects a target flag together with custom
instructions, so a review with instructions passes no target flag and names the target in the
stdin prompt (`review_prompt`). Resumed asks keep `--skip-git-repo-check`. Phase 2 adds
`task --project P --spec FILE [--base B] [--accept CMD]… [--detach]` and
`wait|reply|cancel|resume|publish <id>`.

Exit codes: 0 succeeded, 2 usage, 3 config/preflight/login, 4 blocked (questions on stdout),
5 failed (agent failure, malformed result, crash), 6 timeout/usage limit/token cap/no slot,
7 cancelled.

## Phases

1. Done: broker, codex engine, rendered `CODEX_HOME`, `ask` / `review`, sessions, watchdog,
   preflight, ledger and daily cap, `sweep`. `tests/delegate.test.sh` drives a PATH-shim `codex`
   through success, blocked, malformed and schema-violating results, crash, usage limit, auth,
   transient retries, stall, wall clock, cancel, slots, the token cap, session resume and
   replacement, review targets, preflight refusals, the argv guard and sweep.
2. `task`: worktree, verify/commit loop, `reply` / `resume` / `cancel`, `sweep` in the tick, ntfy.
3. `/engineer-agent delegate` command and `delegate` skill (spec template: goal, context files,
   constraints, acceptance commands, out of scope).
4. Optional: `claude-gateway` engine and a bake-off; `projects.<slug>.exec.engine` for queue
   tickets behind `execute-item`, the controller still owning completion; app-server adapter if
   steering is needed.

## Open questions (verify before phase 2)

- Exact `--json` shapes for plan usage-limit, auth and sandbox-denial errors (capture from real
  runs), and whether a usage-limit error carries a reset time for `retry_after`. Phase 1
  classifies by message text; a logged-out home prints `Error: Not logged in` on stderr.
- Headless auth under launchd on macOS: `auth.json` is file-based (`secret_auth_storage` off);
  confirm token refresh without a GUI session.
- macOS Seatbelt: confirm the Linux probe's gitdir, tmp and network behavior.
- `opencode` with ChatGPT plan auth, if it ever becomes the second engine.
