"""Markdown and metadata header parsing helpers for agent-kit briefs."""

from __future__ import annotations

import re

ALLOWED_STAGES = ("code", "verify", "test", "review", "quality", "join", "check", "pr")


def code_spans(text: str) -> list[tuple[str, bool]]:
    """Return ``(content, is_single)`` pairs for every markdown code span.

    A run of n backticks closes only on a run of exactly n, so fenced code blocks
    and double-backtick literals never leak their contents as inline tokens.

    Args:
        text: raw markdown text to scan.

    Returns:
        Ordered list of ``(span_content, is_single_backtick)`` tuples.
    """
    spans: list[tuple[str, bool]] = []
    index = 0
    length = len(text)
    while index < length:
        if text[index] != "`":
            index += 1
            continue
        start = index
        while index < length and text[index] == "`":
            index += 1
        size = index - start
        closing = _find_closing_backticks(text, index, size)
        if closing is None:
            break
        spans.append((text[index:closing], size == 1))
        index = closing + size
    return spans


def _find_closing_backticks(text: str, start: int, size: int) -> int | None:
    """Locate the start index of the next backtick run of exact length ``size``."""
    length = len(text)
    probe = start
    while probe < length:
        if text[probe] != "`":
            probe += 1
            continue
        end = probe
        while end < length and text[end] == "`":
            end += 1
        if end - probe == size:
            return probe
        probe = end
    return None


def inline_tokens(text: str) -> list[str]:
    """Return the contents of all single-backtick code spans in ``text``.

    Args:
        text: raw markdown text to scan.

    Returns:
        Contents of single-backtick spans in source order.
    """
    return [content for content, single in code_spans(text) if single]


def unfenced(text: str) -> str:
    """Drop fenced code blocks so examples inside them are not parsed as metadata.

    Args:
        text: markdown document text.

    Returns:
        Text with ````` ``` ````` and ``~~~`` fenced blocks removed.
    """
    kept: list[str] = []
    active_fence = ""
    for line in text.splitlines():
        marker = line.lstrip()[:3]
        if marker in ("```", "~~~"):
            active_fence = "" if active_fence == marker else (active_fence or marker)
            continue
        if not active_fence:
            kept.append(line)
    return "\n".join(kept)


def header_text(text: str) -> str:
    """Return the brief text preceding the first level-2 section heading.

    Args:
        text: full markdown brief text.

    Returns:
        Header portion before the first ``\\n## `` heading.
    """
    return text.split("\n## ", 1)[0]


def section_text(text: str, name: str) -> str | None:
    """Extract the body of a level-2 markdown section by exact heading name.

    Args:
        text: markdown document text.
        name: exact ``## <name>`` heading to locate.

    Returns:
        Body text up to the next level-2 heading, or ``None`` if absent.
    """
    match = re.search(r"^## " + re.escape(name) + r"[ \t\r]*$", text, re.M)
    if not match:
        return None
    rest = text[match.end() :]
    return re.split(r"^## ", rest, maxsplit=1, flags=re.M)[0]


def unwrap_backticks(value: str) -> str:
    """Strip a single wrapping backtick pair while leaving multi-span lists intact.

    Args:
        value: raw header value string.

    Returns:
        Trimmed value with one outer backtick pair removed if present.
    """
    value = value.strip()
    if len(value) >= 2 and value.startswith("`") and value.endswith("`") and value.count("`") == 2:
        value = value[1:-1].strip()
    return value


def _segment_value(line: str, key: str) -> str | None:
    for segment in line.rstrip("\r\n").split(" · "):
        name, separator, value = segment.partition(": ")
        if separator and name.strip() == key:
            return value.strip()
        if not separator and segment.strip() == f"{key}:":
            return ""
    return None


def header_segment_with_line(text: str, key: str) -> tuple[str | None, int | None]:
    """Find a ``Key: value`` header segment and its 1-based line number.

    Args:
        text: full markdown brief text.
        key: header field name to look up.

    Returns:
        Tuple of ``(value, line_number)``, or ``(None, None)`` when absent.
    """
    for line_no, line in enumerate(header_text(text).splitlines(), 1):
        if line.startswith("<!--"):
            continue
        found = _segment_value(line, key)
        if found is not None:
            return found, line_no
    return None, None


def header_segment(text: str, key: str) -> str | None:
    """Find a ``Key: value`` header segment value in a brief header.

    Args:
        text: full markdown brief text.
        key: header field name to look up.

    Returns:
        Trimmed segment value, empty string for bare ``Key:``, or ``None`` if absent.
    """
    return header_segment_with_line(text, key)[0]


def parse_stages(text: str) -> tuple[list[str] | None, list[tuple[int, str]]]:
    """Parse an optional ``Stages:`` header into validated stage names and errors.

    Args:
        text: full markdown brief text.

    Returns:
        Tuple of ``(stage_list_or_None, [(line_number, error_message), ...])``.
    """
    raw, line_no = header_segment_with_line(text, "Stages")
    if raw is None or line_no is None:
        return None, []
    if not raw.strip():
        return [], [(line_no, "must list at least one stage")]
    stages: list[str] = []
    errors: list[tuple[int, str]] = []
    for part in raw.split(","):
        stage_name = unwrap_backticks(part.strip())
        if not stage_name:
            errors.append((line_no, "empty stage name"))
        elif stage_name not in ALLOWED_STAGES:
            errors.append((line_no, f"unknown stage {stage_name}"))
        elif stage_name not in stages:
            stages.append(stage_name)
    return stages, errors


def legacy_tooling_warnings(body: str) -> list[str]:
    """Warn when Input/Output sections ask to run lint or format rewrites on legacy files.

    Args:
        body: combined Input and Output section text (unfenced).

    Returns:
        List of zero or one warning messages.
    """
    if re.search(r"per-file-ignores|format exclude|baseline file|basedpyright-baseline\.json", body, re.I):
        return []
    edit = re.search(r"noqa|--fix\b|ruff format|legacy files", body, re.I)
    if not edit or not re.search(r"\b(?:ruff|lint\w*|format\w*|basedpyright|pyright|type-?check\w*)\b", body, re.I):
        return []
    return [
        f"mentions `{edit.group(0)}` for lint/format tooling, which edits legacy files outside Owns; "
        "record the debt in tool config instead (ruff `per-file-ignores`, ruff format `exclude`, "
        "basedpyright-baseline.json) and leave legacy files untouched"
    ]
