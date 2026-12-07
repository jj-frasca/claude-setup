"""Continue unattended CLI sessions, preserving identity and explicit stop reasons."""

import argparse
import hashlib
import json
import os
import selectors
import signal
import subprocess
import sys
import time
import uuid
from collections import deque
from pathlib import Path

CONTINUE = """Continue the authorized mission in this SAME session. Your last exit did not
end the scheduled work window. Read the current mission and existing receipts; finish owned
work, then choose the next useful bounded task. Missing research inputs require evaluating
a concrete, permissible way to obtain the integrated inputs, not merely repeating the same
scorecard. Preserve frozen studies, source policies, financial gates and subscription-only
billing. Do not manufacture numerical guards, ADRs, repeated reports or duplicate experiments
to fill time. Keep tests and publication in the foreground. If every useful authorized path
is blocked, end with exactly one line: AUTONOMY_BLOCKED: <specific blocker> | <concrete event
or action needed to resume>. Otherwise keep working; the supervisor enforces the deadline.
"""


def fingerprint(repo):
    def git(*args):
        return subprocess.check_output(["git", "-C", str(repo), *args], text=True)

    head = git(
        "log", "-1", "--format=%H", "--", ".", ":!data", ":!.claude/*RUNNING_STATE*"
    )
    changed = []
    for line in git("status", "--porcelain", "--untracked-files=all").splitlines():
        name = line[3:]
        if name.startswith("data/") or "RUNNING_STATE" in name:
            continue
        path = repo / name
        changed.append((line, path.stat().st_mtime_ns if path.exists() else 0))
    return hashlib.sha256(repr((head, changed)).encode()).hexdigest()


def command(args, session, first):
    if args.provider == "codex":
        cmd = ["codex", "exec", "-C", str(args.repo), "--approve-for-me", "--json"]
        if args.model:
            cmd += ["-m", args.model]
        if not first:
            cmd += ["resume", session]
    else:
        cmd = [
            "claude",
            "--permission-mode",
            "bypassPermissions",
            "--output-format",
            "stream-json",
            "--verbose",
        ]
        if args.model:
            cmd += ["--model", args.model]
        if args.fallback:
            cmd += ["--fallback-model", args.fallback]
        cmd += ["--session-id" if first else "--resume", session, "-p"]
    return cmd + [args.prompt if first else CONTINUE]


def terminate(child):
    if child.poll() is None:
        os.killpg(child.pid, signal.SIGTERM)
        try:
            child.wait(timeout=10)
        except subprocess.TimeoutExpired:
            os.killpg(child.pid, signal.SIGKILL)
            child.wait()


def run_turn(cmd, repo, deadline):
    child = subprocess.Popen(
        cmd,
        cwd=repo,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        start_new_session=True,
    )
    previous = {}

    def interrupted(signum, _frame):
        terminate(child)
        raise SystemExit(128 + signum)

    for sig in (signal.SIGTERM, signal.SIGINT):
        previous[sig] = signal.signal(sig, interrupted)
    session, final, pending = None, "", b""
    tail = deque(maxlen=30)
    timed_out = False
    try:
        with selectors.DefaultSelector() as selector:
            selector.register(child.stdout, selectors.EVENT_READ)
            while selector.get_map():
                if time.monotonic() >= deadline:
                    timed_out = True
                    terminate(child)
                    break
                for key, _ in selector.select(
                    timeout=min(1, max(0, deadline - time.monotonic()))
                ):
                    chunk = os.read(key.fd, 65536)
                    if not chunk:
                        selector.unregister(key.fileobj)
                        continue
                    sys.stdout.buffer.write(chunk)
                    sys.stdout.buffer.flush()
                    pending += chunk
                    while b"\n" in pending:
                        raw, pending = pending.split(b"\n", 1)
                        line = raw.decode(errors="replace")
                        try:
                            event = json.loads(line)
                        except ValueError:
                            tail.append(line[-4000:])
                            continue
                        if event.get("type") in ("error", "turn.failed") or (
                            event.get("type") == "result" and event.get("is_error")
                        ):
                            tail.append(line[-4000:])
                        if event.get("type") == "thread.started":
                            session = event.get("thread_id")
                        if event.get("type") == "result":
                            final = event.get("result", "")
                        item = event.get("item", {})
                        if item.get("type") == "agent_message":
                            final = item.get("text", "")
        try:
            child.wait(timeout=max(0, deadline - time.monotonic()))
        except subprocess.TimeoutExpired:
            timed_out = True
            terminate(child)
        if pending:
            tail.append(pending.decode(errors="replace"))
    finally:
        terminate(child)
        child.stdout.close()
        for sig, handler in previous.items():
            signal.signal(sig, handler)
    return child.returncode, session, final, "\n".join(tail), timed_out


def supervise(args):
    deadline = time.monotonic() + args.seconds
    session = str(uuid.uuid4()) if args.provider == "claude" else None
    turns, unchanged = 0, 0
    before = fingerprint(args.repo)
    while True:
        code, observed, final, tail, timed_out = run_turn(
            command(args, session, turns == 0), args.repo, deadline
        )
        turns += 1
        session = observed or session
        text = tail.lower()
        if timed_out:
            return "window_elapsed", 124, turns, "Scheduled work window elapsed"
        if any(
            term in text
            for term in (
                "failed to authenticate",
                "cannot be renewed",
                "authentication_error",
            )
        ):
            return (
                "auth_required",
                77,
                turns,
                "Fresh subscription sign-in required; no automatic auth retry",
            )
        if any(
            term in text
            for term in (
                "hit your usage limit",
                "hit your session limit",
                "usage limit reached",
                "quota exhausted",
                '"usage_limit_reached"',
            )
        ):
            return "limit_hit", 76, turns, "Subscription usage limit; wait for reset"
        if (
            code
            or '"is_error":true' in tail.replace(" ", "")
            or '"type":"turn.failed"' in tail.replace(" ", "")
        ):
            return "failed", code or 1, turns, "CLI failed; no automatic failure retry"
        for line in final.splitlines():
            if (
                line.startswith("AUTONOMY_BLOCKED:")
                and "|" in line
                and all(part.strip() for part in line.partition(":")[2].split("|", 1))
            ):
                return "blocked", 75, turns, line
        if not session:
            return (
                "failed",
                1,
                turns,
                "CLI returned no session identity; refusing ambiguous resume",
            )
        after = fingerprint(args.repo)
        unchanged = unchanged + 1 if after == before else 0
        before = after
        if unchanged >= 3:
            return (
                "stalled",
                78,
                turns,
                "Two continuations produced no retained work; mission needs intervention",
            )
        print(f"[autonomy] continuing session={session} turn={turns + 1}", flush=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--provider", choices=("codex", "claude"), required=True)
    parser.add_argument("--repo", type=Path, required=True)
    parser.add_argument("--seconds", type=int, required=True)
    parser.add_argument("--prompt", required=True)
    parser.add_argument("--model", default="")
    parser.add_argument("--fallback", default="")
    parser.add_argument("--result", type=Path, required=True)
    args = parser.parse_args()
    try:
        status, code, turns, detail = supervise(args)
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        status, code, turns, detail = (
            "failed",
            1,
            0,
            f"Supervisor error: {type(error).__name__}: {error}",
        )
    receipt = {"status": status, "exit_code": code, "turns": turns, "detail": detail}
    args.result.write_text(json.dumps(receipt) + "\n")
    print(f"[autonomy] {json.dumps(receipt)}", flush=True)
    return code


if __name__ == "__main__":
    sys.exit(main())
