#!/bin/bash
# job-github-pr-watch.sh — the github / pr-watch scheduled job: watch the open PRs the pipeline
# opened and push once when their CI starts failing, a check is stuck, or a person reviews or
# comments.
#
# Usage: job-github-pr-watch.sh --job <project>.<id> --errors <file> --items <file>
# Exit: 0 ok (items = pushes sent), 3 GitHub unavailable.
#
# READ-ONLY: `gh api user`, `gh pr list` and `gh api graphql` queries, each under with_timeout.
# Which PRs: rows of state/autopilot-items.tsv whose pipeline job is in this project, found by the
# branch bash recorded (state/pr-pipeline/<item>/branch) — never queue frontmatter.
#
# State: state/jobs/<key>.prs/<owner>~<repo>~<n>, key=value lines. Each condition is pushed once
#   ci_pushed     head sha a "CI failing" push was sent for
#   stuck_pushed  head sha a "check stuck" push was sent for
#   seen          newest review/comment time seen (ISO, compared as a string)
#   done          MERGED | CLOSED: never queried again
# Recoveries (CI green again, a check finishing) send nothing. The first run only baselines the
# feedback already on open PRs, so enabling the job does not replay their history.
set -uo pipefail

PLUGIN_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "${PLUGIN_ROOT}/scripts/lib-paths.sh"
. "${PLUGIN_ROOT}/scripts/lib-jobs.sh"
. "${PLUGIN_ROOT}/scripts/lib-time.sh"
. "${PLUGIN_ROOT}/scripts/lib-confined-run.sh"

JOB="" ERRORS="/dev/null" ITEMS="/dev/null"
while [ $# -gt 0 ]; do
  case "$1" in
    --job) JOB="$2"; shift 2 ;;       --errors) ERRORS="$2"; shift 2 ;;
    --items) ITEMS="$2"; shift 2 ;;   --budget) shift 2 ;;
    *) echo "unknown argument $1" >&2; exit 2 ;;
  esac
done
[ -n "$JOB" ] || { echo "--job is required" >&2; exit 2; }

LOG_FILE="${EA_AGENT_DIR}/state/jobs.log"
NOTIFY="${EA_NOTIFY_BIN:-${PLUGIN_ROOT}/scripts/notify.sh}"
GH_TIMEOUT="${EA_POLL_CMD_TIMEOUT:-120}"
FIND_DAYS="${EA_PR_WATCH_FIND_DAYS:-14}"   # stop looking for a PR on a branch older than this

log() { printf '%s %s: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$JOB" "$*" >> "$LOG_FILE"; }
err() { printf '%s\n' "$*" >> "$ERRORS"; log "ERROR: $*"; }
SENT=0
push() {
  "$NOTIFY" --fyi --title "engineer-agent: PR needs attention" --priority "$1" --message "$2" </dev/null >>"$LOG_FILE" 2>&1 || true
  SENT=$((SENT + 1))
}
# _plain — GitHub-sourced text (check names, logins) with links neutralized, on one short line.
_plain() { tr '\t\r\n' '   ' | sed -E 's#[A-Za-z][A-Za-z0-9+.-]*://[^[:space:]]*#(link)#g; s#www\.[^[:space:]]*#(link)#g' | cut -c1-"${1:-60}"; }
echo 0 > "$ITEMS"

jobs_cfg_load
IFS='|' read -r SLUG IDX _ <<< "$(jobs_enumerate | awk -F'|' -v k="$JOB" '($1 "." $3) == k { print; exit }')"
[ -n "${SLUG:-}" ] || { echo "no such job: $JOB" >&2; exit 2; }
P="projects.${SLUG}.job.${IDX}"
STUCK_TXT="$(_jcfg "${P}.stuck_after")"; STUCK_TXT="${STUCK_TXT:-1h}"
STUCK="$(jobs_duration_seconds "$STUCK_TXT")"; STUCK="${STUCK:-3600}"
IGNORE="$(_jcfgl "${P}.ignore_authors" | tr '[:upper:]' '[:lower:]')"
REPOS="$(gr_project_repos "$SLUG")"
NOW="$(jobs_now)"

ME="$(with_timeout "$GH_TIMEOUT" gh api user --jq .login 2>>"$LOG_FILE")" && [ -n "$ME" ] \
  || { err "GitHub unavailable (gh api user failed)"; exit 3; }
ME="$(printf '%s' "$ME" | tr '[:upper:]' '[:lower:]')"

SD="$(job_path "$JOB" prs)"
BOOTSTRAP=0; [ -d "$SD" ] || BOOTSTRAP=1
mkdir -p "$SD"; touch "$SD/.resolved"

st_get() { awk -F= -v k="$2" '$1==k {sub(/^[^=]*=/,""); print; exit}' "$1" 2>/dev/null; }
st_del() { local tmp="$1.tmp.$$"; { grep -v "^$2=" "$1" 2>/dev/null; true; } > "$tmp" && mv "$tmp" "$1"; }
st_set() { st_del "$1" "$2"; printf '%s=%s\n' "$2" "$3" >> "$1"; }

# --- 1. discover: ledger items in this project -> their PRs ---------------------------------------
if [ -f "$AUTOPILOT_LEDGER" ]; then
  while IFS= read -r item; do
    [ -n "$item" ] || continue
    grep -qxF -- "$item" "$SD/.resolved" && continue
    job="$(autopilot_pipeline_job "$item")" || continue
    [ "${job%.*}" = "$SLUG" ] || continue
    bf="${PR_PIPELINE_DIR}/${item%.md}/branch"
    br="$(head -1 "$bf" 2>/dev/null)"
    [[ "$br" =~ ^[A-Za-z0-9._/-]+$ ]] || continue
    found=0 failed=0
    while IFS= read -r repo; do
      [ -n "$repo" ] || continue
      out="$(with_timeout "$GH_TIMEOUT" gh pr list --repo "$repo" --head "$br" --state all \
               --json number,state,isCrossRepository \
               --jq '.[] | select(.isCrossRepository | not) | "\(.number)\t\(.state)"' 2>>"$LOG_FILE")" \
        || { err "could not list PRs for ${br} in ${repo}"; failed=1; continue; }
      while IFS="	" read -r n prst; do
        [[ "$n" =~ ^[0-9]+$ ]] || continue
        found=1
        f="$SD/${repo%%/*}~${repo#*/}~${n}"
        [ -f "$f" ] && continue
        printf 'item=%s\n' "$item" > "$f"
        [ "$BOOTSTRAP" = 1 ] && st_set "$f" bootstrap 1
        case "$prst" in MERGED|CLOSED) st_set "$f" "done" "$prst" ;; esac
        log "watching ${repo}#${n} (${item})"
      done <<< "$out"
    done <<< "$REPOS"
    if [ "$found" = 1 ]; then echo "$item" >> "$SD/.resolved"
    elif [ "$failed" = 0 ] && [ -n "$(find "$bf" -mtime +"$FIND_DAYS" 2>/dev/null)" ]; then
      log "no PR for ${br} after ${FIND_DAYS} days; not looking again"; echo "$item" >> "$SD/.resolved"
    fi
  done < <(awk -F'\t' 'NF && !s[$1]++ {print $1}' "$AUTOPILOT_LEDGER")
fi

# --- 2. check each open PR ---------------------------------------------------------------------------
Q='query($owner:String!,$name:String!,$n:Int!){repository(owner:$owner,name:$name){pullRequest(number:$n){
state headRefOid
commits(last:1){nodes{commit{statusCheckRollup{state contexts(first:100){nodes{__typename
... on CheckRun{name status conclusion startedAt}
... on StatusContext{context state createdAt}}}}}}}
reviews(last:50){nodes{author{__typename login} submittedAt}}
comments(last:50){nodes{author{__typename login} createdAt}}}}}'
# S <state> <head> <rollup>; C <status> <conclusion> <started> <name>; F <kind> <type> <login> <time>.
# "-" stands for an empty field: bash `read` with a tab IFS collapses empty ones.
JQ='.data.repository.pullRequest as $p
| ($p.commits.nodes[0].commit.statusCheckRollup // {}) as $r
| "S\t\($p.state)\t\($p.headRefOid)\t\($r.state // "NONE")",
  (($r.contexts.nodes // [])[] |
    if .__typename == "CheckRun" then "C\t\(.status)\t\(.conclusion // "-")\t\(.startedAt // "-")\t\(.name)"
    else "C\t\(if (.state == "PENDING" or .state == "EXPECTED") then "PENDING" else "COMPLETED" end)\t\(.state)\t\(.createdAt // "-")\t\(.context)" end),
  ($p.reviews.nodes[] | "F\treview\t\(.author.__typename // "")\t\(.author.login // "")\t\(.submittedAt // "")"),
  ($p.comments.nodes[] | "F\tcomment\t\(.author.__typename // "")\t\(.author.login // "")\t\(.createdAt // "")")'

for f in "$SD"/*~*~*; do
  [ -f "$f" ] || continue
  case "$f" in *.tmp.*) continue ;; esac
  [ -z "$(st_get "$f" "done")" ] || continue
  base="${f##*/}"; owner="${base%%~*}"; rest="${base#*~}"; name="${rest%~*}"; n="${rest##*~}"
  repo="${owner}/${name}"
  item="$(st_get "$f" item)"
  key="$(autopilot_lookup "$item" 2>/dev/null | cut -f3)"
  url="https://github.com/${repo}/pull/${n}"
  label="${repo}#${n}${key:+ (${key})}"
  out="$(with_timeout "$GH_TIMEOUT" gh api graphql -f query="$Q" -F owner="$owner" -F name="$name" -F n="$n" \
           --jq "$JQ" 2>>"$LOG_FILE")"
  IFS="	" read -r tag prst head rollup <<< "$(printf '%s\n' "$out" | grep '^S	' | head -1)"
  if [ "${tag:-}" != S ] || [ -z "${head:-}" ]; then err "could not read ${repo}#${n}"; continue; fi

  case "$prst" in
    MERGED|CLOSED) st_set "$f" "done" "$prst"; log "${repo}#${n} ${prst}; no longer watched"; continue ;;
  esac
  if [ "$(st_get "$f" head)" != "$head" ]; then st_set "$f" head "$head"; st_set "$f" head_seen "$NOW"; fi
  head_seen="$(st_get "$f" head_seen)"

  # CI failing: once per head.
  case "$rollup" in
    FAILURE|ERROR)
      if [ "$(st_get "$f" ci_pushed)" != "$head" ]; then
        names="$(printf '%s\n' "$out" | awk -F'\t' '$1=="C" && $3 ~ /^(FAILURE|ERROR|TIMED_OUT|CANCELLED|ACTION_REQUIRED|STARTUP_FAILURE)$/ {print $5}' \
                 | head -3 | paste -sd, - | _plain 120)"
        st_set "$f" ci_pushed "$head"
        push high "CI failing on ${label}${names:+: ${names}} — ${url}"
      fi ;;
  esac

  # Stuck: a check still running (or queued) past stuck_after. A check with no start time counts
  # from when this job first saw the head.
  stuck=""
  while IFS="	" read -r _ cst _ started cname; do
    [ "$cst" = COMPLETED ] && continue
    se=""; [ "$started" = - ] || se="$(epoch_of_iso "$started")"; se="${se:-$head_seen}"
    [ -n "$se" ] && [ $((NOW - se)) -ge "$STUCK" ] && stuck="${stuck:+${stuck},}${cname}"
  done < <(printf '%s\n' "$out" | grep '^C	')
  if [ -n "$stuck" ] && [ "$(st_get "$f" stuck_pushed)" != "$head" ]; then
    st_set "$f" stuck_pushed "$head"
    push high "CI stuck on ${label}: $(printf '%s' "$stuck" | _plain 120) running over ${STUCK_TXT} — ${url}"
  fi

  # New reviews/comments by a person other than you.
  seen="$(st_get "$f" seen)"
  newest="$(printf '%s\n' "$out" | awk -F'\t' -v s="$seen" '$1=="F" && $5 > s && $5 > m {m=$5} END {print m}')"
  if [ -n "$newest" ]; then
    st_set "$f" seen "$newest"
    if [ -z "$(st_get "$f" bootstrap)" ]; then
      who="$(printf '%s\n' "$out" | IGN=" ${ME} $(printf '%s' "$IGNORE" | tr ',' ' ') " awk -F'\t' -v s="$seen" '
        $1=="F" && $5 > s && $3 != "Bot" && $4 !~ /\[bot\]$/ {
          l = tolower($4); if (l != "" && index(ENVIRON["IGN"], " " l " ")) next
          c++; k[$2]++; if (!(l in w)) { w[l] = 1; names = names (names == "" ? "" : ", ") $4 }
        }
        END { if (c) printf "%d|%s|%s\n", c, (k["review"] && k["comment"] ? "review/comment" : (k["review"] ? "review" : "comment")), names }')"
      if [ -n "$who" ]; then
        IFS='|' read -r cnt kind names <<< "$who"
        [ "$cnt" -gt 1 ] && kind="${kind}s"
        push normal "${cnt} new ${kind} on ${label} from $(printf '%s' "$names" | _plain 80) — ${url}"
      fi
    fi
  fi
  st_del "$f" bootstrap
done

echo "$SENT" > "$ITEMS"
exit 0
