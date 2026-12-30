"""Build a clean rewritten public repository using git-filter-repo."""

from __future__ import annotations

import os
import shutil
import subprocess
import sys
import tempfile
from dataclasses import dataclass
from pathlib import Path

from agentkit.public._git import REV_PARSE, branch_ref, run_git
from agentkit.public.config import (
    CONFIG_DIR_NAME,
    DEFAULT_BRANCH,
    DROPPED_PATHS_FILENAME,
    MAILMAP_FILENAME,
    REPLACEMENTS_FILENAME,
    TEXT_ENCODING,
    SyncConfig,
    render_filter_repo_replacements,
)

QUIET_FLAG = "--quiet"


class BuildError(RuntimeError):
    """Raised when building the rewritten public repository cannot proceed."""


@dataclass(frozen=True)
class BuildResult:
    """Summary of a completed public-sync build."""

    source_repo: Path
    output_dir: Path
    branch: str
    source_commit: str
    commits_before: int
    commits_after: int
    left_behind_branches: tuple[tuple[str, str], ...]
    left_behind_worktrees: tuple[tuple[str, str], ...]


def _run_git(repo_dir: Path, arguments: list[str], check: bool = True) -> subprocess.CompletedProcess[str]:
    """Run a git command inside ``repo_dir`` and raise ``BuildError`` on failure when ``check`` is True."""
    return run_git(repo_dir, arguments, BuildError, check=check)


def find_filter_repo(source_repo: Path) -> Path:
    """Locate the ``git-filter-repo`` executable.

    Lookup order: ``AGENT_KIT_FILTER_REPO``, sibling of current Python executable,
    ``<source_repo>/.venv/bin/git-filter-repo``, then ``PATH``.

    Args:
        source_repo: Source repository root used as fallback for ``.venv``.

    Returns:
        Path to an executable ``git-filter-repo`` binary.

    Raises:
        BuildError: If ``git-filter-repo`` cannot be found.
    """
    override = os.environ.get("AGENT_KIT_FILTER_REPO")
    if override:
        candidate = Path(override)
        if candidate.is_file() and os.access(candidate, os.X_OK):
            return candidate
        raise BuildError(f"AGENT_KIT_FILTER_REPO is not executable: {candidate}")
    candidates = [
        Path(sys.executable).parent / "git-filter-repo",
        source_repo / ".venv" / "bin" / "git-filter-repo",
        Path(__file__).resolve().parents[2] / ".venv" / "bin" / "git-filter-repo",
    ]
    for candidate in candidates:
        if candidate.is_file() and os.access(candidate, os.X_OK):
            return candidate
    found = shutil.which("git-filter-repo")
    if found:
        return Path(found)
    raise BuildError("git-filter-repo not found (run 'uv sync --dev' or set AGENT_KIT_FILTER_REPO)")


def check_branch_up_to_date(source_repo: Path, branch: str) -> str:
    """Verify the target branch exists and is not behind ``origin/<branch>``.

    Args:
        source_repo: Source git repository root.
        branch: Local branch name to rewrite (default ``main``).

    Returns:
        Full 40-character commit hash of ``refs/heads/<branch>``.

    Raises:
        BuildError: If the branch does not exist or is behind ``origin/<branch>``.
    """
    head_ref = branch_ref(branch)
    verify = _run_git(source_repo, [REV_PARSE, "--verify", f"{head_ref}^{{commit}}"], check=False)
    if verify.returncode != 0:
        raise BuildError(f"branch not found in source repo: {branch}")
    source_commit = verify.stdout.strip()
    origin_ref = f"refs/remotes/origin/{branch}"
    origin_verify = _run_git(source_repo, [REV_PARSE, "--verify", f"{origin_ref}^{{commit}}"], check=False)
    if origin_verify.returncode == 0:
        behind_out = _run_git(source_repo, ["rev-list", "--count", f"{head_ref}..{origin_ref}"]).stdout.strip()
        behind_count = int(behind_out)
        if behind_count > 0:
            raise BuildError(
                f"refusing to build: {branch} is behind origin/{branch} by {behind_count} commit(s); pull first"
            )
    return source_commit


def collect_left_behind(
    source_repo: Path, branch: str
) -> tuple[tuple[tuple[str, str], ...], tuple[tuple[str, str], ...]]:
    """List local branches and worktrees that will not be included in the rewritten copy.

    Args:
        source_repo: Source git repository root.
        branch: Branch being exported (excluded from the left-behind lists).

    Returns:
        Tuple of ``(branches, worktrees)``, where branches are ``(name, short_sha)`` and
        worktrees are ``(path, branch_or_detached)``.
    """
    branches_raw = _run_git(
        source_repo,
        ["for-each-ref", "--format=%(refname:short)\t%(objectname:short)", "refs/heads"],
    ).stdout
    left_branches: list[tuple[str, str]] = []
    for line in branches_raw.splitlines():
        if "\t" not in line:
            continue
        ref_name, short_hash = line.split("\t", 1)
        if ref_name != branch:
            left_branches.append((ref_name, short_hash))
    left_branches.sort()
    worktrees = _parse_left_behind_worktrees(source_repo, branch)
    return tuple(left_branches), tuple(worktrees)


def _parse_left_behind_worktrees(source_repo: Path, branch: str) -> list[tuple[str, str]]:
    """Parse ``git worktree list --porcelain`` for worktrees not checked out on ``branch``."""
    porcelain = _run_git(source_repo, ["worktree", "list", "--porcelain"]).stdout
    target_ref = branch_ref(branch)
    left_worktrees: list[tuple[str, str]] = []
    current_path = ""
    current_branch = "detached"
    for line in [*porcelain.splitlines(), ""]:
        if line.startswith("worktree "):
            current_path = line[9:]
            current_branch = "detached"
        elif line.startswith("branch "):
            current_branch = line[7:]
        elif not line and current_path:
            if current_branch != target_ref:
                label = current_branch.removeprefix("refs/heads/")
                left_worktrees.append((current_path, label))
            current_path = ""
    left_worktrees.sort()
    return left_worktrees


def _validate_output_dir(output_dir: Path) -> bool:
    """Validate output_dir is absent or empty; return True if it already existed."""
    if not output_dir.exists():
        return False
    if not output_dir.is_dir():
        raise BuildError(f"output path exists and is not a directory: {output_dir}")
    if any(output_dir.iterdir()):
        raise BuildError(f"output directory is not empty: {output_dir}")
    return True


def _write_filter_inputs(work_dir: Path, config: SyncConfig) -> tuple[Path, Path, Path | None]:
    """Write normalized mailmap, replacement, and drop-path files for ``git-filter-repo``."""
    config_work = work_dir / CONFIG_DIR_NAME
    config_work.mkdir(parents=True, exist_ok=True)
    mailmap_path = config_work / MAILMAP_FILENAME
    mailmap_path.write_text(config.mailmap_raw.strip() + "\n", encoding=TEXT_ENCODING)
    replacements_path = config_work / REPLACEMENTS_FILENAME
    replacements_path.write_text(render_filter_repo_replacements(config.replacements), encoding=TEXT_ENCODING)
    dropped_path: Path | None = None
    if config.dropped_paths:
        dropped_path = config_work / DROPPED_PATHS_FILENAME
        dropped_path.write_text("\n".join(config.dropped_paths) + "\n", encoding=TEXT_ENCODING)
    return mailmap_path, replacements_path, dropped_path


def _run_filter_repo(
    filter_repo_bin: Path,
    stage_repo: Path,
    mailmap_path: Path,
    replacements_path: Path,
    dropped_path: Path | None,
) -> None:
    """Invoke ``git-filter-repo`` inside the temporary staging repository."""
    command = [
        str(filter_repo_bin),
        "--force",
        "--mailmap",
        str(mailmap_path),
        "--replace-text",
        str(replacements_path),
        "--replace-message",
        str(replacements_path),
    ]
    if dropped_path is not None:
        command.extend(["--invert-paths", "--paths-from-file", str(dropped_path)])
    result = subprocess.run(
        command,
        cwd=stage_repo,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        check=False,
    )
    if result.returncode != 0:
        detail = (result.stderr or result.stdout).strip()
        raise BuildError(f"git-filter-repo failed (exit {result.returncode}): {detail}")


def _export_clean_repo(stage_repo: Path, output_dir: Path, branch: str) -> None:
    """Fetch only refs/heads/<branch> into a brand-new repo so no stale objects or reflogs survive."""
    output_dir.mkdir(parents=True, exist_ok=True)
    _run_git(output_dir, ["init", QUIET_FLAG, "--initial-branch", branch])
    _run_git(output_dir, ["fetch", "--no-tags", QUIET_FLAG, str(stage_repo), branch_ref(branch)])
    _run_git(output_dir, ["checkout", QUIET_FLAG, "-B", branch, "FETCH_HEAD"])
    git_dir = output_dir / ".git"
    for ephemeral in (git_dir / "FETCH_HEAD", git_dir / "ORIG_HEAD"):
        if ephemeral.exists():
            ephemeral.unlink()
    logs_dir = git_dir / "logs"
    if logs_dir.exists():
        shutil.rmtree(logs_dir)


def _cleanup_partial_output(output_dir: Path, existed_before: bool) -> None:
    """Remove partial files if a build aborts midway, keeping pre-existing empty dirs empty."""
    if not output_dir.exists():
        return
    if existed_before:
        for child in output_dir.iterdir():
            if child.is_dir() and not child.is_symlink():
                shutil.rmtree(child, ignore_errors=True)
            else:
                child.unlink(missing_ok=True)
    else:
        shutil.rmtree(output_dir, ignore_errors=True)


def build_public_repo(
    source_repo: Path,
    output_dir: Path,
    config: SyncConfig,
    branch: str = DEFAULT_BRANCH,
) -> BuildResult:
    """Produce a rewritten public copy of ``branch`` at ``output_dir``.

    Never modifies ``source_repo``. Only objects reachable from ``refs/heads/<branch>``
    after rewriting are copied into ``output_dir``, with no remotes, tags, stashes,
    notes, reflogs, or unreachable objects.

    Args:
        source_repo: Source git repository root.
        output_dir: Target directory (must not exist or must be empty).
        config: Validated ``SyncConfig`` with mailmap, replacements, and dropped paths.
        branch: Local branch name to rewrite (default ``main``).

    Returns:
        ``BuildResult`` summarizing commits before/after and left-behind branches/worktrees.

    Raises:
        BuildError: If preconditions fail or ``git-filter-repo`` returns an error.
    """
    resolved_source = source_repo.resolve()
    resolved_output = output_dir.resolve()
    if resolved_output == resolved_source:
        raise BuildError("output directory cannot be the source repository")
    existed_before = _validate_output_dir(resolved_output)
    if not config.mailmap_entries:
        raise BuildError("mailmap has no entries")
    if not config.replacements:
        raise BuildError("replacements list is empty")
    filter_repo_bin = find_filter_repo(resolved_source)
    source_commit = check_branch_up_to_date(resolved_source, branch)
    commits_before = int(_run_git(resolved_source, ["rev-list", "--count", branch_ref(branch)]).stdout.strip())
    left_branches, left_worktrees = collect_left_behind(resolved_source, branch)

    try:
        with tempfile.TemporaryDirectory(prefix="agent-public-sync-") as work_root_name:
            work_root = Path(work_root_name)
            mailmap_path, replacements_path, dropped_path = _write_filter_inputs(work_root, config)
            stage_repo = work_root / "stage"
            stage_repo.mkdir()
            _run_git(stage_repo, ["init", QUIET_FLAG, "--initial-branch", branch])
            _run_git(stage_repo, ["fetch", "--no-tags", QUIET_FLAG, str(resolved_source), branch_ref(branch)])
            _run_git(stage_repo, ["checkout", QUIET_FLAG, "-B", branch, "FETCH_HEAD"])
            _run_filter_repo(filter_repo_bin, stage_repo, mailmap_path, replacements_path, dropped_path)
            _export_clean_repo(stage_repo, resolved_output, branch)
    except Exception:
        _cleanup_partial_output(resolved_output, existed_before)
        raise

    commits_after = int(_run_git(resolved_output, ["rev-list", "--count", branch_ref(branch)]).stdout.strip())
    return BuildResult(
        source_repo=resolved_source,
        output_dir=resolved_output,
        branch=branch,
        source_commit=source_commit,
        commits_before=commits_before,
        commits_after=commits_after,
        left_behind_branches=left_branches,
        left_behind_worktrees=left_worktrees,
    )
