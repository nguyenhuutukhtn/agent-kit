"""Pure clean-merge check reuse decision helpers for lib/task-check.sh."""

from __future__ import annotations

import sys
from collections.abc import Sequence

_IGNORED_SUITES = frozenset({"none", "static-full"})


def parse_select_line(output: str) -> tuple[str, list[str]]:
    """Parse the first ``SELECT `` summary line printed by ``test/all.sh`` dry-run.

    Args:
        output: Stdout captured from ``AGENT_TEST_DRY=1 bash test/all.sh``.

    Returns:
        Tuple ``(kind, suites)`` where ``kind`` is ``all``, ``suites``, or ``invalid``
        and ``suites`` is the sorted unique suite list excluding ``none`` and ``static-full``.
    """
    select_line = ""
    for line in output.splitlines():
        if line.startswith("SELECT "):
            select_line = line
            break
    if select_line.startswith("SELECT all"):
        return "all", []
    if not select_line.startswith("SELECT ") or "): " not in select_line:
        return "invalid", []
    tail = select_line.split("): ", 1)[1]
    names = sorted({token for token in tail.split() if token and token not in _IGNORED_SUITES})
    return "suites", names


def merge_tree_error(merge_status: int, merge_tree: str, head_tree: str) -> str:
    """Evaluate clean-merge condition (a): HEAD tree equals pure ``git merge-tree``.

    Args:
        merge_status: Exit code of ``git merge-tree --write-tree <p1> <p2>``.
        merge_tree: First line (tree OID) output by ``git merge-tree``.
        head_tree: Tree OID of ``HEAD^{tree}``.

    Returns:
        Empty string when condition (a) holds, else the formatted refusal line.
    """
    if merge_status != 0:
        return f"clean-merge reuse: no (a: git merge-tree exited {merge_status})"
    if merge_tree != head_tree:
        return f"clean-merge reuse: no (a: merge-tree {merge_tree[:12]} differs from HEAD tree {head_tree[:12]})"
    return ""


def shared_paths_error(task_changed: Sequence[str], main_changed: Sequence[str]) -> str:
    """Evaluate clean-merge condition (b): task and main changed-path sets are disjoint.

    Args:
        task_changed: Paths changed between merge-base and the task parent commit.
        main_changed: Paths changed between merge-base and the main parent commit.

    Returns:
        Empty string when disjoint, else the formatted refusal line listing shared paths.
    """
    task_set = {path for path in task_changed if path}
    main_set = {path for path in main_changed if path}
    shared = sorted(task_set & main_set)
    if shared:
        return f"clean-merge reuse: no (b: paths changed on both sides: {' '.join(shared)})"
    return ""


def suites_disjoint_error(task_output: str, main_output: str) -> str:
    """Evaluate clean-merge condition (c): selected test suites on both sides are disjoint.

    Args:
        task_output: Dry-run ``test/all.sh`` stdout for the task parent commit.
        main_output: Dry-run ``test/all.sh`` stdout for the main parent commit.

    Returns:
        Empty string when disjoint, else the formatted refusal line.
    """
    task_kind, task_suites = parse_select_line(task_output)
    main_kind, main_suites = parse_select_line(main_output)
    if task_kind == "all":
        return "clean-merge reuse: no (c: SELECT all on the task side)"
    if main_kind == "all":
        return "clean-merge reuse: no (c: SELECT all on the main side)"
    if task_kind != "suites":
        return "clean-merge reuse: no (c: no valid task-side SELECT line)"
    if main_kind != "suites":
        return "clean-merge reuse: no (c: no valid main-side SELECT line)"
    shared = sorted(set(task_suites) & set(main_suites))
    if shared:
        return f"clean-merge reuse: no (c: suites selected on both sides: {' '.join(shared)})"
    return ""


def _cmd_merge_tree(args: list[str]) -> int:
    """Handle the ``merge-tree`` CLI subcommand."""
    if len(args) != 3:
        return 2
    try:
        merge_status = int(args[0])
    except ValueError:
        return 2
    message = merge_tree_error(merge_status, args[1], args[2])
    if message:
        print(message)
        return 1
    return 0


def _cmd_pair(command: str, args: list[str]) -> int:
    """Handle the NUL-separated ``shared-paths`` and ``suites-disjoint`` CLI subcommands."""
    if args:
        return 2
    parts = sys.stdin.read().split("\0", 1)
    if len(parts) != 2:
        return 2
    if command == "shared-paths":
        message = shared_paths_error(parts[0].splitlines(), parts[1].splitlines())
    else:
        message = suites_disjoint_error(parts[0], parts[1])
    if message:
        print(message)
        return 1
    return 0


def main(argv: list[str]) -> int:
    """Run one clean-merge reuse policy check for ``lib/task-check.sh``.

    Args:
        argv: Subcommand and its arguments.

    Returns:
        0 when the condition holds, 1 when refused (message printed), 2 on usage error.
    """
    if not argv:
        return 2
    command, args = argv[0], argv[1:]
    if command == "merge-tree":
        return _cmd_merge_tree(args)
    if command in ("shared-paths", "suites-disjoint"):
        return _cmd_pair(command, args)
    return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
