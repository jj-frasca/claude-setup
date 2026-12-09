#!/usr/bin/env bash
# ONE-TIME, requires your password. Run: bash ~/claude-work/.claude/cron/fix-sleep.sh
#
# The last remaining single point of failure for the whole automation stack. On 2026-11-21 the
# Mac dropped into Deep Idle for ~15 days and every local job died with it (qf-autonomous, Codex,
# self-heal, memory, skills, the daily brief). A `caffeinate -i -s` LaunchAgent had been running
# continuously for 76 days and did NOT prevent it, because `standby` happens AFTER sleep and
# caffeinate cannot assert against it. Only pmset can, and pmset writes need root -- which is why
# an agent cannot do this for you.
#
# Belt and braces, both on AC only (battery behaviour is deliberately left alone):
#   standby 0      -- no standby/hibernate transition
#   disablesleep 1 -- no system sleep at all
set -euo pipefail

echo "Before:"
pmset -g custom | sed -n '/AC Power/,$p' | grep -E "^ (sleep|standby|disablesleep|hibernatemode) " || true

sudo pmset -c standby 0 disablesleep 1

echo
echo "After:"
pmset -g custom | sed -n '/AC Power/,$p' | grep -E "^ (sleep|standby|disablesleep|hibernatemode) " || true
echo
echo "Done. Verify 'standby 0'. The cloud deadman switch"
echo "(.github/workflows/local-agent-deadman.yml in quantforge) stays as the backstop either way."
