"""Unit tests for ``agentkit.brief.owns``."""

from __future__ import annotations

import unittest

import agentkit.brief.owns as owns


class TestOwnsParsing(unittest.TestCase):
    """Tests for Owns header token parsing, expansion and matching."""

    def test_brace_expand_handles_valid_and_invalid_groups(self) -> None:
        self.assertEqual(owns.brace_expand("lib/{a,b}.py"), ["lib/a.py", "lib/b.py"])
        self.assertEqual(owns.brace_expand("lib/{only}.py"), ["lib/{only}.py"])
        self.assertEqual(owns.brace_expand("lib/{a,}.py"), ["lib/{a,}.py"])

    def test_owns_tokens_ignores_parenthetical_annotations(self) -> None:
        value = "`lib/a.py` (uses `ignored.py`), `agentkit/brief/` (new module)"
        self.assertEqual(owns.owns_tokens(value), ["lib/a.py", "agentkit/brief/"])

    def test_owns_paths_and_new_markers(self) -> None:
        value = "`lib/{a,b}.py` (new files), `agentkit/brief/**`, `lib/a.py`"
        self.assertEqual(owns.owns_paths(value), ["lib/a.py", "lib/b.py", "agentkit/brief"])
        self.assertEqual(
            owns.owns_paths_with_new(value),
            [("lib/a.py", True), ("lib/b.py", True), ("agentkit/brief", False)],
        )

    def test_owns_covers_and_overlap(self) -> None:
        self.assertTrue(owns.owns_covers_path(["agentkit/brief"], "agentkit/brief/cli.py"))
        self.assertFalse(owns.owns_covers_path(["agentkit/brief"], "agentkit/snapshot/cli.py"))
        self.assertTrue(owns.owns_overlap("agentkit/brief/*", "agentkit/brief/cli.py"))
        self.assertFalse(owns.owns_overlap("agentkit/brief/*", "agentkit/snapshot/*"))

    def test_counted_owns_excludes_docs_tests_and_locale(self) -> None:
        counted, excluded = owns.counted_owns(
            "`agentkit/brief/cli.py`, `docs/ARCHITECTURE.md`, `agentkit/tests/brief/test_cli.py`, `locales/en.json`"
        )
        self.assertEqual(counted, ["agentkit/brief/cli.py"])
        self.assertEqual(
            excluded,
            ["docs/ARCHITECTURE.md", "agentkit/tests/brief/test_cli.py", "locales/en.json"],
        )


if __name__ == "__main__":
    unittest.main()
