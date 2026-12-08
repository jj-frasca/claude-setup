"""Check both local timers and recover each missed calendar slot at most once."""

import argparse
import datetime as dt
import json
import os
import plistlib
import re
import subprocess
import time
from pathlib import Path


def latest_slot(schedule, now):
    candidates = []
    for days in (0, 1):
        day = now - dt.timedelta(days=days)
        for entry in schedule:
            slot = day.replace(
                hour=entry["Hour"],
                minute=entry.get("Minute", 0),
                second=0,
                microsecond=0,
            )
            if slot <= now:
                candidates.append(slot)
    return max(candidates)


def inspect_job(
    plist_path, ledger_path, attempts, now, runner=subprocess.run, state_path=None
):
    config = plistlib.loads(plist_path.read_bytes())
    label = config["Label"]
    target = f"gui/{os.getuid()}/{label}"
    job = runner(
        ["launchctl", "list", label], text=True, capture_output=True, check=False
    )
    if re.search(r'"PID"\s*=\s*\d+', job.stdout):
        return {"label": label, "status": "running"}
    schedule = config["StartCalendarInterval"]
    if isinstance(schedule, dict):
        schedule = [schedule]
    slot = latest_slot(schedule, now)
    state_path = state_path or ledger_path.with_name(
        ledger_path.name.replace("-ledger.jsonl", "-session.json")
    )
    state = json.loads(state_path.read_text()) if state_path.exists() else {}
    reset = (
        state.get("resume_after")
        if state.get("status") in ("limit_hit", "cooling_down")
        else None
    )
    if reset and now.timestamp() < reset:
        return {"label": label, "status": "cooling_down", "resume_after": reset}
    row = None
    if ledger_path.exists():
        for line in reversed(ledger_path.read_text().splitlines()):
            try:
                row = json.loads(line)
                break
            except ValueError:
                continue
    last = (
        dt.datetime.fromisoformat(
            row.get("timestamp", row.get("ts", "")).replace("Z", "+00:00")
        )
        if row
        else None
    )
    status = row.get("status", "unknown") if row else "no_runs"
    if not reset and last and last >= slot:
        return {
            "label": label,
            "status": status,
            "last_run": last.isoformat(),
            "detail": row.get("detail", ""),
        }
    if not reset and (now - slot).total_seconds() < 900:
        return {"label": label, "status": "waiting_for_slot"}
    key = f"{label}:quota:{reset}" if reset else f"{label}:{slot.isoformat()}"
    if key in attempts:
        return {
            "label": label,
            "status": "missed_slot",
            "detail": "Recovery already attempted; inspect launcher logs",
        }
    attempts[key] = now.isoformat()
    action = (
        ["launchctl", "kickstart", target]
        if job.returncode == 0
        else ["launchctl", "bootstrap", f"gui/{os.getuid()}", str(plist_path)]
    )
    recovery = runner(action, text=True, capture_output=True, check=False)
    return {
        "label": label,
        "status": "recovery_started" if recovery.returncode == 0 else "recovery_failed",
        "detail": recovery.stderr.strip(),
        "slot": slot.isoformat(),
    }


def check(home):
    reports = home / ".claude" / "_reports"
    reports.mkdir(parents=True, exist_ok=True)
    state = reports / "quantforge-scheduler-attempts.json"
    attempts = json.loads(state.read_text()) if state.exists() else {}
    now = dt.datetime.now().astimezone()
    attempts = {
        key: value
        for key, value in attempts.items()
        if (now - dt.datetime.fromisoformat(value)).total_seconds() < 172800
    }
    jobs = []
    for label, ledger in (
        ("quantforge-codex", "qf-codex"),
        ("quantforge-autonomous", "qf-autonomous"),
    ):
        try:
            jobs.append(
                inspect_job(
                    home / "Library/LaunchAgents" / f"com.jjfrasca.{label}.plist",
                    reports / f"{ledger}-ledger.jsonl",
                    attempts,
                    now,
                )
            )
        except (OSError, ValueError, KeyError) as error:
            jobs.append(
                {"label": label, "status": "health_check_failed", "detail": str(error)}
            )
    receipt = {"checked_at": now.isoformat(), "jobs": jobs}
    state.write_text(json.dumps(attempts) + "\n")
    (reports / "quantforge-scheduler-health.json").write_text(
        json.dumps(receipt, indent=2) + "\n"
    )
    print(json.dumps(receipt), flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--watch", action="store_true")
    args = parser.parse_args()
    while True:
        check(Path.home())
        if not args.watch:
            break
        time.sleep(900)
