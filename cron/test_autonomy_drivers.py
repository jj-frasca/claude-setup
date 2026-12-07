import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path


class DriverTest(unittest.TestCase):
    def test_claude_receipts_escape_detail_and_charge_actual_runs(self):
        source = Path(__file__).with_name("quantforge-autonomous.sh").read_text()
        ledger = (
            "ledger() {" + source.split("ledger() {", 1)[1].split("\n}", 1)[0] + "\n}"
        )
        counter = (
            "count_ledger() {"
            + source.split("count_ledger() {", 1)[1].split("\n}", 1)[0]
            + "\n}"
        )
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "ledger.jsonl"
            script = (
                ledger
                + "\n"
                + counter
                + """
ledger failed 'quoted "reason"' 15 77 true
ledger skipped_budget 'cap' 0 0 false
count_ledger '"date":"'
"""
            )
            result = subprocess.run(
                ["bash", "-c", script],
                env={**os.environ, "LEDGER": str(path), "RUN_TS": "test"},
                capture_output=True,
                text=True,
                check=True,
            )
            self.assertEqual(result.stdout.strip(), "1")
            row = json.loads(path.read_text().splitlines()[0])
            self.assertEqual(
                (row["duration_s"], row["exit"], row["consumed"]), (15, 77, True)
            )
            self.assertEqual(row["detail"], 'quoted "reason"')

    def test_supervisor_runs_fake_cli_then_resumes_exact_thread(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            subprocess.run(["git", "init", "-q", str(root)], check=True)
            subprocess.run(
                [
                    "git",
                    "-C",
                    str(root),
                    "-c",
                    "user.name=Test",
                    "-c",
                    "user.email=test@example.invalid",
                    "commit",
                    "--allow-empty",
                    "-qm",
                    "initial",
                ],
                check=True,
            )
            binary = root / "codex"
            binary.write_text("""#!/usr/bin/env python3
import json, sys
print(json.dumps({"type":"thread.started","thread_id":"test-identity"}))
if "resume" in sys.argv:
    assert sys.argv[sys.argv.index("resume")+1] == "test-identity"
    text = "AUTONOMY_BLOCKED: test source | new source arrival"
else:
    text = "first task finished"
print(json.dumps({"type":"item.completed","item":{"type":"agent_message","text":text}}))
""")
            binary.chmod(0o755)
            result_path = root / "result.json"
            import sys

            result = subprocess.run(
                [
                    sys.executable,
                    str(Path(__file__).with_name("autonomy_session.py")),
                    "--provider",
                    "codex",
                    "--repo",
                    str(root),
                    "--seconds",
                    "10",
                    "--prompt",
                    "test",
                    "--result",
                    str(result_path),
                ],
                env={**os.environ, "PATH": str(root) + os.pathsep + os.environ["PATH"]},
                text=True,
                capture_output=True,
                timeout=15,
                check=False,
            )
            self.assertEqual(result.returncode, 75, result.stdout + result.stderr)
            receipt = json.loads(result_path.read_text())
            self.assertEqual((receipt["status"], receipt["turns"]), ("blocked", 2))


if __name__ == "__main__":
    unittest.main()
