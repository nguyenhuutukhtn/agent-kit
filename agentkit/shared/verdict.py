"""Single tolerant VERDICT line parser and filter shared by chain sites."""

from __future__ import annotations

import re
from collections.abc import Collection

VERDICT_RE = re.compile(r"^(?:\*\*|`)?VERDICT:\s*(?:\*\*|`)?(PASS|FAIL|FIX)(?:\*\*|`)?$")


def _verdict_word(line: str) -> str | None:
    match = VERDICT_RE.fullmatch(line.strip())
    return match.group(1) if match else None


def parse(text: str, allowed: Collection[str], require_last: bool = False) -> str | None:
    """Return the last accepted verdict word in `text`, or None.

    Lines may be plain, wrapped in `**` or backticks around the whole line or just the word, and may have
    surrounding whitespace; matching is case-sensitive. Blank lines and `usage: model=` lines are skipped, and
    the last meaningful verdict wins. With `require_last`, the last non-blank, non-usage line must carry an
    accepted verdict, so trailing prose yields None.
    """
    for raw in reversed(text.splitlines()):
        line = raw.strip()
        if not line or line.startswith("usage: model="):
            continue
        word = _verdict_word(line)
        if word is not None and word in allowed:
            return word
        if require_last:
            return None
    return None


def strip(text: str) -> str:
    """Remove every plain or wrapped verdict line (PASS, FIX or FAIL), keeping other lines."""
    kept = [line + "\n" for line in text.splitlines() if _verdict_word(line) is None]
    return "".join(kept)
