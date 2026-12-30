"""Record loading, timestamp parsing, repo detection and symlink-safe log reads."""

from __future__ import annotations

import contextlib
import datetime
import json
import os
import re
from typing import Any, cast

from agentkit.snapshot.compat import chain_registry, config, redact, safefile

ID = re.compile(r"^[A-Za-z0-9._-]+$")
RUNS = os.environ.get("AGENT_RUNS_DIR") or os.path.expanduser("~/.agent-runs")
NOW = datetime.datetime.now(datetime.UTC)
TITLES = os.path.join(RUNS, ".titles.json")


def timestamp(value: object) -> datetime.datetime:
    """Parse an ISO-8601 timestamp string into a UTC ``datetime``, or ``datetime.min`` on failure.

    Args:
        value: ISO-8601 timestamp string (or arbitrary non-string input).

    Returns:
        Timezone-aware UTC ``datetime``.
    """
    if not isinstance(value, str):
        return datetime.datetime.min.replace(tzinfo=datetime.UTC)
    try:
        parsed = datetime.datetime.fromisoformat(value.replace("Z", "+00:00"))
        return parsed.replace(tzinfo=datetime.UTC) if parsed.tzinfo is None else parsed
    except (ValueError, TypeError, AttributeError):
        return datetime.datetime.min.replace(tzinfo=datetime.UTC)


def inside(root: object, path: object) -> bool:
    """Return True when resolved ``path`` lies within resolved ``root``.

    Args:
        root: base directory path.
        path: candidate path to verify containment for.

    Returns:
        True if ``path`` is inside ``root`` after resolving symlinks.
    """
    if not isinstance(root, str) or not isinstance(path, str):
        return False
    try:
        real_root = os.path.realpath(root)
        real_path = os.path.realpath(path)
        return os.path.commonpath((real_root, real_path)) == real_root
    except (OSError, ValueError, TypeError):
        return False


def pm_paths(root: str) -> tuple[str, list[str]]:
    """Return the configured PM directory and the directories PM files may be read from.

    Args:
        root: repository or workspace root.

    Returns:
        ``(pm_dir, bases)``; ``bases`` is ``root`` plus any PM or briefs directory configured outside it.
    """
    try:
        mode = "workspace" if config.workspace_header(os.path.join(root, ".agent-kit.toml")) else "repo"
        values = config.load(root, mode)
        pm_dir, briefs_dir = str(values["pm.pm_dir"]), str(values["pm.briefs_dir"])
    except (config.ConfigError, OSError, ValueError):
        # Unreadable config: keep the default in-repo layout, so snapshots of such repos still work.
        pm_dir = briefs_dir = os.path.join(root, "docs")
    prefix = os.path.join(os.path.normpath(root), "")
    return pm_dir, [root] + [path for path in (pm_dir, briefs_dir) if not os.path.join(path, "").startswith(prefix)]


def contained(bases: list[str], path: object) -> bool:
    """Return True when ``path`` lies within one of ``bases``.

    Args:
        bases: allowed directories from :func:`pm_paths`.
        path: candidate path.
    """
    return any(inside(base, path) for base in bases)


def report_paths(root: str, ident: str, archived: bool = True) -> list[str]:
    """Return existing report files for ``ident``, newest location first.

    Args:
        root: repository or workspace root.
        ident: validated chain identifier.
        archived: also look under ``<pm_dir>/archive/reports``.

    Returns:
        Contained files; an external PM directory also has the worker's ``build/reports`` copy.
    """
    pm_dir, bases = pm_paths(root)
    name = ident + ".md"
    paths = [os.path.join(pm_dir, "reports", name)]
    # pm_paths lists pm_dir after root only for an external hub; its in-progress report is still in the repo's
    # build/reports, so that copy is read before the closed ones.
    if pm_dir in bases[1:]:
        paths.insert(0, os.path.join(root, "build", "reports", name))
    if archived:
        paths.append(os.path.join(pm_dir, "archive", "reports", name))
    return [path for path in paths if contained(bases, path) and os.path.isfile(path)]


def chain_end(record: dict[str, Any]) -> str | None:
    """Return the completion timestamp for a terminal chain record, or ``None``.

    Args:
        record: chain record dictionary.

    Returns:
        ISO timestamp string when ended or terminal, else ``None``.
    """
    state = record.get("state")
    ended = record.get("ended")
    if isinstance(ended, str) and ended:
        return ended
    if isinstance(state, str) and state.startswith(("READY", "NEEDS-PM", "FAILED")):
        phase_started = record.get("phase_started")
        return phase_started if isinstance(phase_started, str) else None
    return None


def logs_fd(root: str) -> int:
    """Open ``<root>/build/logs`` without creating directories or following symlinks.

    Args:
        root: repository root directory.

    Returns:
        Open directory file descriptor for ``build/logs``.
    """
    flags = os.O_RDONLY | safefile.DIRECTORY | safefile.NOFOLLOW
    directory = os.open(root, flags)
    try:
        for name in ("build", "logs"):
            child = os.open(name, flags, dir_fd=directory)
            os.close(directory)
            directory = child
        return directory
    except BaseException:
        os.close(directory)
        raise


def safe_file(root: str, name: str) -> int:
    """Open ``<root>/build/logs/<name>`` read-only without following symlinks.

    Args:
        root: repository root directory.
        name: filename inside ``build/logs``.

    Returns:
        Open file descriptor for the regular file.
    """
    with open(os.devnull, "w", encoding="utf-8") as sink, contextlib.redirect_stderr(sink):
        directory = logs_fd(root)
        try:
            return safefile.open_file(directory, name, os.O_RDONLY)
        finally:
            os.close(directory)


def safe_read(root: str, name: str, lines: bool = False, full: bool = False) -> str | None:
    """Read and redact ``<root>/build/logs/<name>`` with optional line and 64 KiB tail caps.

    Args:
        root: repository root directory.
        name: filename inside ``build/logs``.
        lines: when True (and ``full`` is False), keep only the last 200 lines.
        full: when True, return the full redacted contents without truncation.

    Returns:
        Redacted text string, or ``None`` if unreadable or unsafe.
    """
    try:
        with os.fdopen(safe_file(root, name), "rb") as handle:
            data = handle.read().decode("utf-8", "replace")
        data = redact.redact(data, limit=None)
        if full:
            return data
        if lines:
            data = "".join(data.splitlines(keepends=True)[-200:])
        return data.encode("utf-8")[-65536:].decode("utf-8", "ignore")
    except (OSError, ValueError, TypeError, SystemExit):
        return None


def _gitdir_main_repo_name(marker: str) -> str | None:
    """Resolve the main repository basename from a git worktree ``.git`` pointer file."""
    try:
        with open(marker, encoding="utf-8", errors="replace") as handle:
            first = handle.readline().strip()
    except OSError:
        first = ""
    if first.startswith("gitdir:"):
        gitdir = os.path.normpath(first[7:].strip())
        parts = gitdir.split(os.sep)
        if ".git" in parts:
            index = len(parts) - 1 - parts[::-1].index(".git")
            main_path = os.sep.join(parts[:index])
            if main_path:
                return os.path.basename(main_path)
    return None


def repo_name(path: object) -> str | None:
    """Return the basename of the main git repository holding ``path`` without spawning git.

    Args:
        path: filesystem path inside a repository or worktree.

    Returns:
        Repository basename, or ``None`` for empty/non-string input.
    """
    if not isinstance(path, str) or not path:
        return None
    here = os.path.abspath(path)
    current = here
    while True:
        marker = os.path.join(current, ".git")
        if os.path.isdir(marker):
            return os.path.basename(current) or os.path.basename(here)
        if os.path.isfile(marker):
            return _gitdir_main_repo_name(marker) or os.path.basename(current) or os.path.basename(here)
        parent = os.path.dirname(current)
        if parent == current:
            return os.path.basename(here) or here
        current = parent


def mtime(root: str, name: str) -> int | None:
    """Return ``st_mtime_ns`` for ``<root>/build/logs/<name>``, or ``None`` if absent/unsafe.

    Args:
        root: repository root directory.
        name: filename inside ``build/logs``.

    Returns:
        Modification time in nanoseconds, or ``None``.
    """
    try:
        fd = safe_file(root, name)
        try:
            return os.fstat(fd).st_mtime_ns
        finally:
            os.close(fd)
    except (OSError, ValueError, TypeError, SystemExit):
        return None


def is_subagent(record: dict[str, Any]) -> bool:
    """Return True when ``record`` represents a Claude subagent rather than an agent-kit worker.

    Args:
        record: run record dictionary.

    Returns:
        True for Claude subagent records.
    """
    log = record.get("log")
    return record.get("agent") == "claude" and ("agentId" in record or (isinstance(log, str) and "/subagents/" in log))


def run_record(ident: str) -> dict[str, Any] | None:
    """Load ``<RUNS>/<ident>.run.json`` if present and valid.

    Args:
        ident: run identifier.

    Returns:
        Parsed run record dictionary, or ``None`` on read/parse error.
    """
    try:
        with open(os.path.join(RUNS, ident + ".run.json"), encoding="utf-8") as handle:
            record: object = json.load(handle)
        return cast("dict[str, Any]", record) if isinstance(record, dict) else None
    except (OSError, ValueError):
        return None


def records(subdir: str, suffix: str, chain: bool = False) -> tuple[list[dict[str, Any]], int]:
    """Load all valid JSON records matching ``suffix`` from ``<RUNS>/<subdir>``.

    Args:
        subdir: relative subdirectory under ``RUNS`` (e.g. ``""``, ``"chains"``, ``"archive"``).
        suffix: filename suffix (e.g. ``".run.json"`` or ``".json"``).
        chain: when True, load through ``chain_registry.read``.

    Returns:
        Tuple of ``(valid_records, skipped_count)``.
    """
    directory = os.path.join(RUNS, subdir)
    try:
        names = os.listdir(directory)
    except FileNotFoundError:
        return [], 0
    result: list[dict[str, Any]] = []
    skipped = 0
    for name in names:
        if not name.endswith(suffix):
            continue
        record = _load_one_record(directory, name, suffix, chain)
        if record is None:
            skipped += 1
        else:
            result.append(record)
    return result, skipped


def _load_one_record(directory: str, name: str, suffix: str, chain: bool) -> dict[str, Any] | None:
    """Load and validate one run or chain JSON record, returning ``None`` on error."""
    ident = name[: -len(suffix)]
    try:
        if not ID.fullmatch(ident):
            raise ValueError("bad id")
        path = os.path.join(directory, name)
        if chain:
            record: object = chain_registry.read(path)
        else:
            with open(path, encoding="utf-8") as handle:
                record = json.load(handle)
        if not isinstance(record, dict) or cast("dict[str, Any]", record).get("id") != ident:
            raise ValueError("bad record")
        return cast("dict[str, Any]", record)
    except (OSError, ValueError, TypeError, KeyError, OverflowError, RecursionError):
        return None


def recent(record: dict[str, Any], state: object) -> bool:
    """Return True when a record is still running or finished/started within the last 7 days.

    Args:
        record: run or chain record dictionary.
        state: derived status or chain state string.

    Returns:
        True if the record belongs in the 7-day window.
    """
    stamp = chain_end(record) or record.get("ended") or record.get("started")
    return state == "running" or timestamp(stamp) >= NOW - datetime.timedelta(days=7)
