"""Shared pytest fixtures for public-sync tests."""

from __future__ import annotations

import tempfile
from collections.abc import Iterator
from pathlib import Path

import pytest


@pytest.fixture
def work_dir() -> Iterator[Path]:
    """Provide an isolated temporary directory without using abbreviated fixture names.

    Yields:
        Path to a freshly created temporary directory removed after the test.
    """
    with tempfile.TemporaryDirectory(prefix="public-sync-test-") as directory:
        yield Path(directory)
