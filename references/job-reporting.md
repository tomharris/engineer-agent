# Scheduled job reporting

Read `~/.local/share/engineer-agent/engineer.yaml`. If missing, report the following and stop.

> Config not found. Run `/engineer-agent setup` to initialize engineer-agent.

Jobs live under `projects.<slug>.jobs`. The dispatcher (`scripts/jobs-tick.sh`) checks them
every minute. Only `watch` jobs discover new work.

Print the requested script's output without recomputing it. For `jobs list` and the table
already included in `status`, use these rules.

- Distinguish current state (idle, running, paused or invalid) from the last receipt.
  Point out invalid reasons and the first error for each non-ok receipt.
- The table shows each job's kind, interval, last run and next due time. A window marked
  `(job)` comes from its own hours/days or `window: always`. A `(default)` window comes
  from `agent.jobs.default_window`. No window line means unrestricted scheduling.
- With no jobs, explain that nothing discovers new work. Point to the `jobs:` example in
  `config/engineer.example.yaml` and `scripts/install-jobs.sh`.
