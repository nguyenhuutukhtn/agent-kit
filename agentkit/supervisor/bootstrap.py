"""Bootstrap fd 9 for build/logs, archive old run records, and re-exec agent-run."""

from __future__ import annotations

import contextlib
import datetime
import importlib.util
import json
import os
import stat
import sys
import time
from typing import Protocol, cast

_NOFOLLOW = getattr(os, "O_NOFOLLOW", 0)
_DIRECTORY = getattr(os, "O_DIRECTORY", 0)


class BootstrapError(Exception):
    """Bootstrap failure carrying a stderr message (optional) and process exit code."""

    def __init__(self, message: str = "", code: int = 2) -> None:
        """Store the user-facing error message and exit code.

        Args:
            message: Error line written to stderr when non-empty.
            code: Process exit status to return.
        """
        super().__init__(message)
        self.message = message
        self.code = code


class _ConfigModule(Protocol):
    ConfigError: type[Exception]

    def resolve_root(self) -> tuple[str, str]:
        """Resolve the workspace/repo root and mode."""
        ...

    def load(self, root: str, mode: str) -> object:
        """Load and validate configuration for root and mode.

        Args:
            root: Repository or workspace root directory.
            mode: Configuration mode ('repo' or 'workspace').
        """
        ...


def _load_config_module(script: str, lib_directory: str | None = None) -> _ConfigModule:
    """Import lib/config.py from the checkout or fallback AGENT_KIT_LIB."""
    source = os.path.realpath(os.path.abspath(script))
    config_path = os.path.join(os.path.dirname(os.path.dirname(source)), "lib", "config.py")
    if not os.path.isfile(config_path):
        fallback_lib = (
            lib_directory or os.environ.get("AGENT_KIT_LIB") or os.path.expanduser("~/.local/share/agent-kit/lib")
        )
        config_path = os.path.join(fallback_lib, "config.py")
    spec = importlib.util.spec_from_file_location("agentkit_supervisor_config", config_path)
    if spec is None or spec.loader is None:
        raise ImportError(f"cannot load config from {config_path}")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return cast(_ConfigModule, module)


def resolve_repo_root(script: str, lib_directory: str | None = None) -> str:
    """Resolve and validate the repository/workspace root using lib/config.py.

    Args:
        script: Path to the invoked agent-run script.
        lib_directory: Optional fallback directory containing config.py.
    """
    try:
        config_module = _load_config_module(script, lib_directory)
    except (OSError, ImportError) as error:
        raise BootstrapError("", 2) from error
    try:
        root, mode = config_module.resolve_root()
        config_module.load(root, mode)
    except config_module.ConfigError as error:
        raise BootstrapError(f"agent-kit: {error}", 2) from error
    except OSError as error:
        raise BootstrapError("", 2) from error
    return root


def open_logs_descriptor(root: str, target_descriptor: int = 9) -> int:
    """Safely open root/build/logs without following symlinks and dup onto target_descriptor.

    Args:
        root: Resolved repository or workspace root path.
        target_descriptor: File descriptor number to duplicate onto.
    """
    flags = os.O_RDONLY | _DIRECTORY | _NOFOLLOW
    descriptor = os.open(root, flags)
    try:
        for component in ("build", "logs"):
            try:
                metadata = os.stat(component, dir_fd=descriptor, follow_symlinks=False)
            except FileNotFoundError:
                os.mkdir(component, 0o755, dir_fd=descriptor)
                metadata = os.stat(component, dir_fd=descriptor, follow_symlinks=False)
            if stat.S_ISLNK(metadata.st_mode) or not stat.S_ISDIR(metadata.st_mode):
                raise BootstrapError(f"agent-run: refusing unsafe directory: {component}", 2)
            child = os.open(component, flags, dir_fd=descriptor)
            os.close(descriptor)
            descriptor = child
        os.dup2(descriptor, target_descriptor)
        return target_descriptor
    finally:
        if descriptor != target_descriptor:
            os.close(descriptor)


def _parse_ended_timestamp(record: dict[object, object]) -> datetime.datetime | None:
    """Return timezone-aware ended datetime for finished records, else None."""
    status = record.get("status")
    if not isinstance(status, str) or not status.strip() or status == "running":
        return None
    ended = record.get("ended")
    if not isinstance(ended, str):
        return None
    try:
        when = datetime.datetime.strptime(ended, "%Y-%m-%dT%H:%M:%S%z")
    except ValueError:
        when = datetime.datetime.fromisoformat(ended.replace("Z", "+00:00"))
    return when if when.tzinfo is not None else None


def _should_archive(entry: os.DirEntry[str], cutoff: float) -> datetime.datetime | None:
    """Return ended timestamp if entry is an old ended regular run file."""
    metadata = entry.stat(follow_symlinks=False)
    if not stat.S_ISREG(metadata.st_mode) or metadata.st_mtime >= cutoff:
        return None
    with open(entry.path, encoding="utf-8") as handle:
        loaded: object = json.load(handle)
    if not isinstance(loaded, dict):
        return None
    when = _parse_ended_timestamp(cast(dict[object, object], loaded))
    if when is None or when.timestamp() >= cutoff:
        return None
    return when


def _move_to_archive(entry: os.DirEntry[str], runs_directory: str, when: datetime.datetime) -> bool:
    """Atomically link entry into archive/ without following symlinks and unlink original."""
    archive = os.path.join(runs_directory, "archive")
    if os.path.realpath(os.path.abspath(runs_directory)) != os.path.abspath(runs_directory):
        return False
    with contextlib.suppress(FileExistsError):
        os.mkdir(archive, 0o755)
    if not stat.S_ISDIR(os.stat(archive, follow_symlinks=False).st_mode):
        return False
    archive_descriptor = os.open(archive, os.O_RDONLY | _DIRECTORY | _NOFOLLOW)
    try:
        suffix = when.strftime("%Y%m%dT%H%M%S%z")
        stem = entry.name[:-9]
        for number in range(101):
            if number == 0:
                name = entry.name
            else:
                extra = f"-{number}" if number > 1 else ""
                name = f"{stem}-{suffix}{extra}.run.json"
            try:
                os.link(entry.path, name, dst_dir_fd=archive_descriptor, follow_symlinks=False)
            except FileExistsError:
                continue
            os.unlink(entry.path)
            return True
    finally:
        os.close(archive_descriptor)
    return False


def archive_old_records(
    runs_directory: str,
    skip_name: str = "",
    *,
    now: float | None = None,
    limit: int = 100,
) -> int:
    """Move up to limit ended run records older than 7 days into archive/.

    Args:
        runs_directory: Registry directory holding *.run.json files.
        skip_name: Optional run filename to exclude from archiving.
        now: Optional epoch seconds used instead of current wall time.
        limit: Maximum number of records to move in one pass.
    """
    cutoff = (time.time() if now is None else now) - 7 * 86400
    moved = 0
    try:
        with os.scandir(runs_directory) as entries:
            for entry in entries:
                if moved >= limit:
                    break
                if not entry.name.endswith(".run.json") or entry.name == skip_name:
                    continue
                try:
                    when = _should_archive(entry, cutoff)
                    if when is not None and _move_to_archive(entry, runs_directory, when):
                        moved += 1
                except (OSError, ValueError, TypeError, OverflowError, NotImplementedError):
                    continue
    except OSError:
        return moved
    return moved


def run_bootstrap(script: str, arguments: list[str]) -> int:
    """Open fd 9 on build/logs, archive stale records, and re-exec agent-run under bash.

    Args:
        script: Path to the agent-run script to re-exec.
        arguments: Original command-line arguments passed to agent-run.
    """
    try:
        root = resolve_repo_root(script)
        open_logs_descriptor(root, 9)
    except BootstrapError as error:
        if error.message:
            print(error.message, file=sys.stderr)
        return error.code
    runs_directory = os.environ.get("AGENT_RUNS_DIR") or os.path.expanduser("~/.agent-runs")
    skip_name = f"{arguments[0]}.run.json" if arguments else ""
    archive_old_records(runs_directory, skip_name)
    environment = os.environ.copy()
    environment["AGENT_RUN_FD9"] = "1"
    environment["AGENT_RUN_ROOT"] = root
    os.execve("/bin/bash", ["bash", os.path.abspath(script), *arguments], environment)
    return 0
