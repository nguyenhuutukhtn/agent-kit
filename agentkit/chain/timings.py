"""Per-stage wall-time rows, chain report rendering and the `--timings` summary."""

from __future__ import annotations

import datetime
import json
import os
import statistics
import tempfile
from typing import Any, cast

from agentkit.shared.lock import locked

GROUP_COLUMNS = ("code", "verify", "review", "fix", "test/quality", "check", "other")
SUMMARY_COLUMNS = (*GROUP_COLUMNS, "total")
STAGE_GROUPS = {
    "code": "code",
    "verify": "verify",
    "review": "review",
    "fix": "fix",
    "test": "test/quality",
    "quality": "test/quality",
    "check": "check",
    "gate": "other",
    "join": "other",
    "rebase": "other",
    "pr": "other",
}


def chains_dir() -> str:
    """Return the chain records directory."""
    return os.path.join(os.environ.get("AGENT_RUNS_DIR") or os.path.expanduser("~/.agent-runs"), "chains")


def now_utc() -> datetime.datetime:
    """Return the current UTC datetime."""
    return datetime.datetime.now(datetime.UTC)


def now_iso() -> str:
    """Return the current UTC time as an ISO 8601 string."""
    return now_utc().isoformat()


def parse_time(value: object) -> datetime.datetime | None:
    """Parse an ISO 8601 timestamp into an aware UTC datetime.

    Args:
        value: Timestamp value to parse.
    """
    if isinstance(value, datetime.datetime):
        moment = value
    elif isinstance(value, str) and value.strip():
        text = value.strip()
        if text.endswith("Z"):
            text = text[:-1] + "+00:00"
        try:
            moment = datetime.datetime.fromisoformat(text)
        except ValueError:
            return None
    else:
        return None
    if moment.tzinfo is None:
        moment = moment.replace(tzinfo=datetime.UTC)
    return moment.astimezone(datetime.UTC)


def make_row(
    stage: str,
    start: object = None,
    end: object = None,
    note: str = "",
    seconds: float | None = None,
) -> dict[str, Any]:
    """Build one timing row with clamped start and end and computed seconds.

    Args:
        stage: Stage name for the row.
        start: Optional start timestamp.
        end: Optional end timestamp.
        note: Optional note for the row.
        seconds: Optional duration override; computed from start and end when None.
    """
    now = now_utc()
    start_dt = parse_time(start) if start not in (None, "") else now
    end_dt = parse_time(end) if end not in (None, "") else now
    if start_dt is None:
        start_dt = now
    if end_dt is None:
        end_dt = now
    if end_dt < start_dt:
        end_dt = start_dt
    elapsed = max(0.0, (end_dt - start_dt).total_seconds()) if seconds is None else max(0.0, float(seconds))
    return {
        "stage": str(stage),
        "start": start_dt.isoformat(),
        "end": end_dt.isoformat(),
        "seconds": round(elapsed, 3),
        "note": str(note or ""),
    }


def _read_json(path: str) -> dict[str, Any] | None:
    try:
        with open(path, encoding="utf-8") as handle:
            data = json.load(handle)
    except (OSError, ValueError, TypeError):
        return None
    if not isinstance(data, dict):
        return None
    return cast(dict[str, Any], data)


def append_timing(ident: str, row: dict[str, Any], directory: str | None = None) -> dict[str, Any] | None:
    """Append one timing row to a chain record under its file lock.

    Args:
        ident: Chain identifier.
        row: Timing row to append.
        directory: Optional chain records directory.
    """
    target = directory or chains_dir()
    path = os.path.join(target, ident + ".json")
    if not os.path.isfile(path):
        return None
    os.makedirs(target, exist_ok=True)
    with locked(os.path.join(target, "." + ident + ".lock")):
        data = _read_json(path)
        if data is None:
            return None
        rows = data.get("timings")
        if not isinstance(rows, list):
            rows = []
        cast(list[Any], rows).append(row)
        data["timings"] = rows
        fd, temp = tempfile.mkstemp(dir=target, prefix=".timings-")
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as handle:
                json.dump(data, handle)
            os.replace(temp, path)
        finally:
            if os.path.exists(temp):
                os.unlink(temp)
        return row


def stage_group(stage: str) -> str:
    """Map a stage name to its summary column.

    Args:
        stage: Stage name to group.
    """
    key = stage.strip().lower()
    if key in STAGE_GROUPS:
        return STAGE_GROUPS[key]
    if key.startswith("fix"):
        return "fix"
    if key.startswith("verify"):
        return "verify"
    if key.startswith("review"):
        return "review"
    if key.startswith("test") or key.startswith("quality"):
        return "test/quality"
    if key.startswith("check"):
        return "check"
    if key.startswith("code"):
        return "code"
    return "other"


def _row_seconds(item: dict[str, Any]) -> float:
    raw = item.get("seconds")
    if isinstance(raw, (int, float)) and not isinstance(raw, bool):
        return max(0.0, float(raw))
    start = parse_time(item.get("start"))
    end = parse_time(item.get("end"))
    if start is not None and end is not None:
        return max(0.0, (end - start).total_seconds())
    return 0.0


def render_table(rows: list[Any], started: object = None, end: object = None) -> str:
    """Render timing rows as the Markdown table and total wall-time line.

    Args:
        rows: Timing row dictionaries to render.
        started: Optional chain start timestamp for the total.
        end: Optional end timestamp for the total.
    """
    entries: list[tuple[datetime.datetime, datetime.datetime, int, dict[str, Any]]] = []
    now = now_utc()
    for index, item in enumerate(rows):
        if not isinstance(item, dict):
            continue
        row = cast(dict[str, Any], item)
        start = parse_time(row.get("start")) or now
        stop = parse_time(row.get("end")) or start
        entries.append((start, stop, index, row))
    entries.sort(key=lambda entry: (entry[0], entry[1], entry[2]))
    lines = ["", "## Timings", "", "| stage | start | end | seconds | note |", "| --- | --- | --- | --- | --- |"]
    for start_dt, end_dt, _index, row in entries:
        note = str(row.get("note") or "").replace("|", "\\|")
        seconds = _row_seconds(row)
        stage = row.get("stage") or ""
        lines.append(f"| {stage} | {start_dt.isoformat()} | {end_dt.isoformat()} | {seconds:.2f} | {note} |")
    end_dt = parse_time(end) or now
    start_dt = parse_time(started)
    if start_dt is None:
        start_dt = entries[0][0] if entries else end_dt
    if end_dt < start_dt:
        end_dt = start_dt
    total = max(0.0, (end_dt - start_dt).total_seconds())
    lines.append("")
    lines.append(f"Total wall time: {total:.2f}s ({start_dt.isoformat()} -> {end_dt.isoformat()})")
    return "\n".join(lines) + "\n"


def render_report(ident: str, directory: str | None = None, end: object = None) -> str:
    """Render the `## Timings` section for a chain record.

    Args:
        ident: Chain identifier.
        directory: Optional chain records directory.
        end: Optional end timestamp for the total.
    """
    target = directory or chains_dir()
    data = _read_json(os.path.join(target, ident + ".json")) or {}
    rows = data.get("timings")
    if not isinstance(rows, list):
        rows = []
    return render_table(cast(list[Any], rows), started=data.get("started"), end=end)


def refresh_chain_report(ident: str, directory: str | None = None) -> bool:
    """Rewrite the `## Timings` section of build/logs/<ID>.chain.md from the chain record.

    Args:
        ident: Chain identifier.
        directory: Optional chain records directory.
    """
    target = directory or chains_dir()
    data = _read_json(os.path.join(target, ident + ".json"))
    if data is None:
        return False
    logs_root = data.get("logs_root") or data.get("root")
    if not isinstance(logs_root, str) or not logs_root:
        return False
    path = os.path.join(logs_root, "build", "logs", ident + ".chain.md")
    try:
        with open(path, encoding="utf-8") as handle:
            text = handle.read()
    except OSError:
        return False
    rows = data.get("timings")
    if not isinstance(rows, list):
        rows = []
    section = render_table(cast(list[Any], rows), started=data.get("started"))
    marker = "\n## Timings\n"
    index = text.find(marker)
    text = text[:index] + section if index != -1 else text.rstrip("\n") + "\n" + section
    try:
        fd, temp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".timings-md-")
    except OSError:
        return False
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(text)
        os.replace(temp, path)
    except OSError:
        return False
    finally:
        if os.path.exists(temp):
            os.unlink(temp)
    return True


def _wall_total(record: dict[str, Any], rows: list[Any], now: datetime.datetime) -> float | None:
    """Return the total wall time from record start to end or latest row end."""
    start = parse_time(record.get("started"))
    end = parse_time(record.get("ended"))
    if start is not None and end is not None:
        return max(0.0, (end - start).total_seconds())
    if start is None:
        return None
    if end is None:
        ends = [
            parsed
            for item in rows
            if isinstance(item, dict)
            for parsed in [parse_time(cast(dict[str, Any], item).get("end"))]
            if parsed is not None
        ]
        end = max(ends) if ends else now
    return max(0.0, (end - start).total_seconds())


def summarize_record(record: dict[str, Any], ident: str, now: datetime.datetime) -> dict[str, Any]:
    """Summarize one chain record into per-group seconds and total.

    Args:
        record: Chain record dictionary.
        ident: Chain identifier.
        now: Current timestamp used when the record has no end.
    """
    row: dict[str, Any] = {"chain": ident}
    raw_rows = record.get("timings")
    if not isinstance(raw_rows, list) or not raw_rows:
        for column in SUMMARY_COLUMNS:
            row[column] = None
        return row
    totals = {column: 0.0 for column in GROUP_COLUMNS}
    for item in cast(list[Any], raw_rows):
        if not isinstance(item, dict):
            continue
        entry = cast(dict[str, Any], item)
        group = stage_group(str(entry.get("stage") or ""))
        totals[group] += _row_seconds(entry)
    for column in GROUP_COLUMNS:
        row[column] = round(totals.get(column, 0.0), 3)
    total = _wall_total(record, cast(list[Any], raw_rows), now)
    row["total"] = round(total, 3) if total is not None else None
    return row


def median_row(rows: list[dict[str, Any]]) -> dict[str, Any]:
    """Return the median row across summarized chain rows.

    Args:
        rows: Summarized chain rows.
    """
    median: dict[str, Any] = {"chain": "median"}
    for column in SUMMARY_COLUMNS:
        values = [
            float(value)
            for row in rows
            for value in [row.get(column)]
            if isinstance(value, (int, float)) and not isinstance(value, bool)
        ]
        median[column] = round(float(statistics.median(values)), 3) if values else None
    return median


def summarize(
    directory: str | None = None,
    since_hours: float = 24.0,
    now: datetime.datetime | str | None = None,
) -> dict[str, Any]:
    """Summarize chain records started within the since window.

    Args:
        directory: Optional chain records directory.
        since_hours: Window length in hours before now.
        now: Optional current timestamp.
    """
    target = directory or chains_dir()
    moment = parse_time(now) if now is not None else now_utc()
    if moment is None:
        moment = now_utc()
    cutoff = moment - datetime.timedelta(hours=float(since_hours))
    try:
        names = sorted(os.listdir(target))
    except OSError:
        names = []
    selected: list[tuple[datetime.datetime, str, dict[str, Any]]] = []
    for name in names:
        if not name.endswith(".json") or name.endswith((".pipeline.json", ".check.json")) or name.startswith("."):
            continue
        data = _read_json(os.path.join(target, name))
        if data is None:
            continue
        started = parse_time(data.get("started"))
        if started is None or started < cutoff or started > moment:
            continue
        ident = data.get("id")
        selected.append((started, str(ident) if isinstance(ident, str) and ident else name[:-5], data))
    selected.sort(key=lambda entry: (entry[0], entry[1]))
    rows = [summarize_record(record, ident, moment) for _started, ident, record in selected]
    return {"rows": rows, "median": median_row(rows)}


def _format_value(value: object) -> str:
    if value is None:
        return "-"
    if isinstance(value, (int, float)) and not isinstance(value, bool):
        return f"{float(value):.2f}"
    return str(value)


def format_text(summary: dict[str, Any]) -> str:
    """Format a summary as a fixed-width text table.

    Args:
        summary: Summary dictionary with rows and median.
    """
    headers = ("chain", *SUMMARY_COLUMNS)
    output_rows: list[list[str]] = []
    for row in cast(list[dict[str, Any]], summary.get("rows") or []):
        output_rows.append(
            [str(row.get("chain") or "")] + [_format_value(row.get(column)) for column in SUMMARY_COLUMNS]
        )
    median = cast(dict[str, Any], summary.get("median") or {})
    output_rows.append(["median"] + [_format_value(median.get(column)) for column in SUMMARY_COLUMNS])
    widths = [len(header) for header in headers]
    for row in output_rows:
        for index, cell in enumerate(row):
            widths[index] = max(widths[index], len(cell))

    def aligned(values: list[str]) -> str:
        """Align one row of cells to the column widths.

        Args:
            values: Cell values for one row.
        """
        cells = [
            values[index].ljust(widths[index]) if index == 0 else values[index].rjust(widths[index])
            for index in range(len(headers))
        ]
        return "  ".join(cells)

    return "\n".join([aligned(list(headers)), *(aligned(row) for row in output_rows)]) + "\n"


def format_json(summary: dict[str, Any]) -> str:
    """Format a summary as indented JSON.

    Args:
        summary: Summary dictionary with rows and median.
    """
    return json.dumps(summary, indent=2) + "\n"


def cmd_timing_now(_argv: list[str]) -> int:
    """Print the current UTC timestamp used for timing rows.

    Args:
        _argv: Pipeline CLI arguments (unused).
    """
    print(now_iso())
    return 0


__all__ = [
    "GROUP_COLUMNS",
    "STAGE_GROUPS",
    "SUMMARY_COLUMNS",
    "append_timing",
    "chains_dir",
    "cmd_timing_now",
    "format_json",
    "format_text",
    "make_row",
    "median_row",
    "now_iso",
    "now_utc",
    "parse_time",
    "refresh_chain_report",
    "render_report",
    "render_table",
    "stage_group",
    "summarize",
    "summarize_record",
]
