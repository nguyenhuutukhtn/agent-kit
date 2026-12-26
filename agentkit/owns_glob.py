"""Glob helpers for brief Owns overlap and new-file detection."""

from __future__ import annotations

import fnmatch
import os
from functools import lru_cache


def _glob_items(segment: str) -> list[str]:
    """Split one glob segment into items: '*', or a single-character matcher ('?', '[..]' or a literal)."""
    items: list[str] = []
    i = 0
    while i < len(segment):
        ch = segment[i]
        if ch == "[":
            end = segment.find("]", i + 2)
            if end != -1:
                items.append(segment[i : end + 1])
                i = end + 1
                continue
        items.append(ch)
        i += 1
    return items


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

    @lru_cache(maxsize=None)
    def meet(i: int, j: int) -> bool:
        if i == len(left) and j == len(right):
            return True
        if i < len(left) and left[i] == "*" and (meet(i + 1, j) or (j < len(right) and meet(i, j + 1))):
            return True
        if j < len(right) and right[j] == "*" and (meet(i, j + 1) or (i < len(left) and meet(i + 1, j))):
            return True
        if i == len(left) or j == len(right) or left[i] == "*" or right[j] == "*":
            return False
        return _glob_items_meet(left[i], right[j]) and meet(i + 1, j + 1)

    return meet(0, 0)


def looks_like_new_file(path: str) -> bool:
    """A path whose basename has an extension and is not a dotfile."""
    base = os.path.basename(path)
    return bool(os.path.splitext(base)[1]) and not base.startswith(".")


def owns_overlap(a: str, b: str) -> bool:
    """True when two Owns paths (directories, files or globs) can cover the same file.

    Compared segment by segment: two glob segments overlap when some name matches both, never widened to the parent.
    """
    left, right = a.strip("/").split("/"), b.strip("/").split("/")
    if not a.strip("/") or not b.strip("/"):
        return True
    for x, y in zip(left, right):
        if x == "**" or y == "**":
            return True
        if not glob_segments_intersect(x, y):
            return False
    return True
