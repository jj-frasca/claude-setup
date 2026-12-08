#!/usr/bin/env bash
# QuantForge autonomous session driver.
#
# Joe delegated QuantForge to unattended AI operation (2026-08-17): he can't reliably
# start sessions himself, so launchd fires this every 5h — aligned to the subscription's
# 5-hour session window — and each run works until the limit cuts it off.
#
# The session's actual instructions live in the repo, NOT here:
#   ~/claude-work/quantforge/.claude/AUTONOMY_CHARTER.md
# Edit that to change behavior. This script only handles scheduling, budget and logging.
#
# Tunables: ~/.claude/.qf-autonomous.env
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=cron-env.sh
# shellcheck disable=SC1091
source "$SCRIPT_DIR/cron-env.sh"

JOB="qf-autonomous"
REPO="$HOME/claude-work/quantforge"
CHARTER="$REPO/.claude/AUTONOMY_CHARTER.md"
LEDGER="$REPORTS_DIR/qf-autonomous-ledger.jsonl"
LOCK="/tmp/qf-autonomous.lock"
RUN_TS="$(date -u +"%Y-%m-%dT%H:%M:%SZ")"
RUN_LOG="$REPORTS_DIR/qf-autonomous-$(date +%Y%m%d-%H%M).log"

# ── tunables ─────────────────────────────────────────────────────────────────
# Precedence: shell env > ~/.claude/.qf-autonomous.env > defaults below.
# Joe's instruction is to USE THE WHOLE BUDGET — these caps exist only to stop the
# week's quota being burned Mon/Tue leaving Wed-Sun dead, not to hold usage back.
# The in-session retro pass (charter §6) is expected to RAISE these if quota goes unused.
# shellcheck disable=SC1091
[[ -f "$HOME/.claude/.qf-autonomous.env" ]] && source "$HOME/.claude/.qf-autonomous.env"

QF_WEEKLY_RUN_BUDGET="${QF_WEEKLY_RUN_BUDGET:-21}"   # sessions per ISO week (35 slots exist)
QF_DAILY_RUN_CAP="${QF_DAILY_RUN_CAP:-3}"            # sessions per calendar day (5 slots exist)
QF_MAX_SECONDS="${QF_MAX_SECONDS:-13800}"            # 3h50m, below the shortest calendar gap
# 2026-12-06: Joe's directive reversed to "opus and fable only, no sonnet". Opus verified
# working on this account; Fable 5.2 still errors "requires usage credits" (exit 1), so it
# cannot be primary or fallback yet -- pointing either at it would just fail. Both slots are
# opus until those credits exist; revisit then (fable likely fits prose best, daily-brief.sh).
# Supersedes the 2026-09-22 sonnet-for-automation note.
QF_MODEL="${QF_MODEL:-opus}"                         # agentic coding work
QF_FALLBACK_MODEL="${QF_FALLBACK_MODEL:-opus}"       # fable unusable (credits); revisit when it is
QF_ENABLED="${QF_ENABLED:-1}"
QF_DRY_RUN="${QF_DRY_RUN:-0}"                        # 1 = run guards, print prompt, skip claude

ledger() {  # ledger <status> <detail> [duration_s] [exit_code]
  jq -cn --arg ts "$RUN_TS" --arg date "$(date +%F)" --arg week "$(date +%G-W%V)" \
    --arg status "$1" --arg detail "$2" --argjson duration "${3:-0}" \
    --argjson code "${4:-0}" --argjson consumed "${5:-false}" \
    '{ts:$ts,date:$date,week:$week,status:$status,detail:$detail,duration_s:$duration,exit:$code,consumed:$consumed}' >> "$LEDGER"
}

finish() {  # finish <status> <detail> <slack-msg> [duration] [exit]
  ledger "$1" "$2" "${4:-0}" "${5:-0}"
  log_cron "$JOB" "$1" "$2"
  [[ -n "${3:-}" ]] && notify_slack "$3"
  exit 0
}

# ── guards ───────────────────────────────────────────────────────────────────
[[ "$QF_ENABLED" != "1" ]] && finish "disabled" "QF_ENABLED=0" ""

if [[ ! -f "$CHARTER" ]]; then
  finish "failed" "charter missing at $CHARTER" \
    "🤖 QuantForge autonomous: ABORTED — AUTONOMY_CHARTER.md is missing. No instructions to run."
fi

# Stale locks are stolen: a session killed by the 5h limit never runs its trap.
if [[ -f "$LOCK" ]]; then
  LOCK_AGE=$(( $(date +%s) - $(stat -f %m "$LOCK" 2>/dev/null || echo 0) ))
  if [[ $LOCK_AGE -lt $QF_MAX_SECONDS ]]; then
    finish "skipped" "session already running (lock ${LOCK_AGE}s old)" ""
  fi
  rm -f "$LOCK"
fi

# ── budget guard ─────────────────────────────────────────────────────────────
# Counts only sessions that actually consumed quota.
#
# BUG FIXED 2026-08-18 (this killed the whole system): the old form was
#   RUNS_TODAY=$(grep -c "..." "$LEDGER" || echo 0)
# On a no-match, grep PRINTS "0" *and* exits 1, so `|| echo 0` appended a second
# line — RUNS_TODAY became "0\n0". `[[ "0\n0" -ge N ]]` is a math error, and
# `SESSION_N=$(( "0\n0" + 1 ))` left SESSION_N unset, which under `set -u` aborted
# the script (exit 127) *after* the lock was taken but *before* claude was ever
# launched. No ledger row, no Slack — a silent dead slot. And because it fired on
# any date with no prior "ran" row, EVERY slot on EVERY new day would have died
# this way from 2026-08-19 onward. Count with a pipeline that cannot fail instead.
count_ledger() {  # count_ledger <json-fragment>
  [[ -f "$LEDGER" ]] || { echo 0; return; }
  local n
  n=$(grep -F "$1" "$LEDGER" 2>/dev/null | grep -cE '"status":"ran"|"consumed":true' 2>/dev/null | tr -cd '0-9')
  echo "${n:-0}"
}
RUNS_TODAY=$(count_ledger "\"date\":\"$(date +%F)\"")
RUNS_WEEK=$(count_ledger "\"week\":\"$(date +%G-W%V)\"")

if [[ "$RUNS_WEEK" -ge "$QF_WEEKLY_RUN_BUDGET" ]]; then
  finish "skipped_budget" "weekly budget spent ($RUNS_WEEK/$QF_WEEKLY_RUN_BUDGET)" ""
fi
if [[ "$RUNS_TODAY" -ge "$QF_DAILY_RUN_CAP" ]]; then
  finish "skipped_budget" "daily cap reached ($RUNS_TODAY/$QF_DAILY_RUN_CAP)" ""
fi

# ── peer-session guard ───────────────────────────────────────────────────────
# Session #2 (2026-08-18) caught a peer `claude -r` session writing the SAME working
# tree concurrently: it staged with `git add -A` and swept up the autonomous session's
# half-finished edits into its own commits. That can ship a broken change to master.
#
# Default policy is WARN, not SKIP, on purpose: an interactive session left open for a
# day would otherwise kill every slot and the week's budget with it. Skipping a slot is
# a guaranteed loss; a peer is only a *possible* collision, and the session can be told
# how to work safely alongside one. Set QF_PEER_POLICY=skip to trade budget for safety.
QF_PEER_POLICY="${QF_PEER_POLICY:-warn}"
PEER_NOTE=""
PEER_PIDS=""
# Our own `claude -p` child does not exist yet at this point, so every match is a peer.
# A peer counts if its cwd is the repo, is INSIDE the repo, or is an ANCESTOR of it —
# the live peer found on 2026-08-18 sat at ~/claude-work, one level up, and still
# committed to the repo. Matching only the exact repo path missed it entirely.
for pid in $(pgrep -x claude 2>/dev/null); do
  pcwd=$(lsof -a -p "$pid" -d cwd -Fn 2>/dev/null | grep '^n' | head -1 | cut -c2-)
  [[ -z "$pcwd" ]] && continue
  if [[ "$pcwd" == "$REPO" || "$pcwd" == "$REPO"/* || "$REPO" == "$pcwd"/* ]]; then
    PEER_PIDS="$PEER_PIDS $pid"
  fi
done

if [[ -n "$PEER_PIDS" ]]; then
  if [[ "$QF_PEER_POLICY" == "skip" ]]; then
    finish "skipped_peer" "peer claude session(s) hold the repo:$PEER_PIDS" \
      "⏸️ QuantForge autonomous: slot skipped — peer claude session(s)$PEER_PIDS have the repo open (QF_PEER_POLICY=skip)."
  fi
  notify_slack "⚠️ QuantForge autonomous: starting alongside peer claude session(s)$PEER_PIDS on the same tree. Both are writing $REPO."
  read -r -d '' PEER_NOTE <<PEER_EOF || true

⚠️ ANOTHER CLAUDE SESSION IS WRITING THIS SAME WORKING TREE RIGHT NOW (PID(s):$PEER_PIDS).
It is a peer, not your subagent, and it is not coordinating with you. Therefore:
  - COMMIT WITH AN EXPLICIT PATHSPEC: \`git commit -F <msg> -- path/a path/b\`. A bare
    \`git commit\` (even after \`git add <your files>\`) commits the ENTIRE staged index — including
    files the PEER has staged. On 2026-08-19 a bare commit swept a peer's staged ADR doc into an
    unrelated commit exactly this way. The \`-- <paths>\` form commits only those paths, period.
  - Stage ONLY explicit paths you wrote. NEVER \`git add -A\`, \`git add .\`, or \`git commit -a\`.
  - Before each commit, re-check \`git status\` and confirm every staged path is yours.
  - If you find work in the tree you did not write, leave it alone. Do not commit it,
    revert it, or stash it.
  - Prefer small, frequent commits so less of your work sits uncommitted and collidable.
PEER_EOF
fi

# ── run ──────────────────────────────────────────────────────────────────────
touch "$LOCK"
trap 'rm -f "$LOCK"' EXIT

cd "$REPO" || finish "failed" "repo not found: $REPO" "🤖 QuantForge autonomous: repo missing."

DIRTY_AT_START=$(git -C "$REPO" status --porcelain | awk 'END { print NR + 0 }')
# Preserve interrupted work in place; the agent must recover it without stashing,
# broad staging, rescue commits, branch changes or forced checkout.

SESSION_N=$(( $(count_ledger '') + 1 ))

read -r -d '' PROMPT <<PROMPT_EOF
You are an autonomous QuantForge session. Nobody is watching and nobody will answer you.
Joe delegated this project to unattended AI operation — he is not driving it.

Session #$SESSION_N. Started $RUN_TS by launchd. Budget so far: $RUNS_TODAY run(s) today,
$RUNS_WEEK this week (weekly budget $QF_WEEKLY_RUN_BUDGET).

FIRST, read these two files completely, in this order, before any other action:
  1. .claude/RUNNING_STATE.md   — what happened before you; assume you remember nothing
  2. .claude/AUTONOMY_CHARTER.md — your standing authority, hard limits, and operating loop

Read /Users/joefrasca/claude-work/QUANTFORGE_MISSION.md next. It is the current
research priority for both agents. This run inherited $DIRTY_AT_START dirty path(s):
recover owned work in place, leaving peer work alone. Never stash, broadly stage,
create rescue commits or force-checkout to obtain a clean tree.

Then follow the charter. It tells you what to work on, what you may decide on your own,
what you must never do, how to keep RUNNING_STATE.md current, and the retro pass to run
before you stop.

Three things the charter says that matter most, repeated here so you cannot miss them:
  - You WILL be cut off mid-work without warning when the session limit hits. Keep every
    commit green and keep RUNNING_STATE.md accurate as you go, never "at the end".
  - Do NOT stop when a task is done. Pick up the next item and keep working until you are
    cut off. Ending early wastes the budget Joe is paying for.
  - NEVER end your turn with finished work sitting uncommitted. Session #3 lost a whole
    slot's output this way: it launched \`make check\` in the background, said it would
    commit once that returned, and the session ended first. Two complete ADRs sat
    unpushed. If a verification job is still running, WAIT for it in the foreground and
    then commit — do not end your turn while it is pending.
$PEER_NOTE

Work now. Do not ask questions — there is nobody to answer them.
PROMPT_EOF

if [[ "$QF_DRY_RUN" == "1" ]]; then
  echo "[$JOB] DRY RUN — guards passed. today=$RUNS_TODAY/$QF_DAILY_RUN_CAP week=$RUNS_WEEK/$QF_WEEKLY_RUN_BUDGET model=$QF_MODEL"
  echo "--- prompt ---"; echo "$PROMPT"; echo "--- end prompt ---"
  exit 0
fi

echo "[$JOB] session #$SESSION_N starting $RUN_TS (today $RUNS_TODAY/$QF_DAILY_RUN_CAP, week $RUNS_WEEK/$QF_WEEKLY_RUN_BUDGET)" | tee -a "$RUN_LOG"
START=$(date +%s)

SESSION_RESULT="${RUN_LOG%.log}.result.json"
python3 "$SCRIPT_DIR/autonomy_session.py" --provider claude --repo "$REPO" \
  --seconds "$QF_MAX_SECONDS" --model "$QF_MODEL" --fallback "$QF_FALLBACK_MODEL" \
  --prompt "$PROMPT" --result "$SESSION_RESULT" \
  --state "$REPORTS_DIR/qf-autonomous-session.json" >> "$RUN_LOG" 2>&1 &
CLAUDE_PID=$!
/usr/bin/caffeinate -i -s -w "$CLAUDE_PID" &
CAFFEINATE_PID=$!
wait "$CLAUDE_PID"; EXIT_CODE=$?
kill "$CAFFEINATE_PID" 2>/dev/null || true
wait "$CAFFEINATE_PID" 2>/dev/null || true
DURATION=$(( $(date +%s) - START ))
MINS=$(( DURATION / 60 ))

OUTCOME="$(jq -r '.status // "failed"' "$SESSION_RESULT" 2>/dev/null || printf 'failed')"
STOP_REASON="$(jq -r '.detail // "missing supervisor receipt"' "$SESSION_RESULT" 2>/dev/null || printf 'missing supervisor receipt')"
ICON="⚠️"
WORD="$OUTCOME after ${MINS}m: $STOP_REASON"

COMMITS=$(git -C "$REPO" log --oneline --since="@$START" 2>/dev/null | wc -l | tr -d ' ')
DIRTY=$(git -C "$REPO" status --porcelain 2>/dev/null | wc -l | tr -d ' ')

# Uncommitted work is the failure mode that actually cost a slot (session #3), and it is
# invisible in a commit count — surface it as its own alarm rather than a field in the tail.
UNPUSHED=$(git -C "$REPO" log --oneline origin/master..HEAD 2>/dev/null | wc -l | tr -d ' ')
RISK=""
[[ "$DIRTY" -gt 0 ]] && RISK="$RISK · ⚠️ ${DIRTY} file(s) left UNCOMMITTED"
[[ "$UNPUSHED" -gt 0 ]] && RISK="$RISK · ⚠️ ${UNPUSHED} commit(s) UNPUSHED"

CONSUMED="$(jq -r '.work_started // false' "$SESSION_RESULT" 2>/dev/null || printf 'false')"
ledger "$OUTCOME" "$STOP_REASON; ${COMMITS} commit(s); dirty=${DIRTY}; unpushed=${UNPUSHED}" "$DURATION" "$EXIT_CODE" "$CONSUMED"
log_cron "$JOB" "$OUTCOME" "session #$SESSION_N ${MINS}m ${COMMITS} commits dirty=${DIRTY} unpushed=${UNPUSHED}"
notify_slack "$ICON QuantForge autonomous #$SESSION_N: $WORD · ${COMMITS} commit(s) · budget $((RUNS_WEEK+1))/$QF_WEEKLY_RUN_BUDGET this week${RISK} · log: $RUN_LOG"

echo "[$JOB] done: $OUTCOME, ${MINS}m, ${COMMITS} commits" | tee -a "$RUN_LOG"
