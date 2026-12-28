"""Git ref queries and task worktree path resolution for brief lint."""

from __future__ import annotations

import json
import os
import subprocess
from typing import cast


def git(repo: str, *args: str) -> subprocess.CompletedProcess[str]:
    """Run a read-only git command inside ``repo`` and capture decoded text output.

    Args:
        repo: filesystem path to the git repository.
        *args: git subcommand and arguments.

    Returns:
        CompletedProcess with stdout/stderr decoded as text.
    """
    return subprocess.run(["git", "-C", repo, *args], capture_output=True, text=True, errors="replace")


class Ref:
    """One repository's base or branch ref and the read-only queries lint needs."""

    def __init__(self, repo: str, base: str, name: str | None = None) -> None:
        """Initialise a ref reference for ``repo``.

        Args:
            repo: filesystem path to the git repository.
            base: base branch name (used when ``name`` is omitted).
            name: explicit full git ref name, or ``None`` to derive from ``origin``/``heads``.
        """
        self.repo = repo
        self.base = base
        self.label = repo
        self.valid = False
        if name is None:
            remotes = git(repo, "remote").stdout.split()
            prefix = "refs/remotes/origin/" if "origin" in remotes else "refs/heads/"
            name = prefix + base
        self.name = name

    def exists(self) -> bool:
        """Return True when the ref resolves in git."""
        return git(self.repo, "rev-parse", "--verify", "--quiet", self.name).returncode == 0

    def resolve(self) -> None:
        """Probe the ref once so failed refs answer empty for subsequent queries."""
        self.valid = self.exists()

    def kind(self, path: str) -> str:
        """Return the git object type (``blob``, ``tree``, ``commit``) at ``path``, or ``""``.

        Args:
            path: repo-relative POSIX path to inspect.

        Returns:
            Git object kind string, or empty string when missing or invalid.
        """
        if not self.valid or not path or path.startswith("/") or ".." in path.split("/"):
            return ""
        result = git(self.repo, "cat-file", "-t", f"{self.name}:{path}")
        if result.returncode != 0:
            return ""
        value = result.stdout.strip()
        return value if value in ("blob", "tree", "commit") else ""

    def show(self, path: str) -> str | None:
        """Return file contents at ``path`` on this ref, or ``None`` if absent.

        Args:
            path: repo-relative POSIX path to read.

        Returns:
            File contents as text, or ``None`` if missing or invalid.
        """
        if not self.valid or not path or path.startswith("/") or ".." in path.split("/"):
            return None
        result = git(self.repo, "show", f"{self.name}:{path}")
        if result.returncode != 0:
            return None
        return result.stdout


def load_worktrees(root: str, workspace: bool, task_id: str, worktree: str) -> dict[str, str]:
    """Return task worktree paths keyed by relative repo name (``""`` in repo mode).

    Args:
        root: repository or workspace root directory.
        workspace: True when linting in multi-repo workspace mode.
        task_id: task identifier used to locate ``build/tasks/<id>.json`` in workspace mode.
        worktree: explicit repo-mode worktree path, if any.

    Returns:
        Mapping of relative repository path to existing worktree directory path.
    """
    if not workspace:
        return {"": worktree} if worktree else {}
    state_path = os.path.join(root, "build", "tasks", task_id + ".json")
    try:
        with open(state_path, encoding="utf-8") as handle:
            raw: object = json.load(handle)
        if not isinstance(raw, dict):
            return {}
        state = cast("dict[str, object]", raw)
        raw_items = state["repos"] if "repos" in state else [{"repo": state["repo"], "worktree": state["worktree"]}]
        if not isinstance(raw_items, list):
            return {}
        return _extract_valid_worktrees(cast("list[object]", raw_items))
    except (OSError, ValueError, KeyError, TypeError):
        return {}


def _extract_valid_worktrees(items: list[object]) -> dict[str, str]:
    """Build a ``repo -> worktree`` mapping keeping only existing directories."""
    result: dict[str, str] = {}
    for item in items:
        if not isinstance(item, dict):
            continue
        entry = cast("dict[str, object]", item)
        repo = entry.get("repo")
        wt_path = entry.get("worktree")
        if isinstance(repo, str) and isinstance(wt_path, str) and os.path.isdir(wt_path):
            result[repo] = wt_path
    return result


def worktree_in(worktree: str, path: str) -> str | None:
    """Resolve ``path`` inside ``worktree``, returning ``None`` on missing files or traversal.

    Args:
        worktree: worktree root directory.
        path: repo-relative path to check.

    Returns:
        Existing path inside ``worktree``, or ``None``.
    """
    if not worktree or not path or path.startswith("/") or ".." in path.split("/"):
        return None
    full = os.path.join(worktree, path)
    if not os.path.exists(full):
        return None
    root = os.path.realpath(worktree)
    try:
        inside = os.path.commonpath((root, os.path.realpath(full))) == root
    except ValueError:
        inside = False
    return full if inside else None


def workspace_root_path(root: str, workspace: bool, path: str) -> bool:
    """Return True when ``path`` resolves to an existing entry inside workspace ``root``.

    Args:
        root: workspace root directory.
        workspace: True when in workspace mode.
        path: candidate path relative to ``root``.

    Returns:
        True when ``workspace`` is True and the resolved path exists under ``root``.
    """
    if not workspace:
        return False
    try:
        real_root = os.path.realpath(root)
        real_path = os.path.realpath(os.path.join(root, path))
        if os.path.commonpath((real_root, real_path)) != real_root:
            return False
    except ValueError:
        return False
    return os.path.exists(real_path)
