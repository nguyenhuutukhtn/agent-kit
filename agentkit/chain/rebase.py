"""Pure rebase and catch-up policy for the chain rebase stage."""

from __future__ import annotations

import os
import re
import sys
from collections.abc import Sequence

_CATCH_UP_MARKER = re.compile(r"(?i)^Catch-up:\s*merge")
_MARKER_RE = re.compile(r"^(?:<{7,}|>{7,})(?: |$)")
_STRICT_MARKER_RE = re.compile(r"^(<<<<<<< |>>>>>>> )")


def rebase_method(catch_up: str, pushed: bool) -> str:
    """Choose merge or rebase for the configured catch-up mode.

    Args:
        catch_up: Configured chain.catch_up value: auto, merge, rebase, off or at-check.
        pushed: True when the task branch is already on the remote or has an upstream.

    Returns:
        ``merge`` or ``rebase``.
    """
    if catch_up in ("merge", "rebase"):
        return catch_up
    if catch_up == "at-check":
        return "merge"
    return "merge" if pushed else "rebase"


def precode_merge_requested(catch_up: str, brief_text: str) -> bool:
    """Tell whether a catch-up merge runs before the coder.

    Args:
        catch_up: Configured chain.catch_up value.
        brief_text: Brief file text; a ``Catch-up: merge`` line requests a merge under auto.

    Returns:
        True when the pre-coder merge should run.
    """
    if catch_up == "merge":
        return True
    if catch_up != "auto":
        return False
    return any(_CATCH_UP_MARKER.match(line) for line in brief_text.splitlines())


def base_moved_action(behind: int, retry: int) -> str:
    """Decide what to do after the final Verify when the base moved again.

    Args:
        behind: Number of commits HEAD is behind the fetched base.
        retry: Previous rerun count from AGENT_CHAIN_REBASE_RETRY.

    Returns:
        ``none`` when up to date, ``rerun`` while retries remain, otherwise ``block``.
    """
    if behind <= 0:
        return "none"
    # Allow two reruns for a moving base; after that block instead of looping forever.
    return "block" if retry >= 2 else "rerun"


def has_conflict_markers(text: str, strict: bool = False) -> bool:
    """Tell whether text contains a line starting with a git conflict marker.

    Args:
        text: File contents to inspect.
        strict: Require a space after the marker, as the catch-up merge check does.

    Returns:
        True when a conflict marker line is present.
    """
    pattern = _STRICT_MARKER_RE if strict else _MARKER_RE
    return any(pattern.match(line) for line in text.splitlines())


def fetch_source(tracking_ref_exists: bool, remote_url: str) -> str:
    """Return the git fetch source for the base branch.

    Args:
        tracking_ref_exists: True when refs/remotes/origin/<base> exists.
        remote_url: Origin remote URL, used when the tracking ref is missing.

    Returns:
        ``origin`` when the tracking ref exists, otherwise the remote URL.
    """
    return "origin" if tracking_ref_exists else remote_url


def merge_in_progress(git_dir: str) -> bool:
    """Tell whether a merge, cherry-pick or rebase is unfinished in a git dir.

    Args:
        git_dir: Git directory path (for a linked worktree its own git dir).

    Returns:
        True when MERGE_HEAD, CHERRY_PICK_HEAD, rebase-merge or rebase-apply exists.
    """
    return any(
        os.path.exists(os.path.join(git_dir, name))
        for name in ("MERGE_HEAD", "CHERRY_PICK_HEAD", "rebase-merge", "rebase-apply")
    )


def other_briefs_text(
    entries: Sequence[tuple[str, str]],
    limit: int = 6000,  # old shell prompt cap, kept to bound each brief section in bytes
) -> str:
    """Render base-side brief contents for the conflict resolver prompt.

    Args:
        entries: Sequence of ``(path, content)`` pairs read from the base ref.
        limit: Maximum bytes kept from each brief section.

    Returns:
        Concatenated ``--- <path>`` sections with the base-side brief text.
    """
    chunks: list[str] = []
    for path, content in entries:
        # Shell command substitution removed trailing newlines from each git result.
        raw = content.rstrip("\n").encode("utf-8")
        # Keep the old shell prompt cap and drop a multibyte tail split by it.
        text = raw[:limit].decode("utf-8", "ignore")
        chunks.append(f"--- {path}\n{text}\n")
    return "".join(chunks)


def _read(path: str) -> str:
    try:
        with open(path, encoding="utf-8", errors="replace") as handle:
            return handle.read()
    except OSError:
        # Missing or unreadable brief content is treated as an empty file.
        return ""


def _decode_brief_entries(raw_stdin: bytes) -> list[tuple[str, str]]:
    parts = raw_stdin.split(b"\0")
    entries: list[tuple[str, str]] = []
    for index in range(0, len(parts) - 1, 2):
        path = parts[index].decode("utf-8", "replace")
        content = parts[index + 1].decode("utf-8", "replace")
        if path:
            entries.append((path, content))
    return entries


def main(argv: list[str]) -> int:
    """Run one policy query for the shell chain modules.

    Args:
        argv: Subcommand and its string arguments.

    Returns:
        Process exit code; 0 means the boolean query succeeded, 1 false, 2 usage error.
    """
    if not argv:
        return 2
    command, args = argv[0], argv[1:]
    if command == "method" and len(args) == 2:
        print(rebase_method(args[0], args[1] == "1"))
        return 0
    if command == "precode-merge" and len(args) == 2:
        return 0 if precode_merge_requested(args[0], _read(args[1])) else 1
    if command == "moved-block" and len(args) == 2:
        try:
            behind, retry = int(args[0]), int(args[1])
        except ValueError:
            return 2
        return 0 if base_moved_action(behind, retry) == "block" else 1
    if command == "conflict-markers" and len(args) in (1, 2):
        strict = len(args) == 2 and args[1] == "strict"
        return 0 if has_conflict_markers(_read(args[0]), strict) else 1
    if command == "fetch-source" and len(args) == 2:
        print(fetch_source(args[0] == "1", args[1]))
        return 0
    if command == "merge-in-progress" and len(args) == 1:
        return 0 if merge_in_progress(args[0]) else 1
    if command == "others-text" and not args:
        sys.stdout.write(other_briefs_text(_decode_brief_entries(sys.stdin.buffer.read())))
        return 0
    return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
