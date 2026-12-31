"""Unit tests for the shared chain-state compatibility accessor."""

from __future__ import annotations

import json
import os
import tempfile
import unittest
from pathlib import Path

from agentkit.shared import chain_state


class ChainStateAccessorTest(unittest.TestCase):
    """Read precedence, fallback and lifecycle classification."""

    def test_pipeline_state_wins_and_fallbacks_match_legacy(self) -> None:
        legacy = "NEEDS-PM: old"
        ready = f"{chain_state.READY} (1 fix round)"
        with tempfile.TemporaryDirectory() as directory:
            pipeline = Path(directory) / ("T1" + chain_state.PIPELINE_SUFFIX)
            pipeline.write_text(
                json.dumps(dict(id="T1", **{chain_state.STATE_FIELD: ready})),
                encoding=chain_state.TEXT_ENCODING,
            )
            self.assertEqual(chain_state.effective_state("T1", directory, legacy), ready)
            pipeline.write_text("{bad", encoding=chain_state.TEXT_ENCODING)
            self.assertEqual(chain_state.effective_state("T1", directory, legacy), legacy)
            empty_stages: list[object] = []
            pipeline.write_text(
                json.dumps(dict(id="T1", **{chain_state.STAGES_FIELD: empty_stages})),
                encoding=chain_state.TEXT_ENCODING,
            )
            self.assertEqual(chain_state.effective_state("T1", directory, legacy), legacy)
            self.assertIsNone(chain_state.effective_state("missing", directory, None))

    def test_project_record_preserves_order_and_legacy_without_pipeline(self) -> None:
        record = dict(
            id="T1",
            root="/repo",
            **{chain_state.STATE_FIELD: chain_state.RUNNING, chain_state.PHASE_FIELD: chain_state.CODE_STAGE},
        )
        with tempfile.TemporaryDirectory() as directory:
            self.assertEqual(chain_state.project_record(record, directory), record)
            Path(directory, "T1" + chain_state.PIPELINE_SUFFIX).write_text(
                json.dumps(dict(id="T1", **{chain_state.STATE_FIELD: chain_state.READY})),
                encoding=chain_state.TEXT_ENCODING,
            )
            projected = chain_state.project_record(record, directory)
            self.assertEqual(projected[chain_state.STATE_FIELD], chain_state.READY)
            self.assertEqual(list(projected), list(record))
            self.assertEqual(record[chain_state.STATE_FIELD], chain_state.RUNNING)

    def test_terminal_live_and_lifecycle_classification(self) -> None:
        terminal = (
            chain_state.READY,
            f"{chain_state.READY} (2 fix rounds)",
            "NEEDS-PM: design finding",
            "merged",
            chain_state.DONE,
            "failed",
        )
        for state in terminal:
            self.assertTrue(chain_state.terminal_state(state), state)
            self.assertEqual(chain_state.lifecycle_state(state), chain_state.DONE, state)
            self.assertFalse(chain_state.live_state(state), state)
        live = (chain_state.RUNNING, chain_state.HELD, "HELD: question")
        for state in live:
            self.assertFalse(chain_state.terminal_state(state), state)
            self.assertEqual(chain_state.lifecycle_state(state), chain_state.RUNNING, state)
            self.assertTrue(chain_state.live_state(state), state)
        self.assertFalse(chain_state.live_state(None))
        self.assertFalse(chain_state.terminal_state(""))
        self.assertEqual(chain_state.lifecycle_state(""), chain_state.RUNNING)

    def test_effective_state_works_with_existing_environment_runs_dir(self) -> None:
        with tempfile.TemporaryDirectory() as root:
            chains = os.path.join(root, "chains")
            os.makedirs(chains)
            Path(chains, "X" + chain_state.PIPELINE_SUFFIX).write_text(
                json.dumps({chain_state.STATE_FIELD: "HELD"}),
                encoding=chain_state.TEXT_ENCODING,
            )
            previous = os.environ.get(chain_state.RUNS_DIR_ENV)
            os.environ[chain_state.RUNS_DIR_ENV] = root
            try:
                self.assertEqual(chain_state.effective_state("X", chains, chain_state.RUNNING), "HELD")
            finally:
                if previous is None:
                    os.environ.pop(chain_state.RUNS_DIR_ENV, None)
                else:
                    os.environ[chain_state.RUNS_DIR_ENV] = previous


if __name__ == "__main__":
    unittest.main()
