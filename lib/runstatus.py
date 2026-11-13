#!/usr/bin/env python3
"""Derive a run's display status without changing the registry."""
import json
import os
import re
import stat
import subprocess
import sys

ID_RE = re.compile(r"^[A-Za-z0-9._-]+$")


def derive(record):
    status = record.get("status")
    runner = record.get("runner")
    # Same coercion as extension/runstate.js (`Number(run.runner) > 0`): a numeric string counts.
    try:
        runner = int(float(runner)) if not isinstance(runner, bool) and runner is not None else 0
    except (TypeError, ValueError, OverflowError):
        runner = 0
    if status == "running" and runner > 0:
        try:
            os.kill(runner, 0)
        except ProcessLookupError:
            return "stale"
        except PermissionError:
            pass
        except OSError:
            pass
    return status


def _mtime(root, name):
    helper = os.path.join(os.path.dirname(os.path.abspath(__file__)), "safefile.py")
    try:
        value = subprocess.check_output(
            [sys.executable, helper, "--root", root, "mtime", name],
            stderr=subprocess.DEVNULL, text=True,
        ).strip()
        return int(value)
    except (OSError, ValueError, subprocess.CalledProcessError):
        return None


def line(record):
    result = "%s %s" % (record["id"], derive(record))
    root = record.get("cwd")
    if isinstance(root, str) and root:
        ask_name = record["id"] + ".ask"
        ask_path = os.path.join(root, "build", "logs", ask_name)
        try:
            ask_stat = os.lstat(ask_path)
            ask_mode = ask_stat.st_mode
        except OSError:
            ask_mode = None
        ask = _mtime(root, ask_name)
        answer = _mtime(root, record["id"] + ".answer")
        if ask is None and ask_mode is not None and not stat.S_ISREG(ask_mode):
            ask = 0  # Unsafe entries remain visible as pending; the waiter refuses their contents.
        if (ask is not None and not (ask_mode is not None and stat.S_ISREG(ask_mode) and ask_stat.st_size == 0)
                and (answer is None or ask > answer)):
            result += " asking"
    return result


def read_record(run_id):
    if not ID_RE.match(run_id):
        return None
    directory = os.environ.get("AGENT_RUNS_DIR") or os.path.expanduser("~/.agent-runs")
    try:
        with open(os.path.join(directory, run_id + ".run.json"), encoding="utf-8") as handle:
            record = json.load(handle)
    except (OSError, ValueError, TypeError):
        return None
    return record if isinstance(record, dict) and record.get("id") == run_id else None


def main(argv):
    if len(argv) != 2:
        return 2
    record = read_record(argv[1])
    if record is None:
        return 2
    print(line(record))
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
