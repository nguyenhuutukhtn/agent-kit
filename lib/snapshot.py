#!/usr/bin/env python3
"""Compatibility shim for ``agentkit.snapshot`` (read-only state snapshots)."""

from __future__ import annotations

import importlib
import os
import subprocess as subprocess
import sys
from typing import Any


def _bootstrap_paths() -> None:
    lib_dir = os.path.dirname(os.path.abspath(__file__))
    repo_root = os.path.dirname(lib_dir)
    # Put this tree first even when it is already on sys.path: a caller's cwd ('' from `python -`) can hold another
    # agent-kit checkout's `agentkit/` (an older task worktree), and importing that one mixes trees.
    for position, directory in enumerate((lib_dir, repo_root)):
        while directory in sys.path:
            sys.path.remove(directory)
        sys.path.insert(position, directory)


_bootstrap_paths()
_pkg: Any = importlib.import_module("agentkit.snapshot")

FINDING = _pkg.FINDING
ID = _pkg.ID
IMAGE_EXT = _pkg.IMAGE_EXT
NOW = _pkg.NOW
PHASES = _pkg.PHASES
PM_DETAIL = _pkg.PM_DETAIL
RUNS = _pkg.RUNS
STEPS = _pkg.STEPS
TITLES = _pkg.TITLES
VENDOR = _pkg.VENDOR

activity = _pkg.activity
brief_file = _pkg.brief_file
chain_bug = _pkg.chain_bug
chain_cost = _pkg.chain_cost
chain_end = _pkg.chain_end
chain_route = _pkg.chain_route
chain_row = _pkg.chain_row
chain_timing = _pkg.chain_timing
chain_title = _pkg.chain_title
classify = _pkg.classify
feed = _pkg.feed
find_links = _pkg.find_links
git_title = _pkg.git_title
inside = _pkg.inside
is_subagent = _pkg.is_subagent
list_shots = _pkg.list_shots
logs_fd = _pkg.logs_fd
main = _pkg.main
minutes = _pkg.minutes
mtime = _pkg.mtime
parse_summary = _pkg.parse_summary
read_shot = _pkg.read_shot
recent = _pkg.recent
records = _pkg.records
repo_dirs = _pkg.repo_dirs
repo_name = _pkg.repo_name
report_file = _pkg.report_file
review_text = _pkg.review_text
run_agent = _pkg.run_agent
run_record = _pkg.run_record
run_row = _pkg.run_row
safe_file = _pkg.safe_file
safe_read = _pkg.safe_read
shots_dir = _pkg.shots_dir
state_step = _pkg.state_step
timestamp = _pkg.timestamp
token_snapshot = _pkg.token_snapshot
vendor = _pkg.vendor
waiting = _pkg.waiting
week_stats = _pkg.week_stats

if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except (OSError, ValueError, TypeError, RecursionError) as exc:
        print(" ".join(str(exc).splitlines()), file=sys.stderr)
        sys.exit(2)
