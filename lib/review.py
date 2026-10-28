#!/usr/bin/env python3
"""Build an inline GitHub review or summary from agent-kit findings."""

from __future__ import annotations

import argparse
import json
import re
import subprocess
from pathlib import Path


FINDING = re.compile(r"^(.*):(\d+) — (.*)$")
HUNK = re.compile(r"^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@")


def right_side_lines(diff: str) -> dict[str, set[int]]:
    allowed: dict[str, set[int]] = {}
    path = None
    new_line = None
    in_hunk = False
    for row in diff.splitlines():
        if row.startswith("diff --git "):
            path, new_line, in_hunk = None, None, False
        elif not in_hunk and row.startswith("+++ b/"):
            path = row[6:].rstrip("\t")
            allowed.setdefault(path, set())
        elif match := HUNK.match(row):
            new_line = int(match.group(1))
            in_hunk = True
        elif in_hunk and path is not None and new_line is not None:
            if row.startswith("+"):
                allowed[path].add(new_line)
                new_line += 1
            elif row.startswith("-"):
                continue
            elif not row.startswith("\\"):
                new_line += 1
    return allowed


def prefixed(prefix: str, raw: str) -> str:
    match = FINDING.match(raw)
    if match:
        path, line, message = match.groups()
        return f"{prefix} {path}:{line} — {message}"
    return f"{prefix} {raw}"


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("findings", type=Path)
    parser.add_argument("output", type=Path)
    parser.add_argument("--base", required=True)
    parser.add_argument("--label", required=True)
    parser.add_argument("--reviewer", required=True)
    parser.add_argument("--mode", choices=("inline", "summary", "none"), required=True)
    args = parser.parse_args()
    prefix = f"[{args.label} · {args.reviewer}]"
    rows = [row for row in args.findings.read_text(encoding="utf-8").splitlines() if row.strip()]

    if args.mode in ("summary", "none"):
        if rows:
            text = "\n".join(prefixed(prefix, row) for row in rows) + "\n"
        else:
            text = f"{prefix} No findings.\n"
        args.output.write_text(text, encoding="utf-8")
        if args.mode == "none":
            print(text, end="")
        return 0

    diff = subprocess.check_output(
        ["git", "-c", "core.quotePath=false", "diff", "--unified=0", f"{args.base}...HEAD"],
        text=True,
    )
    allowed = right_side_lines(diff)
    comments = []
    body = []
    for raw in rows:
        match = FINDING.match(raw)
        if match and int(match.group(2)) in allowed.get(match.group(1), set()):
            comments.append(
                {
                    "path": match.group(1),
                    "line": int(match.group(2)),
                    "side": "RIGHT",
                    "body": f"{prefix} {match.group(3)}",
                }
            )
        else:
            body.append(prefixed(prefix, raw))
    payload = {
        "body": "\n".join(body) if body else f"{prefix} Inline findings only.",
        "event": "COMMENT",
        "comments": comments,
    }
    args.output.write_text(json.dumps(payload, ensure_ascii=False), encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
