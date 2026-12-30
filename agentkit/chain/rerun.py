"""Decisions for agent-chain --rerun: brief snapshot sync and restored review effort."""

from __future__ import annotations

import json
import sys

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


def replace_capped_coder_allowed(coder_exit: object, coder_changed_tree: object, tree_matches: bool) -> bool:
    """Tell whether ``--replace-reviewer`` may proceed after a failed coder stage.

    Args:
        coder_exit: Recorded ``coder_exit`` value from the chain entry (int or string).
        coder_changed_tree: Recorded ``coder_changed_tree`` flag from the chain entry.
        tree_matches: True when the current tree matches the recorded checkpoint tree.

    Returns:
        False only when the coder hit exit 124 without changing the tree itself and the tree is still unchanged.
    """
    return str(coder_exit) != "124" or coder_changed_tree is True or not tree_matches


def main(argv: list[str]) -> int:
    """Run one rerun/replace policy query for the shell chain modules.

    Args:
        argv: Subcommand and its arguments.

    Returns:
        Process exit code; 0 means true, 1 false, 2 usage error.
    """
    if len(argv) == 3 and argv[0] == "replace-cap-allowed":
        try:
            with open(argv[1], encoding="utf-8") as entry_handle:
                entry = json.load(entry_handle)
            with open(argv[2], encoding="utf-8") as current_handle:
                current = json.load(current_handle)
        except (OSError, ValueError):
            return 2
        allowed = replace_capped_coder_allowed(
            entry.get("coder_exit"),
            entry.get("coder_changed_tree"),
            entry.get("tree") == current,
        )
        return 0 if allowed else 1
    return 2


__all__ = ["DEFAULT_EFFORT", "brief_snapshot_state", "replace_capped_coder_allowed", "resolve_rerun_effort"]


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
