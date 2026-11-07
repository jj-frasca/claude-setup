#!/usr/bin/env bash
# Unattended QuantForge autonomous-peer driver for Codex.
# Project instructions live in .claude/CODEX_CHARTER.md; this file only schedules,
# budgets, logs, watches, and alarms. It never inspects Claude locks or processes.
set -uo pipefail

JOB="qf-codex"
REPO="/Users/joefrasca/claude-work/quantforge-codex"
CHARTER="$REPO/.claude/CODEX_CHARTER.md"
STATE="$REPO/.claude/CODEX_RUNNING_STATE.md"
MISSION_FILE="/Users/joefrasca/claude-work/QUANTFORGE_MISSION.md"
REPORTS_DIR="$HOME/.claude/_reports"
LEDGER="$REPORTS_DIR/qf-codex-ledger.jsonl"
LOCK="/tmp/qf-codex.lock"
ENV_FILE="$HOME/.claude/.qf-codex.env"
RUN_TS="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
RUN_DATE="$(date +%F)"
RUN_WEEK="$(date +%G-W%V)"
RUN_LOG="$REPORTS_DIR/qf-codex-$(date +%Y%m%d-%H%M).log"

mkdir -p "$REPORTS_DIR"
[[ -f "$ENV_FILE" ]] && source "$ENV_FILE"

QFC_WEEKLY_RUN_BUDGET="${QFC_WEEKLY_RUN_BUDGET:-35}"
QFC_DAILY_RUN_CAP="${QFC_DAILY_RUN_CAP:-5}"
# Stay below the shortest calendar gap (20:00 -> 00:00) so one run cannot
# suppress the next launch while launchd coalesces an already-running job.
QFC_MAX_SECONDS="${QFC_MAX_SECONDS:-13800}"
QFC_MODEL="${QFC_MODEL:-}"
QFC_ENABLED="${QFC_ENABLED:-1}"
QFC_DRY_RUN="${QFC_DRY_RUN:-0}"

SLACK_WEBHOOK_URL=""
[[ -f "$HOME/.claude/.slack_webhook" ]] \
  && SLACK_WEBHOOK_URL="$(<"$HOME/.claude/.slack_webhook")"

notify() {
  local message="$1"
  [[ -z "$SLACK_WEBHOOK_URL" ]] && return 0
  curl --silent --request POST "$SLACK_WEBHOOK_URL" \
    --header 'Content-type: application/json' \
    --data "$(jq -cn --arg text "$message" '{text:$text}')" >/dev/null 2>&1 || true
}

ledger() {
  local status="$1" duration="${2:-0}" exit_code="${3:-0}" commits="${4:-0}"
  local dirty="${5:-0}" consumed="${6:-false}" detail="${7:-}" tokens="${8:-0}"
  jq -cn \
    --arg ts "$RUN_TS" --arg date "$RUN_DATE" --arg week "$RUN_WEEK" \
    --arg status "$status" --arg detail "$detail" \
    --argjson duration "$duration" --argjson exit_code "$exit_code" \
    --argjson commits "$commits" --argjson dirty "$dirty" --argjson consumed "$consumed" \
    --argjson tokens "$tokens" \
    '{timestamp:$ts,date:$date,iso_week:$week,status:$status,duration_seconds:$duration,
      exit_code:$exit_code,commits:$commits,dirty_count:$dirty,consumed:$consumed,tokens:$tokens,
      detail:$detail}' \
    >> "$LEDGER"
}

finish_without_run() {
  local status="$1" detail="$2" message="${3:-}"
  local dirty=0
  if [[ -d "$REPO/.git" || -f "$REPO/.git" ]]; then
    dirty="$(git -C "$REPO" status --porcelain 2>/dev/null | awk 'END { print NR + 0 }')"
  fi
  ledger "$status" 0 0 0 "$dirty" false "$detail"
  printf '[%s] %s: %s\n' "$JOB" "$status" "$detail" >> "$RUN_LOG"
  [[ -n "$message" ]] && notify "$message"
  exit 0
}

count_consumed() {
  local field="$1" value="$2"
  [[ -f "$LEDGER" ]] || { printf '0\n'; return; }
  # awk always emits exactly one integer. This deliberately avoids the broken
  # `grep -c ... || echo 0` form that can emit "0\n0" on no match.
  awk -v needle="\"$field\":\"$value\"" '
    index($0, needle) && index($0, "\"consumed\":true") { count++ }
    END { print count + 0 }
  ' "$LEDGER"
}

release_lock() { rm -rf "$LOCK"; }

acquire_lock() {
  if mkdir "$LOCK" 2>/dev/null; then
    printf '%s\n' "$$" > "$LOCK/pid"
    return 0
  fi

  local owner="" age=0 now
  [[ -f "$LOCK/pid" ]] && owner="$(<"$LOCK/pid")"
  now="$(date +%s)"
  age=$(( now - $(stat -f %m "$LOCK" 2>/dev/null || printf '0') ))
  if [[ "$owner" =~ ^[0-9]+$ ]] && kill -0 "$owner" 2>/dev/null \
     && [[ "$age" -lt "$QFC_MAX_SECONDS" ]]; then
    finish_without_run "skipped_lock" "Codex session $owner still running; lock age ${age}s"
  fi

  # The owner is dead or the watchdog horizon has elapsed: this is a corpse.
  rm -rf "$LOCK"
  if ! mkdir "$LOCK" 2>/dev/null; then
    finish_without_run "skipped_lock" "lost race while stealing stale lock"
  fi
  printf '%s\n' "$$" > "$LOCK/pid"
  printf '[%s] stole stale lock (owner=%s age=%ss)\n' "$JOB" "${owner:-unknown}" "$age" >> "$RUN_LOG"
}

[[ "$QFC_ENABLED" == "1" ]] \
  || finish_without_run "disabled" "QFC_ENABLED is not 1"
[[ -d "$REPO/.git" || -f "$REPO/.git" ]] \
  || finish_without_run "failed_preflight" "missing worktree: $REPO" \
       "🚨 QuantForge Codex: worktree missing; autonomous schedule cannot run."
[[ -f "$CHARTER" ]] \
  || finish_without_run "failed_preflight" "missing charter: $CHARTER" \
       "🚨 QuantForge Codex: CODEX_CHARTER.md is missing; autonomous schedule aborted."
[[ -f "$STATE" ]] \
  || finish_without_run "failed_preflight" "missing local handoff: $STATE" \
       "🚨 QuantForge Codex: CODEX_RUNNING_STATE.md is missing; autonomous schedule aborted."

POWER_SOURCE="$(/usr/bin/pmset -g batt | /usr/bin/head -1)"
[[ "$POWER_SOURCE" == *"'AC Power'"* ]] \
  || finish_without_run "skipped_power" "AC power required for unattended execution" \
       "⚠️ QuantForge Codex: scheduled run skipped because the Mac is not on AC power."

CODEX_AUTH_STATUS="$(codex login status 2>&1 || true)"
[[ "$CODEX_AUTH_STATUS" == *"Logged in using ChatGPT"* ]] \
  || finish_without_run "failed_preflight" "Codex is not authenticated through ChatGPT" \
       "🚨 QuantForge Codex: refusing to run without ChatGPT authentication; API-billed execution is forbidden."

acquire_lock
trap release_lock EXIT

RUNS_TODAY="$(count_consumed date "$RUN_DATE")"
RUNS_WEEK="$(count_consumed iso_week "$RUN_WEEK")"
[[ "$RUNS_WEEK" -lt "$QFC_WEEKLY_RUN_BUDGET" ]] \
  || finish_without_run "skipped_budget" "weekly budget spent ($RUNS_WEEK/$QFC_WEEKLY_RUN_BUDGET)"
[[ "$RUNS_TODAY" -lt "$QFC_DAILY_RUN_CAP" ]] \
  || finish_without_run "skipped_budget" "daily cap spent ($RUNS_TODAY/$QFC_DAILY_RUN_CAP)"

BRANCH="$(git -C "$REPO" symbolic-ref --quiet --short HEAD 2>/dev/null || true)"
if [[ -z "$BRANCH" || "$BRANCH" == "master" ]]; then
  finish_without_run "failed_preflight" "unsafe branch: ${BRANCH:-detached HEAD}" \
    "🚨 QuantForge Codex: refused to run on ${BRANCH:-detached HEAD}; use a codex/* branch and push by HEAD:master refspec."
fi

DIRTY_AT_START="$(git -C "$REPO" status --porcelain | awk 'END { print NR + 0 }')"
if [[ "$DIRTY_AT_START" -gt 0 ]]; then
  printf '[%s] WARNING: dirty start with %s preserved path(s); session must resume them\n' \
    "$JOB" "$DIRTY_AT_START" >> "$RUN_LOG"
  notify "⚠️ QuantForge Codex: resuming $DIRTY_AT_START preserved path(s) from an interrupted run."
fi

SESSION_N=$(( RUNS_WEEK + 1 ))
read -r -d '' PROMPT <<PROMPT_EOF || true
You are QuantForge's autonomous full peer, session $SESSION_N for ISO week $RUN_WEEK.
Nobody is watching and nobody will answer questions.

Joe's latest mission directive (2026-11-05): finding credible alpha is the goal.
After fixing red infrastructure/CI and recovering owned interrupted work, prioritize measured
out-of-sample, after-cost strategy evidence over isolated hypothetical hardening. Begin with the
current research/paper scorecard and identify the biggest demonstrated obstacle to discovering
or honestly evaluating an edge. Choose one bounded, economically motivated research or production
evaluation task that addresses it and deliver a concrete result. A negative result is useful;
an attractive in-sample statistic alone is not success. Record the hypothesis, comparison,
selection/trial accounting, untouched evaluation geometry, costs, and acceptance criteria BEFORE
new experiments. Existing frozen cohorts and timing roots must remain frozen; no redraws,
retries, threshold weakening, fabricated evidence, paid resources, or real-money actions.
Use the governing ADRs and independent research review before adopting a new experiment.
Report whether evidence actually improved the alpha case and the next concrete experiment.
After the required startup reads, read $MISSION_FILE for the current concrete priority.
Reread that mission file after each green publication before choosing the next task. Check
existing receipts before acting: never duplicate a completed study or revive a frozen cohort.

Before any other action, read these files completely in order:
1. .claude/CODEX_CHARTER.md
2. .claude/CODEX_RUNNING_STATE.md
3. CLAUDE.md
4. .claude/AUTONOMY_CHARTER.md (you are bound by its hard limits)
5. docs/ARCHITECTURE.md sections 0.5 and 0.6
6. The relevant ADRs and cold-memory documents for the review you choose

Then follow CODEX_CHARTER.md. This run began with $DIRTY_AT_START dirty path(s). If nonzero, resume
that owned interrupted work in place and make it green before fetching or rebasing; never stash or
reset it. Once clean, read .claude/RUNNING_STATE.md and the last 20 origin/master commits, then fetch
origin and rebase safely onto origin/master before new work. Never check out master in this worktree,
never use --ignore-other-worktrees, and never force-push. Work only in this isolated worktree and
never write in /Users/joefrasca/claude-work/quantforge. Do not inspect Claude processes or wait for
Claude locks.

Keep .claude/CODEX_RUNNING_STATE.md accurate as you go. There is no assigned lane or claim protocol:
choose the highest-value work anywhere in the project. Every methodology finding needs a written
finding. Use TDD, never edit or commit data/*.json, never weaken a validation threshold, and stage
explicit paths only. Never use API keys, paid APIs, billable runners, cloud resources, purchases,
or any external service that could create charges outside the user's ChatGPT subscription. Treat
archived handoffs as historical lookup, not startup reading. Conserve subscription tokens with
targeted rg/sed reads, bounded command output, diff stats before focused hunks, and no repeated full
diffs or already-read files. Do not trade away correctness, required evidence, or verification. Run
make check-all in the foreground before every push. For each green commit,
fetch origin, rebase origin/master, rerun make check-all if code arrived, then immediately run
git push origin HEAD:master. If rejected, fetch, rebase, re-verify, and retry without force. Verify
master CI with gh run list/gh run watch after every push and fix any red run immediately. Keep working
until the limit or watchdog stops you. Never leave verification running in the background, finished
work uncommitted/unpushed, or master red.
PROMPT_EOF

if [[ "$QFC_DRY_RUN" == "1" ]]; then
  ledger "dry_run" 0 0 0 "$DIRTY_AT_START" false \
    "guards passed; branch=$BRANCH; today=$RUNS_TODAY; week=$RUNS_WEEK"
  printf '[%s] dry run passed: branch=%s today=%s/%s week=%s/%s\n' \
    "$JOB" "$BRANCH" "$RUNS_TODAY" "$QFC_DAILY_RUN_CAP" "$RUNS_WEEK" "$QFC_WEEKLY_RUN_BUDGET"
  exit 0
fi

START_SECONDS="$(date +%s)"
START_HEAD="$(git -C "$REPO" rev-parse HEAD)"
printf '[%s] starting %s on %s\n' "$JOB" "$RUN_TS" "$BRANCH" | tee -a "$RUN_LOG"

CODEX_ARGS=(exec -C "$REPO" --approve-for-me --color never)
[[ -n "$QFC_MODEL" ]] && CODEX_ARGS+=(-m "$QFC_MODEL")
codex "${CODEX_ARGS[@]}" "$PROMPT" >> "$RUN_LOG" 2>&1 &
CODEX_PID=$!
/usr/bin/caffeinate -i -s -w "$CODEX_PID" &
CAFFEINATE_PID=$!

(
  while kill -0 "$CODEX_PID" 2>/dev/null; do
    if [[ $(( $(date +%s) - START_SECONDS )) -ge "$QFC_MAX_SECONDS" ]]; then
      printf '[%s] watchdog exceeded %ss; terminating PID %s\n' \
        "$JOB" "$QFC_MAX_SECONDS" "$CODEX_PID" >> "$RUN_LOG"
      kill -TERM "$CODEX_PID" 2>/dev/null || true
      sleep 20
      kill -KILL "$CODEX_PID" 2>/dev/null || true
      break
    fi
    sleep 30
  done
) &
WATCHDOG_PID=$!

wait "$CODEX_PID"
EXIT_CODE=$?
kill "$WATCHDOG_PID" 2>/dev/null || true
wait "$WATCHDOG_PID" 2>/dev/null || true
kill "$CAFFEINATE_PID" 2>/dev/null || true
wait "$CAFFEINATE_PID" 2>/dev/null || true

DURATION=$(( $(date +%s) - START_SECONDS ))
COMMITS="$(git -C "$REPO" rev-list --count "$START_HEAD..HEAD" 2>/dev/null || printf '0')"
DIRTY="$(git -C "$REPO" status --porcelain | awk 'END { print NR + 0 }')"
UNPUSHED="$(git -C "$REPO" rev-list --count origin/master..HEAD 2>/dev/null || printf '0')"
TOKENS="$(awk '
  /^tokens used$/ {
    if (getline > 0) {
      gsub(/,/, "")
      if ($0 ~ /^[0-9]+$/) total = $0
    }
  }
  END { print total + 0 }
' "$RUN_LOG")"

if tail -20 "$RUN_LOG" 2>/dev/null \
  | grep -qiE "(you.?ve )?hit (your )?(usage|session) limit|usage limit reached|quota exhausted|resets at"; then
  STATUS="limit_hit"
elif [[ "$EXIT_CODE" -eq 0 ]]; then
  STATUS="completed"
else
  STATUS="failed"
fi

DETAIL="branch=$BRANCH; unpushed=$UNPUSHED; log=$RUN_LOG"
ledger "$STATUS" "$DURATION" "$EXIT_CODE" "$COMMITS" "$DIRTY" true "$DETAIL" "$TOKENS"

RISK=""
[[ "$DIRTY" -gt 0 ]] && RISK="$RISK DIRTY=$DIRTY"
[[ "$UNPUSHED" -gt 0 ]] && RISK="$RISK UNPUSHED=$UNPUSHED"
if [[ -n "$RISK" ]]; then
  printf '[%s] ALARM:%s\n' "$JOB" "$RISK" | tee -a "$RUN_LOG"
  notify "🚨 QuantForge Codex ended with:$RISK · branch $BRANCH · $RUN_LOG"
elif [[ "$STATUS" == "limit_hit" ]]; then
  notify "⚠️ QuantForge Codex stopped at the ChatGPT usage limit after $((DURATION / 60))m, $COMMITS commit(s). Work is clean and pushed; see the log for the reset time · $RUN_LOG"
elif [[ "$STATUS" != "completed" ]]; then
  notify "🚨 QuantForge Codex: $STATUS (exit $EXIT_CODE) after $((DURATION / 60))m, $COMMITS commit(s). Work is clean and pushed · $RUN_LOG"
else
  notify "✅ QuantForge Codex: $STATUS after $((DURATION / 60))m, $COMMITS commit(s), clean and pushed · $RUN_LOG"
fi

printf '[%s] done: status=%s duration=%ss commits=%s dirty=%s unpushed=%s tokens=%s\n' \
  "$JOB" "$STATUS" "$DURATION" "$COMMITS" "$DIRTY" "$UNPUSHED" "$TOKENS" | tee -a "$RUN_LOG"
