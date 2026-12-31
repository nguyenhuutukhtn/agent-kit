"""Unit tests for ``agentkit.brief.shell``."""

from __future__ import annotations

import unittest

from agentkit.brief.shell import (
    clean_segment,
    normalise_path,
    parse_read_only_token,
    runs_check,
    skip_package_flags,
    split_segments,
    tokenize_segment,
)


class TestShellHelpers(unittest.TestCase):
    """Tests for shell segment splitting and Read-only token parsing."""

    def test_clean_segment_strips_nested_grouping(self) -> None:
        self.assertEqual(clean_segment(" ( { bash test/unit.sh } ) "), "bash test/unit.sh")

    def test_normalise_path_joins_cwd(self) -> None:
        self.assertEqual(normalise_path(".", "a/../b/c.py"), "b/c.py")
        self.assertEqual(normalise_path("sub", "./file.sh"), "sub/file.sh")

    def test_split_segments_respects_quotes_and_escapes(self) -> None:
        command = "echo \"a && b\" && bash test/a.sh | grep ok; echo 'x;y'"
        self.assertEqual(split_segments(command), ['echo "a && b"', "bash test/a.sh", "grep ok", "echo 'x;y'"])

    def test_split_segments_unwraps_pipefail_subshell(self) -> None:
        command = "(set -o pipefail; bash test/a.sh | grep ok | tail -n 5)"
        self.assertEqual(split_segments(command), ["bash test/a.sh", "grep ok", "tail -n 5"])
        compound = "cd sub && (set -o pipefail; pnpm test | tail -n 40)"
        self.assertEqual(split_segments(compound), ["cd sub", "pnpm test", "tail -n 40"])

    def test_tokenize_segment_returns_empty_on_unclosed_quote(self) -> None:
        self.assertEqual(tokenize_segment("bash 'unterminated"), [])
        self.assertEqual(tokenize_segment("bash test/unit.sh"), ["bash", "test/unit.sh"])

    def test_skip_package_flags_skips_value_flags(self) -> None:
        words = ["-C", "packages/app", "--silent", "test"]
        self.assertEqual(skip_package_flags(words, 0), 3)

    def test_runs_check_matches_whole_command_or_segment(self) -> None:
        self.assertTrue(runs_check("bash  test/all.sh", "bash test/all.sh"))
        self.assertTrue(runs_check("echo hi && bash test/all.sh", "bash test/all.sh"))
        self.assertFalse(runs_check("bash test/unit.sh", "bash test/all.sh"))

    def test_parse_read_only_token_extracts_path_and_line_ranges(self) -> None:
        self.assertEqual(parse_read_only_token("lib/a.py:10-20", ""), ("lib/a.py", 10, 20))
        self.assertEqual(parse_read_only_token("lib/a.py", " lines 5-9"), ("lib/a.py", 5, 9))
        self.assertEqual(parse_read_only_token("repo.check", ""), (None, None, None))
        self.assertEqual(parse_read_only_token("README.md", ""), ("README.md", None, None))
        self.assertEqual(parse_read_only_token("--flag", ""), (None, None, None))


if __name__ == "__main__":
    unittest.main()
