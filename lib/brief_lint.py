#!/usr/bin/env python3
"""Compatibility shim for ``agentkit.brief`` (brief lint and Verify runner)."""

from __future__ import annotations

import importlib
import os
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
_pkg: Any = importlib.import_module("agentkit.brief")

ALLOWED_STAGES = _pkg.ALLOWED_STAGES
BASE_RE = _pkg.BASE_RE
BASH_KEYWORDS = _pkg.BASH_KEYWORDS
BUG_REQUIRED_SECTIONS = _pkg.BUG_REQUIRED_SECTIONS
FILE_SUFFIXES = _pkg.FILE_SUFFIXES
FULL_CHECK = _pkg.FULL_CHECK
META_CHARS = _pkg.META_CHARS
PACKAGE_SKIP = _pkg.PACKAGE_SKIP
PACKAGE_VALUE_FLAGS = _pkg.PACKAGE_VALUE_FLAGS
SELF_REFERENCE = _pkg.SELF_REFERENCE
SUITE_FILE = _pkg.SUITE_FILE
SUITE_GLOB = _pkg.SUITE_GLOB
TESTER_DIRS = _pkg.TESTER_DIRS
TESTER_DISALLOWED = _pkg.TESTER_DISALLOWED
TESTER_EXTS = _pkg.TESTER_EXTS
TESTER_ID_RE = _pkg.TESTER_ID_RE
TODO_RE = _pkg.TODO_RE
TOOL_NAMES = _pkg.TOOL_NAMES
USAGE = _pkg.USAGE
VERIFY_DEPTH_ENV = _pkg.VERIFY_DEPTH_ENV
VERIFY_MAX_DEPTH = _pkg.VERIFY_MAX_DEPTH

BriefArgs = _pkg.BriefArgs
LintError = _pkg.LintError
Linter = _pkg.Linter
Ref = _pkg.Ref

brace_expand = _pkg.brace_expand
clean_segment = _pkg.clean_segment
code_spans = _pkg.code_spans
counted_owns = _pkg.counted_owns
git = _pkg.git
header_segment = _pkg.header_segment
header_segment_with_line = _pkg.header_segment_with_line
header_text = _pkg.header_text
inline_tokens = _pkg.inline_tokens
legacy_tooling_warnings = _pkg.legacy_tooling_warnings
lint = _pkg.lint
load_state = _pkg.load_state
main = _pkg.main
normalise_path = _pkg.normalise_path
owns_covers_path = _pkg.owns_covers_path
owns_overlap = _pkg.owns_overlap
owns_paths = _pkg.owns_paths
owns_paths_with_new = _pkg.owns_paths_with_new
owns_tokens = _pkg.owns_tokens
owns_tokens_with_new = _pkg.owns_tokens_with_new
parse = _pkg.parse
parse_stages = _pkg.parse_stages
section_text = _pkg.section_text
split_segments = _pkg.split_segments
unfenced = _pkg.unfenced
unwrap_backticks = _pkg.unwrap_backticks
verify = _pkg.verify

if __name__ == "__main__":
    raise SystemExit(main())
