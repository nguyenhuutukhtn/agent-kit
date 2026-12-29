"""Decisions for agent-chain --rerun: brief snapshot sync and restored review effort."""

from __future__ import annotations

DEFAULT_EFFORT = "low"


def brief_snapshot_state(recorded_path: str, snapshot_path: str) -> str:
    """Compare the recorded brief file with the launch snapshot.

    Args:
        recorded_path: Path recorded in the chain record.
        snapshot_path: Path of the launch snapshot under build/logs.

    Returns:
        ``missing`` when the recorded brief cannot be read, ``unchanged`` when it
        matches the snapshot byte for byte, else ``changed``.
    """
    try:
        with open(recorded_path, "rb") as handle:
            current = handle.read()
    except OSError:
        return "missing"
    try:
        with open(snapshot_path, "rb") as handle:
            saved = handle.read()
    except OSError:
        return "changed"
    return "unchanged" if current == saved else "changed"


def resolve_rerun_effort(restored: tuple[str, str, bool], cli: tuple[str, str, bool]) -> tuple[str, bool]:
    """Resolve the review effort for a rerun.

    Args:
        restored: Tuple ``(reviewer, effort, effort_given)`` from the chain entry.
        cli: Tuple ``(reviewer, effort, effort_given)`` passed to this rerun.

    Returns:
        Tuple ``(effort, effort_given)``. A changed non-empty reviewer drops the
        restored effort so a non-codex reviewer does not inherit one.
    """
    restored_reviewer, restored_effort, restored_effort_given = restored
    cli_reviewer, cli_effort, cli_effort_given = cli
    if cli_effort or cli_effort_given:
        return cli_effort or DEFAULT_EFFORT, True
    if cli_reviewer and cli_reviewer != restored_reviewer:
        return DEFAULT_EFFORT, False
    return restored_effort or DEFAULT_EFFORT, bool(restored_effort_given)


__all__ = ["DEFAULT_EFFORT", "brief_snapshot_state", "resolve_rerun_effort"]
