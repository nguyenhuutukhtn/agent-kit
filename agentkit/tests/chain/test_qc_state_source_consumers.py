"""QC regression: chain-state consumers outside the state-source owns keep working."""

from __future__ import annotations

import json
import os
import unittest
from typing import Any, cast
from unittest import mock

from agentkit.cli import check_detach
from agentkit.snapshot import io as snapshot_io
from agentkit.tests.chain.state_source_fixture import (
    JSON_SUFFIX,
    READY,
    RUNNING,
    RUNS_DIR_ENV,
    STATE_FIELD,
    ChainStateDirsMixin,
    chain_registry,
)


class ConsumersTest(ChainStateDirsMixin):
    """check_detach and snapshot readers follow pipeline precedence and legacy fallback."""

    def setUp(self) -> None:
        super().setUp()
        for patcher in (
            mock.patch.object(chain_registry, "DIRECTORY", self.chains),
            mock.patch.object(snapshot_io, "RUNS", self.runs),
            mock.patch.dict(os.environ, {RUNS_DIR_ENV: self.runs}),
        ):
            patcher.start()
            self.addCleanup(patcher.stop)

    def _snapshot_state(self, ident: str) -> str | None:
        loaded, _skipped = snapshot_io.records("chains", JSON_SUFFIX, chain=True)
        match = [record for record in loaded if record.get("id") == ident]
        self.assertEqual(len(match), 1)
        return cast(str | None, match[0].get(STATE_FIELD))

    def test_legacy_fixture_reads_through_both_consumers(self) -> None:
        ident = "QC-LEGACY"
        record, _path = self.write_legacy(ident)
        self.assertEqual(cast(Any, check_detach)._chain_state(ident), record[STATE_FIELD])
        self.assertEqual(self._snapshot_state(ident), record[STATE_FIELD])
        known = {ident: {STATE_FIELD: "pass", "finished": cast(Any, check_detach)._now()}}
        self.assertFalse(cast(Any, check_detach)._to_chain(ident, known, cast(Any, check_detach)._iso(0)))

    def test_valid_pipeline_wins_and_bad_pipeline_falls_back(self) -> None:
        ident = "QC-CONFLICT"
        expected = f"{READY} (2 fix rounds)"
        record, _path = self.write_legacy(ident)
        self.write_pipeline(ident, self.pipeline_payload(ident, expected))
        self.assertEqual(cast(Any, check_detach)._chain_state(ident), expected)
        self.assertEqual(self._snapshot_state(ident), expected)
        for malformed in ("{bad", json.dumps(self.pipeline_payload(ident, stages=[])), "[]"):
            self.write_pipeline(ident, malformed)
            self.assertEqual(cast(Any, check_detach)._chain_state(ident), record[STATE_FIELD], malformed)
            self.assertEqual(self._snapshot_state(ident), record[STATE_FIELD], malformed)

    def test_pipeline_running_state_marks_chain_unfinished_for_check_detach(self) -> None:
        ident = "QC-RUNNING"
        self.write_legacy(ident)
        self.write_pipeline(ident, self.pipeline_payload(ident, RUNNING))
        known = {ident: {STATE_FIELD: "pass", "finished": cast(Any, check_detach)._now()}}
        self.assertTrue(cast(Any, check_detach)._to_chain(ident, known, cast(Any, check_detach)._iso(0)))
        self.assertEqual(cast(Any, check_detach)._chain_state(ident), RUNNING)
        self.assertEqual(self._snapshot_state(ident), RUNNING)


if __name__ == "__main__":
    unittest.main()
