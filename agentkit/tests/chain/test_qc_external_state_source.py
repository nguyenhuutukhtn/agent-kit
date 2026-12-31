"""QC regression for state-source consumers outside the brief's Owns."""

from __future__ import annotations

import importlib
import json
import os
import subprocess
import sys
import unittest
from pathlib import Path
from typing import Any, cast
from unittest import mock

from agentkit.shared import unwatched
from agentkit.tests.chain.state_source_fixture import (
    CODE_STAGE,
    DONE,
    JSON_SUFFIX,
    NAME_FIELD,
    PIPELINE_SUFFIX,
    READY,
    ROOT,
    RUNNING,
    RUNS_DIR_ENV,
    STAGES_FIELD,
    STATE_FIELD,
    STATUS_FIELD,
    TEXT_ENCODING,
    ChainStateDirsMixin,
    chain_registry,
)

claude_procs = importlib.import_module("claude_procs")
BIN = ROOT / "bin" / "agent-chain"


class ShellWaitConsumerTest(ChainStateDirsMixin):
    """bin/agent-chain --wait keeps legacy values and prefers a valid pipeline record."""

    def _wait(self, ident: str) -> subprocess.CompletedProcess[str]:
        env = os.environ.copy()
        env[RUNS_DIR_ENV] = self.runs
        env["AGENT_CHAIN_WAIT_REGISTER_SECONDS"] = "0"
        env["AGENT_KIT_PYTHON"] = sys.executable
        env.pop("AGENT_KIT_LIB", None)
        return subprocess.run(
            [str(BIN), "--wait", ident],
            cwd=self.repo,
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
            check=False,
        )

    def test_legacy_fixture_with_and_without_pipeline(self) -> None:
        ident = "QC-SHELL-LEGACY"
        expected = "READY (2 fix rounds)"
        record, _path = self.write_legacy(ident, root=self.repo, logs_root=self.repo)
        legacy_state = str(record[STATE_FIELD])
        result = self._wait(ident)
        self.assertEqual(result.returncode, 6, result.stderr)
        self.assertIn(f"{ident} {legacy_state}", result.stdout)

        self.write_pipeline(ident, self.pipeline_payload(ident, expected))
        result = self._wait(ident)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"{ident} {expected}", result.stdout)

        for malformed in ("{bad", json.dumps(self.pipeline_payload(ident, stages=[]))):
            self.write_pipeline(ident, malformed)
            result = self._wait(ident)
            self.assertEqual(result.returncode, 6, malformed + result.stderr)
            self.assertIn(f"{ident} {legacy_state}", result.stdout)

    def test_dead_chain_reports_stage_and_writes_only_pipeline_outcome(self) -> None:
        ident = "QC-SHELL-DEAD"
        expected = "NEEDS-PM: chain died in code"
        self.write_legacy(
            ident, root=self.repo, logs_root=self.repo, state=RUNNING, pid=99999999, pid_start="fixture-start"
        )
        self.write_pipeline(ident, self.pipeline_payload(ident, RUNNING, [self.stage_record(CODE_STAGE, RUNNING)]))
        result = self._wait(ident)
        self.assertEqual(result.returncode, 6, result.stderr)
        self.assertIn(f"{ident} {expected}", result.stdout)
        pipeline = json.loads(Path(self.chains, ident + PIPELINE_SUFFIX).read_text(encoding=TEXT_ENCODING))
        self.assertEqual(pipeline[STATE_FIELD], expected)
        self.assertEqual(pipeline["reason"], expected)
        stage = next(item for item in pipeline[STAGES_FIELD] if item[NAME_FIELD] == CODE_STAGE)
        self.assertEqual((stage[STATUS_FIELD], stage["edge"]), ("fail", "chain-died"))
        raw = json.loads(Path(self.chains, ident + JSON_SUFFIX).read_text(encoding=TEXT_ENCODING))
        self.assertEqual(raw[STATE_FIELD], DONE)
        self.assertNotIn("reason", raw)
        self.assertNotIn(chain_registry.chain_state.VERDICT_FIELD, raw)


class UnwatchedConsumerTest(ChainStateDirsMixin):
    """unwatched_message recognizes legacy, pipeline and dead chain states."""

    def setUp(self) -> None:
        super().setUp()
        self._cwd = os.getcwd()
        self.addCleanup(os.chdir, self._cwd)

        def no_processes() -> dict[str, Any]:
            return {}

        def fake_git(path: str, *args: str) -> str:
            return self.repo

        patchers: list[Any] = [
            mock.patch.object(chain_registry, "DIRECTORY", self.chains),
            mock.patch.object(claude_procs, "_processes", no_processes),
            mock.patch.object(unwatched, "_git", fake_git),
        ]
        for patcher in patchers:
            patcher.start()
            self.addCleanup(patcher.stop)
        self._unwatched = cast(Any, unwatched)

    def test_legacy_pipeline_override_and_dead_chain(self) -> None:
        ident = "QC-UNWATCHED"
        dead_ident = "QC-UNWATCHED-DEAD"
        self.write_legacy(ident, root=self.repo, logs_root=self.repo)
        message = self._unwatched.unwatched_message(self.repo)
        assert message is not None
        self.assertIn(f"{ident} (NEEDS-PM: BLOCK after 1 fix rounds)", message)

        self.write_pipeline(ident, self.pipeline_payload(ident, f"{READY} (1 fix round)"))
        self.assertIsNone(self._unwatched.unwatched_message(self.repo))

        self.write_pipeline(ident, "{bad")
        message = self._unwatched.unwatched_message(self.repo)
        assert message is not None
        self.assertIn(f"{ident} (NEEDS-PM: BLOCK after 1 fix rounds)", message)

        Path(self.chains, ident + JSON_SUFFIX).unlink()
        Path(self.chains, ident + PIPELINE_SUFFIX).unlink()
        self.write_legacy(
            dead_ident, root=self.repo, logs_root=self.repo, state=RUNNING, pid=99999999, pid_start="fixture-start"
        )
        self.write_pipeline(
            dead_ident,
            self.pipeline_payload(dead_ident, RUNNING, [self.stage_record("verify", RUNNING)]),
        )
        message = self._unwatched.unwatched_message(self.repo)
        assert message is not None
        self.assertIn(f"{dead_ident} (NEEDS-PM: chain died in verify)", message)


if __name__ == "__main__":
    unittest.main()
