"""Unit tests for the shared verdict parser and the review-level parsers in lib/."""

from __future__ import annotations

import importlib
import subprocess
import sys
import unittest
from pathlib import Path

from agentkit.shared import verdict

LIB = Path(__file__).resolve().parents[2] / "lib"
if str(LIB) not in sys.path:
    sys.path.insert(0, str(LIB))
quality = importlib.import_module("quality")
review_levels = importlib.import_module("review_levels")


class VerdictParseTest(unittest.TestCase):
    def test_plain_bold_and_backticked_verdicts(self):
        for line in ("VERDICT: PASS", "**VERDICT: PASS**", "`VERDICT: PASS`", "  VERDICT: PASS  ", "VERDICT: **PASS**"):
            self.assertEqual(quality.extract_verdict(line, ("PASS", "FAIL")), "PASS", line)
        for line in ("VERDICT: FIX", "**VERDICT: FIX**", "`VERDICT: FIX`"):
            self.assertEqual(quality.extract_verdict(line, ("PASS", "FIX")), "FIX", line)
        for line in ("VERDICT: FAIL", "**VERDICT: FAIL**", "`VERDICT: FAIL`"):
            self.assertEqual(quality.extract_verdict(line, ("PASS", "FAIL")), "FAIL", line)

    def test_last_verdict_wins_and_usage_ignored(self):
        text = "VERDICT: FAIL\n**VERDICT: PASS**\nusage: model=x requests=1\n\n"
        self.assertEqual(quality.extract_verdict(text, ("PASS", "FAIL")), "PASS")
        self.assertEqual(quality.extract_verdict("nothing", ("PASS", "FAIL")), None)

    def test_quality_requires_verdict_as_last_non_usage_line(self):
        self.assertEqual(quality.parse_quality_output("Impact: none\n**VERDICT: PASS**\n")["verdict"], "PASS")
        self.assertEqual(quality.parse_quality_output("Impact: none\n`VERDICT: FIX`\n")["verdict"], "FIX")
        self.assertEqual(
            quality.parse_quality_output("Impact: none\nVERDICT: PASS\nusage: model=x\n")["verdict"], "PASS"
        )
        self.assertEqual(
            quality.parse_quality_output("Impact: none\nVERDICT: PASS\ntrailing words\n")["verdict"], "MISSING"
        )
        self.assertEqual(
            quality.parse_quality_output("Impact: none\nVERDICT: PASS\n" + "usage: model=x\nprose\n")["verdict"],
            "MISSING",
        )

    def test_quality_impact_section_forms_and_fixtures(self):
        for heading in ("Impact:", "**Impact:**", "**Impact**:", "## Impact", "### Impact", "**Impact**: none"):
            with self.subTest(heading=heading):
                parsed = quality.parse_quality_output(heading + "\n- a -> b -> test/ok\nVERDICT: PASS\n")
                self.assertEqual(parsed["verdict"], "PASS")
                self.assertTrue(parsed["impact"])
        fixtures = Path(__file__).resolve().parents[2] / "test" / "fixtures"
        supervisor = (fixtures / "quality-supervisor.out").read_text(encoding="utf-8")
        parsed = quality.parse_quality_output(supervisor)
        self.assertEqual(parsed["verdict"], "PASS")
        self.assertTrue(parsed["impact"])
        impact = (fixtures / "quality-impact-comments.out").read_text(encoding="utf-8")
        original = impact.split("NO VERDICT:", 1)[0] + "VERDICT: PASS\n"
        parsed = quality.parse_quality_output(original)
        self.assertTrue(parsed["impact"])
        self.assertEqual(parsed["verdict"], "FIX")
        for bad in (
            "Findings:\nVERDICT: PASS\n",
            "Impact\nVERDICT: PASS\n",
            "Impactful: x\nVERDICT: PASS\n",
            "Impact:\n",
            "VERDICT: PASS\n",
        ):
            with self.subTest(bad=bad):
                self.assertEqual(quality.parse_quality_output(bad)["verdict"], "MISSING")

    def test_cli_verdict(self):
        out = subprocess.run(
            [sys.executable, str(LIB / "quality.py"), "verdict", "PASS,FAIL"],
            input="**VERDICT: FAIL**\n",
            capture_output=True,
            text=True,
            check=True,
        ).stdout
        self.assertEqual(out, "FAIL\n")

    def test_level_prefix_and_bold_level_words(self):
        cases = (
            "a:1 — LEVEL: SHOULD: tidy\n",
            "a:1 — **SHOULD**: tidy\n",
            "a:1 — **LEVEL: SHOULD:** tidy\n",
            "a:1 — LEVEL: **SHOULD:** tidy\n",
        )
        for text in cases:
            block, other, unlevelled = review_levels.split_findings(text)
            self.assertEqual((block, other, unlevelled), ([], ["a:1 — SHOULD: tidy"], False), text)
            parsed = quality.parse_quality_output("Impact: none\n" + text + "VERDICT: PASS\n")
            self.assertEqual(parsed["SHOULD"], ["a:1 — SHOULD: tidy"], text)
            self.assertEqual(parsed["BLOCK"], [], text)
        for level in ("NOTE", "BLOCK"):
            block, other, unlevelled = review_levels.split_findings(f"a:1 — LEVEL: {level}: msg\n")
            self.assertFalse(unlevelled)
            if level == "BLOCK":
                self.assertEqual(block, ["a:1 — msg"])
                self.assertEqual(other, [])
            else:
                self.assertEqual(block, [])
                self.assertEqual(other, ["a:1 — NOTE: msg"])
            parsed = quality.parse_quality_output(f"Impact: none\na:1 — LEVEL: {level}: msg\nVERDICT: FIX\n")
            self.assertEqual(parsed[level], [f"a:1 — {level}: msg"])
        block, other, unlevelled = review_levels.split_findings("a:1 — fix one\n")
        self.assertEqual((block, other, unlevelled), (["a:1 — fix one"], [], True))

    def test_plain_formats_keep_results(self):
        self.assertEqual(
            quality.finding_lines("- `a/b.py:3` — SHOULD: x\n1. c.py:4 — BLOCK: y\n", "SHOULD"),
            ["a/b.py:3 — SHOULD: x"],
        )
        block, other, unlevelled = review_levels.split_findings("a:1 — BLOCK: bad\nb:2 — SHOULD: tidy\n")
        self.assertEqual((block, other, unlevelled), (["a:1 — bad"], ["b:2 — SHOULD: tidy"], False))

    def test_dash_and_hyphen_level_separators(self):
        cases = (
            ("a:1 — LEVEL: NOTE — text\n", "NOTE", "NOTE", "text"),
            ("a:1 — LEVEL: SHOULD - text\n", "SHOULD", "SHOULD", "text"),
            ("a:1 — LEVEL: BLOCK — text\n", "BLOCK", "BLOCK", "text"),
            ("a:1 — **NOTE** — text\n", "NOTE", "NOTE", "text"),
            ("a:1 — LEVEL: **SHOULD** - text\n", "SHOULD", "SHOULD", "text"),
            ("a:1 — **LEVEL: NOTE** — text\n", "NOTE", "NOTE", "text"),
        )
        for text, level, expected_level, message in cases:
            block, other, unlevelled = review_levels.split_findings(text)
            self.assertFalse(unlevelled, text)
            if expected_level == "BLOCK":
                self.assertEqual((block, other), ([f"a:1 — {message}"], []), text)
            else:
                self.assertEqual((block, other), ([], [f"a:1 — {expected_level}: {message}"]), text)
            parsed = quality.parse_quality_output("Impact: none\n" + text + "VERDICT: FIX\n")
            self.assertEqual(parsed[level], [f"a:1 — {level}: {message}"], text)
        block, other, unlevelled = review_levels.split_findings("a:1 — fix - one\n")
        self.assertEqual((block, other, unlevelled), (["a:1 — fix - one"], [], True))


class SharedVerdictParseTest(unittest.TestCase):
    """Shared verdict parser and filter tests."""

    def test_parse_table_for_review_and_tester_sets(self):
        """Table of accepted forms, caller sets, require-last and wrong or empty cases."""
        review = ("PASS", "FIX")
        tester = ("PASS", "FAIL")
        cases = (
            (review, "VERDICT: PASS", "PASS", False),
            (review, "**VERDICT: FIX**", "FIX", False),
            (review, "`VERDICT: PASS`", "PASS", False),
            (review, "VERDICT: **PASS**", "PASS", False),
            (review, "VERDICT: `FIX`", "FIX", False),
            (review, "  VERDICT: PASS  ", "PASS", False),
            (review, "VERDICT: PASS\nusage: model=x requests=1\n", "PASS", False),
            (review, "VERDICT: FAIL\n**VERDICT: PASS**\n", "PASS", False),
            (review, "VERDICT: PASS\nVERDICT: FIX\n", "FIX", False),
            (review, "VERDICT: FAIL", None, False),
            (review, "", None, False),
            (review, "verdict: pass", None, False),
            (tester, "VERDICT: PASS", "PASS", False),
            (tester, "**VERDICT: FAIL**", "FAIL", False),
            (tester, "`VERDICT: FAIL`", "FAIL", False),
            (tester, "VERDICT: **PASS**", "PASS", False),
            (tester, "VERDICT: FAIL\nusage: model=x\n", "FAIL", False),
            (tester, "VERDICT: PASS\nVERDICT: FAIL\n", "FAIL", False),
            (tester, "VERDICT: FIX", None, False),
            (tester, "", None, False),
            (review, "Impact: none\nVERDICT: PASS\nusage: model=x\n", "PASS", True),
            (review, "Impact: none\n**VERDICT: PASS**\ntrailing words\n", None, True),
        )
        for allowed, text, expected, require_last in cases:
            with self.subTest(allowed=allowed, text=text, require_last=require_last):
                self.assertEqual(verdict.parse(text, allowed, require_last=require_last), expected)

    def test_strip_removes_plain_and_wrapped_verdict_lines(self):
        """strip drops plain and wrapped verdict lines and keeps other lines."""
        text = (
            "finding one\n"
            "VERDICT: PASS\n"
            "**VERDICT: FIX**\n"
            "`VERDICT: FAIL`\n"
            "VERDICT: **PASS**\n"
            "VERDICT: `FAIL`\n"
            "  VERDICT: FIX  \n"
            "usage: model=x\n"
            "keeping verdict prose\n"
        )
        self.assertEqual(verdict.strip(text), "finding one\nusage: model=x\nkeeping verdict prose\n")
        self.assertEqual(verdict.strip(""), "")


if __name__ == "__main__":
    unittest.main()
