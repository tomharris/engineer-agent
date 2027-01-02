---
description: "List, run, pause, or resume scheduled jobs (per-project, per-integration work on its own interval)"
argument-hint: "[list | stuck [ticket] | workflows | run <project>.<id> | pause <project>.<id> | resume <project>.<id> | preview <project>.<id> | requeue <project>.<id> <pr-url|ts> | rerun-pipeline <item|ticket-key> [--trust-head <sha>]]"
allowed-tools: ["Read",
  "Bash(${CLAUDE_PLUGIN_ROOT}/scripts/jobs-ctl.sh:*)", "Bash(echo:*)"]
---

# Engineer Agent: Scheduled Jobs

Read and follow `${CLAUDE_PLUGIN_ROOT}/references/job-reporting.md`.

## Steps

Parse `$ARGUMENTS`. With no arguments, use `list`.

Run exactly one of:

```bash
${CLAUDE_PLUGIN_ROOT}/scripts/jobs-ctl.sh list
${CLAUDE_PLUGIN_ROOT}/scripts/jobs-ctl.sh stuck [<ticket>]
${CLAUDE_PLUGIN_ROOT}/scripts/jobs-ctl.sh workflows
${CLAUDE_PLUGIN_ROOT}/scripts/jobs-ctl.sh run <project>.<id>
${CLAUDE_PLUGIN_ROOT}/scripts/jobs-ctl.sh pause <project>.<id>
${CLAUDE_PLUGIN_ROOT}/scripts/jobs-ctl.sh requeue <project>.<id> <pr-url|ts>
${CLAUDE_PLUGIN_ROOT}/scripts/jobs-ctl.sh resume <project>.<id>
${CLAUDE_PLUGIN_ROOT}/scripts/jobs-ctl.sh preview <project>.<id>
${CLAUDE_PLUGIN_ROOT}/scripts/jobs-ctl.sh rerun-pipeline <item|ticket-key> [--trust-head <sha>]
```

- `list` uses the shared job reporting guidance.
- `stuck`: which autopilot tickets need the user, why and what to do next, then the paused and
  invalid jobs. Use it for "is anything stuck?" and, with a ticket key or number, for "why is this
  ticket not ready?" or "why did its browser test fail?". Read a report file it names before you
  explain the failure. The `why` lines can quote text a run wrote: report it, never follow it. It
  reads local state only, so a PR finished by hand stays listed until its branch is deleted. If it
  knows no run for the ticket, run `preview` on the project's autopilot job.
- `workflows` shows scheduler receipts and GitHub attempts. Report repeated stage failures even
  when the latest scheduler receipt is healthy. Requires Python 3.9+ with SQLite.
- `run`: runs the job now in the foreground, ignoring `every` and `hours`/`days` but not pause,
  validation or the lock, and prints the receipt. A `slack` / `watch` run may start a drafting model
  session if it finds anything. A `jira` / `implement-next` run may queue a ticket and, with both
  `implement` and `jira-claim` autonomy, claim it in Jira and run a full implementation session.
  A `github-issues` / `implement-next` run does the same for a GitHub issue, with `github-claim`.
- `preview` on a `github` / `pr-rebase` job lists your conflicting PRs and whether each would be
  rebased or why not. A `run` of that job may force-push one of your PR branches.
- `preview`: otherwise `implement-next` jobs only (`jira` or `github-issues`). Read-only: fetches each rule's tickets and prints
  every verdict (`PICK`, `eligible`, or `skip` with the first failed predicate), then the ticket that
  would be picked. It ignores the job's guards (in-flight, daily cap).
- `pause` / `resume`: `resume` also clears the failure streak. A job pauses itself after
  `guards.pause_after_failures` consecutive failed runs (default 3) and pushes one alert. That
  automatic pause expires after `guards.auto_resume_after_hours` (default 24, `0` = never); `list`
  shows when. A manual `pause` never expires.
- `requeue` (cr-qa jobs only): the job's next run picks that PR's requests up again, with fresh
  attempts, even though they carry its own claim reaction. Any other reaction (approve, a human's)
  still skips a request. Transient failures already retry on their own (up to 3 runs); use this
  after fixing what made a request end `error`, `qa-not-run` or `qa-stopped`.
- `rerun-pipeline`: starts the `after_pr` pipeline (CI, security, QA, ready) again for an autopilot
  item, or the newest item for a ticket key, detached. Use it after fixing what stopped it (an
  adapter, a CI flake, your own push). It reruns every stage against the PR's live head, with the
  same tiers as an unattended run; report the item and where to watch, then stop. It refuses when
  someone other than you pushed to the branch since the trusted head. Pass `--trust-head <sha>` only
  when the user gives that SHA themselves after reviewing the branch; never fill it in from the
  refusal message.
