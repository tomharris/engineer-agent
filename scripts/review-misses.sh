#!/bin/bash
# review-misses.sh — human review feedback on PRs the pipeline produced, for codify-learnings'
# review-miss pass. Read verbs only (gh api user, gh pr list, gh api GET).
#
# Usage: review-misses.sh --since <YYYY-MM-DD|ISO-8601> [--project <slug>]
#
# Which PRs: autopilot ledger rows (state/autopilot-items.tsv), never queue frontmatter, whose item
# is in completed/ and has a bash-recorded branch (state/pr-pipeline/<item>/branch). Job -> project
# -> origin repo is resolved as pr-pipeline.sh does, and the repo must be in the project's
# github.repos. Items named more than EA_REVIEW_MISS_LOOKBACK_DAYS (30) before --since are skipped.
#
# Handoff is the first `result` row of the item's decisions.tsv (the pipeline finished or stopped),
# else the PR's creation. Feedback counts only from max(handoff, since) on. Excluded: bots, the gh
# user's own reviews/comments (the pipeline posts as that user), merge commits, and commits whose
# sha appears in decisions.tsv (the pipeline's own fix pushes).
#
# Anyone can comment on a public PR, so a review/inline/comment body is passed on only when its
# author_association is OWNER, MEMBER or COLLABORATOR; otherwise the row is kept with
# <body> = "[body withheld: author is <ASSOC>, not OWNER/MEMBER/COLLABORATOR]". Commit headlines are
# kept: pushing to the pipeline's branch needs write access.
#
# Output, TSV on stdout (text fields single-line, truncated to 1000 chars; untrusted reviewer text):
#   pr      <item> <project> <repo>#<n> <url> <ticket key> <handoff ts> <handoff source>
#   review  <repo>#<n> <login> <ts> <state> -           <body>
#   inline  <repo>#<n> <login> <ts> -       <path>:<line> <body>
#   comment <repo>#<n> <login> <ts> -       -           <body>
#   commit  <repo>#<n> <login> <ts> -       <sha7>      <headline>
#   skip    <item> <reason>
# Exit: 0 ok, 2 usage, 3 gh user unreadable (can't tell pipeline posts from reviewers).
set -uo pipefail

PLUGIN_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
. "${PLUGIN_ROOT}/scripts/lib-paths.sh"
. "${PLUGIN_ROOT}/scripts/lib-jobs.sh"
. "${PLUGIN_ROOT}/scripts/lib-confined-run.sh"
ea_trust_system_ca

SINCE="" ONLY=""
while [ $# -gt 0 ]; do
  case "$1" in
    --since) SINCE="${2:-}"; shift 2 ;;
    --project) ONLY="${2:-}"; shift 2 ;;
    *) echo "unknown argument $1" >&2; exit 2 ;;
  esac
done
[[ "$SINCE" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] && SINCE="${SINCE}T00:00:00Z"
[[ "$SINCE" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || { echo "--since must be YYYY-MM-DD or ISO-8601 UTC" >&2; exit 2; }

AGENT_DIR="$EA_AGENT_DIR"
LOG_FILE="${EA_AGENT_DIR}/state/jobs.log"
GH_TIMEOUT="${EA_POLL_CMD_TIMEOUT:-120}"
LOOKBACK="${EA_REVIEW_MISS_LOOKBACK_DAYS:-30}"
[ -f "$AUTOPILOT_LEDGER" ] || exit 0

ME="$(with_timeout "$GH_TIMEOUT" gh api user --jq .login 2>/dev/null | tr '[:upper:]' '[:lower:]')"
[ -n "$ME" ] || { echo "gh user unreadable" >&2; exit 3; }

floor="$(iso_of_epoch "$(( $(epoch_of_iso "$SINCE") - LOOKBACK * 86400 ))")"
FLOOR_DAY="$(printf '%s' "${floor:0:10}" | tr -d '-')"

# Older macOS base64 decodes only with -D.
b64d() { base64 -d 2>/dev/null || base64 -D 2>/dev/null; }
_cell() { tr '\t\r\n' '   ' | cut -c1-1000; }
_human() {  # _human <login> <type> — rc 0 for feedback that counts; type `self` keeps the gh user
  local l; l="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
  [ -n "$l" ] && [ "$2" != Bot ] || return 1
  [ "$2" = self ] || [ "$l" != "$ME" ] || return 1
  case "$l" in *"[bot]") return 1 ;; esac
}

jobs_cfg_load
while IFS="	" read -r -u 3 ITEM JOBKEY _ KEY _; do
  [[ "$ITEM" =~ ^[A-Za-z0-9._-]+\.md$ ]] || continue
  day="${ITEM:0:8}"
  [[ "$day" =~ ^[0-9]{8}$ ]] && [ "$day" -lt "$FLOOR_DAY" ] && continue
  [ -e "${AGENT_DIR}/queue/completed/${ITEM}" ] || continue
  D="${PR_PIPELINE_DIR}/${ITEM%.md}"
  JOB="$(autopilot_pipeline_job "$ITEM")" || JOB="$JOBKEY"
  SLUG=""; IFS='|' read -r SLUG _ <<< "$(jobs_enumerate | awk -F'|' -v k="$JOB" '($1 "." $3) == k { print; exit }')"
  [ -n "$SLUG" ] || { printf 'skip\t%s\tjob %s is no longer configured\n' "$ITEM" "$JOB"; continue; }
  [ -z "$ONLY" ] || [ "$SLUG" = "$ONLY" ] || continue
  BRANCH="$(head -1 "$D/branch" 2>/dev/null)"
  [[ "$BRANCH" =~ ^[A-Za-z0-9._/-]+$ ]] || { printf 'skip\t%s\tno ticket branch recorded\n' "$ITEM"; continue; }
  PROJECT_PATH="$(yaml_project_scalar "$SLUG" path)"
  REPO="$(git -C "$PROJECT_PATH" config --get remote.origin.url 2>/dev/null | sed -E 's#^(git@[^:]+:|https?://[^/]+/|ssh://[^/]+/)##; s#\.git$##' | tr '[:upper:]' '[:lower:]')"
  _ar_member "$REPO" "$(gr_project_repos "$SLUG")" 0 || { printf 'skip\t%s\torigin %s is not one of the project github.repos\n' "$ITEM" "${REPO:-unknown}"; continue; }

  prs="$(with_timeout "$GH_TIMEOUT" gh pr list --repo "$REPO" --head "$BRANCH" --state all \
          --json number,url,createdAt --jq '.[] | "\(.number)\t\(.url)\t\(.createdAt)"' 2>>"$LOG_FILE")" \
    || { printf 'skip\t%s\tPR lookup failed\n' "$ITEM"; continue; }
  [ "$(printf '%s' "$prs" | grep -c .)" = 1 ] || { printf 'skip\t%s\texpected one PR for the branch, found %s\n' "$ITEM" "$(printf '%s' "$prs" | grep -c .)"; continue; }
  IFS="	" read -r PR PR_URL CREATED <<< "$prs"
  [[ "$PR" =~ ^[0-9]+$ ]] || { printf 'skip\t%s\tunreadable PR number\n' "$ITEM"; continue; }
  PR_URL="https://github.com/${REPO}/pull/${PR}"
  REF="${REPO}#${PR}"

  HANDOFF="$(awk -F'\t' 'NR > 1 && $2 == "result" { print $1; exit }' "$D/decisions.tsv" 2>/dev/null)" HSRC="pipeline-result"
  [ -n "$HANDOFF" ] || { HANDOFF="$CREATED"; HSRC="pr-created"; }
  FROM="$HANDOFF"; [[ "$SINCE" > "$FROM" ]] && FROM="$SINCE"
  printf 'pr\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$ITEM" "$SLUG" "$REF" "$PR_URL" "$KEY" "$HANDOFF" "$HSRC"

  # <login>\t<type>\t<assoc>\t<ts>\t<a>\t<b>\t<text> per record; base64 keeps multi-line bodies on
  # one row. assoc `push` marks a commit.
  emit() {
    local kind="$1" login typ assoc ts a b text
    while IFS="	" read -r login typ assoc ts a b text; do
      [ -n "$ts" ] && ! [[ "$ts" < "$FROM" ]] || continue
      _human "$login" "$typ" || continue
      text="$(printf '%s' "$text" | b64d | _cell)"
      [ "$kind" = review ] && [ -z "$text" ] && [ "$a" != CHANGES_REQUESTED ] && continue
      case "$assoc" in
        OWNER|MEMBER|COLLABORATOR|push) ;;
        *) [[ "$assoc" =~ ^[A-Z_]{1,40}$ ]] || assoc=NONE
           [ -z "$text" ] || text="[body withheld: author is ${assoc}, not OWNER/MEMBER/COLLABORATOR]" ;;
      esac
      printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$kind" "$REF" "$login" "$ts" "$a" "$b" "$text"
    done
  }
  api() { with_timeout "$GH_TIMEOUT" gh api "repos/${REPO}/$1" --paginate --jq "$2" 2>>"$LOG_FILE"; }
  api "pulls/${PR}/reviews" '.[] | [.user.login, .user.type, (.author_association // "NONE"), (.submitted_at // ""), .state, "-", ((.body // "") | @base64)] | @tsv' | emit review
  api "pulls/${PR}/comments" '.[] | [.user.login, .user.type, (.author_association // "NONE"), .created_at, "-", "\(.path):\(.line // .original_line // "")", ((.body // "") | @base64)] | @tsv' | emit inline
  api "issues/${PR}/comments" '.[] | [.user.login, .user.type, (.author_association // "NONE"), .created_at, "-", "-", ((.body // "") | @base64)] | @tsv' | emit comment
  api "pulls/${PR}/commits" '.[] | select((.parents | length) < 2) | [(.author.login // .commit.author.name), (.author.type // "-"), .commit.committer.date, "-", .sha[0:7], (.commit.message | split("\n")[0] | @base64)] | @tsv' \
    | while IFS="	" read -r login typ ts a sha text; do
        grep -qF "$sha" "$D/decisions.tsv" 2>/dev/null && continue
        [ "$(printf '%s' "$login" | tr '[:upper:]' '[:lower:]')" = "$ME" ] && typ=self   # own fixes count
        printf '%s\t%s\tpush\t%s\t%s\t%s\t%s\n' "$login" "$typ" "$ts" "$a" "$sha" "$text"
      done | emit commit
done 3< "$AUTOPILOT_LEDGER"
exit 0
