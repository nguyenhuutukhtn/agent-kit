#!/usr/bin/env python3
"""agent-kit pm-usage: weekly PM (Claude) token summary from docs/scorecard.jsonl."""
from __future__ import annotations

import datetime
import json
import sys

USAGE = "usage: agent-kit pm-usage --scorecard <file> [--weeks N]"


def week_of(record: dict) -> str | None:
    # Legacy records have `date` (YYYY-MM-DD) but no `closed_at`.
    try:
        stamp = datetime.datetime.fromisoformat(str(record.get("closed_at") or record.get("date")).replace("Z", "+00:00"))
    except ValueError:
        return None
    year, week, _ = stamp.isocalendar()
    return "%d-W%02d" % (year, week)


def summarize(lines: list[str]) -> dict[str, dict]:
    weeks: dict[str, dict] = {}
    for line in lines:
        try:
            rec = json.loads(line)
        except ValueError:
            continue
        week = week_of(rec) if isinstance(rec, dict) else None
        if not week:
            continue
        row = weeks.setdefault(week, {"tasks": 0, "unknown": 0, "requests": 0, "input": 0, "cache": 0, "output": 0})
        row["tasks"] += 1
        pm = rec.get("pm")
        if not isinstance(pm, dict):
            row["unknown"] += 1
            continue
        row["requests"] += int(pm.get("requests") or 0)
        row["input"] += int(pm.get("input") or 0)
        row["cache"] += int(pm.get("cache_read") or 0) + int(pm.get("cache_write") or 0)
        row["output"] += int(pm.get("output") or 0)
    return weeks


def render(weeks: dict[str, dict], limit: int | None) -> str:
    names = sorted(weeks)[-limit:] if limit else sorted(weeks)
    out = ["week      tasks  unknown  requests  input  cache  output  output/task"]
    for name in names:
        r = weeks[name]
        known = r["tasks"] - r["unknown"]
        per = "%d" % (r["output"] // known) if known else "unknown"
        out.append("%-9s %5d  %7d  %8d  %5d  %5d  %6d  %s" % (
            name, r["tasks"], r["unknown"], r["requests"], r["input"], r["cache"], r["output"], per))
    return "\n".join(out)


def main(argv: list[str]) -> int:
    scorecard, limit, i = None, None, 0
    while i < len(argv):
        if argv[i] == "--scorecard" and i + 1 < len(argv):
            scorecard, i = argv[i + 1], i + 2
        elif argv[i] == "--weeks" and i + 1 < len(argv) and argv[i + 1].isdigit() and int(argv[i + 1]) > 0:
            limit, i = int(argv[i + 1]), i + 2
        else:
            print(USAGE, file=sys.stderr)
            return 2
    if not scorecard:
        print(USAGE, file=sys.stderr)
        return 2
    try:
        with open(scorecard, encoding="utf-8") as handle:
            lines = handle.readlines()
    except OSError as exc:
        print("agent-kit pm-usage: cannot read %s: %s" % (scorecard, exc.strerror or exc), file=sys.stderr)
        return 1
    print(render(summarize(lines), limit))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
