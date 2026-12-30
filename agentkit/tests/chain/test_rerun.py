"""Unit tests for rerun brief snapshots and reviewer effort decisions."""

from __future__ import annotations

import os
import tempfile
import unittest
from typing import Any, cast
from unittest import mock

from agentkit.chain import rerun, state
from agentkit.shared import deps
from agentkit.tests._fakes import BRIEF, FakeConfig, FakeModels, FakeSafefile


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

    def test_replace_capped_coder_eligibility(self):
        self.assertFalse(rerun.replace_capped_coder_allowed(124, False, tree_matches=True))
        self.assertFalse(rerun.replace_capped_coder_allowed("124", None, tree_matches=True))
        self.assertTrue(rerun.replace_capped_coder_allowed(124, False, tree_matches=False))
        self.assertTrue(rerun.replace_capped_coder_allowed(124, True, tree_matches=True))
        self.assertTrue(rerun.replace_capped_coder_allowed(3, False, tree_matches=True))

    def test_validate_rerun_capped_coder_changed_tree_proceeds(self):
        runs_dir = os.path.join(self.root, "runs")
        state_mod = cast(Any, state)
        cast(Any, deps).configure(brief=BRIEF, config=FakeConfig(), models=FakeModels(), safefile=FakeSafefile())
        with mock.patch.dict(os.environ, {"AGENT_RUNS_DIR": runs_dir}):
            state_mod.init_pipeline("CAP1")
            state_mod.update_stage("CAP1", "code", status="fail")
            state_mod.update_stage("CAP1", "verify", status="pass")
            state_mod.update_stage("CAP1", "test", status="skipped")
            base_hash = state_mod.tree_hash({"files": {"a": "1"}})
            changed_hash = state_mod.tree_hash({"files": {"a": "2"}})
            untouched = {"tree_hash": base_hash, "coder_failed": True, "coder_exit": 124}
            allowed, rerun_stages, error = state_mod.validate_rerun("CAP1", "verify", changed_hash, untouched)
        self.assertTrue(allowed, error)
        self.assertIn("verify", rerun_stages)


if __name__ == "__main__":
    unittest.main()
