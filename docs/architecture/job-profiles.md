# Preview development profiles

Use Python 3.9+ with PyYAML for this offline authoring step. Keep profiles
in a separate, trusted YAML source. See tests/fixtures/profiles.yaml.

    python3 scripts/job_profiles.py < development.yaml

Review stdout privately. It contains the full expanded YAML, including any
secrets in the input. Stderr lists inherited keys per job. Copy the reviewed
jobs into engineer.yaml. Runtime jobs continue to use the existing parser.
The preview validates a temporary configuration with jobs_validate. It
does not dispatch jobs or contact trackers.

Each GitHub development job selects one profile and supplies its own id,
action and selection/claim rules. The profile fixes integration, schedule
(including window), board, base branch, guards and after_pr verification.
Omitted settings keep normal scheduler defaults. Only a subset of trusted
authors or a lower positive budget may override explicit profile values.
There is no recursive merge. Conflicting fields, duplicate keys and unknown
profiles fail preview. Explicit jobs bypass expansion and share validation.
