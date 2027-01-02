#!/bin/bash
# Tests for scheduled jobs: scripts/lib-jobs.sh, jobs-tick.sh, jobs-draft.sh, jobs-ctl.sh,
# and job-watch.sh.
#
# The clock is frozen with EA_NOW and TZ=UTC. The Slack collector is replaced by a stub handler
# (EA_JOB_HANDLER_WATCH) for dispatcher mechanics; section 9 drives the REAL collector
# against stubbed `spy` and `curl`. `claude` and `notify.sh` are stubbed via CLAUDE_BIN /
# EA_NOTIFY_BIN.
#
# Run: bash tests/jobs.test.sh
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
TICK="${REPO_ROOT}/scripts/jobs-tick.sh"
CTL="${REPO_ROOT}/scripts/jobs-ctl.sh"

PASS=0; FAIL=0
ok()  { echo "  ok: $1"; PASS=$((PASS+1)); }
bad() { echo "  FAIL: $1"; FAIL=$((FAIL+1)); }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 — want [$2] got [$3]"; fi; }
has() { if printf '%s' "$3" | grep -qF -- "$2"; then ok "$1"; else bad "$1 — [$2] not in [$3]"; fi; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
export EA_AGENT_DIR="$TMP/agent"
export HOME="$TMP/home"
export TZ=UTC
mkdir -p "$EA_AGENT_DIR"/queue/{incoming,drafts,completed,rejected} "$EA_AGENT_DIR/state" "$TMP/bin" "$HOME"
export PATH="$TMP/bin:$PATH"
printf '#!/bin/bash\nexit 1\n' > "$TMP/bin/security"; chmod +x "$TMP/bin/security"

# Monday 2026-11-09 10:00:00 UTC
T0=1794218400
export EA_NOW="$T0"
STATE="$EA_AGENT_DIR/state/jobs"
CFG="$EA_AGENT_DIR/engineer.yaml"

# notify stub: one line per push
export PUSHES="$TMP/pushes"; : > "$PUSHES"
cat > "$TMP/notify" <<'EOF'
#!/bin/bash
title=""; while [ $# -gt 0 ]; do case "$1" in --title) title="$2"; shift 2 ;; *) shift ;; esac; done
printf '%s\n' "$title" >> "$PUSHES"
EOF
chmod +x "$TMP/notify"
export EA_NOTIFY_BIN="$TMP/notify"

# Stub collector. Behaviour per job key comes from files, so one stub serves every case:
#   $TMP/h.<key>.rc       exit code (default 0)
#   $TMP/h.<key>.sleep    seconds to sleep first
#   $TMP/h.<key>.items    queue filenames to create in incoming/ and emit into the manifest
#   $TMP/h.<key>.err      a Phase A error line to record
export HSTUB="$TMP"
cat > "$TMP/handler" <<'EOF'
#!/bin/bash
job=""; manifest=""; errors=""
while [ $# -gt 0 ]; do
  case "$1" in --job) job="$2"; shift 2 ;; --manifest) manifest="$2"; shift 2 ;; --errors) errors="$2"; shift 2 ;; *) shift ;; esac
done
echo "$$" > "$HSTUB/h.$job.pid"
echo "$job" >> "$HSTUB/h.calls"
[ -f "$HSTUB/h.$job.sleep" ] && sleep "$(cat "$HSTUB/h.$job.sleep")"
[ -f "$HSTUB/h.$job.err" ] && cat "$HSTUB/h.$job.err" >> "$errors"
if [ -f "$HSTUB/h.$job.items" ]; then
  while read -r f; do
    p="$EA_AGENT_DIR/queue/incoming/$f"
    printf -- '---\ntype: slack-question\nsource: slack\nsource_id: "slack:%s"\nproject: alpha\nchannel_id: "C1"\nmessage_ts: "1700000000.000100"\n---\n## Context\n' "$f" > "$p"
    printf 'create\t%s\tslack-question\talpha\tslack:%s\t0\t0\ttitle\n' "$p" "$f" >> "$manifest"
  done < "$HSTUB/h.$job.items"
fi
exit "$(cat "$HSTUB/h.$job.rc" 2>/dev/null || echo 0)"
EOF
chmod +x "$TMP/handler"
export EA_JOB_HANDLER_WATCH="$TMP/handler"

# claude stub: CLAUDE_MODE=move moves every manifest row to drafts/; anything else does nothing.
cat > "$TMP/claude" <<'EOF'
#!/bin/bash
echo "$*" >> "$HSTUB/claude.calls"
if [ "${CLAUDE_MODE:-}" = "move" ]; then
  for f in "$EA_AGENT_DIR"/queue/incoming/*.md; do [ -e "$f" ] && mv "$f" "$EA_AGENT_DIR/queue/drafts/"; done
fi
exit 0
EOF
chmod +x "$TMP/claude"
export CLAUDE_BIN="$TMP/claude"

calls() { local n; n="$(grep -c "^$1\$" "$TMP/h.calls" 2>/dev/null)"; echo "${n:-0}"; }
rfield() { awk -v k="$2" 'index($0, k ": ") == 1 { v = substr($0, length(k) + 3); gsub(/^"|"$/, "", v); print v; exit }' "$STATE/$1.receipt" 2>/dev/null; }
tick() { bash "$TICK" --foreground "$@"; }
reset_state() { rm -rf "$STATE" "$TMP"/h.* "$TMP/claude.calls"; : > "$PUSHES"; rm -f "$EA_AGENT_DIR"/queue/*/*.md; }

base_config() {
  local every="${EVERY:-5m}"
  cat > "$CFG" <<YAML
projects:
  alpha:
    path: "/tmp/alpha"
    tracker: "none"
    slack:
      channels: ["C1"]
    jobs:
      - id: watch
        integration: slack
        action: watch
        every: ${every}
        watch: [channels]
${1:-}
YAML
}

# --------------------------------------------------------------------------------------------
echo "== 1. a leftover exclusive: key is inert =="
base_config "        exclusive: true"
eq "the source stays configured" "configured" \
  "$(bash "$REPO_ROOT/scripts/ea-config.sh" sources alpha | awk -F'\t' '$1=="slack"{print $2}')"
eq "the job stays valid" "" \
  "$( . "$REPO_ROOT/scripts/lib-paths.sh"; . "$REPO_ROOT/scripts/lib-jobs.sh"; rows="$(jobs_enumerate)"; jobs_validate "$(head -1 <<< "$rows")" "$rows")"
eq "enumeration carries no exclusive column" "alpha|0|watch|slack|watch|5m|||channels|1||" \
  "$( . "$REPO_ROOT/scripts/lib-paths.sh"; . "$REPO_ROOT/scripts/lib-jobs.sh"; jobs_enumerate)"

base_config '        base_branch: "prototype/x"'
eq "base_branch on a job that opens no PR is refused" "base_branch applies only to implement-next and address-feedback jobs" \
  "$( . "$REPO_ROOT/scripts/lib-paths.sh"; . "$REPO_ROOT/scripts/lib-jobs.sh"; rows="$(jobs_enumerate)"; jobs_validate "$(head -1 <<< "$rows")" "$rows")"
base_config

# --------------------------------------------------------------------------------------------
echo "== 2. validation =="
v() {  # v <every> <hours> <days> <watch> [id] [integ:action] [pause]
  local pair="${6:-slack:watch}"
  local integ="${pair%%:*}" action="${pair#*:}"
  local sup=0; [ "${integ}:${action}" = "slack:watch" ] && sup=1
  local row="alpha|0|${5:-watch}|${integ}|${action}|$1|$2|$3|$4|${sup}||${7:-}"
  ( . "$REPO_ROOT/scripts/lib-paths.sh"; . "$REPO_ROOT/scripts/lib-jobs.sh"; jobs_validate "$row" "$row" )
}
eq "valid job" "" "$(v 5m 9-17 mon,fri channels)"
has "every below floor" "below the 1m floor" "$(v 30s '' '' channels)"
has "every malformed" "must look like" "$(v 5 '' '' channels)"
has "hours start >= end" "0 <= start < end <= 24" "$(v 5m 17-9 '' channels)"
has "hours past 24" "0 <= start < end <= 24" "$(v 5m 9-25 '' channels)"
has "hours malformed" "must look like 9-17" "$(v 5m 9 '' channels)"
has "unknown day" "days entry 'monday'" "$(v 5m '' monday channels)"
has "unbuilt watch source" "watch source 'reactions' is not supported yet" "$(v 5m '' '' channels,reactions)"
has "mentions without agent.slack.user_id" "needs agent.slack.user_id" "$(EA_JOBS_CFG='agent.slack.method=spy' v 5m '' '' channels,mentions)"
eq "mentions with agent.slack.user_id" "" "$(EA_JOBS_CFG='agent.slack.user_id=UME' v 5m '' '' mentions,my-threads)"
has "bad thread_ttl" "thread_ttl '7 days'" "$(EA_JOBS_CFG='projects.alpha.job.0.thread_ttl=7 days' v 5m '' '' my-threads)"
has "bad id" "must match" "$(v 5m '' '' channels 'Watch!')"
has "unsupported pair" "unsupported integration/action 'github:merge'" "$(v 5m '' '' '' auto github:merge)"
has "bad pause_after" "positive integer" "$(v 5m '' '' channels watch slack:watch 0)"
has "bad auto_resume_after_hours" "guards.auto_resume_after_hours '1.5' must be a non-negative integer" \
  "$(EA_JOBS_CFG='projects.alpha.job.0.auto_resume_after_hours=1.5' v 5m '' '' channels)"
eq "auto_resume_after_hours 0 is valid" "" \
  "$(EA_JOBS_CFG='projects.alpha.job.0.auto_resume_after_hours=0' v 5m '' '' channels)"
dup="alpha|0|watch|slack|watch|5m||||||1||
alpha|1|watch|slack|watch|5m||||||1||"
has "duplicate id" "duplicate job id 'watch'" \
  "$( . "$REPO_ROOT/scripts/lib-paths.sh"; . "$REPO_ROOT/scripts/lib-jobs.sh"; jobs_validate "$(printf '%s' "$dup" | head -1)" "$dup")"

# --------------------------------------------------------------------------------------------
echo "== 3. hours/days window (local time) =="
w() { ( . "$REPO_ROOT/scripts/lib-paths.sh"; . "$REPO_ROOT/scripts/lib-jobs.sh"; jobs_in_window "$1" "$2" "$3" ) && echo in || echo out; }
eq "10:00 inside 9-17"                 in  "$(w 9-17 '' "$T0")"
eq "17:00 is the exclusive end"        out "$(w 9-17 '' $((T0 + 7*3600)))"
eq "09:00 is the inclusive start"      in  "$(w 9-17 '' $((T0 - 3600)))"
eq "Monday is in mon,tue"              in  "$(w '' mon,tue "$T0")"
eq "Monday is not in sat,sun"          out "$(w '' sat,sun "$T0")"
eq "window follows TZ (10:00Z is 03:00 in Denver)" out "$(TZ=America/Denver w 9-17 '' "$T0")"

# --------------------------------------------------------------------------------------------
echo "== 3b. agent.jobs.default_window: applied, overridden per job, opted out with window: always =="
window_config() {  # window_config <default_window block lines> <extra job lines>
  cat > "$CFG" <<YAML
agent:
  jobs:
    default_window:
${1}
projects:
  alpha:
    path: "/tmp/alpha"
    tracker: "none"
    slack:
      channels: ["C1"]
    jobs:
      - id: plain
        integration: slack
        action: watch
        every: 5m
      - id: own
        integration: slack
        action: watch
        every: 5m
        hours: "9-17"
      - id: always
        integration: slack
        action: watch
        every: 5m
        window: always
${2:-}
YAML
}
enum() { ( . "$REPO_ROOT/scripts/lib-paths.sh"; . "$REPO_ROOT/scripts/lib-jobs.sh"; jobs_enumerate ); }
vjob() {  # vjob <id> — the job's validation reason, empty if valid
  ( . "$REPO_ROOT/scripts/lib-paths.sh"; . "$REPO_ROOT/scripts/lib-jobs.sh"; rows="$(jobs_enumerate)"
    jobs_validate "$(awk -F'|' -v i="$1" '$3==i' <<< "$rows")" "$rows" )
}
reset_state; window_config '      hours: "12-13"
      days: [mon, tue, wed, thu, fri]'
eq "a job without a window gets the default" "alpha|0|plain|slack|watch|5m|12-13|mon,tue,wed,thu,fri||1||" \
  "$(enum | awk -F'|' '$3=="plain"')"
eq "a job's own hours replace the whole default (days included)" "alpha|1|own|slack|watch|5m|9-17|||1||" \
  "$(enum | awk -F'|' '$3=="own"')"
eq "window: always runs around the clock" "alpha|2|always|slack|watch|5m||||1||" \
  "$(enum | awk -F'|' '$3=="always"')"
tick
eq "outside the default window the job does not run" 0 "$(calls alpha.plain)"
eq "inside its own window the job runs" 1 "$(calls alpha.own)"
eq "the opted-out job runs" 1 "$(calls alpha.always)"
out="$(bash "$CTL" list)"
has "list shows the default as the source" "window: 12-13h mon,tue,wed,thu,fri (default)" "$out"
has "list shows the job's own window" "window: 9-17h every day (job)" "$out"
has "list shows the opt-out" "window: always (job)" "$out"

reset_state; window_config '      hours: "18-9"'
has "a bad default invalidates the jobs that use it" "agent.jobs.default_window.hours '18-9' must be start-end" "$(vjob plain)"
eq "a job with its own window ignores a bad default" "" "$(vjob own)"
eq "an opted-out job ignores a bad default" "" "$(vjob always)"
reset_state; window_config '      days: [monday]'
has "a bad default day names the default" "agent.jobs.default_window.days entry 'monday'" "$(vjob plain)"
reset_state; window_config '      hour: "9-17"'
has "a mistyped default key is rejected, not ignored" "agent.jobs.default_window: unknown key 'hour'" "$(vjob plain)"
reset_state; window_config '      hours: "9-17"' '      - id: odd
        integration: slack
        action: watch
        every: 5m
        window: weekdays
      - id: both
        integration: slack
        action: watch
        every: 5m
        window: always
        days: [mon]'
has "window accepts only always" "window 'weekdays' must be 'always'" "$(vjob odd)"
has "window: always plus hours/days is ambiguous" "window 'always' cannot be combined with hours/days" "$(vjob both)"
reset_state

# --------------------------------------------------------------------------------------------
echo "== 4. due: first tick runs, then every N =="
reset_state; base_config
tick
eq "first tick runs the job" 1 "$(calls alpha.watch)"
eq "receipt status ok" ok "$(rfield alpha.watch status)"
eq "receipt items 0" 0 "$(rfield alpha.watch items)"
eq "last-run is the tick time" "$T0" "$(cat "$STATE/alpha.watch.last-run")"
first_run="$(rfield alpha.watch run_id)"
EA_NOW=$((T0 + 240)) tick
eq "not due 4m later" 1 "$(calls alpha.watch)"
EA_NOW=$((T0 + 300)) tick
eq "due at exactly 5m" 2 "$(calls alpha.watch)"
[ "$(rfield alpha.watch run_id)" != "$first_run" ] && ok "a new run_id per run" || bad "run_id was reused"

# launchd execs the script, so its shebang's bash runs it (3.2 on macOS).
reset_state; base_config
"$TICK" --foreground
eq "a tick run by its shebang runs the job" 1 "$(calls alpha.watch)"
eq "and writes an ok receipt" ok "$(rfield alpha.watch status)"

base_config "        hours: \"12-13\""
reset_state
tick
eq "outside its window it does not run" 0 "$(calls alpha.watch)"
bash "$CTL" run alpha.watch >/dev/null
eq "jobs-ctl run ignores the window" 1 "$(calls alpha.watch)"

# --------------------------------------------------------------------------------------------
echo "== 5. a held lock skips that job only =="
reset_state
cat > "$CFG" <<'YAML'
projects:
  alpha:
    path: "/tmp/alpha"
    slack:
      channels: ["C1"]
    jobs:
      - id: one
        integration: slack
        action: watch
        every: 5m
      - id: two
        integration: slack
        action: watch
        every: 5m
YAML
mkdir -p "$STATE"
sleep 30 & LIVE=$!
echo "$LIVE" > "$STATE/alpha.one.lock"
tick
eq "locked job skipped" 0 "$(calls alpha.one)"
eq "other job ran" 1 "$(calls alpha.two)"
kill "$LIVE" 2>/dev/null; wait "$LIVE" 2>/dev/null
echo 999999 > "$STATE/alpha.one.lock"
EA_NOW=$((T0 + 600)) tick
eq "a stale lock (dead PID) is reclaimed" 1 "$(calls alpha.one)"
[ -e "$STATE/alpha.one.lock" ] && bad "lock left behind after run" || ok "lock released after run"

# --------------------------------------------------------------------------------------------
echo "== 6. failure streak: one push, then pause at the threshold =="
reset_state; base_config "        guards:
          pause_after_failures: 3"
mkdir -p "$TMP"; echo 1 > "$TMP/h.alpha.watch.rc"
tick
eq "failed run => status error" error "$(rfield alpha.watch status)"
has "error names the collector exit" "collector exited 1" "$(cat "$STATE/alpha.watch.receipt")"
eq "first failure pushes once" 1 "$(grep -c 'job alpha.watch failed' "$PUSHES")"
EA_NOW=$((T0 + 300)) tick
eq "second failure is silent" 1 "$(wc -l < "$PUSHES" | tr -d ' ')"
EA_NOW=$((T0 + 600)) tick
[ -e "$STATE/alpha.watch.paused" ] && ok "third failure pauses the job" || bad "job not paused"
eq "pause pushes once" 1 "$(grep -c 'job alpha.watch paused' "$PUSHES")"
EA_NOW=$((T0 + 900)) tick
eq "a paused job does not run" 3 "$(calls alpha.watch)"
has "list shows paused" "paused" "$(bash "$CTL" list)"
rm -f "$TMP/h.alpha.watch.rc"
bash "$CTL" resume alpha.watch >/dev/null
EA_NOW=$((T0 + 1200)) tick
eq "resumed job runs and succeeds" ok "$(rfield alpha.watch status)"
[ -e "$STATE/alpha.watch.failures" ] && bad "streak not cleared by success" || ok "success clears the streak"

echo 3 > "$TMP/h.alpha.watch.rc"
EA_NOW=$((T0 + 1500)) tick
has "exit 3 with no recorded reason still says the collector was unavailable" "collector unavailable (exit 3)" "$(cat "$STATE/alpha.watch.receipt")"
rm -f "$TMP/h.alpha.watch.rc"

echo "collector: C9 read failed" > "$TMP/h.alpha.watch.err"
EA_NOW=$((T0 + 1800)) tick
eq "a logged Phase A error => partial" partial "$(rfield alpha.watch status)"
rm -f "$TMP/h.alpha.watch.err"

# --------------------------------------------------------------------------------------------
echo "== 6b. an automatic pause expires after guards.auto_resume_after_hours; a manual one does not =="
H=3600
reset_state; base_config "        guards:
          pause_after_failures: 1
          auto_resume_after_hours: 2"
echo 1 > "$TMP/h.alpha.watch.rc"
tick
eq "auto pause marker records the tick time" "auto 2026-11-09T10:00:00Z" "$(cat "$STATE/alpha.watch.paused")"
has "list says when an auto pause ends" "auto-paused; resumes 2026-11-09 12:00" "$(bash "$CTL" list)"
EA_NOW=$((T0 + 2*H - 60)) tick
eq "still paused just before expiry" 1 "$(calls alpha.watch)"
EA_NOW=$((T0 + 2*H)) tick
eq "runs once the pause expires" 2 "$(calls alpha.watch)"
eq "a failing retry re-pauses at once" "auto 2026-11-09T12:00:00Z" "$(cat "$STATE/alpha.watch.paused")"
eq "the re-pause pushes" 2 "$(grep -c 'job alpha.watch paused' "$PUSHES")"
rm -f "$TMP/h.alpha.watch.rc"
EA_NOW=$((T0 + 4*H)) tick
eq "a passing retry after expiry is ok" ok "$(rfield alpha.watch status)"
[ -e "$STATE/alpha.watch.failures" ] && bad "streak not cleared after auto-resume" || ok "success after auto-resume clears the streak"

reset_state; base_config "        guards:
          auto_resume_after_hours: 2"
bash "$CTL" pause alpha.watch >/dev/null
has "list marks a manual pause" "manually paused" "$(bash "$CTL" list)"
EA_NOW=$((T0 + 1000*H)) tick
eq "a manual pause never expires" 0 "$(calls alpha.watch)"

reset_state; base_config
mkdir -p "$STATE"; echo "2026-11-09T10:00:00Z" > "$STATE/alpha.watch.paused"
EA_NOW=$((T0 + 24*H - 60)) tick
eq "a legacy bare-timestamp pause is auto; default holds it 24h" 0 "$(calls alpha.watch)"
EA_NOW=$((T0 + 24*H)) tick
eq "and it expires at 24h" 1 "$(calls alpha.watch)"

reset_state; base_config "        guards:
          auto_resume_after_hours: 0"
mkdir -p "$STATE"; echo "auto 2026-11-09T10:00:00Z" > "$STATE/alpha.watch.paused"
EA_NOW=$((T0 + 1000*H)) tick
eq "auto_resume_after_hours 0 never auto-resumes" 0 "$(calls alpha.watch)"
has "list says it waits for a resume" "auto-paused; resume manually" "$(bash "$CTL" list)"

reset_state; base_config "        guards:
          auto_resume_after_hours: 2"
mkdir -p "$STATE"; echo "auto 2026-11-09T10:00:00Z" > "$STATE/alpha.watch.paused"
EA_NOW=$((T0 + 2*H)) bash "$CTL" run alpha.watch >/dev/null 2>&1
eq "jobs-ctl run honors an expired auto pause" 1 "$(calls alpha.watch)"

# --------------------------------------------------------------------------------------------
echo "== 7. a hung job is killed at its timeout and still leaves a receipt =="
reset_state; base_config
echo 30 > "$TMP/h.alpha.watch.sleep"
t_start=$(date +%s)
EA_JOB_MAX_SECONDS=2 tick
t_took=$(( $(date +%s) - t_start ))
[ "$t_took" -lt 15 ] && ok "run ended at the timeout (${t_took}s), not when the handler finished" || bad "run waited ${t_took}s for the hung handler"
eq "timed-out run => error" error "$(rfield alpha.watch status)"
has "receipt says timed out" "timed out after 2s" "$(cat "$STATE/alpha.watch.receipt")"
hpid="$(cat "$TMP/h.alpha.watch.pid")"
sleep 1
kill -0 "$hpid" 2>/dev/null && bad "hung handler survived" || ok "hung handler was killed"
rm -f "$TMP/h.alpha.watch.sleep"

# --------------------------------------------------------------------------------------------
echo "== 8. drafting: ground truth decides, and the poll lock defers =="
reset_state; base_config
echo "20261109-100000-slack-question-a.md" > "$TMP/h.alpha.watch.items"
CLAUDE_MODE=move tick
eq "items counted" 1 "$(rfield alpha.watch items)"
eq "drafting done when the file reached drafts/" done "$(rfield alpha.watch drafting)"
eq "status ok" ok "$(rfield alpha.watch status)"
[ -f "$EA_AGENT_DIR/queue/drafts/20261109-100000-slack-question-a.md" ] && ok "item is in drafts/" || bad "item not in drafts/"
has "drafting prompt forbids polling" "Do NOT poll any source" "$(cat "$TMP/claude.calls")"
has "drafting prompt names the manifest" "/manifest.tsv — one tab-separated row per item" "$(cat "$TMP/claude.calls")"
has "drafting prompt points at the per-type drafting spec" "${REPO_ROOT}/references/drafting.md says for its type" "$(cat "$TMP/claude.calls")"
[ -f "$REPO_ROOT/references/drafting.md" ] && ok "the drafting spec exists" || bad "references/drafting.md missing"

reset_state; base_config
tick
eq "nothing collected: ok" ok "$(rfield alpha.watch status)"
eq "nothing collected: items 0" 0 "$(rfield alpha.watch items)"
[ -e "$TMP/claude.calls" ] && bad "a run with nothing to draft started the model" || ok "nothing to draft: no model run"
reset_state; base_config
echo "20261109-100000-slack-question-a.md" > "$TMP/h.alpha.watch.items"
CLAUDE_MODE=move tick
has "drafting run uses the poll allowlist" "Bash(gh pr view:*)" "$(cat "$TMP/claude.calls")"
case "$(cat "$TMP/claude.calls")" in *"slack-mcp.sh send"*|*"spy send"*) bad "send verb leaked into the allowlist" ;; *) ok "no Slack send verb" ;; esac

printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s"\n' "$TMP/spy.argv" > "$TMP/bin/spy"; chmod +x "$TMP/bin/spy"
reset_state; base_config; rm -f "$TMP/spy.argv"
printf 'agent:\n  autonomy:\n    auto_execute: [slack-react]\n  slack:\n    reactions:\n      drafted: memo\n' >> "$CFG"
echo "20261109-100000-slack-question-r.md" > "$TMP/h.alpha.watch.items"
tick
eq "no drafted reaction for an item that did not reach drafts/" "" "$(cat "$TMP/spy.argv" 2>/dev/null)"
reset_state; base_config; rm -f "$TMP/spy.argv"
printf 'agent:\n  autonomy:\n    auto_execute: [slack-react]\n  slack:\n    reactions:\n      drafted: memo\n' >> "$CFG"
echo "20261109-100000-slack-question-r.md" > "$TMP/h.alpha.watch.items"
CLAUDE_MODE=move tick
eq "a drafted Slack item gets the drafted reaction" "react C1 1700000000.000100 memo --json" "$(cat "$TMP/spy.argv" 2>/dev/null)"

reset_state; base_config
echo "20261109-100000-slack-question-b.md" > "$TMP/h.alpha.watch.items"
CLAUDE_MODE=none tick
eq "model claimed nothing moved => incomplete" incomplete "$(rfield alpha.watch drafting)"
eq "incomplete drafting => partial" partial "$(rfield alpha.watch status)"

reset_state; base_config
echo "20261109-100000-slack-question-c.md" > "$TMP/h.alpha.watch.items"
sleep 30 & LIVE=$!
echo "$LIVE" > "$EA_AGENT_DIR/state/drafting.lock"
CLAUDE_MODE=move tick
eq "another drafter running => drafting deferred" deferred "$(rfield alpha.watch drafting)"
eq "deferral is not a failure" ok "$(rfield alpha.watch status)"
[ -e "$TMP/claude.calls" ] && bad "claude ran despite the drafting lock" || ok "claude not started while another drafter runs"
has "deferred item stays in incoming/" "slack-question-c.md" "$(ls "$EA_AGENT_DIR/queue/incoming")"
[ "$(cat "$EA_AGENT_DIR/state/drafting.lock")" = "$LIVE" ] && ok "the holder's lock is left alone" || bad "drafting lock clobbered"
kill "$LIVE" 2>/dev/null; wait "$LIVE" 2>/dev/null

reset_state; base_config
echo "20261109-100000-slack-question-d.md" > "$TMP/h.alpha.watch.items"
( exit 0 ) & DEAD=$!; wait "$DEAD"
echo "$DEAD" > "$EA_AGENT_DIR/state/drafting.lock"
CLAUDE_MODE=move tick
eq "a dead holder's lock is reclaimed" done "$(rfield alpha.watch drafting)"
[ -e "$EA_AGENT_DIR/state/drafting.lock" ] && bad "drafting lock left behind" || ok "drafting lock released"

# --------------------------------------------------------------------------------------------
echo "== 9. invalid jobs are recorded, not run =="
reset_state; EVERY=10s base_config
tick
eq "invalid job did not run" 0 "$(calls alpha.watch)"
has "reason recorded" "below the 1m floor" "$(cat "$STATE/alpha.watch.invalid" 2>/dev/null)"
has "list shows invalid with its reason" "invalid: every '10s'" "$(bash "$CTL" list)"
before="$(grep -c invalid "$EA_AGENT_DIR/state/jobs.log")"
EA_NOW=$((T0 + 60)) tick
eq "unchanged reason is not re-logged every tick" "$before" "$(grep -c invalid "$EA_AGENT_DIR/state/jobs.log")"

# --------------------------------------------------------------------------------------------
echo "== 10. no jobs => the tick is inert =="
reset_state
printf 'projects:\n  alpha:\n    path: "/tmp/alpha"\n' > "$CFG"
tick
[ -e "$STATE" ] && [ -n "$(ls -A "$STATE")" ] && bad "state written with no jobs" || ok "nothing written"
has "list says none" "No scheduled jobs configured." "$(bash "$CTL" list)"

# --------------------------------------------------------------------------------------------
echo "== 10b. slack/cr-qa: validation, dispatch, exclusivity =="
export EA_JOB_HANDLER_SLACK_CR_QA="$TMP/handler"
crqa_config() {  # crqa_config <line-to-drop-regex> [extra job lines]
  cat <<YAML | grep -vE "${1:-^\$NONE}" > "$CFG"
projects:
  web:
    path: "/tmp/web"
    tracker: jira
    github:
      owner: acme
      repos: [web]
    slack:
      channels: ["C0123456789"]
    jobs:
      - id: crqa
        integration: slack
        action: cr-qa
        every: 5m
        channel: C0123456789
        trusted_slack_users: [U0TRUSTED]
        trusted_authors: ["acc-tom"]
        transition: "Ready for Upload"
        security:
          command: ~/bin/review.sh
${2:-}
YAML
}
reset_state; crqa_config
tick
eq "valid cr-qa job runs its handler" 1 "$(calls web.crqa)"
[ -e "$STATE/web.crqa.invalid" ] && bad "valid job marked invalid: $(cat "$STATE/web.crqa.invalid")" || ok "no invalid file"
list_out="$(bash "$CTL" list 2>&1)"
printf '%s' "$list_out" | grep -qE 'invalid|unbound' && bad "jobs-ctl list misreports a valid cr-qa job: $list_out" || ok "jobs-ctl list shows the cr-qa job as valid"
LG="$STATE/web.crqa.requests.tsv"
printf '1.0\thttps://github.com/acme/web/pull/7\tENG-7\terror\t3\tabc\t5\n2.0\thttps://github.com/Acme/Web/pull/7\tENG-7\tqa-not-run\t1\tabc\t5\n3.0\thttps://github.com/acme/web/pull/8\tENG-8\tapproved\t1\tdef\t5\n' > "$LG"
out="$(bash "$CTL" requeue web.crqa 1.0 2>&1)"
eq "requeue by request ts: reports every request for that PR" "requeued 2 request(s) for https://github.com/acme/web/pull/7 in web.crqa" "$out"
eq "requeue: the PR's rows become retries due now, other PRs untouched" \
  "1.0|retry|0||0;2.0|retry|0||0;3.0|approved|1|def|5" "$(awk -F'\t' '{ printf "%s%s|%s|%s|%s|%s", (NR > 1 ? ";" : ""), $1, $4, $5, $6, $7 }' "$LG")"
bash "$CTL" requeue web.crqa https://github.com/acme/web/pull/9 >/dev/null 2>&1
eq "requeue of an unknown request fails" 2 "$?"
inv() { reset_state; crqa_config "$1" "${2:-}"; tick; cat "$STATE/web.crqa.invalid" 2>/dev/null; }
eq "needs channel" "cr-qa needs channel" "$(inv '^        channel:')"
eq "needs trusted_slack_users" "cr-qa needs trusted_slack_users" "$(inv 'trusted_slack_users')"
eq "needs trusted_authors" "cr-qa needs trusted_authors" "$(inv 'trusted_authors')"
eq "needs transition" "cr-qa needs transition" "$(inv 'transition:')"
eq "needs jira tracker" "cr-qa needs projects.web.tracker: jira" "$(inv 'tracker: jira')"
eq "needs github repos" "cr-qa needs projects.web.github.repos" "$(inv 'repos: \[web\]')"
eq "needs security.command" "cr-qa security.command is required" "$(inv 'command:')"
eq "relative security.command" "cr-qa security.command 'bin/review.sh' must be an absolute or ~/ path" \
  "$(reset_state; crqa_config '' ; sed -i.bak 's#~/bin/review.sh#bin/review.sh#' "$CFG"; tick; cat "$STATE/web.crqa.invalid")"
eq "absolute qa.script_runner is valid" "" "$(inv '^\$NONE' '        qa: { script_runner: ~/bin/qa-php.sh }')"
eq "relative qa.script_runner refused" "cr-qa qa.script_runner 'bin/qa-php.sh' must be an absolute or ~/ path" \
  "$(inv '^\$NONE' '        qa: { script_runner: bin/qa-php.sh }')"
eq "a script_runners map is valid" "" \
  "$(inv '^\$NONE' '        qa: { script_runners: { default: { command: ~/a.sh, description: unit }, stack: { command: ~/b.sh, description: stack, lock: cloud-agent, lock_timeout: 20m } } }')"
eq "script_runner and script_runners together refused" "cr-qa qa.script_runner and qa.script_runners are exclusive" \
  "$(inv '^\$NONE' '        qa: { script_runner: ~/a.sh, script_runners: { stack: { command: ~/b.sh } } }')"
eq "relative runner command refused" "cr-qa qa.script_runners.stack.command 'b.sh' must be an absolute or ~/ path" \
  "$(inv '^\$NONE' '        qa: { script_runners: { stack: { command: b.sh } } }')"
eq "runner description required with several runners" "cr-qa qa.script_runners.stack.description is required when there is more than one runner" \
  "$(inv '^\$NONE' '        qa: { script_runners: { default: { command: ~/a.sh, description: unit }, stack: { command: ~/b.sh } } }')"
eq "runner lock with a path refused" "cr-qa qa.script_runners.stack.lock 'a/b' must match [A-Za-z0-9][A-Za-z0-9._-]*" \
  "$(inv '^\$NONE' '        qa: { script_runners: { stack: { command: ~/b.sh, lock: a/b } } }')"
eq "bad runner lock_timeout refused" "cr-qa qa.script_runners.stack.lock_timeout 'soon' must look like 30s, 5m, 2h or 1d" \
  "$(inv '^\$NONE' '        qa: { script_runners: { stack: { command: ~/b.sh, lock: x, lock_timeout: soon } } }')"
eq "bad runner name refused" "cr-qa qa.script_runners name 'Stack' must match [a-z][a-z0-9_-]*" \
  "$(inv '^\$NONE' '        qa: { script_runners: { Stack: { command: ~/b.sh } } }')"
has "unknown runner key refused" "qa.script_runners.stack: unknown key 'comand'" \
  "$(inv '^\$NONE' '        qa: { script_runners: { stack: { comand: ~/b.sh } } }')"
eq "runner prepare and exports are valid" "" \
  "$(inv '^\$NONE' '        qa: { script_runners: { stack: { command: ~/b.sh, prepare: ~/p.sh, exports: [APP_HOST, TEST_COMPANY_ID] } } }')"
eq "relative runner prepare refused" "cr-qa qa.script_runners.stack.prepare 'p.sh' must be an absolute or ~/ path" \
  "$(inv '^\$NONE' '        qa: { script_runners: { stack: { command: ~/b.sh, prepare: p.sh } } }')"
eq "scalar runner exports refused" "cr-qa qa.script_runners.stack.exports must be a list" \
  "$(inv '^\$NONE' '        qa: { script_runners: { stack: { command: ~/b.sh, prepare: ~/p.sh, exports: APP_HOST } } }')"
eq "lowercase export name refused" "cr-qa qa.script_runners.stack.exports name 'app_host' must match [A-Z][A-Z0-9_]*" \
  "$(inv '^\$NONE' '        qa: { script_runners: { stack: { command: ~/b.sh, prepare: ~/p.sh, exports: [app_host] } } }')"
for v in PATH HOME BASH_ENV LD_PRELOAD DYLD_INSERT_LIBRARIES; do
  eq "export of ${v} refused" "cr-qa qa.script_runners.stack.exports may not name ${v}" \
    "$(inv '^\$NONE' "        qa: { script_runners: { stack: { command: ~/b.sh, prepare: ~/p.sh, exports: [APP_HOST, ${v}] } } }")"
done
eq "exports without prepare refused" "cr-qa qa.script_runners.stack.exports needs prepare" \
  "$(inv '^\$NONE' '        qa: { script_runners: { stack: { command: ~/b.sh, exports: [APP_HOST] } } }')"
has "unknown reactions key" "reactions" "$(inv '^\$NONE' '        reactions: { claim: eyes, aprove: approve }')"
eq "require.statuses list is valid" "" "$(inv '^\$NONE' '        require: { statuses: [Code Review, QA] }')"
eq "scalar require.statuses refused" "cr-qa require.statuses must be a list" "$(inv '^\$NONE' '        require: { statuses: QA }')"
eq "unknown require key refused" "require: unknown key 'labels_any' (allowed: statuses)" "$(inv '^\$NONE' '        require: { labels_any: [x] }')"
eq "invalid job did not run" 0 "$(calls web.crqa)"
crqa_channel() { reset_state; crqa_config '^        channel: C0123456789$' "$1"; tick; cat "$STATE/web.crqa.invalid" 2>/dev/null; }
eq "a list of channels is valid" "" "$(crqa_channel '        channel: [C0123456789, C0987654321]')"
eq "a block list of channels is valid" "" "$(crqa_channel '        channel:
          - C0123456789
          - C0987654321')"
eq "an empty channel list is refused" "cr-qa needs channel" "$(crqa_channel '        channel: []')"
eq "a channel that is not an ID is refused" "cr-qa channel must be a Slack channel ID or a list of them" \
  "$(crqa_channel '        channel: [C0123456789, "#podracers"]')"

# --------------------------------------------------------------------------------------------
echo "== 10c. <integration>/watch: validation, dispatch, collector mapping =="
watch_config() {  # watch_config <integration> [extra project lines] [extra job lines]
  cat > "$CFG" <<YAML
projects:
  alpha:
    path: "/tmp/alpha"
    tracker: "github-issues"
    github:
      owner: acme
      repos: [web]
      review_requested_for: tom
      issues:
        assignee: tom
${2:-}
    jobs:
      - id: w
        integration: $1
        action: watch
        every: 5m
${3:-}
YAML
}
winv() { reset_state; watch_config "$@"; tick; cat "$STATE/alpha.w.invalid" 2>/dev/null; }
eq "github:watch with review config is valid" "" "$(winv github)"
eq "github-issues:watch on a github-issues tracker is valid" "" "$(winv github-issues)"
eq "jira:watch needs the jira source configured" "jira:watch: tracker is github-issues, no jira section" "$(winv jira)"
eq "slite:watch needs a slite section" "slite:watch: no slite section configured" "$(winv slite)"
eq "slite:watch with doc_labels is valid" "" "$(winv slite '    slite:
      doc_labels: [needs-review]')"
reset_state; watch_config github
tick
eq "github:watch dispatches to the watch handler" 1 "$(calls alpha.w)"

# The real handler must reach the right collector. Each collector names itself in its log.
wrun() { bash "$REPO_ROOT/scripts/job-watch.sh" --integration "$1" --project alpha --job alpha.w \
           --manifest "$TMP/wm" --errors "$TMP/we" --run-ts 2026-11-09T10:00:00Z 2>&1; echo "rc=$?"; }
unset EA_JOB_HANDLER_WATCH
printf '#!/bin/bash\nexit 0\n' > "$TMP/bin/gh"; chmod +x "$TMP/bin/gh"
reset_state; watch_config jira '    jira:
      project: ENG
      assignee: tom'
out="$(wrun jira)"; has "jira unavailable exits 3" "rc=3" "$out"
eq "jira preflight reason recorded" "collector unavailable: agent.jira.site is not set" "$(cat "$TMP/we")"
reset_state; watch_config slite '    slite:
      doc_labels: [needs-review]'
: > "$TMP/we"; out="$(wrun slite)"; has "slite unavailable exits 3" "rc=3" "$out"
eq "slite preflight reason recorded" "collector unavailable: no Slite API key available (checked env/file/keychain)" "$(cat "$TMP/we")"
reset_state; watch_config github-issues
: > "$TMP/we"; out="$(wrun github-issues)"; has "github-issues maps to poll-github-issues.sh" "Found 0 issue(s)" "$out"; has "rc 0" "rc=0" "$out"
has "unknown integration is a usage error" "rc=2" "$(wrun gitlab)"

echo "== 10c2. collector --check: availability without network or state =="
export NET_CALLS="$TMP/net.calls"
printf '#!/bin/bash\necho "gh $*" >> "$NET_CALLS"; exit 0\n'   > "$TMP/bin/gh";   chmod +x "$TMP/bin/gh"
printf '#!/bin/bash\necho "curl $*" >> "$NET_CALLS"; exit 0\n' > "$TMP/bin/curl"; chmod +x "$TMP/bin/curl"
check() {  # check <collector> — prints "rc=<n> <last stderr line>"
  local out rc; : > "$NET_CALLS"
  out="$(bash "$REPO_ROOT/scripts/$1.sh" --check 2>&1 >/dev/null)"; rc=$?
  printf 'rc=%s %s' "$rc" "$(printf '%s' "$out" | tail -1)"
}
check_cfg() { printf '%s\n' "$@" > "$CFG"; rm -f "$EA_AGENT_DIR/state/.ea-config"*; }
reset_state; check_cfg 'projects:' '  alpha:' '    path: "/tmp/alpha"'
eq "github PRs available when gh is installed" "rc=0 " "$(check poll-github-prs)"
eq "github issues available when gh is installed" "rc=0 " "$(check poll-github-issues)"
if command -v jq >/dev/null 2>&1; then
  has "jira without site" "rc=3 poll-jira: agent.jira.site is not set" "$(check poll-jira)"
  check_cfg 'agent:' '  jira:' '    site: acme.atlassian.net'
  has "jira without email" "rc=3 poll-jira: agent.jira.email is not set" "$(check poll-jira)"
  check_cfg 'agent:' '  jira:' '    site: acme.atlassian.net' '    email: dev@example.com' '    api_token_env: EA_TEST_JIRA'
  has "jira without token" "rc=3 poll-jira: no Jira API token available" "$(check poll-jira)"
  eq "jira with token is available" "rc=0 " "$(EA_TEST_JIRA=t check poll-jira)"
  check_cfg 'agent:' '  slite:' '    api_key_env: EA_TEST_SLITE'
  has "slite without key" "rc=3 poll-slite: no Slite API key available" "$(check poll-slite)"
  eq "slite with key is available" "rc=0 " "$(EA_TEST_SLITE=k check poll-slite)"
  check_cfg 'agent:' '  slack:' '    bin: "/nonexistent/spy"' '  typesafe:' '    api_key_env: EA_TEST_TSK'
  has "slack without TypeSafe" "rc=3 poll-slack: no TypeSafe credential available" "$(check poll-slack)"
  has "slack without its binary" "rc=3 poll-slack: Slack binary '/nonexistent/spy' not found" "$(EA_TEST_TSK=k check poll-slack)"
  check_cfg 'agent:' '  slack:' "    bin: \"$TMP/bin/gh\"" '  typesafe:' '    api_key_env: EA_TEST_TSK'
  eq "slack with TypeSafe and binary is available" "rc=0 " "$(EA_TEST_TSK=k check poll-slack)"
else
  echo "  SKIP: jq not installed"
fi
eq "--check made no gh or curl call" "" "$(cat "$NET_CALLS")"
eq "--check wrote no state file" "" "$(find "$EA_AGENT_DIR/state" -name '*state.yaml' 2>/dev/null)"
rm -f "$TMP/bin/gh" "$TMP/bin/curl"

echo "== 10c3. jobs list shows why a watch job's collector cannot run =="
reset_state; watch_config jira '    jira:
      project: ENG
      assignee: tom' | true
sed -i.bak 's/tracker: "github-issues"/tracker: "jira"/' "$CFG"
has "list names the missing dependency" "unavailable: agent.jira.site is not set" "$(bash "$CTL" list)"

echo "== 10c4. resume sweep: each job re-emits only its own stranded items =="
reset_state
printf '#!/bin/bash\nexit 0\n' > "$TMP/bin/gh"; chmod +x "$TMP/bin/gh"
cat > "$CFG" <<'YAML'
projects:
  alpha:
    path: "/tmp/alpha"
    tracker: "github-issues"
    github:
      owner: acme
      repos: [web]
      issues:
        assignee: tom
    jobs:
      - id: w
        integration: github-issues
        action: watch
        every: 5m
  beta:
    path: "/tmp/beta"
    tracker: "github-issues"
    github:
      owner: acme
      repos: [api]
      issues:
        assignee: tom
    jobs:
      - id: w
        integration: github-issues
        action: watch
        every: 5m
YAML
rm -f "$EA_AGENT_DIR/state/.ea-config"*
strand() {  # strand <name> <type> <source> <project>
  printf -- '---\ntype: %s\nsource: %s\nsource_id: "acme/%s#1"\ntitle: "t"\nproject: "%s"\n---\n## Context\n' \
    "$2" "$3" "$1" "$4" > "$EA_AGENT_DIR/queue/incoming/$1.md"
}
strand a-ticket ticket github alpha
strand a-pr pr-review github alpha
strand a-jira ticket jira alpha
strand b-ticket ticket github beta
strand u-ticket ticket github _unrouted
resumed() {  # resumed <project> — manifest resume rows' basenames, sorted
  : > "$TMP/wm.$1"
  bash "$REPO_ROOT/scripts/job-watch.sh" --integration github-issues --project "$1" --job "$1.w" \
    --manifest "$TMP/wm.$1" --errors "$TMP/we" --run-ts 2026-11-09T10:00:00Z >/dev/null 2>&1
  awk -F'\t' '$1 == "resume" { n = split($2, p, "/"); print p[n] }' "$TMP/wm.$1" | sort | tr '\n' ' ' | sed 's/ $//'
}
eq "alpha's job takes its own ticket and the unrouted one (first key owns unrouted)" \
   "a-ticket.md u-ticket.md" "$(resumed alpha)"
eq "beta's job takes only its own ticket" "b-ticket.md" "$(resumed beta)"
date -u +%Y-%m-%dT%H:%M:%SZ > "$STATE/alpha.w.paused"
eq "a paused owner hands unrouted items to the next job" "b-ticket.md u-ticket.md" "$(resumed beta)"
rm -f "$TMP/bin/gh"

echo "== 10d. the real PR collector: own project only, own state file =="
reset_state
export GH_ARGV="$TMP/gh.argv"; : > "$GH_ARGV"
cat > "$TMP/bin/gh" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$GH_ARGV"
repo=""; while [ $# -gt 0 ]; do case "$1" in --repo) repo="$2"; shift 2 ;; *) shift ;; esac; done
[ "$repo" = "acme/web" ] || exit 0
t="$(printf 'Fix login' | base64)"; b="$(printf 'body' | base64)"
printf '7\t%s\tdev\thttps://github.com/acme/web/pull/7\t\tfix-login\tmain\t3\ttom\t%s\n' "$t" "$b"
EOF
chmod +x "$TMP/bin/gh"
cat > "$CFG" <<'YAML'
projects:
  alpha:
    path: "/tmp/alpha"
    tracker: "none"
    github:
      owner: acme
      repos: [web]
      review_requested_for: tom
    jobs:
      - id: prs
        integration: github
        action: watch
        every: 5m
  beta:
    path: "/tmp/beta"
    tracker: "none"
    github:
      owner: acme
      repos: [api]
      review_requested_for: tom
YAML
CLAUDE_MODE=move tick
has "queried the job's repo" "--repo acme/web" "$(cat "$GH_ARGV")"
case "$(cat "$GH_ARGV")" in *"acme/api"*) bad "queried another project's repo" ;; *) ok "did not query beta's repo" ;; esac
eq "one pr-review drafted" "pr-review" "$(awk '/^type:/{print $2; exit}' "$EA_AGENT_DIR"/queue/drafts/*.md 2>/dev/null)"
has "seen PR recorded in the job's own state file" "acme/web#7" "$(cat "$STATE/alpha.prs.state.yaml" 2>/dev/null)"
eq "no state written outside state/jobs/" "" "$(find "$EA_AGENT_DIR/state" -name '*.yaml' ! -path '*/jobs/*')"
eq "receipt ok" ok "$(rfield alpha.prs status)"
rm -f "$TMP/bin/gh"

# --------------------------------------------------------------------------------------------
echo "== 11. the real Slack collector: own channels only, own cutoff file =="
if command -v jq >/dev/null 2>&1; then
  reset_state; unset EA_JOB_HANDLER_WATCH
  export SPY_ARGV="$TMP/spy.argv"; : > "$SPY_ARGV"
  cat > "$TMP/bin/spy" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$SPY_ARGV"
case "${1:-}" in
  read) [ "$2" = "C1" ] && printf '[{"ts":"1794218000.000100","user_id":"UX","user_name":"x","reply_count":0,"thread_ts":null,"text":"how do I deploy this?"}]' || echo '[]' ;;
  *) echo '[]' ;;
esac
EOF
  chmod +x "$TMP/bin/spy"
  cat > "$TMP/bin/curl" <<'EOF'
#!/bin/bash
out=""; prev=""
for a in "$@"; do case "$prev" in -o) out="$a" ;; esac; prev="$a"; done
cat > /dev/null
printf '%s' '{"model":"jev-latest","answers":{"is_question":{"type":"noul","noul":0.9},"directed_at_user":{"type":"noul","noul":0.9},"already_answered":{"type":"noul","noul":0.1},"needs_engineer":{"type":"noul","noul":0.9}},"usage":{"input_tokens":1,"output_tokens":1}}' > "$out"
printf '200'
EOF
  chmod +x "$TMP/bin/curl"
  export EA_TEST_TS_KEY="k"
  cat > "$CFG" <<'YAML'
agent:
  slack:
    workspace: "myco"
  typesafe:
    api_key_env: "EA_TEST_TS_KEY"
projects:
  alpha:
    path: "/tmp/alpha"
    tracker: "none"
    slack:
      channels: ["C1"]
      keywords: ["deploy"]
    jobs:
      - id: watch
        integration: slack
        action: watch
        every: 5m
  beta:
    path: "/tmp/beta"
    tracker: "none"
    slack:
      channels: ["C2"]
      keywords: ["deploy"]
YAML
  CLAUDE_MODE=move tick
  has "read the job's channel" "read C1" "$(cat "$SPY_ARGV")"
  case "$(cat "$SPY_ARGV")" in *"read C2"*) bad "read another project's channel" ;; *) ok "did not read beta's channel" ;; esac
  eq "one item drafted" 1 "$(ls "$EA_AGENT_DIR/queue/drafts" | wc -l | tr -d ' ')"
  has "cutoff written to the job's own state file" "last_checked_ts" "$(cat "$STATE/alpha.watch.state.yaml" 2>/dev/null)"
  eq "no state written outside state/jobs/" "" "$(find "$EA_AGENT_DIR/state" -name '*.yaml' ! -path '*/jobs/*')"
  eq "receipt ok" ok "$(rfield alpha.watch status)"
else
  echo "  SKIP: jq not installed"
fi

echo "== 11b. jobs-default-watch.sh: one watch job per configured, unwatched source =="
DW="$REPO_ROOT/scripts/jobs-default-watch.sh"
cat > "$CFG" <<'YAML'
projects:
  alpha:
    path: "/tmp/alpha"
    tracker: "jira"
    jira:
      project: "ENG"
    github:
      owner: acme
      repos: [web]
      review_requested_for: tom
    slack:
      channels: ["C1"]
    jobs:
      - id: sw
        integration: slack
        action: watch
        every: 5m
        watch: [channels]
  beta:
    path: "/tmp/beta"
    tracker: "none"
    slack:
      channels: ["C2"]
    jobs:
      - id: slack-watch
        integration: jira
        action: implement-next
        every: 5m
  gamma:
    path: "/tmp/gamma"
    tracker: "none"
YAML
want="      - id: github-watch
        integration: github
        action: watch
        every: 15m
      - id: jira-watch
        integration: jira
        action: watch
        every: 15m"
eq "configured, unwatched sources only; an existing slack watch is kept" "$want" "$(bash "$DW" alpha)"
cp "$CFG" "$TMP/dw.yaml"
ADD="$want" awk '{print} /^        watch: \[channels\]$/ && !d {print ENVIRON["ADD"]; d=1}' "$TMP/dw.yaml" > "$CFG"
reset_state
eq "appended entries are valid jobs" "alpha.github-watch:ok alpha.jira-watch:ok" \
  "$( . "$REPO_ROOT/scripts/lib-paths.sh"; . "$REPO_ROOT/scripts/lib-jobs.sh"; rows="$(jobs_enumerate)"
      printf '%s\n' "$rows" | awk -F'|' '$1=="alpha" && $3 ~ /-watch$/' | while IFS= read -r r; do
        printf '%s.%s:%s ' alpha "$(printf '%s' "$r" | cut -d'|' -f3)" "$(jobs_validate "$r" "$rows" >/dev/null && echo ok || echo bad)"
      done | sed 's/ $//')"
eq "re-running after appending proposes nothing" "" "$(bash "$DW" alpha)"
cp "$TMP/dw.yaml" "$CFG"
want="      - id: slack-watch-2
        integration: slack
        action: watch
        every: 10m
        watch: [channels]"
eq "slack gets watch: [channels]; a taken id gets a suffix; --every applies" "$want" "$(bash "$DW" beta --every 10m)"
out="$(bash "$DW" gamma 2>&1)"; rc=$?
eq "nothing configured: no output" "" "$out"
eq "nothing configured: exit 0" 0 "$rc"
out="$(bash "$DW" nope 2>&1)"; rc=$?
eq "unknown project: exit 2" 2 "$rc"
eq "unknown project: message" "jobs-default-watch: no project 'nope' in engineer.yaml" "$out"
out="$(bash "$DW" alpha --every 5 2>&1)"; rc=$?
eq "malformed --every: exit 2" 2 "$rc"
eq "malformed --every: message" "jobs-default-watch: --every '5' must look like 30s, 5m, 2h or 1d" "$out"
want="      - id: slack-watch-2
        integration: slack
        action: watch
        every: 1h
        hours: \"9-17\"
        watch: [channels]"
eq "--hours adds a window to each entry" "$want" "$(bash "$DW" beta --every 1h --hours 9-17)"
out="$(bash "$DW" beta --hours 17-9 2>&1)"; rc=$?
eq "inverted --hours: exit 2" 2 "$rc"
eq "inverted --hours: message" "jobs-default-watch: --hours '17-9' must be start-end with 0 <= start < end <= 24" "$out"
out="$(bash "$DW" beta --hours 9-25 2>&1)"; rc=$?
eq "--hours past 24: exit 2" 2 "$rc"

echo "== 12. queue hygiene runs in the tick, at most every EA_HYGIENE_EVERY, under drafting.lock =="
hitem() {  # hitem <dir> <file> <source_id> [draft]
  printf -- '---\ntype: ticket\nsource: jira\nsource_id: "%s"\ntitle: "t"\nstatus: drafted\nproject: "alpha"\n---\n## Context\nBody.\n' "$3" \
    > "$EA_AGENT_DIR/queue/$1/$2"
  [ "${4:-}" = draft ] && printf '\n## Draft Response\nPlan.\n' >> "$EA_AGENT_DIR/queue/$1/$2"
}
dup_pushes() { grep -c '^engineer-agent: duplicate queue items$' "$PUSHES"; }
HLAST="$STATE/_hygiene.last-run"

reset_state; base_config
hitem incoming 20260801-090000-ticket-ENG-1.md ENG-1 draft
EA_NOW="$T0" tick
[ -f "$EA_AGENT_DIR/queue/drafts/20260801-090000-ticket-ENG-1.md" ] \
  && ok "a stranded drafted item moves to drafts/ after one tick" || bad "stranded item not healed by the tick"
eq "last-run stamped with the tick's clock" "$T0" "$(cat "$HLAST" 2>/dev/null)"

hitem incoming 20260801-090100-ticket-ENG-2.md ENG-2 draft
EA_NOW="$((T0 + 600))" tick
[ -f "$EA_AGENT_DIR/queue/incoming/20260801-090100-ticket-ENG-2.md" ] \
  && ok "not due before 15m: hygiene does not run" || bad "hygiene ran before EA_HYGIENE_EVERY elapsed"
EA_HYGIENE_EVERY=5m EA_NOW="$((T0 + 600))" tick
[ -f "$EA_AGENT_DIR/queue/drafts/20260801-090100-ticket-ENG-2.md" ] \
  && ok "EA_HYGIENE_EVERY overrides the cadence" || bad "EA_HYGIENE_EVERY ignored"

reset_state; base_config
hitem drafts 20260801-090000-ticket-ENG-5.md ENG-5 draft
hitem drafts 20260802-090000-ticket-ENG-5.md ENG-5 draft
EA_NOW="$T0" tick
eq "an unresolved duplicate pushes on first sighting" 1 "$(dup_pushes)"
EA_NOW="$((T0 + 900))" tick
eq "an unchanged duplicate set does not push again" 1 "$(dup_pushes)"
hitem drafts 20260801-090000-ticket-ENG-6.md ENG-6 draft
hitem drafts 20260802-090000-ticket-ENG-6.md ENG-6 draft
EA_NOW="$((T0 + 1800))" tick
eq "a changed duplicate set pushes again" 2 "$(dup_pushes)"

reset_state; base_config
hitem drafts 20260801-090000-ticket-ENG-8.md ENG-8 draft
hitem completed 20260801-090000-ticket-ENG-8.md ENG-8 draft
mkdir -p "$EA_AGENT_DIR/state/implement-inflight"
sleep 30.0422 & LIVE=$!
printf '%s\talpha\n' "$LIVE" > "$EA_AGENT_DIR/state/implement-inflight/20260801-090000-ticket-ENG-8.md"
EA_NOW="$T0" tick
eq "a duplicate whose implementation is in flight does not push" 0 "$(dup_pushes)"
kill "$LIVE" 2>/dev/null; wait "$LIVE" 2>/dev/null
EA_NOW="$((T0 + 900))" tick
eq "the same duplicate pushes once the implementation is gone" 1 "$(dup_pushes)"

reset_state; base_config
hitem incoming 20260801-090000-ticket-ENG-7.md ENG-7 draft
sleep 30.0421 & LIVE=$!
echo "$LIVE" > "$EA_AGENT_DIR/state/drafting.lock"
EA_NOW="$T0" tick
[ -f "$EA_AGENT_DIR/queue/incoming/20260801-090000-ticket-ENG-7.md" ] \
  && ok "held drafting.lock skips hygiene" || bad "hygiene ran under a held drafting.lock"
[ -e "$HLAST" ] && bad "skipped hygiene stamped last-run" || ok "skipped hygiene leaves last-run unset"
eq "holder's lock left alone" "$LIVE" "$(cat "$EA_AGENT_DIR/state/drafting.lock")"
kill "$LIVE" 2>/dev/null; wait "$LIVE" 2>/dev/null; rm -f "$EA_AGENT_DIR/state/drafting.lock"
EA_NOW="$((T0 + 60))" tick
[ -f "$EA_AGENT_DIR/queue/drafts/20260801-090000-ticket-ENG-7.md" ] \
  && ok "next tick after the lock frees runs hygiene" || bad "hygiene not retried after the lock freed"

reset_state; base_config; sed -i.bak "s#\"/tmp/alpha\"#\"$TMP/wt-repo\"#" "$CFG"
git init -q "$TMP/wt-repo" && git -C "$TMP/wt-repo" -c user.name=t -c user.email=t@t commit -q --allow-empty -m i
git -C "$TMP/wt-repo" worktree add -q --detach "$EA_AGENT_DIR/worktrees/leaked-1794000000"
touch -t 202601010000 "$TMP/wt-repo/.git/worktrees/leaked-1794000000/gitdir"
EA_NOW="$T0" tick
[ -e "$EA_AGENT_DIR/worktrees/leaked-1794000000" ] \
  && bad "hygiene left an idle leaked worktree" || ok "hygiene removes an idle leaked worktree"
reset_state

echo "== 12b. rerun-pipeline refuses what it cannot resolve (launches: pr-pipeline.test.sh resume)"
reset_state
rerun() { bash "$CTL" rerun-pipeline "$@" 2>&1; }
printf '20261202-100000-ticket-ENG-4.md\talpha.auto\tmine\tENG-4\tjira\n' > "$EA_AGENT_DIR/state/autopilot-items.tsv"
out="$(rerun ENG-4)"; rc=$?
eq "an unfinished item is refused" "2|jobs-ctl: 20261202-100000-ticket-ENG-4.md is not in completed/; its implementation has not finished" "$rc|$out"
out="$(rerun ENG-77)"; rc=$?
eq "an unknown key is refused" "2|jobs-ctl: no autopilot item for 'ENG-77'" "$rc|$out"
out="$(rerun '../x.md')"; rc=$?
eq "a path is not an item" "2|jobs-ctl: no autopilot item for '../x.md'" "$rc|$out"
out="$(rerun ENG-4 --trust-head abc)"; rc=$?
eq "--trust-head needs a full SHA" "2|jobs-ctl: --trust-head needs a full commit SHA" "$rc|$out"
reset_state

echo "== 12c. stuck lists the tickets that need a person, with why and what next"
reset_state; base_config
stuck() { bash "$CTL" stuck "$@" 2>&1; }
eq "no ledger: nothing is stuck" "Nothing is stuck." "$(stuck)"
PPD="$EA_AGENT_DIR/state/pr-pipeline"
# sitem <n> <timestamp> — a finished autopilot item for acme/web#<n>, its pipeline folder in $SD
sitem() {
  local i="$2-ticket-gh-$1.md"
  printf '%s\talpha.auto\tmine\tacme/web#%s\tgithub\n' "$i" "$1" >> "$EA_AGENT_DIR/state/autopilot-items.tsv"
  SD="$PPD/${i%.md}"; mkdir -p "$SD"; echo "tom/issue-$1" > "$SD/branch"
  printf 'acme/web\t9%s\tmain\tabc\n' "$1" > "$SD/verified-pr"
  SI="$i"
}
sitem 1 20261202-100000; printf 'stopped\tbrowser test failed\n' > "$SD/result"; echo abc > "$SD/stopped_head"
printf 'ts\tphase\tdecision\n2026-12-02T11:00:00Z\tresult\tstopped\n' > "$SD/decisions.tsv"
eq "a stopped pipeline: reason, PR and next step" "acme/web#1  [alpha.auto]  PR pipeline stopped 2026-12-02T11:00:00Z, PR #91 in acme/web
    why:  browser test failed
    next: push a fix to tom/issue-1 (the pipeline resumes by itself while the job is unpaused), or after fixing the cause elsewhere: /engineer-agent jobs rerun-pipeline acme/web#1" "$(stuck)"
sitem 1 20261203-100000; printf 'ready\tPR #91 marked ready for review\n' > "$SD/result"
eq "a later run that finished hides the earlier stop" "Nothing is stuck." "$(stuck)"
for k in 1 '#1' ACME/web#1; do
  eq "asked for by '$k', a finished ticket says so" "acme/web#1  [alpha.auto]  ready, PR #91 in acme/web
    why:  PR #91 marked ready for review" "$(stuck "$k")"
done
eq "an unknown ticket points at preview" "No autopilot run for '11'. To see why a job passes it over: /engineer-agent jobs preview <project>.<id>" "$(stuck 11)"
sitem 2 20261204-100000; printf 'stopped\tCI failed\n' > "$SD/result"; : > "$SD/branch_gone"
eq "a stop whose branch was deleted is not stuck" "Nothing is stuck." "$(stuck)"
sitem 3 20261204-110000; printf 'stopped\tCI failed\n' > "$SD/result"; echo "pushed by mallory" > "$SD/unwatched"
has "a stop that no longer resumes says why" "not watched for new commits (pushed by mallory)" "$(stuck)"
sitem 4 20261204-120000; echo "/wt/four" > "$SD/needs-reconciliation"
has "an unverified PR names the kept worktree" "why:  work is kept in /wt/four" "$(stuck 4)"
sitem 5 20261204-130000; mkdir -p "$EA_AGENT_DIR/state/blocked"
printf '{"reason":"clarification","input":"Pick\\u001b[31m A\\nor B","item":"%s"}' "$SI" > "$EA_AGENT_DIR/state/blocked/alpha.auto-acme_web#5.json"
eq "a blocked ticket shows what it needs, on one printable line" "acme/web#5  [alpha.auto]  blocked before any work: clarification
    why:  the run asked for: Pick [31m A or B
    next: answer on the ticket; the job picks it up again once the ticket changes" "$(stuck 5)"
sitem 6 20261204-140000; : > "$EA_AGENT_DIR/queue/drafts/$SI"
has "an unreviewed draft is listed" "acme/web#6  [alpha.auto]  draft waiting in the review queue" "$(stuck)"
sitem 7 20261204-150000; printf 'stopped\tCI failed\n' > "$SD/result"; echo abc > "$SD/stopped_head"
mkdir -p "$SD/lock"; echo $$ > "$SD/lock/pid"
has "a pipeline running again is not listed" "0" "$(stuck | grep -c 'web#7 ')"
has "but is reported when asked for" "PR pipeline running now" "$(stuck 7)"
bash "$CTL" pause alpha.watch >/dev/null
has "a paused job is listed with its resume command" "next: /engineer-agent jobs resume alpha.watch" "$(stuck)"
rm -rf "$PPD" "$EA_AGENT_DIR/state/blocked" "$EA_AGENT_DIR/state/autopilot-items.tsv"
reset_state

echo "== 13. the tick sweeps delegated codex jobs, at most every EA_DELEGATE_SWEEP_EVERY"
reset_state; base_config
DLAST="$STATE/_delegate-sweep.last-run"
EA_NOW="$T0" tick
[ -e "$DLAST" ] && bad "sweep ran with no delegate jobs" || ok "no delegate jobs: no sweep"
DJ="$EA_AGENT_DIR/delegate/jobs/dg-20260801T090000Z-0123abcd"
mkdir -p "$DJ"
printf '{"state": "running", "attempt": 0, "updated_epoch": %s}\n' "$(date +%s)" > "$DJ/state.json"
printf '{"mode": "ask"}\n' > "$DJ/request.json"
EA_NOW="$T0" tick
eq "a job whose runner died is marked interrupted" interrupted \
  "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$DJ/state.json")"
eq "sweep stamped with the tick's clock" "$T0" "$(cat "$DLAST" 2>/dev/null)"
printf '{"state": "running", "attempt": 0, "updated_epoch": %s}\n' "$(date +%s)" > "$DJ/state.json"
EA_NOW="$((T0 + 600))" tick
eq "not due before 15m: no sweep" running \
  "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["state"])' "$DJ/state.json")"
rm -rf "$EA_AGENT_DIR/delegate"
reset_state

echo "== config lookups under pipefail (a match early in a config larger than a pipe buffer)"
{ printf 'agent.autonomy.auto_execute[]=implement\nprojects.p.trusted_authors[]=lead\nprojects.p.x=1\n'; seq -f 'filler.%g=x' 20000; } > "$TMP/bigcfg"
out="$(bash -c 'set -uo pipefail; source "$1/scripts/lib-jobs.sh"; source "$1/scripts/lib-assign-rules.sh"; EA_JOBS_CFG="$(cat "$2")"
  jobs_autonomy_allows implement && echo tier; _ar_is_list projects.p.trusted_authors && echo list
  v="$(_jcfg projects.p.x)" && echo "jcfg=$v"; v="$(_arc projects.p.x)" && echo "arc=$v"' _ "$REPO_ROOT" "$TMP/bigcfg" 2>&1 | paste -sd' ' -)"
eq "early matches succeed, whatever the config's size" "tier list jcfg=1 arc=1" "$out"

echo
echo "Passed: $PASS  Failed: $FAIL"
[ "$FAIL" -eq 0 ]
