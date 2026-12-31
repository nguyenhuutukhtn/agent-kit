"""QC regression: bin/agent-wait follows pipeline-first state with legacy fallback."""

from __future__ import annotations

import os
import subprocess
import sys
import unittest

from agentkit.tests.chain.state_source_fixture import (
    READY,
    ROOT,
    RUNS_DIR_ENV,
    STATE_FIELD,
    ChainStateDirsMixin,
)

BIN = ROOT / "bin" / "agent-wait"


class AgentWaitConsumerTest(ChainStateDirsMixin):
    """bin/agent-wait reports the same values as before and prefers a valid pipeline."""

    def _wait(self, ident: str) -> subprocess.CompletedProcess[str]:
        env = os.environ.copy()
        env[RUNS_DIR_ENV] = self.runs
        env["AGENT_CHAIN_WAIT_REGISTER_SECONDS"] = "0"
        env["AGENT_WAIT_REGISTER_SECONDS"] = "0"
        env["AGENT_WAIT_POLL_SECONDS"] = "0.01"
        env["AGENT_KIT_PYTHON"] = sys.executable
        env.pop("AGENT_KIT_LIB", None)
        return subprocess.run(
            [str(BIN), ident],
            cwd=self.repo,
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
            check=False,
        )

    def test_legacy_pipeline_override_and_fallback(self) -> None:
        ident = "QC-AGENT-WAIT"
        record, _path = self.write_legacy(ident, root=self.repo, logs_root=self.repo)
        legacy_state = str(record[STATE_FIELD])
        result = self._wait(ident)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), f"{ident} {legacy_state}")

        expected = f"{READY} (2 fix rounds)"
        self.write_pipeline(ident, self.pipeline_payload(ident, expected))
        result = self._wait(ident)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout.strip(), f"{ident} {expected}")

        for malformed in ("{bad", "[]", "{}"):
            self.write_pipeline(ident, malformed)
            result = self._wait(ident)
            self.assertEqual(result.returncode, 0, malformed + result.stderr)
            self.assertEqual(result.stdout.strip(), f"{ident} {legacy_state}", malformed)


if __name__ == "__main__":
    unittest.main()
