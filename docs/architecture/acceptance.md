## Optional acceptance evidence

Place a trusted JSON array in $EA_AGENT_DIR/acceptance/<slug>.json to require
Python 3 and an evidence check before automatic readiness. For example

    [
      {"criterion":"build", "stage":"ci"},
      {"criterion":"consumer schema", "stage":"contract/schema", "path":"api/*"},
      {"criterion":"navigation", "stage":"browser", "path":"web/*"},
      {"criterion":"request suite", "stage":"qa"},
      {"criterion":"visual review", "stage":"manual", "required":false}
    ]

Criteria are operator-defined stage mappings. CI requires a passing rollup
with a pass row. Contract names must match a successful check in this pass.
QA requires passing automated requests without failures. Browser records
exploratory evidence. Manual and unverified stages require human attention
and block readiness unless explicitly optional. A path uses case-sensitive
fnmatch on both sides of renames, with * spanning directories.

Inspect evidence/<full-head>/report.json and its artifacts in the item's
pipeline directory. Reruns replace the same head's report. A missing stage
or stale head blocks automatic readiness. Existing autonomy and readiness
settings still apply. Keep the policy and artifacts private. Remove the
policy to disable this additional gate.
