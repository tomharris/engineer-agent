# Scheduled jobs


`projects.<slug>.jobs` gives one project's integration its own interval. Jobs are the only
scheduler: `watch` jobs are the only discovery path (the global poll, `cron-poll.sh`, was removed;
`migrate-poll-to-jobs.sh` converts an old install). Spec: `docs/superpowers/specs/2026-11-09-scheduled-jobs-design.md` (phased; phases 1–5 are built —
dispatcher, `watch` for every source (`github`, `github-issues`, `jira`, `slite`, `slack`), `slack`/`watch` with `channels`/`mentions`/`my-threads`, status reactions,
`jira`/`implement-next`, and `github-issues`/`implement-next` as phase 6a, plus `after_pr` and
`github-issues`/`address-feedback` below).

```
jobs-tick.sh (every 60s; install-jobs.sh)
  for each valid, unpaused, in-window, due job → detached run_job:
    job lock → handler → receipt → failure streak / pause
      <integ>:watch        job-watch.sh → poll-<source>.sh --project (own state file) → manifest → jobs-draft.sh
                           (github → poll-github-prs.sh; slack also gets --sources <watch>)
      jira:implement-next  job-jira-implement-next.sh: guards → ar_select → drafts/ item
                           → push for Approve, or (implement + jira-claim) claim → confined run
      github-issues:implement-next  job-github-implement-next.sh: same shape, gr_select,
                           gh-claim.sh, tier github-claim
      github-issues:address-feedback  same handler: a reopened issue, keyed per reopen and
                           later round of comments, feedback comments in the item and the gate, branch decided by bash
      github:pr-watch      job-github-pr-watch.sh: ledger → recorded branch → PR → one GraphQL read
                           → push once per condition (CI failing, check stuck, new review/comment)
      slack:cr-qa          job-slack-cr-qa.sh: tiers → Slack read → crqa_candidates → status → ticket trust
                           → ledger + claim reaction → review → QA → comment / approve
```

Things a reader will otherwise "fix" back:
- **One tick + due-check, not one LaunchAgent per job.** Per-job plists multiply the launchd
  env-cache trap and the TCC re-grant. The plist sets `AbandonProcessGroup` because jobs run
  detached from the tick; without it launchd kills them when the tick exits.
- **Each job keeps its own cutoff file** (`EA_POLL_STATE_FILE` → `state/jobs/<key>.state.yaml`,
  required by `lib-state.sh`, which has no default file, so a collector without one exits 2
  instead of touching shared state). A shared file would be N unsynchronized read-modify-writes.
  Overlap between jobs is the queue's job: the `(type, source_id)` reconciliation dedups.
- **One drafter at a time: `state/drafting.lock`**, shared by `jobs-draft.sh` and queue hygiene,
  and a held lock means *deferred*, not failed. Jobs dispatch concurrently, so acquiring is atomic
  (`ln` of a temp PID file, `lib-drafting-lock.sh`). Deferral never strands: the job's next collector
  run re-emits them.
- **A polled row yields to a rival copy** (`queue_rivals`, run under the lock before and after the
  model): a live copy before drafting, or any copy that appears during it, sends the polled copy to
  `rejected/`. This closes the poll-vs-`add-ticket` race (`references/queue-reconciliation.md`).
  Observed: #6258 and #6347 each got a polled draft next to a human add-ticket that was already done.
- **The resume sweep is scoped per job.** Under `--project`, a collector re-emits only stranded items
  of its own project, `source` and types (`poll_resume_candidates --project --source --type`).
  Stranded `_unrouted` items go to one job per integration: the first key among its valid, unpaused
  watch jobs (`jobs_unrouted_owner`), which `job-watch.sh` passes `--resume-unrouted`. Unscoped,
  every job would re-emit every stranded file.
- **Queue hygiene runs in the tick** (`queue-hygiene.sh`: `queue-heal-stranded.sh --heal`, then
  `queue-dedup-check.sh --heal` and the push-once duplicate ledger), after dispatch, at most every
  `EA_HYGIENE_EVERY` (default `15m`, `state/jobs/_hygiene.last-run`). It takes `drafting.lock`: a
  heal racing a draft would move or reject a file a model is still editing. A held lock skips the run
  without stamping `last-run`, so the next tick retries. Skipped under `--only` (manual single-job
  runs) and when no jobs are configured. `--lock-held` is for a caller that already holds the lock.
- **Manual adds write no poll state.** `add-ticket` relies on queue reconciliation alone (the
  scripted collectors never read `seen_*`); `poll-jira.test.sh` / `poll-github-issues.test.sh` pin
  that a watch run over a manually added key creates nothing. `add-project` offers
  `jobs-default-watch.sh` output (one `watch` job per configured, unwatched source).
- **`status` reads job state** (`queue-status.sh`). Per configured project source, "last checked"
  is the newest of its watch jobs' `last_checked` (state file) and `ok`/`partial` receipt
  `finished_at`; Slack's state holds a message ts, not a wall clock, so it counts only through the
  receipt. A configured source with no valid, unpaused watch job is reported **UNCOVERED**: nothing
  else discovers it, so that is silent loss. With no jobs at all, `status` says so in one line. Job health is an aggregate count plus each non-ok job's first
  error (a pause falls back to the `.paused` marker's text).
- **The drafting allowlist is `lib-poll-allowlist.sh`** (read verbs only). Do not fork a second copy;
  allowlist drift caused most past silent outages.
- **Drafting success is ground truth**: a row counts only if its file is in `drafts/` (or carries a
  draft while `_unrouted` in `incoming/`), never the model's report.
- **Drafting rules live in `references/drafting.md`** (which skill drafts each type; the ticket
  and investigation plan templates). `jobs-draft.sh`'s prompt and `add-ticket` both point there;
  the per-source `poll-*` skills that used to hold them are gone.
- **No model-driven discovery.** A `watch` job needs its scripted collector; a missing dependency
  (jq, credential, `agent.jira.site`, TypeSafe for Slack) fails the run's `--check` preflight. So
  Slack without TypeSafe, or an install without jq, has no Slack/Jira/Slite discovery.
- **Per-project collection repeats fetches.** Each job runs its collector with `--project`, so a
  source shared by N projects is fetched N times; unrouted hits coalesce into one `_unrouted` item
  by `(type, source_id)`. A short-TTL per-source fetch cache is the fix if the cost ever matters.
- **A leftover `exclusive:` key is inert.** It used to hide a source from the global poll; with
  the poll gone nothing reads it.
- **`migrate-poll-to-jobs.sh` drops `exclusive:` and removes the poll in one step.** Dropping it
  while the poll still ran would have handed an owned source (e.g. a cr-qa channel) back to the
  poll and its status reactions, so `--apply` removes the poll's LaunchAgent / crontab entry in the same run
  and refuses while the dispatcher isn't installed. New jobs come from `jobs-default-watch.sh` at
  the poll's cadence (`StartInterval` / `*/N`; a `StartCalendarInterval` poll becomes `every: 1h`
  plus `hours:` only when its hours are contiguous). Each new job's state file is seeded from
  `last-poll.yaml`: the `projects.<slug>.<source>` subtree, plus `jira_projects.<KEY>` for the
  project's Jira keys and `github_repos.<owner/repo>` for its repos, because those watermarks are
  what the Jira and GitHub-issues collectors actually filter on. An existing state file is never
  overwritten. The rewritten config must read back (via `ea-config.sh dump`) as exactly the old
  jobs plus the new ones before anything is written.
- **A non-Slack `watch` job on an unconfigured source is invalid** (`jobs_validate_watch_source`,
  reason from `_source_state`). The collector would skip the source and report `ok` forever. Slack
  is exempt: `mentions` / `my-threads` need no channels.
- **Collector availability is checked per run, not in `jobs_validate`.** `jobs_watch_preflight`
  runs `poll-<source>.sh --check`, which resolves credentials (a Keychain call on macOS); doing
  that for every job on every tick costs too much. A failed check is a failed run, so it pushes and
  pauses like any failure. `jobs-ctl list` runs it too, for `unavailable:`.
- **`poll-slack.sh --project` reads only that project's channels.** A channel the project doesn't
  watch has no Tier 0 route to it, so reading it only buys messages the filter discards.
- **Failure pushes: first failure, then the pause** (`guards.pause_after_failures`, default 3) —
  not one per run, for the same reason the dedup warning is push-once.
- **The `.paused` marker says who paused.** `manual <iso>` (`jobs-ctl pause`) holds until
  `resume`. `auto <iso>` (circuit breaker; a bare `<iso>` is a pre-prefix auto marker) is dropped
  by the tick once `guards.auto_resume_after_hours` (default 24, `0` = never) has passed. The
  failure streak survives the expiry, so one failed retry re-pauses and pushes again rather than
  waiting out another full streak.
- **`agent.jobs.default_window` is resolved in `jobs_enumerate`.** The row's hours/days are the
  effective window, so the tick, `jobs-ctl list` and `status` cannot disagree; `jobs_window_source`
  says where it came from (`job` / `default` / `always` / `none`). A job's own `hours` or `days`
  replaces the default whole (no field-by-field merge: `days: [sat]` alone must not inherit weekday
  hours). `window: always` is the explicit opt-out; combining it with hours/days is invalid. The
  default's keys are checked only for jobs that use it, and a bad default makes those jobs `invalid`
  rather than unrestricted: a mistyped `hour:` must not silently run a job around the clock.
- `JOBS_SUPPORTED` in `ea-config.sh` is the single list of runnable `integration:action` pairs.

**Slack watch sources and status reactions** — things a reader will otherwise "fix" back:
- **`poll-slack.sh` runs every source through one `consider_msg`.** `channels` keeps the keyword
  filter and `last_checked_ts`; `mentions` (search) and `my-threads` (re-read
  `state/watched-threads.tsv`) skip the keyword filter and keep their own cutoffs (`mentions_ts` in
  the job's state file; `last_seen_ts` per thread). Each cutoff holds on any error in its source.
- **`my-threads` does not threshold `directed_at_user`**: being in the thread is the direction.
  The other three judgments still apply.
- **Mention candidates are every project with a `mentions` watch**, so two of them give `_unrouted`
  rather than an arbitrary winner. `after:` is day-granular, so the search starts a day early and
  `mentions_ts` does the exact filtering.
- **`slack-event.sh` takes a queue item, never a channel/ts/emoji.** It reads the target from the
  item's frontmatter and the emoji from `agent.slack.reactions`, so a model running it (execute-item
  on `posted`/`rejected`) picks only which of its own items to signal. `posted` also records the
  thread for `my-threads`, regardless of the tier. Always exits 0.
- **`drafted` fires from bash** (`jobs-draft.sh`), only for items that reached
  `drafts/`, never on the model's word.
- **`implementing` and `pr_opened` are reserved, not dead.** `slack-event.sh` and `ea-config.sh`
  accept them, but nothing fires them: every ticket item today comes from GitHub or Jira, and
  `slack-event.sh` skips any item whose `source` isn't `slack`. They are for tickets that start from
  a Slack message, which need reaction triggers (`lib-jobs.sh`: specified, not built). So they stay
  out of the example config and README until that lands; wire them in with that work.
- **Shim verbs are discovered, not assumed.** `slack-mcp.sh react`/`unreact`/`search` look the
  tool up in `tools/list` and map arguments from its `inputSchema`; a missing tool exits 64. The
  connector has no remove-reaction tool, so `unreact` is 64 under `mcp-proxy` and earlier status
  emoji stay. Callers log 64 and move on.

**Assignment rules (`lib-assign-rules.sh`)** decide which Jira ticket `implement-next` may pick.
Read-only: search + dev-panel reads, never an assign or transition. Four things not to undo:
- **`ea-config.sh` copies the `rules` subtree verbatim** and `ar_validate` rejects unknown keys at
  every level. A mistyped `requires:` or `label_none:` would otherwise be a rule with a safety
  predicate silently missing.
- **`require.assignee` is inferred as `empty` only when the JQL says `assignee is EMPTY`, else
  `me`; `any` is never inferred**, so a rule cannot take someone else's ticket by accident.
- **Every uncertain predicate fails closed**: no story-point estimate, an unparseable timestamp, an
  unreachable dev panel (`no_linked_pr`), a blocker link without a status category.
- **A failed search aborts selection rather than falling through** to the next rule, since rules
  are priority-ordered. The search is a read sent as POST, so like a GET it is retried after
  000, 429 or a gateway error (`EA_JIRA_ATTEMPTS`); a 4xx is not. A ticket with any queue item in its `(ticket, source_id)` family, terminal
  included, is never picked.

`lib-jira-api.sh` holds the curl helpers `poll-jira.sh` used inline (credential on stdin), so
`jira-claim.sh` shares them. `ar_jira_init` sets globals: call it directly, not in `$(…)`.

**`implement-next` (`job-jira-implement-next.sh`)** — things a reader will otherwise "fix" back:
- **Unattended needs `implement` AND `jira-claim` AND trusted authorship.** The ticket's
  `creator` (not `reporter`, which the creator can set to anyone) and the author of every
  changelog edit to a field written into the queue item (summary, description, labels,
  components) must be in the job's `trusted_authors` (Jira
  accountIds); empty list, truncated changelog or any other author ⇒ untrusted. Any condition
  missing ⇒ the pick is written to `drafts/` with the reason and pushed with Approve/Reject; the
  Approve tap then claims with `--approved` and implements. This is the control for the sandbox's
  honest limit: the confined run can execute code as the user. It holds only because the check
  and the queue item come from **one** fetch and the confined run has **no Jira access**, so the
  model reads exactly the text that was checked. Keep both true: do not add a Jira verb, `curl` or
  a `gh` text read to the unattended allowlist, do not start QA from the unattended implementation
  run (QA belongs to `after_pr`, which reads only the recorded ticket text or the queue item), and do not
  re-fetch the ticket after the check. Reasons name
  accountIds only, never display names (attacker-chosen text reaching the push).
- **Comments are filtered, not gated.** The same fetch carries the ticket's comments, and
  `jira_trusted_comments_md` (`lib-review.sh`, shared with cr-qa) appends a `## Comments` section to
  the item body with only those a `trusted_authors` account wrote and, if edited, last edited. Others
  are counted, never shown, so an untrusted comment can't steer the run and doesn't force Approve.
  Comments matter: scope moved between tickets or an extra ask often lives only there.
- **The listener trusts `state/autopilot-items.tsv`, never frontmatter.** Queue files can be
  written by a drafting model that read untrusted text; `autopilot: true` there is display only.
  Only an item this job wrote (bash) to the ledger triggers a Jira claim on Approve.
- **One sandbox, two callers.** `run_ticket_implementation` lives in `lib-confined-run.sh` and
  writes `state/implement-inflight/<item>` (`<pid>\t<project>`, dead pid ⇒ stale) for every run,
  whichever entry point started it, so `max_in_flight` (default 1) counts an Approve tap's run on
  the same project.
- **Guards before selection, all fail toward doing nothing**: in-flight ≥ max; picks today ≥
  `daily_cap` (default 1, machine-local date, `state/jobs/<key>.picks`). A previous pick still in
  `drafts/` (awaiting a human, or left there by a failed run) does not block: selection skips it as
  already queued (`queue_lookup`) and picks the next eligible ticket. A lost claim race moves the
  item to `rejected/`.
- **Wrong-project handoff (`_handoff_offer` / `_handoff_accept`).** A summary-based JQL can pick a
  ticket whose code is in another project. The run's prompt lists the candidates — other projects
  with an implement-next job of the same integration, from config — and the run may write
  `HANDOFF <nonce> <slug>` to `state/handoff/<item>`. Bash honors it only for a listed slug, at most
  once per item, under the target job's `max_in_flight`, and only if the target job's
  `trusted_authors` ⊇ the source job's, so the trust gate's verdict carries over without a re-fetch.
  **Unattended runs only**: an Approve tap vouched for one project's sandbox, possibly for
  untrusted text, and the superset check says nothing about the ticket's actual authors.
  The ledger row is not rewritten: the claim and its `on_fail` stay the source rule's.
  `state/pr-pipeline/<item>/handoff_job` names the job whose `after_pr` and project run the
  pipeline (`autopilot_pipeline_job`); the queue item's `project` is rewritten for the re-run.
- **`adversary: codex` is resolved with `base_branch`** (`run_base_branch` sets `RUN_ADVERSARY`),
  so an item with no ledger row keeps the agent. Only then does the confined run get
  `Bash(bash …/codex-adversary.sh *)`, never `delegate.sh` itself. The wrapper takes one argument,
  a material file directly in the run's scratchpad; the worktree (`EA_WORKTREE`), base
  (`EA_PUSH_BASE`) and charge (`agents/adversarial-reviewer.md`) come from bash, like
  `confined-push.sh`'s base. The run's env raises `BASH_MAX_TIMEOUT_MS` to 30 minutes because a
  review can outlast the Bash tool's 10-minute cap; the wrapper stops it after 25. Codex sees
  the ticket text and the diff, as the agent does. The agent rule stays as the fallback.
- **`base_branch` is resolved from the ledger, never the item** (`run_base_branch`, called by
  `run_ticket_implementation`). The job is `autopilot_pipeline_job`: the handoff target's
  (`handoff_job`) if handed off, else the ledger row's. So the unattended run, an Approve tap from
  the listener and a handoff re-run each use the base of the job the item runs under, from fresh
  config, and an item with no ledger row (a manual `add-ticket`) keeps the remote's default branch.
  An item whose ledger job can no longer be found (renamed or removed since the pick, or config
  unreadable) refuses the run: its base is unknown, and the default branch would be the wrong one.
  Nothing new is recorded: the ledger row already names the job. `create_run_worktree` fetches
  `refs/heads/<base>:refs/remotes/origin/<base>` explicitly (a single-branch clone's refspec
  wouldn't); if that fails and `ls-remote --exit-code` says origin has no such branch (exit 2) the
  run fails like any implementation failure (claim released, draft deleted, urgent push). It never
  falls back to the default branch: the PR would target the wrong base. Any other fetch failure is
  the usual stale-local-ref warning. The prompt names the base for diffs and `gh pr create --base`,
  and the run's process gets `EA_PUSH_BASE` for `confined-push.sh`.
- **A ticket the kind ladder makes an investigation is skipped in selection** (the shipped
  `investigation.jira_types` default includes `Task`). `preview` applies the same skip.
- **The handler traps TERM** (the dispatcher's watchdog kill) and releases the claim, so a timeout
  never leaves a ticket claimed with nobody working on it. A kill that lands after the run wrote
  `completed/<item>` (the PR exists; `claude` just hadn't exited) keeps the claim instead: the trap
  (`autopilot_interrupted`) removes the draft and starts the pipeline, so the ticket is neither
  re-queued nor sent back to To Do. A kill before that releases the claim like any failure and
  logs the run's worktree, which keeps any uncommitted work.
- **A rollback deletes the draft** (`autopilot_release`), on failure, kill or a failed claim, so
  a ticket put back in its queue is not left with a stale draft beside the next pick's. Only a
  release that errors (the claim may still be held) keeps it, as the human's handle on the claim.
  The listener's Approve path therefore judges an autopilot run by its rc, not by `drafts/`.
  `EA_JOB_MAX_SECONDS` (default 3600) bounds the whole run,
  implementation and any project handoff re-run included.
- **Validation mirrors the sandbox**: `exec.allowed_commands` is read with the same block-list
  reader and charset `run_ticket_implementation` uses, so a job that validates cannot be refused at
  run time for a missing build list. A flow-style `["make"]` list is not read by that reader.

**Claiming (`jira-claim.sh claim|release`)** writes to Jira, so its guards are the point:
- **Refused (exit 4) unless `jira-claim` ∈ `auto_execute` or `--approved`** (a human Approve).
- **Race checks on both sides of the write.** The rule's assignee mode is re-checked on a fresh GET
  before assigning, and the assignee re-read after; losing either way exits 3 (skip). After a lost
  race the caller must **not** release: the ticket is someone else's.
- **Intent is recorded in the queue item before each write** (`claimed_by_run`, `claimed_assign`,
  `claimed_transition`), so a crash mid-claim cannot leave a claim release refuses to undo.
- **Release undoes only its own changes that nobody has touched since**: `claimed_by_run` must match;
  it unassigns only if it assigned and the ticket is still mine; transitions back only if the
  status is still the one it moved to. A failed release pushes an urgent ntfy itself.
- **Transitions resolve by name** (target status first, then transition name); a missing one is a
  warning, since workflows differ. The key must match the item's `source_id`. A failed transition
  logs Jira's `errorMessages`/`errors` (often a required field on the transition screen); a 4xx
  clears `claimed_transition`, since nothing moved, so release doesn't report a status change.

**GitHub `implement-next` (`job-github-implement-next.sh`, `lib-gh-assign-rules.sh`,
`gh-claim.sh`)** mirrors the Jira path; the differences a reader will otherwise "fix" back:
- **Repo containment is enforced in bash, twice.** `gr_eval` rejects any search hit outside the
  project's `github.repos` (a rule's `query` can name any repo or org), and `gh-claim.sh` refuses a
  key outside them. The query is config-authored; the containment is not left to it.
- **"Status" is a Projects (v2) single-select field on the job's `board`, not labels** (user
  decision). Claim adds the issue to the board if absent (`claimed_board_added`) and records
  `claimed_project_status`; release moves it back only if it still has that status and nobody else
  is assigned. A board without the named option is a warning, like a missing Jira transition.
- **`project_statuses` is filtered on the board, server-side; the query still decides the rest.**
  Issue search cannot filter on a board field, and `project:` search also matches archived items,
  so a board-scoped query fetched every issue ever on the board (protopipe: ~300 per run, ~3 min, of
  which 4 were in Todo). `_gr_board_ids` first asks the board (`projectV2.items(query:)`) for the
  open issues in the rule's statuses (the board filter leaves out archived items); none ⇒ no
  search. Otherwise the rule's search runs selecting only `id`, is intersected with that set, and
  only the survivors are fetched in full (`nodes(ids:)`) and evaluated, in search order. The query
  is not translated into board-filter syntax: the board filter silently returns nothing for a
  qualifier it does not know (`sort:`, `in:title`), so translation would lose picks quietly.
  `gr_eval` still re-checks the status. More than `GR_MAX_PAGES` board pages, or a status or field
  name containing `"`, falls back to the plain search; a failed board query aborts, like a failed
  search.
- **A GraphQL query that fails transiently is retried** (`gr_graphql`: 3 tries, `EA_GH_ATTEMPTS`),
  like the Jira search: no response, a 5xx, or GitHub's "something went wrong". A 4xx, a missing
  login or any other GraphQL error is not, nor is a call the timeout killed, which has already waited
  two minutes. Mutations are never repeated, since GitHub may have applied one whose response was
  lost. When there is no response body, the logged reason is `gh`'s stderr.
- **The GraphQL selection set is built per job** (`_gr_fields`): `issueType`, `blockedBy`,
  linked-PR fields and `projectItems` are requested only when a rule uses them, so one unsupported
  field (GHES) breaks only the rules that need it. Truncated `blockedBy` or cross-reference lists
  read as `unknown` and fail the predicate.
- **Trust covers title, body and labels** — the fields written into the queue item: the author,
  every `userContentEdits` editor and every renamed/labeled/unlabeled actor must be in
  `trusted_authors` (logins, compared case-insensitively). More than 100 of either history is
  `truncated` ⇒ untrusted. Bots that label (`github-actions`) are editors.
- **Comments are filtered, not gated**, as on Jira: `gr_trusted_comments_md` adds the `## Comments`
  section from the same fetch. GitHub exposes each comment's edit history, so every editor must be
  trusted, not only the last. `address-feedback` still gates on the comments since the close: those
  are the work itself, so dropping one silently would change the task.
- **Both claim paths recheck the selected rule.** `gh-claim.sh` repeats the bounded search by
  node ID for query-only qualifiers, then reads the issue directly with the same `_gr_fields`
  used by selection. It runs `gr_eval` and the kind check without queue dedup (the draft itself
  would block the claim). `state/pr-pipeline/<item>/pick.sha256` binds the original content,
  edit history, trusted authors and feedback PRs to the pick. A stale pick exits 5 before claim
  intent and drops the draft without a terminal rejection. Read failures exit 1. GitHub has
  no atomic read-and-assign operation, so the post-write race check still matters.
- **A GitHub multi-assignee race.** For `assignee: empty`, the post-claim re-read must show me as
  the *only* assignee; otherwise the claim is lost, and only my own assignment is removed.
- **A title that only a Form B judgment could classify is skipped**, not implemented: an unattended
  pick never guesses the kind. `add-ticket --implement` is the override.
- **[Optional capacity reservations](workflow-store.md#github-capacity-reservations)**
  replace the in-flight count for GitHub autopilot. Set `EA_WORKFLOW_CAPACITY=1` in
  both services to enforce project and job limits across picks, approvals, handoffs and
  resumed PR pipelines. The default remains the file-based guard.
- **GitHub picks use a random 96-bit suffix** after the issue number or feedback marker.
  Callbacks still use the exact ledger filename, including older IDs. Selection still checks
  the issue or reopen source ID. [Optional history](workflow-store.md#github-observation-mode)
  records the scheduler receipt ID alongside the queue item.
- **The ledger names the tracker.** `autopilot-items.tsv` gained a fifth column (`jira` |
  `github`; absent ⇒ `jira` for older rows) and `_autopilot_claim_cmd` picks the claim script from
  it, never from the item.
- **GitHub completion requires remote evidence.** For scheduled and approved GitHub picks,
  `lib-implementation-pr.sh` captures the checkout's starting SHA and registered worktree
  metadata before the worker starts. On exit or TERM it checks for a clean checkout, a
  changed HEAD and the expected issue branch. A bounded GitHub read must show one open PR
  with that head SHA, repository, branch and base. A new PR needs a full
  `Closes: owner/repo#number` line. Reuse requires the exact repository, PR number and
  branch selected for the feedback cycle.
- **The controller writes completion.** It archives any worker completion as
  `worker-report.md`, builds the completed item from the draft, records
  `state/pr-pipeline/<item>/verified-pr` (repository, PR number, base and SHA) and passes
  the SHA to the initial pipeline. The pipeline checks PR identity again before proceeding.
- **Unresolved work stays claimed.** A clean unchanged run without a report can roll back.
  For partial work, mismatches or unavailable evidence, inspect the retained checkout named by
  `state/pr-pipeline/<item>/needs-reconciliation` and compare its HEAD with GitHub before
  resolving the item manually. Further Approve taps are held while that marker exists.
  This check runs on normal exit and handled interrupts.
- **[Optional reconciliation](workflow-store.md#github-reconciliation)** checks interrupted
  attempts and retries transient failures before the job considers a new pick. It requires
  both `EA_WORKFLOW_CAPACITY=1` and `EA_WORKFLOW_RECONCILE=1`. Without it, a hard kill or
  machine restart still requires manual recovery.


**`after_pr` (`scripts/pr-pipeline.sh`)** — CI wait, confined fix, browser test, mark ready. Things a
reader will otherwise "fix" back:
- **Detached, not inside the job.** `autopilot_implement` launches it with `nohup` once the item is in
  `completed/`, for both the unattended run and an Approve tap. Under the job's watchdog, a CI wait
  would push the run past `EA_JOB_MAX_SECONDS`, and the handler's TERM trap would release a claim
  whose PR already exists. It has its own `max_runtime` watchdog, which kills its children too: a
  TERM trap waits for the foreground command to finish.
- **Everything GitHub is bash.** The PR comes from the branch bash read off the worktree before
  teardown (`state/pr-pipeline/<item>/branch`, prefix-checked), never from the model. The repo is the
  project checkout's raw `remote.origin.url` (not `get-url`, which applies `insteadOf`), and it must
  be in `github.repos`. Checks, failed-run logs and `gh pr ready` are bash calls. Neither model run
  gets a `gh` verb.
- **Success is a side effect.** A fix counts only if `ls-remote` shows the branch moved. A browser
  pass needs a final `VERDICT: pass <nonce>` line with the nonce minted for that run, so a page or
  log that prints "VERDICT: pass" cannot pass it. No checks reported after a grace period means
  stop, not pass. A `VERDICT: env` (the model blames the environment) can only cost a heal and a
  retest: it never passes and never gets a fix run, so a model that wrongly claims env gains nothing.
- **CI first, then the browser,** so the browser tests the head that will be reviewed, including
  any fix commit.
- **The browser run drives your real Chrome** (`--chrome`, your sign-ins). Its allowlist is Read/Grep,
  git read and a fixed list of Chrome tools (no uploads). With `browser.chrome_device` set it also
  gets `select_browser` and `javascript_tool` (to measure computed styles instead of judging
  screenshots). Both are gated on the pin because page text could otherwise steer the run onto
  another browser or run JS in a tab with your sign-ins; pin a dedicated Chrome with no other
  sign-ins. Every `navigate` call in the transcript must stay on `url`'s origin (or be back/forward),
  else the test fails. Clicked links don't appear in the transcript, so beyond that nothing
  enforces "only `url`" except the prompt and the extension's site permissions. The
  validator requires a localhost `url` so the app under test is the branch, not a shared
  environment. This is why it runs only after the same trust gate as the implementation.
  Claude in Chrome drives the browser that was "picked last" across every connected device, so a
  Chrome on another machine sees its own localhost. `browser.chrome_device` makes the run call
  `select_browser` first and fail if it can't. A wrong device still fails closed, because it can't
  reach the server.
  The prompt also states what these runs kept getting wrong in December 2026: 80 of 95 had a denied
  call, mostly `cat` on `ticket.md`, 14 opened a tab before the session had a tab group, and 22 used
  a variable from an earlier `javascript_tool` call.
- **`browser.setup` / `browser.serve` run branch code unconfined** (bash, your user):
  `npm ci` runs dependency install scripts and `npm run dev` runs the model's code. Both run under
  `env -i` keeping only `PATH`, `HOME`, `USER`, `LANG`, `TMPDIR` and `SSL_CERT_FILE`, so no
  credential env vars (`GITHUB_TOKEN`, ntfy, TypeSafe) reach them; any variable the app needs goes
  in the command string. They can still read files under `HOME` and use the network. This is the
  confined run's accepted residual (its `Bash(npm *)` rule already runs model-edited
  `package.json` scripts), not a new one, and it is bounded by the same trust gate. Not
  `--ignore-scripts`: it breaks packages that need postinstall. An OS sandbox would be the real fix
  (issue #90).
- **The served app gets its own process group, and the port must be free** (`serve_branch`,
  `stop_server`; applies to `browser` and `qa.server`). `npm run dev` → `next dev` → `next-server`
  can leave the server reparented to init once a middle process exits, so a parent→child walk from
  the serve PID misses it and it keeps the port. `serve` starts under `set -m` (macOS has no
  `setsid`) so it leads a group; every exit path (pass, stop, watchdog TERM) TERMs the group, then
  KILLs what is left after 10s. The readiness probe can't tell which server answered, so a leftover
  or concurrent one would have the browser test the wrong branch (issue #177). Without a configured
  `lock`, serving takes a per-port lock (`state/locks/port-<port>`, waiting up to `lock_timeout`) so
  pipelines on one port take turns, and then a TCP connect to `127.0.0.1:<port>` (and `::1` for
  `localhost`) that succeeds before `setup` stops the run with `port in use`. With a configured
  `lock` there is no port check: that names a shared stack whose `setup` owns the port and leaves
  it listening between runs.
- **`pr-ready` is its own tier**, since ready-for-review notifies reviewers. Without it the pipeline
  pushes that the PR passed and leaves it draft. It never moves the board status. It also covers the
  PR comment listing `deferred` criteria (those needing a deployed environment), posted after the PR is
  ready. Bash writes it from criterion positions, never report text, which may quote page content.
- **Decision log (`lib-decision-log.sh`).** The implementation run and the pipeline append rows
  (ts, phase, decision, why, evidence, result) to `state/pr-pipeline/<item>/decisions.tsv`: the base
  and validate command, each CI result, base merge, fix run and the sha it pushed, each security
  round's counts, the browser verdict, the QA verdict, the outcome and the after-ready steps. Every `result` (and the
  end of the run) rewrites a trailing `## Decision Log` table into `completed/<item>`, so whoever
  reviews the PR can see why the run did what it did without reading `jobs.log`. Rows are bash
  facts, never the model's account; text from outside bash (check names, stop reasons) goes through
  `_neutral`, because `codify` runs read completed items. Append-only: a resumed run adds rows.
- **`codify`'s review-miss pass reads these records** (`scripts/review-misses.sh`, read verbs
  only). A pipeline PR is a ledger row with a recorded `branch`, never frontmatter. The handoff
  is the first `result` row in `decisions.tsv`, or the PR's creation if there is none. Commits
  whose sha is in `decisions.tsv` are the pipeline's own fixes and are dropped. The gh user's own
  reviews and comments are dropped too, because the pipeline posts as that user. The gh user's
  commits are kept: a fix you push after review is the signal. If the gh user can't be read, the
  collector exits 3 rather than mistaking pipeline posts for reviewer findings. Anyone can comment
  on a public PR, so review/inline/comment bodies pass to the model only from OWNER, MEMBER or
  COLLABORATOR authors (as `pr-feedback.sh` does); other rows keep their place with the body
  replaced by `[body withheld: author is <ASSOC>, ...]`. Commit headlines are kept: pushing to the
  pipeline's branch needs write access.
- **`browser.on_failed` runs on the final product failure only**: the last fix still fails, a fix
  pushed nothing, or no attempts are left. `env` and could-not-run results retry, so they post
  nothing. It is a map of actions (today `ticket_comment`, tier `ticket-comment`). The comment is
  deduped on the PR head (`on-failed.head`), and a handler failure is added to the stop's reason,
  never replacing it. The comment is posted as a trusted author but carries model text, so it opens
  with `EA_OWN_COMMENT_PREFIX` and both trackers' comment readers drop it; otherwise a later run
  would read the browser report as trusted ticket text. Both readers also drop posted
  investigation findings, by their `_Investigation by engineer-agent` line: otherwise findings would
  read as trusted text, and on a reopened GitHub issue would start a feedback round. With `ticket_comment` on, the browser run's
  reads are scoped as QA's are (no bare Read/Glob/Grep, no git verb), and it
  runs with `--setting-sources user --strict-mcp-config` and a deny list, so the branch's settings
  cannot widen them (`--chrome` still connects under `--strict-mcp-config`, checked 2026-12-17), so a page cannot steer it into
  publishing a local file; `browser.read_files` re-admits named files such as login seeds.
- **A browser fix run can blame another repo.** A ticket can need a change in a second project (web
  reads what the API must first save); no fix on this branch passes that test, and "pushed nothing"
  hides why. The fix run may write `other-repo` (nonce, project slug, explanation) instead of
  pushing. Bash honors it only for another configured project and only when nothing was pushed, then
  stops without spending the remaining attempts. The project and explanation stay local (the push and
  `other-repo.txt`): the fix run's reads are unscoped and the other repo may be private to the
  ticket's readers, so the comment says only that the cause is outside this repository.
- **A final browser failure also resumes when the issue's blockers close.** The stop writes the
  run's start time to `blocked_since`. The sweep relaunches the unmoved head once every GitHub
  "blocked by" issue is closed and the last closed after that time. Opening the blocker stays with a
  person: creating issues needs approval. Not covered: Jira items, and items the
  `EA_WORKFLOW_RECONCILE` sweep owns. The served app must also run the merged dependency, so
  `browser.setup` should update it.
- **A stop leaves the claim.** Unlike a failed implementation, the PR exists, so `on_fail` does not
  apply.
- **A stop resumes on new commits.** A stop after the run has started writes two files under
  `state/pr-pipeline/<item>/`: `stopped_head` (the remote tip now) and `trusted_from` (the head
  the run started from). A run clears both once its start head is known. A stop before that point
  leaves them as they were. Each implement-next tick runs `pr_pipeline_resume_stopped` *before* its
  guards, since the guards only limit new picks. It relaunches the job's ledger items whose branch
  tip (`git ls-remote`) differs from `stopped_head`. That makes one push one resume, and a resumed
  run that stops again waits for the next push. A deleted branch ends the watch, and an
  unreachable remote skips the item for that tick. The pipeline's own lock covers a run already in
  progress.
- **Only your own pushes resume.** A resumed run executes branch code (fix-run builds,
  `browser.serve` unconfined), so new commits would otherwise bypass the trust gate the original
  implementation passed. `resume_push_verdict` walks the repository activity API (`before`/`after`
  pairs) from the tip back to `trusted_from`, not `stopped_head`. That way a push by someone else
  while the run was going is checked too, and the run's own fix pushes, made as the gh user, pass.
  Every push on the way must have the gh user as its `actor`. It checks the pusher, not commit
  authors, which anyone can forge. Any other pusher ends the watch with one urgent push and the
  manual command, even when your push sits on top of theirs. If the activity API fails, or the push
  isn't listed yet, the item waits a tick.
- **`jobs-ctl.sh rerun-pipeline <item | ticket key> [--trust-head <sha>]` is the manual command.**
  It launches the pipeline for an item in `completed/` (the newest one for a key) through
  `pr_pipeline_launch`, pinned to the branch tip with `--expect-head`. It runs the same
  `resume_push_verdict` from `trusted_from` and refuses another pusher, an
  unlisted push or a missing baseline, naming the tip; `--trust-head <tip>` is the person saying they
  reviewed exactly that head. Before it, stopped pipelines were rerun by hand from the plugin cache.
- **`jobs-ctl.sh stuck [<ticket>]` says what needs a person** (`jobs-stuck.sh`). It reads only local
  state: the newest ledger item per ticket, so a later run hides an earlier stop, then its `result`,
  `needs-reconciliation`, `state/blocked/` and drafts. `stopped_head` means the stop still resumes by
  itself. Two markers explain its absence: `branch_gone` (the sweep found the branch deleted, so the
  ticket is done) and `unwatched` (why nothing will resume it: another pusher, or a stop before the
  PR head was known). Stops older than the markers go in one closing line.
- **The relaunch runs only the checked tip.** The sweep passes `--expect-head <tip>`. If the PR
  head has moved when the pipeline starts, it exits without touching `stopped_head` or
  `trusted_from`, and the next sweep checks the new pushes. Someone else pushing *during* a run is
  the pipeline's existing residual, for first runs and resumed runs alike: the per-stage head
  checks and the next resume's `trusted_from` walk catch it, but a stage already running does not.

**`after_pr` handoff stages** (spec `docs/superpowers/specs/2026-11-10-after-pr-handoff-design.md`):
security → CI → browser → QA → ready → transition → announce. Things a reader will otherwise
"fix" back:
- **Security runs before CI, and both must pass on one head.** A CI fix is re-reviewed and a
  security fix re-runs CI, at most three passes. The adapter reviews the PR's head *at that moment*, so
  a head that moved during a review stops the pipeline: the verdict belongs to another commit.
  `security.review_last_fix: false` is the one exception: the last fix attempt's head counts as
  reviewed (logged as not re-reviewed), trading a final check for not stopping on a reviewer
  that keeps finding something. A later CI fix is still re-reviewed.
- **Contract checks run in the CI stage, after CI passes, and fail like a CI check.** A test suite
  that checks a producer against its own output passes while the consumer (another repo's
  validator) would refuse it; a reviewer caught one. `contract_stage` runs each
  `projects.<slug>.contract_checks` entry whose `paths` glob matches a file in
  `origin/<base>...<head>` (bash `[[ == ]]`, so `*` also matches `/`), in one detached worktree at
  the head (after `exec.worktree_setup`), under `with_timeout` and `env -i` (`PATH`, `HOME`,
  `USER`, `LANG`, a private `TMPDIR`). The command is config, like `browser.serve`, so it is not a
  new residual. A non-zero exit appends a `contract: <name>` row to `ci.fail`, so `ci_logs`, the fix
  run and `ci.fix_attempts` are the CI ones. The output path is never read from `ci.fail`, which
  also holds remote check names and links (a CI check named `contract: x` with a local path would
  otherwise read any local file into the fix log): `ci_logs` takes names from `contract.fail`, which
  only `contract_stage` writes, and reads `contract/<name>.out` for a slug name. A fix head goes back
  through CI first. Exit 124 (timeout) and 126/127 stop instead: no branch change fixes a missing
  validator. Each run is a `contract` decision-log row; the QA comment and note carry
  `Contract checks: …`. Only `after_pr` runs them: the implementation run has no bash-side check
  step, so `implement-ticket`'s self-review asks the model to run it (only if its allowlist covers
  the command) or to say it was not run.
- **A red CI on a head that conflicts with its base is fixed by merging the base.** CI that merges
  the base first (cihub) fails with only "Failed to merge", which a log-reading fix run can't act
  on. Bash checks with `git merge-tree` and, on a conflict, runs `git merge origin/<base>` in the
  fix worktree; the run gets no `git merge` verb and finishes the merge with `git commit`. A
  head that merges cleanly gets the ordinary fix run.
- **The reviewer is a user-supplied adapter** (`security.command`, contract in README). The plugin
  names no vendor and parses no vendor-specific title format; the adapter maps its tool's output
  to `findings.json`.
- **"Introduced" is deliberately biased toward fixing.** Any finding whose file (minus `./`,
  `:line`, `#Lnn`) is in the diff counts, whatever the adapter says — reviewer output is model
  text that read the diff, so a planted "pre-existing" claim must not skip it (fail closed; this
  also fixes older issues in touched files). `introduced: true` adds findings outside the diff. Everything else is skipped by user decision (2026-11-10), even critical ones —
  they are counted in the QA comment, not gated on.
- **Every introduced finding is fixed, any severity.** Same user decision. `fix_attempts: 0` turns
  the stage into a gate.
- **The fix run may decline findings, and the PR still goes ready.** User decision (2026-11-16): a
  finding that is a false positive or out of scope for the ticket should not stop the pipeline.
  The fix run lists declines in `security/decline.json` (its only writable path outside the
  worktree); `security_declined` keeps only entries naming a finding of that round by title
  (ignoring case, surrounding space and a leading `[tag]`, which runs dropped) and
  records each with that finding's file, so later rounds drop only the same title on the same
  file. Residual risk, accepted: the agent that reads the PR content also waives the findings, so
  planted text could talk it out of a fix. Declines are logged and listed in the QA comment rather
  than gated on.
- **The QA run's scripted tests are data.** A JSON list of `{method, path, body, expect_status,
  expect_contains}` run by `qa_checks` with curl: allowlisted methods, a path that must start with
  `/` and has no `..`, bodies on stdin (`@file` in a body is text). Model-written shell would run
  unconfined with your environment, a bigger residual than `browser.serve`. A plan with an empty
  list reports "no scripted tests", not a missing server. A configured server that has work and
  does not come up stops the pipeline once the plan is published: otherwise a QA that verified
  nothing marked the PR ready (#163). `qa_publish` writes a `qa` decision-log row either way.
- **`qa.unit` is the one QA step that runs model-written code, and it is opt-in.** Library and
  service changes have no endpoint, so without it their checks landed in the manual list. With
  `qa.unit.command` the QA run may also write files under `ea_qa/` in its own worktree (an `Edit`
  rule on that directory only), and bash runs `<command> ea_qa` there under `with_timeout`, with
  `env -i` keeping only `PATH`, `HOME`, `USER`, `LANG` and a private `TMPDIR`: no credential env
  vars reach it. The auth headers file is deleted and the server stopped before it starts.
  A link or special file in `ea_qa/` refuses the run and stops the pipeline. Residual, accepted:
  the tests run unconfined as you and can read files under `HOME`. That is the same reach as
  `serve`/`setup`, which already execute the branch's model-written code; the QA run's inputs (its
  worktree, the trust-checked ticket text, the diff) are no wider than the implementation's.
  Only its status line is published; the raw output stays in `state/pr-pipeline/<item>/qa/unit.out`.
- **`qa.repl` publishes what a reviewer reruns; unit test files are not published.** Unit tests
  prove the change, but a reviewer reruns a QA plan by hand, so the note carries REPL scripts. With
  `qa.repl.command` the QA run may write `ea_repl/repl-<N>.txt` (an `Edit` rule on that directory);
  bash runs at most 10, in numeric order, each piped on stdin to the command with the `qa_unit`
  env. `with_timeout` backgrounds its command, which sets stdin to `/dev/null`, so the redirect is
  inside the command (`exec < "$QA_REPL_INPUT"`). A script passes on exit 0 with no `FAIL:` line
  and at least one `PASS:` line: a REPL keeps reading after an exception, so the exit code alone is
  not enough, and a REPL can exit 0 having run nothing (php echoes a script missing `<?php`).
  The QA script follows the same rule. Each text is
  checked (name `repl-<N>.txt`, at most 64 KiB, no web address) and kept in memory before it runs,
  and only that text is published, in a fence longer than any backtick run in it. A refused
  script never runs and is never published. Its output stays in `qa/repl-<N>.out`.
- **Published QA text names nothing of engineer-agent's runtime.** A plan once told the QA
  developer to run `bash ~/.local/share/engineer-agent/adapters/main/qa-repl.sh < repl-1.txt`; they
  have no engineer-agent, so it was unusable. `ea_runtime_ref` (`lib-review.sh`, the one pattern
  list: the resolved `EA_AGENT_DIR` and plugin root, `.local/share/engineer-agent` however `HOME` is
  spelled, `$XDG_DATA_HOME/engineer-agent`, `$EA_AGENT_DIR`, `$CLAUDE_PLUGIN_ROOT`, a path starting
  `adapters/`) refuses a QA or REPL script that names one, before it runs, like a web address.
  Published scripts stay verbatim, so the rest of the note and the PR/Jira comments go through
  `ea_runtime_redact`, which then changes only prose. A `qa.repl.command` that is itself an adapter
  still runs every script (adapters, `qa.auth`, `serve` and `security.command` are the pipeline's
  own execution and are unaffected); the note then tells the reviewer to pipe the script to the
  command its opening comment names, which the prompt asks for. `cr-qa` publishes no scripts; its QA
  comment is redacted the same way.
- **`qa.script` is a second opt-in for model-written code: a QA script a reviewer can run.** JSON
  checks are single requests, so a change that only alters what an existing endpoint accepts (a
  validator behind publish, say) or needs a flow (create, then publish, then read back) left the
  scripted section empty and every criterion manual (AIA-730). With `qa.script.enabled: true` the
  plan adds a `## QA Script` bash block; bash extracts it (the first fence under that heading, so a
  `## ` comment inside does not end it), refuses one over 64 KiB or naming any web address but the
  served URL as the default in `${QA_BASE_URL:-<url>}` (it is published; a text check cannot tell where shell concatenation sends a request, so it only keeps links out of the note and the ticket, and where the script connects is not limited), and runs it from the worktree while the branch is served, under
  `with_timeout` with the `qa_unit` env plus `QA_BASE_URL`. The auth headers file is deleted first:
  the script signs in on its own, which keeps it runnable by a reviewer who has no adapter. Residual,
  accepted: as `qa.unit`, plus the served app is reachable. The script is published verbatim in the
  Slite note inside a fence longer than any backtick run in it and, only when it passed, attached
  to the Jira ticket as `qa-<KEY>.sh`, the form `cr-qa` takes QA scripts in. That upload is under a
  trusted account, so `cr-qa` will run it: a failing or refused script is never attached. The
  script runs as you and could rewrite any file, so bash keeps the checked text in memory, runs a
  private copy of it and publishes only that text. Only pass/fail counts reach the comments, and
  the output stays in `state/pr-pipeline/<item>/qa/script.out`. A re-run attaches another copy.
- **QA checks have their own server, and auth is a name, not a credential.** `qa.server` serves the
  branch for the checks without turning on the Chrome browser test (it falls back to `browser`).
  Its `url` may name any host, because bash pins that host to 127.0.0.1 with `--resolve`; `insecure`
  adds `-k` for a self-signed local certificate. A check's optional `auth` must be one of the
  configured `qa.auth` names. Bash runs each `qa.auth.<name>` adapter (`<cmd> <base-url>`) after the
  server answers, keeps its stdout in a 0600 headers file (a temp dir outside the agent dir, removed
  when the run ends) only when every line is a `Name: value`
  header, and hands it to curl as `-H @file`, so no credential reaches the model or argv. A failed
  adapter fails its checks by name.
- **The QA run reads only its worktree, its ticket text and `change.diff`.** The ticket text is
  `state/pr-pipeline/<item>/ticket.md` when implement-next recorded it (`ticket_source`), else the
  queue item, which the implementation run can rewrite without the ticket (AIA-535/536). Whatever it reads can be
  published. Bash writes the diff; the run gets no git verb (`git diff --no-index` reads any file),
  no Glob/Grep (unscoped by path), no tracker, `gh` or network verb, and is told the queue item,
  never the live ticket.
- **Model text leaves only neutralized.** `_neutral` drops `[]()<>`, backticks and `|` (Markdown and
  Jira wiki link syntax) and any `scheme://` or `www.` address; the summary is capped at 2000
  bytes. The Slite note is rebuilt from validated parts, not uploaded as the plan file.
- **A missing `security-review`/`qa-publish` tier holds the PR in draft**; a missing
  `jira-transition`/`slack-post` tier only skips that step, since the PR is already in review.
- **The announce text is bash's**: PR URLs rebuilt from `gh` numbers in `github.repos` (fork PRs
  excluded; teammates' PRs for the ticket included, as the user asked), the ticket
  URL from `agent.jira.site` and the ledger key, never model text. The channel must be one of the
  project's `slack.channels`.

## `github-issues` / `address-feedback`

Implements feedback on an issue that was implemented, closed, then reopened with comments. It is
`implement-next` with four differences, all in `job-github-implement-next.sh` (gated on the job's
`action`) and `lib-gh-assign-rules.sh`; guards, claim/release, the confined run and `after_pr` are
shared.

- **Eligibility**: every rule must set `require.reopened_with_feedback: true` (and may not set
  `no_linked_pr`, which the merged PR always fails). It passes when the latest `ReopenedEvent` has no
  `ClosedEvent` after it and at least one comment was posted after the close it undid (not after the
  reopen: "Reopen with comment" stamps the comment at, or a second before, the reopen). It is
  re-checked on the handler's own fetch.
- **Identity**: `source_id` is `<owner/repo#N>@reopen-<epoch of the reopen>`, so the absorbing
  terminal rule (`references/queue-reconciliation.md`) still holds per reopen cycle: the same reopen
  is never picked twice, a later reopen is a new item. The ledger keeps the plain key, so
  `gh-claim.sh` (which accepts the `@reopen-<digits>[-c<digits>]` form) and `pr-pipeline.sh` need
  nothing new.
- **Later rounds** (`gr_feedback_next`): once the reopen's newest item is in `completed/`, a comment
  by a trusted author after the ones it covered starts another round, `source_id`
  `…@reopen-<epoch>-c<epoch of the newest trusted comment>`. "Covered" is
  `state/pr-pipeline/<item>/feedback_through`, written by bash at the pick; an older item falls back
  to its queue filename's time. `## Feedback` and `gr_feedback_untrusted_reason` then cover only the
  later comments; the handled ones move to `## Comments`. Only trusted comments trigger a round,
  because anyone can comment on a public issue, and `engineer-agent: ` comments never do, or the
  pipeline would feed itself. An item in `drafts/` or `rejected/` blocks new rounds, and so does a
  live PR pipeline of the earlier item, which may still push to the same branch.
- **Text and trust**: one fetch (`gr_issue_fetch`) supplies the item's `## Feedback` section
  (comments since that close), `ticket.md` for the review guard, and both trust checks. Unattended
  needs the usual issue checks plus `gr_feedback_untrusted_reason`: the reopener and every author and
  editor of a feedback comment trusted. A comment list truncated past the reopen, or a truncated
  comment edit history, fails closed.
- **Branch**: bash writes `state/pr-pipeline/<item>/feedback_branch` (`reuse|new`, branch, original
  PR) from GitHub's PR fields, never issue text. The candidates are the issue's closing references
  plus PRs that mention it from a branch under `agent.branch_prefix`: GitHub ignores closing keywords
  in a PR whose base is not the default branch, so a `base_branch` job's PR is linked only by the
  mention. `reuse` takes the newest open, non-fork PR in the
  project's repos whose head is under `agent.branch_prefix` (the only branches `confined-push.sh`
  pushes) and only when the repository activity API names the gh user as the pusher of every write
  to that branch (`gr_branch_pusher_verdict`; unknown, truncated or anyone else's push falls back to
  `new`): the run builds the branch's code, and the prefix does not stop others pushing to it.
  `run_ticket_implementation` checks it out with `checkout -B` before claude starts,
  because the run itself may only create branches, and the prompt forbids a new PR. Otherwise `new`:
  `<prefix>/issue-N-<slug>-feedback-<epoch>`, created by the run, with a draft PR referencing the
  original. A failed checkout refuses the run (claim released per `on_fail`). Feedback runs are never
  handed off to another project.

Use `assignee: any` (or `me`) and `on_fail.unassign: false`: the issue is usually still assigned to
you from its first implementation.

## `slack` / `cr-qa` (`job-slack-cr-qa.sh`, `lib-cr-qa.sh`)

Reviews and QAs other people's PRs on request. Spec:
`docs/superpowers/specs/2026-11-11-cr-qa-job-design.md`. A message in `channel` (one ID or a list;
every listed channel is read, the oldest eligible request across them is taken, and every reaction
and reply goes to that request's channel; an unreadable channel is reported and skipped, and the run
fails only when none could be read) is a request when
it starts with `trigger_prefix` (default `CR/QA`), has no reaction at all (or only the job's own
claim, when the ledger says it is due again; see self-healing below),
was posted by a `trusted_slack_users` id, holds exactly one PR URL and at most one Jira browse URL, the
PR is in one of the project's `github.repos`, and its ts is not in the job's ledger. One request per
run, oldest first. With no Jira URL the ticket is the one key named across the PR title and head
branch; none or several ⇒ ledger `no-ticket` and a reply in the request's thread.

Sequence: tiers (`slack-react`, `slack-post`, `pr-comment`, `jira-comment`, `jira-transition`,
`security-review`; any missing ⇒ error before anything is claimed) → ticket fetch → status in
`require.statuses` (if set) → `jira_untrusted_reason` (untrusted ⇒ ledger `untrusted`, one ticket comment, no reaction, no model
run) → head SHA (`gh pr view`; the same PR and head already judged from another request ⇒ ledger
`duplicate` and a thread reply pointing at that verdict, no claim) → ledger `claimed`, claim reaction → worktree of the PR head (`refs/pull/<n>/head`, checked
against `headRefOid`) → review → QA → approve. Every verdict (changes requested, review could not
complete, QA failed, QA could not run, approved) is posted as a PR comment and as a reply in the request's Slack
thread; a failed thread reply is an error but does not change the outcome.

Things a reader will otherwise "fix" back:

- **The ledger (`state/jobs/<key>.requests.tsv`), not the reaction, is the dedup key.** The
  connector's add-reaction succeeds when the emoji is already there and reactions don't say who
  added them. A 👀 already present still means "someone else has it". On a stop the claim stays and
  nothing else is added; a human re-requests with a new message, or runs
  `jobs-ctl.sh requeue <key> <pr url | ts>` (the connector cannot remove the claim reaction).
- **Self-healing: transient failures retry, verdicts don't.** Ledger rows are
  `ts, url, ticket, outcome, attempts, head sha, updated` (older rows have the first four). A failure
  before any verdict is posted (fetch, worktree, attachment download, a review that could not
  complete, the head moving during the run, the Jira QA summary, the claim reaction, a watchdog
  TERM) records `retry` and exits 0, so the failure streak never pauses the job for it. A `retry` row
  is due again after `EA_CRQA_RETRY_AFTER` seconds (1800), a `claimed` row at once (the job lock
  means its run died); a due request is picked even though it carries the job's own claim, but any
  other reaction still skips it. After `EA_CRQA_ATTEMPTS` runs (3) the reason is posted and the
  row becomes `error`, which is final. Once an outcome is decided (`decide`), it is written to the
  ledger before anything is posted and a TERM keeps it, so a run interrupted mid-post is never
  retried into a second verdict; after the Jira QA summary the decided outcome is `error` until
  approved.
- **One verdict per PR head.** Requests are keyed by ts, so the same PR posted in two channels ran
  twice and could get two different verdicts (AIA-818). A request whose PR (URL compared
  case-insensitively) already has a verdict at the same head from another request is `duplicate`.
  New commits make it a new head, so a re-request after a push is judged again.
- **Writes retry where repeating is safe.** `pr_comment` tries 3 times (GitHub's "Something went
  wrong" leaves nothing posted). `slack-mcp.sh` retries transport failures before the request
  reached the proxy (DNS, connect, TLS handshake: curl's own `--retry` skips exit 35) for every verb,
  and later failures or an unparseable reply only for replayable verbs (not `send`, which may have
  posted). `lib-jira-api.sh` retries a GET on no response, 429 and gateway errors; never a write.
- **The poster is re-verified by ts.** The connector's channel read is a text blob, and a message
  body can imitate another message's `=== Message from … (U…)` header, so it only nominates a ts.
  That message is read alone (its real header comes first) and the job acts on what that read
  says; if it is not a trusted request for this project the ts is marked `untrusted` (safe: no
  trusted request lives there), so a forged header can neither inject nor suppress a request.
- **A ticket outside `require.statuses` gets no ledger row.** The job moves on to the next-oldest
  request in the same run and retries this one on later runs, so a request posted before its
  ticket reached review is picked up once it does, and never blocks newer requests. Every other
  skip is recorded and ends the run.
- **Any reaction excludes a request**, checked on the channel read and again on the by-ts re-read:
  a human or another tool already acted on it.
- **Don't also `watch` a cr-qa channel.** A `slack` / `watch` job's "detected" status reaction
  defaults to `eyes`, which would mark requests claimed before cr-qa sees them.
- **Review.** One read-only model run runs `/code-review high origin/<base>` through the Skill
  tool (granted `Skill(code-review)`, `Agent`, `ReportFindings`, and Read on the worktree and workdir
  only — `Read(...)` also scopes Grep/Glob, so neither is granted bare) and replies with nonce-bearing
  findings on stdout. It denies Bash, Edit, Write, NotebookEdit, WebFetch and WebSearch: the PR checkout
  can ship skill or agent definitions whose `allowed-tools` or `permissionMode` would widen the run,
  and deny rules hold in every mode; an unmet AC is
  `high`. The `security.command` adapter runs as in `after_pr`, and only findings the PR introduced
  count (`security_introduced`). Severity is case-insensitive; unknown or missing counts as `high`.
  Anything `medium`+ ⇒ the changes-requested verdict, ledger `review-stopped`, after the AC guard below.
  QA still runs first: its result goes on the ticket and into that verdict, never to an approve.
  Not when a finding is from the security adapter or `critical`: QA scripts can execute PR code. A review
  that cannot complete is retried, then an error; never a pass.
- **Adversarial pass (`crqa_adversary`).** A second read-only run, fresh context, with the charge from
  `agents/adversarial-reviewer.md`, challenges design, assumptions, simplicity and implementation. A
  separate bash-started run rather than a subagent, so a skipped pass cannot look like a clean one,
  and it is denied `Agent`/`Skill` too. It can only add findings: it reads an untrusted diff, so
  letting it dispute one would let a PR argue its own findings away. `medium`+ needs a concrete
  failing input or state, so a design or simplicity opinion is `low` and doesn't block; the AC guard
  sees its findings like any other. An unusable reply (not one JSON array ending with the nonce) is
  retried once; a second one skips the pass rather than failing the review, since the pass can only
  add findings. The skip is never silent: `adversary.skipped` puts a note on every verdict
  (`crqa_notes`), approvals included. It has the job's `budget_usd` as its own cap per run.
- **AC guard (cr-qa review and `after_pr` security).** Reviewers flag behaviour a ticket asks for
  (AIA-536: the publisher fallback without a permission recheck, per-reason error codes), and fix
  runs then undo the ticket. A read-only judge run (`ac_guard_prompt`; reads only the ticket and
  `ac_guard_input`'s index/title/severity/file per finding, never evidence or detail, which is model
  text written over a possibly untrusted diff; writes only its verdict) names the conflicting
  findings. Bash (`ac_guard_split`) skips one only when the nonce-checked verdict quotes one whole
  requirement (20+ chars: a list item, paragraph or complete sentence of one; headings and the
  title are not requirements; a substring is not enough), and only a `medium`/`low` finding:
  `critical`, `high` (including cr-qa's unmet-AC findings) and unknown severities always count. A failed or unusable judgment abstains: every
  finding is kept. The ticket text must be trusted, or a ticket edit could suppress findings:
  cr-qa uses its trust-checked `ticket.md`; `after_pr` uses `state/pr-pipeline/<item>/ticket.md`,
  written by implement-next from its one fetch only after the trusted-author gate passed (an
  Approve pick has none, so the guard doesn't run). The queue item is not a source: the
  implementation run rewrites `completed/<item>` and can drop the ticket text.
- **QA scripts are run by bash, not the model.** A model-callable wrapper's log would be forgeable:
  the QA run is allowed `exec.allowed_commands` (e.g. `uv`), which can run arbitrary code. So a plan
  run writes a nonce-bearing run spec (`{runs: [{script, dir, argv}]}`); bash checks `argv[0]` is
  allowlisted, argv names the script and has no option-like argument (anything starting with `-`;
  a flag denylist misses bundled forms like `-cCODE`), `dir` resolves inside the worktree and the target path doesn't already exist (a PR
  symlink there would redirect the copy), then runs it under `qa.timeout` with a minimal env and
  records the exit code. A verify run then follows the written steps and judges each AC. Pass =
  every attached script exited 0 by bash's record **and** every AC `pass`. An AC the verify run
  marks `unverifiable` (a process criterion it cannot see, such as "Token Titans approved the pull
  request": AIA-1316 failed QA on it) is not a failure but never approves either, since the label is
  model output: with no failed AC, QA could not run and names the criteria for a human to check.
- **Script runners are config; the plan only picks one.** `qa.script_runners` maps names to trusted
  commands with a `description`; the plan run names one per script (`runner`), bash looks it up and
  runs `<command> <script>`, so model output never becomes a command. Scripts are written by ticket
  authors for whatever environment they had in mind (AIA-1170's assumed the dev stack), so the plan
  reads the script to choose. A runner's `lock` (`lib-resource-lock.sh`, `state/locks/<name>`; a dead
  holder's lock is reclaimed under a `<name>.reclaim` mkdir mutex, so two waiters never both take it) is the
  one machine-wide lease on a shared resource such as the cloud-agent stack, which one machine can
  run once: pr-pipeline's `qa.server`/`browser` take the same lock from setup until the server stops,
  so a cr-qa run cannot re-point the stack under a pipeline's QA or the reverse.
- **A runner's `prepare` gives scripts the environment their authors had.** Authors write scripts
  for a stack with data in it, and cannot be asked to change that. So a runner may name a
  `prepare` command (config, like the runner itself) that bash runs before each script, under the
  runner's lock and the script's `env -i` environment, for example to seed a company. Its stdout
  is data, never a command: bash keeps `NAME=value` lines whose
  name is in the runner's `exports`, last value wins, and passes them as `env` arguments ahead of
  the fixed variables, so they can never replace `PATH` or `HOME`; validation also refuses names
  that change how programs load (`LD_*`, `DYLD_*`, `BASH_ENV`). A failed or timed-out `prepare`
  records no result, so QA could not run. The exported names (not values) are kept in
  `out/<script>.exports` with the evidence. Design: `docs/specs/2026-12-31-cr-qa-qa-environment-design.md`.
- **QA that could not run is not a QA failure** (ledger `qa-not-run`, "QA could not run"). Bash
  decides it when there is no valid run plan or it refused to run a script. The verify run reads the
  logs of scripts that exited non-zero and may list one in `not_run` when it stopped before testing
  anything (no database, the app failed to load: AIA-1170's local-stack script under the unit-test
  runner); bash accepts that only for a script it saw exit non-zero. Both outcomes block approval, so
  a wrong `not_run` only changes the wording.
- **Only trusted text and scripts.** Comments count only when a `trusted_authors` account wrote
  and last edited them; attachments only when one uploaded them (`.py`/`.sh`, plain file names).
- **Model runs start in an untrusted checkout.** `--setting-sources user --strict-mcp-config` keep
  the PR's `.claude/` hooks/settings and `.mcp.json` from loading, and `env -i` keeps tracker,
  GitHub and Slack credentials out of the run and of anything it executes.
- **Script output stays local**: it can hold secrets, so the Jira comment carries names and exit
  codes only. When QA does not pass, the plan, results, script logs, verdict and reasons are copied
  to `state/cr-qa/<key>/<ticket>-<time>/` (owner-only modes, newest 20 kept), since the run's temp dir is deleted and
  the logs are what tells an environment problem from a defect.

## `github` / `pr-watch` (`job-github-pr-watch.sh`)

Opt-in (add the job). Watches the open PRs the pipeline opened and pushes once when CI turns
failing, a check is stuck past `stuck_after` (default `1h`), or a person posts a new review or
comment. Things not to undo:
- **Which PRs comes from bash-written state only.** Ledger rows (`autopilot-items.tsv`) whose
  pipeline job (`autopilot_pipeline_job`, so a handoff counts for the target project) is in this
  project, looked up by `state/pr-pipeline/<item>/branch` in the project's `github.repos`
  (`gh pr list --head`, fork PRs ignored). Never queue frontmatter. An item with no PR after
  `EA_PR_WATCH_FIND_DAYS` (14) days stops being looked up.
- **Read-only.** `gh api user`, `gh pr list`, one `gh api graphql` query per open PR, each under
  `with_timeout`; jq-free (`--jq`). `gh api user` failing is exit 3 (GitHub unavailable).
- **Push once per condition.** State per PR in `state/jobs/<key>.prs/<owner>~<repo>~<n>`:
  `ci_pushed` / `stuck_pushed` hold the head sha last pushed for (a new head can push again),
  `seen` the newest review/comment time. State is written before the push, so a failed push is
  not retried rather than repeated. Recoveries push nothing.
- **Feedback excludes bots and you**: GraphQL `__typename == Bot`, logins ending `[bot]`, the
  `gh api user` login (the pipeline posts as you) and `ignore_authors`. The job's first run only
  records feedback already on open PRs; a PR found later counts all of its feedback, so a review
  that lands before discovery is still pushed.
- **A queued check with no start time counts from when the job first saw that head**, so it is
  never stuck on first sight.
- **Merged/closed is terminal** (`done=`); that PR is never read again.

## `github` / `pr-rebase` (`job-github-pr-rebase.sh`)

Opt-in (add the job and the `pr-rebase` tier). Rebases your open PRs that conflict with their base,
one per run, oldest first. Things not to undo:
- **This is the plugin's only forced push, and it stays in bash.** `confined-push.sh` is callable by
  models, so it must never learn to force. The job pushes one sha to one branch with
  `--force-with-lease=<ref>:<head it started from>`; a bare lease would trust the remote-tracking ref,
  which any concurrent fetch moves. The resolution run gets no push, `gh`, `checkout -b` or network
  verb, and `git rebase --continue` is allowed without `:*`, so no other rebase form matches.
- **The run's report is not evidence.** Bash checks that the rebase finished, nothing is uncommitted,
  the result contains the fetched base, differs from it (pushing the base's tree would close the PR),
  adds no conflict markers and no stray files, and that `exec.validate` passes on that commit. Then it
  re-reads the PR. git runs through the registered admin dir, not the worktree's own `.git`.
- **Detached worktree.** The local branch ref moves only after the push, by compare-and-swap, so a
  killed run leaves nothing to repair. The previous head is kept in
  `refs/engineer-agent/before-rebase/<branch>`.
- **Only branches that are yours alone**: under `agent.branch_prefix`, and every push made by the gh
  user (`gr_branch_pusher_verdict`), because the run builds the branch's code. Not limited to
  autopilot PRs. PR text never reaches the prompt.
- **Only PRs into the remote's default branch.** The rebase brings the base's code into a run that
  builds it, and another base may hold pushes nobody reviewed. That skips a stack's children too; a
  stack's parent is skipped because rebasing it orphans the commits its children share.
- **`exec.validate` is required and fails closed.** `_exec_command` drops an unusable command with
  only a log line, so the job checks for that before it picks.
- **CI config is compared in bash, by blob.** It must be exactly what `git merge-tree` of the PR and
  the base gives, or the PR is left for you: CI runs with the repo's secrets, and the prompt's rule
  alone enforces nothing. Don't compare diff text instead: it misses a line moved to another job, and
  git config or attributes can blank it. A conflict on a CI path is refused from git's own list of
  conflicted files, since a modify/delete conflict leaves no markers in the merged tree. Other
  files the PR did not touch before are named in the notification, since regenerating may need them.
- **Other users of the branch win.** A live run is found by the branch bash recorded for its item,
  since a pipeline waiting on CI has no worktree, and checked again before the push. A worktree that
  has the branch checked out, or local commits not on origin, also skip the PR. The job's own
  in-flight marker counts toward `max_in_flight`, and it takes no `EA_WORKFLOW_CAPACITY` reservation.
- **Two attempts per head** (`tries` in `state/jobs/<key>.prs/`), counted before the work starts so a
  killed run counts. A nonce-bearing `UNRESOLVED` verdict, or a rebase that leaves nothing, uses both.
  These are not job failures and never pause the job.
- **`mergeable: UNKNOWN` waits for the next run**: GitHub computes it lazily, and listing the PR
  starts that.
- **A rebase drops merge commits**, including the base merges `pr-pipeline.sh` makes for a conflict,
  so their resolutions are redone; the prompt points at the old head for them.

## Optional structured readiness

Set EA_WORKFLOW_READINESS=1 for GitHub implement-next. After selection, a trusted
author and trusted edit history are required for assessment. Use unique lines in
the issue body, for example

    Repository: org/api
    Scope: single
    Dependencies: ready
    Acceptance: invalid requests return 400
    Verification: run request specs

This checks declarations only. Use require.no_open_blockers for live dependencies.
Use multiple or oversized for Scope to request a split. Review the latest decision
under state/readiness/<job>/<owner>/<repo>-<number>.json. A deferred candidate
remains eligible for reassessment and may hold up the next pick. Correct the issue
or exclude it with the selection rule. Assessment grants no approval or claim.
Unset the flag to restore normal selection. Feedback remains unchanged.
