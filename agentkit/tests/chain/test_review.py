"""Unit tests for review-log sessions, start-failure retries and provider flags."""

from __future__ import annotations

import importlib
import os
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Any, cast

from agentkit.chain import resume, review
from agentkit.shared import deps
from agentkit.tests._fakes import BRIEF, FakeConfig, FakeModels, FakeSafefile

LIB = Path(__file__).resolve().parents[3] / "lib"
if str(LIB) not in sys.path:
    sys.path.insert(0, str(LIB))
models = importlib.import_module("models")


class ReviewFlowTest(unittest.TestCase):
    """Review-log session, retry marker, message and provider policy tests."""

    def setUp(self):
        self._td = tempfile.TemporaryDirectory()
        self.addCleanup(self._td.cleanup)
        self.root = self._td.name
        cast(Any, deps).configure(brief=BRIEF, config=FakeConfig(), models=FakeModels({}), safefile=FakeSafefile())

    def _log(self, text: str) -> str:
        logs = os.path.join(self.root, "build", "logs")
        os.makedirs(logs, exist_ok=True)
        path = os.path.join(logs, "task-review.log")
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(text)
        return path

    def test_review_session_ignores_stale_log_before_offset(self) -> None:
        old = "session: old\n"
        self._log(old)
        offset = len(old.encode())
        with open(os.path.join(self.root, "build", "logs", "task-review.log"), "a", encoding="utf-8") as handle:
            handle.write("session: fresh\n")
        self.assertEqual(review.review_session(self.root, "task", offset, "deepseek"), "fresh")
        self.assertEqual(review.review_session(self.root, "task", 0, "deepseek"), "fresh")
        self.assertEqual(review.review_session(self.root, "task", offset, "opencode"), "")

    def test_review_session_replaced_log_reads_from_start(self) -> None:
        self._log("session: fresh\n")
        self.assertEqual(review.review_session(self.root, "task", 999, "deepseek"), "fresh")

    def test_review_session_parses_opencode_events(self) -> None:
        text = '{"type":"text","sessionID":"abc"}\n{"sessionID":"def"}\n'
        self._log(text)
        self.assertEqual(review.review_session(self.root, "task", 0, "opencode:model"), "def")

    def test_start_failure_marker_retries_fresh_only_when_recorded(self) -> None:
        failed = "Execution failed before a session was created.\nFAILED: deepcode start failed (no session created)\n"
        self.assertTrue(review.has_start_failure(failed))
        self.assertFalse(review.has_start_failure("I did not get to a verdict.\n"))
        self.assertTrue(review.should_retry_start_failed("none", "", True))
        self.assertFalse(review.should_retry_start_failed("none", "", False))
        self.assertFalse(review.should_retry_start_failed("none", "abc", True))
        self.assertFalse(review.should_retry_start_failed("PASS", "", True))

    def test_missing_verdict_messages(self) -> None:
        self.assertEqual(review.missing_verdict_message(), "NEEDS-PM: no reviewer verdict")
        self.assertEqual(
            review.missing_verdict_message(provider_down=True),
            "NEEDS-PM: no reviewer verdict (provider down)",
        )
        self.assertEqual(
            review.missing_verdict_message(start_failed=True),
            "NEEDS-PM: no reviewer verdict (reviewer start failed)",
        )

    def test_quota_refusal_matches_exact_lines_only(self) -> None:
        claude_low = "agent-agy: Claude pool low (weekly=15% five-hour=100%, min=20%): use real Claude\n"
        self.assertTrue(review.quota_refusal(4, claude_low))
        self.assertTrue(review.quota_refusal(4, "default: claude weekly 0% five-hour 100%\n"))
        self.assertTrue(review.quota_refusal(4, "acc5: quota unavailable\n"))
        self.assertFalse(review.quota_refusal(1, claude_low))
        self.assertFalse(review.quota_refusal(4, "the Claude pool low warning was ignored\n"))
        self.assertFalse(review.quota_refusal(4, "default: claude weekly 0% five-hour 100% extra\n"))

    def test_nostart_requires_no_output_no_session_and_stderr_only(self) -> None:
        logs = os.path.join(self.root, "build", "logs")
        os.makedirs(logs, exist_ok=True)
        log_path = os.path.join(logs, "task-review.log")
        out_path = os.path.join(logs, "task-review.out")
        with open(log_path, "w", encoding="utf-8") as handle:
            handle.write("session: old\n")
        offset = review.log_offset(log_path)
        self.assertEqual(offset, len("session: old\n"))
        self.assertEqual(review.log_offset(os.path.join(logs, "missing.log")), 0)
        self.assertTrue(review.nostart_run(1, out_path, (log_path, offset), ("", "refused\n"), "deepseek"))
        self.assertFalse(review.nostart_run(0, out_path, (log_path, offset), ("", "refused\n"), "deepseek"))
        self.assertFalse(review.nostart_run(1, out_path, (log_path, offset), ("stdout\n", "refused\n"), "deepseek"))
        self.assertFalse(review.nostart_run(1, out_path, (log_path, offset), ("", ""), "deepseek"))
        with open(out_path, "w", encoding="utf-8") as handle:
            handle.write("VERDICT: PASS\n")
        self.assertFalse(review.nostart_run(1, out_path, (log_path, offset), ("", "refused\n"), "deepseek"))
        os.unlink(out_path)
        with open(log_path, "a", encoding="utf-8") as handle:
            handle.write("session: fresh\n")
        self.assertFalse(review.nostart_run(124, out_path, (log_path, offset), ("", "timed out\n"), "deepseek"))

    def test_provider_flags_and_resume_keep_providers(self) -> None:
        data = {
            "routing": {"review": ["deepseek-flash"]},
            "model.deepseek-flash": {"tool": "deepseek", "providers": ["default", "gateway"]},
        }
        _, row = models.deepseek_review_row(data)
        self.assertEqual(models.provider_flags(row), "--providers default,gateway")
        self.assertEqual(models.provider_flags({"providers": ["gateway"]}), "--provider gateway")
        self.assertEqual(models.provider_flags({"providers": ["default"]}), "")
        base = [
            "agent-deepseek",
            "task-review",
            "--role",
            "review",
            "--effort",
            "low",
            "--minutes",
            "6",
            "--providers",
            "default,gateway",
        ]
        self.assertEqual(
            resume.build_resume_cmd(base + ["old prompt"], self.root, "task", "new prompt"),
            base + ["--resume", "last", "new prompt"],
        )


if __name__ == "__main__":
    unittest.main()
