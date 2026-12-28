"""Safe build/logs operations used by bin/agent-run and the watchdog."""

from __future__ import annotations

import collections
import contextlib
import os
import shutil
import stat
import sys

NOFOLLOW = getattr(os, "O_NOFOLLOW", 0)
NONBLOCK = getattr(os, "O_NONBLOCK", 0)


class LogError(Exception):
    """A refused log operation carrying the message and exit code agent-run reports."""

    def __init__(self, message: str, code: int = 1) -> None:
        """Store the user-facing message and process exit code."""
        super().__init__(message)
        self.message = message
        self.code = code


def _is_plain(metadata: os.stat_result) -> bool:
    return stat.S_ISREG(metadata.st_mode) and metadata.st_nlink == 1


def _regular_entry(directory: int, name: str) -> bool:
    try:
        metadata = os.stat(name, dir_fd=directory, follow_symlinks=False)
    except OSError:
        return False
    return _is_plain(metadata) and metadata.st_size > 0


def _drop_entry(directory: int, name: str) -> None:
    with contextlib.suppress(OSError):
        os.unlink(name, dir_fd=directory)


def _rotate_log(directory: int, name: str) -> None:
    if _regular_entry(directory, name):
        stem = name[:-4] if name.endswith(".log") else name
        number = 1
        try:
            while True:
                try:
                    os.link(
                        name, f"{stem}.{number}.log", src_dir_fd=directory, dst_dir_fd=directory, follow_symlinks=False
                    )
                    os.unlink(name, dir_fd=directory)
                    break
                except FileExistsError:
                    number += 1
        except (OSError, NotImplementedError) as error:
            sys.stderr.write(f"agent-run: could not keep previous log build/logs/{name}: {error}\n")
            _drop_entry(directory, name)
    else:
        _drop_entry(directory, name)


def _rotate_output(directory: int, name: str) -> None:
    output = (name[:-4] if name.endswith(".log") else name) + ".out"
    if not _regular_entry(directory, output):
        _drop_entry(directory, output)
        return
    try:
        _drop_entry(directory, output + ".3")
        for number in (2, 1):
            with contextlib.suppress(FileNotFoundError):
                os.replace(f"{output}.{number}", f"{output}.{number + 1}", src_dir_fd=directory, dst_dir_fd=directory)
        os.replace(output, output + ".1", src_dir_fd=directory, dst_dir_fd=directory)
    except (OSError, NotImplementedError) as error:
        sys.stderr.write(f"agent-run: could not keep previous output build/logs/{output}: {error}\n")
        _drop_entry(directory, output)


def open_worker_log(directory: int, name: str, *, append: bool, stamp: str) -> int:
    """Rotate or append the worker log through a directory descriptor and return its fd."""
    if append:
        flags = os.O_WRONLY | os.O_APPEND | os.O_CREAT | NOFOLLOW | NONBLOCK
        try:
            descriptor = os.open(name, flags, 0o600, dir_fd=directory)
        except OSError as error:
            raise LogError(f"agent-run: refusing unsafe worker log build/logs/{name}: {error}", 75) from error
        metadata = os.fstat(descriptor)
        if not _is_plain(metadata):
            os.close(descriptor)
            raise LogError(f"agent-run: refusing unsafe worker log build/logs/{name}: not a plain file", 75)
        os.set_blocking(descriptor, True)
        marker = f"--- agent-run resume {stamp} ---\n"
        os.write(descriptor, marker.encode("utf-8", "replace"))
        return descriptor
    _rotate_log(directory, name)
    _rotate_output(directory, name)
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | NOFOLLOW
    descriptor = os.open(name, flags, 0o600, dir_fd=directory)
    metadata = os.fstat(descriptor)
    if not _is_plain(metadata):
        os.close(descriptor)
        raise LogError(f"agent-run: refusing unsafe worker log build/logs/{name}")
    return descriptor


def is_regular(directory: int, name: str) -> bool:
    """True when name is a regular single-link file in the logs directory."""
    try:
        metadata = os.stat(name, dir_fd=directory, follow_symlinks=False)
    except OSError:
        return False
    return _is_plain(metadata)


def publish(directory: int, source: str, name: str) -> bool:
    """Rename a safe source file into the logs directory without following links."""
    if not os.path.isfile(source):
        return False
    metadata = os.stat(source, follow_symlinks=False)
    if not _is_plain(metadata):
        raise LogError(f"agent-run: refusing unsafe publication source: {source}")
    os.rename(source, name, dst_dir_fd=directory)
    return True


def safe_append(directory: int, name: str, line: str) -> bool:
    """Append one line without following symlinks or writing through hardlinks."""
    flags = os.O_WRONLY | os.O_CREAT | os.O_APPEND | NOFOLLOW | NONBLOCK
    try:
        descriptor = os.open(name, flags, 0o600, dir_fd=directory)
    except OSError as error:
        sys.stderr.write(f"agent-run: refusing append to build/logs/{name}: {error}\n")
        return False
    metadata = os.fstat(descriptor)
    if not _is_plain(metadata):
        os.close(descriptor)
        sys.stderr.write(f"agent-run: refusing append to build/logs/{name}: unsafe file type or link count\n")
        return False
    with os.fdopen(descriptor, "a", encoding="utf-8") as handle:
        handle.write(line + "\n")
    return True


def _open_copy_source(root: str, source: str) -> int:
    flags = os.O_RDONLY | NOFOLLOW | NONBLOCK
    directory_flags = os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) | NOFOLLOW
    source_abs = os.path.abspath(source)
    try:
        inside = os.path.commonpath((os.path.abspath(root), source_abs)) == os.path.abspath(root)
    except ValueError:
        inside = False
    if not inside:
        return os.open(source, flags)
    relative = os.path.relpath(source_abs, root)
    parts = relative.split(os.sep)
    parent = os.open(root, directory_flags)
    try:
        for component in parts[:-1]:
            next_parent = os.open(component, directory_flags, dir_fd=parent)
            os.close(parent)
            parent = next_parent
        return os.open(parts[-1], flags, dir_fd=parent)
    finally:
        os.close(parent)


def create_copy(directory: int, root: str, source: str, name: str) -> None:
    """Copy a safe brief file into build/logs through the trusted directory descriptor."""
    input_descriptor = _open_copy_source(root, source)
    source_metadata = os.fstat(input_descriptor)
    if not _is_plain(source_metadata):
        os.close(input_descriptor)
        raise LogError(f"agent-run: refusing unsafe copy source: {source}")
    with os.fdopen(input_descriptor, "rb") as input_handle:
        with contextlib.suppress(FileNotFoundError):
            os.unlink(name, dir_fd=directory)
        flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | NOFOLLOW
        descriptor = os.open(name, flags, 0o600, dir_fd=directory)
        metadata = os.fstat(descriptor)
        if not _is_plain(metadata):
            os.close(descriptor)
            raise LogError(f"agent-run: refusing unsafe copy destination: build/logs/{name}")
        with os.fdopen(descriptor, "wb") as output_handle:
            shutil.copyfileobj(input_handle, output_handle)


def clean_stale(directory: int, run_id: str) -> None:
    """Remove stale protocol entries for run_id from build/logs."""
    exact = {f"{run_id}.killed", f"{run_id}.netreq", f"{run_id}.netseq"}
    prefix = f"{run_id}.netres."
    for entry in os.scandir(directory):
        if entry.name not in exact and not entry.name.startswith(prefix) and entry.name != f"{run_id}.netreq.lock":
            continue
        try:
            metadata = os.stat(entry.name, dir_fd=directory, follow_symlinks=False)
            if stat.S_ISDIR(metadata.st_mode):
                os.rmdir(entry.name, dir_fd=directory)
            else:
                os.unlink(entry.name, dir_fd=directory)
        except OSError as error:
            sys.stderr.write(f"agent-run: refusing stale log cleanup build/logs/{entry.name}: {error}\n")


def _safe_mtime(directory: int, name: str) -> int | None:
    flags = os.O_RDONLY | NOFOLLOW | NONBLOCK
    try:
        descriptor = os.open(name, flags, dir_fd=directory)
    except OSError:
        return None
    try:
        metadata = os.fstat(descriptor)
        if not _is_plain(metadata):
            return None
        return metadata.st_mtime_ns
    finally:
        os.close(descriptor)


def _read_previous(directory: int, name: str) -> str:
    flags = os.O_RDONLY | NOFOLLOW | NONBLOCK
    try:
        descriptor = os.open(name, flags, dir_fd=directory)
    except OSError:
        return ""
    try:
        metadata = os.fstat(descriptor)
        if not _is_plain(metadata):
            return ""
        with os.fdopen(descriptor, "rb") as handle:
            descriptor = -1
            data = handle.read()
    except OSError:
        return ""
    finally:
        if descriptor != -1:
            os.close(descriptor)
    text = "".join(character if character.isprintable() else " " for character in data.decode("utf-8", "replace"))
    return " ".join(text.split())[:300]


def _safe_remove(directory: int, name: str) -> None:
    try:
        metadata = os.stat(name, dir_fd=directory, follow_symlinks=False)
    except OSError:
        return
    if stat.S_ISLNK(metadata.st_mode) or not _is_plain(metadata):
        return
    with contextlib.suppress(OSError):
        os.unlink(name, dir_fd=directory)


def clear_ask(directory: int, run_id: str) -> tuple[bool, str]:
    """Clear stale .ask/.answer entries and return whether a pending question was noted."""
    ask_name = f"{run_id}.ask"
    answer_name = f"{run_id}.answer"
    try:
        os.stat(ask_name, dir_fd=directory, follow_symlinks=False)
    except OSError:
        return False, ""
    ask_time = _safe_mtime(directory, ask_name)
    answer_time = _safe_mtime(directory, answer_name)
    cleared = False
    previous = ""
    if ask_time is not None and (answer_time is None or ask_time > answer_time):
        cleared = True
        previous = _read_previous(directory, ask_name)
    _safe_remove(directory, ask_name)
    _safe_remove(directory, answer_name)
    return cleared, previous


def is_held(directory: int, run_id: str) -> bool:
    """True while a non-empty regular .ask is newer than the .answer (if any)."""
    try:
        ask_stat = os.stat(f"{run_id}.ask", dir_fd=directory, follow_symlinks=False)
    except OSError:
        return False
    if not stat.S_ISREG(ask_stat.st_mode) or ask_stat.st_size <= 0:
        return False
    try:
        answer_stat = os.stat(f"{run_id}.answer", dir_fd=directory)
    except OSError:
        return True
    if not stat.S_ISREG(answer_stat.st_mode):
        return True
    return ask_stat.st_mtime_ns > answer_stat.st_mtime_ns


def repeat_count(directory: int, name: str) -> int | None:
    """Most frequent non-empty line among the last 200 log lines, or None on refusal."""
    flags = os.O_RDONLY | NOFOLLOW | NONBLOCK
    try:
        descriptor = os.open(name, flags, dir_fd=directory)
    except OSError as error:
        sys.stderr.write(f"agent-run: refusing watchdog read build/logs/{name}: {error}\n")
        return None
    try:
        metadata = os.fstat(descriptor)
        if not _is_plain(metadata):
            raise OSError("unsafe file type or link count")
        with os.fdopen(descriptor, "r", encoding="utf-8", errors="replace") as handle:
            descriptor = -1
            lines = collections.deque((line.rstrip("\n") for line in handle if line.strip()), maxlen=200)
    except OSError as error:
        sys.stderr.write(f"agent-run: refusing watchdog read build/logs/{name}: {error}\n")
        return None
    finally:
        if descriptor != -1:
            os.close(descriptor)
    counts = collections.Counter(lines)
    return max(counts.values(), default=0)
