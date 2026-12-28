"""Watchdog state machine: wall cap with ask pause, soft notice, token cap and loop detection."""

from __future__ import annotations

import re
import time
from collections.abc import Callable
from dataclasses import dataclass
from typing import Protocol

from agentkit.ports.worker import Clock, ProcessHandle

_CAPS_PATTERN = re.compile(r"cap soft=(\d+) hard=(\d+) median=(\d+) runs=(\d+)")


@dataclass(frozen=True)
class TokenCaps:
    """Soft, hard and median token limits parsed from tokencap."""

    soft: int
    hard: int
    median: int


def parse_caps(text: str) -> TokenCaps | None:
    """Parse `tokencap caps` output into limits, or None when no cap applies."""
    match = _CAPS_PATTERN.fullmatch(text)
    if match is None:
        return None
    return TokenCaps(int(match.group(1)), int(match.group(2)), int(match.group(3)))


@dataclass(frozen=True)
class WatchdogConfig:
    """Inputs and timings for one watchdog run."""

    run_id: str
    pid: int
    minutes: str
    cap_seconds: int
    watchdog_interval: float
    token_interval: int
    token_started: int
    caps: TokenCaps | None
    token_hard: bool
    model: str
    role: str
    grace: float = 2.0


class TokenProbe(Protocol):
    """Reads the run thread and live uncached token count."""

    def thread(self) -> str:
        """Return the current thread id or an empty string."""
        ...

    def live(self, thread: str, since: int) -> int | None:
        """Return uncached tokens since the run started, or None when unknown."""
        ...


class WatchdogSink(Protocol):
    """Side effects and log observations used by the watchdog."""

    def is_held(self) -> bool:
        """True while the worker waits for a PM answer."""
        ...

    def log_repeats(self) -> int | None:
        """Most frequent non-empty line in the last 200 log lines, or None."""
        ...

    def pm_note(self, message: str) -> None:
        """Append a timestamped note to the run's .pm log."""
        ...

    def inbox(self, text: str) -> None:
        """Append one note to the run's .inbox file."""
        ...

    def notify(self, message: str) -> None:
        """Send the token warning notification for run_id."""
        ...

    def killed(self, message: str) -> None:
        """Record the kill reason for the main agent-run flow."""
        ...


@dataclass
class WatchdogEnvironment:
    """Clock, worker handle and side effects used by the watchdog."""

    clock: Clock
    worker: ProcessHandle
    sink: WatchdogSink
    probe: TokenProbe
    sleep: Callable[[float], None] = time.sleep


class Watchdog:
    """State machine for wall-clock, soft notice, token and loop watchdogs."""

    def __init__(self, config: WatchdogConfig, environment: WatchdogEnvironment) -> None:
        """Initialise counters from the config and current clock."""
        self.config = config
        self.environment = environment
        self.run_started = int(environment.clock.now())
        self.deadline = self.run_started + config.cap_seconds
        self.previous_ts = self.run_started
        self.polls = 0
        self.soft_sent = False
        self.token_soft_sent = False
        self.token_hard_sent = False
        self.token_next = config.token_started
        self.token_thread = ""
        self.token_soft = config.caps.soft if config.caps is not None else None
        self.token_hard = config.caps.hard if config.caps is not None else None
        self.token_median = config.caps.median if config.caps is not None else 0

    def run(self) -> None:
        """Poll the worker until it exits or a watchdog terminates it."""
        while self.environment.worker.poll() is None:
            self.environment.sleep(self.config.watchdog_interval)
            if not self.tick():
                break

    def tick(self) -> bool:
        """Run one watchdog poll; return False when a kill was triggered."""
        self.polls += 1
        current = int(self.environment.clock.now())
        delta = current - self.previous_ts
        self.previous_ts = current
        if self.environment.sink.is_held():
            self.deadline += delta
            self.run_started += delta
            return True
        elapsed = current - self.run_started
        if (
            not self.soft_sent
            and self.config.cap_seconds >= 10
            and elapsed < self.config.cap_seconds
            and elapsed * 10 >= self.config.cap_seconds * 7
        ):
            self.environment.sink.inbox(self._soft_note(elapsed))
            self.environment.sink.pm_note("soft cap note sent")
            self.soft_sent = True
        if current >= self.deadline:
            return self._kill(f"wall-clock cap {self.config.minutes}m reached")
        token_message = self._check_token(current)
        if token_message is not None:
            return self._kill(token_message)
        if self.polls % 20 != 0:
            return True
        repeats = self.environment.sink.log_repeats()
        if repeats is not None and repeats >= 25:
            return self._kill(f"loop watchdog: one line repeated {repeats}x in the last 200 log lines")
        return True

    def _soft_note(self, elapsed: int) -> str:
        left = self.config.cap_seconds - elapsed
        if self.config.cap_seconds < 120:
            soft_text = f"about {left} s"
        else:
            left_minutes = max(left // 60, 1)
            cap_minutes = (self.config.cap_seconds + 59) // 60
            soft_text = f"about {left_minutes} min of your {cap_minutes} min cap"
        return f"PM (automatic): {soft_text} is left. Write or update your report and final verdict now, then continue."

    def _kill(self, message: str) -> bool:
        self.environment.sink.killed(message)
        self.environment.worker.terminate_tree(self.config.grace)
        return False

    def _check_token(self, current: int) -> str | None:
        if self.token_soft is None or current < self.token_next:
            return None
        self.token_next = current + self.config.token_interval
        if not self.token_thread:
            self.token_thread = self.environment.probe.thread()
        value: int | None = None
        if self.token_thread:
            value = self.environment.probe.live(self.token_thread, self.config.token_started)
        if value is None:
            return None
        if value > self.token_soft and not self.token_soft_sent:
            message = (
                f"token cap: {value} uncached > soft {self.token_soft} "
                f"(3x median {self.token_median}, {self.config.model} {self.config.role})"
            )
            self.environment.sink.pm_note(message)
            self.environment.sink.notify(message)
            self.token_soft_sent = True
        if self.token_hard is not None and value > self.token_hard:
            if self.config.token_hard:
                return (
                    f"token cap: {value} uncached > hard {self.token_hard} "
                    f"(6x median {self.token_median}, {self.config.model} {self.config.role})"
                )
            if not self.token_hard_sent:
                self.environment.sink.pm_note("token cap hard reached (soft-only mode)")
                self.token_hard_sent = True
                self.token_soft = None
        return None
