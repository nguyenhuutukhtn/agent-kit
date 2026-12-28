"""Verify command execution and legacy lib/brief.py loader."""

from __future__ import annotations

import importlib
import json
import os
import subprocess
import sys
from typing import Any, Protocol, cast

from agentkit.brief.shell import SELF_REFERENCE

VERIFY_DEPTH_ENV = "AGENT_BRIEF_VERIFY_DEPTH"
# A Verify command may legitimately run a test suite that calls `agent-brief verify` once more
# (this repo's own test/brief-lint.sh), so allow a little nesting; anything deeper is a loop that
# the SELF_REFERENCE pattern missed (a script, `bash -c "..."`, an npm script).
VERIFY_MAX_DEPTH = 3


class BriefModule(Protocol):
    """Subset of legacy ``lib/brief.py`` used by brief lint and verify."""

    BriefError: type[Exception]

    def verify_spec(
        self,
        text: str,
        worktree: str | dict[str, str],
        must_exist: bool = True,
    ) -> Any:
        """Parse the ``## Verify`` section into command pairs or ``(commands, cwd)``.

        Args:
            text: full markdown brief text.
            worktree: repo root string or mapping of repo names to worktrees.
            must_exist: whether cwd directories must exist on disk.
        """
        ...


class VerifyArgs(Protocol):
    """CLI arguments required by ``verify``."""

    root: str
    id: str
    brief: str
    index: int | None


def load_brief_module() -> BriefModule:
    """Import legacy ``lib/brief.py``, ensuring ``lib/`` is on ``sys.path``.

    Returns:
        Imported ``brief`` module typed as ``BriefModule``.
    """
    repo_root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    for directory in (os.environ.get("AGENT_KIT_LIB", ""), os.path.join(repo_root, "lib")):
        if directory and os.path.isfile(os.path.join(directory, "brief.py")):
            if directory not in sys.path:
                sys.path.insert(0, directory)
            break
    return cast(BriefModule, importlib.import_module("brief"))


def load_state(path: str) -> dict[str, Any]:
    """Load a workspace task state JSON object from ``path``.

    Args:
        path: filesystem path to the JSON state file.

    Returns:
        Parsed JSON object dictionary.

    Raises:
        ValueError: when the JSON root is not an object.
    """
    with open(path, encoding="utf-8") as handle:
        value: object = json.load(handle)
    if not isinstance(value, dict):
        raise ValueError
    return cast("dict[str, Any]", value)


def _load_workspace_worktrees(state_path: str) -> tuple[str, dict[str, str]]:
    """Parse ``build/tasks/<id>.json`` into ``(default_worktree, repo_worktrees)``."""
    state = load_state(state_path)
    repos: object = state.get("repos")
    if not isinstance(repos, list) or not repos:
        raise ValueError
    repo_worktrees: dict[str, str] = {}
    first_worktree = ""
    for entry in cast("list[object]", repos):
        if not isinstance(entry, dict):
            raise ValueError
        typed = cast("dict[str, object]", entry)
        repo = typed["repo"]
        repo_worktree = typed["worktree"]
        if not isinstance(repo, str) or not isinstance(repo_worktree, str) or not os.path.isdir(repo_worktree):
            raise ValueError
        repo_worktrees[repo] = repo_worktree
        if not first_worktree:
            first_worktree = repo_worktree
    return first_worktree, repo_worktrees


def _resolve_verify_pairs(
    text: str,
    worktree: str,
    repo_worktrees: dict[str, str] | None,
) -> list[tuple[str, str]]:
    """Extract ``(command, cwd)`` pairs from the brief's Verify section."""
    brief_lib = load_brief_module()
    if repo_worktrees is not None and len(repo_worktrees) > 1:
        raw_pairs = brief_lib.verify_spec(text, repo_worktrees)
        return [(str(command), str(cwd)) for command, cwd in cast("list[tuple[str, str]]", raw_pairs)]
    commands, cwd = cast("tuple[list[str], str]", brief_lib.verify_spec(text, worktree))
    return [(command, cwd) for command in commands]


def _check_verify_depth() -> tuple[int, dict[str, str]] | None:
    """Validate recursion guard env var and return ``(depth, child_env)`` or ``None`` if exceeded."""
    try:
        depth = int(os.environ.get(VERIFY_DEPTH_ENV, "0"))
    except ValueError:
        depth = 0
    if depth >= VERIFY_MAX_DEPTH:
        print(
            f"agent-brief: nested agent-brief verify refused (depth {depth}, max {VERIFY_MAX_DEPTH})",
            file=sys.stderr,
        )
        return None
    child_env = dict(os.environ)
    child_env[VERIFY_DEPTH_ENV] = str(depth + 1)
    return depth, child_env


def _resolve_state_worktrees(root: str, task_id: str) -> tuple[str, dict[str, str] | None] | None:
    """Resolve worktree paths for ``verify``, printing an error and returning ``None`` on bad state."""
    state_path = os.path.join(root, "build", "tasks", task_id + ".json")
    if not os.path.isfile(state_path):
        return root, None
    try:
        first_worktree, repo_worktrees = _load_workspace_worktrees(state_path)
    except (OSError, ValueError, KeyError, TypeError):
        print(f"invalid workspace task state: {state_path}", file=sys.stderr)
        return None
    worktree = first_worktree if len(repo_worktrees) == 1 else root
    return worktree, repo_worktrees


def _run_verify_pairs(pairs: list[tuple[str, str]], child_env: dict[str, str]) -> int:
    """Execute Verify commands sequentially and print PASS/FAIL status lines."""
    for command, cwd in pairs:
        try:
            code = subprocess.run(["bash", "-c", command], cwd=cwd, env=child_env).returncode
        except OSError as exc:
            print(f"{exc}", file=sys.stderr)
            code = 1
        print(("Verify PASS: " if code == 0 else "Verify FAIL: ") + command, flush=True)
        if code:
            return code if 0 < code <= 125 else 1
    return 0


def verify(args: VerifyArgs) -> int:
    """Run the brief's ``## Verify`` commands in their resolved working directories.

    Args:
        args: parsed CLI arguments containing ``root``, ``id``, ``brief``, and optional ``index``.

    Returns:
        Exit code: 0 on pass, 2 on usage/parse/guard error, or failing command exit code.
    """
    depth_check = _check_verify_depth()
    if depth_check is None:
        return 2
    _, child_env = depth_check
    with open(args.brief, encoding="utf-8") as handle:
        text = handle.read()
    resolved = _resolve_state_worktrees(args.root, args.id)
    if resolved is None:
        return 2
    worktree, repo_worktrees = resolved
    brief_lib = load_brief_module()
    try:
        pairs = _resolve_verify_pairs(text, worktree, repo_worktrees)
    except brief_lib.BriefError as exc:
        print(str(exc), file=sys.stderr)
        return 2
    if not pairs:
        print("## Verify has no sh block or bullet commands", file=sys.stderr)
        return 2
    # Refuse before running anything: a Verify command that calls `agent-brief verify` would run this
    # same list again, forever (the 2026-11-10 oomd kill of 2605 processes).
    for command, _cwd in pairs:
        if SELF_REFERENCE.search(command):
            print("agent-brief: Verify command calls agent-brief verify (self-reference)", file=sys.stderr)
            return 2
    if args.index is not None:
        if not 1 <= args.index <= len(pairs):
            print(f"no Verify command {args.index} (the brief has {len(pairs)})", file=sys.stderr)
            return 2
        pairs = [pairs[args.index - 1]]
    return _run_verify_pairs(pairs, child_env)
