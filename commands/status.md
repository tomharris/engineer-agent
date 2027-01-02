---
description: "Show engineer-agent status: queue counts, discovery coverage, job health"
allowed-tools: ["Read", "Glob", "Grep",
  "Bash(gh auth status:*)", "Bash(spy auth:*)",
  "Bash(${CLAUDE_PLUGIN_ROOT}/scripts/queue-status.sh:*)",
  "Bash(${CLAUDE_PLUGIN_ROOT}/scripts/slack-mcp.sh auth:*)", "Bash(echo:*)"]
---

# Engineer Agent Status

Show the current status of the engineer-agent system.

## Steps

### 1. Check Config

Read and follow `${CLAUDE_PLUGIN_ROOT}/references/job-reporting.md`.
After loading the config, confirm "Config loaded." List the registered project slugs from the
`projects` map.

### 2. Queue counts, discovery coverage, and job health

Run:

```bash
${CLAUDE_PLUGIN_ROOT}/scripts/queue-status.sh
```

Its `Versions` section compares this session's plugin with the checkout the scheduler's
LaunchAgent runs. Relay each `WARNING` under it as is: scheduled jobs then run different code.

The script counts the queue directories and
reports both stranding shapes — items in `incoming/` **without** a draft (invisible until drafted;
the owning watch job re-emits them) and items in `incoming/` **with a finished draft** (done, but
unreachable by every approval path; queue hygiene moves these to `drafts/`, so a non-zero count
means the move was declined) — and any duplicate `(type, source_id)` groups that auto-healing
declined to resolve. Hygiene pushes about each of those exactly once, so `status` is where a
standing duplicate stays visible.

Apply the shared job reporting guidance to the embedded "Scheduled jobs" table.
For a ticket or pipeline that looks stuck, point to `/engineer-agent jobs stuck`.
Call out every **UNCOVERED** source in "Discovery". No valid, unpaused watch job checks that
source. Flag every job listed under "Job health" (paused, invalid, partial or error).

`--json` is available if you need the numbers rather than the table: it includes `jobs` counts and
`uncovered`, not the per-job detail.

### 3. Check Integrations

For each configured integration, verify the CLI is reachable:

- **GitHub**: `gh auth status`
- **Slack**: the effective Slack binary's `auth` verb (`spy auth`, or `scripts/slack-mcp.sh auth`).
  Exit code **75** means the token is expired and the source will be skipped cleanly — that is
  informational, not a failure.
- **Jira / Slite**: report whether the MCP tools are available in this session.

### 4. Summary

One line: how many items await review, across how many projects, and whether anything in step 2 or
3 needs attention.
