import datetime as dt
import importlib.util
import json
import plistlib
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock

spec = importlib.util.spec_from_file_location(
    "health", Path(__file__).with_name("autonomy_health.py")
)
health = importlib.util.module_from_spec(spec)
spec.loader.exec_module(health)


class HealthTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.plist = self.root / "job.plist"
        self.plist.write_bytes(
            plistlib.dumps(
                {
                    "Label": "test",
                    "StartCalendarInterval": [{"Hour": 0}, {"Hour": 5}, {"Hour": 20}],
                }
            )
        )
        self.ledger = self.root / "ledger.jsonl"
        self.now = dt.datetime(2026, 12, 6, 6, tzinfo=dt.timezone.utc)
        self.attempts = {}
        self.runner = Mock(
            return_value=subprocess.CompletedProcess([], 0, stdout="", stderr="")
        )

    def inspect(self):
        return health.inspect_job(
            self.plist, self.ledger, self.attempts, self.now, self.runner
        )

    def test_running_job_is_never_restarted(self):
        self.runner.return_value.stdout = '"PID" = 123;'
        self.assertEqual(self.inspect()["status"], "running")
        self.assertEqual(self.runner.call_count, 1)

    def test_missed_slot_is_recovered_only_once(self):
        self.assertEqual(self.inspect()["status"], "recovery_started")
        self.assertEqual(self.runner.call_args.args[0][1], "kickstart")
        self.assertEqual(self.inspect()["status"], "missed_slot")
        self.assertEqual(self.runner.call_count, 3)

    def test_completed_blocked_or_failed_run_is_not_retried_in_same_slot(self):
        for status in (
            "blocked",
            "failed",
            "auth_required",
            "limit_hit",
            "completed",
            "stalled",
        ):
            self.ledger.write_text(
                json.dumps({"timestamp": "2026-12-06T05:00:00Z", "status": status})
            )
            self.assertEqual(self.inspect()["status"], status)
        self.assertEqual(self.runner.call_count, 6)

    def test_missing_job_is_loaded_instead_of_killed(self):
        self.runner.side_effect = [
            subprocess.CompletedProcess([], 113, "", "missing"),
            subprocess.CompletedProcess([], 0, "", ""),
        ]
        self.assertEqual(self.inspect()["status"], "recovery_started")
        self.assertEqual(self.runner.call_args.args[0][1], "bootstrap")

    def test_calendar_wraps_to_previous_day(self):
        now = self.now.replace(hour=0, minute=0) - dt.timedelta(seconds=1)
        self.assertEqual(health.latest_slot([{"Hour": 20}], now).hour, 20)

    def test_calendar_gets_fifteen_minutes_grace(self):
        self.now = self.now.replace(hour=5, minute=10)
        self.assertEqual(self.inspect()["status"], "waiting_for_slot")
        self.assertEqual(self.runner.call_count, 1)

    def test_quota_reset_is_recovered_once_without_waiting_for_calendar(self):
        self.ledger.write_text(
            json.dumps({"timestamp": "2026-12-06T05:00:00Z", "status": "limit_hit"})
        )
        state = self.ledger.with_name("session.json")
        state.write_text(
            json.dumps(
                {"status": "limit_hit", "resume_after": self.now.timestamp() - 60}
            )
        )
        first = health.inspect_job(
            self.plist,
            self.ledger,
            self.attempts,
            self.now,
            self.runner,
            state_path=state,
        )
        second = health.inspect_job(
            self.plist,
            self.ledger,
            self.attempts,
            self.now,
            self.runner,
            state_path=state,
        )
        self.assertEqual(first["status"], "recovery_started")
        self.assertEqual(second["status"], "missed_slot")


if __name__ == "__main__":
    unittest.main()
