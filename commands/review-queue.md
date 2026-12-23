---
description: "Review and approve/reject queued engineer-agent work items"
model: sonnet
argument-hint: "[filter: pr|slack|ticket|investigation|ticket-plan|doc|spec|design|refinement|qa|audit|codify] [--all] [--project <slug>]"
allowed-tools: ["Read", "Glob", "Grep", "Agent", "AskUserQuestion", "mcp__slite__append-blocks", "mcp__slite__create-note", "mcp__slite__list-channels", "mcp__atlassian__addCommentToJiraIssue", "mcp__atlassian__getTransitionsForJiraIssue", "mcp__atlassian__transitionJiraIssue",
  "Bash(gh auth status:*)", "Bash(gh pr view:*)", "Bash(gh pr list:*)", "Bash(gh pr diff:*)",
  "Bash(gh pr review:*)", "Bash(gh pr create:*)", "Bash(gh issue view:*)", "Bash(gh issue list:*)",
  "Bash(gh issue comment:*)", "Bash(gh issue create:*)", "Bash(git fetch origin:*)",
  "Bash(git checkout -b:*)", "Bash(git switch -c:*)", "Bash(git add:*)", "Bash(git commit:*)",
  "Bash(git restore:*)", "Bash(git rm --cached:*)", "Bash(git ls-remote:*)",
  "Bash(git push -u origin:*)", "Bash(git push --no-verify -u origin:*)", "Bash(spy:*)",
  "Bash(${CLAUDE_PLUGIN_ROOT}/scripts/slack-mcp.sh:*)",
  "Bash(${CLAUDE_PLUGIN_ROOT}/scripts/queue-list.sh:*)",
  "Bash(${CLAUDE_PLUGIN_ROOT}/scripts/queue-reject.sh:*)",
  "Bash(${CLAUDE_PLUGIN_ROOT}/scripts/slack-event.sh:*)",
  "Bash(${CLAUDE_PLUGIN_ROOT}/scripts/draft-lint.sh:*)",
  "Bash(${CLAUDE_PLUGIN_ROOT}/scripts/notify.sh:*)", "Bash(ls:*)", "Bash(mkdir:*)", "Bash(mv:*)",
  "Bash(date:*)", "Bash(echo:*)",
  "Edit(~/.local/share/engineer-agent/queue/**)", "Edit(~/.local/share/engineer-agent/qa-plans/**)", "Edit(~/.local/share/engineer-agent/investigations/**)"]
---

# Engineer Agent: Review Queue

Review pending draft items and approve, edit, or reject them.

## Arguments

- `$ARGUMENTS` may contain a filter: `pr`, `slack`, `ticket`, `investigation`, `ticket-plan`, `doc`, `spec`, `design`, `refinement`, `qa`, `audit`, or `codify` to show only that type. `audit` matches `code-audit-finding`; `codify` matches `codify-candidate`; `investigation` matches `ticket-investigation`.
  **Match filters against the frontmatter `type` exactly, never as a prefix.** There are now three
  types beginning `ticket`, so `ticket` means `type: ticket` **only** — it no longer means "all
  ticket work". Use `--all`, or run the filter twice, to see both deliverable shapes.
- `$ARGUMENTS` may contain `--all` to show all items including completed/rejected
- `$ARGUMENTS` may contain `--project <slug>` to show only items for a specific project

## Steps

### 1. Load Config

Read `~/.local/share/engineer-agent/engineer.yaml`. If missing, tell the user to run `/engineer-agent setup` and stop. Extract `agent.branch_prefix` (required — read the literal string from the yaml; do not assume a default. If missing or empty, stop and tell the user to set `agent.branch_prefix`). When substituting `{branch_prefix}` in the `gh pr create --head` arguments below, use this exact value verbatim.

### 2-3. List and display the queue

Run:

```bash
${CLAUDE_PLUGIN_ROOT}/scripts/queue-list.sh [--type <type>] [--project <slug>]
```

Pass `--type` / `--project` through from `$ARGUMENTS`. The script enumerates `drafts/` plus any
`_unrouted` items in `incoming/`, applies the filters, sorts, and renders the numbered table with
relative ages. **Do not re-derive any of that** — in particular do not re-implement the type
filter, which must match the frontmatter `type` **exactly and never as a prefix** (otherwise
`--type ticket` sweeps up `ticket-plan`, `ticket-refinement` and `ticket-investigation`). Empty
output means "No items to review. Run `/engineer-agent jobs run <project>.<id>` to run a watch job now."

`--tsv` gives the same rows machine-readably: `unrouted_rank`, `priority_rank`, `created_at`,
`filename`, `type`, `project`, `priority`, `source_id`, `title`. Use it when you need the filename
for a selected row.

Note `_unrouted` items are listed first and shown with `**_unrouted**` in the Project column: they
are blocked on a human choosing a project, which is what step 5 does. They are always shown, even
when `--project` was given, since they have no project yet.

After printing the table, add one line per item that carries `ticket_kind_method: title-keyword`,
naming its `ticket_kind_rationale` — that tier reads untrusted prose, so its evidence belongs at
the approval gate. Do the same for any item with `routing_method: inferred`.

### 4. User Selects Item

**If exactly one item matches** (after applying any filter / `--project`), do **not** present a selection prompt. State which item is being reviewed and proceed directly to Step 5 (unrouted handling) / Step 5a (show full draft) for that item.

**If two or more items match**, ask the user which item to review (by number). Also offer "approve all" if all items are low-risk (no urgent priority, no ticket implementations).

Whenever you use `AskUserQuestion`, it must have **at least 2 options** — a one-option question is invalid and will error. For a yes/no or single-target confirmation, ask in plain text instead of via `AskUserQuestion`.

### 5. Handle Unrouted Items (if applicable)

If the selected item has `project: _unrouted` in its frontmatter, run the assignment flow before proceeding:

1. Show the ticket context: description, Jira components (`jira_components` frontmatter), Jira/GitHub labels (`jira_labels` / `github_labels` frontmatter), and source URL
2. Determine the item's tracker from its `source` frontmatter field: `jira` → `jira`, `github` → `github-issues`.
3. Check `matched_projects` in frontmatter:
   - If non-empty (multi-match): "This ticket matched multiple projects: {list}. Which should it be assigned to?" — present the matched projects as options
   - If empty (no match): "No routing rules matched this ticket. Which project should it be assigned to?" — list all projects in config **whose tracker resolves to the item's tracker from step 2**. Do not assume Jira: a GitHub issue must be offered `github-issues` projects, not Jira ones.
4. User selects a project slug
5. Update the queue item frontmatter:
   - Set `project` to the selected slug
   - Set `routing_method: manual`
   - Remove the `matched_projects` field
6. **Classify the deliverable, then** generate a draft for the ticket:
   - Read `projects.<selected_slug>` config for repo info
   - Read `${CLAUDE_PLUGIN_ROOT}/references/ticket-kind.md` and apply it. **This is where an
     `_unrouted` item's classification is deferred to:** the kind lists are per-project overridable,
     so they could not be resolved during polling when the item had no slug. Set `type` and the
     `ticket_kind_*` fields now.
   - Create the `## Draft Response` section using the template matching that `type` — the
     implementation plan, or the **Investigation Plan** (same blocks as poll-jira step 6 for Jira
     items, poll-github-issues step 6 for GitHub items)
   - Update `status` to `drafted`
   - Move the file from `incoming/` to `drafts/`. If the kind resolved to an investigation, correct
     the `{type}` segment of the filename while **keeping the original `{YYYYMMDD-HHmmss}` prefix**,
     so `created_at` ordering — and reconciliation's "keep the original filename" intent — survives
     as far as it can.
7. Continue to Step 5a (Show Full Draft) with the now-drafted item

### 5a. Show Full Draft

Read the selected file completely and display:
- The `project` field
- **How the item was routed**, from `routing_method`. When it is `inferred`, say so explicitly and
  show `routing_rationale` — e.g. `Project: payroll-workflows (inferred — mentions void paycycle
  approval, matches its routing description)`. An `inferred` route was a judgment call made against
  a shared Jira key or repo, not a config rule, so the human approving the draft is the check on it:
  make it visible rather than letting a wrong guess ride through as if a rule had matched. For every
  other method, one word is enough (`single-candidate`, `prefix`, `filters`, `keyword`, `manual`).
- **What will actually be delivered**, from `type` and `ticket_kind_method`. For `ticket`: a branch
  and a draft PR — and, when that branch does not exist yet, **the coding session that produces it
  runs on approval**, right here in this session against `projects.<project>.path`. Say that out
  loud: approving a ticket is not a one-call post like the other types, it can be many minutes of
  work writing code in the user's own checkout. For `ticket-investigation`: **a comment posted on the ticket** plus a local
  archive, and a Jira transition when `investigation.on_complete_status` is configured. Say the
  comment out loud — approving this makes a public post on someone's ticket, and that is the single
  fact the human most needs before tapping approve. When `ticket_kind_method` is `title-keyword`,
  say so explicitly and show `ticket_kind_rationale` (e.g. `Deliverable: investigation
  (title-keyword — leading imperative 'Compare')`) — the same treatment `routing_method: inferred`
  gets, and for the same reason: that tier read untrusted prose, so the human at the gate is the
  check on it. For every other method one word is enough (`manual`, `jira-issuetype`,
  `github-label`, `default`).
- The `## Context` section with source details
- The `## Draft Response` section with the full proposed content
- The source URL for reference
- **Writing-style flags.** Run `${CLAUDE_PLUGIN_ROOT}/scripts/draft-lint.sh <file>`. It lints only
  the text that will be posted. Exit 1 prints `rule<TAB>line<TAB>match` rows: show them under a
  "Style flags" heading and offer to fix them as part of an Edit (see
  `${CLAUDE_PLUGIN_ROOT}/references/writing-style.md`). They are advisory: never block approval on
  them. Exit 0 shows nothing.

### 6. User Chooses Action

Ask the user what to do:

**Approve** — Execute the action via the shared **execute-item** skill. That skill is the
single source of truth for what each item type does on approval — and it is the exact same
code path the remote ntfy approval listener uses (`/engineer-agent execute`), so the terminal
and phone approval routes never drift.

Invoke the `execute-item` skill with `item` = the selected file and `decision` = `approve`.
It performs the type-specific external action (submit the PR review, post the Slack reply,
create the draft PR, create the design doc, or create issues from a ticket-plan),
sets `status: completed`, and moves the file to
`~/.local/share/engineer-agent/queue/completed/`. Display the one-line result it returns. If it
reports a failure, the item stays in `drafts/` — surface the error and let the user retry.

**A `ticket` may implement, not just post.** `execute-item`'s `ticket` case probes for the
ticket branch: if it is missing it delegates to `implement-ticket` and the whole coding session
(branch, iterative implementation, self-review, push, draft PR) happens inside this approval.
Nothing extra to do here — do **not** run `implement-ticket` yourself first, or the branch will
already exist and `execute-item` will take its finisher path against a half-done branch.

**Exception — `qa-test-plan`:** this type is interactive and is NOT delegated (execute-item
refuses it). Run its three-phase flow here:

  **Phase 1 — Run automated tests:**
  1. Extract from the `## Draft Response`: the test script (the bash code block under `### Test Script`), each file under `### Unit Tests`, and each script under `### REPL Tests`
  2. Create a temporary directory and save the script as `qa-test.sh`. For unit and REPL tests, run against the branch the way `generate-qa` step 3.1 does (a worktree of `branch` unless the project checkout is already on it), writing the unit test files to `ea_qa/` there
  3. Run each kind via Bash, as `generate-qa` step 3.3 does: `bash qa-test.sh`, then `{test_command} ea_qa`, then each REPL script on stdin to `{repl_command}` (commands from the plan header)
  4. Display the output to the user (pass/fail for each test, per-kind summary); remove any worktree you created
  5. If any tests fail, use AskUserQuestion: "Some automated tests failed. What would you like to do?" Options: "Continue to manual checklist", "Re-run tests", "Reject this QA plan"
  6. If the user chooses to re-run, repeat from step 3
  7. If the user chooses to reject, follow the **Reject** flow below

  **Phase 2 — Manual checklist:**
  1. Display the `### Manual Checklist` section from the draft
  2. Use AskUserQuestion: "Have you completed the manual checklist?" Options: "Yes, all checks passed", "Yes, but some items failed", "Not yet — I'll come back later"
  3. If "not yet", leave the queue item in `drafts/` and print: "QA plan remains in queue. Run `/engineer-agent review-queue qa` when ready to complete."
  4. If "some items failed", ask the user to describe which items failed. Record this in the results.

  **Phase 3 — Archive:**
  1. Create directory `~/.local/share/engineer-agent/qa-plans/{branch}-{YYYYMMDD-HHmmss}/`
  2. Save `qa-test.sh` — the test script extracted in Phase 1 — and the unit test files under `ea_qa/`
  3. Save `test-plan.md` — the full `## Draft Response` content including manual checklist
  4. Save `results.md` — containing:
     - Automated test output (stdout from the curl script, unit and REPL runs)
     - Pass/fail counts
     - Manual checklist completion status
     - Any notes about failed manual items
     - Timestamp of completion
  5. Print: "QA complete. Plan archived to `~/.local/share/engineer-agent/qa-plans/{branch}-{timestamp}/`"

After the three QA phases complete, update the file's frontmatter `status` to `completed` and move it from `~/.local/share/engineer-agent/queue/drafts/` to `~/.local/share/engineer-agent/queue/completed/` (write to new location, delete from old). (For all other types, execute-item has already done this.)

  **Phase 3b — Document the completed plan (optional):**

  This runs last — only after the plan is fully completed (frontmatter `status: completed`,
  moved to `completed/`) and locally archived above. It is best-effort: a failure here is
  reported but never un-completes the plan.

  1. Read `projects.<project>.qa.document_to` from `~/.local/share/engineer-agent/engineer.yaml`.
     - Empty or absent → skip silently (feature disabled).
     - `slite` → continue.
     - Any other value → print `unrecognized qa.document_to value '{value}'; skipping QA documentation` and skip.
  2. Resolve the Slite parent id:
     - If `projects.<project>.qa.document_parent` is set, use it.
     - If empty/absent, call `mcp__slite__list-channels` and select the user's personal
       channel — the channel whose id is prefixed `user-`. Use that id as the parent.
       If no personal channel can be resolved, print `could not resolve a private Slite
       channel; skipping QA documentation` and skip.
  3. Compose the note content (a complete record), in order:
     - A header: ticket key + `source_url`, PR URL (`pr_url` or "None"), `branch`, `base`,
       base URL, and the completion timestamp.
     - The full test plan — the `test-plan.md` content saved in Phase 3 (unit and REPL tests,
       manual checklist, coverage summary).
     - The generated `qa-test.sh` script inlined in a fenced ```bash code block.
     - The execution results — the `results.md` content saved in Phase 3 (stdout, pass/fail
       counts, manual checklist status, notes on failed items).

     Readers of the note cannot see this machine, so every script and test file appears in
     full in its own fenced code block: `qa-test.sh`, each `ea_qa/` file and each REPL script.
     Never replace one with a summary, an excerpt, or a pointer to a local path (the archive
     directory, `{scratchpad}/repl-{N}.txt`, a worktree). Do not shorten the record to fit;
     use step 4's append path instead.
  4. Call `mcp__slite__create-note` with:
     - title: `QA Plan: {ticket-key} — {title} ({branch})`
     - parent: the resolved parent id from step 2
     - content: the composed record from step 3

     For a long record, create the note with the header and test plan prose, then add each
     code block with `mcp__slite__append-blocks` (one call per script or test file) under its
     heading.
  5. Read the note back with `mcp__slite__get-note` (format `md`). If it contains
     `~/.local/share/engineer-agent` (or any other path into engineer-agent's runtime: its
     `adapters/`, `${CLAUDE_PLUGIN_ROOT}`), `/Users/`, `{scratchpad}` or `repl-` file names, or is
     missing any script or test file from step 3, fix it in place before reporting.
  6. On success, print: `QA plan documented to Slite: {note_url}`.
     On any failure (channel resolution or note creation), print a warning with the error
     and continue — the plan remains completed and locally archived.

**Edit** — Two options:
1. **Inline**: Ask the user what to change. Apply their feedback to the `## Draft Response` section using Edit. Then re-display and ask for approval again.
2. **Editor**: Tell the user the file path and ask them to edit it in their editor. When they confirm they're done, re-read the file and ask for approval.

**Reject** — Ask for a brief reason, then invoke the `execute-item` skill with `item` = the selected file, `decision` = `reject`, and `reason` = the reason. It records `rejected_reason`, sets `status: rejected`, and moves the file to `~/.local/share/engineer-agent/queue/rejected/`. If the issue is only waiting on other issues, start the reason with `blocked:` and link the blockers on GitHub so autopilot can pick it again once they close.

**Skip** — Leave the file in `~/.local/share/engineer-agent/queue/drafts/` unchanged. Move to the next item.

### 7. Loop

After handling one item, return to the summary table (Step 3) with updated counts. Continue until all items are handled or the user exits.

### 8. Summary

When done, report: "Reviewed N items: X approved, Y rejected, Z skipped."
