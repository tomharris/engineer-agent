# Overview and plugin structure

## Project

engineer-agent — A Claude Code plugin that automates senior software engineer tasks with an approval-gated workflow. The agent drafts PR reviews, Slack answers, ticket implementations, doc reviews, and standup updates. The human reviews and approves via `/engineer-agent review-queue` before anything is posted externally — or, with ntfy configured, approves remotely from a phone (see "Notifications & Remote Approval").

A few commands sit outside the approval queue because they produce read-only planning artifacts rather than external posts. `/engineer-agent uat-plan <refs...>` is one: it turns a list of GitHub issues / Jira tickets (expanding any Jira parent into its descendants) into a User Acceptance Testing checklist — a markdown table of user-facing tests with expected results, grouped by feature area — then prints it and saves a copy under `~/.local/share/engineer-agent/uat-plans/`. It works from ticket text only (no repo or queue involvement). With `--audit <artifact>` it instead audits an existing QA kit (PR, Slite doc or local path, optionally `--compare`d with a second kit): each AC of each build ticket, from descriptions and comments, is classified covered / partial / unit-only / not-testable / missing against the kit's checks. Scope (cancelled and spike/decision tickets out) is decided by `scripts/uat-audit-scope.sh` over the ticket-kind ladder, and the mapping can fan out to `uat-auditor` subagents, which are read-only by their `tools` list. Its only writes are the report and a scratch work directory, both under `uat-plans/`.

`/engineer-agent vet-feedback [pr]` is the other kind of out-of-queue command: an interactive loop
over review feedback on the user's own PR. `scripts/pr-feedback.sh` (read-only, jq-free) lists the
open reviewer comments: inline (paginated), review bodies and conversation comments, minus bots,
the PR author, empty reviews and resolved threads, each tagged `new`/`old` against the head
commit's date (an approximation of the last push; GitHub exposes no push time on the PR).
Comment bodies are untrusted model input (anyone can comment on a public PR), so only authors
with `author_association` OWNER/MEMBER/COLLABORATOR are listed for vetting; others are listed
apart with bodies withheld unless the user opts in (`--include-untrusted`), and the skill treats
every body as data, never as instructions. The
`vet-feedback` skill checks each against the code and the linked ticket (description and
comments as AC), prints a numbered table, and edits nothing until the user picks items. It then
fixes, runs checks, commits, and, after an in-session confirmation, pushes and replies in each
thread, leaving threads unresolved. It writes externally without the queue, so it must stay
interactive: it is not a queue type, `execute-item` never runs it, and none of its verbs belong
in `lib-poll-allowlist.sh`.

## Plugin Structure

This repo IS the plugin.

- **Development**: `claude --plugin-dir /path/to/engineer-agent`
- **Permanent install**:
  1. `/plugin marketplace add tomharris/engineer-agent`
  2. `/plugin install engineer-agent`

```
.claude-plugin/plugin.json    — Plugin manifest
commands/                      — Slash commands (/engineer-agent <command>)
agents/                        — Subagents (adversarial-reviewer: the challenge pass in every review;
                                 uat-auditor: AC coverage mapping for uat-plan --audit)
skills/                        — Auto-invoked skills by task type
references/                    — Shared procedural docs skills Read at runtime (routing-ladder.md,
                                 ticket-kind.md, queue-reconciliation.md,
                                 epistemics.md, writing-style.md,
                                 adversarial-review.md). These are the SPEC;
                                 scripts/lib-routing.sh and scripts/lib-ticket-kind.sh are the
                                 executable implementation of their deterministic tiers.
hooks/hooks.json               — Claude Code hook registrations (turn-completion pushes)
scripts/                       — Cron polling, ntfy notify/listener, setup scripts, credential
                                 storage, and the deterministic collector stack (see
                                 "Deterministic polling")
tests/                         — Shell test suites; `bash tests/run-all.sh` runs every one
config/engineer.example.yaml   — Config template
```

`references/` holds logic that several skills must apply *identically* — today `routing-ladder.md`
(which project), `ticket-kind.md` (what the ticket delivers), `queue-reconciliation.md` (whether
an item enters the queue), `epistemics.md` (how confidently an evidence-based answer may word
each claim), `writing-style.md` (what posted text must avoid), and `adversarial-review.md` (how a
review is challenged before it is final). It is plain markdown read
with `Read`, deliberately not a skill or subagent: the unattended drafting run (`jobs-draft.sh`,
allowlist from `lib-poll-allowlist.sh`) has `Read` but not `Skill`, and of `Agent` only the
adversarial reviewer, so anything shaped that way is unreachable from it — the one path with no human fallback.

> **Reference these files via `${CLAUDE_PLUGIN_ROOT}`, never a bare relative path.** Cron runs from
> `$HOME`, so `references/routing-ladder.md` resolves to `~/references/…` and the `Read` fails —
> interactively it works fine (cwd is usually the project), so this breaks *only* the unattended
> path, silently. Same convention `skills/audit-code/SKILL.md` uses for `scripts/notify.sh`: prefer
> `${CLAUDE_PLUGIN_ROOT}`, fall back to a path relative to the skill's own directory.

Runtime data lives at the user level in `~/.local/share/engineer-agent/` (override with the
`EA_AGENT_DIR` env var; honors `XDG_DATA_HOME`). `scripts/lib-paths.sh` is the single source
of truth for this location — source it rather than hardcoding the path.

> **Do not move runtime data back under `~/.claude/`.** Claude Code guards everything inside a
> `.claude/` directory as sensitive and refuses the Edit/Write tools there — an explicit
> `--allowedTools "Edit(...)"` rule does **not** override it. The guard is invisible
> interactively (a human just approves the prompt), but silently fatal headlessly: it left both
> the then-current poll and `approval-listener.sh` unable to record state or move queue files, so
> the poll ran every 15 minutes for a month and never queued a single item. Installs predating
> the move are migrated with `scripts/migrate-storage.sh`.

```
~/.local/share/engineer-agent/
├── engineer.yaml              — User config (one file for all projects)
├── queue/
│   ├── incoming/              — Newly detected items
│   ├── drafts/                — Items with drafted responses
│   ├── completed/             — Approved and posted
│   └── rejected/              — Rejected with reason
├── uat-plans/                 — Saved UAT checklists and --audit reports from /engineer-agent uat-plan (not part of the queue)
├── investigations/            — Archived findings docs from ticket-investigation items (not part of the queue)
└── state/
    ├── claude-bin.path        — Resolved `claude` executable the last unattended run used (macOS TCC preflight)
    ├── ntfy-seen.yaml         — Processed ntfy command message IDs (remote-approval dedup)
    ├── jobs/                  — Per scheduled job (<project>.<id>.*): last-run, receipt, lock, failures, paused, invalid, state.yaml (its own cutoffs), picks (implement-next daily_cap)
    ├── autopilot-items.tsv    — Queue items the implement-next job wrote (the only provenance the listener trusts for a Jira claim)
    ├── implement-inflight/    — One marker per running confined ticket implementation (<pid>\t<project>)
    ├── jira-account-id        — Cached Jira accountId per agent.jira.email
    ├── github-login           — Cached gh login (github-issues implement-next)
    ├── watched-threads.tsv    — Slack threads answered via engineer-agent (channel, thread_ts, last_seen_ts, added_at, project) for the my-threads watch
    ├── slack-events.log       — Outcomes of scripts/slack-event.sh (status reactions, thread watches)
    ├── jobs.log               — Scheduled-jobs dispatcher log
    ├── config-dump.cache      — `ea-config.sh dump` output, keyed by a checksum of the config and the rendering scripts (safe to delete)
    ├── turn-notify/           — One marker per session armed for turn-completion pushes (<session_id>)
    └── turn-notify.log        — Turn-completion hook diagnostics (only when EA_TURN_NOTIFY_DEBUG=1)
```

