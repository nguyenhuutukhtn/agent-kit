"""Tests for the agent-kit orient runs section (live and dead-without-result runs)."""

import io
import json
import os
import tempfile
import time
import unittest
from contextlib import redirect_stdout
from unittest import mock

from agentkit.snapshot import compat, orient_runs
from agentkit.snapshot import io as snapshot_io


class OrientRunsTest(unittest.TestCase):
    """Orient runs section selection, reset marker and hidden-empty case."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.runs = self.tmp.name
        self.logs = os.path.join(self.runs, "logs")
        os.makedirs(self.logs)

    def _write(self, ident: str, record: dict[str, object], log_age: float = 0) -> dict[str, object]:
        path = os.path.join(self.runs, ident + ".run.json")
        with open(path, "w", encoding="utf-8") as handle:
            json.dump(record, handle)
        log = os.path.join(self.logs, ident + ".log")
        with open(log, "w", encoding="utf-8") as handle:
            handle.write("line\n")
        stamp = time.time() - log_age
        os.utime(log, (stamp, stamp))
        return record

    def _base(self, ident: str, **fields: object) -> dict[str, object]:
        record: dict[str, object] = {
            "id": ident,
            "agent": "codex",
            "launcher": "agent-codex",
            "cwd": self.runs,
            "log": os.path.join(self.logs, ident + ".log"),
            "status": "running",
        }
        record.update(fields)
        return record

    def test_section_lists_live_and_dead_only_with_reset_mark(self):
        live_detached = self._write("LIVE-D", self._base("LIVE-D", pid=os.getpid(), attached=False), log_age=5)
        live_attached = self._write("LIVE-A", self._base("LIVE-A", pid=os.getpid(), attached=True), log_age=65)
        dead = self._write("DEAD", self._base("DEAD", pid=999999999, runner=999999999, attached=False), log_age=120)
        self._write("DONE", self._base("DONE", status="exit 0"))
        with (
            mock.patch.dict(os.environ, {"AGENT_RUNS_DIR": self.runs}),
            mock.patch.object(snapshot_io, "RUNS", self.runs),
        ):
            self.assertEqual(
                snapshot_io.records("", ".run.json")[0][0]["id"] in ("DEAD", "DONE", "LIVE-A", "LIVE-D"), True
            )
            now = time.time()
            lines = orient_runs.runs_lines([live_detached, live_attached, dead], now=now)
            self.assertEqual(len(lines), 3)
            self.assertIn("DEAD agent-codex stale log idle", lines[0])
            self.assertIn("LIVE-A agent-codex running log idle 1m dies on reset", lines[1])
            self.assertIn("LIVE-D agent-codex running log idle", lines[2])
            self.assertNotIn("dies on reset", lines[2])
            out = io.StringIO()
            with redirect_stdout(out):
                self.assertEqual(orient_runs.main(), 0)
            text = out.getvalue()
            self.assertTrue(text.startswith("== runs ==\n"))
            self.assertIn("DEAD", text)
            self.assertIn("LIVE-A agent-codex running", text)
            self.assertNotIn("DONE", text)
            self.assertEqual(compat.runstatus.wait_state(dead), "stale")

    def test_section_hidden_when_no_live_or_dead_runs(self):
        self._write("DONE", self._base("DONE", status="exit 0"))
        with (
            mock.patch.dict(os.environ, {"AGENT_RUNS_DIR": self.runs}),
            mock.patch.object(snapshot_io, "RUNS", self.runs),
        ):
            self.assertEqual(orient_runs.section(), "")
            out = io.StringIO()
            with redirect_stdout(out):
                self.assertEqual(orient_runs.main(), 0)
            self.assertEqual(out.getvalue(), "")


if __name__ == "__main__":
    unittest.main()
