"""Integration test: the wall-clock kill removes the worker's grandchild on Linux."""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

from agentkit.shared import procs

ROOT = Path(__file__).resolve().parents[3]
AGENT_RUN = ROOT / "bin" / "agent-run"


@unittest.skipUnless(sys.platform.startswith("linux"), "orphan identity check requires Linux psutil")
class KillPathTest(unittest.TestCase):
    """A capped worker and its grandchild are both gone and the run exits 124."""

    def setUp(self) -> None:
        """Create a temporary git repository and isolated runs directory."""
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.repo = os.path.join(self.temp.name, "repo")
        os.makedirs(self.repo)
        self.runs = os.path.join(self.temp.name, "runs")
        os.makedirs(self.runs)
        subprocess.run(["git", "init", "-q", self.repo], check=True)
        self.environment = dict(
            os.environ,
            AGENT_KIT_JAIL="off",
            AGENT_RUNS_DIR=self.runs,
            AGENT_NOTIFY="0",
            AGENT_KIT_NO_ADDENDUM="1",
            AGENT_RUN_TEST_CAP_SECONDS="1",
            AGENT_RUN_WATCHDOG_INTERVAL="0.05",
        )

    def _terminate_process(self, process: subprocess.Popen[str]) -> None:
        if process.poll() is None:
            procs.terminate_tree(process.pid, grace=0.5)
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait(timeout=5)
        for stream in (process.stdout, process.stderr):
            if stream is not None:
                stream.close()

    def _kill_pid(self, pid: int, created: float) -> None:
        if procs.is_alive(pid, created):
            procs.terminate_tree(pid, grace=0.5)

    def _wait_for_pid(self, path: str) -> int:
        deadline = time.monotonic() + 8
        while time.monotonic() < deadline:
            try:
                with open(path, encoding="utf-8") as handle:
                    text = handle.read().strip()
            except OSError:
                text = ""
            if text.isdigit():
                return int(text)
            time.sleep(0.02)
        self.fail("grandchild pid file was not written")

    def test_cap_kill_removes_grandchild(self) -> None:
        """The cap kill leaves no living process with the grandchild identity and writes .killed."""
        pid_file = os.path.join(self.temp.name, "grandchild.pid")
        command = ["/bin/sh", "-c", 'sleep 30 & echo $! > "$1"; wait', "_", pid_file]
        process = subprocess.Popen(
            [str(AGENT_RUN), "KILL-CHILD", "--minutes", "1", "--", *command],
            cwd=self.repo,
            env=self.environment,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        self.addCleanup(self._terminate_process, process)
        grandchild = self._wait_for_pid(pid_file)
        identity = procs.identity(grandchild)
        self.assertIsNotNone(identity)
        assert identity is not None
        self.addCleanup(self._kill_pid, grandchild, identity[1])
        stdout, stderr = process.communicate(timeout=15)
        self.assertEqual(process.returncode, 124, stdout + stderr)
        self.assertIn("KILL-CHILD: KILLED — wall-clock cap 1m reached", stdout)
        killed_path = os.path.join(self.repo, "build", "logs", "KILL-CHILD.killed")
        with open(killed_path, encoding="utf-8") as handle:
            self.assertIn("wall-clock cap 1m reached", handle.read())
        with open(os.path.join(self.runs, "KILL-CHILD.run.json"), encoding="utf-8") as handle:
            record = json.load(handle)
        self.assertEqual(record["status"], "killed: wall-clock cap 1m reached")
        self.assertFalse(procs.is_alive(grandchild, identity[1]))
        self.assertFalse(procs.is_alive(process.pid))


if __name__ == "__main__":
    unittest.main()
