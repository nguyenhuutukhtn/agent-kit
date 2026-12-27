"""Quota/model parsing and cache helpers for the agy worker adapter."""

from __future__ import annotations

import contextlib
import json
import os
import re
import tempfile
from typing import Any, cast

REQUIRED_WEEKLY = {
    "gemini": [("Gemini Models", "weekly")],
    "argon": [("Gemini Models", "weekly"), ("Gemini 4 Argon", "weekly")],
    "claude": [("Claude and GPT models", "weekly")],
}
FIVE_KEY = {
    "gemini": ("Gemini Models", "five"),
    "argon": ("Gemini Models", "five"),
    "claude": ("Claude and GPT models", "five"),
}
PERCENT_RE = re.compile(r"[0-9]{1,3}%")
SLUG_RE = re.compile(r"[a-z0-9][a-z0-9.-]*")
MODELS_TTL_RE = re.compile(r"[0-9]{1,9}")
MODELS_TTL_DEFAULT = 86400


def model_pool(model: str) -> str:
    if model.startswith("gemini-4-argon-"):
        return "argon"
    if model.startswith("gemini-"):
        return "gemini"
    if model.startswith("claude-") or model.startswith("gpt-oss-"):
        return "claude"
    return "gemini"


def parse_usage(raw: str) -> tuple[str, bool]:
    weekly = None
    five_hour = None
    for line in raw.splitlines():
        line = line.rstrip("\r\n")
        parts = line.split("\t")
        if len(parts) < 3:
            continue
        pool, window, percent = parts[0], parts[1], parts[2]
        if not PERCENT_RE.fullmatch(percent):
            continue
        if pool == "Claude and GPT models":
            value = int(percent[:-1])
            if window.startswith("Weekly") and weekly is None:
                weekly = value
            elif window.startswith("Five Hour") and five_hour is None:
                five_hour = value
    weekly_text = str(weekly) if weekly is not None else "?"
    five_text = str(five_hour) if five_hour is not None else "100"
    display = five_text + "%" if five_hour is not None else "n/a"
    return f"{weekly_text} {five_text} {display}", weekly is not None


def quota_eval(raw: str, pool: str, minimum: int) -> str:
    weekly_needed = REQUIRED_WEEKLY[pool]
    five_key = FIVE_KEY[pool]
    rows: dict[tuple[str, str], tuple[int, str]] = {}
    for line in raw.splitlines():
        parts = line.split("\t")
        if len(parts) < 4 or parts[2][-1:] != "%":
            continue
        percent = parts[2][:-1]
        if not percent.isdigit():
            continue
        if "Weekly" in parts[1]:
            kind = "weekly"
        elif "Five Hour" in parts[1]:
            kind = "five"
        else:
            continue
        rows[(parts[0], kind)] = (int(percent), parts[3])
    present = [key for key in weekly_needed if key in rows]
    missing = len(present) != len(weekly_needed)
    values = [rows[key][0] for key in present]
    weekly_rows = [rows[key][0] for key in present if key[1] == "weekly"]
    weekly: int | str = min(weekly_rows) if weekly_rows else "?"
    five = rows[five_key][0] if five_key in rows else 100
    display = str(five) + "%" if five_key in rows else "n/a"
    if five_key in rows:
        values.append(five)
    resets = [rows[key][1] for key in present if key[1] == "weekly"]
    low = 1 if values and min(values) < 5 else 0
    eligible = 0 if missing else int(all(value >= minimum for value in values))
    return "|".join(
        [
            str(eligible),
            min(resets) if resets else "9999",
            str(five),
            str(weekly),
            str(low),
            display,
        ]
    )


def parse_model_slugs(raw: str) -> list[str]:
    slugs: list[str] = []
    for line in raw.split("\n"):
        if "\t" not in line:
            continue
        slug = line.split("\t", 1)[0]
        if SLUG_RE.fullmatch(slug):
            slugs.append(slug)
    return slugs


def filter_cached_slugs(lines: list[str]) -> list[str]:
    slugs: list[str] = []
    for line in lines:
        if SLUG_RE.fullmatch(line):
            slugs.append(line)
    return slugs


def read_quota_cache(path: str) -> tuple[int, str, bool] | None:
    try:
        with open(path, encoding="utf-8") as handle:
            data: object = json.load(handle)
    except (OSError, ValueError):
        return None
    if not isinstance(data, dict):
        return None
    values = cast("dict[str, Any]", data)
    raw = values.get("raw")
    try:
        when = int(values.get("time") or 0)
    except (TypeError, ValueError):
        when = 0
    return when, raw if isinstance(raw, str) else "", values.get("exhausted") is True


def write_quota_cache(path: str, when: int, raw: str, exhausted: bool) -> None:
    try:
        with open(path, "w", encoding="utf-8") as handle:
            json.dump({"time": when, "raw": raw, "exhausted": exhausted}, handle)
    except OSError:
        pass


def models_ttl(value: str) -> int:
    if MODELS_TTL_RE.fullmatch(value) and int(value) <= 2147483647:
        return int(value)
    return MODELS_TTL_DEFAULT


def read_model_cache(path: str, now: int, ttl: int) -> list[str]:
    try:
        with open(path, encoding="utf-8") as handle:
            text = handle.read()
    except OSError:
        return []
    lines = text.splitlines()
    first = lines[0].strip() if lines else ""
    try:
        stamp = int(first[2:]) if first.startswith("# ") else 0
    except ValueError:
        stamp = 2147483648
    except OSError:
        stamp = 2147483648
    age = max(0, now - stamp)
    if age >= ttl:
        return []
    return filter_cached_slugs(lines[1:] if lines else [])


def write_model_cache(path: str, now: int, slugs: list[str]) -> bool:
    directory = os.path.dirname(path)
    try:
        os.makedirs(directory, exist_ok=True)
    except OSError:
        return False
    temporary = None
    try:
        fd, temporary = tempfile.mkstemp(prefix=os.path.basename(path) + ".", dir=directory)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(f"# {now}\n")
            handle.write("\n".join(slugs) + "\n")
        os.replace(temporary, path)
        temporary = None
        return True
    except OSError:
        return False
    finally:
        if temporary is not None:
            with contextlib.suppress(OSError):
                os.unlink(temporary)
