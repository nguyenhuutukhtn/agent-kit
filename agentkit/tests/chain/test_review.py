"""Unit tests for review-log sessions, start-failure retries and provider flags."""

from __future__ import annotations

import contextlib
import importlib
import io
import os
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Any, cast
from unittest import mock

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

    def test_review_session_ignores_stale_log_before_offset(self) -> None:
        old = b"session: old\n"
        combined = old + b"session: fresh\n"
        self.assertEqual(review.review_session(combined, len(old), "deepseek"), "fresh")
        self.assertEqual(review.review_session(combined, 0, "deepseek"), "fresh")
        self.assertEqual(review.review_session(combined, len(old), "opencode"), "")
        self.assertEqual(review.review_session(old, len(old), "deepseek"), "")
        self.assertFalse(hasattr(review, "os"))

    def test_review_session_replaced_log_reads_from_start(self) -> None:
        self.assertEqual(review.review_session(b"session: fresh\n", 999, "deepseek"), "fresh")

    def test_review_session_parses_opencode_events(self) -> None:
        data = b'{"type":"text","sessionID":"abc"}\n{"sessionID":"def"}\n'
        self.assertEqual(review.review_session(data, 0, "opencode:model"), "def")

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
        old = b"session: old\n"
        offset = len(old)
        self.assertTrue(review.nostart_run(1, False, (old, offset), ("", "refused\n"), "deepseek"))
        self.assertFalse(review.nostart_run(0, False, (old, offset), ("", "refused\n"), "deepseek"))
        self.assertFalse(review.nostart_run(1, False, (old, offset), ("stdout\n", "refused\n"), "deepseek"))
        self.assertFalse(review.nostart_run(1, False, (old, offset), ("", ""), "deepseek"))
        self.assertFalse(review.nostart_run(1, True, (old, offset), ("", "refused\n"), "deepseek"))
        fresh = old + b"session: fresh\n"
        self.assertFalse(review.nostart_run(124, False, (fresh, offset), ("", "timed out\n"), "deepseek"))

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

    def test_review_cmd_args_all_reviewers(self) -> None:
        prompt = "One finding per line"
        cases = (
            (
                review.ReviewCommand("minimax", "task", "low", False, 15, [], prompt),
                ["agent-codex", "task-review", "--provider", "vercel", "--sandbox", "read-only"],
                ["--role", "review", "--minutes", "15", prompt],
            ),
            (
                review.ReviewCommand("codex:gpt-6-luna", "task", "low", False, 15, [], prompt),
                ["agent-codex", "task-review", "--model", "gpt-6-luna", "--sandbox", "read-only"],
                ["--role", "review", "--minutes", "15", prompt],
            ),
            (
                review.ReviewCommand("codex:gpt-6-luna", "task", "high", True, 15, ["--provider", "gateway"], prompt),
                ["agent-codex", "task-review", "--model", "gpt-6-luna", "--sandbox", "read-only"],
                ["--role", "review", "--minutes", "15", "--effort", "high", "--provider", "gateway", prompt],
            ),
            (
                review.ReviewCommand("claude:opus", "task", "low", False, 15, [], prompt),
                ["agent-claude", "task-review", "--model", "opus"],
                ["--role", "review", "--minutes", "15", prompt],
            ),
            (
                review.ReviewCommand("agy:gemini-4-argon-medium", "task", "low", False, 15, [], prompt),
                ["agent-agy", "task-review", "--model", "gemini-4-argon-medium"],
                ["--role", "review", "--minutes", "15", prompt],
            ),
            (
                review.ReviewCommand("agy:claude-sonnet-4-5", "task", "low", False, 15, [], prompt),
                ["agent-agy", "task-review", "--model", "claude-sonnet-4-5"],
                ["--role", "review", "--minutes", "15", "--allow-claude", prompt],
            ),
            (
                review.ReviewCommand("opencode", "task", "low", False, 75, [], prompt),
                ["agent-opencode", "task-review"],
                ["--role", "review", "--minutes", "75", prompt],
            ),
            (
                review.ReviewCommand("opencode", "task", "low", False, 15, [], prompt),
                ["agent-opencode", "task-review"],
                ["--role", "review", "--minutes", "15", prompt],
            ),
            (
                review.ReviewCommand("opencode:opencode-go", "task", "low", False, 15, [], prompt),
                ["agent-opencode", "task-review", "--model", "opencode-go"],
                ["--role", "review", "--minutes", "15", prompt],
            ),
        )
        for launch, head, tail in cases:
            self.assertEqual(review.review_cmd_args(launch), head + tail, launch.reviewer)

    def test_review_resume_args_all_reviewers(self) -> None:
        prompt = "Time is up."
        cases: tuple[tuple[str, str, list[str], str, list[str]], ...] = (
            (
                "deepseek",
                "abc",
                ["--providers", "default,gateway"],
                "agent-deepseek",
                ["--providers", "default,gateway"],
            ),
            ("codex:gpt-6-luna", "last", [], "agent-codex", []),
            ("claude:opus", "last", [], "agent-claude", []),
            ("agy:gemini-4-argon-medium", "last", [], "agent-agy", []),
            ("agy:claude-sonnet-4-5", "last", [], "agent-agy", ["--allow-claude"]),
            ("opencode", "last", [], "agent-opencode", []),
        )
        for reviewer, resume_id, provider_flags, binary, extra in cases:
            expected = [binary, "task-review", "--resume", resume_id, "--minutes", "6", *extra, prompt]
            self.assertEqual(review.review_resume_args(reviewer, "task", resume_id, provider_flags, prompt), expected)

    def test_reviewer_alias_resolution_and_wrong_tool(self) -> None:
        env = {"AGENT_KIT_NOW": "2026-11-17T00:00:00+00:00", "AGENT_KIT_MODELS": str(Path(self.root) / "none.toml")}
        cases = (("codex", "terra", "gpt-6.1-terra"), ("agy", "sonnet-55", "claude-sonnet-5-5-medium"))
        with mock.patch.dict(os.environ, env):
            for tool, name, expected in cases:
                stdout, stderr = io.StringIO(), io.StringIO()
                with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
                    code = models.resolve_main(["--tool", tool, "--name", name])
                self.assertEqual((code, stdout.getvalue().strip(), stderr.getvalue()), (0, expected, ""))
            stdout, stderr = io.StringIO(), io.StringIO()
            with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
                code = models.resolve_main(["--tool", "codex", "--name", "deepseek-flash"])
            self.assertEqual(code, 2)
            self.assertIn("models: deepseek-flash is a deepseek model, not codex", stderr.getvalue())

    def test_review_py_empty_summary_and_inline_demotion(self) -> None:
        review_mod = importlib.import_module("review")
        findings_path = Path(self.root) / "empty.txt"
        output_path = Path(self.root) / "out.txt"
        findings_path.write_text("", encoding="utf-8")
        argv = [
            "review.py",
            str(findings_path),
            str(output_path),
            "--base",
            "main",
            "--label",
            "AI review",
            "--reviewer",
            "codex",
            "--mode",
            "summary",
        ]
        saved_argv = sys.argv
        try:
            sys.argv = argv
            self.assertEqual(review_mod.main(), 0)
        finally:
            sys.argv = saved_argv
        self.assertEqual(output_path.read_text(encoding="utf-8"), "[AI review · codex] No findings.\n")
        diff_lines = review_mod.right_side_lines(
            "diff --git a/file.txt b/file.txt\n+++ b/file.txt\n@@ -1 +1,2 @@\n initial\n+added\n"
        )
        self.assertEqual(diff_lines, {"file.txt": {2}})
        self.assertEqual(
            review_mod.prefixed("[AI review · codex]", "file.txt:2 — in diff"),
            "[AI review · codex] file.txt:2 — in diff",
        )


if __name__ == "__main__":
    unittest.main()
