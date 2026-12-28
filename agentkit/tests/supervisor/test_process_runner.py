"""Unit tests for the supervising ProcessRunner start handle in SubprocessRunner and FakeRunner."""

from __future__ import annotations

import os
import sys
import tempfile
import time
import unittest

from agentkit.adapters.local import SubprocessRunner
from agentkit.shared import procs
from agentkit.tests.worker_fakes import FakeRunner


class ProcessRunnerStartTest(unittest.TestCase):
    """Wait timeouts, tree kills and already-exited children."""

    def setUp(self) -> None:
        """Prepare a temporary directory and the child environment."""
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.env = dict(os.environ)

    def _wait_for_pid_file(self, path: str) -> int:
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            try:
                with open(path, encoding="utf-8") as handle:
                    text = handle.read().strip()
            except OSError:
                text = ""
            if text.isdigit():
                return int(text)
            time.sleep(0.01)
        self.fail("grandchild pid file was not written")

    def test_wait_timeout_and_terminate(self) -> None:
        """wait(timeout) returns None while the child runs; terminate_tree stops it with 143."""
        runner = SubprocessRunner("test")
        handle = runner.start([sys.executable, "-c", "import time; time.sleep(30)"], env=self.env)
        self.addCleanup(handle.terminate_tree, 0.5)
        self.assertIsNone(handle.poll())
        self.assertIsNone(handle.wait(timeout=0.05))
        handle.terminate_tree(grace=1.0)
        self.assertEqual(handle.wait(timeout=5), 143)
        self.assertEqual(handle.poll(), 143)
        self.assertFalse(procs.is_alive(handle.pid))

    def test_tree_kill_removes_grandchild(self) -> None:
        """Terminating the worker tree kills a grandchild and honours new_session."""
        runner = SubprocessRunner("test")
        pid_file = os.path.join(self.temp.name, "grandchild.pid")
        script = (
            "import subprocess, sys, time\n"
            "child = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(30)'])\n"
            "with open(sys.argv[1], 'w', encoding='utf-8') as handle:\n"
            "    handle.write(str(child.pid))\n"
            "time.sleep(30)\n"
        )
        handle = runner.start([sys.executable, "-c", script, pid_file], env=self.env, new_session=True)
        self.addCleanup(handle.terminate_tree, 0.5)
        self.assertTrue(handle.new_session)
        grandchild = self._wait_for_pid_file(pid_file)
        self.assertEqual(os.getsid(handle.pid), handle.pid)
        grand_identity = procs.identity(grandchild)
        self.assertIsNotNone(grand_identity)
        assert grand_identity is not None
        self.assertTrue(procs.is_alive(grandchild, grand_identity[1]))
        handle.terminate_tree(grace=2.0)
        self.assertIsNotNone(handle.wait(timeout=5))
        self.assertFalse(procs.is_alive(grandchild, grand_identity[1]))
        self.assertFalse(procs.is_alive(handle.pid))

    def test_already_exited_child_is_safe(self) -> None:
        """A finished child reports its code and terminate_tree is a no-op."""
        runner = SubprocessRunner("test")
        handle = runner.start([sys.executable, "-c", "pass"], env=self.env)
        self.assertEqual(handle.wait(timeout=5), 0)
        self.assertEqual(handle.poll(), 0)
        handle.terminate_tree(grace=0.1)
        self.assertEqual(handle.wait(timeout=0.1), 0)
        self.assertFalse(procs.is_alive(handle.pid))

    def test_fake_runner_implements_start(self) -> None:
        """FakeRunner.start records the command, env-independent new_session flag and handle state."""
        runner = FakeRunner()
        handle = runner.start(["worker"], env={"A": "b"}, new_session=True)
        self.assertEqual(runner.started, [handle])
        self.assertTrue(handle.new_session)
        self.assertEqual(handle.poll(), None)
        self.assertEqual(handle.wait(timeout=1.0), None)
        handle.terminate_tree(grace=0.25)
        self.assertTrue(handle.terminated)
        self.assertEqual(handle.termination_grace, 0.25)
        self.assertEqual(handle.poll(), 143)
        other = runner.start(["worker"], env={})
        other.finish(7)
        self.assertEqual(other.poll(), 7)
        self.assertEqual(other.wait(timeout=1.0), 7)


if __name__ == "__main__":
    unittest.main()
