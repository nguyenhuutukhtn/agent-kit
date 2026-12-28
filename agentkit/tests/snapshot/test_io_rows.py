"""Unit tests for ``agentkit.snapshot.io`` and ``agentkit.snapshot.rows``."""

from __future__ import annotations

import datetime
import os
import tempfile
import unittest

from agentkit.snapshot.io import chain_end, inside, is_subagent, recent, repo_name, timestamp
from agentkit.snapshot.rows import classify, state_step


class TestSnapshotIoAndRows(unittest.TestCase):
    """Tests for snapshot record IO and row classification helpers."""

    def test_timestamp_parses_z_and_naive_iso_and_handles_invalid(self) -> None:
        parsed = timestamp("2026-12-01T10:00:00Z")
        self.assertEqual(parsed, datetime.datetime(2026, 12, 1, 10, 0, tzinfo=datetime.UTC))
        naive = timestamp("2026-12-01T10:00:00")
        self.assertEqual(naive.tzinfo, datetime.UTC)
        self.assertEqual(timestamp(None).year, 1)

    def test_inside_rejects_escape(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            child = os.path.join(directory, "nested", "file.txt")
            self.assertTrue(inside(directory, child))
            self.assertFalse(inside(directory, "/etc/passwd"))
            self.assertFalse(inside(None, child))

    def test_chain_end_uses_ended_or_terminal_phase_started(self) -> None:
        self.assertEqual(chain_end({"state": "READY", "ended": "2026-01-02T00:00:00Z"}), "2026-01-02T00:00:00Z")
        self.assertEqual(chain_end({"state": "READY", "phase_started": "2026-01-01T00:00:00Z"}), "2026-01-01T00:00:00Z")
        self.assertIsNone(chain_end({"state": "running", "phase_started": "2026-01-01T00:00:00Z"}))

    def test_repo_name_handles_git_dir_and_worktree_file(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            main_repo = os.path.join(directory, "alpha")
            os.makedirs(os.path.join(main_repo, ".git", "worktrees", "wt1"))
            nested = os.path.join(main_repo, "src", "pkg")
            os.makedirs(nested)
            worktree = os.path.join(directory, "alpha-wt")
            os.makedirs(os.path.join(worktree, "sub"))
            with open(os.path.join(worktree, ".git"), "w", encoding="utf-8") as handle:
                handle.write(f"gitdir: {main_repo}/.git/worktrees/wt1\n")
            self.assertEqual(repo_name(nested), "alpha")
            self.assertEqual(repo_name(os.path.join(worktree, "sub")), "alpha")
            self.assertIsNone(repo_name(""))

    def test_is_subagent_detection(self) -> None:
        self.assertTrue(is_subagent({"agent": "claude", "agentId": "abc"}))
        self.assertTrue(is_subagent({"agent": "claude", "log": "/x/subagents/a.jsonl"}))
        self.assertFalse(is_subagent({"agent": "codex", "agentId": "abc"}))

    def test_classify_and_state_step(self) -> None:
        self.assertEqual(classify("running", "review", False), ("running", "Running", "Review"))
        self.assertEqual(classify("running", None, True), ("needs-answer", "Needs your answer", None))
        self.assertEqual(classify("READY (1 fix round)"), ("ready", "Ready", "1 fix round"))
        self.assertEqual(classify("NEEDS-PM: design finding"), ("needs-pm", "Needs PM decision", "design"))
        self.assertEqual(classify("NEEDS-PM: coder exit 1"), ("failed", "Failed", "coder exit 1"))
        self.assertEqual(classify("exit 0"), ("ready", "Done", None))

        self.assertEqual(state_step("READY"), 4)
        self.assertEqual(state_step("NEEDS-PM: design finding"), 3)
        self.assertEqual(state_step("NEEDS-PM: verify failed"), 2)
        self.assertEqual(state_step("NEEDS-PM: coder exit 1"), 1)

    def test_recent_keeps_running_records(self) -> None:
        self.assertTrue(recent({"started": "2001-01-01T00:00:00Z"}, "running"))
        self.assertFalse(recent({"started": "2001-01-01T00:00:00Z"}, "done"))


if __name__ == "__main__":
    unittest.main()
