"""Installed-layout smoke: every wrapper --help matches its contract snapshot."""

from __future__ import annotations

import os
import subprocess
import sys
from collections.abc import Callable
from pathlib import Path
from typing import Any, Protocol, cast

import pytest


class InstalledLayout(Protocol):
    root: Path
    bin_dir: Path
    home: Path


ROOT = Path(__file__).resolve().parents[2]
SNAPSHOTS = ROOT / "test" / "contract" / "cli"


def _contract_defs() -> dict[str, Any]:
    path = ROOT / "test" / "contract.py"
    source = path.read_text(encoding="utf-8")
    namespace: dict[str, Any] = {"__name__": "contract_helpers", "__file__": str(path)}
    old_argv = sys.argv
    sys.argv = [str(path), str(ROOT), str(ROOT / "test" / "contract")]
    try:
        exec(compile(source.rsplit("sys.exit(main())", 1)[0], str(path), "exec"), namespace)
    finally:
        sys.argv = old_argv
    return namespace


def _snapshot_commands() -> list[str]:
    return sorted(path.stem for path in SNAPSHOTS.glob("agent-*.txt"))


def _run_help(command: str, layout: InstalledLayout, home: Path) -> tuple[str, str]:
    home.mkdir(parents=True, exist_ok=True)
    env = {
        "PATH": str(layout.bin_dir) + os.pathsep + os.environ.get("PATH", ""),
        "HOME": str(home),
        "TMPDIR": str(home),
        "LANG": "C.UTF-8",
        "AGENT_KIT_JAIL": "off",
        "AGENT_NOTIFY": "0",
        "AGENT_RUNS_DIR": str(home / "runs"),
        "AGENT_AGY_ACCOUNTS_DIR": str(home / "no-agy"),
        "XDG_CONFIG_HOME": str(home / "xdg"),
        "AGENT_KIT_HOME": str(layout.root),
        "AGENT_KIT_BIN_DIR": str(layout.bin_dir),
    }
    try:
        result = subprocess.run(
            ["bash", str(layout.bin_dir / command), "--help"],
            env=env,
            cwd=home,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=30,
        )
    except subprocess.TimeoutExpired as exc:
        raise AssertionError(f"FAIL installed smoke: {command} --help timed out") from exc
    return f"exit {result.returncode}", result.stdout + result.stderr


def test_installed_bin_matches_snapshots(installed_layout: InstalledLayout) -> None:
    installed = sorted(path.name for path in installed_layout.bin_dir.glob("agent-*"))
    assert installed == _snapshot_commands()


@pytest.mark.parametrize("command", _snapshot_commands())
def test_wrapper_help_matches_contract_snapshot(
    command: str, installed_layout: InstalledLayout, tmp_path: Path
) -> None:
    defs = _contract_defs()
    scrub = cast(Callable[[str, str, str], str], defs["scrub"])
    help_skip = cast(set[str], defs["HELP_SKIP"])
    home = tmp_path / command
    if command in help_skip:
        got = f"$ {command} --help\nSKIPPED"
    else:
        home.mkdir(parents=True, exist_ok=True)
        code, output = _run_help(command, installed_layout, home)
        got = f"$ {command} --help\n{code}\n{scrub(output, str(home), str(home))}"
    snapshot = (SNAPSHOTS / f"{command}.txt").read_text(encoding="utf-8")
    want = snapshot.split(f"\n$ {command} no arguments\n", 1)[0]
    assert got == want, f"{command} --help differs from snapshot\n--- got ---\n{got}\n--- want ---\n{want}"
