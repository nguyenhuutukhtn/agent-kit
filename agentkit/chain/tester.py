"""Tester route validation and tester-added test file classification."""

from __future__ import annotations

from typing import Any, cast

from agentkit.shared.paths import TEST_PATH_PREFIXES, is_build_path, is_test_path

TEST_PREFIXES = TEST_PATH_PREFIXES
AGY_REFUSAL = "tester agy cannot run a headless shell; pick another --tester"


def tester_route_refusal(spec: str, run_test: bool) -> str:
    """Return the launch refusal message for an agy tester, or ``""``.

    Args:
        spec: Resolved tester spec.
        run_test: Whether the stage plan will run the test stage.

    Returns:
        The refusal message when the test stage would run an agy tester.
    """
    if run_test and (spec == "agy" or spec.startswith("agy:")):
        return AGY_REFUSAL
    return ""


def _snapshot_paths(snapshot: object) -> set[str]:
    if not isinstance(snapshot, dict):
        return set()
    data = cast("dict[str, Any]", snapshot)
    paths: set[str] = set()
    for key in ("files", "outside_files"):
        value = data.get(key)
        if isinstance(value, dict):
            paths.update(str(path) for path in cast("dict[object, object]", value))
    return paths


def tester_added_test_files(before: object, after: object, *, workspace_prefixed: bool = False) -> list[str]:
    """List new test-only files added between two tree snapshots.

    Args:
        before: Snapshot JSON object taken before the tester ran.
        after: Snapshot JSON object taken after the tester ran.
        workspace_prefixed: Whether snapshot keys are prefixed with ``<repo>/``.

    Returns:
        Sorted repo-relative paths of new files under ``agentkit/tests/`` or
        ``test/``; files under ``build/`` never count as edits.
    """
    added = _snapshot_paths(after) - _snapshot_paths(before)
    return sorted(
        path
        for path in added
        if not is_build_path(path, workspace_prefixed=workspace_prefixed)
        and is_test_path(path, workspace_prefixed=workspace_prefixed)
    )


__all__ = ["AGY_REFUSAL", "TEST_PREFIXES", "tester_added_test_files", "tester_route_refusal"]
