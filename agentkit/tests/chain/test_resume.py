"""Unit tests for agentkit.chain.resume."""
from __future__ import annotations

import os
import tempfile
import unittest

from agentkit.chain import resume
from agentkit.shared import deps
from agentkit.tests._fakes import BRIEF, FakeConfig, FakeModels, FakeRegistryError, FakeSafefile


class ResumeTest(unittest.TestCase):
    def setUp(self):
        self._td = tempfile.TemporaryDirectory()
        self.addCleanup(self._td.cleanup)
        self.root = self._td.name
        deps.configure(brief=BRIEF, config=FakeConfig(), models=FakeModels({}), safefile=FakeSafefile())

    def test_parse_findings_and_verdict(self):
        found, design, missing = resume.parse_findings(
            "- a.py:1 — fix this\n`b.py:02 — second`\nDESIGN: adjust\nMISSING: no report\nnote\n"
        )
        self.assertEqual(found, ["a.py:1 — fix this", "b.py:02 — second"])
        self.assertTrue(design)
        self.assertTrue(missing)
        self.assertEqual(resume.parse_findings("all good"), ([], False, False))
        self.assertEqual(resume.parse_tester_verdict("VERDICT: FAIL\nVERDICT: PASS\n"), "PASS")
        self.assertEqual(resume.parse_tester_verdict("**VERDICT: FAIL**\n"), "FAIL")
        self.assertEqual(resume.parse_tester_verdict("VERDICT: FIX\n"), "none")
        self.assertEqual(resume.parse_tester_verdict("nothing"), "none")

    def test_parse_findings_design_and_missing(self):
        self.assertEqual(resume.parse_findings("DESIGN: decide\n"), ([], True, False))
        self.assertTrue(resume.parse_findings("- DESIGN: decide\n")[1])
        found, design, missing = resume.parse_findings(
            "- `src/x.tsx:25` — fix it\n- `src/y.ts:3` — fix too\nMISSING: no report\n"
        )
        self.assertEqual(found, ["src/x.tsx:25 — fix it", "src/y.ts:3 — fix too"])
        self.assertFalse(design)
        self.assertTrue(missing)

    def test_escalate_coder(self):
        data = {
            "routing": {"coding_high": ["claude-hi", "claude-lo", "agy-hi", "noeffort-hi", "noeffort-lo"]},
            "allowed_tools": ["codex", "claude", "agy"],
            "model.claude-hi": {"tool": "claude", "id": "sonnet", "roles": ["coding"], "launch": "agent-claude {ID} --model {model}", "quota_pool": "claude", "provider_flags": "--provider p1"},
            "model.claude-lo": {"tool": "claude", "id": "haiku", "roles": ["coding"], "launch": "agent-claude {ID} --model {model}", "quota_pool": "claude"},
            "model.agy-hi": {"tool": "agy", "id": "claude-3", "roles": ["coding"], "launch": "agent-agy {ID} --model {model}", "quota_pool": "agy"},
            "model.codex-top": {"tool": "codex", "id": "gpt-top", "roles": ["coding"], "launch": "agent-codex {ID} --model {model} --effort {effort}", "quota_pool": "codex", "effort": ""},
            "model.noeffort-hi": {"tool": "codex", "id": "x", "roles": ["coding"], "launch": "agent-codex {ID} --model {model} --effort {effort}", "quota_pool": "codex", "effort": ""},
            "model.noeffort-lo": {"tool": "codex", "id": "y", "roles": ["coding"], "launch": "agent-codex {ID} --model {model} --effort {effort}", "quota_pool": "codex", "effort": ""},
        }
        deps.configure(brief=BRIEF, config=FakeConfig(), models=FakeModels(data), safefile=FakeSafefile())
        choice = resume.escalate_coder("claude", "haiku", "", 30, "ID1")
        self.assertEqual(choice["name"], "claude-hi")
        self.assertEqual(choice["argv"][choice["argv"].index("--provider") + 1], "p1")
        self.assertEqual(choice["argv"][choice["argv"].index("--role") + 1], "coding")
        self.assertIn("sonnet", choice["argv"])
        self.assertIsNone(resume.escalate_coder("claude", "sonnet", "", 30, "ID1"))
        agy = resume.escalate_coder("agy", "gemini-old", "", 20, "ID2")
        self.assertEqual(agy["name"], "agy-hi")
        self.assertIn("--allow-claude", agy["argv"])

    def test_build_resume_cmd(self):
        argv = ["agent-claude", "R1", "--model", "m", "--resume", "old", "--jail", "--append", "old prompt"]
        self.assertEqual(
            resume.build_resume_cmd(argv, self.root, "R1", "new prompt"),
            ["agent-claude", "R1", "--model", "m", "--jail", "--append", "--resume", "last", "new prompt"],
        )
        logs = os.path.join(self.root, "build", "logs")
        os.makedirs(logs)
        with open(os.path.join(logs, "DS1.log"), "w", encoding="utf-8") as handle:
            handle.write("line\nsession: first\nsession: second\n")
        argv = ["agent-deepseek", "DS1", "--effort", "high", "--model", "m", "old prompt"]
        self.assertEqual(
            resume.build_resume_cmd(argv, self.root, "DS1", "new"),
            ["agent-deepseek", "DS1", "--effort", "high", "--model", "m", "--resume", "second", "new"],
        )
        with self.assertRaises(ValueError):
            resume.build_resume_cmd(["agent-claude"], self.root, "R1", "p")
        self.assertEqual(
            resume.build_resume_cmd(["agent-codex", "R2", "--brief", "b.md", "--sandbox", "ro", "--resume", "x", "p"], self.root, "R2", "q"),
            ["agent-codex", "R2", "--brief", "b.md", "--sandbox", "ro", "--resume", "last", "q"],
        )


if __name__ == "__main__":
    unittest.main()
