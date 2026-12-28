"""Unit tests for agentkit.supervisor.token: process-env sweep and tokencap probe."""

from __future__ import annotations

import os
import signal
import tempfile
import unittest

from agentkit.supervisor import token


class _FakeModule:
    def __init__(self, live_value: int | None = 42) -> None:
        self.live_value = live_value
        self.error: OSError | None = None

    def thread_from_log(self, path: str) -> str | None:
        return "thread-1"

    def live(self, thread: str, since: float, home: str) -> int | None:
        if self.error is not None:
            raise self.error
        return self.live_value


class TokenTest(unittest.TestCase):
    """Token environment scans, TERM/KILL sweep timing and probe wrapping."""

    def setUp(self) -> None:
        """Create a temporary fake proc root."""
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.proc_root = os.path.join(self.temp.name, "proc")
        os.makedirs(self.proc_root)

    def test_token_pids_reads_fake_proc_root(self) -> None:
        """Matching processes are found by their NUL-separated environment entries."""
        for pid, entries in (
            (123, [b"FOO=1", b"AGENT_RUN_TOKEN=abc"]),
            (456, [b"AGENT_RUN_TOKEN=xyz"]),
            (789, [b"PATH=/bin"]),
        ):
            directory = os.path.join(self.proc_root, str(pid))
            os.makedirs(directory)
            with open(os.path.join(directory, "environ"), "wb") as handle:
                handle.write(b"\0".join(entries) + b"\0")
        os.makedirs(os.path.join(self.proc_root, "notapid"))
        with open(os.path.join(self.proc_root, "notapid", "environ"), "wb") as handle:
            handle.write(b"AGENT_RUN_TOKEN=abc\0")
        self.assertEqual(token.token_pids("abc", self.proc_root), [123])
        self.assertEqual(token.token_pids("missing", self.proc_root), [])

    def test_sweep_sends_term_then_kill_after_two_seconds(self) -> None:
        """A stubborn process gets SIGTERM, waits two seconds and then SIGKILL; excluded pids stay untouched."""
        now = [0.0]
        alive = {10, 11, 12, 99}
        signals: dict[int, list[int]] = {}
        scans = [[10, 11, 99], [12]]

        def scan(_token: str, _root: str) -> list[int]:
            return scans.pop(0) if scans else []

        def signal_process(pid: int, signum: int) -> None:
            signals.setdefault(pid, []).append(signum)
            if signum == signal.SIGKILL or (signum == signal.SIGTERM and pid == 11):
                alive.discard(pid)

        def sleep(seconds: float) -> None:
            now[0] += seconds

        options = token.TokenSweepOptions(
            exclude=99,
            platform="linux",
            scan=scan,
            now=lambda: now[0],
            sleep=sleep,
            signal_process=signal_process,
            alive=lambda pid: pid in alive,
        )
        token.TokenSweep("abc", options).sweep()
        self.assertEqual(signals[10], [signal.SIGTERM, signal.SIGKILL])
        self.assertEqual(signals[11], [signal.SIGTERM, signal.SIGKILL])
        self.assertEqual(signals[12], [signal.SIGKILL])
        self.assertNotIn(99, signals)
        self.assertGreaterEqual(now[0], 2.0)
        self.assertNotIn(10, alive)
        self.assertNotIn(11, alive)
        self.assertNotIn(12, alive)

    def test_sweep_is_skipped_on_darwin(self) -> None:
        """macOS has no reliable process-environment read, so the sweep is a no-op."""
        calls: list[str] = []

        def scan(_token: str, _root: str) -> list[int]:
            calls.append("scan")
            return [10]

        options = token.TokenSweepOptions(platform="darwin", scan=scan)
        token.TokenSweep("abc", options).sweep()
        self.assertEqual(calls, [])

    def test_tokencap_probe_wraps_module(self) -> None:
        """TokencapProbe returns thread ids and integer live values, mapping errors to None."""
        module = _FakeModule()
        probe = token.TokencapProbe(module, "/log", "/home")
        self.assertEqual(probe.thread(), "thread-1")
        self.assertEqual(probe.live("thread-1", 100), 42)
        module.error = OSError("boom")
        self.assertIsNone(probe.live("thread-1", 100))
        module.error = None
        module.live_value = None
        self.assertIsNone(probe.live("thread-1", 100))


if __name__ == "__main__":
    unittest.main()
