"""Latest review activity age for a chain record."""

from __future__ import annotations

import datetime
import glob
import hashlib
import json
import os
import stat
import time
from typing import Any, cast


def _best_session(project: str, names: list[str], threshold: float) -> str | None:
    """Return the newest matching Deepcode session path, or None.

    Args:
        project: Deepcode projects directory.
        names: Candidate project directory names.
        threshold: Minimum session epoch time to prefer over file mtime.
    """
    best = None
    for name in names:
        for path in glob.glob(os.path.join(project, name, "*.jsonl")):
            try:
                fd = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0))
                with os.fdopen(fd, "rb") as handle:
                    metadata = os.fstat(handle.fileno())
                    if not stat.S_ISREG(metadata.st_mode):
                        continue
                    first = handle.readline(65536)
                try:
                    row = cast(dict[str, Any], json.loads(first))
                    stamp = str(row.get("createTime") or row.get("updateTime") or "").replace("Z", "+00:00")
                    first_time = datetime.datetime.fromisoformat(stamp).timestamp()
                except (ValueError, TypeError, AttributeError, UnicodeError, OverflowError):
                    first_time = 0
                score = 2 if first_time >= threshold else 1 if metadata.st_mtime >= threshold else 0
                if score and (best is None or (score, metadata.st_mtime) > best[:2]):
                    best = (score, metadata.st_mtime, path)
            except OSError:
                pass
    return best[2] if best else None


def _activity_stamps(paths: list[str]) -> list[float]:
    """Return modification timestamps for existing regular files in paths.

    Args:
        paths: Candidate log and session file paths.
    """
    stamps: list[float] = []
    for path in paths:
        try:
            fd = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0))
            try:
                metadata = os.fstat(fd)
                if stat.S_ISREG(metadata.st_mode):
                    stamps.append(metadata.st_mtime)
            finally:
                os.close(fd)
        except OSError:
            pass
    return stamps


def chain_activity(record: dict[str, Any], runstatus: Any) -> str:
    """Return the age text since the review run last wrote activity.

    Args:
        record: Chain registry record with root, logs_root and review metadata.
        runstatus: Legacy runstatus module used to read the review run record.

    Returns:
        Activity age text such as ``5s ago`` or ``unknown`` when no file exists.
    """
    root = record.get("logs_root", record["root"])
    ident = str(record["id"]) + "-review"
    paths = [os.path.join(root, "build", "logs", ident + suffix) for suffix in (".log", ".out")]
    # Match the Monitor's choice of a Deepcode session for this run.
    run = cast(dict[str, Any], runstatus.read_record(ident) or {})
    current_directory = str(run.get("cwd") or root)
    project = os.path.join(os.path.expanduser(chr(126)), ".deepcode", "projects")
    names = [
        current_directory.replace("/", "-"),
        os.path.basename(current_directory) + "-" + hashlib.sha256(current_directory.encode()).hexdigest()[:16],
    ]
    try:
        threshold = datetime.datetime.fromisoformat(str(run.get("started") or record.get("review_started"))).timestamp()
    except (ValueError, TypeError):
        threshold = time.time()
    if run.get("agent") in ("deepcode", "glm"):
        session = _best_session(project, names, threshold)
        if session:
            paths.append(session)
    stamps = _activity_stamps(paths)
    if not stamps:
        return "unknown"
    seconds = max(0, int(time.time() - max(stamps)))
    return f"{seconds}s ago" if seconds < 60 else f"{seconds // 60}m ago"
