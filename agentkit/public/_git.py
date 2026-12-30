"""Shared subprocess helper for git commands in ``agentkit.public``."""

from __future__ import annotations

import subprocess
from pathlib import Path

REV_PARSE = "rev-parse"
REMOTE = "remote"
BRANCH_REF_PREFIX = "refs/heads/"
HEAD_REF = "HEAD"


def branch_ref(branch: str) -> str:
    """Return the full local branch ref name for ``branch``.

    Args:
        branch: Short branch name.

    Returns:
        Full ``refs/heads/<branch>`` ref name.
    """
    return f"{BRANCH_REF_PREFIX}{branch}"


def run_git(
    repo_dir: Path,
    arguments: list[str],
    error_type: type[RuntimeError],
    check: bool = True,
) -> subprocess.CompletedProcess[str]:
    """Run a git command inside ``repo_dir`` and raise ``error_type`` on failure.

    Args:
        repo_dir: Working directory for the git command.
        arguments: Arguments passed after ``git``.
        error_type: Exception class raised when ``check`` is True and exit status is non-zero.
        check: Whether to raise ``error_type`` on non-zero exit status.

    Returns:
        Completed subprocess result with decoded text stdout and stderr.
    """
    result = subprocess.run(
        ["git", *arguments],
        cwd=repo_dir,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        check=False,
    )
    if check and result.returncode != 0:
        detail = (result.stderr or result.stdout).strip()
        raise error_type(f"git {' '.join(arguments)} failed: {detail}")
    return result
