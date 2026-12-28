"""Unit tests for agentkit.supervisor.watchdog using a fake clock and fake runner."""

from __future__ import annotations

import dataclasses
import unittest

from agentkit.supervisor import watchdog
from agentkit.tests.worker_fakes import FakeClock, FakeProcessHandle, FakeRunner


class _FakeSink:
    def __init__(self) -> None:
        self.held = False
        self.repeats: int | None = None
        self.notes: list[str] = []
        self.inbox_notes: list[str] = []
        self.notifications: list[str] = []
        self.killed_messages: list[str] = []
        self.log_checks = 0

    def is_held(self) -> bool:
        return self.held

    def log_repeats(self) -> int | None:
        self.log_checks += 1
        return self.repeats

    def pm_note(self, message: str) -> None:
        self.notes.append(message)

    def inbox(self, text: str) -> None:
        self.inbox_notes.append(text)

    def notify(self, message: str) -> None:
        self.notifications.append(message)

    def killed(self, message: str) -> None:
        self.killed_messages.append(message)


class _FakeProbe:
    def __init__(self) -> None:
        self.live_values: list[int | None] = []
        self.thread_calls = 0
        self.live_calls: list[tuple[str, int]] = []

    def thread(self) -> str:
        self.thread_calls += 1
        return "thread-1"

    def live(self, thread: str, since: int) -> int | None:
        self.live_calls.append((thread, since))
        return self.live_values.pop(0) if self.live_values else None


class WatchdogTest(unittest.TestCase):
    """Thresholds, pause handling, soft notices, token caps and loop detection."""

    def _build(
        self, **overrides: object
    ) -> tuple[watchdog.Watchdog, _FakeSink, _FakeProbe, FakeProcessHandle, FakeClock]:
        runner = FakeRunner()
        handle = runner.start(["worker"], env={})
        clock = FakeClock(1000.0)
        sink = _FakeSink()
        probe = _FakeProbe()
        config = watchdog.WatchdogConfig(
            run_id="W",
            pid=handle.pid,
            minutes="1",
            cap_seconds=10,
            watchdog_interval=1.0,
            token_interval=30,
            token_started=1000,
            caps=None,
            token_hard=False,
            model="m",
            role="coding",
            grace=0.1,
        )
        config = dataclasses.replace(config, **overrides)
        environment = watchdog.WatchdogEnvironment(clock=clock, worker=handle, sink=sink, probe=probe)
        return watchdog.Watchdog(config, environment), sink, probe, handle, clock

    def test_soft_notice_and_wall_cap_kill(self) -> None:
        """Soft notice fires at 70% of the cap once, then the wall cap kills the tree."""
        instance, sink, _probe, handle, clock = self._build()
        for step in range(1, 7):
            clock.t = 1000.0 + step
            self.assertTrue(instance.tick())
        self.assertEqual(sink.inbox_notes, [])
        self.assertEqual(sink.notes, [])
        clock.t = 1007.0
        self.assertTrue(instance.tick())
        self.assertEqual(
            sink.inbox_notes,
            ["PM (automatic): about 3 s is left. Write or update your report and final verdict now, then continue."],
        )
        self.assertEqual(sink.notes, ["soft cap note sent"])
        clock.t = 1008.0
        self.assertTrue(instance.tick())
        self.assertEqual(len(sink.inbox_notes), 1)
        for step in (9, 10):
            clock.t = 1000.0 + step
            result = instance.tick()
        self.assertFalse(result)
        self.assertEqual(sink.killed_messages, ["wall-clock cap 1m reached"])
        self.assertTrue(handle.terminated)
        self.assertEqual(handle.termination_grace, 0.1)

    def test_soft_notice_long_cap_text(self) -> None:
        """Caps at least two minutes report minutes left and the rounded cap."""
        instance, sink, _probe, _handle, clock = self._build(minutes="3", cap_seconds=180)
        clock.t = 1126.0
        self.assertTrue(instance.tick())
        self.assertEqual(
            sink.inbox_notes,
            [
                "PM (automatic): about 1 min of your 3 min cap is left. "
                "Write or update your report and final verdict now, then continue."
            ],
        )

    def test_ask_pause_extends_deadline_and_elapsed(self) -> None:
        """An unanswered question pauses both the elapsed clock and the deadline."""
        instance, sink, _probe, handle, clock = self._build()
        sink.held = True
        for step in range(1, 6):
            clock.t = 1000.0 + step
            self.assertTrue(instance.tick())
        self.assertEqual(sink.inbox_notes, [])
        self.assertEqual(sink.killed_messages, [])
        sink.held = False
        for step in range(6, 13):
            clock.t = 1000.0 + step
            self.assertTrue(instance.tick())
        self.assertEqual(len(sink.inbox_notes), 1)
        self.assertEqual(sink.killed_messages, [])
        clock.t = 1015.0
        self.assertFalse(instance.tick())
        self.assertEqual(sink.killed_messages, ["wall-clock cap 1m reached"])
        self.assertTrue(handle.terminated)

    def test_zero_cap_kills_without_soft_notice(self) -> None:
        """A zero-second cap kills on the first poll and never sends a soft note."""
        instance, sink, _probe, handle, clock = self._build(minutes="0", cap_seconds=0)
        clock.t = 1001.0
        self.assertFalse(instance.tick())
        self.assertEqual(sink.inbox_notes, [])
        self.assertEqual(sink.killed_messages, ["wall-clock cap 0m reached"])
        self.assertTrue(handle.terminated)

    def test_token_soft_and_soft_only_hard_notice(self) -> None:
        """Token caps warn at soft, report soft-only hard once, then stop probing."""
        caps = watchdog.TokenCaps(soft=10500, hard=21000, median=3500)
        instance, sink, probe, handle, clock = self._build(
            cap_seconds=6000,
            minutes="100",
            caps=caps,
            token_hard=False,
            token_interval=1,
        )
        probe.live_values = [10501, 22000]
        clock.t = 1001.0
        self.assertTrue(instance.tick())
        soft_message = "token cap: 10501 uncached > soft 10500 (3x median 3500, m coding)"
        self.assertEqual(sink.notes, [soft_message])
        self.assertEqual(sink.notifications, [soft_message])
        clock.t = 1002.0
        self.assertTrue(instance.tick())
        self.assertEqual(sink.notes, [soft_message, "token cap hard reached (soft-only mode)"])
        calls = len(probe.live_calls)
        clock.t = 1003.0
        self.assertTrue(instance.tick())
        self.assertEqual(len(probe.live_calls), calls)
        self.assertEqual(probe.thread_calls, 1)
        self.assertFalse(handle.terminated)

    def test_token_hard_kills(self) -> None:
        """A hard token cap in hard mode kills with the 6x median message."""
        caps = watchdog.TokenCaps(soft=10500, hard=21000, median=3500)
        instance, sink, probe, handle, clock = self._build(
            cap_seconds=6000,
            minutes="100",
            caps=caps,
            token_hard=True,
            token_interval=1,
        )
        probe.live_values = [22000]
        clock.t = 1001.0
        self.assertFalse(instance.tick())
        self.assertEqual(
            sink.killed_messages,
            ["token cap: 22000 uncached > hard 21000 (6x median 3500, m coding)"],
        )
        self.assertTrue(handle.terminated)

    def test_no_caps_never_probes_token_limit(self) -> None:
        """Without parsed caps token values cannot kill the run."""
        instance, sink, probe, handle, clock = self._build(cap_seconds=6000, minutes="100", caps=None)
        probe.live_values = [999999]
        clock.t = 1001.0
        self.assertTrue(instance.tick())
        self.assertEqual(sink.killed_messages, [])
        self.assertEqual(probe.thread_calls, 0)
        self.assertFalse(handle.terminated)

    def test_loop_detector_checks_every_twenty_polls(self) -> None:
        """The repeat count is read every 20 polls and kills at 25 repeated lines."""
        instance, sink, _probe, handle, clock = self._build(minutes="1000", cap_seconds=100000)
        sink.repeats = 24
        for step in range(1, 21):
            clock.t = 1000.0 + step
            self.assertTrue(instance.tick())
        self.assertEqual(sink.log_checks, 1)
        self.assertEqual(sink.killed_messages, [])
        sink.repeats = 25
        for step in range(21, 40):
            clock.t = 1000.0 + step
            self.assertTrue(instance.tick())
        self.assertEqual(sink.log_checks, 1)
        clock.t = 1040.0
        self.assertFalse(instance.tick())
        self.assertEqual(sink.log_checks, 2)
        self.assertEqual(sink.killed_messages, ["loop watchdog: one line repeated 25x in the last 200 log lines"])
        self.assertTrue(handle.terminated)

    def test_parse_caps(self) -> None:
        """Only the exact tokencap caps line yields limits."""
        caps = watchdog.parse_caps("cap soft=10500 hard=21000 median=3500 runs=6")
        self.assertEqual(caps, watchdog.TokenCaps(soft=10500, hard=21000, median=3500))
        self.assertIsNone(watchdog.parse_caps("cap none runs=4"))
        self.assertIsNone(watchdog.parse_caps("other"))


if __name__ == "__main__":
    unittest.main()
