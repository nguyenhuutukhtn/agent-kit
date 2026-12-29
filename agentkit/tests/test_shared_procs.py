"""Unit tests for agentkit.shared.procs: identity, liveness, zombie state and cwd."""

from __future__ import annotations

import os
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

import psutil

from agentkit.shared import procs


class SharedProcsTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)

    def _child(self, cwd: str | None = None) -> subprocess.Popen[str]:
        child = subprocess.Popen(
            [sys.executable, "-c", "import time; time.sleep(30)"],
            cwd=cwd,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            text=True,
        )
        self.addCleanup(self._stop, child)
        return child

    def _stop(self, child: subprocess.Popen[str]) -> None:
        if child.poll() is None:
            child.kill()
        child.wait(timeout=10)

    def test_liveness_identity_and_pid_reuse(self) -> None:
        child = self._child()
        started = procs.create_time(child.pid)
        self.assertIsNotNone(started)
        assert started is not None
        self.assertEqual(procs.identity(child.pid), (child.pid, started))
        self.assertTrue(procs.is_alive(child.pid))
        self.assertTrue(procs.is_alive(child.pid, started))
        self.assertFalse(procs.is_alive(child.pid, started + 1.0))
        self.assertFalse(procs.is_zombie(child.pid))
        self._stop(child)
        self.assertFalse(procs.is_alive(child.pid))
        self.assertFalse(procs.is_alive(child.pid, started))
        self.assertIsNone(procs.create_time(child.pid))
        self.assertIsNone(procs.identity(child.pid))

    def test_zombie_is_not_alive(self) -> None:
        child = subprocess.Popen(
            [sys.executable, "-c", "pass"],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            text=True,
        )
        try:
            deadline = time.monotonic() + 10
            while not procs.is_zombie(child.pid) and time.monotonic() < deadline:
                time.sleep(0.01)
            self.assertTrue(procs.is_zombie(child.pid))
            self.assertFalse(procs.is_alive(child.pid))
        finally:
            child.wait(timeout=10)

    def test_cwd_and_unreadable_mapping(self) -> None:
        directory = os.path.join(self.tmp.name, "work")
        os.makedirs(directory)
        child = self._child(cwd=directory)
        expected = os.path.realpath(directory)
        deadline = time.monotonic() + 5
        while procs.cwd(child.pid) != expected and time.monotonic() < deadline:
            time.sleep(0.01)
        self.assertEqual(procs.cwd(child.pid), expected)
        self._stop(child)
        self.assertIsNone(procs.cwd(child.pid))
        with mock.patch.object(procs.psutil, "Process") as process:
            process.return_value.cwd.side_effect = psutil.AccessDenied(123)
            self.assertIsNone(procs.cwd(123))

    def test_signal_tree_signals_root_before_child(self) -> None:
        marker = os.path.join(self.tmp.name, "finished")
        script = os.path.join(self.tmp.name, "worker.sh")
        with open(script, "w", encoding="utf-8") as handle:
            handle.write('sleep 30\nprintf finished > "$1"\nexit 0\n')
        root = subprocess.Popen(
            ["/bin/sh", script, marker],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            text=True,
        )
        self.addCleanup(self._stop, root)
        self.addCleanup(procs.terminate_tree, root.pid, grace=0.5)
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline and not procs.tree(root.pid):
            time.sleep(0.01)
        children = [(pid, procs.identity(pid)) for pid in procs.tree(root.pid)]
        self.assertTrue(children, "worker did not start its sleep child")
        self.assertTrue(procs.signal_tree(root.pid))
        self.assertEqual(root.wait(timeout=5), -signal.SIGTERM)
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline and any(
            expected is not None and procs.is_alive(pid, expected[1]) for pid, expected in children
        ):
            time.sleep(0.01)
        for pid, expected in children:
            assert expected is not None
            self.assertFalse(procs.is_alive(pid, expected[1]))
        self.assertFalse(os.path.exists(marker))

    def test_children_tree_and_terminate_tree(self) -> None:
        """children/tree expose descendants; terminate_tree removes a grandchild too."""
        child_script = os.path.join(self.tmp.name, "child.py")
        root_script = os.path.join(self.tmp.name, "root.py")
        pid_file = os.path.join(self.tmp.name, "grandchild.pid")
        with open(child_script, "w", encoding="utf-8") as handle:
            handle.write(
                "import subprocess, sys, time\n"
                "grand = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(30)'])\n"
                "with open(sys.argv[1], 'w', encoding='utf-8') as output:\n"
                "    output.write(str(grand.pid))\n"
                "time.sleep(30)\n"
            )
        with open(root_script, "w", encoding="utf-8") as handle:
            handle.write(
                "import subprocess, sys, time\n"
                "subprocess.Popen([sys.executable, sys.argv[1], sys.argv[2]])\n"
                "time.sleep(30)\n"
            )
        root = subprocess.Popen(
            [sys.executable, root_script, child_script, pid_file],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
            text=True,
        )
        self.addCleanup(self._stop, root)
        self.addCleanup(procs.terminate_tree, root.pid, grace=0.5)
        deadline = time.monotonic() + 5
        grandchild = 0
        while time.monotonic() < deadline and not grandchild:
            try:
                with open(pid_file, encoding="utf-8") as handle:
                    text = handle.read().strip()
            except OSError:
                text = ""
            if text.isdigit():
                grandchild = int(text)
            else:
                time.sleep(0.01)
        self.assertNotEqual(grandchild, 0, "grandchild pid was not recorded")
        grand_identity = procs.identity(grandchild)
        self.assertIsNotNone(grand_identity)
        assert grand_identity is not None
        child_pids = procs.children(root.pid)
        self.assertEqual(len(child_pids), 1)
        child_pid = child_pids[0]
        self.assertIn(grandchild, procs.children(child_pid))
        self.assertIn(grandchild, procs.tree(root.pid))
        self.assertIn(child_pid, procs.tree(root.pid))
        procs.terminate_tree(root.pid, grace=2.0)
        root.wait(timeout=5)
        self.assertFalse(procs.is_alive(grandchild, grand_identity[1]))
        self.assertFalse(procs.is_alive(root.pid))
        self.assertEqual(procs.tree(root.pid), [])
        self.assertEqual(procs.children(99999999), [])


if __name__ == "__main__":
    unittest.main()
