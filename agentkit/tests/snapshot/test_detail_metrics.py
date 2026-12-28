"""Unit tests for ``agentkit.snapshot.detail``, ``metrics`` and ``lib/snapshot.py`` shim."""

from __future__ import annotations

import importlib
import os
import subprocess
import sys
import tempfile
import unittest
from typing import Any, cast
from unittest import mock

from agentkit.snapshot.detail import list_shots, parse_summary, read_shot, review_text, shots_dir
from agentkit.snapshot.metrics import chain_bug, chain_route, minutes, vendor, week_stats

_REPO_ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))))


class TestSnapshotDetailMetricsAndShim(unittest.TestCase):
    """Tests for snapshot detail/metric helpers and lib/snapshot.py shim."""

    def test_parse_summary_extracts_verdict_findings_and_design_lines(self) -> None:
        body = (
            "Verdict: FIX\n\n"
            "Findings:\n"
            "lib/a.py:12 — fix bug\n"
            "DESIGN: change schema?\n\n"
            "Reviewer output:\n"
            "DESIGN: change schema?\n"
            "DESIGN: second question\n"
            "lib/ignored.py:1 — ignored\n"
        )
        verdict, findings = parse_summary(body)
        self.assertEqual(verdict, "FIX")
        self.assertEqual(
            findings,
            [
                {"where": "lib/a.py:12", "text": "fix bug", "design": False},
                {"where": None, "text": "change schema?", "design": True},
                {"where": None, "text": "second question", "design": True},
            ],
        )

    def test_review_text_formats_verdict_checks_and_report(self) -> None:
        body = "Verdict: PASS\nReviewer: `codex`\nVerify PASS: bash test/unit.sh\nReviewer output:\nAll good.\n"
        rendered = review_text(body)
        assert rendered is not None
        self.assertIn("**Verdict:** PASS", rendered)
        self.assertIn("**Reviewer:** codex", rendered)
        self.assertIn("bash test/unit.sh", rendered)
        self.assertIn("All good.", rendered)

    def test_shots_listing_and_data_url_reading(self) -> None:
        with tempfile.TemporaryDirectory() as root:
            scratch = os.path.join(root, "build", "scratch", "T1")
            os.makedirs(scratch)
            image = os.path.join(scratch, "shot.png")
            with open(image, "wb") as handle:
                handle.write(b"pngdata")
            record = {"id": "T1", "root": root}
            self.assertEqual(shots_dir(record), scratch)
            self.assertEqual(list_shots(record), ["shot.png"])
            data_url = read_shot(record, "shot.png")
            assert data_url is not None
            self.assertTrue(data_url.startswith("data:image/png;base64,"))
            self.assertIsNone(read_shot(record, "../shot.png"))

    def test_metrics_helpers(self) -> None:
        self.assertEqual(minutes("2026-01-01T10:00:00Z", "2026-01-01T10:15:30Z"), 15.5)
        self.assertIsNone(minutes("2026-01-01T10:15:00Z", "2026-01-01T10:00:00Z"))
        self.assertEqual(vendor("agy", "claude-sonnet"), "Anthropic")
        self.assertEqual(vendor("codex", "gpt-5"), "OpenAI")

        stats = week_stats(
            [
                {"state": "READY", "started": "2026-01-01T10:00:00Z", "ended": "2026-01-01T10:10:00Z"},
                {"state": "READY (1 fix round)", "started": "2026-01-01T11:00:00Z", "ended": "2026-01-01T11:20:00Z"},
            ]
        )
        self.assertEqual(stats, {"shipped": 2, "first_pass": 50, "avg_minutes": 15})

        route = chain_route(
            {},
            "# T1\nSize: M · Lane: chain\n",
            "Coder: `agent-codex T1 --model gpt-5 --effort medium`\n"
            "Reviewer: `agent-agy T1-review --model claude-opus --role review`\n",
        )
        self.assertEqual(
            route,
            {
                "size": "M",
                "lane": "chain",
                "coder": "gpt-5",
                "coder_vendor": "OpenAI",
                "reviewer": "claude-opus",
                "reviewer_vendor": "Anthropic",
            },
        )
        self.assertIsNone(chain_bug({"id": "T1"}, "https://evil.example/?x=meegle"))
        bug = chain_bug({"id": "T1"}, "See https://team.meegle.com/item/123456")
        self.assertEqual(bug, {"id": "123456", "url": "https://team.meegle.com/item/123456", "qc_posted": False})

    def test_shim_preserves_patch_points(self) -> None:
        lib_dir = os.path.join(_REPO_ROOT, "lib")
        if lib_dir not in sys.path:
            sys.path.insert(0, lib_dir)
        shim = cast(Any, importlib.import_module("snapshot"))
        self.assertIs(shim.subprocess, subprocess)
        self.assertIs(shim.os, os)
        with (
            mock.patch.object(shim.os.path, "isdir", return_value=False),
            mock.patch.object(shim.os.path, "isfile", return_value=False),
        ):
            self.assertEqual(shim.repo_name("/tmp/nowhere/demo"), "demo")


if __name__ == "__main__":
    unittest.main()
