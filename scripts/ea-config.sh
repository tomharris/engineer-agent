#!/bin/bash
# ea-config.sh — normalize engineer.yaml into a flat, greppable view for the scripted pollers.
#
# WHY A NORMALIZER RATHER THAN LETTING EACH SCRIPT READ THE YAML: the rules that turn raw config
# into effective config are subtle: tracker inference, the investigation REPLACE-not-merge override
# (references/ticket-kind.md), the agent-vs-project Slack workspace fallback, and the per-source
# "is this even configured" test. Restating those in each collector would recreate exactly the
# drift CLAUDE.md warns about. Resolve them ONCE, here, and let every consumer grep the result.
#
# SECURITY — this deliberately emits a CURATED view, not the whole document. agent.notify.ntfy.*
# (topic, command_topic, auth_token) is omitted: on public ntfy.sh a topic name is effectively a
# password, and a poller has no use for one (notify.sh resolves its own settings via lib-ntfy.sh).
# Keeping secrets out of the normalized view means the output can be logged, cached in a variable,
# or dumped while debugging without leaking the remote-approval credential.
#
# Usage:
#   ea-config.sh dump                 all normalized keys
#   ea-config.sh projects             one project slug per line
#   ea-config.sh get <path>           a single scalar
#   ea-config.sh list <path>          a list, one item per line
#   ea-config.sh sources <slug>       "<source>\t<configured|skipped:<reason>>" per source
#   ea-config.sh kind-list <key> [slug]  effective investigation list (jira_types, github_labels,
#                                     title_keywords); agent-level when no slug
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib-paths.sh
. "${SCRIPT_DIR}/lib-paths.sh"
# shellcheck source=lib-yaml.sh
. "${SCRIPT_DIR}/lib-yaml.sh"

# Shipped investigation defaults. These MUST match references/ticket-kind.md and
# config/engineer.example.yaml; tests/ea-config.test.sh pins them against the example file so the
# three cannot drift apart.
DEFAULT_JIRA_TYPES="Spike Decision Task"
DEFAULT_GITHUB_LABELS="spike research investigation decision adr rfc discovery"
DEFAULT_TITLE_KEYWORDS="spike decision adr rfc investigate research evaluate compare assess determine"

# Parse the document once. Every lookup below reads this cache instead of re-running awk, which
# matters: a 6-project config with 5 sources each would otherwise re-parse the file ~100 times per
# poll.
YAML_DUMP_CACHE="$(yaml_dump "$EA_CONFIG_FILE")"
export YAML_DUMP_CACHE

_get()  { yaml_get "$1"; }
_list() { yaml_get_list "$1"; }
_has()  { yaml_has_list "$1"; }

# _emit_list <out_path> <yaml_path> — copy a list through, preserving the empty-vs-absent
# distinction so downstream consumers can still tell "explicitly disabled" from "not set".
_emit_list() {
  local out="$1" src="$2" n=0 item
  while IFS= read -r item; do [ -n "$item" ] || continue; printf '%s[]=%s\n' "$out" "$item"; n=1; done < <(_list "$src")
  [ "$n" -eq 0 ] && _has "$src" && printf '%s[]#empty\n' "$out"
  return 0
}

# _effective_kind_list <slug> <key> <shipped default...>
# references/ticket-kind.md: effective(k) = projects.<slug>.investigation.k ?? agent.investigation.k
#                                        ?? shipped default
# REPLACE, not merge — a project narrows a list by restating it, which is the operation that fixes a
# false positive. An explicitly empty list DISABLES that tier, which is why presence (not just
# content) is tested here; collapsing empty into absent would make the tier impossible to switch off.
_effective_kind_list() {
  local slug="$1" key="$2" shipped="$3" src="" w
  if _has "projects.${slug}.investigation.${key}"; then src="projects.${slug}.investigation.${key}"
  elif _has "agent.investigation.${key}";          then src="agent.investigation.${key}"
  fi
  if [ -n "$src" ]; then
    local n=0 item
    while IFS= read -r item; do [ -n "$item" ] || continue; printf '%s\n' "$item"; n=1; done < <(_list "$src")
    # Present but empty => the tier is deliberately off. Emit nothing, and do NOT fall back.
    return 0
  fi
  for w in $shipped; do printf '%s\n' "$w"; done
}

# _tracker <slug> — explicit projects.<slug>.tracker, else inferred: a jira section wins, then a
# github.issues section, else none.
_tracker() {
  local slug="$1" t
  t="$(_get "projects.${slug}.tracker")"
  if [ -n "$t" ]; then printf '%s' "$t"; return 0; fi
  if grep -q "^projects\.${slug}\.jira{}$" <<< "$YAML_DUMP_CACHE"; then printf 'jira'; return 0; fi
  if grep -q "^projects\.${slug}\.github\.issues{}$" <<< "$YAML_DUMP_CACHE"; then printf 'github-issues'; return 0; fi
  printf 'none'
}

# _source_state <slug> <source> — "configured" or "skipped:<reason>".
#
# The single source of truth for whether a source is set up: the collectors skip a source that is
# not, `watch` job validation rejects one, and `status` reports coverage only for configured ones.
_source_state() {
  local slug="$1" src="$2" tracker; tracker="$(_tracker "$slug")"
  case "$src" in
    github)
      [ -n "$(_get "projects.${slug}.github.owner")" ] || { printf 'skipped:no github section configured'; return 0; }
      [ -n "$(_list "projects.${slug}.github.repos")" ] || { printf 'skipped:github.repos is empty'; return 0; }
      [ -n "$(_get "projects.${slug}.github.review_requested_for")" ] || { printf 'skipped:github.review_requested_for is unset'; return 0; }
      printf 'configured' ;;
    github_issues)
      [ "$tracker" = "github-issues" ] || { printf 'skipped:tracker is %s' "$tracker"; return 0; }
      [ -n "$(_get "projects.${slug}.github.issues.assignee")" ] || { printf 'skipped:no github.issues section'; return 0; }
      printf 'configured' ;;
    slack)
      [ -n "$(_list "projects.${slug}.slack.channels")" ] || { printf 'skipped:slack.channels is empty'; return 0; }
      printf 'configured' ;;
    jira)
      [ "$tracker" = "jira" ] || { printf 'skipped:tracker is %s, no jira section' "$tracker"; return 0; }
      printf 'configured' ;;
    slite)
      grep -q "^projects\.${slug}\.slite{}$" <<< "$YAML_DUMP_CACHE" || { printf 'skipped:no slite section configured'; return 0; }
      [ -n "$(_list "projects.${slug}.slite.doc_labels")" ] || { printf 'skipped:slite.doc_labels is empty'; return 0; }
      printf 'configured' ;;
    *) printf 'skipped:unknown source' ;;
  esac
}

# --- Scheduled jobs (scripts/jobs-tick.sh) -----------------------------------------------------
# The (integration:action) pairs the dispatcher has a handler for. Single source of truth: jobs
# naming anything else are reported unsupported and never run.
JOBS_SUPPORTED="slack:watch github:watch github-issues:watch jira:watch slite:watch slack:cr-qa jira:implement-next github-issues:implement-next github-issues:address-feedback github:pr-watch github:pr-rebase"

# _emit_jobs <slug> — shape only; semantic validation lives in lib-jobs.sh.
# Keyed by index, not id: a duplicate or malformed id must still reach the validator to be reported.
_emit_jobs() {
  local slug="$1" n i p integ action
  n="$(yaml_seq_len "projects.${slug}.jobs")"
  [ "${n:-0}" -gt 0 ] 2>/dev/null || { printf 'projects.%s.job_count=0\n' "$slug"; return 0; }
  printf 'projects.%s.job_count=%s\n' "$slug" "$n"
  i=0
  while [ "$i" -lt "$n" ]; do
    p="projects.${slug}.jobs[${i}]"
    integ="$(_get "${p}.integration")"; action="$(_get "${p}.action")"
    printf 'projects.%s.job.%s.id=%s\n'          "$slug" "$i" "$(_get "${p}.id")"
    printf 'projects.%s.job.%s.integration=%s\n' "$slug" "$i" "$integ"
    printf 'projects.%s.job.%s.action=%s\n'      "$slug" "$i" "$action"
    printf 'projects.%s.job.%s.every=%s\n'       "$slug" "$i" "$(_get "${p}.every")"
    printf 'projects.%s.job.%s.hours=%s\n'       "$slug" "$i" "$(_get "${p}.hours")"
    printf 'projects.%s.job.%s.window=%s\n'      "$slug" "$i" "$(_get "${p}.window")"
    printf 'projects.%s.job.%s.budget_usd=%s\n'  "$slug" "$i" "$(_get "${p}.budget_usd")"
    printf 'projects.%s.job.%s.pause_after_failures=%s\n' "$slug" "$i" "$(_get "${p}.guards.pause_after_failures")"
    printf 'projects.%s.job.%s.auto_resume_after_hours=%s\n' "$slug" "$i" "$(_get "${p}.guards.auto_resume_after_hours")"
    printf 'projects.%s.job.%s.max_in_flight=%s\n' "$slug" "$i" "$(_get "${p}.guards.max_in_flight")"
    printf 'projects.%s.job.%s.daily_cap=%s\n'     "$slug" "$i" "$(_get "${p}.guards.daily_cap")"
    printf 'projects.%s.job.%s.thread_ttl=%s\n'    "$slug" "$i" "$(_get "${p}.thread_ttl")"
    printf 'projects.%s.job.%s.stuck_after=%s\n'   "$slug" "$i" "$(_get "${p}.stuck_after")"
    printf 'projects.%s.job.%s.base_branch=%s\n'   "$slug" "$i" "$(_get "${p}.base_branch")"
    printf 'projects.%s.job.%s.adversary=%s\n'     "$slug" "$i" "$(_get "${p}.adversary")"
    _emit_subtree "$slug" "$i" board
    _emit_subtree "$slug" "$i" after_pr
    printf 'projects.%s.job.%s.channel=%s\n'        "$slug" "$i" "$(_get "${p}.channel")"
    printf 'projects.%s.job.%s.trigger_prefix=%s\n' "$slug" "$i" "$(_get "${p}.trigger_prefix")"
    printf 'projects.%s.job.%s.transition=%s\n'     "$slug" "$i" "$(_get "${p}.transition")"
    _emit_subtree "$slug" "$i" reactions
    _emit_subtree "$slug" "$i" security
    _emit_subtree "$slug" "$i" qa
    _emit_subtree "$slug" "$i" require
    case " $JOBS_SUPPORTED " in
      *" ${integ}:${action} "*) printf 'projects.%s.job.%s.supported=1\n' "$slug" "$i" ;;
      *)                        printf 'projects.%s.job.%s.supported=0\n' "$slug" "$i" ;;
    esac
    _emit_list "projects.${slug}.job.${i}.days"  "${p}.days"
    _emit_list "projects.${slug}.job.${i}.channel" "${p}.channel"
    _emit_list "projects.${slug}.job.${i}.watch" "${p}.watch"
    _emit_list "projects.${slug}.job.${i}.trusted_authors" "${p}.trusted_authors"
    _emit_list "projects.${slug}.job.${i}.capability_probes" "${p}.capability_probes"
    _emit_list "projects.${slug}.job.${i}.trusted_slack_users" "${p}.trusted_slack_users"
    _emit_list "projects.${slug}.job.${i}.ignore_authors" "${p}.ignore_authors"
    _emit_rules "$slug" "$i"
    i=$((i+1))
  done
}

# _emit_subtree <slug> <idx> <key> — a job's mapping (board, after_pr) verbatim, so unknown keys
# reach the validator, as with rules.
_emit_subtree() {
  printf '%s\n' "$YAML_DUMP_CACHE" | awk -v src="projects.$1.jobs[$2].$3" -v dst="projects.$1.job.$2.$3" '
    index($0, src) == 1 && substr($0, length(src) + 1, 1) ~ /^[.{]$/ { print dst substr($0, length(src) + 1) }'
}

# _emit_rules <slug> <idx> — the job's `rules` subtree copied verbatim (jobs[i].rules[j] ->
# job.i.rule.j). Verbatim rather than curated so lib-assign-rules.sh can reject an unknown key: a
# mistyped `requires:` must not silently become a rule with no predicates.
_emit_rules() {
  local slug="$1" i="$2"
  printf 'projects.%s.job.%s.rule_count=%s\n' "$slug" "$i" "$(yaml_seq_len "projects.${slug}.jobs[${i}].rules")"
  printf '%s\n' "$YAML_DUMP_CACHE" | awk -v src="projects.${slug}.jobs[${i}].rules[" -v dst="projects.${slug}.job.${i}.rule." '
    index($0, src) == 1 {
      rest = substr($0, length(src) + 1)
      n = index(rest, "]")
      print dst substr(rest, 1, n - 1) substr(rest, n + 1)
    }'
}

# _emit_contract_checks <slug> — projects.<slug>.contract_checks verbatim (contract_checks[i] ->
# contract_check.i), so jobs_validate_contract_checks can reject an unknown or missing key. A
# mapping or scalar where the list belongs is flagged rather than dropped.
_emit_contract_checks() {
  local slug="$1"
  printf 'projects.%s.contract_check_count=%s\n' "$slug" "$(yaml_seq_len "projects.${slug}.contract_checks")"
  printf '%s\n' "$YAML_DUMP_CACHE" | awk -v src="projects.${slug}.contract_checks" -v dst="projects.${slug}.contract_check." -v flag="projects.${slug}.contract_checks_not_list=1" '
    index($0, src "[") == 1 {
      rest = substr($0, length(src) + 2); n = index(rest, "]")
      print dst substr(rest, 1, n - 1) substr(rest, n + 1)
    }
    (index($0, src ".") == 1 || index($0, src "=") == 1) && !bad { bad = 1; print flag }'
}

cmd_projects() { yaml_keys projects; }

_dump_uncached() {
  local slug w

  # --- agent-level, with the defaults the skills currently state in prose -------------------
  local v
  v="$(_get agent.branch_prefix)";       printf 'agent.branch_prefix=%s\n'      "${v:-engineer-agent}"
  v="$(_get agent.max_pr_files)";        printf 'agent.max_pr_files=%s\n'       "${v:-50}"
  v="$(_get agent.max_issue_age_days)";  printf 'agent.max_issue_age_days=%s\n' "${v:-0}"
  v="$(_get agent.slack.method)";        printf 'agent.slack.method=%s\n'       "${v:-spy}"
  v="$(_get agent.slack.bin)";           printf 'agent.slack.bin=%s\n'          "${v:-spy}"
  printf 'agent.slack.workspace=%s\n'    "$(_get agent.slack.workspace)"
  # Identity, used ONLY by scripts/poll-slack.sh: as state for the "is this aimed at me?" judgment,
  # and to drop the user's own messages deterministically before any judgment is paid for. Optional
  # — absent, the judgment leans on the configured keywords alone and is correspondingly weaker.
  printf 'agent.slack.user_name=%s\n'    "$(_get agent.slack.user_name)"
  printf 'agent.slack.user_id=%s\n'      "$(_get agent.slack.user_id)"
  # Status-reaction map (scripts/slack-event.sh): a closed set of events, emoji names only.
  # implementing/pr_opened are reserved for Slack-origin tickets; nothing fires them yet.
  for v in detected drafted posted rejected implementing pr_opened; do
    printf 'agent.slack.reactions.%s=%s\n' "$v" "$(_get "agent.slack.reactions.${v}")"
  done
  _emit_list agent.autonomy.auto_execute agent.autonomy.auto_execute
  # Verbatim, so lib-jobs.sh can reject an unknown key (a mistyped `hour:` would otherwise leave
  # every job without its own window running around the clock).
  printf '%s\n' "$YAML_DUMP_CACHE" | awk -v p="agent.jobs.default_window" '
    index($0, p) == 1 && substr($0, length(p) + 1, 1) ~ /^[.{]$/'

  # --- Jira / Slite REST access (scripts/poll-jira.sh, scripts/poll-slite.sh) ----------------
  # POINTERS ONLY, never the credential itself. The token lives in the Keychain, a 0600 file, or an
  # env var, and lib-secret.sh resolves it at use time — see the SECURITY note at the top of this
  # file for why the normalized view must stay safe to log.
  printf 'agent.jira.site=%s\n'            "$(_get agent.jira.site)"
  printf 'agent.jira.email=%s\n'           "$(_get agent.jira.email)"
  printf 'agent.jira.api_token_env=%s\n'   "$(_get agent.jira.api_token_env)"
  printf 'agent.jira.api_token_file=%s\n'  "$(_get agent.jira.api_token_file)"
  printf 'agent.jira.story_points_field=%s\n' "$(_get agent.jira.story_points_field)"
  # API v2, not v3, and this is deliberate: v3 returns `description` as an Atlassian Document
  # Format object, which would mean reconstructing prose from a JSON tree in bash. v2 returns it as
  # text, which is what a queue item's ### Description needs. Both are supported on Jira Cloud.
  v="$(_get agent.jira.api_base)";  printf 'agent.jira.api_base=%s\n'  "${v:-/rest/api/2}"
  v="$(_get agent.slite.api_base)"; printf 'agent.slite.api_base=%s\n' "${v:-https://api.slite.com/v1}"
  printf 'agent.slite.api_key_env=%s\n'    "$(_get agent.slite.api_key_env)"
  printf 'agent.slite.api_key_file=%s\n'   "$(_get agent.slite.api_key_file)"

  # --- TypeSafe (scripts/lib-typesafe.sh) ---------------------------------------------------
  # Pointers only, same rule as Jira/Slite above: the key lives in the Keychain, a 0600 file, or an
  # env var. Used ONLY by the scripted Slack collector, to turn "is this a question directed at me?"
  # into four probabilities bash can threshold. Omit the block and Slack polling stays model-driven.
  printf 'agent.typesafe.api_key_env=%s\n'  "$(_get agent.typesafe.api_key_env)"
  printf 'agent.typesafe.api_key_file=%s\n' "$(_get agent.typesafe.api_key_file)"
  printf 'agent.typesafe.api_base=%s\n'     "$(_get agent.typesafe.api_base)"
  printf 'agent.typesafe.model=%s\n'        "$(_get agent.typesafe.model)"
  # Thresholds are emitted RAW, including empty. lib-typesafe.sh's ts_threshold() applies the
  # shipped default and validates that the value is a number — doing it there rather than here
  # keeps the "what is a valid threshold" rule next to the awk comparison that consumes it.
  for v in slack.min_question slack.min_directed slack.max_answered slack.min_engineer \
           ticket_kind.min_imperative routing.min_confidence; do
    printf 'agent.typesafe.%s=%s\n' "$v" "$(_get "agent.typesafe.${v}")"
  done
  # Per-FEATURE opt-in, deny-by-default. Having a TypeSafe key for Slack must not silently start
  # sending GitHub issue titles too — each feature that egresses content decides separately. Only
  # the exact string "true" enables it; anything else (absent, empty, "yes", "1") is off.
  v="$(_get agent.typesafe.ticket_kind.enabled)"
  [ "$v" = "true" ] || v=""
  printf 'agent.typesafe.ticket_kind.enabled=%s\n' "$v"
  # Routing Tier 3b, same posture and for a bigger reason: this one sends the item BODY, so it is
  # the largest egress of the three and must never be inherited from a key set for either of them.
  v="$(_get agent.typesafe.routing.enabled)"
  [ "$v" = "true" ] || v=""
  printf 'agent.typesafe.routing.enabled=%s\n' "$v"
  # Which sources are collected by a deterministic script instead of by the model. Absent or empty
  # => today's prompt-driven path, unchanged. Deny-by-default, matching the posture of
  # agent.autonomy.auto_execute and projects.<slug>.exec.allowed_commands.

  # --- per project ---------------------------------------------------------------------------
  while IFS= read -r slug; do
    [ -n "$slug" ] || continue
    printf 'project[]=%s\n' "$slug"
    printf 'projects.%s.path=%s\n'    "$slug" "$(_get "projects.${slug}.path")"
    printf 'projects.%s.tracker=%s\n' "$slug" "$(_tracker "$slug")"

    printf 'projects.%s.github.owner=%s\n'                 "$slug" "$(_get "projects.${slug}.github.owner")"
    printf 'projects.%s.github.review_requested_for=%s\n'  "$slug" "$(_get "projects.${slug}.github.review_requested_for")"
    printf 'projects.%s.github.issues.assignee=%s\n'       "$slug" "$(_get "projects.${slug}.github.issues.assignee")"
    _emit_list "projects.${slug}.github.repos"          "projects.${slug}.github.repos"
    _emit_list "projects.${slug}.github.ignore_labels"  "projects.${slug}.github.ignore_labels"
    _emit_list "projects.${slug}.github.issues.labels"  "projects.${slug}.github.issues.labels"

    # Effective Slack workspace: project overrides agent.
    v="$(_get "projects.${slug}.slack.workspace")"
    [ -n "$v" ] || v="$(_get agent.slack.workspace)"
    printf 'projects.%s.slack.workspace=%s\n' "$slug" "$v"
    v="$(_get "projects.${slug}.slack.ignore_bots")"
    printf 'projects.%s.slack.ignore_bots=%s\n' "$slug" "${v:-true}"
    _emit_list "projects.${slug}.slack.channels" "projects.${slug}.slack.channels"
    _emit_list "projects.${slug}.slack.keywords" "projects.${slug}.slack.keywords"
    printf 'projects.%s.qa.document_to=%s\n'     "$slug" "$(_get "projects.${slug}.qa.document_to")"
    printf 'projects.%s.qa.document_parent=%s\n' "$slug" "$(_get "projects.${slug}.qa.document_parent")"

    # --- Jira sources, with the backward-compat normalization applied ONCE -------------------
    # `jira.sources` (array) is used as-is, and the
    # legacy `jira.project` (string) becomes a single catch-all source with no filters. Resolving
    # it here means the collector never sees the legacy shape, so it cannot handle it differently
    # from the way add-ticket or a model-driven poll would.
    #
    # Emitted as `jira.source.<N>.…` rather than passed through as the parser's `sources[N].…`
    # because the two shapes must be indistinguishable downstream — a legacy install has no
    # `sources` node at all, and a consumer that had to branch on which form was present would be
    # re-implementing exactly the compat rule this normalizer exists to absorb.
    printf 'projects.%s.jira.assignee=%s\n' "$slug" "$(_get "projects.${slug}.jira.assignee")"
    _emit_list "projects.${slug}.jira.statuses" "projects.${slug}.jira.statuses"
    local jn i jkey
    jn="$(yaml_seq_len "projects.${slug}.jira.sources")"
    if [ "${jn:-0}" -gt 0 ] 2>/dev/null; then
      i=0
      while [ "$i" -lt "$jn" ]; do
        jkey="$(_get "projects.${slug}.jira.sources[${i}].project")"
        if [ -n "$jkey" ]; then
          printf 'projects.%s.jira.source.%s.project=%s\n' "$slug" "$i" "$jkey"
          _emit_list "projects.${slug}.jira.source.${i}.components" "projects.${slug}.jira.sources[${i}].components"
          _emit_list "projects.${slug}.jira.source.${i}.labels"     "projects.${slug}.jira.sources[${i}].labels"
        fi
        i=$((i+1))
      done
      printf 'projects.%s.jira.source_count=%s\n' "$slug" "$jn"
    else
      jkey="$(_get "projects.${slug}.jira.project")"
      if [ -n "$jkey" ]; then
        printf 'projects.%s.jira.source.0.project=%s\n' "$slug" "$jkey"
        printf 'projects.%s.jira.source_count=1\n' "$slug"
      else
        printf 'projects.%s.jira.source_count=0\n' "$slug"
      fi
    fi

    _emit_list "projects.${slug}.slite.doc_labels" "projects.${slug}.slite.doc_labels"

    printf 'projects.%s.routing.description=%s\n' "$slug" "$(_get "projects.${slug}.routing.description")"
    _emit_list "projects.${slug}.routing.keywords" "projects.${slug}.routing.keywords"
    _emit_list "projects.${slug}.routing.paths"    "projects.${slug}.routing.paths"

    # Effective (already-resolved) kind lists — consumers must never re-apply the override rule.
    while IFS= read -r w; do [ -n "$w" ] && printf 'projects.%s.investigation.jira_types[]=%s\n'     "$slug" "$w"; done < <(_effective_kind_list "$slug" jira_types     "$DEFAULT_JIRA_TYPES")
    while IFS= read -r w; do [ -n "$w" ] && printf 'projects.%s.investigation.github_labels[]=%s\n'  "$slug" "$w"; done < <(_effective_kind_list "$slug" github_labels  "$DEFAULT_GITHUB_LABELS")
    while IFS= read -r w; do [ -n "$w" ] && printf 'projects.%s.investigation.title_keywords[]=%s\n' "$slug" "$w"; done < <(_effective_kind_list "$slug" title_keywords "$DEFAULT_TITLE_KEYWORDS")
    printf 'projects.%s.investigation.on_complete_status=%s\n' "$slug" "$(_get "projects.${slug}.investigation.on_complete_status")"

    for w in github github_issues slack jira slite; do
      printf 'projects.%s.source.%s=%s\n' "$slug" "$w" "$(_source_state "$slug" "$w")"
    done
    _emit_contract_checks "$slug"
    _emit_jobs "$slug"
  done < <(yaml_keys projects)
}

# cmd_dump — the dump, cached in state/config-dump.cache. Building it costs one awk lookup per key
# (~1s on a small config, several on a large one) and every job tick and handler loads it. The key
# covers every input: the config text and the code that renders it. An unwritable state dir just
# skips caching.
cmd_dump() {
  local key cache="${EA_AGENT_DIR}/state/config-dump.cache" tmp
  key="$(cat "$EA_CONFIG_FILE" "${SCRIPT_DIR}/ea-config.sh" "${SCRIPT_DIR}/lib-yaml.sh" "${SCRIPT_DIR}/lib-paths.sh" \
          2>/dev/null | cksum)"
  if [ -f "$cache" ] && [ "$(head -1 "$cache" 2>/dev/null)" = "#key ${key}" ]; then
    tail -n +2 "$cache"; return 0
  fi
  tmp="${cache}.$$"
  if { printf '#key %s\n' "$key"; _dump_uncached; } > "$tmp" 2>/dev/null; then
    mv -f "$tmp" "$cache" 2>/dev/null && { tail -n +2 "$cache"; return 0; }
  fi
  rm -f "$tmp" 2>/dev/null
  _dump_uncached
}

cmd_sources() {
  local slug="$1" s
  for s in github github_issues slack jira slite; do
    printf '%s\t%s\n' "$s" "$(_source_state "$slug" "$s")"
  done
}

case "${1:-}" in
  dump)     cmd_dump ;;
  projects) cmd_projects ;;
  get)      _get "${2:-}" ;;
  list)     _list "${2:-}" ;;
  sources)  [ -n "${2:-}" ] || { echo "ea-config.sh sources <slug>" >&2; exit 2; }; cmd_sources "$2" ;;
  kind-list)
    case "${2:-}" in
      jira_types)     _effective_kind_list "${3:-}" jira_types     "$DEFAULT_JIRA_TYPES" ;;
      github_labels)  _effective_kind_list "${3:-}" github_labels  "$DEFAULT_GITHUB_LABELS" ;;
      title_keywords) _effective_kind_list "${3:-}" title_keywords "$DEFAULT_TITLE_KEYWORDS" ;;
      *) echo "ea-config.sh kind-list <jira_types|github_labels|title_keywords> [slug]" >&2; exit 2 ;;
    esac ;;
  ""|-h|--help)
    sed -n '/^# Usage:/,/^set -uo/p' "$0" | sed 's/^# \{0,1\}//' | head -n -1 ;;
  *) echo "ea-config.sh: unknown command '$1'" >&2; exit 2 ;;
esac
