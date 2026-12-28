"""Unit tests for ``agentkit.brief.markdown``."""

from __future__ import annotations

import unittest

import agentkit.brief.markdown as markdown


class TestMarkdownParsing(unittest.TestCase):
    """Tests for markdown code-span, header and section parsing."""

    def test_code_spans_distinguishes_single_and_double_backticks(self) -> None:
        text = "use `alpha` and ``beta `gamma` `` and ```fence```"
        self.assertEqual(
            markdown.code_spans(text),
            [("alpha", True), ("beta `gamma` ", False), ("fence", False)],
        )
        self.assertEqual(markdown.inline_tokens(text), ["alpha"])

    def test_unfenced_drops_backtick_and_tilde_blocks(self) -> None:
        text = "keep\n```sh\nignored\n```\nmiddle\n~~~\nalso ignored\n~~~\nend"
        self.assertEqual(markdown.unfenced(text), "keep\nmiddle\nend")

    def test_header_and_section_extraction(self) -> None:
        doc = "# T\n<!-- comment -->\nSize: M · Lane: quick · Empty:\n\n## Input\nhello\n## Output\nworld\n"
        self.assertEqual(markdown.header_text(doc), "# T\n<!-- comment -->\nSize: M · Lane: quick · Empty:\n")
        self.assertEqual(markdown.header_segment_with_line(doc, "Lane"), ("quick", 3))
        self.assertEqual(markdown.header_segment(doc, "Empty"), "")
        self.assertIsNone(markdown.header_segment(doc, "Missing"))
        self.assertEqual(markdown.section_text(doc, "Input"), "\nhello\n")
        self.assertIsNone(markdown.section_text(doc, "Verify"))

    def test_unwrap_backticks_preserves_multi_span_lists(self) -> None:
        self.assertEqual(markdown.unwrap_backticks("`main`"), "main")
        self.assertEqual(markdown.unwrap_backticks("`a`, `b`"), "`a`, `b`")

    def test_parse_stages_validates_and_deduplicates(self) -> None:
        self.assertEqual(markdown.parse_stages("# T\nSize: S\n"), (None, []))
        self.assertEqual(markdown.parse_stages("# T\nStages:\n"), ([], [(2, "must list at least one stage")]))
        stages, errors = markdown.parse_stages("# T\nStages: `code`, verify, code, bogus, \n")
        self.assertEqual(stages, ["code", "verify"])
        self.assertEqual(errors, [(2, "unknown stage bogus"), (2, "empty stage name")])

    def test_legacy_tooling_warnings(self) -> None:
        self.assertEqual(
            markdown.legacy_tooling_warnings("run ruff --fix on legacy files"),
            markdown.legacy_tooling_warnings("ruff --fix"),
        )
        self.assertTrue(markdown.legacy_tooling_warnings("run ruff --fix on legacy files"))
        self.assertEqual(
            markdown.legacy_tooling_warnings(
                "record ruff per-file-ignores and basedpyright-baseline.json instead of --fix"
            ),
            [],
        )


if __name__ == "__main__":
    unittest.main()
