# Autopilot and feedback failures, December 14–18

## What finished

Snapshot through December 18, 2026 at 21:53:53 UTC. Source files are
`~/.local/share/engineer-agent/state/jobs.log` and the corresponding
`state/pr-pipeline/<item>/` reports. Times below are UTC. Match by pick filename,
including the feedback suffix, since jobs interleave and one issue can have several picks.
Exclude empty polls and pipelines picked before December 14.

Of 28 picks, 18 reached PR ready, 4 rolled back before a pipeline, 5 last
stopped in the pipeline and 1 (#6450 feedback) was still running. These are
attempts, not unique tickets. One ready result (#6421 feedback) left all requested
operations undone.

- Six scheduler errors comprise four rollbacks and two retained claims. Both
  retained claims later reached ready.
- Fourteen pipeline stops affected eleven picks. Six of those picks later reached
  ready. Three stops found no PR, ten were browser stops and one was CI.
  The errors and stops overlap. The scheduler can finish before QA starts.
- Five picks last stopped. December 14 feedback for #6378, #6327 and #6326 had
  no PR. December 18 autopilot for #6450 failed browser QA and feedback for
  #6327 stopped in checkout. A later, separate #6378 pick reached ready.

## Incident evidence

| Job and timestamp | Why work stopped or appeared complete | Later evidence |
|---|---|---|
| Protopipe autopilot, Dec 14 13:04, 16:03, 17:04 | #6428 required tenant data to reproduce a visibility issue safely. #6444 mixed support requests with an underspecified report bug. Rollback made the same unchanged issue eligible twice. | No later ready result for either in this window. |
| Web feedback, Dec 14 16:04 and 16:35 | #6378 lacked headless Drive access and a bulk transfer path for 625 silhouettes. First run rolled back. Second wrote a partial completion without a PR. | Dec 18 the dedicated import command succeeded, PR #546 ready. |
| Web feedback, Dec 14 18:08 and 18:39 | #6327 appeared largely addressed on main. #6326 conflicted with an intentional removal. Both wrote completion records without changes and the pipeline found zero PRs. | #6326 needs a product decision. Later #6327 feedback produced PR #547. |
| Protopipe feedback, Dec 14 21:50 | #6421 needed production and Postmark operations. The existing PR passed CI on its unchanged head, masking the unexecuted requests. | PR #8862 readiness says nothing about those operations. |
| Web feedback, Dec 15 17:12 and 17:40 | #6439 and #6434 pushed PRs but left untracked PR body files (.pr-body.md and .git-pr-body.tmp). Clean checkout verification held both claims. | Both resumed and eventually reached ready. #6439 also lacked a captured validation exit status. |
| Web feedback, Dec 14 19:57 and 20:29 | #6317 and #6316 hit industry GraphQL 500s. #6316 reported a GeoPoint type mismatch. A reload problem is plausible but unproven. Neither fix worker changed web code. | Both ready that evening. |
| Web feedback, Dec 16 14:44, 14:58, 18:03 and autopilot, Dec 18 14:28 | #6434, #6439 and #6435 had upstream sign-in or API failures and the heal command failed. #6457 saw GraphQL 502s and remained blocked after healing. See browser-env-1.md. | All four eventually ready. The reports do not establish the underlying service outage cause. |
| Web feedback, Dec 16 22:42 | #6434 had real layout failures including overflow and broken words. QA still failed after one fix. The first report survives, the retest report was subsequently overwritten. | Ready Dec 17. Exact remaining defect uncertain. |
| Web autopilot, Dec 18 20:10 | #6457 lacked a career with validated moves. An unexercised condition triggered a fix attempt with no push. | Ready 20:56. |
| Web feedback, Dec 18 20:07 | #6327 Build failed fetching the merge ref during actions/checkout. Repeated TLS and pack errors preceded project execution. See ci-failure.log. | Local validation passed. No successful CI rerun recorded by cutoff. |
| Web autopilot, Dec 18 15:24 and 20:26 | #6450 first had disputed or incomplete browser evidence. A later run fixed one stale result source, then reproduced disagreement after guided Sage. The worker found no shared persistence path in the web contract. | API ownership needs confirmation. Feedback pushed da936650 but explicitly left fresh-account and viewport checks undone. |

Earlier scheduler errors reinforce the same design. Dec 7 #6402 could not sign a
commit without a terminal and #6412 lacked the admin foundation on main.
Dec 8 #6418 lacked analytics decisions. Dec 11 #6441 could neither verify a
compatible release nor update dependencies under the command policy. Release
availability was unknown.

## GitHub coverage

Tracked under [#216](https://github.com/tomharris/engineer-agent/issues/216). Issue numbers below refer to engineer-agent. Incident numbers above refer to product tickets.

| Area | Existing open work | New gap ticket |
|---|---|---|
| Unclear scope and repeated claims | [#228](https://github.com/tomharris/engineer-agent/issues/228) assesses readiness before implementation | [#242](https://github.com/tomharris/engineer-agent/issues/242) records blockers discovered during work and suppresses unchanged retries |
| CI transport errors | [#224](https://github.com/tomharris/engineer-agent/issues/224) tracks spending across retries. Completed #222 handles timeouts | [#243](https://github.com/tomharris/engineer-agent/issues/243) handles failed checkout steps |
| Browser QA | [#225](https://github.com/tomharris/engineer-agent/issues/225) covers environment health and recovery. [#227](https://github.com/tomharris/engineer-agent/issues/227) gates readiness on evidence | [#244](https://github.com/tomharris/engineer-agent/issues/244) handles missing scenario data and preserves retest evidence |
| Headless tools | [#226](https://github.com/tomharris/engineer-agent/issues/226) covers reusable configuration and #228 covers assessment | [#245](https://github.com/tomharris/engineer-agent/issues/245) checks actual worker capabilities |
| Cross-repository dependencies | [#229](https://github.com/tomharris/engineer-agent/issues/229) covers design and simulation alongside #227 and #228 | Live dispatch remains a separate decision |

## Proposed changes in delivery order

### 1. Record what remains before releasing or advancing a claim

Keep the PR evidence checks in `scripts/lib-implementation-pr.sh` (#218).
They now reject unchanged heads with completion reports. #238 already moves
PR bodies out of the checkout. Keep rejecting arbitrary untracked files.

In `scripts/job-github-implement-next.sh`, check explicit dependencies, current
feedback, required assets and configured capabilities before claiming. Route
investigations to the existing read-only path where enabled. For blockers
discovered during implementation, accept a bounded worker report with disposition,
unmet criteria, evidence references and the specific input needed. Treat it as
untrusted. Only the controller may change claims, authorize writes or mark ready.

- For clean, independently confirmed no-work outcomes, persist a reason such as
  needs clarification, operations required, missing dependency or already addressed
  before releasing the owned claim. Keep already-addressed work pending evidence
  or human confirmation. Never start QA against an unrelated existing PR.
- Skip repeat picks by repository, issue, job and reopen cycle while the relevant
  content and dependency fingerprints are unchanged. Exclude the agent's own claim
  changes. Recheck on new feedback, capability changes or explicit resume.
  Keep uncertain remote effects and dirty worktrees in reconciliation.
- For verified pushes, record pending criteria separately. Capture validation exit
  status and SHA in a controller-owned wrapper. Require evidence for mandatory
  checks before ready. For #6450, test both flow orders on separate fresh accounts
  and compare persisted results across pages. If the API lacks the required write,
  hand off a reproducible contract case and resume when the dependency lands.

Persist the local outcome atomically outside disposable drafts. Surface it in
`scripts/workflow_status.py` alongside scheduler and PR status. Mirror events to
the [workflow store](../architecture/workflow-store.md) when enabled. No
workflows.db was present in this installation. Keep file-only operation working.

### 2. Separate environment, coverage and product failures

In `scripts/pr-pipeline.sh`, extend the existing locked heal and same-head retest.
The configured heal checks /up inside the API container. Probe GraphQL through
the served web URL and verify the required login or fixture before spending a
browser attempt. Record each heal step's exit status. Compare ambiguous errors
against the base under the same conditions before attributing them to the branch.

- On shared failure, heal once and re-probe. If still unhealthy, defer affected
  jobs together with bounded backoff. Resume only on a healthy probe and matching
  head. Preserve code-fix budgets and suppress defect comments on infrastructure failures.
- #240 already directs QA to attempt every criterion and distinguish missing
  data. Record pass, observed failure, blocked or untested per criterion.
  Supply deterministic fixtures for validated moves, accounts and career videos.
  Retry missing coverage with fixtures. Escalate unresolved required checks.
- Only observed branch defects enter the fix loop. Archive every report and
  serve log by attempt and SHA before retrying, including the final failed retest.
  Compare unresolved criteria across attempts. Stop on no progress with the
  actual blocker instead of only reporting that nothing was pushed.

### 3. Classify CI before charging a fix

After ci_logs and before charge_fix, recognize checkout transport failures from
the failed step and error signature. For a confirmed transient failure only,
recheck PR identity and head, then rerun the failed job once if authorized.
Otherwise surface a rerun request. Persist the retry against the head and run ID
to avoid duplicates on restart. Require fresh passing checks. Mixed failures,
conflicts and unknown errors need separate diagnosis.

### 4. Make capabilities explicit

Generalize the #6378 importer pattern into project-configured, narrowly scoped
commands with input checks. Check noninteractive signing readiness without
disabling signing. Provide approved dependency metadata and update commands
where needed. Keep production operations outside the implementation worker.

## Verification before rollout

Replay sanitized incidents in temporary repositories with fake external services
and a fixed clock. Start with failing boundary tests for these outcomes.

- Two unchanged #6444 polls yield one claim and one retained explanation.
  New evidence permits one new attempt. Dirty work still retains its claim.
- #6421 cannot mark the existing PR ready. A verified partial #6450 push can run
  QA but cannot satisfy missing required checks by itself.
- A healthy /up with GraphQL 502 spends zero code fixes. A missing fixture
  remains visible. A real layout regression reaches the fix loop and both
  reports survive a restart.
- A checkout transport failure yields at most one authorized rerun and zero
  commits. A test assertion failure stays on the code path. A moved head
  invalidates stale results.

Track repeated unchanged claims, no-push fixes by cause, recovery on the same
head and ready outcomes with unmet requirements. Compare against this snapshot
before increasing retry limits or enabling automatic external actions.
