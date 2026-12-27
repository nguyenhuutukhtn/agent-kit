"""Shared pytest hooks and fixtures for the agentkit test suite."""

from __future__ import annotations

import os
from pathlib import Path
from typing import Any

_INSTALL_ENV_VARS = (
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
for _name in _INSTALL_ENV_VARS:
    os.environ.pop(_name, None)


def pytest_ignore_collect(collection_path: Path, config: Any) -> bool | None:
    """Ignore test_suites.py unless it is targeted explicitly (test/all.sh or pytest file)."""
    if collection_path.name != "test_suites.py":
        return None
    args = [str(arg).split("::", 1)[0] for arg in getattr(config, "args", [])]
    if any(Path(arg).name == "test_suites.py" for arg in args):
        return None
    return True
