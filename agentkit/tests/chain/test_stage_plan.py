"""Unit tests for agentkit.chain.stage_plan."""
from __future__ import annotations

import os
import tempfile
import unittest

from agentkit.chain import stage_plan
from agentkit.shared import deps
from agentkit.tests._fakes import BRIEF, FakeConfig, FakeModels


class StagePlanTest(unittest.TestCase):
    def setUp(self):
        self._td = tempfile.TemporaryDirectory()
        self.addCleanup(self._td.cleanup)
        self.root = self._td.name
        deps.configure(brief=BRIEF, config=FakeConfig(), models=FakeModels(data={}), safefile=None)

    def test_brief_size_risk_and_stages(self):
        self.assertEqual(stage_plan.brief_size("Size: M · Owns: `a`\n"), "M")
        self.assertEqual(stage_plan.brief_size("Size: L · Owns: `a`\n"), "L")
        self.assertEqual(stage_plan.brief_size("Size: X · Owns: `a`\n"), "S")
        self.assertEqual(stage_plan.brief_size("no header\n"), "S")
        self.assertEqual(stage_plan.brief_risk("Size: S · Risk: high\n"), "high")
        self.assertEqual(stage_plan.brief_risk("Risk: high\n"), "high")
        self.assertEqual(stage_plan.brief_risk("Headline · Risk: high\n"), "high")
        self.assertEqual(stage_plan.brief_risk("Risk: low\n"), "low")
        self.assertEqual(stage_plan.brief_stages("Stages: code, test, review\n"), ["code", "test", "review"])
        self.assertIsNone(stage_plan.brief_stages("no stages\n"))
        with self.assertRaisesRegex(ValueError, r"my\.md:1: Stages: unknown stage nope"):
            stage_plan.brief_stages("Stages: nope\n", "my.md")
        with self.assertRaisesRegex(ValueError, "must list at least one stage"):
            stage_plan.brief_stages("Stages:\n")

    def test_should_run_test_policy(self):
        self.assertTrue(stage_plan.should_run_test("Size: M\n"))
        self.assertTrue(stage_plan.should_run_test("Size: L\n"))
        self.assertTrue(stage_plan.should_run_test("Size: S · Risk: high\n"))
        self.assertFalse(stage_plan.should_run_test("Size: S\n"))
        self.assertFalse(stage_plan.should_run_test("Size: M\n", no_review=True))
        self.assertFalse(stage_plan.should_run_test("Size: M\n", no_tester=True))
        self.assertTrue(stage_plan.should_run_test("Size: S\n", force_test=True))
        self.assertFalse(stage_plan.should_run_test("Size: S\n", force_test=True, no_tester=True))
        self.assertFalse(stage_plan.should_run_test("Size: M · Stages: code, review\n"))
        self.assertTrue(stage_plan.should_run_test("Size: S · Stages: code, test, review\n"))
        self.assertTrue(stage_plan.should_run_test("Size: M · Stages: code, review\n", force_test=True))

    def test_tester_none_header_skips_test_unless_stages_name_it(self):
        for brief in (
            "Size: M · Tester: none\n",
            "Size: L · Risk: high · Tester: none\n",
            "Size: S · Risk: low · Tester: `none`\n",
        ):
            self.assertTrue(stage_plan.brief_tester_none(brief), brief)
            self.assertFalse(stage_plan.should_run_test(brief), brief)
            p = stage_plan.stage_plan(brief)
            self.assertFalse(p["run_test"], brief)
            self.assertEqual(p["test_skip_edge"], "Tester: none", brief)
        self.assertTrue(stage_plan.should_run_test("Size: M · Tester: none · Stages: code, test, review\n"))
        self.assertTrue(stage_plan.stage_plan("Size: M · Tester: none · Stages: code, test, review\n")["run_test"])
        self.assertTrue(stage_plan.should_run_test("Size: M · Tester: none\n", force_test=True))
        self.assertTrue(stage_plan.stage_plan("Size: M · Tester: none\n", force_test=True)["run_test"])
        self.assertTrue(stage_plan.should_run_test("Size: M\n"))
        self.assertTrue(stage_plan.should_run_test("Size: M · Tester: TST-T1\n"))

    def test_stage_plan_matrix(self):
        p = stage_plan.stage_plan("Size: S · Owns: `a`\n")
        self.assertEqual((p["size"], p["risk"], p["stages"], p["run_code"], p["run_test"], p["test_skip_edge"]), ("S", "low", None, True, False, "size-S"))
        self.assertEqual((p["run_review"], p["review_skip_edge"], p["run_check"], p["check_skip_edge"], p["quality_forced"]), (True, "not-in-stages", True, "not-in-stages", False))

        self.assertTrue(stage_plan.stage_plan("Size: M\n")["run_test"])
        self.assertTrue(stage_plan.stage_plan("Size: L\n")["run_test"])
        self.assertTrue(stage_plan.stage_plan("Size: S · Risk: high\n")["run_test"])
        self.assertFalse(stage_plan.stage_plan("Size: M\n", no_tester=True)["run_test"])
        self.assertEqual(stage_plan.stage_plan("Size: M\n", no_tester=True)["test_skip_edge"], "no-tester")
        self.assertTrue(stage_plan.stage_plan("Size: S\n", force_test=True)["run_test"])
        self.assertFalse(stage_plan.stage_plan("Size: M\n", no_review=True)["run_test"])
        self.assertEqual(stage_plan.stage_plan("Size: M\n", no_review=True)["review_skip_edge"], "no-review")
        self.assertFalse(stage_plan.stage_plan("Size: M\n", no_review=True)["run_review"])

        p = stage_plan.stage_plan("Size: M · Stages: code, review · Owns: `app.txt`\n")
        self.assertFalse(p["run_test"])
        self.assertEqual(p["test_skip_edge"], "not-in-stages")
        self.assertTrue(p["run_review"])
        self.assertTrue(p["run_code"])
        self.assertFalse(p["run_check"])

        p = stage_plan.stage_plan("Size: S · Stages: code, test, review, check, pr · Owns: `app.txt`\n")
        self.assertTrue(p["run_test"])
        self.assertTrue(p["run_review"])
        self.assertTrue(p["run_check"])

        p = stage_plan.stage_plan("Size: M · Stages: code, test, review, quality\n", no_tester=True)
        self.assertFalse(p["run_test"])
        self.assertEqual(p["test_skip_edge"], "no-tester")
        self.assertTrue(p["quality_forced"])

    def test_resolve_pm_dir_and_render_prompt(self):
        deps.configure(config=FakeConfig(pm_dir="docs/custom"), brief=BRIEF, models=FakeModels(data={}), safefile=None)
        self.assertEqual(stage_plan.resolve_pm_dir(self.root), "docs/custom")
        deps.configure(config=FakeConfig(pm_dir="  "), brief=BRIEF, models=FakeModels(data={}), safefile=None)
        self.assertEqual(stage_plan.resolve_pm_dir(self.root), "docs")

        prompt_dir = os.path.join(self.root, "docs", "prompts")
        os.makedirs(prompt_dir)
        prompt_file = os.path.join(prompt_dir, "review")
        with open(prompt_file, "w", encoding="utf-8") as handle:
            handle.write("ID={{id}} RESULT={{result_file}} FINDINGS={{findings_file}} MISSING={{emit}}\n")
        with self.assertRaisesRegex(stage_plan.PromptTemplateError, "unknown placeholder"):
            stage_plan.render_prompt("review", self.root, {})
        with self.assertRaisesRegex(stage_plan.PromptTemplateError, "unknown prompt stage"):
            stage_plan.find_prompt_template("nope", self.root)
        with open(prompt_file, "w", encoding="utf-8") as handle:
            handle.write("ID={{id}} RESULT={{result_file}} FINDINGS={{findings_file}}\n")
        rendered, path = stage_plan.render_prompt("review", self.root, {"id": "X", "ignored": "Y"})
        self.assertEqual(rendered, "ID=X RESULT=none FINDINGS=none\n")
        self.assertEqual(path, prompt_file)

        shipped = os.path.join(self.root, "shipped-review")
        with open(shipped, "w", encoding="utf-8") as handle:
            handle.write("shipped")
        deps.configure(config=FakeConfig(pm_dir="docs/custom", shipped=shipped), brief=BRIEF, models=FakeModels(data={}), safefile=None)
        self.assertEqual(stage_plan.render_prompt("review", self.root, {}), ("shipped", shipped))
        deps.configure(config=FakeConfig(pm_dir="docs/custom"), brief=BRIEF, models=FakeModels(data={}), safefile=None)
        with self.assertRaisesRegex(stage_plan.PromptTemplateError, "prompt template not found"):
            stage_plan.find_prompt_template("code", self.root)


if __name__ == "__main__":
    unittest.main()
