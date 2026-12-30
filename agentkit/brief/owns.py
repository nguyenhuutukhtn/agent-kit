"""Owns header token parsing, brace expansion and path matching helpers."""

from __future__ import annotations

import posixpath
import re

from agentkit.shared.paths import covers, overlap

owns_overlap = overlap

_EXCLUDED_OWN_DIRS = {"test", "tests", "__tests__", "locales", "locale", "i18n", "l10n"}


def brace_expand(path: str) -> list[str]:
    """Expand a single ``{a,b}`` brace group in an Owns path token.

    Args:
        path: candidate Owns path string.

    Returns:
        Expanded path list, or ``[path]`` when no valid brace group is present.
    """
    match = re.search(r"\{([^{}]*)\}", path)
    if not match:
        return [path]
    options = [item.strip() for item in match.group(1).split(",")]
    if len(options) < 2 or any(not item for item in options):
        return [path]
    head, tail = path[: match.start()], path[match.end() :]
    return [head + item + tail for item in options]


def owns_tokens(value: str) -> list[str]:
    """Extract backticked Owns tokens in source order.

    Args:
        value: raw ``Owns:`` header segment value.

    Returns:
        Backticked token strings in source order.
    """
    return [token for token, _ in owns_tokens_with_new(value)]


def owns_tokens_with_new(value: str) -> list[tuple[str, bool]]:
    """Extract backticked Owns tokens paired with whether they carry a ``(new...)`` annotation.

    Args:
        value: raw ``Owns:`` header segment value.

    Returns:
        List of ``(token, is_new)`` pairs in source order.
    """
    ordered: list[tuple[str, bool]] = []
    for match in re.finditer(r"`([^`\n]+)`", value):
        tail = value[match.end() :]
        annotation = re.match(r"\s*\(\s*new[^)]*\)", tail, re.I)
        ordered.append((match.group(1), bool(annotation)))
    return ordered


def _normalise_owns_token(token: str) -> str:
    cleaned = token.strip()
    if not cleaned or any(char in cleaned for char in " \t"):
        return ""
    for suffix in ("/**", "/*", "/"):
        if cleaned.endswith(suffix):
            cleaned = cleaned[: -len(suffix)]
            break
    return cleaned


def _expand_owns_token(token: str) -> list[str]:
    """Return normalised, brace-expanded paths for one backticked Owns token."""
    cleaned = _normalise_owns_token(token)
    if not cleaned:
        return []
    expanded_paths: list[str] = []
    for expanded in brace_expand(cleaned):
        expanded = expanded.rstrip("/")
        if expanded and expanded not in expanded_paths:
            expanded_paths.append(expanded)
    return expanded_paths


def owns_paths_with_new(value: str) -> list[tuple[str, bool]]:
    """Return expanded Owns paths paired with whether each carried a ``(new...)`` marker.

    Args:
        value: raw ``Owns:`` header segment value.

    Returns:
        Deduplicated list of ``(expanded_path, is_new)`` pairs.
    """
    paths: list[tuple[str, bool]] = []
    for token, is_new in owns_tokens_with_new(value):
        for expanded in _expand_owns_token(token):
            existing = next((i for i, (path, _) in enumerate(paths) if path == expanded), None)
            if existing is None:
                paths.append((expanded, is_new))
            elif is_new and not paths[existing][1]:
                paths[existing] = (expanded, True)
    return paths


def owns_paths(value: str) -> list[str]:
    """Return expanded, deduplicated Owns paths from an ``Owns:`` header value.

    Args:
        value: raw ``Owns:`` header segment value.

    Returns:
        Ordered list of expanded repo-relative paths or glob patterns.
    """
    paths: list[str] = []
    for token in owns_tokens(value):
        for expanded in _expand_owns_token(token):
            if expanded not in paths:
                paths.append(expanded)
    return paths


def owns_backtick_paths(value: str) -> list[str]:
    """Return expanded paths for every backticked token in an Owns value, ignoring parentheses.

    Args:
        value: raw ``Owns:`` header segment value.

    Returns:
        Ordered list of expanded repo-relative paths or glob patterns.
    """
    paths: list[str] = []
    for match in re.finditer(r"`([^`\n]+)`", value):
        for expanded in _expand_owns_token(match.group(1)):
            if expanded not in paths:
                paths.append(expanded)
    return paths


def owns_covers_path(owns: list[str], path: str) -> bool:
    """Return True when a repo-relative file path lies under one of the Owns entries.

    Args:
        owns: Owns path/glob entries.
        path: repo-relative path to check.

    Returns:
        True if any entry in ``owns`` covers ``path``.
    """
    return covers(owns, path)


def counted_owns(owns: str) -> tuple[list[str], list[str]]:
    """Split Owns paths into size-counted paths and excluded docs/test/locale paths.

    Args:
        owns: raw ``Owns:`` header value.

    Returns:
        Tuple of ``(counted_paths, excluded_paths)``.
    """
    counted: list[str] = []
    excluded: list[str] = []
    for path in owns_paths(owns):
        base = posixpath.basename(path)
        is_excluded = (
            path.startswith("docs/")
            or bool(set(path.split("/")) & _EXCLUDED_OWN_DIRS)
            or bool(re.search(r"(?:\.test\.|_test\.|\.spec\.)", base))
            or bool(re.fullmatch(r"test_.*\.py", base))
        )
        if is_excluded:
            excluded.append(path)
        else:
            counted.append(path)
    return counted, excluded
