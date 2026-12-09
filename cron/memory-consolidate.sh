#!/usr/bin/env bash
# Memory Consolidation: runs daily at 10 PM via launchd.
# Deduplicates and reindexes Claude auto-memory files across all projects.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=cron-env.sh
source "$SCRIPT_DIR/cron-env.sh"

JOB="memory-consolidate"
# Once-per-day success marker + multi-slot retry (added 2026-12-08).
#
# All three maintenance jobs fired at 03:00-03:30 local, INSIDE the window of the autonomous
# session that starts at 02:30 and can run 4h50m. That session legitimately consumes the whole
# rate-limit budget (Joe's standing instruction), so these jobs were reliably starved and logged
# hard "error" rows -- noise that also masked real failures. They now record success for the day
# and their plists carry later slots, so a rate-limited early attempt is retried instead of lost.
# Same pattern daily-brief.sh already proved.
DONE_MARKER="$REPORTS_DIR/${JOB}-done-$(date +%Y%m%d).marker"
if [[ -f "$DONE_MARKER" ]]; then
  log_cron "$JOB" "skipped" "already completed today"
  exit 0
fi
MEMORY_BACKUP_DIR="$REPORTS_DIR/memory-backup-$TODAY"

START_SECONDS=$SECONDS
echo "[$JOB] Starting — $TODAY"

MEMORY_FILES=$(find "$HOME/.claude/projects" -path "*/memory/*.md" 2>/dev/null | sort)
FILE_COUNT=$(printf '%s' "$MEMORY_FILES" | grep -c '.' 2>/dev/null || true)

if [[ "$FILE_COUNT" -eq 0 ]]; then
  echo "[$JOB] No memory files found. Skipping."
  notify_slack "🧠 Memory [$TODAY]: No memory files found. Skipped."
  log_cron "$JOB" "skipped" "no memory files"
  exit 0
fi

echo "[$JOB] Found $FILE_COUNT memory file(s). Backing up..."
mkdir -p "$MEMORY_BACKUP_DIR"
BACKED_UP=0
find "$HOME/.claude/projects" -path "*/memory/*.md" | while IFS= read -r f; do
  dest="$MEMORY_BACKUP_DIR/${f#/}"
  mkdir -p "$(dirname "$dest")"
  cp "$f" "$dest" && BACKED_UP=$((BACKED_UP + 1))
done
BACKUP_COUNT=$(find "$MEMORY_BACKUP_DIR" -name "*.md" 2>/dev/null | wc -l | tr -d ' ')
echo "[$JOB] Backup created: $MEMORY_BACKUP_DIR ($BACKUP_COUNT file(s) copied)"

MEMORY_PATH_LIST=$(echo "$MEMORY_FILES" | paste -sd ',' -)

PROMPT="You are maintaining Claude Code auto-memory files to keep them deduplicated and consistent.

Today is $TODAY. The memory files are at these paths: $MEMORY_PATH_LIST

Your task:
1. Read each memory file using the Read tool
2. Within each project's memory directory, identify:
   - DUPLICATE entries: same fact stated in multiple files with the same meaning
   - CONTRADICTORY entries: conflicting facts (e.g., two files say different things about the same topic)
   - STALE entries: facts that are clearly no longer true (look for explicit time references > 90 days ago)
3. For duplicates: merge into the most complete version, remove the redundant one
4. For contradictions: keep the more recent/specific one, remove the outdated one
5. After modifying any memory files, rewrite the corresponding MEMORY.md index file to list current files accurately
6. Be CONSERVATIVE: when uncertain, leave the file as-is. Only merge if the meaning is clearly identical.

RULES:
- Never delete a file if it contains unique information not present elsewhere
- Never modify MEMORY.md files in ~/.claude/projects/ unless you are also modifying the memory files they index
- Never add new facts — only consolidate existing ones
- If a project has no duplicates or issues, leave it untouched

After completing all changes, reply with a JSON summary:
{
  \"projects_scanned\": N,
  \"files_scanned\": N,
  \"merges\": N,
  \"contradictions_resolved\": N,
  \"unchanged\": N
}

Return ONLY the JSON summary at the end, nothing else."

RESPONSE=$(run_claude "$REPORTS_DIR/cron-memory-err.log" \
  "$PROMPT" \
  --model opus \
  --allowedTools "Read,Write,Edit,Bash" \
  --output-format json \
  --no-session-persistence \
  --max-turns 25 \
  --max-budget-usd 1.00 \
  --debug-file "$REPORTS_DIR/cron-memory-debug.log") || {
    local_err=$(cat "$REPORTS_DIR/cron-memory-err.log" 2>/dev/null | head -5 | tr '\n' '|')
    echo "[$JOB] ERROR: claude -p failed. Backup preserved at $MEMORY_BACKUP_DIR"
    notify_slack "❌ Memory [$TODAY] FAILED: claude -p error. $local_err Backup at $MEMORY_BACKUP_DIR."
    log_cron "$JOB" "error" "claude -p failed: ${local_err:0:120}"
    exit 1
  }

RAW_COST=$(echo "$RESPONSE" | jq -r '.total_cost_usd // 0' 2>/dev/null || echo 0)
COST=$(printf "%.3f" "$RAW_COST" 2>/dev/null || echo "$RAW_COST")
RAW_RESULT=$(echo "$RESPONSE" | jq -r '.result // ""' 2>/dev/null)
RESULT=$(extract_json "$RAW_RESULT") || {
  echo "$RAW_RESULT" > "$REPORTS_DIR/$TODAY-memory-raw.txt"
  RESULT="{}"
}

MERGES=$(echo "$RESULT" | jq -r '.merges // "?"' 2>/dev/null || echo "?")
FILES=$(echo "$RESULT" | jq -r '.files_scanned // "?"' 2>/dev/null || echo "?")

ELAPSED=$(( SECONDS - START_SECONDS ))
echo "[$JOB] Done. $FILES file(s) scanned, $MERGES merge(s). Cost: \$$COST (${ELAPSED}s)"

# Prune backups older than 7 days
find "$REPORTS_DIR" -maxdepth 1 -name "memory-backup-*" -type d -mtime +7 -exec rm -rf {} + 2>/dev/null || true

# Cap unbounded logs (2026-12-06): cloudflared.log had reached 552 MB -- it is append-only for the
# lifetime of a tunnel process that has run since August, so nothing ever truncated it. Truncate
# in place (`: >`) rather than deleting: the tunnel holds an open write fd, so an unlinked file
# would keep growing invisibly while the freed space never returns. Keep the tail for debugging.
for big in "$REPORTS_DIR"/cloudflared.log "$REPORTS_DIR"/cron-quantforge-monitor.log; do
  [[ -f "$big" ]] || continue
  size=$(stat -f %z "$big" 2>/dev/null || echo 0)
  if [[ "$size" -gt 52428800 ]]; then  # 50 MB
    tail -c 5242880 "$big" > "$big.tail" 2>/dev/null && cat "$big.tail" > "$big" && rm -f "$big.tail"
    echo "[$JOB] truncated $(basename "$big") (was $(( size / 1048576 )) MB, kept last 5 MB)"
  fi
done

# Prune per-run agent logs older than 30 days (qf-codex/qf-autonomous runs, a few MB each).
find "$REPORTS_DIR" -maxdepth 1 -name "qf-codex-*.log" -mtime +30 -delete 2>/dev/null || true
find "$REPORTS_DIR" -maxdepth 1 -name "qf-autonomous-*.log" -mtime +30 -delete 2>/dev/null || true

SLACK_MSG="🧠 Memory [$TODAY]: $FILES file(s) scanned, $MERGES merge(s). Cost: \$$COST · ${ELAPSED}s"
notify_slack "$SLACK_MSG"
date +%s > "$DONE_MARKER"
log_cron "$JOB" "ok" "files=$FILES merges=$MERGES cost=$COST"
