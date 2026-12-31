"""Pytest wrapper for the shell suites selected by test/all.sh.

Each selected suite is one parametrized pytest item. The suite command runs with the same
environment, notification guard stubs and per-suite log file that test/all.sh used before.
"""

from __future__ import annotations

import contextlib
import importlib
import json
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any

GUARD_TOOLS = ("notify-send", "osascript", "paplay", "pw-play", "canberra-gtk-play", "aplay", "play")
TIMING_FILE = Path(__file__).resolve().parents[2] / "docs" / "refactor-baseline-timing.tsv"
GUARD_SCRIPT = r"""#!/usr/bin/env bash
args=''; for a in "$@"; do args="$args <$a>"; done
printf '[%s] %s%s\n' "${AGENT_TEST_SUITE:-?}" "${0##*/}" "$args" >> "$AGENT_TEST_NOTIFY_LOG"
exit 99
"""

DEFAULT_SUITES: tuple[tuple[str, str], ...] = (
    ("unit", "bash test/unit.sh"),
    ("qc-refactor-r3-consumer", "bash test/qc-refactor-r3-consumer.sh"),
    ("qc-pkg-uv-consumer", "bash test/qc-pkg-uv-consumer.sh"),
    ("qc-check-catchup-consumer", "bash test/qc-check-catchup-consumer.sh"),
    ("install-consumer", "bash test/install-consumer.sh"),
    ("installed-smoke", "bash test/installed-smoke.sh"),
    ("contract", "bash test/contract.sh"),
    ("pm-guard", "bash test/pm-guard.sh"),
    ("wait", "bash test/wait.sh"),
    ("detach", "bash test/detach.sh"),
    ("status-archive", "bash test/status-archive.sh"),
    ("snapshot", "bash test/snapshot.sh"),
    ("tokencap", "bash test/tokencap.sh"),
    ("redact", "bash test/redact.sh"),
    ("lifecycle", "bash test/lifecycle.sh"),
    ("node", "NODE_OPTIONS=--max-old-space-size=2048 node --test test/*.test.js"),
    ("run", "bash test/run.sh"),
    ("log-rotate", "bash test/log-rotate.sh"),
    ("jail-wrappers", "bash test/jail-wrappers.sh"),
    ("prcomments", "bash test/prcomments.sh"),
    ("ci", "bash test/ci.sh"),
    ("forge", "bash test/forge.sh"),
    ("hostlock", "bash test/hostlock.sh"),
    ("static", "bash test/static.sh"),
    ("static-full", "bin/agent-kit static --full --require"),
    ("cache", "bash test/cache.sh"),
    ("task-ws", "bash test/task-ws.sh"),
    ("gitlab", "bash test/gitlab.sh"),
    ("claude", "bash test/claude.sh"),
    ("chain-cli", "bash test/chain-cli.sh"),
    ("chain-flow", "bash test/chain-flow.sh"),
    ("chain-verify-output", "bash test/chain-verify-output.sh"),
    ("chain-peak", "bash test/chain-peak.sh"),
    ("chain-ready", "bash test/chain-ready.sh"),
    ("chain-owns-soft", "bash test/chain-owns-soft.sh"),
    ("chain-rebase", "bash test/chain-rebase.sh"),
    ("chain-fix-scope", "bash test/chain-fix-scope.sh"),
    ("chain-severity", "bash test/chain-severity.sh"),
    ("chain-reviewers", "bash test/chain-reviewers.sh"),
    ("chain-quality", "bash test/chain-quality.sh"),
    ("chain-guard-metadata", "bash test/chain-guard-metadata.sh"),
    ("chain-opencode", "bash test/chain-opencode.sh"),
    ("chain-workspace", "bash test/chain-workspace.sh"),
    ("chain-admission", "bash test/chain-admission.sh"),
    ("chain-admission-2", "bash test/chain-admission-2.sh"),
    ("chain-replace-pm", "bash test/chain-replace-pm.sh"),
    ("chain-replace-verify", "bash test/chain-replace-verify.sh"),
    ("chain-replace-verify-2", "bash test/chain-replace-verify-2.sh"),
    ("pipeline", "bash test/pipeline.sh"),
    ("pipeline-auto", "bash test/pipeline-auto.sh"),
    ("pipeline-escalate", "bash test/pipeline-escalate.sh"),
    ("pipeline-fix-budget", "bash test/pipeline-fix-budget.sh"),
    ("pipeline-fix-rounds", "bash test/pipeline-fix-rounds.sh"),
    ("pipeline-gate", "bash test/pipeline-gate.sh"),
    ("pipeline-hold", "bash test/pipeline-hold.sh"),
    ("pipeline-policy", "bash test/pipeline-policy.sh"),
    ("pipeline-quality-gate", "bash test/pipeline-quality-gate.sh"),
    ("pipeline-quality-levels", "bash test/pipeline-quality-levels.sh"),
    ("pipeline-quality-tier1", "bash test/pipeline-quality-tier1.sh"),
    ("pipeline-route", "bash test/pipeline-route.sh"),
    ("pipeline-stages", "bash test/pipeline-stages.sh"),
    ("pipeline-tester-launch", "bash test/pipeline-tester-launch.sh"),
    ("pipeline-tester-smoke", "bash test/pipeline-tester-smoke.sh"),
    ("brief-lint", "bash test/brief-lint.sh"),
    ("bugbrief", "bash test/bugbrief.sh"),
    ("tracker", "bash test/tracker.sh"),
    ("close", "bash test/close.sh"),
    ("worker-consumers", "bash test/worker-consumers.sh"),
    ("agy-accounts", "bash test/agy-accounts.sh"),
    ("agy-edit-only", "bash test/agy-edit-only.sh"),
    ("agy-status", "bash test/agy-status.sh"),
    ("agy-interrupt", "bash test/agy-interrupt.sh"),
    ("models", "bash test/models.sh"),
    ("config", "bash test/config.sh"),
    ("parallel-acceptance", "bash test/parallel-acceptance.sh"),
    ("orient", "bash test/orient.sh"),
    ("pm-readers", "bash test/pm-readers.sh"),
    ("pm-external", "bash test/pm-external.sh"),
    ("provider-failover", "bash test/provider-failover.sh"),
    ("opencode", "bash test/opencode.sh"),
    ("quota", "bash test/quota.sh"),
    ("paseo-quota", "bash test/paseo-quota.sh"),
    ("paseo-pipeline", "bash test/paseo-pipeline.sh"),
    ("paseo-agy-accounts", "bash test/paseo-agy-accounts.sh"),
    ("paseo-agy-wrapper", "bash test/paseo-agy-wrapper.sh"),
    ("statusline", "bash test/statusline.sh"),
    ("addendum", "bash test/addendum.sh"),
    ("init-block", "bash test/init-block.sh"),
    ("codex-proxy", "bash test/codex-proxy.sh"),
    ("codex-loopback", "bash test/codex-loopback.sh"),
    ("check-reuse", "bash test/check-reuse.sh"),
    ("check-reuse-2", "bash test/check-reuse-2.sh"),
    ("check-scope", "bash test/check-scope.sh"),
    ("public-sync", "bash test/public-sync.sh"),
    ("public-guard", "bash test/public-guard.sh"),
    ("all-selftest", "bash test/all-selftest.sh"),
    ("all-yield", "bash test/all-yield.sh"),
)


def _timing_scores() -> dict[str, int]:
    scores: dict[str, int] = {}
    try:
        with open(TIMING_FILE, encoding="utf-8") as handle:
            for raw in handle:
                parts = raw.rstrip("\r\n").split("\t")
                if len(parts) < 2:
                    continue
                try:
                    scores[parts[0]] = int(parts[1])
                except ValueError:
                    continue
    except OSError:
        return {}
    return scores


def _longest_first(suites: list[tuple[str, str]]) -> list[tuple[str, str]]:
    scores = _timing_scores()
    ordered = sorted(enumerate(suites), key=lambda item: (-scores.get(item[1][0], -1), item[0]))
    return [suite for _, suite in ordered]


def _parse_suite_lines(lines: list[str]) -> list[tuple[str, str]]:
    suites: list[tuple[str, str]] = []
    for raw in lines:
        line = raw.rstrip("\r\n")
        if not line.strip():
            continue
        name, sep, command = line.partition("\t")
        if not sep:
            command = ""
        suites.append((name, command))
    return suites


def load_suites() -> list[tuple[str, str]]:
    path = os.environ.get("AGENT_TEST_SUITE_FILE")
    if not path:
        return _longest_first(list(DEFAULT_SUITES))
    with open(path, encoding="utf-8") as handle:
        return _longest_first(_parse_suite_lines(handle.readlines()))


def _load_average() -> float:
    """Return the 1-minute host load, or AGENT_TEST_LOAD when the test seam is set."""
    seam = os.environ.get("AGENT_TEST_LOAD")
    if seam is not None and seam.strip():
        try:
            return float(seam)
        except ValueError:
            pass
    try:
        return os.getloadavg()[0]
    except (AttributeError, OSError):
        return 0.0


def suite_timeout(name: str) -> float:
    """Return the per-suite time budget in seconds, scaled above the CPU count.

    Args:
        name: suite name; "run" has the 900 s base instead of 300 s.

    Returns:
        Seconds for pytest-timeout; load <= CPU count keeps the base budget.
    """
    override = os.environ.get("AGENT_TEST_SUITE_TIMEOUT")
    if override:
        return float(override)
    base = 900.0 if name == "run" else 300.0
    cpus = os.cpu_count() or 1
    load = _load_average()
    if load <= cpus:
        return base
    return base * (load / cpus)


def _runtime_paths() -> tuple[Path, Path, Path, Path | None]:
    env = os.environ
    run_dir = Path(env.get("AGENT_TEST_RUNDIR") or tempfile.mkdtemp(prefix="agent-pytest-"))
    guard_dir = Path(env.get("AGENT_TEST_GUARD_DIR") or run_dir / "guard")
    notify_log = Path(env.get("AGENT_TEST_NOTIFY_LOG") or run_dir / "notify-calls.log")
    results = env.get("AGENT_TEST_RESULTS_DIR")
    return run_dir, guard_dir, notify_log, (Path(results) if results else None)


def _base_env() -> dict[str, str]:
    """Environment the old bash runner gave a suite, before pytest/xdist changes it."""
    path = os.environ.get("AGENT_TEST_ENV_FILE")
    if path:
        try:
            raw = Path(path).read_bytes()
        except OSError:
            pass
        else:
            env: dict[str, str] = {}
            for item in raw.split(b"\0"):
                if not item:
                    continue
                key, sep, value = item.partition(b"=")
                if sep:
                    env[key.decode("utf-8", "surrogateescape")] = value.decode("utf-8", "surrogateescape")
            return env
    env = os.environ.copy()
    for key in (
        "AGENT_TEST_ENV_FILE",
        "AGENT_TEST_GUARD_DIR",
        "AGENT_TEST_RESULTS_DIR",
        "AGENT_TEST_RUNDIR",
        "AGENT_TEST_SUITE_FILE",
        "COLUMNS",
        "LINES",
        "PYTHONDONTWRITEBYTECODE",
        "PYTEST_CURRENT_TEST",
        "PYTEST_VERSION",
        "PYTEST_XDIST_TESTRUNUID",
        "PYTEST_XDIST_WORKER",
        "PYTEST_XDIST_WORKER_COUNT",
    ):
        env.pop(key, None)
    return env


def ensure_guard(guard_dir: Path) -> None:
    guard_dir.mkdir(parents=True, exist_ok=True)
    for tool in GUARD_TOOLS:
        path = guard_dir / tool
        if path.exists():
            continue
        tmp = guard_dir / f".{tool}.{os.getpid()}.tmp"
        tmp.write_text(GUARD_SCRIPT, encoding="utf-8")
        tmp.chmod(0o755)
        os.replace(tmp, path)


def _write_result(results_dir: Path, idx: int, payload: dict[str, object]) -> None:
    results_dir.mkdir(parents=True, exist_ok=True)
    target = results_dir / f"result-{idx}.json"
    tmp = results_dir / f".result-{idx}.{os.getpid()}.tmp"
    tmp.write_text(json.dumps(payload), encoding="utf-8")
    os.replace(tmp, target)


def _kill_descendants(proc: subprocess.Popen[bytes]) -> None:
    try:
        root = psutil.Process(proc.pid)
    except psutil.Error:
        root = None
    if root is not None:
        for _ in range(3):
            try:
                children = root.children(recursive=True)
            except psutil.Error:
                break
            if not children:
                break
            for child in reversed(children):
                with contextlib.suppress(psutil.Error):
                    child.kill()
        with contextlib.suppress(psutil.Error):
            root.kill()
    if proc.poll() is None:
        with contextlib.suppress(ProcessLookupError):
            proc.kill()


def _run_command(command: str, env: dict[str, str], log_path: Path) -> int:
    with open(log_path, "wb") as log:
        proc = subprocess.Popen(
            ["nice", "-n", "10", "bash", "-c", command],
            stdin=subprocess.DEVNULL,
            stdout=log,
            stderr=subprocess.STDOUT,
            env=env,
        )
        try:
            returncode = proc.wait()
        except BaseException:
            _kill_descendants(proc)
            with contextlib.suppress(subprocess.TimeoutExpired):
                proc.wait(timeout=5)
            with open(log_path, "ab") as marker:
                marker.write(b"\nTIMEOUT\n")
            raise
    return returncode if returncode >= 0 else 128 - returncode


def _main(argv: list[str]) -> int:
    if argv[1:2] != ["list"]:
        sys.stderr.write("usage: test_suites.py list\n")
        return 2
    for name, command in _longest_first(list(DEFAULT_SUITES)):
        print(f"{name}\t{command}")
    return 0


if __name__ == "__main__":
    raise SystemExit(_main(sys.argv))

pytest: Any = importlib.import_module("pytest")
psutil: Any = importlib.import_module("psutil")

_PARAMS = [
    pytest.param(idx, name, command, id=name, marks=pytest.mark.timeout(suite_timeout(name)))
    for idx, (name, command) in enumerate(load_suites())
]


@pytest.mark.parametrize("idx,name,command", _PARAMS)
def test_suite(idx: int, name: str, command: str) -> None:
    """Run one shell suite from test/all.sh as a pytest item."""
    run_dir, guard_dir, notify_log, results_dir = _runtime_paths()
    ensure_guard(guard_dir)
    run_dir.mkdir(parents=True, exist_ok=True)
    tmp_dir = run_dir / f"tmp-{idx}"
    tmp_dir.mkdir(parents=True, exist_ok=True)
    log_path = run_dir / f"{name}.log"
    env = _base_env()
    env.update(
        {
            "TMPDIR": str(tmp_dir),
            "AGENT_TEST_SUITE": name,
            "AGENT_NOTIFY": "0",
            "AGENT_KIT_JAIL": "off",
            "AGENT_TEST_NOTIFY_LOG": str(notify_log),
        }
    )
    if str(guard_dir) != Path(env.get("PATH", "").split(os.pathsep, 1)[0]).as_posix():
        env["PATH"] = str(guard_dir) + os.pathsep + env.get("PATH", "")
    status = 124
    start = time.monotonic()
    try:
        status = _run_command(command, env, log_path)
    finally:
        duration = int(round(time.monotonic() - start))
        if results_dir is not None:
            payload: dict[str, object] = {"name": name, "status": status, "dur": duration, "log": str(log_path)}
            _write_result(results_dir, idx, payload)
    assert status == 0, f"suite {name} exited {status} (log: {log_path})"
