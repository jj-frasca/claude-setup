#!/usr/bin/env bash
# Runs every 2h via launchd. Mirrors the current Keychain credential blob into
# ~/.claude/.claude_token for diagnostics and logs token expiry.
#
# This script intentionally does NOT perform an OAuth refresh. Refresh tokens
# rotate (single-use); when this job rotated them independently it desynced the
# Claude CLI's own rotating refresh token and produced HTTP 400 invalid_grant
# (observed 2026-06-27/29). The CLI is now the sole refresher — cron jobs
# authenticate straight from Keychain (see cron-env.sh) and the CLI's token
# manager refreshes with correct rotation. This job is just a mirror + monitor.
# See memory/auth_token_gap.md.

set -uo pipefail
KEYCHAIN_SERVICE="Claude Code-credentials"
TOKEN_FILE="$HOME/.claude/.claude_token"
REPORTS_DIR="$HOME/.claude/_reports"
SLACK_WEBHOOK_FILE="$HOME/.claude/.slack_webhook"
JOB="token-refresh"
mkdir -p "$REPORTS_DIR"

log_cron() {
  printf '{"ts":"%s","job":"%s","status":"%s","detail":"%s"}\n' \
    "$(date -u +"%Y-%m-%dT%H:%M:%SZ")" "$JOB" "$1" "$2" >> "$REPORTS_DIR/cron.log"
}
notify_slack() {
  [[ -f "$SLACK_WEBHOOK_FILE" ]] || return 0
  local u; u=$(cat "$SLACK_WEBHOOK_FILE")
  [[ -n "$u" ]] || return 0
  curl -s -X POST "$u" -H 'Content-type: application/json' \
    -d "{\"text\": $(printf '%s' "$1" | jq -Rs .)}" >/dev/null 2>&1 || true
}

FRESH=$(security find-generic-password -s "$KEYCHAIN_SERVICE" -a "$(whoami)" -w 2>/dev/null)
if [[ -z "$FRESH" ]]; then
  log_cron "error" "keychain extraction failed"
  notify_slack "🔑 token-refresh: Keychain extraction failed — is Claude Code still signed in?"
  exit 0
fi
printf '%s' "$FRESH" > "$TOKEN_FILE"
chmod 600 "$TOKEN_FILE"

EXPIRY_STATE="$REPORTS_DIR/.token-refresh-last-expiry"
PREV_EXPIRES=$(cat "$EXPIRY_STATE" 2>/dev/null || true)

read -r EXPIRES IS_EXPIRED HAS_REFRESH < <(python3 -c "
import json, sys, time, datetime
try:
    d = json.loads(sys.argv[1]).get('claudeAiOauth', {})
    ts = d.get('expiresAt', 0) / 1000
    has_refresh = bool(d.get('refreshToken'))
    print(datetime.datetime.fromtimestamp(ts).strftime('%Y-%m-%dT%H:%M'), ts < time.time(), has_refresh)
except Exception:
    print('unknown', True, False)
" "$FRESH" 2>/dev/null || echo "unknown True False")

# 2026-09-21 incident: the Keychain credential decayed to an EMPTY refreshToken and
# expiresAt=0 (epoch) sometime around 2026-09-15/16. This script logged "ok" through the
# whole 6-day gap because it only ever checked "expired", never "dead" — an expired token
# with a live refresh token is normal between CLI runs, but an empty refresh token cannot
# self-heal no matter how many times `claude -p` runs. Nothing short of an interactive
# `claude` login recovers it, so this state must alert loudly, not log "ok".
if [[ "$HAS_REFRESH" != "True" ]]; then
  log_cron "error" "DEAD credential — refreshToken empty, cannot self-refresh (expires=$EXPIRES). Run: claude (interactive) to re-auth."
  notify_slack "🔴 token-refresh: OAuth credential is DEAD (empty refresh token). Cron cannot recover this — run \`claude\` interactively to re-auth. Every claude -p cron job will fail until this is fixed."
elif [[ "$IS_EXPIRED" == "True" ]]; then
  # With the CLI-as-sole-refresher architecture, an expired Keychain token is
  # expected between CLI runs — the CLI refreshes it automatically on next use.
  # Log as "ok" to avoid misleading health signals; expiry is informational only.
  # Expired is normal once, but the same expiry on consecutive runs means no CLI run has
  # renewed it (2026-10-04: expires=04:55 unchanged across 05:11/07:11/09:11 runs).
  if [[ "$PREV_EXPIRES" == "$EXPIRES" ]]; then
    log_cron "error" "token_stale expires=$EXPIRES unchanged since previous run and already expired — CLI has not refreshed it; check that claude -p jobs authenticate from the same Keychain entry"
    notify_slack "🟠 token-refresh: OAuth expiry $EXPIRES has not moved since the last run and is in the past — token is not being renewed."
  else
    log_cron "ok" "token_expired expires=$EXPIRES (CLI refreshes on next use, no action needed)"
  fi
else
  log_cron "ok" "expires=$EXPIRES"
fi
printf '%s' "$EXPIRES" > "$EXPIRY_STATE"
