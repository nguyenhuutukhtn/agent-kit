"""Unit tests for agentkit.shared.lock: flock exclusion, timeout, release and safe opens."""

from __future__ import annotations

import errno
import fcntl
import os
import subprocess
import sys
import tempfile
import time
import unittest

from agentkit.shared import lock

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))


def _child_env() -> dict[str, str]:
    env = dict(os.environ)
    env["PYTHONPATH"] = ROOT + os.pathsep + env.get("PYTHONPATH", "")
    return env


class SharedLockTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.path = os.path.join(self.tmp.name, "record.lock")

    def _stop(self, child: subprocess.Popen[str]) -> None:
        if child.poll() is None:
            child.kill()
        child.wait(timeout=10)
        for stream in (child.stdin, child.stdout):
            if stream is not None:
                stream.close()

    def test_excludes_across_processes(self) -> None:
        code = (
            "import sys\n"
            "from agentkit.shared.lock import locked\n"
            "with locked(sys.argv[1]):\n"
            "    print('locked', flush=True)\n"
            "    sys.stdin.readline()\n"
        )
        child = subprocess.Popen(
            [sys.executable, "-c", code, self.path],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            text=True,
            env=_child_env(),
        )
        self.addCleanup(self._stop, child)
        assert child.stdout is not None and child.stdin is not None
        self.assertEqual(child.stdout.readline().strip(), "locked")
        probe = lock.open_lock(self.path)
        try:
            self.assertFalse(lock.try_acquire(probe))
        finally:
            os.close(probe)
        with self.assertRaises(lock.LockTimeoutError), lock.locked(self.path, timeout=0.1):
            pass
        child.stdin.write("\n")
        child.stdin.flush()
        self.assertEqual(child.wait(timeout=10), 0)
        with lock.locked(self.path, timeout=1) as fd:
            self.assertGreaterEqual(fd, 0)

    def test_timeout_raises(self) -> None:
        holder = lock.open_lock(self.path)
        try:
            lock.acquire(holder)
            started = time.monotonic()
            with self.assertRaises(lock.LockTimeoutError), lock.locked(self.path, timeout=0.15):
                pass
            self.assertGreaterEqual(time.monotonic() - started, 0.1)
        finally:
            os.close(holder)

    def test_release_on_exception(self) -> None:
        with self.assertRaises(RuntimeError), lock.locked(self.path):
            raise RuntimeError("boom")
        with lock.locked(self.path, timeout=1):
            pass

    def test_waiter_does_not_truncate_holder_label(self) -> None:
        with open(self.path, "w", encoding="utf-8") as handle:
            handle.write("holder 123\n")
        holder = lock.open_lock(self.path, mode=0o600, readwrite=True)
        try:
            lock.acquire(holder)
            with (
                self.assertRaises(lock.LockTimeoutError),
                lock.locked(self.path, mode=0o600, readwrite=True, timeout=0.05),
            ):
                pass
            with open(self.path, encoding="utf-8") as handle:
                self.assertEqual(handle.read(), "holder 123\n")
        finally:
            os.close(holder)

    def test_symlink_lock_path_refused(self) -> None:
        target = os.path.join(self.tmp.name, "target")
        with open(target, "w", encoding="utf-8") as handle:
            handle.write("keep\n")
        os.symlink(target, self.path)
        with self.assertRaises(OSError) as caught, lock.locked(self.path):
            pass
        self.assertEqual(caught.exception.errno, errno.ELOOP)
        with open(target, encoding="utf-8") as handle:
            self.assertEqual(handle.read(), "keep\n")

    def test_legacy_fcntl_holder_excludes_helper_waiter(self) -> None:
        fd = os.open(self.path, os.O_RDWR | os.O_CREAT, 0o600)
        self.addCleanup(os.close, fd)
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        probe = lock.open_lock(self.path)
        try:
            self.assertFalse(lock.try_acquire(probe))
        finally:
            os.close(probe)
        with self.assertRaises(lock.LockTimeoutError), lock.locked(self.path, timeout=0.1):
            pass


if __name__ == "__main__":
    unittest.main()
