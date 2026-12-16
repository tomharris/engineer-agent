# Durable development workflows for scheduled jobs

[Tracking issue](https://github.com/tomharris/engineer-agent/issues/216) · Proposed implementation plan · 2026-12-15

## Goal

An operator should be able to answer what happened to a selected issue, which commit was verified, what is waiting, and what can safely run next. A restart between a remote write and a local record must preserve work without repeating the write.

Start with GitHub Issues `implement-next` and `address-feedback`. Preserve existing watch, Jira and Slack behavior. Keep the minute tick, deterministic rules, approval listener, confined worktrees, Bash integration adapters and human merge decision.

## Why change the lifecycle

Today `jobs-tick.sh` records handler health. In `lib-confined-run.sh`, a completed queue file triggers draft reconciliation before a detached `pr-pipeline.sh` resolves the PR. A crash can leave a real PR with no local completion, or a local completion with no verified PR. Resume generally requires a recorded stopped head and another push. Separately, two jobs can both observe available capacity before either registers a worker.

The target lifecycle is selection → approval if required → claim → implementation → verified PR → CI → configured verification → review ready → observed merge or closure. A reopened issue adds an attempt to the same history. Track waiting, retry time and human intervention explicitly at each stage. A successful tick remains a scheduler health signal.

## Design decisions to validate

- Use a local SQLite store behind a small controller interface. Prototype Python 3 standard library support on Linux and macOS before making it a runtime dependency. Keep network and agent calls outside transactions.
- Identify a workflow by canonical issue identity. Give attempts, stage executions and queue items independent IDs. Persist target repo, base, branch, PR, full head SHA, policy fingerprint, timestamps, lease owner and generation, counters, evidence references and classified failure. Keep sensitive content out of events.
- Record intent before a side effect. On restart, observe remote state before retrying. Require the current lease generation for transitions. If ownership or remote evidence is ambiguous, preserve work and ask for intervention.
- Preserve the trusted autopilot ledger and ticket snapshot. Queue Markdown remains the human interface. Keep external writes in existing adapters with current autonomy checks. Recheck current permissions on resume. Never infer permission from a historical record.
- No automatic merge, hosted queue, mandatory config migration or rewrite of working shell adapters.

## Delivery and rollout

Start claim revalidation, PR verification and the storage prototype independently. Land each behind existing interfaces. Run the store in observation mode first, compare transitions with legacy records, then opt in one project. Exactly one controller may dispatch a given workflow. During rollback stop admission, drain or reconcile active leases and retain history before restoring legacy dispatch. Never replay historical picks on import.

Use stubbed GitHub, temporary repositories, fake clocks and isolated state in tests. Inject termination after claim, push, PR creation, completion and pipeline launch. Repeat recovery twice and verify one active owner, no duplicate writes and an explained terminal or waiting state. Before broader rollout, exercise a new issue and a reopened issue through review readiness on the pilot. Track time to ready, first-pass acceptance, human interventions, recovered attempts and spend per merged issue. Keep unknown outcomes visible.

## Implementation backlog

### [Recheck GitHub issue eligibility immediately before claim](https://github.com/tomharris/engineer-agent/issues/217)

Phase 1 · Can start independently.

Selection can become stale during approval. Share the rule evaluator in lib-gh-assign-rules.sh with gh-claim.sh and both scheduled and approved entry points.

### Acceptance criteria

- [ ] Refresh state, assignees, board membership and status, exclusions, routing, blockers, linked PR rules and reopen identity as applicable before any mutation.
- [ ] Skip changed eligibility with a reason. Require renewed evaluation if approved content changed. Distinguish API errors from lost races.
- [ ] Add stub tests for board moves, new blockers, changed feedback and unchanged eligible issues. Assert zero writes on stale input.

### [Verify remote PR evidence before completing an implementation](https://github.com/tomharris/engineer-agent/issues/218)

Phase 1 · Can start independently.

In lib-confined-run.sh, reconcile the worker report against Git and GitHub before removing the draft, releasing a claim or reporting success.

### Acceptance criteria

- [ ] Verify target repo, expected base and branch, pushed head, intended issue association and unique open PR. Support feedback on an existing PR.
- [ ] Recover a verified push and PR without a completion file. Preserve ambiguous or partial work for reconciliation. Pass verified SHA to pr-pipeline.sh.
- [ ] Test missing PR, wrong head, multiple PRs, API outage and interruption after PR creation using local Git and stubbed gh.

### [Prototype a transactional workflow and attempt store](https://github.com/tomharris/engineer-agent/issues/219)

Phase 1 · Can start independently.

Introduce a local SQLite interface for workflows, attempts, stage events and leases. Evaluate Python 3 availability against supported installations.

### Acceptance criteria

- [ ] Provide schema versioning, migration backup and rollback instructions. Store full commit IDs and policy fingerprints. Keep tracker text out of events.
- [ ] Enforce unique attempt keys and conditional transitions under concurrent writers. Reject expired owner generations.
- [ ] Test fresh install, upgrade, interrupted transaction and simultaneous writers on supported platforms. Document the runtime decision before enabling dispatch.

### [Record GitHub workflow history across picks, approvals and feedback](https://github.com/tomharris/engineer-agent/issues/220)

Phase 2 · Depends on #219

Instrument job-github-implement-next.sh, the approval path, lib-confined-run.sh and pr-pipeline.sh in observation mode.

### Acceptance criteria

- [ ] Link scheduled runs and reopen cycles to stable issue IDs. Use collision-resistant queue IDs compatible with approval callbacks and retain legacy lookup.
- [ ] Record intent, observed results, failure category and timestamps. Preserve trust decisions in existing trusted sources.
- [ ] Test same-number issues in different repos, duplicate ticks and multiple reopen cycles. Provide a read-only legacy comparison with unknown outcomes and no replay.

### [Reserve project capacity and branch ownership atomically](https://github.com/tomharris/engineer-agent/issues/221)

Phase 2 · Depends on #220

Replace the count-then-start race with transactional reservations across scheduled, approved, resumed and handed-off work.

### Acceptance criteria

- [ ] Define project and job limits explicitly. Serialize writes to a branch. Release compute slots while waiting on CI and reacquire before fixes.
- [ ] Prioritize eligible feedback when capacity is scarce. Preserve server locks and account for shared browser devices.
- [ ] Race two jobs at capacity one, expire a dead worker and reject its late transition. Test handoff and CI wait separately.

### [Reconcile interrupted work and retry transient pipeline failures](https://github.com/tomharris/engineer-agent/issues/222)

Phase 2 · Depends on #217, #218, #221

Add a bounded reconciliation sweep independent of new picks, including failures before stopped_head exists. Document pause and working-hours semantics.

### Acceptance criteria

- [ ] Observe claims, branches, PR state and head before resuming. Handle merged, closed, partial and ambiguous work. Preserve existing push provenance checks.
- [ ] Retry transient API, CI timeout and environment failures with bounded backoff on the same SHA. Invalidate stale evidence on head change. Keep code fixes separately capped.
- [ ] Inject crashes at each write boundary and run recovery twice. Assert no duplicate PR, claim release, notification or ready transition. Exercise opt-in and rollback.

### [Expose workflow outcomes and stage health in jobs status](https://github.com/tomharris/engineer-agent/issues/223)

Phase 2 · Depends on #220

Extend jobs-ctl.sh with a read-only workflow view alongside scheduler receipts.

### Acceptance criteria

- [ ] Show issue, attempt, stage, age, PR, checked SHA, last error and next action. Distinguish idle, deferred, waiting approval, unknown and failed.
- [ ] Separate scheduler streaks from stage failures. Surface repeated downstream failures even when intervening ticks are idle.
- [ ] Test mixed legacy and new records, missing results and a healthy tick with a stopped pipeline. Document metric denominators.

### [Track model spend and enforce aggregate budget reservations](https://github.com/tomharris/engineer-agent/issues/224)

Phase 2 · Depends on #221

Account for implementation, handoff, CI fixes, browser retries and QA across attempts.

### Acceptance criteria

- [ ] Reserve model limits atomically against optional workflow, project-day and global-day ceilings. Document day boundaries and defaults.
- [ ] Reconcile reported usage, distinguish unknown from zero and define conservative handling of interrupted calls. Keep current per-call limits.
- [ ] Test concurrent admission, retry exhaustion, missing usage and rollover. Show spend and remaining allowance in status.

### [Separate browser environment failures from product failures](https://github.com/tomharris/engineer-agent/issues/225)

Phase 3 · Depends on #222

Split browser setup and health checks from exploratory verification in pr-pipeline.sh.

### Acceptance criteria

- [ ] Probe configured dependencies, server readiness, device selection and seeded login through deterministic smoke checks before exploratory work.
- [ ] Retry infrastructure independently without spending a code fix. Preserve sanitized evidence and release resources on every exit.
- [ ] Test unavailable API, port contention, wrong device, failed login and a real failed acceptance criterion. Verify teardown and retry behavior.

### [Expand reusable development profiles into validated jobs](https://github.com/tomharris/engineer-agent/issues/226)

Phase 3 · Can start independently.

Reduce duplication across implementation and feedback definitions while preserving low-level jobs.

### Acceptance criteria

- [ ] Specify inheritance and override rules for schedules, boards, authors, budgets, guards and verification. Reject conflicts and accidental permission expansion.
- [ ] Expose effective config and provenance in preview without running agents or writing to trackers.
- [ ] Use synthetic API, web and legacy backend fixtures. Compare expanded jobs with equivalent explicit config and preserve existing validation.

### [Record acceptance evidence for each verified PR head](https://github.com/tomharris/engineer-agent/issues/227)

Phase 3 · Depends on #218, #220

Compose existing CI, contract, QA and browser stages into optional project and changed-path policies.

### Acceptance criteria

- [ ] Map trusted acceptance criteria to automated, exploratory, manual or unverified evidence. Record the full head SHA and artifact references.
- [ ] Block automatic readiness when required evidence is absent or stale. Preserve current behavior for unconfigured projects and all existing autonomy gates.
- [ ] Test API contracts, browser-required paths, omitted checks and a head change before readiness.

### [Add optional readiness assessment before implementation](https://github.com/tomharris/engineer-agent/issues/228)

Phase 3 · Depends on #217, #220

Identify unclear acceptance criteria, unavailable dependencies and oversized or cross-repository work before spending the full implementation budget.

### Acceptance criteria

- [ ] Use trusted content only. Record implement, clarify, split, blocked or manual with rationale and proposed verification.
- [ ] Assessment may narrow eligibility only. Keep ambiguous work visible for human triage without mutating tracker state.
- [ ] Test ambiguous scope, wrong repository, unavailable assessment and a clear single-repository issue. Keep disabled by default.

### [Design coordinated multi-repository development attempts](https://github.com/tomharris/engineer-agent/issues/229)

Phase 4 · Depends on #227, #228

Write a design and fixture-driven simulation for a shared product issue that needs producer and consumer PRs. Defer live dispatch to a separate decision.

### Acceptance criteria

- [ ] Specify parent claim ownership, per-repository permissions, budgets, dependency ordering and head-specific combined verification.
- [ ] Distinguish a wrong-repo handoff from multiple required changes. Require explicit human approval for coordinated execution.
- [ ] Simulate partial completion, changed producer contract and closed child PR. Document recovery without duplicate claims or automatic merge.
