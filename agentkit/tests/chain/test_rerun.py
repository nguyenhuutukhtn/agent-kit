"""Unit tests for rerun brief snapshots and reviewer effort decisions."""

from __future__ import annotations

import os
import tempfile
import unittest

from agentkit.chain import rerun


class RerunTest(unittest.TestCase):
    """Brief snapshot state and rerun effort decisions."""

    def setUp(self):
        self._td = tempfile.TemporaryDirectory()
        self.addCleanup(self._td.cleanup)
        self.root = self._td.name
        self.recorded = os.path.join(self.root, "brief.md")
        self.snapshot = os.path.join(self.root, "task.brief.md")

    def test_brief_snapshot_unchanged_and_changed(self):
        with open(self.recorded, "w", encoding="utf-8") as handle:
            handle.write("verify one\n")
        self.assertEqual(rerun.brief_snapshot_state(self.recorded, self.snapshot), "changed")
        with open(self.snapshot, "w", encoding="utf-8") as handle:
            handle.write("verify one\n")
        self.assertEqual(rerun.brief_snapshot_state(self.recorded, self.snapshot), "unchanged")
        with open(self.recorded, "w", encoding="utf-8") as handle:
            handle.write("verify two\n")
        self.assertEqual(rerun.brief_snapshot_state(self.recorded, self.snapshot), "changed")
        os.unlink(self.recorded)
        self.assertEqual(rerun.brief_snapshot_state(self.recorded, self.snapshot), "missing")

    def test_rerun_effort_drops_restored_effort_when_reviewer_changes(self):
        codex_high = ("codex:gpt-x", "high", True)
        self.assertEqual(rerun.resolve_rerun_effort(codex_high, ("opencode:opencode-go", "", False)), ("low", False))
        self.assertEqual(rerun.resolve_rerun_effort(codex_high, ("codex:gpt-x", "", False)), ("high", True))
        self.assertEqual(rerun.resolve_rerun_effort(codex_high, ("opencode:opencode-go", "low", True)), ("low", True))
        self.assertEqual(rerun.resolve_rerun_effort(("", "", False), ("", "", False)), ("low", False))


if __name__ == "__main__":
    unittest.main()
