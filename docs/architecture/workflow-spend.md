# GitHub workflow budgets

Set the same environment variable for the scheduler, approval listener and
status shell, then restart both services. Python 3.9+ with sqlite3 is required.

    export EA_WORKFLOW_BUDGET='{"workflow":"30","project":"60","global":"100"}'
    scripts/jobs-ctl.sh workflows

Unset disables accounting. An empty JSON object enables tracking without
aggregate limits. Each omitted ceiling is unlimited. Use nonnegative USD
amounts with up to six decimal places. Project sets one daily allowance
for each project. Global covers all projects sharing this local state directory.
Days start at midnight UTC. A call belongs to its admission day. Workflow
covers the lowercase GitHub issue across attempts, reopenings and handoffs.
A handoff charges the destination project and the original workflow.

Before implementation, fixes, browser runs, QA and acceptance review, the
controller reserves the existing per-call maximum under a SQLite write
lock in state/spend.db. A refusal prevents that model invocation. Existing
stage failure handling applies. Inspect the job log for budget exhaustion.
External commands such as custom security scanners are outside this ledger.

A final model result with numeric total_cost_usd replaces the reservation,
including explicit zero or an overrun. Actual costs round up to microdollars.
An absent result, malformed usage or interruption leaves the full reservation
charged as unknown indefinitely. No lease timeout refunds it. Status shows
reported spend, unresolved reservations and remaining allowance separately.
Daily balances reset at midnight. Review unresolved calls before raising the
workflow ceiling. Never remove the ledger while workers are active.
