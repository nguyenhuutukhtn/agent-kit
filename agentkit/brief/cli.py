"""CLI argument parsing and entry points for ``brief_lint``."""

from __future__ import annotations

import subprocess
import sys
from dataclasses import dataclass, field

from agentkit.brief.linter import Linter
from agentkit.brief.verify_runner import verify

USAGE = (
    "usage: brief_lint.py lint --root R --mode repo|workspace --brief PATH "
    "[--id ID] [--tool T] [--base-branch B] [--branch-prefix P] [--repo REL]... [--worktree DIR] | "
    "verify --root R --id ID --brief PATH [--index N]"
)
TOOL_NAMES = {"agy", "codex", "deepseek", "glm", "qwen", "claude"}
_VALUE_FLAGS = {
    "--root": "root",
    "--mode": "mode",
    "--brief": "brief",
    "--id": "id",
    "--tool": "tool",
    "--base-branch": "base_branch",
    "--worktree": "worktree",
}


@dataclass
class BriefArgs:
    """Parsed arguments for ``brief_lint.py lint`` and ``brief_lint.py verify``."""

    action: str
    root: str = ""
    mode: str = "repo"
    brief: str = ""
    id: str = ""
    tool: str = ""
    base_branch: str = "main"
    branch_prefix: str = "task/"
    repo: list[str] = field(default_factory=list)
    worktree: str = ""
    index: int | None = None


def lint(args: BriefArgs) -> int:
    """Read the brief file in ``args`` and run ``Linter``.

    Args:
        args: parsed CLI arguments for the ``lint`` action.

    Returns:
        Exit code: 0 on clean/warnings-only, 1 on lint errors, 2 if brief cannot be read.
    """
    try:
        with open(args.brief, encoding="utf-8") as handle:
            text = handle.read()
    except OSError as exc:
        print(f"agent-brief: cannot read {args.brief}: {exc.strerror or exc}", file=sys.stderr)
        return 2
    linter = Linter(args)
    return linter.run(text)


def _usage_exit() -> None:
    print(USAGE, file=sys.stderr)
    raise SystemExit(2)


def _apply_flag(args: BriefArgs, flag: str, value: str) -> None:
    """Apply one parsed CLI ``--flag value`` pair to ``args`` or exit on unknown flag."""
    if flag in _VALUE_FLAGS:
        setattr(args, _VALUE_FLAGS[flag], value)
    elif flag == "--branch-prefix":
        args.branch_prefix = value or "task/"
    elif flag == "--repo":
        args.repo.append(value)
    elif flag == "--index":
        if not value.isdigit():
            _usage_exit()
        args.index = int(value)
    else:
        _usage_exit()


def parse(argv: list[str]) -> BriefArgs:
    """Parse ``brief_lint.py`` command-line arguments.

    Args:
        argv: argument list excluding the program name.

    Returns:
        Populated ``BriefArgs`` instance.

    Raises:
        SystemExit: with code 2 on invalid arguments or unknown tool.
    """
    if not argv or argv[0] not in ("lint", "verify"):
        _usage_exit()
    args = BriefArgs(action=argv[0])
    rest = argv[1:]
    index = 0
    while index < len(rest):
        flag = rest[index]
        if index + 1 >= len(rest):
            _usage_exit()
        _apply_flag(args, flag, rest[index + 1])
        index += 2
    if not args.root or not args.brief or args.mode not in ("repo", "workspace"):
        _usage_exit()
    if args.tool and args.tool not in TOOL_NAMES:
        print(f"agent-brief: invalid tool: {args.tool}", file=sys.stderr)
        raise SystemExit(2)
    return args


def main(argv: list[str] | None = None) -> int:
    """Dispatch ``brief_lint.py`` CLI actions.

    Args:
        argv: optional CLI argument list; defaults to ``sys.argv[1:]``.

    Returns:
        Process exit code.
    """
    try:
        args = parse(sys.argv[1:] if argv is None else argv)
        if args.action == "lint":
            return lint(args)
        if not args.id:
            print(USAGE, file=sys.stderr)
            return 2
        return verify(args)
    except SystemExit:
        raise
    except (
        OSError,
        ValueError,
        TypeError,
        RuntimeError,
        LookupError,
        ArithmeticError,
        AttributeError,
        UnicodeError,
        subprocess.SubprocessError,
    ) as exc:
        print(f"agent-brief: internal error: {type(exc).__name__}: {exc}", file=sys.stderr)
        return 2
