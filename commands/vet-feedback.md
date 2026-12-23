---
description: "Vet new review comments on your PR against the code and ticket AC, then fix the ones you pick and reply on their threads"
argument-hint: "[pr-url-or-number] [--project <slug>]"
allowed-tools: ["Read", "Edit", "Write", "Glob", "Grep", "AskUserQuestion",
  "mcp__atlassian__getJiraIssue",
  "mcp__atlassian__listJiraIssueComments",
  "Bash(gh repo view:*)", "Bash(gh pr view:*)", "Bash(gh pr comment:*)", "Bash(gh issue view:*)",
  "Bash(gh api -X POST repos/*/pulls/*/comments/*/replies *)", "Bash(git fetch origin:*)",
  "Bash(git add:*)", "Bash(git commit:*)", "Bash(git restore:*)", "Bash(git push)",
  "Bash(git push --no-verify)", "Bash(${CLAUDE_PLUGIN_ROOT}/scripts/pr-feedback.sh:*)",
  "Bash(${CLAUDE_PLUGIN_ROOT}/scripts/draft-lint.sh:*)", "Bash(echo:*)"]
---

# Engineer Agent: Vet Feedback

Reviewers left comments on your PR. This checks each one against the code and the linked ticket's
acceptance criteria and recommends fix / decline / follow-up ticket. You pick which to fix; it
fixes them, runs the checks, commits, and after you confirm, pushes and replies on each thread
(threads stay unresolved for the reviewers to close).

Interactive only, like `qa` and `uat-plan`: it bypasses the review queue, is never run by a
scheduled job, the poller or the ntfy listener, and its push and replies happen only after you
confirm them in this session.

## Arguments

- `$ARGUMENTS` may contain a PR URL (`https://github.com/{owner}/{repo}/pull/{n}`) or a PR number.
  Default: the PR for the current branch.
- `$ARGUMENTS` may contain `--project <slug>`.

## Steps

### 1. Load Config

Read `~/.local/share/engineer-agent/engineer.yaml`. If missing, tell the user to run
`/engineer-agent setup` and stop.

### 2. Determine Project

`--project <slug>` if given, otherwise match the current working directory against
`projects.<slug>.path`. No match is fine: the project is used only for `exec.validate` and
`agent.branch_prefix`.

### 3. Resolve the PR

- PR URL: take `owner/repo` and the number from it.
- PR number: `owner/repo` from `gh repo view --json nameWithOwner --jq .nameWithOwner`.
- Nothing: `gh pr view --json number,url --jq '[.number, .url] | @tsv'` for the current branch.
  No PR: tell the user and stop.

### 4. Vet

Follow `${CLAUDE_PLUGIN_ROOT}/skills/vet-feedback/SKILL.md` with the repo, PR number and project.
