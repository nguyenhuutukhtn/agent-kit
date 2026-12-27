"""Unit tests for agentkit.chain.acceptance."""
from __future__ import annotations

import os
import tempfile
import unittest
from pathlib import Path

from agentkit.chain import acceptance as acc
from agentkit.shared import deps
from agentkit.tests._fakes import BRIEF, FakeConfig, FakeModels, FakeSafefile


class AcceptanceTest(unittest.TestCase):
    def setUp(self):
        self._td = tempfile.TemporaryDirectory()
        self.addCleanup(self._td.cleanup)
        self.root = self._td.name
        deps.configure(brief=BRIEF, config=FakeConfig(), models=FakeModels(data={}), safefile=FakeSafefile())

    def test_extract_acceptance_and_output_bullets(self):
        brief = "# T\n## Goal\nGoal text\n## Acceptance\nA\n## Output\n- one\n  continued\n- two\n\n## Verify\nV\n"
        self.assertEqual(acc.extract_acceptance(brief), "## Acceptance\nA\n\n## Output\n- one\n  continued\n- two")
        self.assertEqual(acc.extract_output_bullets(brief), ["one continued", "two"])
        fallback = "# T\n## Goal\nGoal text\n"
        self.assertEqual(acc.extract_acceptance(fallback), "## Goal\nGoal text")
        self.assertEqual(acc.extract_output_bullets("# T\n## Output\n```\n- fenced\n```\n- real\n"), ["real"])

    def test_order_and_id_matching(self):
        brief = "# T\n## Output\n- First\n- Second\n"
        report = "## Output\n- Reworded first — a.py:1\n- Reworded second — b.py:2\n"
        self.assertEqual(acc.check_acceptance_gate(brief, report), (True, []))
        passed, missing = acc.check_acceptance_gate(brief, "- Reworded first — a.py:1\n")
        self.assertFalse(passed)
        self.assertTrue(any("bullet 2" in m for m in missing))

        brief_ids = "# T\n## Output\n- [AC-1] First\n- [AC-2] Second\n"
        self.assertEqual(acc.check_acceptance_gate(brief_ids, "- [AC-2] Two — b.py:2\n- [AC-1] One — a.py:1\n"), (True, []))
        passed, missing = acc.check_acceptance_gate(brief_ids, "- [AC-1] One — a.py:1\n- [AC-99] Wrong — b.py:2\n")
        self.assertFalse(passed)
        self.assertTrue(any("bullet 2" in m and "AC-2" in m for m in missing))

        brief_3 = "# T\n## Output\n- First\n- Second\n- Third\n"
        passed, missing = acc.check_acceptance_gate(brief_3, "1. Alpha — a.py:1\n3. Gamma — c.py:3\n")
        self.assertFalse(passed)
        self.assertEqual(len(missing), 1)
        self.assertIn("bullet 2", missing[0])

        brief_sub = "# T\n## Output\n### Part A\n- A1\n- A2\n### Part B\n- B1\n- B2\n"
        report_sub = "## Output\n### Part A\n1. Reworded a1 — a.py:1\n2. Reworded a2 — a.py:2\n### Part B\n1. Reworded b1 — b.py:1\n2. Reworded b2 — b.py:2\n"
        self.assertEqual(acc.check_acceptance_gate(brief_sub, report_sub), (True, []))
        passed, missing = acc.check_acceptance_gate(brief_sub, report_sub.replace("2. Reworded b2 — b.py:2\n", ""))
        self.assertFalse(passed)
        self.assertTrue(any("bullet 4" in m for m in missing))

    def test_not_done_and_evidence(self):
        brief = "# T\n## Output\n- First\n- Second\n"
        for bad in (
            "- Second — not implemented yet\n",
            "- Second — partially implemented\n",
            "- Second — b.py:2 (not done)\n",
            "- [WIP] Second — b.py:2\n",
            "- TODO: add test in test/a.sh\n",
            "- [ ] Second — b.py:2\n",
            "- Second — b.py:2\n  Status: not done\n",
        ):
            passed, missing = acc.check_acceptance_gate(brief, "- First — a.py:1\n" + bad)
            self.assertFalse(passed, bad)
            self.assertTrue(any("bullet 2" in m and "not done" in m for m in missing), (bad, missing))
        for bare in ("verified", "tested", "passed", "(verified)", "`verified`"):
            passed, missing = acc.check_acceptance_gate(brief, f"- First — a.py:1\n- Second — {bare}\n")
            self.assertFalse(passed, bare)
            self.assertTrue(any("bullet 2" in m and "missing evidence" in m for m in missing), (bare, missing))
        for good in ("docs/chain.md", "line 42", "`check_acceptance_gate`"):
            self.assertEqual(acc.check_acceptance_gate(brief, f"- First — a.py:1\n- Second — {good}\n"), (True, []))
        self.assertEqual(
            acc.check_acceptance_gate(brief, "- Removed the todo list in lib/x.py:3\n- Todo list removed in lib/x.py:3\n"),
            (True, []),
        )
        brief_desc = "# T\n## Output\n- Refuse item marked not done\n"
        self.assertEqual(
            acc.check_acceptance_gate(brief_desc, "- Missing or marked not done item is refused (`Status: not done`, `bullet N (not done)`) — lib/pipeline.py:10\n"),
            (True, []),
        )
        passed, missing = acc.check_acceptance_gate(brief_desc, "- Refuse item marked not done — `not done`\n")
        self.assertFalse(passed)
        self.assertTrue(any("not done" in m for m in missing))

    def test_tables_sections_arrows_and_formats(self):
        brief = "# T\n## Output\n- First\n- Second\n"
        tbl_ok = "| # | Summary | Status | Evidence |\n|---|---|---|---|\n| 1 | Alpha | Done | a.py:1 |\n| 2 | Beta | Done | b.py:2 |\n"
        self.assertEqual(acc.check_acceptance_gate(brief, tbl_ok), (True, []))
        tbl_nd = tbl_ok.replace("| 2 | Beta | Done |", "| 2 | Beta | Not done |")
        passed, missing = acc.check_acceptance_gate(brief, tbl_nd)
        self.assertFalse(passed)
        self.assertTrue(any("bullet 2" in m and "not done" in m for m in missing))

        brief8 = "# T\n## Output\n" + "".join(f"- Deliverable {i}\n" for i in range(1, 9))
        table = "## Output mapping\n| Output | Evidence |\n|---|---|\n" + "".join(
            f"| Reworded item {i} | test/gate.sh:{i} |\n" for i in range(1, 9)
        )
        self.assertEqual(acc.check_acceptance_gate(brief8, table), (True, []))
        self.assertEqual(acc.check_acceptance_gate(brief8, table + "\n- Note outside rows\n"), (True, []))
        bad_table = table.replace("test/gate.sh:5", "named test without path")
        passed, missing = acc.check_acceptance_gate(brief8, bad_table)
        self.assertFalse(passed)
        self.assertEqual(len(missing), 1)
        self.assertIn("bullet 5", missing[0])
        self.assertIn("row 5", missing[0])

        brief8b = "# T\n## Output\n" + "".join(f"- Output {i}\n" for i in range(1, 9))
        mapping = "".join(f"{i}. Reworded {i} — test/a.sh:{i}\n" for i in range(1, 9))
        later = "".join(f"{i}. Acceptance {i} — test/b.sh:{i}\n" for i in range(1, 4))
        report = "## Output mapping\n" + mapping + "\n## Acceptance mapping\n" + later
        self.assertEqual(acc.check_acceptance_gate(brief8b, report), (True, []))
        report_nested = "# Output mapping\n" + mapping + "\n### Acceptance mapping\n" + later
        self.assertEqual(acc.check_acceptance_gate(brief8b, report_nested), (True, []))
        passed, missing = acc.check_acceptance_gate(brief8b, report.replace("8. Reworded 8 — test/a.sh:8\n", ""))
        self.assertFalse(passed)
        self.assertTrue(any("bullet 8" in m for m in missing))

        for line in (
            "- First — test/a.sh:1\n- Second — test/b.sh:1 -> checked\n",
            "- First — test/a.sh:1\n- Second: test/b.sh:1 -> checked\n",
            "- First — test/a.sh:1\n- Second -> test/b.sh:1 -> checked\n",
            "- First — test/a.sh:1\n- Second — test/b.sh:1 — checked\n",
            "1. First — test/a.sh:1\n2. Second — `check_acceptance_gate`\n",
        ):
            self.assertEqual(acc.check_acceptance_gate(brief, line), (True, []), line)

        passed, missing = acc.check_acceptance_gate(brief, "- First — test/a.sh:1\n- Second — named test only\n")
        self.assertFalse(passed)
        refusal = acc.format_acceptance_refusal(missing)
        self.assertIn("Rule:", refusal)
        self.assertIn("N. <item>", refusal)
        self.assertIn("| Output | Evidence |", refusal)
        self.assertNotIn("\n", refusal)
        long_refusal = acc.format_acceptance_refusal([f"m{i}" for i in range(8)])
        self.assertIn("(+3 more)", long_refusal)

    def test_output_mapping_heading_without_table_is_skipped(self):
        brief = "# T\n## Output\n- First item\n- Second item\n"
        report = (
            "# Report\n\n"
            "## Investigation (Output 1)\n"
            "Looked at `lib/quota.py` and `docs/config.md`; see the endpoint notes below.\n\n"
            "```sh\ncurl --fail-with-body https://example.test/usage\n```\n\n"
            "## Output to evidence\n"
            "| Output | Evidence |\n|---|---|\n"
            "| 1. First item | `lib/quota.py`, `docs/config.md` |\n"
            "| 2. Second item | `test/quota.sh` |\n"
        )
        self.assertEqual(acc.check_acceptance_gate(brief, report), (True, []))
        list_report = (
            "## Investigation (Output 1)\n"
            "- Investigated the source in `lib/quota.py`.\n\n"
            "## Output mapping\n"
            "1. Reworded first — lib/quota.py:1\n"
            "2. Reworded second — test/quota.sh:2\n"
        )
        self.assertEqual(acc.check_acceptance_gate(brief, list_report), (True, []))

    def test_no_output_bullets_and_count_mismatch(self):
        self.assertEqual(acc.check_acceptance_gate("# T\n## Acceptance\n- ok\n", ""), (True, []))
        brief = "# T\n## Output\n- First\n- Second\n"
        passed, missing = acc.check_acceptance_gate(brief, "- A — a.py:1\n- B — b.py:2\n- C — c.py:3\n")
        self.assertFalse(passed)
        self.assertTrue(any("count mismatch" in m for m in missing))

    def test_latest_run_text(self):
        self.assertEqual(acc.latest_run_text("old\n--- resumed turn ---\nnew\n"), "new\n")
        self.assertEqual(
            acc.latest_run_text("a\n--- agent-run resume 1 ---\nb\n--- agent-run resume 2 ---\nc\n"), "c\n"
        )
        self.assertEqual(acc.latest_run_text("plain\r\ntext\r\n"), "plain\ntext\n")
        self.assertEqual(acc.latest_run_text("--- resumed turn ---\nlatest"), "latest")

    def test_report_paths_and_outside_line(self):
        brief = "# T\n## Output\n- Deliverable one\n\nReport: `docs/custom/REP.md`\n"
        self.assertEqual(acc._named_report_paths(brief, "REP", "docs"), ["docs/custom/REP.md"])
        alt = "# T\n## Output\n- D\nwrite your report to `docs/reports/X<ID>.md`\n"
        self.assertEqual(acc._named_report_paths(alt, "X", "docs"), [alt.split("`")[1].replace("<ID>", "X")])
        files = acc.acceptance_report_files(brief, self.root, "REP")
        labels = [label for label, _full in files]
        self.assertIn("build/logs/REP.out", labels)
        self.assertIn("docs/custom/REP.md", labels)
        self.assertIsNone(files[0][1])
        self.assertIsNotNone(files[1][1])
        self.assertEqual(acc.outside_owns_report_line("text\nOutside Owns: a.py\n"), "a.py")
        self.assertIsNone(acc.outside_owns_report_line("no line"))

    def test_docs_mapping_rule_present(self):
        root = Path(__file__).resolve().parents[3]
        lines = (root / "docs" / "chain.md").read_text(encoding="utf-8").splitlines()
        rule_lines = [line for line in lines if "by ID/number or in order" in line and "not done" in line]
        self.assertEqual(len(rule_lines), 1)
        self.assertIn("file path", rule_lines[0])
        self.assertIn("line reference", rule_lines[0])
        self.assertIn("code span", rule_lines[0])


if __name__ == "__main__":
    unittest.main()
