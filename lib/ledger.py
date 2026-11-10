#!/usr/bin/env python3
"""Append-only usage ledger: one JSON line per worker run.

A launcher calls `python3 lib/ledger.py append <logs_dir> <run_id> "<usage line>" <registry.json>`
right after it publishes the final `usage:` line, so a task's totals are not lost when the next
run overwrites the registry `usage` field. The ledger file is `<logs_dir>/<run_id>.usage.jsonl`
and is opened with the same O_NOFOLLOW append safefile.py uses, so a planted symlink in
build/logs is refused. Every failure is silent: the ledger never changes a launcher's exit.
"""
import datetime
import importlib.util
import json
import os
import re
import stat
import sys

NOFOLLOW = getattr(os, "O_NOFOLLOW", 0)
DIRECTORY = getattr(os, "O_DIRECTORY", 0)
SUFFIX = ".usage.jsonl"

FIELDS = ("launcher", "agent", "model", "provider", "role", "effort", "status", "started", "ended")


def safefile():
    """Load the sibling safefile.py (or the installed copy) for its safe append."""
    here = os.path.dirname(os.path.abspath(__file__))
    candidates = [os.path.join(here, "safefile.py")]
    installed = os.environ.get("AGENT_KIT_LIB")
    if installed:
        candidates.append(os.path.join(installed, "safefile.py"))
    for path in candidates:
        if not os.path.isfile(path):
            continue
        spec = importlib.util.spec_from_file_location("ledger_safefile", path)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module
    return None


def now_text():
    return datetime.datetime.now().astimezone().strftime("%Y-%m-%dT%H:%M:%S%z")


def parse_usage(line):
    """`usage: key=value …` -> numbers dict; `usage: unavailable …` and junk -> None."""
    if not isinstance(line, str):
        return None
    text = line.strip()
    if not text.startswith("usage:"):
        return None
    body = text[len("usage:"):].strip()
    if not body or body.startswith("unavailable"):
        return None
    usage = {}
    for token in body.split():
        if "=" not in token:
            continue
        key, value = token.split("=", 1)
        if not key:
            continue
        value = value[:-1] if value.endswith("%") else value
        if key in ("model", "provider"):
            usage[key] = value
            continue
        try:
            usage[key] = int(value)
        except ValueError:
            try:
                usage[key] = float(value)
            except ValueError:
                usage[key] = value
    return usage or None


def registry_fields(path):
    """The registry record's ledger fields; every missing or non-string field is null."""
    values = dict.fromkeys(FIELDS)
    try:
        with open(path, encoding="utf-8") as handle:
            record = json.load(handle)
    except (OSError, ValueError):
        return values
    if not isinstance(record, dict):
        return values
    for field in FIELDS:
        value = record.get(field)
        if isinstance(value, str):
            values[field] = value
        elif isinstance(value, int) and not isinstance(value, bool):
            values[field] = str(value)
    return values


def record(run_id, usage_line, registry_path):
    entry = {"id": run_id, "time": now_text()}
    entry.update(registry_fields(registry_path))
    entry["usage"] = parse_usage(usage_line)
    return fill(entry)


def fill(entry):
    """Fill model/provider from usage and role from the run ID when registry fields are absent."""
    entry = dict(entry)
    usage = entry.get("usage")
    usage = usage if isinstance(usage, dict) else {}
    for field in ("model", "provider"):
        if not entry.get(field):
            entry[field] = usage.get(field)
    if not entry.get("role") and entry.get("id"):
        run_id = str(entry.get("id") or "")
        suffix = run_id.rsplit("-", 1)[-1] if "-" in run_id else ""
        if re.match(r"^(review|rev)[0-9]*$", suffix):
            entry["role"] = "review"
        elif re.match(r"^qc[0-9]*$", suffix):
            entry["role"] = "qc"
        else:
            entry["role"] = "coding"
    return entry


def write_line(logs_dir, name, text):
    """Append one line through the sibling safefile's O_NOFOLLOW append."""
    module = safefile()
    directory = os.open(logs_dir, os.O_RDONLY | DIRECTORY | NOFOLLOW)
    try:
        if module is not None:
            handle = module.open_file(directory, name, os.O_WRONLY | os.O_CREAT | os.O_APPEND)
        else:
            handle = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_APPEND | NOFOLLOW, 0o600, dir_fd=directory)
            metadata = os.fstat(handle)
            if not stat.S_ISREG(metadata.st_mode) or metadata.st_nlink != 1:
                os.close(handle)
                raise OSError("unsafe ledger file")
        with os.fdopen(handle, "a", encoding="utf-8") as stream:
            stream.write(text)
    finally:
        os.close(directory)


def append(logs_dir, run_id, usage_line, registry_path):
    # safefile.py reports a refusal on stderr; the ledger itself must stay silent.
    saved, null = sys.stderr, None
    try:
        null = open(os.devnull, "w", encoding="utf-8")
        sys.stderr = null
    except OSError:
        pass
    try:
        entry = record(run_id, usage_line, registry_path)
        write_line(logs_dir, run_id + SUFFIX, json.dumps(entry, ensure_ascii=False) + "\n")
    except (Exception, SystemExit):
        pass
    finally:
        sys.stderr = saved
        if null is not None:
            try:
                null.close()
            except OSError:
                pass
    return 0


def main():
    argv = sys.argv[1:]
    if len(argv) != 5 or argv[0] != "append":
        return 0
    return append(argv[1], argv[2], argv[3], argv[4])


if __name__ == "__main__":
    sys.exit(main())
