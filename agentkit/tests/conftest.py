"""Shared pytest hooks and fixtures for the agentkit test suite."""

from __future__ import annotations

import os
import subprocess
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import pytest

INSTALL_ENV_VARS = (
    "AGENT_KIT_HOME",
    "AGENT_KIT_SOURCE",
    "AGENT_KIT_RELEASE",
    "AGENT_KIT_BIN_DIR",
    "AGENT_KIT_PYTHON",
    "AGENT_KIT_LIB",
    "AGENT_KIT_LIB_DIR",
    "AGENT_KIT_SHARE",
    "AGENT_KIT_UV",
)

for _name in INSTALL_ENV_VARS:
    os.environ.pop(_name, None)
# Never read the host repos.toml (it moves this checkout's PM state to a private hub).
os.environ["AGENT_KIT_REPOS"] = "/nonexistent/agent-kit-repos.toml"


def pytest_ignore_collect(collection_path: Path, config: Any) -> bool | None:
    """Ignore test_suites.py unless it is targeted explicitly (test/all.sh or pytest file)."""
    if collection_path.name != "test_suites.py":
        return None
    args = [str(arg).split("::", 1)[0] for arg in getattr(config, "args", [])]
    if any(Path(arg).name == "test_suites.py" for arg in args):
        return None
    return True


@dataclass(frozen=True)
class InstalledLayout:
    root: Path
    bin_dir: Path
    home: Path


@pytest.fixture(scope="session")
def installed_layout() -> InstalledLayout:
    repo = Path(__file__).resolve().parents[2]
    script = repo / "test" / "lib-installed.sh"
    result = subprocess.run(["bash", str(script)], cwd=repo, capture_output=True, text=True, check=False)
    if result.returncode != 0:
        raise RuntimeError(f"installed layout build failed: {result.stderr}")
    lines = [line for line in result.stdout.splitlines() if line]
    if len(lines) < 2:
        raise RuntimeError("installed layout helper printed no paths")
    root, bin_dir = Path(lines[-2]), Path(lines[-1])
    return InstalledLayout(root=root, bin_dir=bin_dir, home=root.parents[2])
