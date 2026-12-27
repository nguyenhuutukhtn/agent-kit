"""Unit tests for agentkit.shared.paths and its site compatibility."""

from __future__ import annotations

import contextlib
import fnmatch
import importlib
import importlib.util
import io
import os
import re
import subprocess
import sys
import unittest
from functools import cache
from pathlib import Path
from types import SimpleNamespace
from typing import Any, cast
from unittest import mock

from agentkit.shared.paths import covers, overlap

ROOT = Path(__file__).resolve().parents[3]
HAND_PATTERNS = ["lib/**/x.py", "a/*.md", "pkg/a*b.py", "docs/**", "/root.txt", "foo", "build/*"]
HAND_PATHS = [
    "root.txt",
    "lib/a.py",
    "lib/sub/a.py",
    "docs/x.md",
    "docs/tasks/a.md",
    "docs/reports/sub/x.md",
    "test/a.sh",
    "test/sub/a.sh",
    "test/fixtures/a/b.txt",
    "a/min.js",
    "x/y.lock",
    "x/__snapshots__/a.txt",
    "foo",
    "a/foo/b",
    "!foo",
    "a/x/c/d",
    "a/x/y/c",
    "build",
    "build/a",
    "build/a/b",
    "lib/a.py/extra",
    ".gitignore",
    "README.md",
    "src/app.ts",
    "src/sub/app.ts",
]


def old_owns_covers_path(owns: list[str], path: str) -> bool:
    """Frozen reference copy of the pre-shared brief_lint.owns_covers_path matcher."""
    parts = path.split("/")
    for entry in owns:
        pattern = entry.strip("/").split("/")
        if not entry.strip("/"):
            return True
        if len(pattern) <= len(parts) and all(fnmatch.fnmatchcase(p, q) for p, q in zip(parts, pattern, strict=False)):
            return True
    return False


def old_quality_excluded(path: str, patterns: list[str]) -> bool:
    """Frozen reference copy of the pre-shared quality.excluded matcher."""
    for pattern in patterns:
        if not pattern:
            continue
        pat = pattern[3:] if pattern.startswith("**/") else pattern
        if (
            fnmatch.fnmatchcase(path, pattern)
            or fnmatch.fnmatchcase(path, pat)
            or fnmatch.fnmatchcase(os.path.basename(path), pattern)
            or fnmatch.fnmatchcase(os.path.basename(path), pat)
        ):
            return True
    return False


def old_tree_owned(owns: list[str], path: str) -> bool:
    """Frozen reference copy of the pre-shared chain-tree owned matcher."""
    return any(not own or path == own or path.startswith(own + "/") for own in owns)


def old_check_match(path: str, patterns: list[str]) -> bool:
    """Frozen reference copy of the pre-shared task-check fnmatch matcher."""
    return any(fnmatch.fnmatchcase(path, pattern) for pattern in patterns)


def _old_glob_items(segment: str) -> list[str]:
    items: list[str] = []
    i = 0
    while i < len(segment):
        ch = segment[i]
        if ch == "[":
            end = segment.find("]", i + 2)
            if end != -1:
                items.append(segment[i : end + 1])
                i = end + 1
                continue
        items.append(ch)
        i += 1
    return items


def _old_glob_items_meet(x: str, y: str) -> bool:
    if x == "?" or y == "?":
        return True
    if x.startswith("[") and len(x) > 1:
        return fnmatch.fnmatchcase(y, x) if not y.startswith("[") else True
    if y.startswith("[") and len(y) > 1:
        return fnmatch.fnmatchcase(x, y)
    return x == y


def _old_glob_segments_intersect(a: str, b: str) -> bool:
    left, right = _old_glob_items(a), _old_glob_items(b)

    @cache
    def meet(i: int, j: int) -> bool:
        if i == len(left) and j == len(right):
            return True
        if i < len(left) and left[i] == "*" and (meet(i + 1, j) or (j < len(right) and meet(i, j + 1))):
            return True
        if j < len(right) and right[j] == "*" and (meet(i, j + 1) or (i < len(left) and meet(i + 1, j))):
            return True
        if i == len(left) or j == len(right) or left[i] == "*" or right[j] == "*":
            return False
        return _old_glob_items_meet(left[i], right[j]) and meet(i + 1, j + 1)

    return meet(0, 0)


def old_owns_overlap(a: str, b: str) -> bool:
    """Frozen reference copy of the pre-shared owns_glob.owns_overlap matcher."""
    left, right = a.strip("/").split("/"), b.strip("/").split("/")
    if not a.strip("/") or not b.strip("/"):
        return True
    for x, y in zip(left, right, strict=False):
        if x == "**" or y == "**":
            return True
        if not _old_glob_segments_intersect(x, y):
            return False
    return True


def _git(args: list[str]) -> str:
    proc = subprocess.run(["git", "-C", str(ROOT), *args], capture_output=True, text=True, check=False)
    return proc.stdout if proc.returncode == 0 else ""


def _git_files() -> list[str]:
    return [path for path in _git(["ls-files"]).splitlines() if path]


def _suite_patterns() -> list[str]:
    patterns: list[str] = []
    for line in (ROOT / "test" / "suite-map.txt").read_text(encoding="utf-8").splitlines():
        fields = line.split("#", 1)[0].split()
        if len(fields) >= 2:
            patterns.append(fields[0])
    return patterns


def _owns_patterns() -> list[str]:
    text = _git(["log", "--all", "--format=", "-p", "-U0", "--", "docs/tasks/*.md"])
    found: set[str] = set()
    for raw in text.splitlines():
        if "Owns:" not in raw or raw.startswith(("+++", "---")):
            continue
        line = raw[1:] if raw[:1] in "+- " else raw
        match = re.search(r"Owns:\s*(.*?)(?:\s+·\s+|$)", line)
        if not match:
            continue
        for span in re.findall(r"`([^`]+)`", match.group(1)):
            for token in span.split(","):
                token = token.strip()
                if token and not any(ch in token for ch in " \t"):
                    found.add(token)
    return sorted(found)


def _quality_defaults() -> list[str]:
    """Return the shipped quality.exclude_paths default from lib/config.py."""
    spec = importlib.util.spec_from_file_location("_config_for_paths_test", ROOT / "lib" / "config.py")
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return list(module.DEFAULTS["quality.exclude_paths"])


def _corpus_paths() -> list[str]:
    return sorted(set(_git_files()) | set(HAND_PATHS))


def _old_mapped_suites(path: str, lines: list[str]) -> list[str]:
    suites: list[str] = []
    explicit = not any(c in path for c in "*?[") and "." in path.rsplit("/", 1)[-1]
    self_suite = re.fullmatch(r"test/([\w.-]+)\.sh", path) if explicit else None
    for line in lines:
        fields = line.split("#", 1)[0].split()
        if len(fields) < 2:
            continue
        if explicit:
            if not fnmatch.fnmatchcase(path, fields[0]):
                continue
        elif not old_owns_overlap(path, fields[0]):
            continue
        for suite in fields[1:]:
            if suite == "@self" and self_suite:
                suite = self_suite.group(1)
            if (
                suite not in ("all", "none", "@self", "all-selftest")
                and suite not in suites
                and (ROOT / "test" / (suite + ".sh")).is_file()
            ):
                suites.append(suite)
        if explicit:
            break
    return suites


class PathsTest(unittest.TestCase):
    """Compatibility and semantics tests for agentkit.shared.paths."""

    def test_covers_gitignore_semantics(self):
        """Verify gitignore-style covers semantics and legacy fnmatch mode."""
        self.assertTrue(covers(["lib"], "lib/a/b.py"))
        self.assertTrue(covers(["/lib"], "lib/a.py"))
        self.assertFalse(covers(["/lib"], "x/lib/a.py"))
        self.assertTrue(covers(["lib/*.py"], "lib/a.py"))
        self.assertFalse(covers(["lib/*.py"], "lib/sub/a.py"))
        self.assertTrue(covers(["docs/*.md"], "docs/a.md"))
        self.assertFalse(covers(["docs/*.md"], "docs/sub/a.md"))
        self.assertTrue(covers(["lib/**"], "lib/a/b.py"))
        self.assertTrue(covers(["**/x.py"], "a/b/x.py"))
        self.assertTrue(covers(["lib/**/x.py"], "lib/a/b/x.py"))
        self.assertTrue(covers(["**/x.py"], "x.py"))
        self.assertTrue(covers(["*.lock"], "a/b.lock"))
        self.assertTrue(covers([""], "any/path"))
        self.assertTrue(covers(["/"], "any/path"))
        self.assertTrue(covers(["docs/*", "lib/*.py"], "lib/a.py"))
        self.assertFalse(covers([], "lib/a.py"))
        self.assertTrue(covers(["lib/*.py"], "lib/sub/a.py", legacy=True))
        self.assertTrue(covers(["docs/*.md"], "docs/sub/a.md", legacy=True))

    def test_overlap_accepts_strings_and_lists(self):
        """Verify overlap handles single patterns and pattern lists."""
        self.assertTrue(overlap("lib/*.py", "lib/chain_*.py"))
        self.assertTrue(overlap("test/**", "test/pipeline-*.sh"))
        self.assertTrue(overlap("lib/a*.py", "lib/*b.py"))
        self.assertFalse(overlap("lib/*.py", "docs/*.md"))
        self.assertFalse(overlap("lib/*.py", "lib/*.sh"))
        self.assertTrue(overlap(["lib/a.py"], ["docs/x.md", "lib/a.py"]))
        self.assertFalse(overlap([], ["lib/a.py"]))
        self.assertTrue(overlap([""], ["docs/x.md"]))

    def test_old_owns_matches_preserved(self):
        """Verify every pre-shared Owns match still matches under covers."""
        patterns = sorted(
            set(_suite_patterns()) | set(_owns_patterns()) | set(_quality_defaults()) | set(HAND_PATTERNS)
        )
        paths = _corpus_paths()
        for pattern in patterns:
            for path in paths:
                if old_owns_covers_path([pattern], path):
                    self.assertTrue(covers([pattern], path), (pattern, path))

    def test_old_tree_matches_preserved(self):
        """Verify every pre-shared tree-guard match still matches under covers."""
        patterns = sorted(
            set(_suite_patterns()) | set(_owns_patterns()) | set(_quality_defaults()) | set(HAND_PATTERNS)
        )
        paths = _corpus_paths()
        for pattern in patterns:
            for path in paths:
                if old_tree_owned([pattern], path):
                    self.assertTrue(covers([pattern], path), (pattern, path))

    def test_old_quality_matches_preserved(self):
        """Verify every pre-shared quality exclude match still matches in legacy mode."""
        patterns = sorted(
            set(_suite_patterns()) | set(_owns_patterns()) | set(_quality_defaults()) | set(HAND_PATTERNS)
        )
        paths = _corpus_paths()
        for pattern in patterns:
            for path in paths:
                if old_quality_excluded(path, [pattern]):
                    self.assertTrue(covers([pattern], path, legacy=True), (pattern, path))

    def test_old_check_matches_preserved(self):
        """Verify every pre-shared task-check ignore match still matches in legacy mode."""
        patterns = sorted(
            set(_suite_patterns()) | set(_owns_patterns()) | set(_quality_defaults()) | set(HAND_PATTERNS)
        )
        paths = _corpus_paths()
        for pattern in patterns:
            for path in paths:
                if old_check_match(path, [pattern]):
                    self.assertTrue(covers([pattern], path, legacy=True), (pattern, path))

    def test_overlap_matches_old_implementation(self):
        """Verify overlap preserves every match from the reference implementation."""
        patterns = sorted(set(_suite_patterns()) | set(_owns_patterns()[:60]))
        for left in patterns:
            for right in patterns:
                if old_owns_overlap(left, right):
                    self.assertTrue(overlap(left, right), (left, right))

    def test_mapped_suites_identical_for_git_files(self):
        """Verify mapped_suites matches the reference implementation for every tracked file."""
        lib = str(ROOT / "lib")
        if lib not in sys.path:
            sys.path.insert(0, lib)
        module = cast(Any, importlib.import_module("brief_lint"))
        args = SimpleNamespace(root=str(ROOT), mode="repo", repo=[], brief="", id="", worktree="")
        linter = module.Linter(args)
        lines = (ROOT / "test" / "suite-map.txt").read_text(encoding="utf-8").splitlines()
        for path in _git_files():
            self.assertEqual(linter.mapped_suites(path), _old_mapped_suites(path, lines), path)

    def test_path_covers_cli(self):
        """Verify the pipeline path-covers CLI subcommand flags and exit codes."""
        pipeline = cast(Any, importlib.import_module("agentkit.cli.pipeline"))
        out = io.StringIO()
        with mock.patch.object(sys, "stdin", io.StringIO("lib/**\n")), contextlib.redirect_stdout(out):
            code = pipeline.main(["path-covers", "--uncovered", "--", "lib/a.py", "docs/x.md"])
        self.assertEqual((code, out.getvalue()), (0, "docs/x.md\n"))
        with mock.patch.object(sys, "stdin", io.StringIO("lib/**\n")):
            self.assertEqual(pipeline.main(["path-covers", "--all", "--", "lib/a.py"]), 0)
            self.assertEqual(pipeline.main(["path-covers", "--all", "--", "lib/a.py", "docs/x.md"]), 1)
        with mock.patch.object(sys, "stdin", io.StringIO("lib/*.py\n")):
            self.assertEqual(pipeline.main(["path-covers", "--all", "--legacy", "--", "lib/sub/a.py"]), 0)


if __name__ == "__main__":
    unittest.main()
