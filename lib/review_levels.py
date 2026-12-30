#!/usr/bin/env python3
"""Chain review severity: split reviewer findings by level, keep follow-ups, detect diverging fix rounds.

State lives in a per-chain directory under the runs dir (kept across --replace-reviewer, cleared by a fresh run):
rl.block / rl.other (this round), rl.seen (level, round, text), rl.rounds (JSON list), rl.unlev (marker: reviewer output without levels).
"""
from __future__ import annotations

import json
import os
import re
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import quality

OLD_RE = re.compile(r"^(.+):([0-9]+) — (.+)$")


def _path(private: str, name: str) -> str:
    return os.path.join(private, name)


def _read_lines(path: str) -> list[str]:
    try:
        with open(path, encoding="utf-8") as f:
            return [ln.rstrip("\n") for ln in f if ln.strip()]
    except OSError:
        return []


def split_findings(text: str) -> tuple[list[str], list[str], bool]:
    """(BLOCK lines as `path:N — msg`, SHOULD/NOTE lines as `path:N — LEVEL: msg`, any line lacked a level)."""
    block: list[str] = []
    other: list[str] = []
    unlevelled = False
    for raw in text.splitlines():
        norm = quality.normalize_line(raw)
        match = quality.FINDING_RE.match(norm)
        if match:
            path, line_no, level, message = match.groups()
            if level == "BLOCK":
                block.append(f"{path}:{line_no} — {message}")
            else:
                other.append(f"{path}:{line_no} — {level}: {message}")
            continue
        if OLD_RE.match(norm):
            block.append(norm)
            unlevelled = True
    return block, other, unlevelled


def _diff_lines(root: str, repos_json: str, wt: str, base: str) -> int:
    """Changed lines (repo excludes applied) summed over every worktree of the chain."""
    try:
        with open(repos_json, encoding="utf-8") as f:
            worktrees = [r["worktree"] for r in json.load(f)] or [wt]
    except (OSError, ValueError, KeyError, TypeError):
        worktrees = [wt]
    try:
        patterns = list(quality.quality_values(root).get("exclude_paths") or [])
    except Exception:
        patterns = []
    total = 0
    for tree in worktrees:
        try:
            total += quality.changed_line_count(tree, base, patterns)
        except (ValueError, OSError):
            continue
    return total


def _files(block: list[str]) -> str:
    counts: dict[str, int] = {}
    for line in block:
        m = OLD_RE.match(line)
        if m:
            counts[m.group(1)] = counts.get(m.group(1), 0) + 1
    return ", ".join(f"{p} ({n})" for p, n in counts.items()) or "-"


def _load_rounds(private: str) -> list[dict]:
    try:
        with open(_path(private, "rl.rounds"), encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return []


def classify(private: str, rnd: int, root: str, repos_json: str, wt: str, base: str, text: str) -> str:
    block, other, unlevelled = split_findings(text)
    for name, lines in (("rl.block", block), ("rl.other", other)):
        with open(_path(private, name), "w", encoding="utf-8") as f:
            f.writelines(line + "\n" for line in lines)
    if unlevelled:
        open(_path(private, "rl.unlev"), "w").close()
    seen = {ln.split("\t", 2)[2] for ln in _read_lines(_path(private, "rl.seen")) if ln.count("\t") >= 2}
    with open(_path(private, "rl.seen"), "a", encoding="utf-8") as f:
        for level, lines in (("BLOCK", block), ("", other)):
            for line in lines:
                key = line
                if key not in seen:
                    seen.add(key)
                    lvl = level or quality.FINDING_RE.match(line).group(3)
                    f.write(f"{lvl}\t{rnd}\t{key}\n")
    rounds = [r for r in _load_rounds(private) if r["round"] != rnd]
    rounds.append({"round": rnd, "diff": _diff_lines(root, repos_json, wt, base), "blocks": len(block), "files": _files(block + other)})
    with open(_path(private, "rl.rounds"), "w", encoding="utf-8") as f:
        json.dump(rounds, f)
    return f"{len(block)} {len(other)} {1 if unlevelled else 0}"


def diverging(private: str, pct: int) -> str:
    rounds = sorted(_load_rounds(private), key=lambda r: r["round"])
    if len(rounds) < 2:
        return ""
    prev, cur = rounds[-2], rounds[-1]
    if prev["diff"] > 0 and cur["diff"] * 100 > prev["diff"] * (100 + pct):
        return f"diff grew {prev['diff']} -> {cur['diff']} lines (over {pct}%)"
    if prev["blocks"] > 0 and cur["blocks"] > 0 and cur["blocks"] >= prev["blocks"]:
        return f"BLOCK count did not drop ({prev['blocks']} -> {cur['blocks']})"
    return ""


def _cell(text: str) -> str:
    return text.replace("|", "\\|")


def drop_picked(private: str, picked_lines: list[str]) -> None:
    """Remove picked non-BLOCK findings from ``rl.seen`` so fixed items leave follow-ups.

    Args:
        private: Review-level state directory containing ``rl.seen``.
        picked_lines: Finding lines sent into the fix round.
    """
    picked = {line.strip() for line in picked_lines if line.strip()}
    if not picked:
        return
    seen_path = _path(private, "rl.seen")
    kept = []
    for line in _read_lines(seen_path):
        parts = line.split("\t", 2)
        if len(parts) >= 3 and parts[0] != "BLOCK" and parts[2] in picked:
            continue
        kept.append(line)
    with open(seen_path, "w", encoding="utf-8") as handle:
        handle.writelines(line + "\n" for line in kept)


def summary(private: str, state: str) -> str:
    out: list[str] = []
    if os.path.exists(_path(private, "rl.unlev")):
        out.append("\nReview levels: reviewer output had no BLOCK/SHOULD/NOTE levels; unlevelled findings treated as all BLOCK.")
    follow = [ln for ln in _read_lines(_path(private, "rl.seen")) if ln.split("\t", 1)[0] != "BLOCK"]
    if follow:
        out.append("\nFollow-ups (not blocking):")
        out.extend("- " + ln.split("\t", 2)[2] for ln in follow)
    if state.startswith("NEEDS-PM: fix rounds diverging"):
        out.append("\nFix rounds:\n\n| round | diff lines | BLOCK count | findings by file |\n|---|---|---|---|")
        for r in sorted(_load_rounds(private), key=lambda r: r["round"]):
            out.append(f"| {r['round']} | {r['diff']} | {r['blocks']} | {_cell(r['files'])} |")
    if state.startswith("NEEDS-PM: BLOCK after") or state.startswith("NEEDS-PM: fix rounds diverging"):
        first = {ln.split("\t", 2)[2]: ln.split("\t", 2)[:2] for ln in _read_lines(_path(private, "rl.seen")) if ln.count("\t") >= 2}
        out.append("\nOpen BLOCK findings:\n\n| finding | level | round first seen |\n|---|---|---|")
        for line in _read_lines(_path(private, "rl.block")):
            level, rnd = first.get(line, ["BLOCK", "?"])
            out.append(f"| {_cell(line)} | {level} | {rnd} |")
    return "\n".join(out) + ("\n" if out else "")


def main(argv: list[str]) -> int:
    """CLI entry point for ``review_levels.py``.

    Args:
        argv: Command-line arguments including the script path.

    Returns:
        Exit status code (0 on success, 1 on non-diverging check, 2 on bad usage).
    """
    cmd = argv[1] if len(argv) > 1 else ""
    if cmd == "classify" and len(argv) == 8:
        print(classify(argv[2], int(argv[3]), argv[4], argv[5], argv[6], argv[7], sys.stdin.read()))
        return 0
    if cmd == "diverge" and len(argv) == 4:
        reason = diverging(argv[2], int(argv[3]))
        if reason:
            print(reason)
            return 0
        return 1
    if cmd == "summary" and len(argv) == 4:
        sys.stdout.write(summary(argv[2], argv[3]))
        return 0
    if cmd == "drop-picked" and len(argv) == 4:
        drop_picked(argv[2], _read_lines(argv[3]))
        return 0
    print("usage: review_levels.py classify|diverge|summary|drop-picked ...", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv))
