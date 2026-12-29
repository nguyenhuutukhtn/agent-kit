"""Supervisor-side network check environment, request claim, PATH guard, and runner."""

from __future__ import annotations

import collections
import contextlib
import os
import shlex
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
from dataclasses import dataclass
from types import FrameType

_NOFOLLOW = getattr(os, "O_NOFOLLOW", 0)
_NONBLOCK = getattr(os, "O_NONBLOCK", 0)


@dataclass(frozen=True)
class NetCheckRequest:
    """Parameters for running one sandboxed netcheck command."""

    root: str
    command: str
    timeout: int
    output: str
    path: str
    home: str
    lang: str
    term: str
    repo: str


def _remove_unexpected_children(directory: str, allowed: set[str]) -> None:
    for child in os.listdir(directory):
        if child in allowed:
            continue
        path = os.path.join(directory, child)
        if os.path.isdir(path) and not os.path.islink(path):
            shutil.rmtree(path)
        else:
            os.unlink(path)


def _ensure_symlink(source: str, link: str) -> None:
    if os.path.lexists(link):
        if os.path.islink(link) and os.readlink(link) == source:
            return
        if os.path.isdir(link) and not os.path.islink(link):
            shutil.rmtree(link)
        else:
            os.unlink(link)
    if os.path.exists(source):
        os.symlink(source, link)


def setup_net_home(real_home: str, net_home: str) -> None:
    """Prepare the synthetic HOME for netcheck with only approved cache links.

    Args:
        real_home: Caller HOME containing .cache/ms-playwright and .gradle.
        net_home: Synthetic HOME directory path to create and prune.
    """
    if os.path.islink(net_home):
        raise SystemExit(f"agent-run: refusing symlink netcheck HOME: {net_home}")
    os.makedirs(net_home, mode=0o700, exist_ok=True)
    os.chmod(net_home, 0o700)
    _remove_unexpected_children(net_home, {".cache", ".gradle"})
    cache = os.path.join(net_home, ".cache")
    if os.path.lexists(cache) and (os.path.islink(cache) or not os.path.isdir(cache)):
        os.unlink(cache)
    os.makedirs(cache, mode=0o700, exist_ok=True)
    os.chmod(cache, 0o700)
    _remove_unexpected_children(cache, {"ms-playwright"})
    _ensure_symlink(os.path.join(real_home, ".cache", "ms-playwright"), os.path.join(cache, "ms-playwright"))
    _ensure_symlink(os.path.join(real_home, ".gradle"), os.path.join(net_home, ".gradle"))


def claim_net_request(logs_descriptor: int, name: str, claimed_path: str) -> int:
    """Atomically claim a netcheck request from build/logs and verify it is a plain file.

    Args:
        logs_descriptor: Open directory descriptor for build/logs.
        name: Request filename inside build/logs.
        claimed_path: Private destination path to move the request into.
    """
    try:
        os.rename(name, claimed_path, src_dir_fd=logs_descriptor)
    except FileNotFoundError:
        return 1
    flags = os.O_RDONLY | _NOFOLLOW | _NONBLOCK
    try:
        descriptor = os.open(claimed_path, flags)
        try:
            metadata = os.fstat(descriptor)
            if not stat.S_ISREG(metadata.st_mode) or metadata.st_nlink != 1:
                raise OSError("unsafe file type or link count")
        finally:
            os.close(descriptor)
    except OSError as error:
        print(f"agent-run: refusing request build/logs/{name}: {error}", file=sys.stderr)
        with contextlib.suppress(FileNotFoundError):
            os.unlink(claimed_path)
        return 2
    return 0


def path_contains_repo(repo: str, path_value: str) -> bool:
    """Return True when any entry in path_value resolves inside repo.

    Args:
        repo: Repository root path.
        path_value: Colon-separated PATH environment variable value.
    """
    resolved_repo = os.path.realpath(repo)
    for entry in path_value.split(os.pathsep):
        resolved_entry = os.path.realpath(entry or os.getcwd())
        try:
            inside = os.path.commonpath((resolved_repo, resolved_entry)) == resolved_repo
        except ValueError:
            inside = False
        if inside:
            return True
    return False


def _wait_checked(child: subprocess.Popen[bytes], timeout: int) -> int:
    """Wait for child up to timeout seconds, terminating its process group on timeout or SIGTERM."""

    def stop_child(_signum: int, _frame: FrameType | None) -> None:
        """Forward SIGTERM to the netcheck process group and exit 143.

        Args:
            _signum: Received signal number.
            _frame: Interrupted stack frame, unused.
        """
        try:
            os.killpg(child.pid, signal.SIGTERM)
        finally:
            raise SystemExit(143)

    signal.signal(signal.SIGTERM, stop_child)
    try:
        return child.wait(timeout=timeout)
    except subprocess.TimeoutExpired:
        os.killpg(child.pid, signal.SIGTERM)
        try:
            child.wait(timeout=2)
        except subprocess.TimeoutExpired:
            os.killpg(child.pid, signal.SIGKILL)
            child.wait()
        return 124


def run_net_check(request: NetCheckRequest) -> int:
    """Execute one approved netcheck command in a scrubbed environment and capture tail output.

    Args:
        request: Snapshot root, command string, timeout, output file, and scrubbed environment fields.
    """
    environment = {
        "PATH": request.path,
        "HOME": request.home,
        "LANG": request.lang,
        "TERM": request.term,
        "AGENT_NETCHECK": "1",
        "AGENT_NETCHECK_REPO": request.repo,
    }
    with tempfile.TemporaryFile() as capture:
        try:
            child = subprocess.Popen(
                shlex.split(request.command),
                cwd=request.root,
                env=environment,
                stdout=capture,
                stderr=subprocess.STDOUT,
                start_new_session=True,
            )
        except OSError as error:
            with open(request.output, "w", encoding="utf-8") as handle:
                handle.write(f"netcheck: {error}\n")
            return 127
        status = _wait_checked(child, request.timeout)
        capture.seek(0)
        lines = collections.deque(capture, maxlen=200)
    with open(request.output, "wb") as handle:
        handle.writelines(lines)
    return status if 0 <= status <= 255 else 1
