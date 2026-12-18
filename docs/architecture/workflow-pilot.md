# GitHub workflow pilot

Use one isolated state directory and one dispatcher. Follow workflow-store.md
for runtime checks and rollback. Start with observation only. Compare the
ledger, queue and PR against history before enabling capacity and recovery.
Run the workflow-store, github-implement-next, github-address-feedback and
pr-pipeline suites before a pilot. Check a new issue and a reopened issue
through review readiness. Leave merging to the reviewer.

    python3 -B scripts/workflow_history.py "$EA_AGENT_DIR/state" compare |
      python3 -B scripts/workflow_pilot.py

The report covers retained attempts, including feedback cycles. Ready times
are seconds from queued to first ready. First pass counts one pipeline start
on the ready head without recorded failures or retries. Recovered counts
ready attempts following retry or interruption. Interventions count recorded
approvals, rejections and holds. Unknown counts missing history, incomplete
intent without readiness and unavailable or reversed readiness timing.
Other unfinished attempts stay in the denominator. Missing observations can
bias every measure. Inspect individual attempts with jobs-ctl.sh workflows.

For each distinct merged issue, match its workflow spend in budget-enabled
status. Sum reported costs and divide by matched merged issues only when
coverage is complete and unknown reservations are zero. Otherwise report
incomplete spend. Record the observation window and outstanding issues.

Before expanding, check one claim and one active owner after each restart,
verify the checked commit against GitHub, and investigate every unexplained
outcome. Stop admission and drain workers before changing dispatch modes.
