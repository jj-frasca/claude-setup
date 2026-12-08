import datetime as dt
import importlib.util
import json
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

MODULE_PATH = Path(__file__).with_name("autonomy_session.py")
spec = importlib.util.spec_from_file_location("autonomy_session", MODULE_PATH)
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class SessionTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.repo = Path(self.temp.name)
        subprocess.run(["git", "init", "-q", str(self.repo)], check=True)
        subprocess.run(
            [
                "git",
                "-C",
                str(self.repo),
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

    def args(self, provider="codex"):
        return type(
            "Args",
            (),
            {
                "provider": provider,
                "repo": self.repo,
                "seconds": 20,
                "prompt": "work",
                "model": "",
                "fallback": "",
            },
        )()

    def supervise(self, turns, provider="codex"):
        with patch.object(module, "run_turn", side_effect=turns) as run:
            result = module.supervise(self.args(provider))
        return result, run

    def test_early_exit_resumes_exact_session_and_reports_blocker(self):
        result, run = self.supervise(
            [
                (0, "exact-thread", "task done", "", False),
                (
                    0,
                    "exact-thread",
                    "AUTONOMY_BLOCKED: source unavailable | restore source",
                    "",
                    False,
                ),
            ]
        )
        self.assertEqual(result[:3], ("blocked", 75, 2))
        self.assertIn("exact-thread", run.call_args_list[1].args[0])
        self.assertIn("resume", run.call_args_list[1].args[0])

    def test_two_unproductive_continuations_raise_alarm(self):
        result, run = self.supervise([(0, "thread", "done", "", False)] * 3)
        self.assertEqual(result[:3], ("stalled", 78, 3))
        self.assertEqual(run.call_count, 3)

    def test_failures_and_limits_are_never_retried(self):
        for turn, status in [
            (
                (1, None, "", "Failed to authenticate: cannot be renewed", False),
                "auth_required",
            ),
            ((1, None, "", "You've hit your usage limit", False), "limit_hit"),
            ((1, None, "", "network failure", False), "failed"),
            ((-15, "thread", "", "", True), "window_elapsed"),
            ((0, None, "", "", False), "failed"),
        ]:
            with self.subTest(status=status):
                result, run = self.supervise([turn])
                self.assertEqual(result[0], status)
                self.assertEqual(run.call_count, 1)

    def test_claude_resumes_its_original_uuid(self):
        _, run = self.supervise(
            [
                (0, None, "done", "", False),
                (
                    0,
                    None,
                    "AUTONOMY_BLOCKED: missing inputs | input arrival",
                    "",
                    False,
                ),
            ],
            "claude",
        )
        initial = run.call_args_list[0].args[0]
        resumed = run.call_args_list[1].args[0]
        self.assertEqual(
            initial[initial.index("--session-id") + 1],
            resumed[resumed.index("--resume") + 1],
        )

    def test_ledger_writes_do_not_count_as_research_progress(self):
        before = module.fingerprint(self.repo)
        (self.repo / ".claude").mkdir()
        (self.repo / ".claude" / "CODEX_RUNNING_STATE.md").write_text("polling")
        self.assertEqual(before, module.fingerprint(self.repo))

    def test_missing_resume_condition_is_not_accepted_as_blocked(self):
        result, _ = self.supervise(
            [(0, "thread", "AUTONOMY_BLOCKED: inputs", "", False)] * 3
        )
        self.assertEqual(result[0], "stalled")

    def test_streaming_parser_ignores_error_words_in_tool_output(self):
        code = """import json
print(json.dumps({'type':'thread.started','thread_id':'exact'}))
print(json.dumps({'type':'item.completed','item':{'type':'command_execution','aggregated_output':'Failed to authenticate; hit your usage limit'}}))
print(json.dumps({'type':'item.completed','item':{'type':'agent_message','text':'finished'}}))
"""
        import sys
        import time

        result = module.run_turn(
            [sys.executable, "-c", code], self.repo, time.monotonic() + 5
        )
        self.assertEqual(result, (0, "exact", "finished", "", False))

    def test_watchdog_stops_silent_child(self):
        import sys
        import time

        result = module.run_turn(
            [sys.executable, "-c", "import time; time.sleep(30)"],
            self.repo,
            time.monotonic() + 0.1,
        )
        self.assertTrue(result[-1])
        self.assertNotEqual(result[0], 0)

    def test_codex_reset_clock_preserves_boundary_grace(self):
        now = (
            dt.datetime.now()
            .astimezone()
            .replace(hour=15, minute=0, second=5, microsecond=0)
        )
        reset = module.reset_time("try again at 3:00 PM.", now.timestamp())
        self.assertEqual(reset, now.replace(second=0).timestamp() + 90)

    def test_structured_claude_reset_is_authoritative(self):
        message = json.dumps(
            {"api_error_params": {"rate_limit_info": {"resetsAt": 2000000000}}}
        )
        self.assertEqual(module.reset_time(message, 1999999900), 2000000090)

    def test_overnight_reset_rolls_to_next_day_but_stale_time_is_unknown(self):
        now = (
            dt.datetime.now()
            .astimezone()
            .replace(hour=23, minute=0, second=0, microsecond=0)
        )
        expected = (now + dt.timedelta(days=1)).replace(hour=1).timestamp() + 90
        self.assertEqual(
            module.reset_time("try again at 1:00 AM", now.timestamp()), expected
        )
        self.assertIsNone(module.reset_time("try again at 3:00 PM", now.timestamp()))

    def test_cooldown_never_calls_cli(self):
        import time

        args = self.args()
        args.state = self.repo / "session.json"
        args.state.write_text(
            json.dumps(
                {
                    "status": "limit_hit",
                    "session_id": "owned-thread",
                    "resume_after": time.time() + 600,
                }
            )
        )
        with patch.object(module, "run_turn") as run:
            result = module.supervise(args)
        self.assertEqual(result[0], "cooling_down")
        run.assert_not_called()

    def test_next_window_resumes_saved_session_with_current_prompt(self):
        args = self.args()
        args.state = self.repo / "session.json"
        args.state.write_text(
            json.dumps(
                {"status": "limit_hit", "session_id": "owned-thread", "resume_after": 1}
            )
        )
        with patch.object(
            module,
            "run_turn",
            return_value=(
                0,
                "owned-thread",
                "AUTONOMY_BLOCKED: input | input arrival",
                "",
                False,
            ),
        ) as run:
            module.supervise(args)
        cmd = run.call_args.args[0]
        self.assertIn("resume", cmd)
        self.assertEqual(cmd[cmd.index("resume") + 1], "owned-thread")
        self.assertEqual(cmd[-1], "work")

    def test_quota_failure_does_not_claim_zero_tokens(self):
        args = self.args()
        with patch.object(
            module,
            "run_turn",
            return_value=(1, "owned-thread", "", "You've hit your usage limit", False),
        ):
            module.supervise(args)
        self.assertIsNone(args.runtime["tokens"])


if __name__ == "__main__":
    unittest.main()
