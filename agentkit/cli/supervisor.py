"""Internal helper CLI used by bin/agent-run while bash keeps the top-level flow."""

from __future__ import annotations

import os
import re
import shutil
import stat
import sys
import time
from collections.abc import Callable, Sequence
from dataclasses import dataclass
from typing import Protocol

USAGE = "usage: python3 -I agentkit/cli/supervisor.py <subcommand> ..."


class _Clock(Protocol):
    def now(self) -> float: ...

    def stamp(self) -> str: ...


class _Runner(Protocol):
    def spawn(self, argv: Sequence[str], *, env: dict[str, str]) -> None: ...


class _Probe(Protocol):
    def thread(self) -> str: ...

    def live(self, thread: str, since: int) -> int | None: ...


@dataclass
class _SinkSettings:
    run_id: str
    clock: _Clock
    script_root: str
    runner: _Runner
    environment: dict[str, str]
    killed_temp: str


class _WatchdogSink:
    """Side effects and log observations for the watchdog CLI process."""

    def __init__(self, settings: _SinkSettings) -> None:
        self.settings = settings

    def is_held(self) -> bool:
        from agentkit.supervisor import logs

        return logs.is_held(9, self.settings.run_id)

    def log_repeats(self) -> int | None:
        from agentkit.supervisor import logs

        return logs.repeat_count(9, f"{self.settings.run_id}.log")

    def pm_note(self, message: str) -> None:
        from agentkit.supervisor import logs

        logs.safe_append(9, f"{self.settings.run_id}.pm", f"{self.settings.clock.stamp()} {message}")

    def inbox(self, text: str) -> None:
        from agentkit.supervisor import logs

        logs.safe_append(9, f"{self.settings.run_id}.inbox", text)

    def notify(self, message: str) -> None:
        notifier = os.path.join(self.settings.script_root, "bin", "agent-notify")
        if not os.access(notifier, os.X_OK):
            notifier = shutil.which("agent-notify", path=self.settings.environment.get("PATH")) or ""
        if notifier:
            self.settings.runner.spawn(
                [notifier, self.settings.run_id, message, "--level", "warn"], env=self.settings.environment
            )

    def killed(self, message: str) -> None:
        try:
            with open(self.settings.killed_temp, "w", encoding="utf-8") as handle:
                handle.write(message + "\n")
        except OSError:
            pass


class _NullTokenProbe:
    """TokenProbe used when lib/tokencap.py cannot be loaded."""

    def thread(self) -> str:
        return ""

    def live(self, thread: str, since: int) -> int | None:
        return None


def _make_probe(tokencap_path: str, run_id: str) -> _Probe:
    from agentkit.supervisor import token

    if not os.path.isfile(tokencap_path):
        return _NullTokenProbe()
    try:
        module = token.load_tokencap(tokencap_path)
    except (OSError, ImportError, SyntaxError):
        return _NullTokenProbe()
    home = os.environ.get("CODEX_HOME") or os.path.expanduser("~/.codex")
    return token.TokencapProbe(module, f"/dev/fd/9/{run_id}.log", home)


def _record_extra(arguments: list[str]) -> int:
    if len(arguments) != 1:
        return 2
    from agentkit.supervisor import registry

    try:
        print(registry.record_extra_fragment(arguments[0]))
    except ValueError:
        print("agent-run: invalid AGENT_RUN_RECORD_EXTRA", file=sys.stderr)
        return 2
    return 0


def _carry_record(arguments: list[str]) -> int:
    if len(arguments) != 3:
        return 2
    from agentkit.supervisor import registry

    print(registry.carry_record(arguments[0], arguments[1], arguments[2]))
    return 0


def _resume_live_pid(arguments: list[str]) -> int:
    if len(arguments) != 2:
        return 2
    from agentkit.supervisor import registry

    value = registry.resume_live_pid(arguments[0], arguments[1])
    if value:
        print(value)
    return 0


def _fd9_check(arguments: list[str]) -> int:
    if arguments:
        return 2
    try:
        metadata = os.fstat(9)
    except OSError:
        metadata = None
    if metadata is None or not stat.S_ISDIR(metadata.st_mode):
        print("agent-run: refusing unsafe build/logs descriptor", file=sys.stderr)
        return 1
    return 0


def _clean_stale(arguments: list[str]) -> int:
    if len(arguments) != 1:
        return 2
    from agentkit.supervisor import logs

    logs.clean_stale(9, arguments[0])
    return 0


def _clear_ask(arguments: list[str]) -> int:
    if len(arguments) != 1:
        return 2
    from agentkit.supervisor import logs

    cleared, previous = logs.clear_ask(9, arguments[0])
    print(f"{1 if cleared else 0}\t{previous}")
    return 0


def _copy_brief(arguments: list[str]) -> int:
    if len(arguments) != 3:
        return 2
    from agentkit.supervisor import logs

    root, source, name = arguments
    try:
        logs.create_copy(9, root, source, name)
    except logs.LogError as error:
        print(error.message, file=sys.stderr)
        return error.code
    except OSError as error:
        print(f"agent-run: refusing unsafe copy source: {source}: {error}", file=sys.stderr)
        return 1
    return 0


def _append(arguments: list[str]) -> int:
    if len(arguments) != 2:
        return 2
    from agentkit.supervisor import logs

    return 0 if logs.safe_append(9, arguments[0], arguments[1]) else 1


def _publish(arguments: list[str]) -> int:
    if len(arguments) != 2:
        return 2
    from agentkit.supervisor import logs

    try:
        published = logs.publish(9, arguments[0], arguments[1])
    except logs.LogError as error:
        print(error.message, file=sys.stderr)
        return error.code
    return 0 if published else 1


def _log_regular(arguments: list[str]) -> int:
    if len(arguments) != 1:
        return 2
    from agentkit.supervisor import logs

    return 0 if logs.is_regular(9, arguments[0]) else 1


def _sweep_token(arguments: list[str]) -> int:
    if len(arguments) != 2:
        return 2
    from agentkit.supervisor import token

    try:
        exclude = int(arguments[1])
    except ValueError:
        return 2
    token.TokenSweep(arguments[0], token.TokenSweepOptions(exclude=exclude)).sweep()
    return 0


def _write_record(arguments: list[str]) -> int:
    if len(arguments) != 25:
        return 2
    from agentkit.supervisor import registry

    try:
        fields = registry.RecordFields(
            run_id=arguments[1],
            agent=arguments[2],
            pid=int(arguments[3]),
            runner=int(arguments[4]),
            cwd=arguments[5],
            started=arguments[6],
            log=arguments[7],
            status=arguments[8],
            ended=arguments[9],
            brief=arguments[10],
            role=arguments[11],
            model=arguments[12],
            effort=arguments[13],
            sandbox=arguments[14],
            flags=arguments[15],
            provider=arguments[16],
            launcher=arguments[17],
            release=arguments[18],
            minutes=arguments[19],
            holder=arguments[20],
            jail_requested=bool(arguments[21]),
            jail_active=arguments[22] == "true",
            jail_reason=arguments[23],
            record_extra=arguments[24],
        )
        record = registry.build_record(fields)
        registry.write_record(arguments[0], record, fields.runner)
    except (OSError, ValueError) as error:
        print(f"agent-run: cannot write registry {arguments[0]}: {error}", file=sys.stderr)
        return 1
    return 0


def _parse_options(arguments: list[str]) -> dict[str, str] | None:
    options: dict[str, str] = {}
    index = 0
    while index + 1 < len(arguments):
        key = arguments[index]
        if not key.startswith("--"):
            return None
        options[key] = arguments[index + 1]
        index += 2
    if index != len(arguments):
        return None
    return options


def _watchdog(arguments: list[str]) -> int:
    options = _parse_options(arguments)
    required = (
        "--id",
        "--pid",
        "--minutes",
        "--token-started",
        "--token-caps",
        "--token-hard",
        "--model",
        "--role",
        "--script-root",
        "--killed-temp",
        "--tokencap",
    )
    if options is None or any(key not in options for key in required):
        print(USAGE, file=sys.stderr)
        return 2
    from agentkit.adapters.local import AttachedProcessHandle, SubprocessRunner, SystemClock
    from agentkit.supervisor import watchdog

    try:
        cap_seconds = int(options["--minutes"]) * 60
    except ValueError:
        return 2
    test_cap = os.environ.get("AGENT_RUN_TEST_CAP_SECONDS", "")
    if re.fullmatch(r"[0-9]+", test_cap):
        cap_seconds = int(test_cap)
    minutes = options["--minutes"]
    raw_interval = os.environ.get("AGENT_RUN_WATCHDOG_INTERVAL", "1")
    if minutes == "0":
        watchdog_interval = 1.0
    else:
        try:
            watchdog_interval = float(raw_interval)
        except ValueError:
            watchdog_interval = 1.0
    raw_token_interval = os.environ.get("AGENT_RUN_TOKENCAP_INTERVAL", "30")
    token_interval = int(raw_token_interval) if re.fullmatch(r"[1-9][0-9]*", raw_token_interval) else 30
    try:
        pid = int(options["--pid"])
        token_started = int(options["--token-started"])
    except ValueError:
        return 2
    clock = SystemClock()
    environment = dict(os.environ)
    runner = SubprocessRunner("agent-run")
    sink = _WatchdogSink(
        _SinkSettings(
            run_id=options["--id"],
            clock=clock,
            script_root=options["--script-root"],
            runner=runner,
            environment=environment,
            killed_temp=options["--killed-temp"],
        )
    )
    config = watchdog.WatchdogConfig(
        run_id=options["--id"],
        pid=pid,
        minutes=minutes,
        cap_seconds=cap_seconds,
        watchdog_interval=watchdog_interval,
        token_interval=token_interval,
        token_started=token_started,
        caps=watchdog.parse_caps(options["--token-caps"]),
        token_hard=options["--token-hard"] == "true",
        model=options["--model"],
        role=options["--role"],
    )
    probe = _make_probe(options["--tokencap"], options["--id"])
    watchdog_environment = watchdog.WatchdogEnvironment(
        clock=clock,
        worker=AttachedProcessHandle(pid),
        sink=sink,
        probe=probe,
        sleep=time.sleep,
    )
    watchdog.Watchdog(config, watchdog_environment).run()
    return 0


_COMMANDS: dict[str, Callable[[list[str]], int]] = {
    "record-extra": _record_extra,
    "carry-record": _carry_record,
    "resume-live-pid": _resume_live_pid,
    "fd9-check": _fd9_check,
    "clean-stale": _clean_stale,
    "clear-ask": _clear_ask,
    "copy-brief": _copy_brief,
    "append": _append,
    "publish": _publish,
    "log-regular": _log_regular,
    "sweep-token": _sweep_token,
    "write-record": _write_record,
    "watchdog": _watchdog,
}


def main(argv: list[str]) -> int:
    """Dispatch one supervisor helper subcommand."""
    if not argv:
        print(USAGE, file=sys.stderr)
        return 2
    handler = _COMMANDS.get(argv[0])
    if handler is None:
        print(USAGE, file=sys.stderr)
        return 2
    return handler(argv[1:])


if __name__ == "__main__":
    if not __package__:
        sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))
    sys.exit(main(sys.argv[1:]))
