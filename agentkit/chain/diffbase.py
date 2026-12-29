"""Resolve the diff base for review and quality stages."""

from __future__ import annotations

import subprocess
from typing import NamedTuple


class DiffBase(NamedTuple):
    """Resolved diff base and optional fallback note."""

    commit: str
    note: str


def _git(worktree: str, *args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(["git", "-C", worktree, *args], capture_output=True, text=True)


def _merge_base(worktree: str, ref: str) -> str:
    proc = _git(worktree, "merge-base", "HEAD", ref)
    return proc.stdout.strip() if proc.returncode == 0 and proc.stdout.strip() else ""


def _commit(worktree: str, ref: str) -> str:
    proc = _git(worktree, "rev-parse", "-q", "--verify", ref + "^{commit}")
    return proc.stdout.strip() if proc.returncode == 0 and proc.stdout.strip() else ""


def _merge_refs(worktree: str, base_branch: str, rebase_ref: str, test_harness: bool, allow_local: bool) -> list[str]:
    """Return candidate refs whose merge-base with HEAD may be used."""
    origin = "origin/" + base_branch
    origin_exists = bool(_commit(worktree, origin) or _commit(worktree, "refs/remotes/" + origin))
    refs = [origin]
    if rebase_ref and rebase_ref != origin and not origin_exists:
        refs.append(rebase_ref)
    if test_harness:
        refs.append("refs/heads/" + base_branch)
    if allow_local:
        refs.extend(["refs/remotes/" + origin, base_branch, "refs/heads/" + base_branch])
    return refs


def _first_merge_base(worktree: str, refs: list[str]) -> str:
    """Return the first computable merge-base, or an empty string."""
    seen: set[str] = set()
    for ref in refs:
        if not ref or ref in seen:
            continue
        seen.add(ref)
        base = _merge_base(worktree, ref)
        if base:
            return base
    return ""


def _fallback_ref(
    worktree: str, base_branch: str, origin_exists: bool, rebase_ref: str, allow_local: bool
) -> DiffBase | None:
    """Return the fallback diff base and note when no merge-base exists."""
    origin = "origin/" + base_branch
    candidates: list[tuple[str, str]] = []
    if origin_exists:
        candidates.append((origin, "origin/" + base_branch))
    if rebase_ref:
        candidates.append((rebase_ref, rebase_ref))
    if allow_local:
        candidates.extend(
            [
                (base_branch, base_branch),
                ("refs/heads/" + base_branch, "refs/heads/" + base_branch),
                ("refs/remotes/" + origin, "origin/" + base_branch),
            ]
        )
    for ref, label in candidates:
        commit = _commit(worktree, ref)
        if commit:
            return DiffBase(commit, f"diff base: {label} (no merge-base)")
    return None


def resolve_diff_base(
    worktree: str,
    base_branch: str,
    rebase_ref: str = "",
    test_harness: bool = False,
    allow_local: bool = False,
) -> tuple[str, str]:
    """Return the commit to diff against and a fallback note.

    Args:
        worktree: Git worktree to inspect.
        base_branch: Configured base branch name.
        rebase_ref: Commit fetched by the rebase stage, if any.
        test_harness: Whether the local base branch may stand in during smoke tests.
        allow_local: Whether quality may fall back to local base refs.

    Returns:
        Tuple ``(base_commit, note)``. ``note`` is empty when a merge-base was
        computed; when none exists the existing base ref is used and the note
        names it (``diff base: origin/<base> (no merge-base)``).

    Raises:
        ValueError: No base ref can be resolved in the worktree.
    """
    refs = _merge_refs(worktree, base_branch, rebase_ref, test_harness, allow_local)
    base = _first_merge_base(worktree, refs)
    if base:
        return base, ""
    origin = "origin/" + base_branch
    origin_exists = bool(_commit(worktree, origin) or _commit(worktree, "refs/remotes/" + origin))
    fallback = _fallback_ref(worktree, base_branch, origin_exists, rebase_ref, allow_local)
    if fallback is not None:
        return fallback.commit, fallback.note
    raise ValueError(f"cannot resolve base branch {base_branch!r} in {worktree}")


__all__ = ["DiffBase", "resolve_diff_base"]
