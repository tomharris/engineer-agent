# CLAUDE.md

## Project

engineer-agent — a Claude Code plugin that automates senior-engineer tasks behind an approval gate.
It drafts PR reviews, Slack answers, ticket implementations, and doc reviews. A human
approves via `/engineer-agent review-queue` or remotely via ntfy before anything is posted.
`/engineer-agent uat-plan` is outside the queue (read-only, writes `uat-plans/`), and so is the
interactive `/engineer-agent vet-feedback` (fixes and replies to review comments on your own PR).

This repo IS the plugin. Dev: `claude --plugin-dir /path/to/engineer-agent`.

```
.claude-plugin/plugin.json  manifest
commands/                   slash commands
skills/                     skills by task type
agents/                     adversarial-reviewer, uat-auditor (Read/Grep/Glob only)
references/                 shared specs for skills and commands (routing-ladder.md, ticket-kind.md,
                            queue-reconciliation.md, drafting.md, epistemics.md, writing-style.md,
                            adversarial-review.md, test-plan-inputs.md, planning-documents.md,
                            job-reporting.md);
                            scripts/lib-routing.sh and lib-ticket-kind.sh implement their
                            deterministic tiers
hooks/hooks.json            turn-completion push hooks
scripts/                    jobs (tick, watch, drafting), collectors, ntfy notify/listener, setup, credentials,
                            codex delegation (delegate.sh → delegate.py + delegate_codex.py,
                            delegate-task.sh for task git and verification)
schemas/                    delegate-result.json (codex output schema)
tests/                      shell suites; bash tests/run-all.sh
config/engineer.example.yaml
docs/architecture/          detailed design rationale (read before changing that area)
```

## Architecture docs — read the relevant one before editing

| Area | Doc |
|---|---|
| Structure, runtime data layout | `docs/architecture/overview.md` |
| `engineer.yaml` schema, Slack backends, TypeSafe opt-ins | `docs/architecture/config.md` |
| Routing ladder, ticket kind, TypeSafe judges | `docs/architecture/routing-and-kind.md` |
| Queue file format, frontmatter fields, dedup/heal | `docs/architecture/queue.md` |
| ntfy, listener acks, turn-completion hook | `docs/architecture/notifications.md` |
| Writing headless `claude -p` runs, launchd/TCC/auth, budgets, watchdogs | `docs/architecture/headless-runs.md` |
| Confined ticket implementation/investigation, read-only poll invariant | `docs/architecture/confined-runs.md` |
| gh / Slack shim / Jira / Slite / ntfy integration details | `docs/architecture/integrations.md` |
| Scripted collectors (Phase A/B), Slack relevance, bash/awk gotchas | `docs/architecture/deterministic-polling.md` |
| GitHub observations, SQLite leases, upgrades and rollback | `docs/architecture/workflow-store.md` |
| GitHub spend reservations and UTC limits | `docs/architecture/workflow-spend.md` |
| Offline profile expansion and validation | `docs/architecture/job-profiles.md` |
| Head-specific acceptance policies | `docs/architecture/acceptance.md` |
| Pilot metrics and rollout | `docs/architecture/workflow-pilot.md` |
| Multi-repository simulation (design only) | `docs/architecture/coordinated.md` |
| Delegation to codex (`delegate.sh`): engines, rendered `CODEX_HOME`, watchdog, tasks | `docs/architecture/external-agents.md` |
| Scheduled jobs, `implement-next`, readiness, claims, trust checks | `docs/architecture/scheduled-jobs.md` |

## Core invariants

- **Watch collection and drafting are read-only on remote systems.** Collectors (`job-watch.sh`, `job-github-pr-watch.sh`) call read verbs only and
  the drafting run (`jobs-draft.sh`, `lib-poll-allowlist.sh`) allowlists read verbs only; posting
  verbs live behind the gate. New source ⇒ add its read verbs (and read-only preflights) only.
- **`execute-item` is the single definition of approval** for both `review-queue` and remote
  `execute`. Exceptions: `qa-test-plan` is interactive-only; remote `ticket-investigation` runs the
  listener's confined read-only investigation. Tickets use `execute-item` for implementation,
  with GitHub autopilot completion handled by the controller. `vet-feedback` is
  outside the queue: it pushes and replies only in-session after the user confirms, so it never
  joins the queue, a job, the listener or `lib-poll-allowlist.sh`.
- **Sandbox shape is decided in bash before `claude` starts** (worktree, allowlist, budget, env).
  Never `Bash(*)`, `Bash(git *)`, `Bash(gh *)`, or `bypassPermissions` in confined runs. Pushes go
  only through `scripts/confined-push.sh`, which also refuses stray local files the branch adds and
  never forces. The one forced push is bash's own, in `job-github-pr-rebase.sh`: leased to the head
  it started from, after bash's checks, and never reachable by the model;
  commits stage by explicit path (`STAGING_RULE`), never `git add -A`/`.`/`commit -a`.
- **At most one queue item per `(type, source_id)`**; `{ticket, ticket-investigation}` is one
  family. Terminal state (`completed/`, `rejected/`) is absorbing for pollers. See
  `references/queue-reconciliation.md`.
- **Only `drafts/` is reachable by the approval gate.** Anything that finishes a draft must land it
  in `drafts/` (or it is invisible).
- **Routing/kind outputs are config-derived**; untrusted text is only ever the left side of a
  comparison. Judgment tiers (TypeSafe or model) can only narrow a config-derived candidate set.
- **TypeSafe egress is per-feature, deny-by-default** (a `slack` / `watch` job,
  `typesafe.ticket_kind.enabled`, `typesafe.routing.enabled`). A failed judgment abstains/falls back
  to the model; it never becomes a silent "no".
- **Credentials never in `engineer.yaml`**: config names where the secret is; `lib-secret.sh`
  resolves (env → file → Keychain). Pass to curl via `--config -` (stdin), never argv.
- **Unattended `implement-next` needs `implement` + claim tier + trusted authorship**, checked from
  one fetch; the confined run gets no tracker access. The listener trusts
  `state/autopilot-items.tsv`, never frontmatter.
- **Readiness can only defer a pick.** `EA_WORKFLOW_READINESS=1` assesses trusted GitHub
  `implement-next` bodies before queueing. Keep capability probes before claims, including
  approved claims. For worker-reported blockers, verify the clean checkout, remote state and
  ownership before release. Treat the requested input in `state/blocked/` as untrusted.
- **Recheck GitHub picks before writing.** Scheduled and approved claims share `gh-claim.sh`.
  Refresh query membership, `gr_eval`, ticket kind and reopen identity. Compare the fresh
  content with the controller's `pick.sha256`. A stale pick (rc 5) must remain eligible for
  future selection. Keep API failures and lost assignment races distinct.
- **The controller owns GitHub autopilot completion.** For unattended and approved
  `implement-next` and `address-feedback`, use `scripts/lib-implementation-pr.sh` on normal exit
  and handled interrupts. A worker report alone cannot complete the item. Verify the clean
  worktree's changed HEAD against one open PR, including repo, branch, base and issue link
  (or the selected feedback PR number). Persist `verified-pr` and pass the verified SHA to
  the initial pipeline. On ambiguous results (rc 4), keep the claim, draft and worktree
  and block retries while `needs-reconciliation` exists.
- **`cr-qa` (`job-slack-cr-qa.sh`) keeps every external write in bash** behind `slack-react`,
  `slack-post`, `pr-comment`, `jira-comment`, `jira-transition` and `security-review`. QA scripts run only from
  bash, from a nonce-checked run spec; model runs get `--setting-sources user --strict-mcp-config`
  and a credential-free env, and see only trusted ticket text.
- **The AC guard only narrows review findings against trusted ticket text**: a finding is skipped
  only when a nonce-checked judge verdict quotes one whole requirement of trust-checked ticket text
  (`ac_guard_split`), and only if `medium`/`low`; the judge sees bash-trimmed findings
  (`ac_guard_input`). No text or a failed judgment keeps every finding.
- **Every review gets an adversarial pass** (`references/adversarial-review.md`: `review-pr`,
  `review-doc`, `implement-ticket` self-review; `crqa_adversary` for cr-qa). The agent's own `tools`
  list keeps it read-only: never add `Bash`. A correctness/security finding is never dropped on its
  word, and in cr-qa it can only add findings.
- **`after_pr` (`pr-pipeline.sh`) keeps every external write in bash**: PR from the bash-recorded
  branch, checks, logs, `gh pr ready`, the security adapter, Slite note, PR/Jira comments, Jira transition and
  Slack announce are bash, each behind its own tier (`pr-ready`, `security-review`, `qa-publish`,
  `jira-transition`, `slack-post`, `ticket-comment`). Ticket comments it posts open with
  `EA_OWN_COMMENT_PREFIX`, which the trusted-comment readers drop. Fix, browser and QA runs get no `gh`/tracker/network verb and
  pass only by side effect (branch moved; nonce-bearing verdict or plan). `contract_checks` are config
  commands bash runs (`env -i`, timeout) and fail into the CI fix loop. QA never re-fetches the
  ticket; its HTTP tests are data, not shell, run only against a 127.0.0.1-pinned server; auth is a
  config name whose headers bash gets from an adapter and passes as `-H @file`; model-written code
  runs only with opt-in `qa.unit` (`ea_qa/` in the QA worktree, bash-run, `env -i`), `qa.repl`
  (pipe `ea_repl/repl-<N>.txt` to the configured command) or `qa.script`
  (bash-run against the served branch, `env -i`, auth headers deleted first, published verbatim only
  after bash refuses any web address but the served URL); model text
  leaves only via `_neutral`. Published QA scripts must run without engineer-agent: bash refuses one
  naming its runtime (`ea_runtime_ref`) and redacts such paths from the rest (`ea_runtime_redact`).
- **Keep infrastructure failures separate from code fixes.** A checkout transport rerun
  requires `after_pr.rerun_checkout` and verified PR, head and run identity. Preserve the
  rerun intent. Browser smoke failures and missing fixture coverage have bounded retries.
  Only observed defects enter the browser fix loop.
- **Bind evidence to the checked head.** When `$EA_AGENT_DIR/acceptance/<slug>.json` is
  configured, `scripts/evidence.py` archives this pass's artifacts under `evidence/<sha>/`.
  Missing required evidence or a stale head blocks readiness. Preserve the final live
  head check, `mark_ready` setting and autonomy tiers.
- **Codex launches only through `scripts/delegate.py`** with its rendered `CODEX_HOME`
  (`delegate/codex-home`, ChatGPT plan login, base config read-only + approval `never`), an
  allowlisted env (`ENV_PASS`) and argv that passes `check_argv` (no `-c`, sandbox or bypass
  flags). Success comes from `turn.completed` plus a schema-checked result, never the exit code.
  `ask`/`review` are read-only and post nothing, so they stay out of the queue and
  `lib-poll-allowlist.sh`. A confined run reaches `review` only through `codex-adversary.sh`
  (job `adversary: codex`), which pins worktree, base and charge from bash. A `task` turn is
  probed each time for a workspace-write sandbox whose only writable root is its worktree, with
  network off. The agent only edits files.
  `delegate-task.sh` owns git, through the registered gitdir with hooks off. It refuses
  `.codex/` changes, stages before checks run, runs checks in `codex sandbox` and commits
  locally. `delegate.py` seals the worktree after every run (fd-relative, fail closed): `.git`
  reset, every other repository deleted. Only the user's
  `delegate.sh publish` pushes, through `confined-push.sh`.

## Conventions

- Read config from `~/.local/share/engineer-agent/engineer.yaml`; if missing, tell the user to run
  `/engineer-agent setup` and stop. Source `scripts/lib-paths.sh` for paths (`EA_AGENT_DIR`
  override); never hardcode.
- **Never put runtime data under `~/.claude/`** — the sensitive-path guard silently blocks
  Edit/Write headlessly.
- Reference plugin files via `${CLAUDE_PLUGIN_ROOT}`, never a bare relative path (scheduled jobs
  run from `$HOME`). `references/` is plain markdown, not a skill: the drafting allowlist has `Read`
  but not `Skill`, and of `Agent` only `engineer-agent:adversarial-reviewer`.
- Command `allowed-tools` list specific `Bash(...)` rules, never bare `Bash`, and scope
  file writes with `Edit(~/.local/share/engineer-agent/...)`, never bare `Write`/`Edit`: the list adds
  to a headless run's `--allowedTools`. A new script, CLI verb or output folder needs its own rule.
- Headless `claude -p` rules (details in `headless-runs.md`): pin `--permission-mode`; pass
  `--allowedTools` including read-only preflights (`gh auth status`, `gh --version`, Slack `auth`,
  `echo:*`); don't put `--allowedTools` last; use `Edit(//abs)` not `Write(path)`; `</dev/null`;
  export `USER`; forbid memory writes (`NO_MEMORY_RULE`); never trust the exit code — verify a side
  effect or a script-minted run-id receipt.
- Every unattended network read needs a timeout (`with_timeout`, curl `--max-time`, stream stall
  timeout). Judge liveness by an advancing timestamp, not "process is up".
- Hooks (`turn-notify-hook.sh`) always `exit 0`, never write stdout, keep jq optional, and strip
  URLs before pushing.
- Pushes from a linked worktree use `--no-verify`; from the human's checkout they don't.
- GitHub collectors are jq-free (`gh --jq`); Jira/Slite/Slack collectors require jq (exit 3 ⇒ the
  job run fails; no model fallback). Portable bash/BSD awk only — see the gotchas list in `deterministic-polling.md`.
- LaunchAgent env changes need `bootout` + `bootstrap`, not `kickstart`.
- ntfy pushes: push once per condition, never every poll; auto-heals send no push.

## GitHub workflows

`EA_WORKFLOW_HISTORY=1` enables passive GitHub history via `scripts/workflow_history.py`.
Never use observations to grant permissions, recover claims or trigger work. Keep agent and
network calls outside transactions. Stage changes require a live owner, generation and expected stage.
Keep tracker text out of events. Run `bash tests/workflow-store.test.sh` with Python 3.9+ and
SQLite support when changing this module.

`EA_WORKFLOW_CAPACITY=1` enables GitHub autopilot reservations independently of history.
Keep the scheduler and listener settings consistent. See [capacity reservations](docs/architecture/workflow-store.md#github-capacity-reservations)
for project limits, CI waits and rollout.

Reconciliation requires both `EA_WORKFLOW_RECONCILE=1` and `EA_WORKFLOW_CAPACITY=1`.
Recheck remote ownership and PR identity before resuming. Never replay uncertain
publication or ready writes. The pilot report reads observations only.

With `EA_WORKFLOW_BUDGET` set, route GitHub implementation, handoff and pipeline
model calls through `scripts/workflow_spend.py`. Reserve the per-call maximum in
`state/spend.db` before launch. Keep unknown usage charged and reconcile explicit
zero. Preserve the issue key across handoffs and charge the destination project.

## Tests

Run `bash tests/run-all.sh` locally. CI (`.github/workflows/ci.yml`) runs it on Ubuntu only, for
every pull request and push to `main`; run it on macOS yourself. Check for skipped prerequisites, including PyYAML for profile tests.
Only one `run-all.sh` runs per machine (a second waits). A subagent or parallel worktree runs only
the suites its change touches, in the foreground, and waits for them before it reports or opens a PR.
Keep suites isolated. Shell suites typically use `set -uo pipefail`,
`PASS`/`FAIL` counters, an `mktemp -d` sandbox, `export EA_AGENT_DIR=…`, PATH shims for external
binaries (`gh`, `claude`, `curl`, `security`). Follow that shape.

## Documentation Maintenance

When a command, skill, config option, queue format or integration changes, update `README.md`, the
relevant `docs/architecture/*.md`, and this file if an invariant or convention changed. Keep them in
sync with each other and with actual behavior. Put new design rationale and incident history in
`docs/architecture/`, not here.
