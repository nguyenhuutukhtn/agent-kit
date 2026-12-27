"""Unit tests for the shared tolerant verdict and review-level parsers in lib/."""

from __future__ import annotations

import importlib
import subprocess
import sys
import unittest
from pathlib import Path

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


if __name__ == "__main__":
    unittest.main()
