"""Shared pytest hooks and fixtures for the agentkit test suite."""

from __future__ import annotations

from pathlib import Path
from typing import Any


def pytest_ignore_collect(collection_path: Path, config: Any) -> bool | None:
    """Ignore test_suites.py unless it is targeted explicitly (test/all.sh or pytest file)."""
    if collection_path.name != "test_suites.py":
        return None
    args = [str(arg).split("::", 1)[0] for arg in getattr(config, "args", [])]
    if any(Path(arg).name == "test_suites.py" for arg in args):
        return None
    return True
