"""Pure helpers for the Codex adapter: JSONL session parse, safe Gradle cache seed and cache-dir checks."""

from __future__ import annotations

import json
import os
import re
import stat
from typing import Any, NoReturn, cast

THREAD_RE = re.compile(r"^[A-Za-z0-9._-]+$")
_DIR_FLAGS = os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) | getattr(os, "O_NOFOLLOW", 0)
_READ_FLAGS = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)


class SafetyError(Exception):
    """A refused cache path or Gradle wrapper copy; the message already has the agent-codex prefix."""


def last_thread_id(text: str) -> str:
    """Last valid `thread.started` event's thread_id in a codex --json log, or ''."""
    last = ""
    for line in text.split("\n"):
        try:
            event: Any = json.loads(line)
        except ValueError:
            continue
        if isinstance(event, dict):
            mapping = cast("dict[str, Any]", event)
            if mapping.get("type") == "thread.started":
                thread = mapping.get("thread_id")
                if isinstance(thread, str) and thread and THREAD_RE.match(thread):
                    last = thread
    return last


def _refuse(label: str, reason: str) -> NoReturn:
    raise SafetyError(f"agent-codex: refusing {label}: {reason}")


def _open_directory(parent: int, name: str, label: str, *, create: bool = False) -> int | None:
    try:
        metadata = os.stat(name, dir_fd=parent, follow_symlinks=False)
    except FileNotFoundError:
        if not create:
            return None
        os.mkdir(name, 0o755, dir_fd=parent)
        metadata = os.stat(name, dir_fd=parent, follow_symlinks=False)
    if stat.S_ISLNK(metadata.st_mode) or not stat.S_ISDIR(metadata.st_mode):
        _refuse(label, "symlink or non-directory component")
    try:
        descriptor = os.open(name, _DIR_FLAGS, dir_fd=parent)
    except OSError as exc:
        _refuse(label, exc.strerror or str(exc))
    if not stat.S_ISDIR(os.fstat(descriptor).st_mode):
        os.close(descriptor)
        _refuse(label, "not a directory")
    return descriptor


def _open_regular(parent: int, name: str, label: str) -> int | None:
    try:
        descriptor = os.open(name, _READ_FLAGS, dir_fd=parent)
    except FileNotFoundError:
        return None
    except OSError as exc:
        _refuse(label, exc.strerror or str(exc))
    metadata = os.fstat(descriptor)
    if not stat.S_ISREG(metadata.st_mode) or metadata.st_nlink != 1:
        os.close(descriptor)
        _refuse(label, "special, symlinked, or hardlinked file")
    return descriptor


def _copy_file(source: int, destination: int, name: str, label: str) -> None:
    flags = os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0)
    destination_file = os.open(name, flags, 0o600, dir_fd=destination)
    metadata = os.fstat(destination_file)
    if not stat.S_ISREG(metadata.st_mode) or metadata.st_nlink != 1:
        os.close(destination_file)
        _refuse(label, "unsafe destination")
    try:
        while True:
            chunk = os.read(source, 1024 * 1024)
            if not chunk:
                break
            view = memoryview(chunk)
            while view:
                view = view[os.write(destination_file, view) :]
        os.fchmod(destination_file, stat.S_IMODE(os.fstat(source).st_mode))
    finally:
        os.close(destination_file)


def _copy_directory(source: int, destination: int, label: str) -> None:
    with os.scandir(source) as entries:
        names = sorted(entry.name for entry in entries)
    for name in names:
        child_label = f"{label}/{name}"
        metadata = os.stat(name, dir_fd=source, follow_symlinks=False)
        if stat.S_ISLNK(metadata.st_mode):
            _refuse(child_label, "symlink")
        if stat.S_ISDIR(metadata.st_mode):
            source_child = _open_directory(source, name, child_label)
            assert source_child is not None
            destination_child = _open_directory(destination, name, child_label, create=True)
            assert destination_child is not None
            try:
                _copy_directory(source_child, destination_child, child_label)
                os.fchmod(destination_child, stat.S_IMODE(os.fstat(source_child).st_mode))
            finally:
                os.close(source_child)
                os.close(destination_child)
            continue
        source_file = _open_regular(source, name, child_label)
        if source_file is None:
            _refuse(child_label, "missing source")
        assert source_file is not None
        try:
            _copy_file(source_file, destination, name, child_label)
        finally:
            os.close(source_file)


def _distribution_name(gradle_fd: int) -> str | None:
    wrapper_fd = _open_directory(gradle_fd, "wrapper", "gradle/wrapper")
    if wrapper_fd is None:
        return None
    try:
        properties_fd = _open_regular(
            wrapper_fd, "gradle-wrapper.properties", "gradle/wrapper/gradle-wrapper.properties"
        )
        if properties_fd is None:
            return None
        with os.fdopen(properties_fd, "r", encoding="utf-8") as properties:
            values = [line.split("=", 1)[1].strip() for line in properties if line.startswith("distributionUrl=")]
    finally:
        os.close(wrapper_fd)
    if not values:
        return None
    distribution_zip = values[-1].rsplit("/", 1)[-1].split("?", 1)[0]
    distribution = distribution_zip[:-4] if distribution_zip.endswith(".zip") else distribution_zip
    if not distribution or distribution in (".", "..") or "/" in distribution:
        _refuse("Gradle distribution", "invalid name")
    return distribution


def _copy_distribution(source_dists: int, target_dists: int, distribution: str) -> None:
    source = _open_directory(source_dists, distribution, f"~/.gradle/wrapper/dists/{distribution}")
    if source is None:
        return
    try:
        destination = _open_directory(target_dists, distribution, f"build/gradle-home/wrapper/dists/{distribution}")
        if destination is not None:
            os.close(destination)
            return
        destination = _open_directory(
            target_dists, distribution, f"build/gradle-home/wrapper/dists/{distribution}", create=True
        )
        assert destination is not None
        try:
            _copy_directory(source, destination, distribution)
        finally:
            os.close(destination)
    finally:
        os.close(source)


def _seed_from_home(home_fd: int, target_dists: int, distribution: str) -> None:
    source_gradle = _open_directory(home_fd, ".gradle", "~/.gradle")
    if source_gradle is None:
        return
    try:
        source_wrapper = _open_directory(source_gradle, "wrapper", "~/.gradle/wrapper")
        if source_wrapper is None:
            return
        try:
            source_dists = _open_directory(source_wrapper, "dists", "~/.gradle/wrapper/dists")
            if source_dists is None:
                return
            try:
                _copy_distribution(source_dists, target_dists, distribution)
            finally:
                os.close(source_dists)
        finally:
            os.close(source_wrapper)
    finally:
        os.close(source_gradle)


def seed_gradle(root: str, home: str) -> None:
    """Create build/gradle-home and copy the wrapper distribution matching gradle-wrapper.properties, safely."""
    root_fd = os.open(root, _DIR_FLAGS)
    try:
        build_fd = _open_directory(root_fd, "build", "build", create=True)
        assert build_fd is not None
        try:
            gradle_home_fd = _open_directory(build_fd, "gradle-home", "build/gradle-home", create=True)
            assert gradle_home_fd is not None
            try:
                wrapper_fd = _open_directory(gradle_home_fd, "wrapper", "build/gradle-home/wrapper", create=True)
                assert wrapper_fd is not None
                try:
                    target_dists = _open_directory(wrapper_fd, "dists", "build/gradle-home/wrapper/dists", create=True)
                    assert target_dists is not None
                finally:
                    os.close(wrapper_fd)
            finally:
                os.close(gradle_home_fd)
            gradle_fd = _open_directory(root_fd, "gradle", "gradle")
            if gradle_fd is None:
                return
            try:
                distribution = _distribution_name(gradle_fd)
            finally:
                os.close(gradle_fd)
            if distribution is None:
                return
            home_fd = os.open(home, _DIR_FLAGS)
            try:
                _seed_from_home(home_fd, target_dists, distribution)
            finally:
                os.close(home_fd)
                os.close(target_dists)
        finally:
            os.close(build_fd)
    finally:
        os.close(root_fd)


def ensure_build_dirs(root: str, names: list[str]) -> None:
    """Create root/build and the cache directories, refusing symlinks and non-directories."""
    paths = [os.path.join(root, "build")] + [os.path.join(root, "build", name) for name in names]
    for path in paths:
        label = os.path.relpath(path, root)
        if os.path.lexists(path) and os.path.islink(path):
            raise SafetyError("agent-codex: refusing symlinked " + label)
        if os.path.lexists(path) and not os.path.isdir(path):
            raise SafetyError("agent-codex: refusing non-directory " + label)
        if not os.path.exists(path):
            os.mkdir(path, 0o755)


def dir_empty(path: str) -> bool:
    """True when path is an existing empty directory; any error counts as non-empty."""
    try:
        with os.scandir(path) as entries:
            return next(entries, None) is None
    except OSError:
        return False
