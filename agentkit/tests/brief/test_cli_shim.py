"""Unit tests for ``agentkit.brief.cli`` and ``lib/brief_lint.py`` shim exports."""

from __future__ import annotations

import importlib
import os
import sys
import unittest
from typing import Any, cast

from agentkit.brief.cli import BriefArgs, lint, parse

_REPO_ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))


class TestBriefCliAndShim(unittest.TestCase):
    """Tests for brief CLI parsing and lib/brief_lint.py shim exports."""

    def test_parse_accepts_lint_and_verify_arguments(self) -> None:
        parsed = parse(["lint", "--root", "/repo", "--brief", "docs/tasks/T.md", "--repo", "app/a", "--tool", "codex"])
        self.assertEqual(parsed.action, "lint")
        self.assertEqual(parsed.root, "/repo")
        self.assertEqual(parsed.repo, ["app/a"])
        self.assertEqual(parsed.tool, "codex")

        verify_args = parse(["verify", "--root", "/repo", "--id", "T1", "--brief", "b.md", "--index", "2"])
        self.assertEqual(verify_args.index, 2)

    def test_parse_rejects_invalid_tool_and_missing_root(self) -> None:
        with self.assertRaises(SystemExit) as bad_tool:
            parse(["lint", "--root", "/repo", "--brief", "b.md", "--tool", "unknown"])
        self.assertEqual(bad_tool.exception.code, 2)
        with self.assertRaises(SystemExit) as missing_root:
            parse(["lint", "--brief", "b.md"])
        self.assertEqual(missing_root.exception.code, 2)

    def test_lint_returns_2_for_missing_brief_file(self) -> None:
        code = lint(BriefArgs(action="lint", root=_REPO_ROOT, brief="/nonexistent/brief.md"))
        self.assertEqual(code, 2)

    def test_shim_exports_required_consumer_names(self) -> None:
        lib_dir = os.path.join(_REPO_ROOT, "lib")
        if lib_dir not in sys.path:
            sys.path.insert(0, lib_dir)
        shim = cast(Any, importlib.import_module("brief_lint"))
        required = (
            "ALLOWED_STAGES",
            "Linter",
            "Ref",
            "header_segment",
            "header_text",
            "owns_covers_path",
            "owns_overlap",
            "owns_paths",
            "parse_stages",
            "section_text",
            "unfenced",
            "unwrap_backticks",
            "main",
            "lint",
            "verify",
        )
        for name in required:
            self.assertTrue(hasattr(shim, name), f"missing shim export {name}")


if __name__ == "__main__":
    unittest.main()
