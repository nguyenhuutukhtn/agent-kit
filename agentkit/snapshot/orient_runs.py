"""Live and dead-without-result runs section for ``agent-kit orient``."""

from __future__ import annotations

from typing import Any

from agentkit.snapshot import io as snapshot_io
from agentkit.snapshot.compat import runstatus


def format_idle(seconds: float | None) -> str:
    """Compact log idle duration (seconds, minutes, hours or days).

    Args:
        seconds: elapsed seconds since the log was written, or None when unknown.
    """
    if seconds is None:
        return "unknown"
    value = int(seconds)
    if value < 60:
        return f"{value}s"
    if value < 3600:
        return f"{value // 60}m"
    if value < 86400:
        return f"{value // 3600}h"
    return f"{value // 86400}d"


def run_tool(record: dict[str, Any]) -> str:
    """Launcher (preferred) or agent name shown for a run.

    Args:
        record: run record dictionary.
    """
    for key in ("launcher", "agent"):
        value = record.get(key)
        if isinstance(value, str) and value:
            return value
    return "?"


def runs_lines(records: list[dict[str, Any]], now: float | None = None) -> list[str]:
    """One orient line per live or dead-without-result run.

    Args:
        records: run record dictionaries.
        now: current Unix time used for log idle ages; None uses the clock.
    """
    lines: list[str] = []
    for record in sorted(records, key=lambda item: str(item.get("id", ""))):
        state = runstatus.wait_state(record)
        if state not in ("running", "stale"):
            continue
        ident = record.get("id")
        idle = format_idle(runstatus.log_idle_seconds(record, now))
        line = f"{ident} {run_tool(record)} {state} log idle {idle}"
        if state == "running" and record.get("attached") is not False:
            line += " dies on reset"
        lines.append(line)
    return lines


def section() -> str:
    """The complete ``== runs ==`` section, or "" when no matching runs exist."""
    records, _skipped = snapshot_io.records("", ".run.json")
    lines = runs_lines(records)
    return "" if not lines else "== runs ==\n" + "\n".join(lines)


def main() -> int:
    """Print the runs section when matching runs exist."""
    text = section()
    if text:
        print(text)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
