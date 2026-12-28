"""Token usage series aggregation across local project ``.usage.jsonl`` ledgers."""

from __future__ import annotations

import datetime
import json
import os
from typing import Any, cast

import agentkit.snapshot.io as snapshot_io
from agentkit.snapshot.compat import close


def _month_offset(today: datetime.date, offset: int) -> datetime.date:
    total_months = today.year * 12 + today.month - 1 + offset
    return datetime.date(total_months // 12, total_months % 12 + 1, 1)


def _initial_series(today: datetime.date) -> dict[str, list[dict[str, Any]]]:
    """Create empty day (14), week (8), and month (6) usage buckets ending at ``today``."""
    monday = today - datetime.timedelta(days=today.weekday())
    starts = {
        "day": [today - datetime.timedelta(days=i) for i in range(13, -1, -1)],
        "week": [monday - datetime.timedelta(weeks=i) for i in range(7, -1, -1)],
        "month": [_month_offset(today, -i) for i in range(5, -1, -1)],
    }
    series: dict[str, list[dict[str, Any]]] = {}
    for kind, dates in starts.items():
        rows: list[dict[str, Any]] = []
        for date in dates:
            iso = date.isocalendar()
            key = (
                date.isoformat()
                if kind == "day"
                else (f"{iso[0]:04d}-W{iso[1]:02d}" if kind == "week" else date.strftime("%Y-%m"))
            )
            label = (
                date.strftime("%a %-d %b")
                if kind == "day"
                else (date.strftime("%-d %b") if kind == "week" else date.strftime("%b %Y"))
            )
            rows.append(
                {
                    "key": key,
                    "label": label,
                    "start": date.isoformat(),
                    "input": 0,
                    "cached": 0,
                    "output": 0,
                    "requests": 0,
                    "projects": [],
                }
            )
        series[kind] = rows
    return series


def _discover_roots() -> list[str]:
    """Collect sorted project roots referenced by active and archived run records."""
    runs, _ = snapshot_io.records("", ".run.json")
    archived, _ = snapshot_io.records("archive", ".run.json")
    roots: set[str] = set()
    for run in runs + archived:
        path = run.get("cwd")
        if not isinstance(path, str) or not os.path.isdir(path):
            continue
        current = os.path.abspath(path)
        while not os.path.isdir(os.path.join(current, "build", "logs")) and not os.path.exists(
            os.path.join(current, ".git")
        ):
            parent = os.path.dirname(current)
            if parent == current:
                break
            current = parent
        roots.add(current)
    return sorted(roots)


def _apply_usage_line(line: bytes, root: str, series: dict[str, list[dict[str, Any]]]) -> bool:
    """Parse one ``.usage.jsonl`` line and accumulate into ``series``; return False if malformed."""
    try:
        raw: object = json.loads(line.decode("utf-8"))
        if isinstance(raw, dict) and cast("dict[str, object]", raw).get("usage") is None:
            return True
        if not isinstance(raw, dict) or not isinstance(cast("dict[str, object]", raw).get("usage"), dict):
            raise ValueError("invalid entry")
        entry = cast("dict[str, Any]", raw)
        date = datetime.datetime.fromisoformat(str(entry["time"]).replace("Z", "+00:00")).astimezone().date()
        usage = cast("dict[str, Any]", entry["usage"])
        provider = entry.get("provider") or usage.get("provider") or "-"
        cached = close.ledger_number(usage, "cached")
        values = {
            "input": close.ledger_number(usage, "prompt") + (cached if provider in close.CACHED_OUTSIDE_PROMPT else 0),
            "cached": cached,
            "output": close.ledger_number(usage, "output"),
            "requests": close.ledger_number(usage, "requests"),
        }
        iso = date.isocalendar()
        keys = {"day": date.isoformat(), "week": f"{iso[0]:04d}-W{iso[1]:02d}", "month": date.strftime("%Y-%m")}
        project_name = snapshot_io.repo_name(root)
        _add_to_buckets(series, keys, project_name, values)
        return True
    except (ValueError, TypeError, KeyError, AttributeError, OverflowError, UnicodeError, RecursionError):
        return False


def _add_to_buckets(
    series: dict[str, list[dict[str, Any]]],
    keys: dict[str, str],
    project_name: str | None,
    values: dict[str, int],
) -> None:
    """Add ``values`` to the matching day/week/month buckets and per-project totals."""
    for kind, rows in series.items():
        bucket = next((row for row in rows if row["key"] == keys[kind]), None)
        if bucket is None:
            continue
        projects = cast("list[dict[str, Any]]", bucket["projects"])
        project: dict[str, Any] | None = next((entry for entry in projects if entry["name"] == project_name), None)
        if project is None:
            project = {"name": project_name, "input": 0, "cached": 0, "output": 0, "requests": 0}
            projects.append(project)
        for key, amount in values.items():
            bucket[key] = int(bucket[key]) + amount
            project[key] = int(project[key]) + amount


def _consume_root(root: str, series: dict[str, list[dict[str, Any]]]) -> int:
    """Read all ``.usage.jsonl`` files under ``<root>/build/logs`` and return skipped line count."""
    try:
        directory = snapshot_io.logs_fd(root)
    except OSError:
        return 0
    try:
        names = [name for name in os.listdir(directory) if name.endswith(".usage.jsonl")]
    finally:
        os.close(directory)
    skipped = 0
    for name in names:
        try:
            with os.fdopen(snapshot_io.safe_file(root, name), "rb") as handle:
                for line in handle:
                    if not _apply_usage_line(line, root, series):
                        skipped += 1
        except (OSError, ValueError, SystemExit):
            skipped += 1
    return skipped


def token_snapshot() -> dict[str, Any]:
    """Aggregate day/week/month token usage series across all known run repositories.

    Returns:
        Dictionary with ``generated``, ``skipped``, and ``series`` (``day``/``week``/``month``).
    """
    now = datetime.datetime.now().astimezone()
    override = os.environ.get("AGENT_KIT_SNAPSHOT_NOW")
    if override:
        now = datetime.datetime.fromisoformat(override.replace("Z", "+00:00")).astimezone()
    series = _initial_series(now.date())
    skipped = sum(_consume_root(root, series) for root in _discover_roots())
    for rows in series.values():
        for row in rows:
            cast("list[dict[str, Any]]", row["projects"]).sort(
                key=lambda project: (-(int(project["input"]) + int(project["output"])), str(project["name"]))
            )
    return {"generated": now.isoformat(), "skipped": skipped, "series": series}
