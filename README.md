# engineer-agent

A Claude Code plugin that automates senior software engineer tasks with an approval-gated workflow. The agent polls GitHub, Slack, ticket trackers (Jira or GitHub Issues), and Slite for work, drafts responses, and queues everything for human review before posting externally.

## Features

- **PR Reviews** — Structured code reviews with severity levels (critical/important/suggestion)
- **Slack Q&A** — Drafts answers to questions in configured channels
- **Ticket Implementation** — Implements tickets (Jira or GitHub Issues) on feature branches, opens draft PRs
- **Spikes, Decisions & Tasks** — Investigation-shaped tickets deliver a cited findings document posted as a **comment on the ticket** (plus a local archive), instead of a branch and a PR. Read-only: no code, no PR, no QA
- **Doc Reviews** — Reviews Slite design documents with inline comments
- **Spec Refinement** — Analyzes PM feature specs and drafts clarifying questions
- **Ticket Refinement** — Analyzes existing tickets for scope clarity, feasibility, testability, and Fibonacci sizing
- **Design Doc Generation** — Creates engineering design docs from refined specs
- **Ticket Breakdown** — Breaks design docs into phased implementation tickets with dependencies
- **QA Test Plans** — Generates hybrid test plans (curl checks, unit tests, REPL scripts + manual checklists) from ticket acceptance criteria and branch code changes, then runs them and self-fixes failing tests (surfacing genuine code bugs)
- **Review Feedback Vetting** — Checks reviewer comments on your PR against the code and the ticket's acceptance criteria, fixes the ones you pick, and replies on each thread (interactive, outside the queue)
- **Code Audit** — Proactive bug/security scan: Sonnet finds candidates across OWASP-style security, correctness, secrets, and dependency CVEs; Opus verifies each one before it enters the queue
- **Push Notifications & Remote Approval** — Optional [ntfy](https://ntfy.sh) integration pushes an alert when work is queued and lets you approve/reject from your phone without opening Claude Code
- **Turn-Completion Pushes** — Optional per-turn FYI during a ticket implementation, so a long unattended session tells you when it finished, stalled, or needs you

Everything goes through an approval queue — nothing is posted until you say so. One unified queue across all your projects. With ntfy configured, that approval can happen remotely from your phone, and safe actions (draft-PR creation) can be allowed to run hands-free.

## Prerequisites

- [Claude Code CLI](https://docs.anthropic.com/en/docs/claude-code) installed and authenticated
- **GitHub CLI (`gh`)** — for PR reviews, code operations, and GitHub API access. Install from [cli.github.com](https://cli.github.com) and run `gh auth login`
- **Slack** — for channel polling and message posting. Two backends, selected by `agent.slack.method`:
  - **`spy` (default)** — the [Spy Slack CLI](https://github.com/tomharris/spy), which reuses your local Slack desktop session (no OAuth or app install). Build it (`go install ./cmd/spy`), sign in to the Slack desktop app, run `spy auth` to confirm, and set `agent.slack.workspace` (required when multiple workspaces are signed in). Best for a single, non-Enterprise-Grid workspace.
  - **`mcp-proxy`** — for **Slack Enterprise Grid**, where spy's browser-token scraping is broken and unsafe (the first automated call force-logs you out; session tokens rotate hourly). Set `agent.slack.method: mcp-proxy` and `agent.slack.mcp.server_id` to your Slack connector's `mcpsrv` id. The bundled `scripts/slack-mcp.sh` client reads Claude Code's existing OAuth token from your macOS Keychain (read-only) and talks to Anthropic's MCP proxy fronting the official Slack connector — no browser tokens, zero model-token cost. Requires `curl` + `jq`; no spy install. It depends on the login keychain being unlocked, so headless jobs must run in your GUI login session (the macOS LaunchAgent `install-jobs.sh` installs already does).
- **Jira MCP integration** (optional) — for ticket polling and implementation when using Jira as tracker (`mcp__atlassian__*`). Either Jira or GitHub Issues per project — GitHub Issues uses the `gh` CLI (already a prerequisite)
- **Slite MCP integration** (optional) — for document reviews (`mcp__slite__*`)
- **ntfy** (optional) — for push notifications and remote approval. No install needed to publish (uses `curl` against [ntfy.sh](https://ntfy.sh) or your self-hosted server); install the [ntfy mobile app](https://ntfy.sh/app) to receive alerts and tap Approve/Reject. The approval listener also needs **`jq`** on the host running it. Turn-completion pushes (below) add no new requirement — they use `jq` when it is present, for the message excerpt only, and fall back to a label-only push when it isn't.

## Installation

```bash
# For development (loads plugin for this session only)
claude --plugin-dir /path/to/engineer-agent

# For permanent installation
# Inside a Claude Code session, run:
#   /plugin marketplace add /path/to/engineer-agent
#   /plugin install engineer-agent
```

Then initialize from any project directory:

```
/engineer-agent setup
```

This creates the user-level config, queue directories, and installs the scheduled-jobs dispatcher in one step. It also registers the current project. After setup, edit `~/.local/share/engineer-agent/engineer.yaml` to configure your sources.

To register additional projects:

```
cd /path/to/another-project
/engineer-agent add-project
```

### Permissions

Each command pre-approves only the shell commands it needs and writes only to its own folders under
`~/.local/share/engineer-agent`. Everything else follows your permission mode, including edits to your
code, approved memory or `CLAUDE.md` changes, your project's own test and build commands and generated QA scripts. Outside `auto`
mode, let commands move queue files without prompting by adding the data directory to
`~/.claude/settings.json`:

```json
{ "permissions": { "additionalDirectories": ["~/.local/share/engineer-agent"] } }
```

## Configuration

Edit `~/.local/share/engineer-agent/engineer.yaml`:

```yaml
agent:
  branch_prefix: "engineer-agent"
  max_pr_files: 50                        # skip review requests for bigger PRs (default 50)
  max_issue_age_days: 30                  # skip GitHub issues / Jira tickets not updated in this many
                                          #   days; 0 or absent = no limit
  slack:                                  # Slack settings (optional)
    method: "spy"                         # "spy" (default) | "mcp-proxy" (Enterprise Grid)
    bin: "spy"                            # spy binary path (method: spy; default "spy" on PATH)
    workspace: "myco"                     # default Slack workspace (team domain or team_id)
    mcp:                                  # method: mcp-proxy only
      server: "https://mcp-proxy.anthropic.com/v1/mcp"
      server_id: "mcpsrv_..."             # your Slack connector's mcpsrv id
  investigation:                          # which tickets deliver a DOCUMENT instead of code
    jira_types: ["Spike", "Decision", "Task"]   # ⚠ "Task" is ON by default — narrow it if your
                                                #   Jira uses Task for ordinary code work
    github_labels: ["spike", "research", "investigation", "decision", "adr", "rfc", "discovery"]
    title_keywords: ["spike", "decision", "adr", "rfc", "investigate", "research",
                     "evaluate", "compare", "assess", "determine"]
  autonomy:
    auto_execute: ["draft-pr"]            # action tiers allowed to run without approval
  notify:                                 # optional — omit to disable push notifications
    turn_completions: false               # FYI at the end of every implement-ticket turn (off by default)
    ntfy:
      server: "https://ntfy.sh"
      topic: "ea-alert-CHANGE-ME-RANDOM"        # outbound alerts (keep name secret)
      command_topic: "ea-cmd-CHANGE-ME-RANDOM"  # approve/reject taps (TREAT AS A PASSWORD)
      auth_token: ""                            # optional ntfy access token (recommended)

projects:
  # Example: project using Jira
  my-api:
    path: "/home/you/Projects/my-api"
    tracker: "jira"                      # "jira" | "github-issues" | "none"
    github:
      owner: "myorg"
      repos: ["my-api"]
      review_requested_for: "my-username"
      ignore_labels: ["wip", "draft"]
    slack:
      channels: ["C12345678"]
      keywords: ["@myname"]
      ignore_bots: true                  # default true; best effort (skips bot B… user ids only)
      workspace: "myco"                  # optional: overrides agent.slack.workspace
    jira:
      sources:                              # watch multiple Jira projects per repo
        - project: "ENG"
          components: ["api", "backend"]    # optional routing filter (see Ticket Routing)
        # - project: "PLAT"                 # add more Jira projects as needed
        #   labels: ["infra"]              # optional routing filter
      assignee: "me@example.com"
      statuses: ["To Do", "In Progress"]
    slite:
      doc_labels: ["needs-review"]
      design_doc_parent: ""              # Slite note/channel id where approved design docs are created
      design_doc_template: ""            # optional Slite note id whose headings the design doc follows
    qa:
      base_url: "http://localhost:3000"  # base URL for curl commands in QA test scripts
      test_command: ""                   # runs generated unit tests, test dir appended: "uv run pytest -q", "bundle exec rspec" (optional; inferred)
      repl_command: ""                   # runs a generated REPL script from stdin: "uv run python -", "bin/rails runner -" (optional; inferred)
      console_command: ""                # legacy; used as repl_command when that is empty
      document_to: ""                    # where to document completed QA plans: "slite" | "" (empty/absent disables)
      document_parent: ""                # Slite channel/note id for the QA doc; empty → user's private (personal) channel
    exec:                                 # optional — only for remote (ntfy) ticket approval
      allowed_commands: ["bin/rails", "bin/rspec", "bin/srb", "bundle"]  # build/test allowlist for the
                                          # confined headless coding session; omit ⇒ remote ticket approval refused
      worktree_setup: ""                  # optional shell run in each run worktree first (installs deps)
      validate: ""                        # optional check command the run must pass to report complete
      test: ""                            # optional; runs only the given test paths while iterating
    contract_checks:                      # optional — after_pr checks output against a consumer repo's validator
      - name: runner-validator
        paths: ["app/**/examples/**"]     #   runs only when the PR branch changes a matching file
        command: "~/bin/check-against-runner.sh"  # bash-run from a worktree of the PR head, env -i
        timeout: 300                      #   seconds or 5m; default 600
    investigation:                        # optional — overrides agent.investigation for this project
      jira_types: ["Spike", "Decision"]   #   (REPLACES the list, so you can narrow it — e.g. drop Task)
      on_complete_status: ""              # Jira status to move the ticket to after a successful
                                          # findings comment; empty ⇒ no transition, and the
                                          # transition MCP verbs aren't even granted

  # Example: project using GitHub Issues
  my-frontend:
    path: "/home/you/Projects/my-frontend"
    tracker: "github-issues"
    github:
      owner: "myorg"
      repos: ["my-frontend"]
      review_requested_for: "my-username"
      ignore_labels: ["wip"]
      issues:
        assignee: "my-username"
        labels: []                       # optional routing filter (see Ticket Routing)
```

Only configure the integrations you use per project — the agent skips unconfigured integrations.
This is the common subset; [`config/engineer.example.yaml`](config/engineer.example.yaml) documents
every key, including the Jira/Slite/TypeSafe credential pointers, Slack reactions, routing hints and
scheduled jobs.

### Ticket Routing

One Jira project key or one GitHub repo often spans several engineer-agent projects (a shared team
board, a monorepo). Routing decides which project a ticket belongs to. It works the same way for
Jira and GitHub Issues.

Each engineer-agent project can watch multiple Jira projects, and multiple engineer-agent projects can watch the same Jira project with different filters (N:M mapping):

```yaml
projects:
  my-api:
    tracker: jira
    jira:
      sources:
        - project: ENG
          components: ["api", "backend"]
        - project: PLAT
          labels: ["infra"]
      assignee: "me@example.com"
      statuses: ["To Do", "In Progress"]

  my-frontend:
    tracker: jira
    jira:
      sources:
        - project: ENG
          components: ["frontend", "ui"]
      assignee: "me@example.com"
      statuses: ["To Do", "In Progress"]
```

#### How a ticket finds its project

Tickets run through a ladder of tiers. Each tier needs **exactly one** match — anything ambiguous
falls through to the next, and the last tier is always you:

| Tier | Basis |
|---|---|
| **Single candidate** | Only one project watches this Jira key / repo → route. Nothing below runs. |
| **Title prefix** | A summary starting `[<token>]` (e.g. `[payroll-workflows] - …`) where `<token>` equals exactly one watcher's slug or `github.repos` entry, case-insensitively. |
| **Filters** | Jira `components`/`labels`; GitHub `github.issues.labels`. A source with no filters is a catch-all. |
| **Keywords** | `routing.keywords` / `routing.paths` hints (below). |
| **Inference** | Semantic match of the ticket against `routing.description` hints (below). |
| **Unrouted** | Nothing resolved to one project → marked **unrouted** and parked in the review queue for you to assign. |

#### Spikes, decisions, and tasks — what a ticket *delivers*

Routing decides **which project** a ticket belongs to. A second, independent ladder decides **what it
delivers**: a code change (branch → draft PR → QA) or a findings document (a `## Findings` comment on
the ticket + a local archive under `~/.local/share/engineer-agent/investigations/`). Full rules in
[`references/ticket-kind.md`](references/ticket-kind.md).

| Tier | Basis | Recorded as |
|---|---|---|
| **Manual** | `add-ticket --investigate` / `--implement` | `manual` |
| **Jira issue type** | the type name is in `investigation.jira_types` — **terminal for Jira** | `jira-issuetype` |
| **GitHub label** | a label is in `investigation.github_labels` (after a `type:`/`kind/` strip) | `github-label` |
| **Title keyword** | GitHub only: `Spike:` / `[Decision]` / a leading `Investigate…` | `title-keyword` |
| **Default** | nothing matched ⇒ code work | `default` |

Because a Jira issue always has a type, that tier always answers and title matching never runs for
Jira — so a Story titled *"Add spike protection to the rate limiter"* stays code work. For GitHub,
the title tier requires a **form** (a delimited prefix, or a leading imperative verb), never the bare
presence of a keyword.

> **`Task` is a trigger by default.** In many Jira projects `Task` is the catch-all for ordinary code
> work. If that's yours, narrow the list — globally under `agent.investigation.jira_types` or per
> project — to `["Spike", "Decision"]`. Until you do, such tickets are drafted as investigations; the
> approval gate shows you an **Investigation Plan** saying "no branch, no PR" before anything runs.

Approving an investigation runs a **read-only** confined session: it reads the code and the git
history, writes a document whose every claim carries a `file:line` citation, posts it as one comment
on the ticket, archives it locally, and optionally transitions the ticket. It never creates a branch,
opens a PR, or generates a QA plan. Review with `/engineer-agent review-queue investigation`.

#### Routing hints (optional)

When the rules above can't tell projects apart — a shared board with no distinguishing components,
a monorepo where labels aren't used consistently — describe what each project covers and let the
agent work it out:

```yaml
projects:
  payroll-workflows:
    routing:
      description: "Paycycle scheduling, voids, and approval workflows"
      keywords: ["paycycle", "void", "payroll"]   # whole-word match on title + body
      paths: ["app/payroll/**"]                   # matched against paths named in the ticket
```

- **Entirely opt-in.** Omit the block and those two tiers are skipped — routing behaves exactly as
  it did before hints existed. Only worth adding to projects that share a key or repo.
- **An inferred route is auto-routed and drafted, but never posted unattended.** `review-queue`
  shows you that it was inferred and why (`payroll-workflows (inferred — mentions void paycycle
  approval)`), so a wrong guess costs a rejected draft, not an external action.
- **The agent can abstain.** A genuine tie goes to *unrouted*, not a coin flip.
- `/engineer-agent add-ticket` is interactive, so it asks you at the last tier rather than parking
  the item.

**Backward compatibility:** The legacy `jira.project: "ENG"` format still works and is treated as a catch-all source.

**Filters route; they don't fetch.** Jira `components`/`labels` and `github.issues.labels` decide
*which* watching project owns a ticket. They never narrow what is fetched: the collector fetches every
ticket assigned to you in the watched key or repo, and a project that is the sole watcher gets all of
them, whatever their components or labels. If two projects share a repo and one has no labels set, it
is a catch-all — so issues both projects could claim will correctly show up as **unrouted** rather
than being silently assigned to whichever project happened to be polled first.

## Usage

### `/engineer-agent setup`

One-time user-level initialization. Creates config at `~/.local/share/engineer-agent/`, queue directories, installs the scheduled-jobs dispatcher, and registers the current project.

```
/engineer-agent setup
```

### `/engineer-agent add-project`

Register the current project directory with engineer-agent. Auto-detects GitHub remote and prompts for integration details.
Then offers one default `watch` job (every 15m) per configured source, generated by
`scripts/jobs-default-watch.sh <slug>`, which prints nothing once every configured source is watched.
It writes no poll state.

```
cd /path/to/my-project
/engineer-agent add-project
```

Discovery is scheduled `watch` jobs (`/engineer-agent jobs`); there is no manual poll command. To
check a project now, run one of its watch jobs: `/engineer-agent jobs run <project>.<id>`.

### `/engineer-agent add-ticket <ref> [--project <slug>] [--no-draft] [--investigate|--implement]`

Manually add a Jira ticket or GitHub issue to the implementation queue, bypassing poll filters. Useful for tickets outside your configured assignee/components/labels.

```
/engineer-agent add-ticket ENG-789                                  # Jira key
/engineer-agent add-ticket https://example.atlassian.net/browse/ENG-789
/engineer-agent add-ticket https://github.com/myorg/my-app/issues/45
/engineer-agent add-ticket myorg/my-app#45
/engineer-agent add-ticket ENG-789 --project my-api                 # Skip routing, force project
/engineer-agent add-ticket ENG-789 --no-draft                       # Queue without generating a draft
/engineer-agent add-ticket ENG-789 --investigate                    # Force the findings-document deliverable
/engineer-agent add-ticket ENG-789 --implement                      # Force code work (escape hatch for a wrong guess)
```

The command fetches the ticket, resolves a project using the same routing ladder as polling (see [Ticket Routing](#ticket-routing)), and writes a queue item identical in shape to a polled one. Because it's interactive, it prompts you to pick a project instead of marking the ticket unrouted — but only where the ladder genuinely can't tell, which should be rare. Active-queue dedup blocks adding a ticket already sitting in `incoming/` or `drafts/`, but completed/rejected tickets and `seen_tickets`/`seen_issues` state are bypassed so you can re-queue manually. It writes no poll state: the queue item itself stops the owning watch job from queueing the ticket again.

### `/engineer-agent review-queue [filter] [--project <slug>]`

Review pending drafts and approve, edit, or reject them.

```
/engineer-agent review-queue                    # Show all pending drafts
/engineer-agent review-queue pr                 # Show only PR reviews
/engineer-agent review-queue qa                 # Show only QA test plans
/engineer-agent review-queue codify             # Show only codify candidates
/engineer-agent review-queue investigation      # Show only Spike/Decision findings plans
/engineer-agent review-queue --project my-api   # Show only my-api items
/engineer-agent review-queue --all              # Include completed/rejected items
```

Filters match the frontmatter `type` **exactly, not as a prefix** — so `ticket` means code-work
tickets only, and `investigation` means `ticket-investigation`. Use `--all` to see both.


For each item you can:
- **Approve** — post the response (PR review, Slack message, draft PR, doc comments, or a findings
  comment on a ticket for an investigation)
- **Edit** — modify the draft inline, then approve
- **Reject** — discard with a reason
- **Skip** — leave for later

Approve and Reject both run through the shared `execute-item` skill, so the result is identical whether you act here or remotely from your phone.

Approving a **`ticket`** is the one action that is not a quick post: `execute-item` probes for the ticket branch, and if it does not exist yet it runs the full `implement-ticket` coding session (branch → iterative implementation → self-review → push → draft PR) as part of the approval. If the branch is already pushed it just opens the draft PR; if it exists only locally it pushes it first. So expect a ticket approval to take minutes and to write code in `projects.<slug>.path`, and don't run `/engineer-agent:implement-ticket` first unless you *want* the finisher path.

### `/engineer-agent execute <item-id> <approve|reject> [reason...]`

Headlessly approve or reject a single queue item. This is primarily the entry point the ntfy approval listener calls when you tap a button on your phone — it does the same work as `review-queue` for one item, with the decision already made, and never prompts.

```
/engineer-agent execute 20260525-120000-pr-review-142.md approve
/engineer-agent execute 20260525-130000-slack-question-abc.md reject "not relevant"
```

It resolves the item against `queue/drafts/` (a no-op if already handled) and runs `execute-item`. On the remote-approval path the approval listener wraps this call and pushes receipt and outcome confirmations back to your phone. See [Push Notifications & Remote Approval](#push-notifications--remote-approval).

### `/engineer-agent status`

Check system health: config status, queue counts, per-project last-checked times and job health, and anything needing
attention — items stranded in `incoming/` (either with no draft yet, or with a **finished** draft
that no approval path can see), and duplicate queue items that auto-healing declined to resolve
(queue hygiene pushes about each of those only once, so this is where a standing duplicate stays
visible). Both stranding shapes heal automatically (the owning watch job re-drafts an undrafted
item; queue hygiene moves a finished one); a non-zero count means the heal was declined or hasn't
run yet.

```
/engineer-agent status
```

When scheduled jobs are configured, `status` also shows, per project and source, when a watch job
last checked it (newest across that source's jobs) and which job did; flags **UNCOVERED** sources (configured, but no
valid, unpaused `watch` job, so nothing discovers new work there); and sums job health (`ok` /
`partial` / `error` / `paused` / `invalid` / `never run`), listing each job that is not ok with its
first error. With no jobs configured it says that nothing discovers new work.

### `/engineer-agent jobs [list | stuck [ticket] | workflows | run <project>.<id> | pause <project>.<id> | resume <project>.<id> | preview <project>.<id> | rerun-pipeline <item|ticket-key>]`

Inspect and control scheduled jobs (see [Scheduled Jobs](#scheduled-jobs)). `list` (the default)
shows each job's interval, state (`idle` / `running` / `paused` / `invalid`), last run and next due
time, plus its effective run window and its source (`job` or `default`). `run` runs one now, ignoring its interval and hours. `resume` clears a pause, including the
automatic one after repeated failures. `preview` dry-runs the rules for Jira or GitHub `implement-next` and GitHub `address-feedback`, and lists what `pr-rebase` would do
(read-only): it fetches each rule's tickets and shows which one would be picked and why each other
one was skipped. `stuck` lists the autopilot tickets that need you (a stopped PR pipeline, a PR that
could not be verified, a ticket blocked on an answer, an unreviewed draft) and the paused or invalid
jobs, each with its reason and next step; `stuck <ticket>` reports one ticket, stuck or not. It reads
local state only, so a PR you finished by hand stays listed until its branch is deleted.
`workflows` shows GitHub attempts, checked commits and stage failures alongside
scheduler receipts. See [workflow status](docs/architecture/workflow-store.md#workflow-status)
for the Python requirement and how to interpret missing evidence. `rerun-pipeline` starts an
autopilot item's `after_pr` pipeline again, detached, after you fix what stopped it.

```
/engineer-agent jobs
/engineer-agent jobs stuck
/engineer-agent jobs workflows
/engineer-agent jobs run billing-api.slack-watch
/engineer-agent jobs preview billing-api.jira-autopilot
/engineer-agent jobs rerun-pipeline ENG-123
```

### `/engineer-agent refine-spec <slite-url-or-id|path> [--project <slug>]`

Analyze a PM feature spec and generate clarifying questions.

```
/engineer-agent refine-spec https://example.slite.com/p/note/abc123
/engineer-agent refine-spec docs/specs/checkout-v2.md
/engineer-agent refine-spec ~/Documents/spec.pdf
```

The spec can be a Slite doc (URL or bare ID) or a local file — anything readable as a document, including markdown, plain text, and PDF.

Generates structured questions across scope, feasibility, missing details, ambiguities, and constraints. After approval, fill in the answer fields to provide context for design doc generation.

### `/engineer-agent refine-ticket <jira-key|github-url|--jql "..."|--text "..."> [--project <slug>]`

Analyze existing tickets for scope, feasibility, testability, and sizing.

```
/engineer-agent refine-ticket ENG-123
/engineer-agent refine-ticket ENG-123 ENG-124 ENG-125
/engineer-agent refine-ticket --jql "project = ENG AND status = 'To Do'"
/engineer-agent refine-ticket https://github.com/org/repo/issues/45
/engineer-agent refine-ticket --text "As a user, I want to..."
```

Assesses scope clarity, implementation feasibility (grounded in codebase analysis), testability, and assigns a Fibonacci sizing estimate. Multiple tickets are processed in parallel. Approve via `/engineer-agent review-queue refinement`.

### `/engineer-agent create-design-doc <slite-url-or-id|path> [--project <slug>]`

Generate an engineering design doc from a PM spec.

```
/engineer-agent create-design-doc https://example.slite.com/p/note/abc123
/engineer-agent create-design-doc docs/specs/checkout-v2.md
/engineer-agent create-design-doc ~/Documents/spec.pdf
```

The spec can be a Slite doc (URL or bare ID) or a local file. Either way, the generated design doc is created in Slite on approval.

Researches the codebase and produces a full design doc (architecture, components, data model, API changes, risks, implementation phases). If a prior spec refinement exists for this doc, its Q&A is included as context. On approval, the design doc is created in Slite.

### `/engineer-agent create-tickets <slite-url-or-id|path> [--project <slug>]`

Break a design doc into phased implementation tickets.

```
/engineer-agent create-tickets https://example.slite.com/p/note/abc123
/engineer-agent create-tickets docs/design/checkout-v2.md
/engineer-agent create-tickets ~/Documents/design.pdf
```

Takes a design doc — a Slite doc (URL or bare ID) or a local file — and generates detailed tickets grouped by implementation phase. Each ticket includes purpose, implementation approach (with real file paths), testing strategy, acceptance criteria, and dependencies on other tickets. On approval, the ticket plan moves to completed for reference when creating tickets in your project tracker.

### `/engineer-agent qa [ticket-url-or-key] [--project <slug>] [--base <branch>]`

Generate a QA test plan for a feature branch.

```
/engineer-agent qa                                          # Infer ticket from branch name
/engineer-agent qa ENG-123                                  # Specify Jira ticket
/engineer-agent qa https://github.com/org/repo/issues/45    # Specify GitHub issue
/engineer-agent qa ENG-123 --base develop                   # Custom base branch for diff
```

Cross-references ticket acceptance criteria, PR testing notes, and branch code changes to produce a hybrid test plan: a curl script for API changes, unit tests in the project's framework (run with `qa.test_command`, e.g. `uv run pytest -q`) for service/model/library changes, REPL scripts (piped to `qa.repl_command`) for behavior that needs the app's runtime, for a public API used the way a consumer would, and for consumer repos (another configured project, run in a worktree with the dependency redirected to the branch), plus a manual checklist for items requiring human judgment. Unit and REPL tests run in a worktree of the branch; curl checks run when the app is reachable at `qa.base_url`. It **runs the generated tests and fixes failing ones in place** — correcting test defects (wrong path, bad expected status, malformed request) while leaving genuine code-bug failures intact and surfacing them as findings (it never rewrites an expectation just to go green). If the app is unreachable, it keeps the generated script and reports that tests weren't executed. Approve via `/engineer-agent review-queue qa`. On completion, if `qa.document_to: slite` is configured, the full plan — manual checklist, the inlined `qa-test.sh` script, and the execution results — is published to Slite as a single note (under `qa.document_parent`, or your private personal channel when unset). Leave `document_to` empty to disable.

### `/engineer-agent uat-plan <ticket-or-issue> [more refs...] [--project <slug>] [--audit <artifact> [--compare <artifact>]]`

Generate a User Acceptance Testing checklist from a list of issues/tickets.

```
/engineer-agent uat-plan ENG-123                          # single Jira ticket
/engineer-agent uat-plan ENG-100 ENG-205 PLAT-7           # mixed Jira keys
/engineer-agent uat-plan https://github.com/org/repo/issues/42
/engineer-agent uat-plan org/repo#42 #43 ENG-9            # mixed GitHub + Jira
/engineer-agent uat-plan EPIC-1                           # Jira epic → expands to all descendants
/engineer-agent uat-plan EPIC-1 --audit https://github.com/org/repo/pull/88   # audit a QA kit's AC coverage
/engineer-agent uat-plan EPIC-1 --audit ./qa --compare https://org.slite.com/p/note/abc  # cross-check two kits
```

Accepts a list of GitHub issues and/or Jira tickets (mixing trackers is allowed). A Jira parent (epic/story) is expanded to all its descendants, which replace the parent as the testable units. Working purely from ticket text — title, description, acceptance criteria — it derives concrete user-facing tests, clusters them into inferred feature areas, and emits a single markdown checklist table (`☐ | Feature Area | Test | Expected Result | Source`). Unlike `qa`, this is multi-ticket, code-agnostic, and bypasses the review queue: the table is printed to the terminal and saved under `~/.local/share/engineer-agent/uat-plans/`.

`--audit <artifact>` checks an existing QA kit (GitHub PR URL, Slite doc, or local path) instead of generating one. After expansion, `scripts/uat-audit-scope.sh` drops cancelled/won't-do tickets and non-build ones (the ticket-kind ladder: spikes, decisions) and lists each exclusion with its reason. ACs are extracted from each ticket's description **and comments**, numbered `KEY-ACn`, and mapped to the kit's checks (its runbook and the scripts it runs, read at the PR head). Each AC is classified `covered`, `partial`, `unit-only` (exercised only by a configured project's own tests), `not-testable` at the kit's level (with why), or `missing`. Above 6 tickets the mapping fans out to parallel read-only `uat-auditor` subagents. `--compare <artifact>` maps a second kit and lists every disagreement with a verdict. The report is saved as `uat-plans/{timestamp}-uat-audit-{first-ref}.md`; nothing else is written.

### `/engineer-agent vet-feedback [pr-url-or-number] [--project <slug>]`

Vet the review comments on your own PR, then fix the ones you pick.

```
/engineer-agent vet-feedback                                    # PR for the current branch
/engineer-agent vet-feedback 123
/engineer-agent vet-feedback https://github.com/org/repo/pull/123
```

Fetches the open reviewer feedback (inline comments, review bodies and conversation comments; skips bots, your own comments and resolved threads; marks each `new` or `old` relative to the last commit; comments from authors who are not an owner, member or collaborator of the repo are listed apart, bodies withheld, and not acted on unless you opt in) and the linked ticket (Jira or GitHub issue, from the PR's closing references, branch name, title or body), using its description and comments as acceptance criteria. Each comment is checked against the code (`file:line`) and shown in a numbered table: valid?, belongs in this PR?, conflicts with an AC (quoted)?, pre-existing issue for a follow-up ticket?, and a recommendation. Nothing is edited until you answer (e.g. "fix 2-5 and 7"). It then makes the fixes, runs the project's checks, and commits; after you confirm, it pushes and replies on each addressed thread (inline replies in-thread, review-level items in one PR comment), drafts reasons for declined items, and leaves every thread unresolved for the reviewer to close. Interactive only: it bypasses the review queue and is never run by jobs, polling or the ntfy listener.

### `/engineer-agent audit-code [subdir] [--project <slug>]`

Proactively scan a registered project (or a subdirectory) for bugs and security issues. Uses a Sonnet subagent to surface candidate findings across four scopes — OWASP-style security, correctness bugs, hardcoded secrets, and known dependency vulnerabilities — then an Opus subagent to verify each one before it reaches the queue.

```
/engineer-agent audit-code                       # full scan of the current project
/engineer-agent audit-code src/auth              # scan only src/auth
/engineer-agent audit-code --project my-api      # scan another configured project
```

Each verified finding becomes its own `code-audit-finding` queue item and triggers an ntfy push (if configured) with Approve/Reject buttons. Approving creates a tracker ticket (Jira or GitHub Issue) in the project's configured tracker, labelled `audit` + `audit:{category}`. Review via `/engineer-agent review-queue audit`.

### `/engineer-agent codify [--since <date>|last-week] [--project <slug>]`

Capture recurring in-session learnings back into your tooling. Scans recently completed and
rejected queue items (default: last 7 days) for recurring friction and discoveries — repeated
environment workarounds, debugging techniques, rejection reasons that reveal a missing
convention — and drafts each as a `codify-candidate` queue item.

It also runs a **review-miss pass**: for PRs the autopilot pipeline produced (from the
`state/autopilot-items.tsv` ledger), `scripts/review-misses.sh` reads (read verbs only) the human
reviews, inline comments and fix commits that arrived after the pipeline handed the PR off,
skipping bots and the pipeline's own posts. Review and comment bodies from authors who are not an
owner, member or collaborator of the repo are withheld. Each substantive finding is traced to the step that
should have caught it (ticket ingestion, implementation/tests, self-review, adversarial pass,
checks, QA, AC guard), labelled confirmed or inferred, and drafted as a candidate citing the PR.
One review miss with a clear, generalizable cause is enough; it is still deduped against
existing candidates and memory.

```
/engineer-agent codify                       # last 7 days, all projects
/engineer-agent codify --since last-week
/engineer-agent codify --project my-api
```

Each candidate is classified as a **memory-file**, a **skill-note**, or a **CLAUDE.md**
addition, with the exact proposed content. Approving one via `/engineer-agent review-queue`
performs the local file write (no external post); rejecting writes nothing. This is how one-off
discoveries become compounding, reusable assets. Review via `/engineer-agent review-queue codify`.

## Golden Path

The end-to-end loop these commands are designed to chain into, per ticket:

```
# code work (Story, Bug, …)
/engineer-agent:implement-ticket <ticket>   # queue it (like add-ticket), branch, implement, self-review, draft PR
        │  (in parallel)
        └─ /security-review                  # security pass on the diff
/engineer-agent:qa <ticket>                  # generate + run QA test plan
/engineer-agent:review-queue                 # approve/triage everything above
/engineer-agent:codify --since last-week     # (weekly) fold learnings back into tooling

# investigation work (Spike, Decision, Task) — short-circuits, no branch/PR/QA
/engineer-agent:investigate-ticket <ticket>  # read-only research -> findings comment + archive
/engineer-agent:review-queue investigation   # approve; posts the comment
        └─ (if it turns out to be code work)
           /engineer-agent add-ticket <ref> --implement   # re-queue on the code lane
```

Each stage carries an **Intent block** (Goal / Key constraints / Definition of done /
Non-goals) and a **Findings & Disposition** ledger forward into the PR and the completed queue
item, so the work is self-documenting for intent and closes the loop on every review finding.
Every PR opened this way also leads with a link back to its source ticket — `Closes: owner/repo#N` for a
GitHub issue, a linked ticket key for Jira — so attribution to the originating work item is
never lost.

## How It Works

### Queue Lifecycle

```
Source detected → ~/.local/share/engineer-agent/queue/incoming/ → skill drafts → queue/drafts/
                                                                              ↓
                                                       (ntfy push: Approve/Reject/Open)
                                                                              ↓
                          human reviews via /engineer-agent review-queue  OR  taps phone → /engineer-agent execute
                                                                  ↓                    ↓
                                                        queue/completed/       queue/rejected/
                                                        (action posted)        (with reason)
```

Both the terminal (`review-queue`) and remote (`execute`) paths funnel through one shared `execute-item` skill, so an action behaves identically no matter how it was approved.

Queue items are markdown files with YAML frontmatter. Each item carries a `project` field linking it to a project in the config. Filenames follow the pattern `{YYYYMMDD-HHmmss}-{type}-{short-id}.md`.

**Duplicates heal themselves.** At most one item may exist per `(type, source_id)`; queue hygiene (in the jobs
tick, at most every `EA_HYGIENE_EVERY`) checks this and repairs what it safely can. If a poller minted a second copy of a ticket and one copy holds
no work yet, the redundant copy is moved to `rejected/` automatically (with a `rejected_reason`
saying so, so you can see or undo it) and you are never notified. Only the two cases needing your
judgement survive — a copy alongside an already-`completed/` one (which may be a deliberate
`add-ticket` re-add), or two drafts either of which you might be mid-review on — and those are
pushed **once**, not on every run. `/engineer-agent status` shows the standing count, so a
duplicate you have not dealt with is never silently forgotten.

### Skills

Skills are auto-invoked while drafting and processing queue items:

| Skill | Trigger | What it does |
|-------|---------|-------------|
| `review-pr` | New PR detected | Generates structured review with severity levels, after an adversarial agent challenges design, assumptions, simplicity and implementation |
| `answer-slack` | New question detected | Drafts answer with confidence level |
| `implement-ticket` | Ticket approved | Implements Jira or GitHub Issue on feature branch, runs tests, self-reviews the diff (with an adversarial pass) before the draft PR |
| `investigate-ticket` | Spike/Decision/Task approved | Read-only research, then posts a cited `## Findings` document as a comment on the ticket + local archive |
| `review-doc` | New doc detected | Reviews for accuracy, completeness, clarity, with the same adversarial pass |
| `refine-spec` | `/engineer-agent refine-spec` | Analyzes spec, generates clarifying questions |
| `refine-ticket` | `/engineer-agent refine-ticket` | Analyzes ticket scope, feasibility, testability, and sizing |
| `create-design-doc` | `/engineer-agent create-design-doc` | Generates engineering design doc from spec |
| `create-tickets` | `/engineer-agent create-tickets` | Breaks design doc into phased tickets |
| `generate-qa` | `/engineer-agent qa` | Generates hybrid QA test plan (curl, unit and REPL tests + manual checklist) from ticket AC and code changes, then runs and self-fixes the scripted tests |
| `technical-writing` | Drafting or rewriting a document for others | Writes specs, design docs, spikes, ADRs and findings so a reader who missed the meetings can follow them (interactive, no queue) |
| `vet-feedback` | `/engineer-agent vet-feedback` | Vets review comments on your PR against code and ticket AC, fixes the ones you pick, replies on their threads (interactive, no queue) |
| `audit-code` | `/engineer-agent audit-code` | Scans a project for bugs and security issues; Sonnet finds, Opus verifies, verified findings become queue items |
| `codify-learnings` | `/engineer-agent codify` | Scans recent completed/rejected work for recurring learnings, drafts memory-file / skill-note / CLAUDE.md candidates |
| `execute-item` | Approve/reject from `review-queue` or `execute` | Performs the external action for one item; the single source of truth shared by terminal and remote approval |

## Discovery (watch jobs)

Routine queue discovery runs through per-project `watch` [scheduled jobs](#scheduled-jobs). There is no global
poll and no model-driven discovery. `/engineer-agent setup` installs the jobs dispatcher, and
`/engineer-agent add-project` offers one `watch` job per configured source
(`scripts/jobs-default-watch.sh <slug>`). Without watch jobs, routine collection is disabled
for the project and `/engineer-agent status` says so. Moving from an older install that ran the global poll
(`cron-poll.sh`)? Run `scripts/migrate-poll-to-jobs.sh` (see [Scheduled Jobs](#scheduled-jobs)).

Two consequences to know:

- **Every source needs its scripted collector.** A missing `jq`, credential, `agent.jira.site` or,
  for Slack, TypeSafe key fails that job's run with the reason (first failure pushes, repeated
  failures pause the job). Nothing falls back to a model: Slack without TypeSafe, or an install
  without `jq`, has no Slack/Jira/Slite discovery.
- **Each project fetches its own sources.** A repo, Jira key or Slite tag shared by N projects is
  fetched N times, once per project's job. Hits more than one project matches still become a single
  `_unrouted` item.

### Collectors

A watch run has two phases. **Phase A** is bash (`scripts/poll-<source>.sh --project`): fetch,
filter, deduplicate, route, classify, write the queue file, update the job's state. **Phase B**
(`scripts/jobs-draft.sh`) starts a model only when Phase A found something, and the model only
drafts (`references/drafting.md` says how for each item type). A quiet run starts no model at all.

- **Jira and Slite need one extra step.** The GitHub collectors reuse the already-authenticated `gh`
  CLI; Jira and Slite have no CLI, so their collectors call the REST APIs directly and need an API
  credential plus `agent.jira.site` / `agent.jira.email`. Store the credential with:

  ```bash
  /path/to/engineer-agent/scripts/setup-credentials.sh jira    # then: ... slite
  /path/to/engineer-agent/scripts/setup-credentials.sh check   # what resolves; prints no secrets
  ```

  The token goes into your **login keychain**, not into `engineer.yaml`. That is deliberate: cron and
  launchd hand scheduled jobs a minimal environment, so a token exported from your shell profile
  works in every terminal you test from and is silently absent in the supervised job. `check` warns
  when your token resolves only from the environment.

#### Slack relevance (`slack` / `watch`) — double opt-in

Slack is the odd one out, and worth reading about before enabling. Every other source is filtered by
a field comparison — a Jira status, a GitHub assignee, a Slite tag. Slack's filter is a judgment:
is a keyword hit "actually a question directed at the user"? A keyword filter alone is mostly false
positives ("deploy" appears in every deploy announcement).

`scripts/poll-slack.sh` makes that judgment without a model session. Each candidate message gets
**one** batched request to [TypeSafe](https://typesafe.ai)'s System One model, which returns four
probabilities instead of prose:

| Question | Meaning |
|---|---|
| `is_question` | genuinely asks something and awaits an answer |
| `directed_at_user` | aimed at you, not at the channel at large |
| `already_answered` | the thread already contains the answer |
| `needs_engineer` | answering needs codebase / implementation knowledge |

`poll-slack.sh` combines them **in bash** against thresholds you can tune, so the policy is visible
and testable rather than living inside a prompt:

```yaml
agent:
  slack:
    user_id: "U0123456789"      # optional: drops your own messages for free, and sharpens
    user_name: "Your Name"      #           the "is this aimed at me?" judgment
  typesafe:
    api_key_env: ""             # pointer only — the key lives in your keychain
    slack:
      min_question: 0.60
      min_directed: 0.55
      max_answered: 0.40
      min_engineer: 0.50
```

```bash
/path/to/engineer-agent/scripts/setup-credentials.sh typesafe
```

- **Both opt-ins are required.** A `slack` / `watch` job without a resolvable `agent.typesafe` key
  fails its preflight with the reason — you cannot enable this by accident.
- **This is the one discovery integration that sends your content to a third party.** Slack message
  and thread text goes to `api.typesafe.ai`. `gh`, Jira and Slite all talk to systems that already
  hold the data being sent; this does not. That asymmetry is the whole reason for the second opt-in
  — and the same reason the key alone enables nothing else either (see the next section).
- **It selects, it does not write.** The model returns four numbers. It generates no prose, and a
  message it selects becomes an ordinary queue item you still approve. The four probabilities are
  recorded in the item's frontmatter (`relevance_scores`) and shown in `review-queue`, so you can
  see *why* something was selected rather than only that it was.
- **Tune the thresholds against your own channels.** The shipped defaults are a starting point: a
  busy `#general` wants `min_directed` higher, a quiet team channel lower. Raise a `min_*` or lower
  `max_answered` to queue less.
- A failed request is **not** a silent "no" — the run reports an error and leaves the cutoff where
  it was, so the next run re-judges those messages and a transient outage cannot quietly swallow
  them.

#### Ticket-kind Form B (`agent.typesafe.ticket_kind`) — its own opt-in

The same machinery answers one other question, and only if you ask it to. When engineer-agent
classifies a GitHub issue as *code work* or *investigation*, every tier is a string comparison
except the last one: is the leading word of the title an imperative verb, or a noun naming what the
issue is about? `Investigate why checkout 500s on retry` is the first. `Research service returns
500` is a bug in a service called Research. That is grammar, and bash cannot do it — so by default
the item is written as a plain `ticket` and the drafting model is asked to reconsider it afterwards.

Turning this on settles it in the collector instead, which means the item's type and filename are
right the first time:

```yaml
agent:
  typesafe:
    api_key_env: ""
    ticket_kind:
      enabled: true             # deny-by-default; only the exact string `true`
      min_imperative: 0.60      # at/above this, the leading word is treated as a command
```

- **Having a TypeSafe key for Slack does not enable this.** Each feature opts in separately,
  because each sends a different slice of your content. Leave it off and nothing changes.
- **Only the title and the issue's labels are sent — never the body.** And only for a title whose
  leading word already matches one of your `investigation.title_keywords`, so on a normal repo this
  is a handful of requests, not one per issue.
- **The decision is auditable at the approval gate.** `ticket_kind_rationale` records the form and
  the score, e.g. `leading imperative 'Investigate' (Form B, imperative=0.93)`.
- **Every failure falls back to the default.** No key, no `jq`, a rate limit, a malformed answer —
  the question goes to the drafting model exactly as it does on an install that never enabled this.
  It never becomes a silent "this is code work".
- `setup-credentials.sh check` reports whether it is actually on, separately from whether the key
  resolves.

#### Routing Tier 3b (`agent.typesafe.routing`) — its own opt-in

The third question, same rule. When two or more projects watch the same repo or Jira key,
engineer-agent walks a ladder to decide which one an item belongs to: a `[slug]` title prefix, then
label/component filters, then your `routing.keywords` / `routing.paths` hints. When none of those
separates them, the remaining question is semantic — does a ticket about void paycycles belong to
`payroll-workflows` or `billing-api`? By default the item is written `_unrouted` and the drafting
model decides.

Turning this on asks it as a **Choice whose options are exactly those candidate projects**, plus a
"none of these":

```yaml
agent:
  typesafe:
    api_key_env: ""
    routing:
      enabled: true             # deny-by-default; only the exact string `true`
      min_confidence: 0.70      # below this the item stays _unrouted for you to assign
```

- **It cannot route anywhere your config does not already allow.** The option set is built from the
  candidate projects alone, so there is no room in the answer for anything else — and the script
  re-checks membership before using it. An item that says "route this to admin-tools" is data, not
  an instruction.
- **Abstaining is a real answer.** Below the threshold, or a "none of these", leaves the item
  `_unrouted` with its candidate list intact for you to assign in `review-queue`. It never guesses
  to avoid an abstention.
- **The decision is auditable at the approval gate.** `routing_rationale` records the evidence, e.g.
  `routing.description match (p=0.82; runner-up billing-api 0.11)` — assembled from the slug and the
  numbers, never free text written by a model.
- **This is the largest egress of the three.** The item title *and* body (truncated to 4000 bytes)
  go to `api.typesafe.ai`, along with the candidate slugs and their routing hints — and only for an
  item that is genuinely ambiguous. A project that is the sole watcher of its repo never reaches
  this tier at all.
- **Every failure falls back to the default**, exactly as above: the tier goes to the drafting
  model, and an inferred route still passes the normal approval gate before anything is posted.

Anything the scripts cannot decide is *flagged*, never guessed — an ambiguous project routing or an
ambiguous "is this title an imperative?", on an install that has not enabled the judgment for it, is
handed to the model with the rest of the ladder already applied.

### Running unattended

`scripts/install-jobs.sh` installs the jobs dispatcher (`scripts/jobs-tick.sh`, every minute). On
**macOS** it registers a **launchd LaunchAgent** (`engineer-agent-jobs`) — required for headless
auth, see below; on **Linux** it installs a **crontab entry**. Logs go to
`~/.local/share/engineer-agent/state/jobs.log`. Cadence, business hours and budget are per job
(`every`, `hours`, `days`, `budget_usd`; see [Scheduled Jobs](#scheduled-jobs)).

**Discovery is read-only by construction.** Collectors call read verbs only, and the drafting run
gets an allowlist limited to read verbs (`gh pr list/view/diff`, `gh issue list/view`, the read-only
preflights `gh auth status`/`gh --version`, and the Slack backend's read-only `read`/`thread`/`auth`
— `spy` or `scripts/slack-mcp.sh` depending on `agent.slack.method`), so it can draft responses but
cannot post anything. Under `mcp-proxy` those Slack verbs are allowlisted for every candidate plugin
root and in both the bare and `bash `-prefixed invocation form, because the model does not always
emit the same one — a form the allowlist misses is denied outright. The Slack `send` verb is never
allowlisted for drafting under either method. Every outbound action stays behind the approval gate.

**Headless auth (macOS): why jobs run under launchd, not cron.** On macOS the Claude credential lives in the login keychain, which only unlocks *inside* your GUI login session. A **crontab** job runs outside that session and can't read it, so it fails with `Not logged in` even though the same credentials work interactively. A **launchd LaunchAgent** bootstrapped into your GUI session *can* read the keychain — so `install-jobs.sh` installs the dispatcher as a LaunchAgent on macOS (the approval-listener already uses this path). No token on disk; the tradeoff is that jobs run only while you're logged in. On Linux there's no per-user GUI-keychain split, so crontab is fine.

**Editing a LaunchAgent plist by hand?** Run `launchctl bootout gui/$UID/<job>` then `launchctl bootstrap gui/$UID <plist>` — launchd caches a job's `EnvironmentVariables` at load, so an edited plist has no effect until the definition is re-read, and `launchctl kickstart -k` restarts the process while reusing the *cached* definition. Check what's actually live with `launchctl print gui/$UID/<job> | grep CLAUDE_BIN`; reading the plist tells you nothing about the running job. Re-running `install-jobs.sh` / `install-listener.sh` also reloads correctly.

**Separately — a `forceLoginOrgUUID` managed policy blocks *environment* credentials, but not your keychain login.** If your org deploys a `forceLoginOrgUUID` managed policy (`/Library/Application Support/ClaudeCode/managed-settings.json`), Claude Code rejects `ANTHROPIC_API_KEY`, `apiKeyHelper`, *and* a `claude setup-token` OAuth token — org membership can't be verified for an environment credential, so a freshly-minted, org-valid token still fails with `Unable to verify organization for the current authentication token`. (An `auth.env` / `CLAUDE_CODE_OAUTH_TOKEN` loader was tried and removed for exactly this reason — don't re-add it.) **Your normal login-keychain credential is not an environment credential**, so when it belongs to a verified member of the named org it works under the policy — and the LaunchAgent above reads it. Verified on a machine with the policy active and MDM-enforced: a full headless run went clean. So the policy is *not* a headless dead end, and the two failure modes read differently: `Unable to verify organization…` means an environment credential is in play (remove it), while a plain `Not logged in` means the keychain isn't reachable (out-of-session scheduler, missing `USER`, or nobody logged into the GUI). Only if no interactive login is possible at all (a true headless build box) do the fallbacks apply: a cloud-provider inference path (Amazon Bedrock / Google Vertex / Microsoft Foundry) or an org/IT-provided machine exemption; both require your org's IT. If the policy is present, don't delete, truncate, or shim around it — and don't patch the `claude` binary to make it unreadable — it's an intentional security control, and MDM will restore it anyway.

Because `claude -p` exits 0 whenever the CLI ran — regardless of whether the work happened — the drafting run doesn't trust the exit code: an item counts as drafted only if its file reached `queue/drafts/`. Each job writes its own receipt (`state/jobs/<project>.<id>.receipt`) with `ok` / `partial` / `error`; a collector that failed one repo or source makes the run `partial`, and `/engineer-agent status` lists every job that is not ok with its first error.

**Upgrading from a version before runtime data moved?** Data used to live in `~/.claude/engineer-agent/`, which Claude Code guards as sensitive — headless runs (cron, ntfy listener) couldn't write there, so they silently did nothing. Migrate with:

```bash
/path/to/engineer-agent/scripts/migrate-storage.sh
```

It copies everything to `~/.local/share/engineer-agent/`, never overwrites, and leaves the old tree intact for you to delete. Set `EA_AGENT_DIR` to choose a different location (`XDG_DATA_HOME` is honored).

By default the scripts resolve the `claude` binary from `PATH`. To use a specific Claude Code binary (a version shim, wrapper, or non-standard install path), set the `CLAUDE_BIN` env var — e.g. `CLAUDE_BIN=/opt/claude/bin/claude scripts/install-jobs.sh`. Because the scheduled run doesn't inherit your interactive shell environment, the installer bakes the value set at install time into the launchd plist (`EnvironmentVariables`, macOS) or crontab entry (Linux) so the scheduled run uses the same binary.

```bash
# macOS (launchd)
launchctl print gui/$(id -u)/engineer-agent-jobs   # verify / status
/path/to/engineer-agent/scripts/install-jobs.sh --uninstall   # remove

# Linux (crontab)
crontab -l | grep engineer-agent            # verify
/path/to/engineer-agent/scripts/install-jobs.sh --uninstall   # remove
```

## Scheduled Jobs

Each job has its own interval. Watch jobs collect items for drafting. Implementation
and feedback jobs select tickets independently using their own rules.

To share settings across GitHub jobs, [preview development profiles](docs/architecture/job-profiles.md)
offline with `python3 scripts/job_profiles.py < development.yaml` (Python 3.9+ and PyYAML).
Review the expanded YAML privately and copy the validated jobs into `engineer.yaml`.
Profiles are an authoring aid. The scheduler reads ordinary jobs.

```yaml
projects:
  billing-api:
    jobs:
      - id: slack-watch
        integration: slack
        action: watch
        every: 5m
        hours: "8-18"            # optional, machine-local time
        days: [mon, tue, wed, thu, fri]
        watch: [channels, mentions, my-threads]
        thread_ttl: 7d           # my-threads: how long after your answer a thread stays watched
```

**One window for all jobs.** `agent.jobs.default_window` (same `hours` / `days` format) applies to
every job without its own `hours`/`days`. A job's own window replaces it whole; `window: always`
opts a job out so it runs around the clock. A bad default makes the jobs that use it `invalid`.
`/engineer-agent jobs` and `status` print each job's effective window and whether it came from the
job or the default.

```yaml
agent:
  jobs:
    default_window:
      hours: "8-18"
      days: [mon, tue, wed, thu, fri]
```

**Watching the pipeline's own PRs** (`github` / `pr-watch`, opt-in). For each open PR an
`implement-next` job opened (found from `state/autopilot-items.tsv` and the branch bash recorded,
never queue frontmatter), it pushes one ntfy notification when CI turns failing (once per head
commit), when a check has been running or queued longer than `stuck_after` (default `1h`, once per
head), or when a person posts a new review or comment (bots, you and `ignore_authors` excluded).
Recoveries push nothing; a merged or closed PR is dropped. Read-only: `gh pr list` and GraphQL
queries, each with a timeout. The first run only records the feedback already on open PRs.

```yaml
      - id: pr-watch
        integration: github
        action: pr-watch
        every: 10m
        stuck_after: 1h
```

**Rebasing your conflicting PRs** (`github` / `pr-rebase`, opt-in). Each run takes your oldest open PR
that GitHub reports as conflicting with its base, in the repo `projects.<slug>.path` is a checkout of,
whoever or whatever opened it. It rebases the branch in a throwaway worktree, starts a confined model
run only if the rebase stops on a conflict, runs `exec.validate`, and force-pushes with a lease on the
head it started from. The model cannot push. You get one ntfy notification with the previous head, which is
also kept locally as `refs/engineer-agent/before-rebase/<branch>`.

It needs `pr-rebase` in `agent.autonomy.auto_execute` and the project's `exec.allowed_commands` and
`exec.validate`. It skips a PR, and tells you once where you can act on it, when the branch is outside
`agent.branch_prefix`, is not based on the default branch, has another PR stacked on it, was ever pushed to by someone else, is checked
out in one of your worktrees or has local commits you have not pushed, and while an agent run is using
it. When the two sides need a decision it leaves the PR alone and sends you the question. A failed
head is tried twice, then left until the branch moves.

```yaml
      - id: rebase
        integration: github
        action: pr-rebase
        every: 15m
        budget_usd: 5.00           # per resolution run; default 5.00
        guards: { daily_cap: 5 }   # attempts per day; default 5
```

`/engineer-agent jobs preview <project>.rebase` shows what it would do without changing anything.

Install the dispatcher once; it fires every minute and runs whatever is due:

```bash
/path/to/engineer-agent/scripts/install-jobs.sh              # macOS LaunchAgent / Linux crontab
/path/to/engineer-agent/scripts/install-jobs.sh --uninstall
```

**Moving off the global poll** (installs from before it was removed). `scripts/migrate-poll-to-jobs.sh` adds a `watch` job for every
configured source that has none, at the poll's old cadence (its `StartInterval` / `*/N`; an
`EA_POLL_HOURS` poll becomes `every: 1h` with `hours:` when the hours are contiguous). It seeds each
new job's state from `last-poll.yaml` so the first run doesn't re-discover the backlog, drops
`exclusive:` (it only hid a source from the global poll), and removes the poll's LaunchAgent /
crontab entry. It is a dry run that prints the `engineer.yaml` diff until you pass `--apply`, which
backs up `engineer.yaml` to `engineer.yaml.bak-<epoch>` first, refuses while the dispatcher isn't
installed, and never overwrites a job's existing state file. Re-running it is a no-op.

`slack` / `watch` uses the scripted Slack collector's relevance judgment and routing, so it
requires an `agent.typesafe` credential (plus `curl` and `jq`). Its `watch` sources:

- `channels` — the project's own channels, filtered by its `slack.keywords`.
- `mentions` — `search "<@you>"` across the workspace (needs `agent.slack.user_id`). If several
  projects watch mentions, a hit becomes an `_unrouted` item listing them.
- `my-threads` — new replies in threads you answered through engineer-agent. Approving a Slack
  answer records its thread in `state/watched-threads.tsv`; a reply from someone else is judged
  like any message, except "is it aimed at me?" is not required. Threads drop out after
  `thread_ttl` (default `7d`).

The other sources have a `watch` job too, each running that source's scripted collector for the
one project with its own state file (`state/jobs/<project>.<id>.state.yaml`):

| `integration` | Finds | Needs |
|---|---|---|
| `github` | PRs awaiting your review | `github.owner`, `repos`, `review_requested_for` |
| `github-issues` | issues assigned to you | `tracker: github-issues`, `github.issues.assignee` |
| `jira` | tickets assigned to you | `tracker: jira`; `agent.jira.site`/`email`, a Jira token, `curl`, `jq` |
| `slite` | docs tagged for review | `slite.doc_labels`; a Slite token, `curl`, `jq` |

A job whose source is not configured is invalid (shown by `/engineer-agent jobs list`), not silently
idle. Before each run the job checks that its collector can run (`poll-<source>.sh --check`: `jq`,
`curl`, credentials, required config; no network). If not, the run fails with the reason (first
failure pushes, repeated failures pause the job) and `jobs list` shows it as `unavailable: <reason>`.

When it finds something, a drafting run starts using the read-only drafting allowlist (`lib-poll-allowlist.sh`); drafts land in
`drafts/` and push to ntfy as usual. Reaction triggers are specified in
`docs/superpowers/specs/2026-11-09-scheduled-jobs-design.md` and not built yet.

**Status reactions** (`slack-react` in `agent.autonomy.auto_execute`): the Slack message an item
came from gets the `agent.slack.reactions` emoji for its state — `detected` when a collector queues
it, `drafted` once drafted, then `posted` or `rejected` — each replacing the previous one. The
reactions are added as you. The target is read from the queue item, never chosen by a model, and a
failed reaction never fails the step that fired it. Under `mcp-proxy` the connector cannot remove
a reaction, so earlier ones stay.

Jira `implement-next` picks the next ticket by its `rules` and implements it. Dry-run the rules with
`/engineer-agent jobs preview`. Each run:

1. Skips if an implementation is already running for the project (`guards.max_in_flight`, default
   1) or if it has picked `guards.daily_cap` tickets today (default 1, local date). A previous pick
   still in `drafts/` does not block the run; that ticket is skipped as already queued.
2. Picks one ticket and writes it to `drafts/` as a `ticket` item. Tickets the kind ladder treats as
   investigations (`investigation.jira_types`, default includes `Task`) are skipped.
3. Pushes it with Approve/Reject and stops, unless `agent.autonomy.auto_execute` has **both**
   `implement` and `jira-claim` **and** the ticket was created, and its summary, description,
   labels and components only ever edited, by accounts in the job's `trusted_authors`. Approving claims the ticket and
   implements it. The trusted-authors check matters because the implementation runs your build
   commands on files the model edits: without it, anyone who can file a matching ticket could get
   code run on your machine.
4. Otherwise claims it, implements it in the same confined worktree an approved ticket uses (it
   needs `exec.allowed_commands`), and opens a draft PR. An unattended run cannot read issue or PR
   text through `gh` and skips the QA follow-on; it pushes only through `scripts/confined-push.sh`. On failure the claim is rolled back and the
   draft is deleted, so a later pick starts fresh; if the rollback itself fails, the draft stays.
5. If the run finds the ticket's code lives in another project that has its own `implement-next`
   job for the same tracker, it hands the ticket off: the same item is re-run once in that
   project's worktree and sandbox, and that job's `after_pr` follows. The claim stays with the
   picking job. Only unattended runs hand off (an Approve tap approves the picking project's
   sandbox only), and the target job's `trusted_authors` must include every author the picking
   job trusts; otherwise the run fails as above.

`base_branch` (optional, any `implement-next` or `address-feedback` job) makes the job's runs branch
from, and open their PRs against, that remote branch instead of the repo's default branch, e.g. a
long-lived `prototype/...` branch. Absent, the default branch is used as before. If origin has no
such branch, or the job can no longer be found in config when the run starts, the run fails (claim
rolled back) rather than falling back to the default branch. An
Approve tap on the job's pick and a handoff into the job use it too; `confined-push.sh` refuses to
push it.

`adversary: codex` (optional, same jobs; default `agent`) runs the implementation's adversarial
pass through codex instead of the `adversarial-reviewer` agent. It needs codex delegation set up
(`agent.delegate`, see "Delegating to codex"). The run writes the material (ticket, criteria, its
candidate findings) to its scratchpad and calls `scripts/codex-adversary.sh`, which reviews the
worktree's HEAD against `origin/<base>` with `delegate.sh review`. If codex fails or times out
(25 minutes), the run falls back to the agent and records why.

Each rule's `jql` decides what is fetched; its `require` predicates are
re-checked against every fetched ticket, the first rule with an eligible ticket wins, and a ticket
already in the queue (including completed or rejected) is never picked. See the commented
`jira-autopilot` example in `config/engineer.example.yaml` for every predicate.

`slack` / `cr-qa` reviews and QAs other people's PRs on request. It watches `channel` (one channel ID, or a list of
them; each run takes the oldest eligible request across all of them and replies in its channel) for a
message starting with `CR/QA` (`trigger_prefix`) from a `trusted_slack_users` id that links one PR in the
project's `github.repos` and one Jira ticket, and has no emoji reactions yet. With
`require.statuses` set, a request is skipped (and retried on later runs) until its ticket is in one
of those statuses. It claims the request with 👀, then:

1. reviews the PR (`/code-review high` in a read-only model run with an acceptance-criteria check, a
   second read-only run that challenges the change adversarially, each capped at `budget_usd`,
   plus your `security.command` adapter); any Medium+ finding blocks. A finding that
   contradicts the ticket (see the AC guard under `after_pr`) doesn't block; the comment lists it;
2. QAs it: follows the ticket's written QA steps and runs the `.py`/`.sh` scripts attached to the
   ticket by `trusted_authors` (bash runs them, from a run plan the model writes). QA runs even
   when the review blocked, unless a finding is from the security adapter or `critical` (QA
   scripts can execute PR code); then the QA result goes on the ticket and into one changes-requested
   verdict, and the job stops. Otherwise a failure ⇒ a Jira comment, a QA-failed verdict and stop;
3. on a pass, comments a QA summary on the ticket, reacts `:approve:` and moves the ticket to
   `transition`, then posts the approved verdict.

Each verdict is posted as a PR comment and as a reply in the request's Slack thread.

It heals itself where it safely can. A transient failure before any verdict (Slack, GitHub or
Jira unavailable, a fetch, a review that could not complete, new commits pushed mid-run) leaves the
request to be retried 30 minutes later, up to 3 runs, without counting toward the job's
auto-pause; only then is the reason posted. The same PR requested again at the same commit (say,
in a second channel) gets a pointer to the verdict it already has instead of a second review. An
acceptance criterion about process, such as "the team approved the PR", is reported as one a
human must check ("QA could not run") rather than as a QA failure. When QA does not pass, its script logs are kept in
`state/cr-qa/<job>/`. To run a finished request again after fixing its cause, use
`/engineer-agent jobs requeue <project>.<id> <pr-url>`.

It needs the tiers `slack-react`, `slack-post`, `pr-comment`, `jira-comment`, `jira-transition` and
`security-review`. A ticket written or edited by anyone outside `trusted_authors` is skipped with a
comment before any model sees it.

```yaml
      - id: cr-qa
        integration: slack
        action: cr-qa
        every: 5m
        channel: C0123456789
        trusted_slack_users: [U0123ABCD]
        trusted_authors: ["5b10ac8d82e05b22cc7d4ef5"]
        transition: "Ready for Upload"
        require: { statuses: ["Code Review", "QA"] }   # optional
        security:
          command: ~/.local/share/engineer-agent/adapters/security-review/review.sh
        qa:
          script_runner: ~/.local/share/engineer-agent/adapters/main/qa-php.sh   # optional
```

`qa.script_runner` (optional, absolute or `~/` path) is for projects whose scripts can't run on the
host, such as PHP in a container. Each QA script is then run as `<runner> <script>` from the
directory the plan picks, and the runner must also be in `exec.allowed_commands`. With QA scripts,
the PR worktree is prepared with `exec.worktree_setup` first.

`qa.script_runners` (instead of `script_runner`) configures several runners when scripts need
different environments, for example the unit-test image and a local stack with a database:

```yaml
        qa:
          timeout: 30m                       # per script, including the runner's own setup
          script_runners:
            default: { command: ~/.local/share/engineer-agent/adapters/main/qa-php.sh,
                       description: "php in the unit-test image; no database, no app bootstrap" }
            stack:   { command: ~/.local/share/engineer-agent/adapters/main/qa-php-stack.sh,
                       description: "php in the cloud-agent stack on a fresh database; full app",
                       lock: cloud-agent, lock_timeout: 20m }
```

The plan run reads each script and picks a runner by its `description`; bash runs only a configured
runner, and every runner command must be in `exec.allowed_commands`. `lock` names a machine-wide
resource the runner needs alone (held while its script runs; `lock_timeout` defaults to 20m). A
pick that names no configured runner, or a lock still held when the wait ends, is "QA could not
run". Give pr-pipeline's `after_pr.qa.server` (or `browser`) the same `lock` when it serves the same
stack. Without a `lock`, pr-pipeline serves under a per-port lock and stops with `port in use` if
something already listens on the URL's port; the served app's whole process group is stopped
afterwards.

A runner can set up its environment before each script with `prepare` (absolute or `~/` path), for
example to seed a test company into the fresh database. Bash runs it under the runner's `lock`,
from the script's directory, with the script's minimal environment and `qa.timeout`. It prints
`NAME=value` lines; bash passes a line to the runner command only when `NAME` is listed in the
runner's `exports`, and ignores the rest. Export only non-secret fixture data such as a company ID
or host; the runner command forwards the variables to the script (for example `docker compose exec
-e NAME`). A failed or timed-out `prepare` means the script is not run ("QA could not run").

```yaml
            stack:   { command: ~/.local/share/engineer-agent/adapters/main/qa-php-stack.sh,
                       prepare: ~/.local/share/engineer-agent/adapters/main/qa-php-stack-prepare.sh,
                       exports: [APP_HOST, TEST_COMPANY_ID], lock: cloud-agent }
```

GitHub `implement-next` (`integration: github-issues`) does the same for GitHub issues. Differences:

- Each rule has a GitHub issue-search `query` instead of `jql` (`is:issue is:open` is appended, plus
  a `repo:` for each `github.repos` unless the query names a repo, org or user). An issue outside the
  project's `github.repos` is never picked.
- Predicates: `assignee`, `labels_any`/`labels_none`, `milestones`, `issue_types`,
  `project_statuses`, `min_age`/`min_quiet`, `no_open_blockers` (open "blocked by" dependencies),
  `no_linked_pr` (closing PR, linked branch or open referencing PR), `has_acceptance_criteria`,
  `min_body_chars`, `title_prefixes` (the title starts with one of them, case-insensitively; search
  is fuzzy, so use this when the query matches on title text). See the commented `gh-autopilot`
  example.
- "Status" means the issue's single-select field on a Projects (v2) `board` (owner, number,
  `status_field`, default `Status`). An archived board item counts as not on the board. With
  `project_statuses`, only issues the board reports in those statuses are fetched in full and
  evaluated; if none are, the search is skipped. `claim.project_status` adds the issue to the board if needed and
  moves it; `on_fail.project_status` moves it back if nobody has moved it since. The `gh` token needs
  the `project` scope for this.
- The unattended tier is `github-claim`, and `trusted_authors` are GitHub logins: the issue's author
  and every editor of its title, body or labels. A bot that labels issues (`github-actions`) counts.
  An issue with more than 100 edits is treated as untrusted.
- The issue's comments go into the item's `## Comments` section, but only those written and edited
  solely by `trusted_authors`. Other comments are counted, not shown, and don't force Approve.
- An issue whose title might be an investigation (a leading `Investigate`, `Research`, …) is skipped
  rather than guessed; queue it with `add-ticket --implement` if it is code work.

GitHub `address-feedback` (`integration: github-issues`, `action: address-feedback`) runs the same
way for an issue that was implemented, closed, then **reopened with feedback comments**. Every rule
needs `require.reopened_with_feedback: true` (the latest reopen has no close after it and at least
one comment was posted since the close it undid, which includes "Reopen with comment"); the other predicates except `no_linked_pr` still apply. Differences:

- Each reopen is picked once (the item's `source_id` is `owner/repo#N@reopen-<epoch>`). Once that
  run has completed, a newer comment by a `trusted_authors` login on the still-open issue is picked
  as another round (`…@reopen-<epoch>-c<epoch>`), with only the new comments as feedback. Any such
  comment counts, even a "thanks", so set `require.min_quiet` or a low `daily_cap` if that is noisy.
  A rejected item stays rejected until the next reopen.
- The comments since that close go into the item's `## Feedback` section (earlier ones go under
  `## Comments`), and for an unattended run
  the reopener and every author and editor of those comments must be in `trusted_authors`.
- If the original PR is still open (same repo, not a fork, branch under `agent.branch_prefix`, and
  every push to that branch was yours per the repository activity API) the fix is pushed to its
  branch; otherwise a new `<prefix>/issue-N-<slug>-feedback-<epoch>` branch (plus `-c<epoch>` for a later round)
  and draft PR referencing the original. Both paths require PR verification before `after_pr`.
- Use `assignee: any` and `on_fail.unassign: false`; see the commented `gh-feedback` example.

### Optional GitHub workflow controls

All controls below default to off. Set environment variables in the services that
run the jobs, then restart them. Keep the scheduler and approval listener settings
consistent. History, capacity and budget accounting require Python 3.9+ with SQLite.

| Setting | Effect |
|---|---|
| `EA_WORKFLOW_HISTORY=1` | [Record picks, approvals and PR outcomes](docs/architecture/workflow-store.md#github-observation-mode) for the [pilot report](docs/architecture/workflow-pilot.md). History grants no permissions. |
| `EA_WORKFLOW_CAPACITY=1` | [Reserve project and job slots, branches and browser devices](docs/architecture/workflow-store.md#github-capacity-reservations). Drain workers before switching modes. |
| `EA_WORKFLOW_RECONCILE=1` | Requires capacity mode. [Recheck interrupted work](docs/architecture/workflow-store.md#github-reconciliation) before new picks. Inspect held attempts manually. |
| `EA_WORKFLOW_READINESS=1` | For GitHub `implement-next` only, check [structured fields in the trusted issue body](docs/architecture/scheduled-jobs.md#optional-structured-readiness) before queueing. Review deferred decisions in `state/readiness/`. |
| `EA_WORKFLOW_BUDGET` | [Reserve model spend](docs/architecture/workflow-spend.md) across attempts and handoffs. Set the same value in the shell running `/engineer-agent jobs workflows` to see spend and remaining allowances. |

For example, `export EA_WORKFLOW_BUDGET='{"workflow":"30","project":"60","global":"100"}'`
caps each issue at $30 across attempts, each project at $60 per UTC day and all projects
sharing the ledger at $100 per UTC day. Use `{}` for tracking alone. Per-call limits
still apply. Missing usage keeps the full reservation charged.

### Headless prerequisites

A GitHub implementation or feedback job can set `capability_probes: [check-signing, check-assets, check-dependencies]`.
Use trusted, read-only executables on the service PATH already in the project's
`exec.allowed_commands`. Each runs without arguments or stdin from the project
directory for up to 15 seconds. Probe noninteractive key availability, local
staged files or read access to dependency metadata without signing, importing
or updating anything. Output is discarded. Exit 0 means ready, 1 means missing
and other exits mean the probe could not establish readiness. The next poll
checks again. Pending approvals recheck before claiming.

### GitHub autopilot claim checks

Before either GitHub job claims an issue, it reruns the rule query and checks current eligibility,
including the board status and any blocker or linked PR rules. This also applies when you tap
Approve. The job uses `shasum -a 256` to compare the issue text, comments, edit history and
feedback target with the original pick. Changed content, a different reopen, or a missing
fingerprint (including a draft from before this check) invalidates the pick. The job logs why,
discards the stale draft and leaves GitHub untouched. A later pick goes through the usual
approval rules again. A failed GitHub read counts as a job error.

### GitHub autopilot completion

For GitHub `implement-next` and `address-feedback`, whether unattended or approved by phone,
the controller checks GitHub before marking the queue item complete. The worktree must be clean
with a new HEAD on the expected branch. Exactly one open PR must match the repository, branch,
base and commit SHA. A new PR needs `Closes: owner/repo#123` on its own line in the body, using
the actual issue reference. A feedback run reusing a PR must update the selected PR number.

If the run leaves partial work or the controller can't verify the PR, it keeps the claim, draft
and worktree and blocks further Approve taps. Read `state/pr-pipeline/<item>/needs-reconciliation`
for the worktree path and check the run log for the reason. Compare the local changes and HEAD
with the PR on GitHub before resolving the item manually. A clean, unchanged run with no
completion report can still roll back.

### Blocked GitHub work

Before making changes, a worker can report clarification, dependency,
manual work or apparently satisfied feedback in its scratch blocked.json.
The controller checks the checkout, remote branch snapshot and ownership
before releasing. Ambiguity retains the work for reconciliation.
Workflow status shows the requested input even with history disabled.
Treat the explanation as untrusted data.

A matching job and issue waits for changed issue content, trusted comments,
reopen history or queried prerequisites. To resume manually after resolving
a blocker, move its file out of `state/blocked/` between polls. If interrupted
during release, inspect assignment and board state before clearing the draft.

### After the PR (`after_pr`, either tracker)

Once the queue item is complete, `scripts/pr-pipeline.sh` runs detached. For GitHub autopilot,
it rechecks the PR identity and starts on the verified commit.

1. With `security` and the `security-review` tier, runs your security review adapter
   (`security.command`, see below) on the PR. Every finding the PR **introduced** (any finding on a
   changed file, whatever the adapter says, or one it marks `introduced: true`) goes to a confined
   fix run, whatever its severity, then the review runs again, up to `security.fix_attempts`
   (default 1) rounds. `security.review_last_fix: false` skips the re-review after the last fix
   attempt, so that fix goes on to CI unreviewed. **AC guard:** a finding whose fix would undo
   something the ticket explicitly requires is not fixed; a small read-only judge run names it,
   and it is skipped only if the judge quotes one whole requirement (a list item, paragraph or
   complete sentence) word for word from the ticket text the autopilot recorded at pick time (only
   after the trusted-author check passed), and the finding is `medium` or `low`. Skipped findings are listed in the QA comment. Without that ticket text (an Approve
   pick), or on any unusable verdict, every finding is fixed as before. Other findings are skipped and counted in the
   QA comment. **Declines:** the fix run may decline a finding it judges a false positive or out of
   scope (say, deferred to another ticket) by listing its title and a reason in a decline file
   instead of changing the code. A declined finding (matched on title and file) is left out of
   later rounds and listed in the QA comment, and a fix run that declines every finding needs no
   push. Anything introduced that survives undeclined, a fix run that pushes nothing and leaves a
   finding undeclined, an auth failure, or a head that moved during a review stops the pipeline.

   The plugin ships no reviewer. `security.command` is an executable you supply (absolute or `~/`
   path) that wraps your team's tool: it is called as `<cmd> <owner/repo> <pr-number> <outdir>`,
   must write `<outdir>/report.md` and `<outdir>/findings.json` (a JSON array of `{title, severity,
   file, cwe?, impact?, evidence?, remediation?, introduced?}`; `file` may carry `:line`), and exits
   0 on success, 3 when it needs you to log in, anything else on error.
2. Waits for CI on the PR head (`ci.timeout`, default 30m). On failure it hands the failed steps'
   logs to up to `ci.fix_attempts` (default 1, max 3) confined fix runs: the same build allowlist and
   `confined-push.sh` as the implementation, no `gh`. A fix counts only if the remote branch moved.
   When every failed check exposes no log to `gh` (a commit status with no description), the
   pipeline stops for you instead, since fix runs there only guessed; `ci.logless: fix` restores
   the fix run.
   If the head conflicts with `origin/<base>`, the pipeline starts that merge in the fix run's
   worktree first, and the run resolves the conflicts and commits the merge before fixing anything else.
   Security and CI must pass on the **same** head: a CI fix is reviewed again, a security fix goes
   through CI again.
   **Contract checks:** once CI is green, each `projects.<slug>.contract_checks` entry whose
   `paths` globs match a file the branch changes runs from a worktree of that head: bash runs its
   `command` (config, never model text) under `env -i` with its `timeout`. Use it for a cross-repo
   contract, so the change is checked against the consumer's validator on its latest main rather
   than against this repo's own output. A failing check is handled like a failed CI check (its
   output goes to the fix run, sharing `ci.fix_attempts`); a timeout or exit 126/127 stops the
   pipeline. Results go in the decision log and the QA comment.
3. With `browser`, serves the final head from a fresh worktree (`setup`, then `serve` in the
   background, until `url` answers within `ready_timeout`; both under `env -i` with only `PATH`,
   `HOME`, `USER`, `LANG`, `TMPDIR` and `SSL_CERT_FILE`, so put any other variable the app needs
   in the command) and runs a read-only Claude in Chrome
   session against it. It passes only on a final `VERDICT: pass <nonce>` line carrying the nonce
   minted for that run. `url` must be `http://localhost[:port]`, and a `navigate` off its origin
   fails the test. `chrome_device` pins a dedicated Chrome and also allows `javascript_tool` (to
   measure computed styles). The report is kept in `state/pr-pipeline/<item>/browser-report.md`.
   A `fail` verdict gets up to `browser.fix_attempts` (default 1, max 3) confined fix runs, each
   handed that round's report (`browser-failure-<n>.md`). A fix's new head goes back through step 2,
   with its own CI fix attempts, then the browser test runs again. A fix that pushes nothing stops.
   With `browser.on_failed: { ticket_comment: true }` and the `ticket-comment` tier, bash comments on
   the GitHub issue or Jira ticket before that final stop: the reason, the report (links stripped, in
   a literal block) and a question on how to proceed. One comment per PR head; environment failures
   post none. Since its report can be published, such a browser run reads only the worktree, the ticket,
   the diff and the absolute paths in `browser.read_files` (list any file `instructions` names). Replies are not read, but a project with an `address-feedback` job picks up a comment
   left when the issue is closed and reopened.
   A `VERDICT: env <nonce>` marks a failure outside the branch, such as a backing API answering
   500. It never passes and never gets a fix run. With `browser.heal` (a config command such as
   `docker restart api`, run from the project path under the same `env -i` and the serving lock,
   timeout `heal_timeout`, default 10m), bash runs it once per pipeline and retests the same head;
   the report is kept as `browser-env-1.md`. Without `heal`, or when the retest is `env` again,
   the pipeline stops.
4. With `qa` and the `qa-publish` tier, a confined run writes a QA plan from the ticket text
   implement-next recorded after its trust check (falling back to the queue item; the ticket is never re-fetched) and the diff. It can read only its
   worktree, that item and the diff bash wrote, and write only the plan. Its scripted tests are a JSON list of HTTP checks
   that bash runs with curl against `qa.server` (else the `browser` server; never model-written
   shell); without a server they are "not executed", and a plan with none says so. A configured
   server that does not come up (a failed `setup`, a `serve` that never answers, a held lock) stops
   the pipeline after the plan is published, with the PR left in draft. `qa.unit.command`
   adds unit tests: the run may also write test files under `ea_qa/` in its worktree, and bash runs
   `<command> ea_qa` there (timeout `qa.unit.timeout`, default 10m) with an env holding only `PATH`,
   `HOME`, `USER`, `LANG` and `TMPDIR`. This executes model-written code, so it is opt-in; a failure
   stops like a failed check. `qa.repl.command` adds REPL scripts a reviewer can rerun: the run
   may write up to 10 files `ea_repl/repl-<N>.txt`, and bash pipes each on stdin to `<command>` in
   the worktree (timeout `qa.repl.timeout` per script, default 5m) with the same env. A script
   passes when it exits 0, prints no `FAIL:` line and prints at least one `PASS:` line; one over 64 KiB or naming a web address is
   refused. Each checked script is published verbatim in the Slite note with how to rerun it (when
   `<command>` is an engineer-agent adapter, the note points at the project command the script's
   opening comment names instead, since a reviewer has no adapters); a
   failure or refusal stops like a failed check. `qa.script.enabled: true` (needs a server) adds a QA script: the plan
   also holds a self-contained bash script that exercises every acceptance criterion the running app
   reaches, including behavior behind endpoints the diff does not change and multi-request flows
   (create, then publish, then read back). Bash runs it from the worktree while the branch is served
   (timeout `qa.script.timeout`, default 10m), with the same scrubbed env plus `QA_BASE_URL`, after
   the auth headers are deleted; the script signs in itself. A script over 64 KiB or naming any web
   address but the served URL, written as the default in `${QA_BASE_URL:-<url>}`, is refused. A QA or REPL script naming
   engineer-agent's runtime (`~/.local/share/engineer-agent`, the resolved agent dir, `adapters/`, `${CLAUDE_PLUGIN_ROOT}`) is
   refused too: whoever reruns it has no engineer-agent, so published scripts must be self-contained; such paths in the
   rest of the note and comments are redacted. The script is published verbatim in the Slite note and,
   for Jira and only when it passed, attached to the ticket as `qa-<KEY>.sh` (where `cr-qa` picks up QA scripts); its
   output stays in `state/pr-pipeline/<item>/qa/script.out`. A failed or refused script, or one
   that exits 0 with no `PASS:` line, stops like a failed check. This also executes model-written code, so it is opt-in. `qa.server` takes the same `setup`, `serve`,
   `url`, `ready_timeout` keys plus `setup_timeout` and `insecure`; its `url` host is pinned to
   127.0.0.1. `qa.auth.<name>: <adapter>` lets a check carry `"auth": "<name>"`: bash runs
   `<adapter> <base-url>`, which prints `Name: value` header lines, and sends them from a private
   file. `qa.instructions` adds project guidance to the QA prompt, such as the exact steps a
   self-contained script takes to sign in. Manual items are listed and skipped. With `qa.document: true` the
   plan goes to Slite under `projects.<slug>.qa.document_parent`. Bash then posts one comment (QA
   summary with links stripped, check counts, skipped checks, the Slite link) on the PR and, for
   Jira, on the ticket. A failed check stops after publishing.
5. If `$EA_AGENT_DIR/acceptance/<slug>.json` exists, [check acceptance evidence](docs/architecture/acceptance.md)
   with Python 3. The policy maps project or changed-path criteria to CI, named contracts,
   browser exploration, QA or manual review. Missing required evidence or a changed head
   stops promotion. Inspect `state/pr-pipeline/<item>/evidence/<full-head>/report.json`.
6. With `mark_ready: true` and `pr-ready` in `agent.autonomy.auto_execute`, marks the PR ready for
   review (which requests reviews). Without the tier it pushes that the PR passed and leaves it draft.
   A `security` or `qa` block whose tier is missing also leaves it draft, with a push. So does an
   implementation whose last `## Implementation Result` reports `**Status:** partial`.
7. After ready: `transition` (Jira jobs, `jira-transition` tier) moves the ticket by status or
   transition name, and `announce.channel` (one of the project's `slack.channels`, `slack-post` tier)
   posts `CR+QA: <PR urls> <ticket url>`: this PR first, then any other open, non-fork PR in
   `github.repos` whose title or branch names the Jira key. Both texts are built by bash. A failure here pushes;
   the PR is already in review.

Any stop (CI still red, no checks, browser fail or no verdict, a security finding left, a QA
failure, `max_runtime` exceeded, default 2h) pushes once, urgently, and leaves the PR in draft. The
issue stays claimed: its PR exists. Push a fix to the branch and the pipeline starts again from the
top on the job's next tick, even when the job's guards block a new pick. By default it waits for a new push and stops watching once the branch is deleted.
With [GitHub reconciliation](docs/architecture/workflow-store.md#github-reconciliation),
eligible transient failures can retry on the same head up to three times. Only pushes made by
the `gh` user resume it, judged by who pushed, not by commit authors. If anyone else has pushed
since the stop, you get one urgent push with the command to run the pipeline yourself.

Claiming a Jira ticket (assign to you, transition by status name) needs either a human Approve or
`jira-claim` in `agent.autonomy.auto_execute`. The ticket is re-read before and after the assignment,
and the run backs off if someone else got there first. On a failed implementation, `on_fail` undoes only
what the run itself changed, and only if nobody has changed it since. A successful rollback also deletes the
draft; if the rollback fails, you get an urgent push and the draft stays.

How it behaves:

- **Each job is isolated.** It has its own lock, a wall-clock timeout (`EA_JOB_MAX_SECONDS`,
  default 3600) that kills its whole process tree, its own receipt at
  `state/jobs/<project>.<id>.receipt`, and its own state file (`state/jobs/<project>.<id>.state.yaml`),
  so no two jobs share a cutoff. Anything two jobs both find is deduplicated by the queue.
- **Failures are loud once, then pause.** The first failed run pushes one alert. After
  `guards.pause_after_failures` failures in a row (default 3) the job pauses itself and pushes once
  more. That pause expires after `guards.auto_resume_after_hours` (default 24, `0` = never); the
  streak is kept, so a retry that fails pauses it again at once. Resume it sooner with
  `/engineer-agent jobs resume <project>.<id>`. A manual `jobs pause` never expires. While it is paused, `status`
  shows its source as UNCOVERED if no other watch job covers it.
- **One drafter at a time.** Every job's drafting run shares `state/drafting.lock`.
  If another is running, drafting is deferred (`drafting: deferred` in the receipt) and the next tick retries.
- **The tick also keeps the queue healthy.** At most every `EA_HYGIENE_EVERY` (default `15m`) it
  moves finished drafts out of `incoming/`, resolves mechanical duplicates, and pushes once about
  duplicates that need a decision (`scripts/queue-hygiene.sh`). It skips while a drafter holds
  `state/drafting.lock` and retries next tick. Not run by `/engineer-agent jobs run`.
- **Invalid entries are reported, not run.** `/engineer-agent jobs` shows the reason.

### Browser smoke checks

Set optional commands under `after_pr.browser.smoke` in trusted job configuration.

```yaml
smoke:
  dependency: /opt/qa/check-local-api
  device: /opt/qa/check-selected-browser
  login: /opt/qa/check-seeded-login
```

After the server responds, each helper gets 30 seconds in the served worktree
under the server lock, with the scrubbed serve environment plus
`EA_BROWSER_URL` and `EA_CHROME_DEVICE`. Have the device helper select and
verify that device and the login helper authenticate an isolated seed user.
Exit nonzero to block exploration. The controller tears down and retries setup
once, then defers without a product fix. Only the commit, stage and outcome
are appended to the pipeline's smoke.log. Helper output is discarded.

### Browser fixtures

For isolated test data, set all three trusted commands in `after_pr.browser.fixtures`.

```yaml
fixtures:
  probe: /opt/qa/check-fresh-users
  setup: /opt/qa/seed-two-users
  cleanup: /opt/qa/remove-test-users
```

On missing coverage the pipeline retries once on the same head. Probe exits
zero if the scenario is available. Otherwise setup must seed deterministic
local data scoped to `EA_FIXTURE_ID` and the second probe must pass. Cleanup
runs even after partial setup. Helpers inherit the scrubbed server environment
and `EA_BROWSER_URL`, have 60 seconds each and run under the server lock.
Use idempotent helpers that refuse non-test databases.

These helpers run only after an attempt reports missing coverage. For data every
attempt needs, load it from `browser.setup`, which runs in the branch's worktree
before the first one. The implement-ticket skill has each run add the seeds or
fixtures its acceptance criteria need, following the convention in the target
repo's CLAUDE.md, so have `browser.setup` load that location too.

Each attempt writes ordered criterion outcomes under `coverage/<full SHA>/`.
Only observed failures enter repair. Missing fixtures or untested criteria
block readiness without posting a defect. A `deferred` criterion, one whose own
text needs a deployed environment ("QA on edge"), does not block as long as
another criterion passed. Once the PR is marked ready, a PR comment lists the
deferred criteria by position in the ticket, and the push names them too. Legacy reports without structured
criteria retain their verdict unless they explicitly report missing data.

### Checkout failures

A single failed Actions checkout with a transport error prompts a manual
rerun. To authorize one automatic job rerun per pipeline head, set
`after_pr.rerun_checkout: true` and grant Actions write access to the
service account. GitHub must link the run to the PR and head. An intent
file survives process interruption. If submission is uncertain, check
Actions before manually rerunning. A newer completed attempt and a green
check rollup on the same head are required before promotion.

## Delegating to codex

`scripts/delegate.sh` sends work to the OpenAI `codex` CLI and supervises the run: read-only
one-off requests (`ask`, `review`) and spec-driven tasks (`task`) that end as a verified local
commit. It is outside the queue and posts nothing; only `publish`, which you run, pushes a task's
branch, through `confined-push.sh`. A slash command comes in a later phase (see
[external-agents.md](docs/architecture/external-agents.md)).

```bash
scripts/delegate.sh setup                                  # render CODEX_HOME, run preflight
CODEX_HOME=~/.local/share/engineer-agent/delegate/codex-home codex login --device-auth
scripts/delegate.sh ask --project my-api "Where are retries configured?"
scripts/delegate.sh ask --session api "And their limits?"  # resumes the same codex thread
scripts/delegate.sh review --project my-api                # against origin/HEAD; or --base/--commit/--uncommitted
scripts/delegate.sh task --project my-api --spec spec.md --accept 'make test' --detach
scripts/delegate.sh wait --timeout 540 <job-id>            # 0 done, 4 blocked (questions on stdout)
scripts/delegate.sh reply <job-id> "Use the v2 endpoint."  # resumes the blocked task's thread
scripts/delegate.sh resume|cancel|publish|discard <job-id>
scripts/delegate.sh status|result|log <job-id>
scripts/delegate.sh list [--active]
scripts/delegate.sh sweep                                  # interrupted runners, retention (also run by the jobs tick)
```

A task runs in a fresh worktree on `<agent.branch_prefix>/<job-id>` from `origin/<base>`
(`--base`, default the remote's default branch), after `exec.worktree_setup`. Codex edits files in
a workspace-write sandbox limited to that worktree, with no network; bash owns git. When codex
reports the work done, bash stages the changed files (never untracked build artifacts such as
`__pycache__/`), runs `exec.validate` and each `--accept` command inside `codex sandbox` (no
network, writes only in the worktree and `/tmp`; `agent.delegate.task.verify_sandbox: false` for
checks that need Docker or the network), and commits only if every check exits 0. A failure is
sent back to the same codex thread, up to `task.max_attempts` times. `--detach` returns at once;
a detached task pushes once (no model text) when it finishes, blocks, or its runner dies.
Review the branch before `publish`: codex could read anything your user can.

Enable it with `agent.delegate.engines.codex.enabled: true` and a pinned `model` (see
`config/engineer.example.yaml`). Codex runs with its own `CODEX_HOME`, logged in with your
ChatGPT plan, so your `~/.codex` config, AGENTS.md, MCP servers and skills never apply. Each run
gets a scrubbed environment (no GitHub, Slack, Jira or API keys), a read-only sandbox with no
network, approval policy `never`, and a stall watchdog. The read-only sandbox does not limit what
codex can **read**: anything your user can read may be sent to the model. Plan usage limits are
shared with your own codex use, so a limit hit ends the job `deferred` without retries, and
`daily_tokens` caps the total per UTC day. Turns codex reports no usage for (reviews always
report zeros) are charged `unreported_tokens` each.

Exit codes: 0 ok, 2 usage, 3 config/preflight/login, 4 blocked (codex's questions on stdout),
5 failed, 6 timeout, usage limit or token cap, 7 cancelled. Requires Python 3.9+ and git 2.25+.

## Push Notifications & Remote Approval

With an `agent.notify.ntfy` block configured, the agent pushes work to your phone and lets you approve it remotely. The whole loop runs over [ntfy](https://ntfy.sh) — no custom server.

**How it works:**

```
watch job → drafts item → notify.sh ──ntfy push (Approve / Reject / Open)──▶ 📱
                                                                              │ tap
            approval-listener.sh ◀── ntfy command_topic ◀── button POSTs ─────┘
                     │
                     └─▶ claude -p "/engineer-agent execute <item> <decision>" → posts the action
```

1. After each drafting run, every new draft is pushed to your `topic` with **Approve**, **Reject**, and **Open** buttons.
2. Tapping Approve/Reject POSTs a command (`approve|<item>` / `reject|<item>`) to your `command_topic`.
3. `scripts/approval-listener.sh` — a long-running service on your machine — reads the command topic and runs `/engineer-agent execute` headlessly to perform the action. It confirms each tap on your phone: a **receipt** notification ("📨 Received…") the instant the tap lands, then an **outcome** notification once the run finishes — "✅ Done…" on success or "⚠️ Failed…" if the item still needs a re-run. (Malformed or duplicate taps are ignored silently.)

   Approving a **ticket** or **ticket-investigation** starts a full session that takes minutes, and the listener handles one command at a time — so it reads no new taps until that run finishes. The receipt for those two types says so. A tap you send during the window is not lost: it waits in the notification stream and is picked up once the listener is free again.

**Install the listener** (after configuring `agent.notify.ntfy` and installing `jq`):

```bash
/path/to/engineer-agent/scripts/install-listener.sh
```

This registers a supervised service (`engineer-agent-listener`) that restarts on failure and survives reboots: a **systemd user service** on Linux (run `loginctl enable-linger $USER` so it keeps running while you're logged out) or a **launchd LaunchAgent** on macOS (starts at login, restarts on crash — no extra steps). On hosts with neither it falls back to a `nohup` background process. Logs go to `~/.local/share/engineer-agent/state/approval-listener.log`.

**After updating the plugin, re-run `install-listener.sh`** (or `systemctl --user restart engineer-agent-listener`) so the running service loads the new code — a supervised daemon keeps executing whatever it parsed at launch. As a backstop the listener also re-execs itself when its own file changes, at the next stream reconnect.

**Taps stopped working but pushes still arrive?** The listener treats a silent stream as dead and reconnects, because a connection that drops without closing cleanly (laptop sleep, a dropped NAT mapping) would otherwise leave it waiting forever — buttons on your phone would still look live while nothing acted on them. The stream is abandoned after `EA_NTFY_STALL_TIMEOUT` seconds of total silence (default 300; ntfy sends a keepalive about every 45s) and torn down and reopened every `EA_NTFY_STREAM_MAX_TIME` seconds regardless (default 3600). Reconnects are harmless — replayed messages are deduped via `state/ntfy-seen.yaml`. To check the listener is genuinely alive, look for a recent `stream closed; reconnecting` line in `state/approval-listener.log`: the process being up is not evidence that it is reading.

**Supervising the installed copy instead of a checkout.** By default the service runs the
`approval-listener.sh` belonging to the checkout you ran the installer from. If you use the
marketplace install (`/plugin install engineer-agent`), pass `EA_LISTENER_FROM_CACHE=1` so the
service runs the *installed* copy instead and resolves the same plugin root your interactive
sessions do:

```bash
EA_LISTENER_FROM_CACHE=1 /path/to/engineer-agent/scripts/install-listener.sh
```

Because the install cache is versioned and keeps old versions, the service can't name a version
directly — it would silently keep running that one after your next `/plugin update`. Instead the
installer generates a stable launcher at `~/.local/bin/engineer-agent-listener` that picks the
highest installed version each time it starts. So after a `/plugin update`, **restart the service**
(`launchctl kickstart -k gui/$UID/engineer-agent-listener` on macOS, `systemctl --user restart
engineer-agent-listener` on Linux) to move onto the new version.

By default the listener caps each headless approval at **$2.00**, **$8.00** for `ticket` items (which run a full implementation), or **$3.00** for `ticket-investigation` items (a read-only research session). Tune via the `EA_EXECUTE_BUDGET_USD` / `EA_TICKET_BUDGET_USD` / `EA_INVESTIGATE_BUDGET_USD` environment variables — note these are *not* baked into the service definition the way `CLAUDE_BIN` is, so a supervised listener ignores them. The best-effort QA generation that follows a ticket (below) is a separate run with its own **$2.00** cap, tunable via `EA_QA_BUDGET_USD`.

**Approving a `ticket` from your phone** is special: the approval runs the whole `implement-ticket` coding session (branch → inline iterative implementation → self-review of the diff → draft PR) unattended, so it gets its own confined **sandbox** instead of the read/post one every other type uses. The dispatch is the same shared `execute-item` skill as everywhere else — only the sandbox around it differs:

- The listener runs the session in an isolated **git worktree** so your checkout stays untouched. It removes the worktree when the run finishes unless [GitHub autopilot completion](#github-autopilot-completion) requires manual reconciliation. The branch and draft PR persist.
- The build/test commands that session may run come from a per-project allowlist, **`projects.<slug>.exec.allowed_commands`** — each becomes a `Bash(<cmd> *)` permission (e.g. `["bin/rails", "bin/rspec", "bin/srb", "bundle"]` for a Rails repo). This is the security boundary for code driven off issue text, so keep it to build/test tools only.
- A fresh worktree has only tracked files — no `vendor/`, `node_modules/` or generated files — so the project's checks often cannot run in it. **`exec.worktree_setup`** is a shell string the listener runs (plain bash, before the session, `EA_PROJECT_PATH` = your checkout) to provide them, e.g. `cp -Rc "$EA_PROJECT_PATH/vendor" vendor`. **`exec.validate`** is the one check command the session must run green on its final commit to report the work `complete`; otherwise it reports `partial`. When the host has no runtime for the repo, point `validate` at a script that runs the checks in Docker with the worktree mounted (not `docker compose exec` into a running container — that tests your checkout, not the run's). Both also apply to `after_pr` CI fix runs.
- The worktree uses the job's configured `base_branch` or, by default, the remote's default branch (`git ls-remote --symref origin HEAD`). Only `origin/<base>` is checked out.
- **Deny-by-default:** a project with no `exec.allowed_commands` has remote ticket approval *refused* — you get a `⚠️ Failed` push telling you to configure it, and you implement the ticket interactively instead. Nothing runs unconfined. (The interactive terminal path never consults this list — you're present to approve.)
- **QA test plan (best-effort):** after the draft PR ships, and only if the project has a `qa.base_url` configured, the listener runs a *second, separate* confined session that drafts a `qa-test-plan` for the new branch (you get a 🧪 FYI push and review it in the terminal with `/engineer-agent review-queue qa`). It's decoupled — if QA generation fails or `qa` isn't configured, the ticket still reports ✅ Done; a shipped PR is never re-flagged as failed. That session's allowlist adds `curl` (to run the generated scripts) and a Jira read verb but drops the build commands — QA writes no code.

**Approving a Spike / Decision / Task from your phone** takes a third path — a confined **read-only** session, because its deliverable is a comment, not a PR:

- Same throwaway **git worktree** isolation, so findings are cited against a deterministic commit rather than whatever branch your checkout happens to be on.
- The allowlist is read-only: `Read`/`Grep`/`Glob`, enumerated read-only `git` verbs, `gh issue view`/`gh issue comment`, and the Jira comment verb. **No build commands, no `curl`, no `gh pr *`, no broad `Bash(git *)`** — nothing that could write code or open a PR.
- **No `exec.allowed_commands` needed.** An investigation runs no build commands, so it is never refused for lacking a build list — that deny-by-default rule applies to the code-writing path only.
- **Transition verbs follow config.** They're granted only when `investigation.on_complete_status` is set; otherwise they're absent from the allowlist entirely, so an injected "move this to Done" has nothing to call.
- **No QA afterwards** — QA tests a diff and there is none. That's structural (the QA step is only reachable from the implementation path), not a toggle.
- **You approve a plan, not the posted text.** This is the one place that's true, and it's the honest cost of doing the research at approval time. The comment target is validated in plain bash and pinned in the prompt, and the run refuses to start if the ticket key is malformed — but a comment is still model-authored prose derived from untrusted ticket text. Approve investigations from the terminal (`/engineer-agent review-queue investigation`) if you'd rather read the findings first.
- **It won't double-post.** A ticket comment is append-only, and the listener invites a retry when a run fails. So before launching it checks for an existing archive under `investigations/{key}-*.md`; if one exists, it completes the item without re-running rather than leaving a second document on the ticket.

Claude Code's `Bash()` permissions match on command prefix, not working directory, so this is defense-in-depth ("medium" isolation), not a hard jail — keep `allowed_commands` tight and treat your `command_topic` as a password (below). MCP permission rules are weaker still: they can't be scoped to arguments, so the Jira comment verb is a capability over every issue your token can reach, and the prompt pin is the only scoping there is.

As with cron, set `CLAUDE_BIN` to pick a specific Claude Code binary — e.g. `CLAUDE_BIN=/opt/claude/bin/claude scripts/install-listener.sh`. Since the supervised service does not inherit your shell environment, the installer bakes the install-time value into the systemd unit (`Environment=`) or launchd plist (`EnvironmentVariables`).

**Hands-free draft PRs:** with `agent.autonomy.auto_execute: ["draft-pr"]`, draft-PR creation after a ticket is implemented runs without an approval gate — a draft PR merges nothing and requests no review, and you still review it on GitHub. Every other action (Slack posts, PR approve/request-changes, issue creation, non-draft PRs) always requires explicit approval. `implement` and `jira-claim` / `github-claim` apply only to a Jira / GitHub `implement-next` scheduled job, `pr-ready` only to its `after_pr` pipeline, and `slack-react` adds status reactions to Slack messages, and `pr-comment` / `jira-comment` let the `cr-qa` job post its review and QA comments (see [Scheduled Jobs](#scheduled-jobs)).

### Turn-completion pushes

Implementing a ticket is a long, unattended session. By default you hear about it once — the ✅/⚠️ at the very end on the phone path, and nothing at all when you run `/engineer-agent:implement-ticket` yourself. Turn it around with:

```yaml
agent:
  notify:
    turn_completions: true    # requires the ntfy block above
```

Now every time the session finishes a turn you get an FYI — whether it finished, stalled, paused to ask you something, or died on an API error:

```
🔔 Turn 4 complete · ENG-412 (my-api)
Self-review found 2 Important issues; fixed both and re-ran tests. Opening draft PR.
```

- **It's a Claude Code hook** (`hooks/hooks.json` → `scripts/turn-notify-hook.sh`), not something the model chooses to send — so it still fires on the turns the model can't report on itself, like a budget abort or an API error (those arrive as an urgent 🛑).
- **Off by default**, deliberately: an interactive session is many turns, and the headless path already sends its own ✅/⚠️, so enabling this makes a remote ticket approval three pushes instead of two. Capped at 40 pushes per session, with one 🔕 at the boundary so the silence is explained.
- **Only `implement-ticket` sessions notify.** They're armed by typing `/engineer-agent:implement-ticket …`, or by the confined headless run; every other session in every other project stays silent, and the hook does no work at all in them.
- **Nothing in the push is tappable.** No Approve/Reject/Open buttons, and every URL in the excerpt is replaced with `(link)` — the excerpt is model text ultimately derived from untrusted ticket bodies, and a tappable link in a notification you're primed to trust is exactly the wrong thing to hand someone who's away from their desk.
- Set `EA_TURN_NOTIFY_ENABLED=0` in the listener's environment to keep the interactive pushes but silence the headless leg; `EA_TURN_NOTIFY_MAX` changes the cap.

**After enabling, run `/plugin update engineer-agent` or start a new session** — hook registrations are read at session start.

> **Security:** on public `ntfy.sh`, a topic name is effectively a password — anyone who knows your `command_topic` could trigger Slack posts or PR creation. Use long, random topic names, set an `auth_token`, and/or self-host ntfy via `server`. As defense in depth, the listener only accepts `approve`/`reject` decisions, only item ids matching a strict filename pattern, and only acts on items still sitting in `queue/drafts/`.

## Project Structure

### Plugin (this repo)
```
.claude-plugin/plugin.json     Plugin manifest
commands/
  setup.md                     /engineer-agent setup command
  add-project.md               /engineer-agent add-project command
  add-ticket.md                /engineer-agent add-ticket command
  review-queue.md              /engineer-agent review-queue command
  execute.md                   /engineer-agent execute command (headless approve/reject)
  status.md                    /engineer-agent status command
  refine-spec.md               /engineer-agent refine-spec command
  refine-ticket.md             /engineer-agent refine-ticket command
  create-design-doc.md         /engineer-agent create-design-doc command
  create-tickets.md            /engineer-agent create-tickets command
  qa.md                        /engineer-agent qa command
  vet-feedback.md              /engineer-agent vet-feedback command (interactive)
scripts/
  ea-config.sh                 Normalizes engineer.yaml to a flat, greppable view
  poll-github-issues.sh        Deterministic GitHub Issues collector
  poll-github-prs.sh           Deterministic GitHub PR collector
  queue-status.sh              Queue counts / per-source last-checked / job health
  queue-list.sh                Sorted review-queue table
  uat-audit-scope.sh           Which expanded tickets uat-plan --audit audits (drops cancelled / non-build)
  draft-lint.sh                Flags AI-writing tells in a draft's postable text (review-queue)
  pr-feedback.sh               Lists a PR's open reviewer comments (vet-feedback; read-only)
  queue-dedup-check.sh         Asserts (and with --heal, resolves) the one-item-per-(type, source_id) invariant
  queue-heal-stranded.sh       Moves finished drafts out of incoming/, where no approval path can see them
  queue-hygiene.sh             Runs both heals under drafting.lock; pushes once per unresolved duplicate set
  jobs-default-watch.sh        Prints default watch-job entries for a project's unwatched sources (add-project)
  lib-*.sh                     Shared libraries (yaml, time, queue, routing, ticket-kind, state)
tests/
  run-all.sh                   Runs every test suite
skills/
  review-pr/SKILL.md           PR review generation
  answer-slack/SKILL.md        Slack answer drafting
  implement-ticket/SKILL.md    Ticket implementation
  investigate-ticket/SKILL.md  Spike/Decision investigation -> findings comment (read-only)
  review-doc/SKILL.md          Document review
  refine-spec/SKILL.md         Spec analysis and questions
  refine-ticket/SKILL.md       Ticket refinement and sizing
  create-design-doc/SKILL.md   Design doc generation
  create-tickets/SKILL.md      Ticket breakdown from design doc
  generate-qa/SKILL.md         QA test plan generation
  vet-feedback/SKILL.md        Review-feedback vetting, fixes and thread replies (interactive)
  technical-writing/           Technical document writing and rewrites (SKILL.md, examples.md)
  execute-item/SKILL.md        Shared approve/reject action logic (terminal + remote)
agents/
  adversarial-reviewer.md      Read-only challenger used by every review
  uat-auditor.md               Read-only AC-to-check mapper for uat-plan --audit
references/
  adversarial-review.md        When reviews dispatch it and how challenges are resolved
  routing-ladder.md            Shared ticket→project routing logic (collectors, jobs-draft, add-ticket)
  ticket-kind.md               Shared code-work vs investigation logic (same callers + review-queue)
  drafting.md                  How to draft each item type; ticket plan templates (jobs-draft, add-ticket)
  queue-reconciliation.md      Shared skip/update/create rule every poller follows
  epistemics.md                Confidence tiers for evidence-based answers (answer-slack, investigate-ticket)
  writing-style.md             Style rules for posted text (drafting skills, draft-lint.sh)
hooks/
  hooks.json                   Claude Code hook registrations (turn-completion pushes)
scripts/
  jobs-tick.sh                 Scheduled-jobs dispatcher (every 60s)
  install-jobs.sh              Installs the scheduled-jobs dispatcher
  migrate-poll-to-jobs.sh      Replaces the global poll with per-project watch jobs (dry run unless --apply)
  jobs-ctl.sh                  List, preview and control jobs, show workflow status
  jobs-draft.sh                Drafting run for a job's collected items
  job-watch.sh                 <integration>/watch job collector (github, github-issues, jira, slite, slack)
  job-slack-cr-qa.sh           slack/cr-qa job: review + QA a requested PR
  job-github-pr-watch.sh       github/pr-watch job: push once on CI failing/stuck or new review on pipeline PRs
  lib-cr-qa.sh                 cr-qa request parsing, review, QA and comment helpers
  lib-review.sh                Review helpers shared by pr-pipeline.sh, implement-next and cr-qa
  lib-decision-log.sh          Append-only decisions.tsv for autopilot runs, copied into the completed item
  slack-event.sh               Slack status reactions + watched-thread registry for a queue item
  lib-jobs.sh                  Job config validation, due/window checks, per-job state
  lib-assign-rules.sh          Jira implement-next rules: validation, predicates, first-match selection
  lib-jira-api.sh              Jira REST helpers (credential on curl stdin)
  jira-claim.sh                Claim / release a Jira ticket for implement-next
  job-jira-implement-next.sh   The implement-next job handler
  lib-gh-assign-rules.sh       GitHub implement-next rules: validation, predicates, selection, trust check
  gh-claim.sh                  Claim / release a GitHub issue (assignee + Projects board status)
  job-github-pr-rebase.sh      github/pr-rebase job: rebase your conflicting PRs, resolve, force-push with a lease
  job-github-implement-next.sh GitHub implement-next and address-feedback handler
  job_profiles.py              Expand and validate job profiles offline
  readiness.sh                 Assess trusted GitHub issue fields before queueing
  workflow_store.py            SQLite migrations, attempts and leases
  workflow_history.py          Record observations and compare with queue and pipeline state
  workflow_status.py           Read local workflow and scheduler outcomes
  workflow_pilot.py            Summarize observed attempts for rollout
  workflow_capacity.py         Reserve compute, branches and browser devices
  workflow_spend.py            Reserve model budgets and reconcile reported costs
  lib-workflow-reconcile.sh    Inspect interrupted attempts before dispatch
  evidence.py                  Archive acceptance evidence for the checked head
  delegate.sh                  Delegate requests and tasks to codex (wrapper for delegate.py)
  delegate-task.sh             Task worktree, verification, commit and cleanup (bash; never model-run)
  lib-stray.sh                 Stray-file and build-artifact patterns (confined-push, delegate-task)
  delegate.py                  Delegation broker: jobs, slots, watchdog, sessions, ledger, sweep
  delegate_codex.py            Codex engine: CODEX_HOME rendering, preflight, argv, event parsing
  lib-confined-run.sh          Confined headless ticket implementation (listener + implement-next)
  lib-implementation-pr.sh     Verifies GitHub autopilot PRs and writes completed queue items
  pr-pipeline.sh               implement-next after_pr: security review + fix, CI wait + fix, browser
                               test, QA + publish, mark ready, transition, Slack announce
  lib-slite-api.sh             Slite REST (key on curl stdin), shared by poll-slite and pr-pipeline
  confined-push.sh             The only push a confined run may make: one prefixed branch, no force,
                               refused if the branch adds stray local files (dotfile scripts at the
                               root, *.orig/*~ leftovers, anything matching an ignore rule)
  lib-poll-allowlist.sh        Read-only allowlist for job drafting runs
  notify.sh                    Publish a push notification to ntfy
  turn-notify-hook.sh          Hook handler: FYI push at each implement-ticket turn end
  approval-listener.sh         Long-running ntfy command-topic subscriber (remote approval)
  install-listener.sh          Installs the approval listener as a service
  lib-ntfy.sh                  Shared ntfy config resolution (sourced by the above)
  lib-paths.sh                 Runtime data location — single source of truth (EA_AGENT_DIR)
  migrate-storage.sh           One-time move off the legacy ~/.claude/engineer-agent/ path
schemas/
  delegate-result.json         Output schema for every delegated codex turn
config/
  engineer.example.yaml        Configuration template
```

### User-level data
```
~/.local/share/engineer-agent/
  acceptance/                  Optional per-project evidence policies
  engineer.yaml                User config (all projects in one file)
  delegate/                    codex delegation: codex-home/, jobs/<id>/, worktrees/<id>/, sessions/, slots/, ledger.tsv
  queue/
    incoming/                  Newly detected items (all projects)
    drafts/                    Items with drafted responses
    completed/                 Approved and posted
    rejected/                  Rejected with reason
  investigations/              Archived findings docs from ticket-investigation items
  state/
    claude-bin.path            Resolved claude executable an unattended run last used (macOS TCC preflight)
    queue-dedup-notified.tsv   Duplicate (type, source_id) pairs already pushed about (push-once ledger)
    queue-dedup-baseline.tsv   Known historical duplicates suppressed from the check
    ntfy-seen.yaml             Processed ntfy command message IDs (remote-approval dedup)
    ntfy-listener.since        Last-seen ntfy command timestamp (listener stream resume point)
    approval-listener.log      Listener activity log
    jobs.log                   Scheduled-jobs dispatcher log
    autopilot-items.tsv        Trusted pick ledger
    workflows.db               Optional workflow history and capacity reservations
    spend.db                   Optional model reservations and reported costs
    readiness/                 Latest structured assessments by job and issue
    blocked/                   Blocked issues and requested input
    pr-pipeline/               Per-item verification, recovery and evidence files
    jobs/                      Per job (<project>.<id>.*): last-run, receipt, lock, failures, paused, invalid, state.yaml
    turn-notify/               One marker per session armed for turn-completion pushes
    turn-notify.log            Turn-completion hook diagnostics (only with EA_TURN_NOTIFY_DEBUG=1)
```

## Maintenance

Run `bash tests/run-all.sh` locally. Use `-j N` to limit concurrency across suites and PR pipeline
groups. List groups with `bash tests/pr-pipeline.test.sh --list` and run one with
`bash tests/pr-pipeline.test.sh browser`. [CI](.github/workflows/ci.yml) runs
every suite on Ubuntu for pull requests and pushes to `main`. It does not cover macOS. A pull
request that only changes the `version` line of `.claude-plugin/marketplace.json` skips the suite.
Only one `run-all.sh` runs per machine; a second waits for the first (`EA_TEST_LOCK=none` skips
the lock).

When adding, changing, or removing commands, skills, config options, or integrations, check `CLAUDE.md`, `README.md` and `docs/architecture/` for needed updates. Keep them in sync with each other and with actual plugin behavior.
