import os
from pathlib import Path
import subprocess
import tempfile
import unittest


class QuantForgeCodexStatusTest(unittest.TestCase):
    def notification(self, status: str, dirty: int = 0, unpushed: int = 0) -> str:
        source = Path(__file__).with_name("quantforge-codex.sh").read_text()
        block = 'RISK=""\n' + source.split('RISK=""\n', 1)[1]
        block = block.split("\nprintf '[%s] done:", 1)[0]
        with tempfile.TemporaryDirectory() as directory:
            result = subprocess.run(
                ["/bin/bash", "-c", 'notify() { printf "%s\\n" "$1"; }\n' + block],
                env=dict(
                    os.environ,
                    STATUS=status,
                    DIRTY=str(dirty),
                    UNPUSHED=str(unpushed),
                    JOB="test",
                    RUN_LOG=str(Path(directory) / "run.log"),
                    DURATION="4",
                    COMMITS="0",
                    BRANCH="codex/test",
                    EXIT_CODE="1",
                ),
                text=True,
                capture_output=True,
                check=True,
            )
        return result.stdout.splitlines()[-1]

    def test_only_completed_clean_runs_report_success(self) -> None:
        self.assertTrue(self.notification("completed").startswith("✅"))
        for status in ("failed", "limit_hit", "blocked", "auth_required", "stalled", "window_elapsed", "cooling_down"):
            with self.subTest(status=status):
                self.assertFalse(self.notification(status).startswith("✅"))

    def test_limit_hit_reports_subscription_blocker(self) -> None:
        message = self.notification("limit_hit")
        self.assertTrue(message.startswith("⚠️"))
        self.assertIn("usage limit", message)

    def test_failure_reports_exit_code(self) -> None:
        message = self.notification("failed")
        self.assertTrue(message.startswith("🚨"))
        self.assertIn("exit 1", message)

    def test_dirty_and_unpushed_runs_remain_alarms(self) -> None:
        for status in ("completed", "failed", "limit_hit"):
            for dirty, unpushed in ((1, 0), (0, 1)):
                with self.subTest(status=status, dirty=dirty, unpushed=unpushed):
                    self.assertTrue(
                        self.notification(status, dirty, unpushed).startswith("🚨")
                    )


if __name__ == "__main__":
    unittest.main()
