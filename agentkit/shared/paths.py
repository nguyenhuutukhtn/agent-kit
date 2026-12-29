"""Single path-pattern matcher for Owns, suite map, quality excludes and check ignores."""

from __future__ import annotations

import fnmatch
import os
import re
from collections.abc import Iterable
from functools import cache, lru_cache

TEST_PATH_PREFIXES = ("agentkit/tests/", "test/")


def _repo_relative(path: str, workspace_prefixed: bool) -> str:
    if not workspace_prefixed:
        return path
    return path.split("/", 1)[1] if "/" in path else ""


def is_test_path(path: str, *, workspace_prefixed: bool = False) -> bool:
    """True when a path is under repository-root ``agentkit/tests/`` or ``test/``.

    Args:
        path: Repo-relative path, or ``<repo>/<path>`` when ``workspace_prefixed`` is True.
        workspace_prefixed: Whether the leading path segment is a workspace repo name.

    Returns:
        True when the repository-relative path starts with ``agentkit/tests/``
        or ``test/``.
    """
    return _repo_relative(path, workspace_prefixed).startswith(TEST_PATH_PREFIXES)


def is_build_path(path: str, *, workspace_prefixed: bool = False) -> bool:
    """True when a path is under repository-root ``build/`` (or ``build``).

    Args:
        path: Repo-relative path, or ``<repo>/<path>`` when ``workspace_prefixed`` is True.
        workspace_prefixed: Whether the leading path segment is a workspace repo name.

    Returns:
        True when the repository-relative path is ``build`` or starts with ``build/``.
    """
    target = _repo_relative(path, workspace_prefixed)
    return target == "build" or target.startswith("build/")


def looks_like_new_file(path: str) -> bool:
    """A path whose basename has an extension and is not a dotfile."""
    base = os.path.basename(path)
    return bool(os.path.splitext(base)[1]) and not base.startswith(".")


def _parse_bracket(segment: str, start: int) -> tuple[str, int]:
    length = len(segment)
    end = start + 1
    if end < length and segment[end] in ("!", "^"):
        end += 1
    if end < length and segment[end] == "]":
        end += 1
    while end < length and segment[end] != "]":
        end += 1
    if end >= length:
        return r"\[", start + 1
    body = segment[start + 1 : end]
    if body.startswith("!"):
        body = "^" + body[1:]
    body = re.sub(r"([\[&~|])", r"\\\1", body.replace("\\", r"\\").replace("--", r"\--"))
    return f"(?!/)[{body}]", end + 1


def _segment_to_regex(segment: str) -> str:
    parts: list[str] = []
    index = 0
    length = len(segment)
    while index < length:
        character = segment[index]
        if character == "*":
            while index < length and segment[index] == "*":
                index += 1
            parts.append("[^/]*")
        elif character == "?":
            parts.append("[^/]")
            index += 1
        elif character == "[":
            fragment, index = _parse_bracket(segment, index)
            parts.append(fragment)
        else:
            parts.append(re.escape(character))
            index += 1
    return "".join(parts)


@lru_cache(maxsize=512)
def _compile_pattern(pattern: str) -> re.Pattern[str]:
    trimmed = pattern.rstrip("/")
    anchored = "/" in trimmed
    body = trimmed.lstrip("/")
    segments: list[str] = []
    for segment in body.split("/"):
        if not segment:
            continue
        if segment == "**" and segments and segments[-1] == "**":
            continue
        segments.append(segment)
    if not segments or segments == ["**"]:
        return re.compile(r"^.*$")
    pieces: list[str] = ["^" if anchored else "^(?:.*/)?"]
    last = len(segments) - 1
    for position, segment in enumerate(segments):
        if segment == "**":
            if position == 0:
                pieces.append("(?:.*/)?")
            elif position == last:
                pieces.append("/.+")
            else:
                pieces.append("/(?:.*/)?")
        else:
            if position > 0 and segments[position - 1] != "**":
                pieces.append("/")
            pieces.append(_segment_to_regex(segment))
    pieces.append("$" if segments[-1] == "**" else "(?:/.*)?$")
    return re.compile("".join(pieces))


def _as_patterns(patterns: str | Iterable[str]) -> tuple[str, ...]:
    return (patterns,) if isinstance(patterns, str) else tuple(patterns)


def _legacy_fnmatch(patterns: tuple[str, ...], path: str) -> bool:
    base = os.path.basename(path)
    for pattern in patterns:
        short = pattern[3:] if pattern.startswith("**/") else pattern
        if (
            fnmatch.fnmatchcase(path, pattern)
            or fnmatch.fnmatchcase(path, short)
            or fnmatch.fnmatchcase(base, pattern)
            or fnmatch.fnmatchcase(base, short)
        ):
            return True
    return False


def covers(patterns: str | Iterable[str], path: str, *, legacy: bool = False) -> bool:
    """True when a repo-relative path matches any gitignore-style pattern.

    Patterns use gitignore semantics (a directory entry covers its subtree, `*` stays inside one segment,
    `**` crosses segments, a leading `/` anchors to the repo root, and a slash-free entry matches at any depth);
    an empty pattern covers the root. `legacy` also accepts fnmatch matches (basename and cross-segment `*`) so
    old configs never tighten.
    """
    parsed = _as_patterns(patterns)
    if any(not pattern or pattern.strip("/") == "" for pattern in parsed):
        return True
    if any(_compile_pattern(pattern).match(path) is not None for pattern in parsed):
        return True
    return legacy and _legacy_fnmatch(parsed, path)


def _glob_items(segment: str) -> list[str]:
    """Split one glob segment into items: '*', or a single-character matcher ('?', '[..]' or a literal)."""
    parts: list[str] = []
    pos = 0
    while pos < len(segment):
        char = segment[pos]
        if char == "[":
            close = segment.find("]", pos + 2)
            if close != -1:
                parts.append(segment[pos : close + 1])
                pos = close + 1
                continue
        parts.append(char)
        pos += 1
    return parts


def _glob_items_meet(x: str, y: str) -> bool:
    if x == "?" or y == "?":
        return True
    if x.startswith("[") and len(x) > 1:
        return fnmatch.fnmatchcase(y, x) if not y.startswith("[") else True
    if y.startswith("[") and len(y) > 1:
        return fnmatch.fnmatchcase(x, y)
    return x == y


def glob_segments_intersect(a: str, b: str) -> bool:
    """True when some single path segment matches both glob segments."""
    left, right = _glob_items(a), _glob_items(b)

    @cache
    def meets(ai: int, bi: int) -> bool:
        if ai == len(left) and bi == len(right):
            return True
        if ai < len(left) and left[ai] == "*" and (meets(ai + 1, bi) or (bi < len(right) and meets(ai, bi + 1))):
            return True
        if bi < len(right) and right[bi] == "*" and (meets(ai, bi + 1) or (ai < len(left) and meets(ai + 1, bi))):
            return True
        if ai == len(left) or bi == len(right) or left[ai] == "*" or right[bi] == "*":
            return False
        return _glob_items_meet(left[ai], right[bi]) and meets(ai + 1, bi + 1)

    return meets(0, 0)


def _overlap_one(a: str, b: str) -> bool:
    left, right = a.strip("/").split("/"), b.strip("/").split("/")
    if not a.strip("/") or not b.strip("/"):
        return True
    for x, y in zip(left, right, strict=False):
        if x == "**" or y == "**":
            return True
        if not glob_segments_intersect(x, y):
            return False
    return True


def overlap(a: str | Iterable[str], b: str | Iterable[str]) -> bool:
    """True when any pattern in a can cover the same file as any pattern in b.

    Compared segment by segment: two glob segments overlap when some name matches both, never widened to the parent.
    """
    return any(_overlap_one(x, y) for x in _as_patterns(a) for y in _as_patterns(b))
