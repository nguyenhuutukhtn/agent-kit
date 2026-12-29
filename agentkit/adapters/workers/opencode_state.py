"""OpenCode review worktree guard: a fingerprint of status, file contents and Git metadata before/after a run."""

from __future__ import annotations

import hashlib
import json
import os
import re
from collections.abc import Callable, Sequence
from typing import Any, cast

from agentkit.ports.worker import DEVNULL, INHERIT, ProcessResult
from agentkit.shared.paths import is_build_path, is_test_path
from agentkit.shared.verdict import strip as strip_verdicts

ANSI_RE = re.compile(r"\x1b\[[0-9;?]*[ -/]*[@-~]")
DENIED_RE = re.compile(r"permission requested:\s*([^\s(]+)\s*\((.+?)\);\s*auto-rejecting")


class StateError(Exception):
    pass


SHARED_GIT = frozenset(
    (
        "config",
        "objects",
        "refs",
        "logs",
        "worktrees",
        "FETCH_HEAD",
        "ORIG_HEAD",
        "packed-refs",
        "gc.log",
        "gc.pid",
        "modules",
        "lfs",
        "rr-cache",
        "branches",
    )
)
COMMON_GIT_KEEP = frozenset(("hooks", "info"))
GitState = Callable[[list[str], str], ProcessResult]


def _obj(value: object) -> dict[str, Any]:
    return cast("dict[str, Any]", value) if isinstance(value, dict) else {}


def _event(line: str) -> dict[str, Any] | None:
    try:
        raw: Any = json.loads(line)
    except ValueError:
        return None
    return cast("dict[str, Any]", raw) if isinstance(raw, dict) else None


def last_session(log_text: str) -> str:
    """Last string `sessionID` seen in the JSONL events, or ''."""
    session: object = ""
    for line in log_text.split("\n"):
        event = _event(line)
        if event is not None:
            session = event.get("sessionID", session)
    return session if isinstance(session, str) else ""


def report_text(log_text: str) -> str:
    """Concatenated `type: text` event parts, one per line."""
    texts: list[str] = []
    for line in log_text.split("\n"):
        event = _event(line)
        if event is None or event.get("type") != "text":
            continue
        text = _obj(event.get("part")).get("text")
        if isinstance(text, str):
            texts.append(text + "\n")
    return "".join(texts)


def filter_verdicts(text: str) -> str:
    """Remove plain and wrapped verdict lines from review output."""
    return strip_verdicts(text)


def denied_reason(log_text: str) -> str:
    reason = "session ended without a verdict"
    for raw in log_text.split("\n"):
        match = DENIED_RE.search(ANSI_RE.sub("", raw))
        if match:
            reason = f"session stopped after denied {match.group(1)} ({match.group(2)})"
    return reason


def parse_repos(raw: object) -> list[tuple[str, str]]:
    if not isinstance(raw, dict):
        raise ValueError("not a JSON object")
    value = cast("dict[str, Any]", raw)
    if "repos" in value:
        repos_value: object = value["repos"]
    else:
        repos_value = [{"repo": value.get("repo"), "worktree": value.get("worktree")}]
    if not isinstance(repos_value, list) or not repos_value:
        raise ValueError("no repos")
    parsed: list[tuple[str, str]] = []
    for item in cast("list[object]", repos_value):
        if not isinstance(item, dict):
            raise ValueError("bad repo entry")
        entry = cast("dict[str, Any]", item)
        repo, worktree = entry.get("repo"), entry.get("worktree")
        if not isinstance(repo, str) or not repo or "\t" in repo or "\n" in repo:
            raise ValueError("bad repo")
        if not isinstance(worktree, str) or "\n" in worktree or not os.path.isdir(worktree):
            raise ValueError("bad worktree")
        parsed.append((repo, worktree))
    return parsed


def _hash(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _file_hash(path: str) -> str:
    try:
        if os.path.islink(path):
            return _hash(os.fsencode(os.readlink(path)))
        if os.path.isdir(path):
            return "directory"
        with open(path, "rb") as handle:
            return _hash(handle.read())
    except (FileNotFoundError, NotADirectoryError):
        return "missing"


def _emit_git(lines: list[str], root: str, keep: Callable[[str], bool]) -> None:
    def fail(error: BaseException) -> None:
        raise error

    for current, dirs, files in os.walk(root, followlinks=False, onerror=fail):
        if current == root:
            dirs[:] = [name for name in dirs if keep(name)]
            files = [name for name in files if keep(name)]
        for name in sorted(dirs + files):
            full = os.path.join(current, name)
            metadata = os.lstat(full)
            if os.path.islink(full):
                value = _hash(os.fsencode(os.readlink(full)))
            elif os.path.isfile(full):
                with open(full, "rb") as handle:
                    value = _hash(handle.read())
            elif os.path.isdir(full):
                value = "directory"
            else:
                raise RuntimeError("unsupported Git metadata: " + full)
            lines.append(f"G\t{full}\t{metadata.st_mode}\t{value}")


def capture_state(git: GitState, dirs: Sequence[str], run_id: str) -> list[str] | None:
    """Worktree fingerprint lines (status, diff/file hashes and git metadata); None when unreadable."""
    lines: list[str] = []
    own = ("build/logs/" + run_id + ".", "build/scratch/" + run_id + "/")
    try:
        for directory in dirs:
            lines.append(f"== {directory}")

            def checked(*args: str, directory: str = directory) -> bytes:
                result = git(["-C", directory, "-c", "core.quotepath=off", *args], INHERIT)
                if result.code != 0:
                    raise StateError()
                return result.stdout

            status = checked("status", "--porcelain", "--untracked-files=no").decode("utf-8", "surrogateescape")
            for line in status.splitlines():
                lines.append("S\t" + line)
            head = git(["-C", directory, "-c", "core.quotepath=off", "rev-parse", "-q", "--verify", "HEAD"], DEVNULL)
            lines.append("C\t" + head.stdout.decode("utf-8", "surrogateescape").strip())
            changed = (
                checked("diff", "--no-ext-diff", "--no-textconv")
                + b"\0"
                + checked("diff", "--cached", "--no-ext-diff", "--no-textconv")
            )
            lines.append("H\t" + _hash(changed))
            tracked = set(checked("diff", "--name-only", "-z").decode("utf-8", "surrogateescape").split("\0"))
            tracked |= set(
                checked("diff", "--cached", "--name-only", "-z").decode("utf-8", "surrogateescape").split("\0")
            )
            for path in sorted(tracked - {""}):
                lines.append(f"T\t{path}\t{_file_hash(os.path.join(directory, path))}")
            untracked = (
                checked("ls-files", "--others", "--exclude-standard", "-z", "--", ".", ":(exclude)build")
                .decode("utf-8", "surrogateescape")
                .split("\0")
            )
            untracked += (
                checked("ls-files", "--others", "-z", "--", "build").decode("utf-8", "surrogateescape").split("\0")
            )
            for path in sorted(set(untracked)):
                if path and not path.startswith(own):
                    lines.append(f"U\t{path}\t{_file_hash(os.path.join(directory, path))}")
            gitdir = os.path.realpath(
                os.path.join(
                    directory, checked("rev-parse", "--absolute-git-dir").decode("utf-8", "surrogateescape").strip()
                )
            )
            common = os.path.realpath(
                os.path.join(
                    directory, checked("rev-parse", "--git-common-dir").decode("utf-8", "surrogateescape").strip()
                )
            )
            if gitdir == common:
                _emit_git(lines, gitdir, lambda name: name not in SHARED_GIT)
            else:
                _emit_git(lines, gitdir, lambda name: True)
                _emit_git(lines, common, lambda name: name in COMMON_GIT_KEEP)
    except (StateError, OSError, RuntimeError):
        return None
    return lines


def changed_paths(before: Sequence[str], after: Sequence[str]) -> str:
    """Comma-joined paths changed between two worktree states ('' when equal)."""
    if list(before) == list(after):
        return ""
    paths: set[str] = set()
    for item in set(before) ^ set(after):
        fields = item.split("\t")
        if fields[0] == "S" and len(fields) > 1:
            paths.add(fields[1][3:])
        elif fields[0] in ("T", "U") and len(fields) > 1:
            paths.add(fields[1])
        elif fields[0] == "C":
            paths.add("HEAD")
        elif fields[0] == "G" and len(fields) > 1:
            paths.add("Git metadata: " + fields[1])
    return ", ".join(sorted(paths, key=lambda path: (path != "HEAD", path))) or "tracked diff changed"


def _untracked_entries(lines: Sequence[str]) -> dict[str, str]:
    entries: dict[str, str] = {}
    for line in lines:
        fields = line.split("\t")
        if len(fields) >= 3 and fields[0] == "U":
            entries[fields[1]] = fields[2]
    return entries


def _by_directory(lines: Sequence[str]) -> dict[str, list[str]]:
    """Group fingerprint lines under the ``== <directory>`` header they follow ('' before the first)."""
    groups: dict[str, list[str]] = {}
    directory = ""
    for line in lines:
        if line.startswith("== "):
            directory = line[3:]
        else:
            groups.setdefault(directory, []).append(line)
    return groups


def disallowed_tester_changes(before: Sequence[str], after: Sequence[str]) -> list[str]:
    """Changed paths a tester may not touch: only new test files and build artifacts are allowed.

    Args:
        before: Worktree fingerprint lines recorded before the tester ran.
        after: Worktree fingerprint lines recorded after the tester ran.

    Returns:
        Sorted changed paths outside the permitted new test files under
        ``agentkit/tests/`` or ``test/`` and ignored ``build/`` artifacts.
    """
    before_groups, after_groups = _by_directory(before), _by_directory(after)
    bad: set[str] = set()
    for directory in set(before_groups) | set(after_groups):
        bad.update(_disallowed_in_directory(before_groups.get(directory, []), after_groups.get(directory, [])))
    return sorted(bad)


def _disallowed_in_directory(before: Sequence[str], after: Sequence[str]) -> list[str]:
    """Return the disallowed changed paths between two states of one repository."""
    if list(before) == list(after):
        return []
    before_untracked = _untracked_entries(before)
    after_untracked = _untracked_entries(after)
    changed = [path for path in changed_paths(before, after).split(", ") if path]
    bad: list[str] = []
    for path in changed:
        if is_build_path(path):
            continue
        if path in after_untracked and path not in before_untracked and is_test_path(path):
            continue
        bad.append(path)
    return sorted(bad)
