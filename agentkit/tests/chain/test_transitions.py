"""Unit tests for agentkit.chain.transitions and docs/chain.md NEEDS-PM sync."""

from __future__ import annotations

import io
import json
import os
import re
import tempfile
import unittest
from pathlib import Path
from unittest import mock

from agentkit.chain import state, transitions
from agentkit.cli import pipeline
from agentkit.tests.chain.transition_cases import (
    SAMPLE_NEEDS_PM_EVENTS,
    TRANSITION_CASES,
    capped_replace_event,
    event,
    join_review_fix_event,
)

REPO_ROOT = Path(__file__).resolve().parents[3]


class TransitionTableTest(unittest.TestCase):
    """Table-driven verification of every transition row, READY variant, and NEEDS-PM reason."""

    def test_pure_stdlib_module_and_stage_coverage(self) -> None:
        source = (REPO_ROOT / "agentkit" / "chain" / "transitions.py").read_text(encoding="utf-8")
        self.assertNotIn("import os", source)
        self.assertNotIn("import subprocess", source)
        self.assertNotIn("import agentkit", source)
        self.assertEqual(transitions.STAGES, state.STAGES)
        self.assertEqual(transitions.STAGES_WITH_QUALITY, state.STAGES_WITH_QUALITY)
        from_stages = {row[0] for row in transitions.TRANSITION_ROWS}
        for stage_name in state.STAGES_WITH_QUALITY:
            self.assertIn(stage_name, from_stages)

    def test_all_transition_rows(self) -> None:
        declared = {(from_stage, to_stage, edge) for from_stage, to_stage, edge, _ in transitions.TRANSITION_ROWS}
        self.assertEqual(set(TRANSITION_CASES.keys()), declared)

        for (
            row_key,
            (record, event_payload, expected_next, expected_terminal, expected_state),
        ) in TRANSITION_CASES.items():
            from_stage, _, edge = row_key
            with self.subTest(row=row_key):
                actual = transitions.next_stage(record, event_payload)
                if from_stage == "replace" and edge != "cap-refused":
                    self.assertRegex(actual["edge"], rf"^{re.escape(edge)}:(replaced|stopped|cap)$")
                else:
                    expected_edge = "exit-3" if edge == "exit-N" else edge
                    self.assertEqual(actual["edge"], expected_edge)
                self.assertEqual(actual["next"], expected_next)
                self.assertEqual(actual["terminal"], expected_terminal)
                self.assertEqual(actual["state"], expected_state)

    def test_ready_variants(self) -> None:
        variants = (
            (None, event("final", "ready", no_review=True, fix_rounds=0), "READY (no review)"),
            (None, event("final", "ready", no_review=True, fix_rounds=2), "READY (no review)"),
            (None, event("final", "ready", no_review=False, fix_rounds=0), "READY"),
            (None, event("final", "ready", no_review=False, fix_rounds=1), "READY (1 fix round)"),
            (None, event("final", "ready", no_review=False, fix_rounds=2), "READY (2 fix rounds)"),
            ({"fix_rounds": 3}, event("final", "ready", no_review=False), "READY (3 fix rounds)"),
        )
        for record, event_payload, expected_state in variants:
            with self.subTest(expected=expected_state):
                result = transitions.next_stage(record, event_payload)
                self.assertEqual(result, {"edge": "ready", "next": ["pr"], "terminal": True, "state": expected_state})

    def test_all_needs_pm_reasons_emitted(self) -> None:
        # Every template in NEEDS_PM_REASONS must match a real emitted state from transitions or lifecycle helpers.
        emitted: list[str] = [
            "NEEDS-PM: chain died",
            "NEEDS-PM: chain died in verify",
            "NEEDS-PM: stopped by agent-stop",
        ]
        for event_payload in SAMPLE_NEEDS_PM_EVENTS:
            result = transitions.next_stage(None, event_payload)
            if result["state"]:
                emitted.append(result["state"])

        for template in transitions.NEEDS_PM_REASONS:
            if template == "NEEDS-PM: <template_error>":
                pattern = r"^NEEDS-PM: docs/prompts/code:1: unknown placeholder \{\{x\}\}$"
            else:
                parts = re.split(r"(<[^>]+>)", template)
                regex_parts = [
                    r".*" if part.startswith("<") and part.endswith(">") else re.escape(part) for part in parts
                ]
                pattern = "^" + "".join(regex_parts) + "$"
            with self.subTest(template=template):
                self.assertTrue(
                    any(re.match(pattern, text) for text in emitted),
                    f"no emitted state matched template {template!r}",
                )

    def test_docs_chain_md_needs_pm_reasons_match_both_directions(self) -> None:
        doc_text = (REPO_ROOT / "docs" / "chain.md").read_text(encoding="utf-8")
        match = re.search(r"^## NEEDS-PM reasons\s*\n(.*?)(?=^## |\Z)", doc_text, re.M | re.S)
        self.assertIsNotNone(match, "docs/chain.md is missing ## NEEDS-PM reasons section")
        assert match is not None
        bullets = re.findall(r"^- `([^`]+)`\s*$", match.group(1), re.M)
        self.assertEqual(len(bullets), len(set(bullets)), "duplicate bullet in docs/chain.md ## NEEDS-PM reasons")
        doc_set = set(bullets)
        module_set = set(transitions.NEEDS_PM_REASONS)
        self.assertEqual(doc_set - module_set, set(), "docs/chain.md has extra NEEDS-PM reasons")
        self.assertEqual(module_set - doc_set, set(), "docs/chain.md is missing NEEDS-PM reasons")

    def test_replace_and_rerun_classification_edges(self) -> None:
        # Replaces deleted redundant e2e cases from test/chain-replace-verify.sh.
        # 1. Interrupted coder (exit 7) -> coder-failed replacement runs verify then review.
        result = transitions.next_stage(
            None,
            event(
                "replace",
                "classify",
                state="NEEDS-PM: coder interrupted (resume)",
                tree_matches=True,
                coder_failed=True,
                coder_exit="7",
                verify_passed=False,
            ),
        )
        self.assertEqual(
            result, {"edge": "coder-failed:cap", "next": ["verify", "review"], "terminal": False, "state": None}
        )
        # 2. Capped coder without edits is refused; with edits it proceeds to verify.
        refused = transitions.next_stage(None, capped_replace_event())
        self.assertEqual(refused["edge"], "cap-refused")
        # 3. Replacement after verify failed keeps one fix round budget (0 fix_rounds -> 1 fix round).
        join_result = transitions.next_stage({"fix_rounds": 0}, join_review_fix_event(max_fix_rounds=1))
        self.assertEqual(join_result, {"edge": "review-fix", "next": ["fix"], "terminal": False, "state": None})
        # 4. Non-decreasing findings in round 2 halts.
        non_decreasing = transitions.next_stage(
            {"fix_rounds": 1},
            join_review_fix_event(rl_blocks=2, max_fix_rounds=2, prev_findings_count=2, cur_findings_count=2),
        )
        self.assertEqual(non_decreasing["state"], "NEEDS-PM: FIX findings did not decrease (2 vs 2)")

    def test_join_triage_error_and_three_round_budget(self) -> None:
        triage_error = transitions.next_stage(None, event("join", "triage-error"))
        self.assertEqual(
            triage_error,
            {
                "edge": "route-error",
                "next": [],
                "terminal": True,
                "state": "NEEDS-PM: fix-pick triage failed",
            },
        )
        round_three = transitions.next_stage(
            {"fix_rounds": 2},
            join_review_fix_event(max_fix_rounds=3, prev_findings_count=2, cur_findings_count=1),
        )
        self.assertEqual(round_three["edge"], "review-fix")
        self.assertEqual(round_three["next"], ["fix"])
        self.assertFalse(round_three["terminal"])
        exhausted = transitions.next_stage({"fix_rounds": 3}, join_review_fix_event(max_fix_rounds=3))
        self.assertEqual(exhausted["edge"], "review-fix")
        self.assertTrue(exhausted["terminal"])
        self.assertEqual(exhausted["state"], "NEEDS-PM: BLOCK after 3 fix rounds")

    def test_tester_nostart_state_has_single_needs_pm_prefix(self) -> None:
        detail = "no tester verdict (nostart: refused; launch log build/logs/T1-test.launch.log)"
        result = transitions.next_stage(None, event("join", "evaluate", test_verdict="route-error", test_err=detail))
        self.assertEqual(
            result,
            {"edge": "route-error", "next": [], "terminal": True, "state": f"NEEDS-PM: {detail}"},
        )

    def test_cli_transition_subcommand_and_bad_events(self) -> None:
        with tempfile.TemporaryDirectory() as tmpdir:
            runs_dir = os.path.join(tmpdir, "runs")
            event_path = os.path.join(tmpdir, "event.json")
            with mock.patch.dict(os.environ, {"AGENT_RUNS_DIR": runs_dir}):
                state.init_pipeline("TR1", fix_rounds=1)
                with open(event_path, "w", encoding="utf-8") as handle:
                    json.dump({"id": "TR1", "stage": "final", "event": "ready", "no_review": False}, handle)
                stdout = io.StringIO()
                with mock.patch("sys.stdout", stdout):
                    exit_code = pipeline.main(["transition", event_path])
                self.assertEqual(exit_code, 0)
                parsed = json.loads(stdout.getvalue().strip())
                self.assertEqual(set(parsed.keys()), {"edge", "next", "terminal", "state"})
                self.assertEqual(parsed["state"], "READY (1 fix round)")

                with open(event_path, "w", encoding="utf-8") as handle:
                    json.dump({"stage": "unknown", "event": "x"}, handle)
                self.assertEqual(pipeline.main(["transition", event_path]), 2)
                self.assertEqual(pipeline.main(["transition", os.path.join(tmpdir, "missing.json")]), 2)
                self.assertEqual(pipeline.main(["transition"]), 2)


if __name__ == "__main__":
    unittest.main()
