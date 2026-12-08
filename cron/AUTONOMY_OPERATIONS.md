# QuantForge scheduled execution

Both existing calendar jobs use `autonomy_session.py`. It resumes the exact CLI
session after a successful early exit, preserves the original deadline, and
stops on authentication failure, quota, CLI error, a specific declared blocker,
or two unproductive continuations. Failed CLI calls are not automatically retried.
Ledgers and per-run `.result.json` receipts record the stop reason. HEAD movement
can include upstream arrivals; commit counters are not authored research output.

Quota receipts also retain the exact session ID and a reported reset time in
`~/.claude/_reports/qf-{codex,autonomous}-session.json`. An early calendar start
waits without a CLI request or consuming a run slot. After a reported reset plus
90 seconds of grace, the health monitor attempts one recovery within its normal
15-minute polling interval. The next window resumes that session with the current
mission prompt. Unknown reset times retain the normal calendar schedule; ambiguous
past clock times are not treated as a known next-day reset. Usage for interrupted
turns is `null` (unknown), never a measured zero. Historical zero-token ledger rows
from quota-cutoff runs are unmeasured; their original records were not rewritten.

`com.jjfrasca.quantforge-scheduler-health` runs `autonomy_health.py --watch` under
`caffeinate -s`. Every 15 minutes it checks both jobs. After 15 minutes of grace,
it attempts each missed calendar slot once, without killing a running job or
retrying a run that already produced a receipt in that slot. The sleep assertion
applies on AC; it does not make a shut-down or closed-lid Mac into a server.

Health: `~/.claude/_reports/quantforge-scheduler-health.json`.
Monitor log: `~/.claude/_reports/quantforge-scheduler-health.log`.
Source plist: `cron/com.jjfrasca.quantforge-scheduler-health.plist` in this repo;
installed copy: `~/Library/LaunchAgents/`.

Inspect live jobs with `launchctl list com.jjfrasca.quantforge-codex`,
`launchctl list com.jjfrasca.quantforge-autonomous`, and
`launchctl list com.jjfrasca.quantforge-scheduler-health`.
Both CLI subscriptions must remain signed in. No API key or billable fallback.

Verification: `/usr/bin/python3 -m unittest discover -s cron -p 'test_autonomy*.py'`
and `python3 -m unittest discover -s cron -p 'test_quantforge_codex_status.py'`.
Run ShellCheck on both drivers; run Ruff on the five Python files with
`--target-version py39` because the monitor uses Apple's system Python 3.9.

December 6 audit: a wake from Deep Idle coincided with both timers returning after
the November 20 gap. Historical records cannot establish the entire gap's cause.
Confirmed defects were accepting early exits, missing schedule health checks,
and reporting failed Claude authentication as a run. Fresh authentication probes
for both CLIs succeeded after the login state changed during the investigation.
