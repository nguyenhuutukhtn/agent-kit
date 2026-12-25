"""Unit tests for agentkit.chain.tester_smoke."""
from __future__ import annotations

import os
import tempfile
import unittest

from agentkit.chain import tester_smoke
from agentkit.shared import deps
from agentkit.tests._fakes import BRIEF, FakeConfig, FakeModels, FakeSafefile


class TesterSmokeTest(unittest.TestCase):
    def setUp(self):
        self._td = tempfile.TemporaryDirectory()
        self.addCleanup(self._td.cleanup)
        self.root = self._td.name
        self.wt = os.path.join(self.root, "wt")
        os.makedirs(self.wt)
        deps.configure(brief=BRIEF, config=FakeConfig(), models=FakeModels(data={}), safefile=FakeSafefile())

    def _brief(self, text):
        path = os.path.join(self.root, "brief.md")
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(text)
        return path

    def test_acceptance_refs_and_expected_scripts(self):
        brief = "# TST-9 — Title\n## Acceptance\n- refs/remotes/origin/main, refs/heads/foo\n"
        self.assertEqual(tester_smoke._extract_acceptance_refs(brief), ["refs/remotes/origin/main", "refs/heads/foo"])
        tester_id, candidates = tester_smoke._expected_tester_acceptance_scripts(
            "# T1 — title\nSize: M · Tester: TST-T1\n"
        )
        self.assertEqual(tester_id, "TST-T1")
        self.assertIn("test/T1-acceptance.sh", candidates)
        self.assertIn("test/T1-acceptance.py", candidates)
        self.assertEqual(tester_smoke._expected_tester_acceptance_scripts("# T\nTester: none\n"), ("", []))
        self.assertEqual(tester_smoke._expected_tester_acceptance_scripts("# T\n"), ("", []))

    def test_missing_brief(self):
        ok, reason = tester_smoke.tester_smoke(os.path.join(self.root, "missing.md"), self.wt, "")
        self.assertFalse(ok)
        self.assertIn("cannot read brief", reason)

    def test_missing_script_and_not_executable(self):
        brief = self._brief("# T\n## Acceptance\n- bash test/missing.sh\n")
        ok, reason = tester_smoke.tester_smoke(brief, self.wt, "")
        self.assertFalse(ok)
        self.assertIn("missing acceptance script test/missing.sh", reason)

        os.makedirs(os.path.join(self.wt, "test"))
        script = os.path.join(self.wt, "test", "a.sh")
        with open(script, "w", encoding="utf-8") as handle:
            handle.write("#!/bin/sh\nexit 0\n")
        os.chmod(script, 0o755)
        brief = self._brief("# T\n## Acceptance\n- bash test/a.sh\n")
        ok, reason = tester_smoke.tester_smoke(brief, self.wt, "")
        self.assertTrue(ok, reason)

    def test_missing_stub_command_and_pass(self):
        brief = self._brief("# T\n## Acceptance\n- bash test/ok.sh\nStubs: definitely-missing-command-xyz\n")
        script = os.path.join(self.wt, "test", "ok.sh")
        os.makedirs(os.path.dirname(script))
        with open(script, "w", encoding="utf-8") as handle:
            handle.write("#!/bin/sh\necho ok\nexit 0\n")
        os.chmod(script, 0o755)
        ok, reason = tester_smoke.tester_smoke(brief, self.wt, "")
        self.assertFalse(ok)
        self.assertIn("missing stub/command definitely-missing-command-xyz", reason)

        brief = self._brief("# T\n## Acceptance\n- bash test/ok.sh\n")
        ok, reason = tester_smoke.tester_smoke(brief, self.wt, "")
        self.assertTrue(ok, reason)
        self.assertEqual(reason, "ok")

    def test_tester_header_script_discovery(self):
        brief = self._brief("# SMKTST — T\nSize: M · Tester: TST-SMKTST\n## Acceptance\n- feature\n")
        ok, reason = tester_smoke.tester_smoke(brief, self.wt, "")
        self.assertFalse(ok)
        self.assertIn("missing acceptance script for TST-SMKTST", reason)
        script = os.path.join(self.wt, "test", "SMKTST-acceptance.sh")
        os.makedirs(os.path.dirname(script))
        with open(script, "w", encoding="utf-8") as handle:
            handle.write("#!/bin/sh\nexit 0\n")
        os.chmod(script, 0o755)
        ok, reason = tester_smoke.tester_smoke(brief, self.wt, "")
        self.assertTrue(ok, reason)

    def test_late_script_requirement_and_conditional_skip(self):
        os.makedirs(os.path.join(self.wt, "test"))
        late = os.path.join(self.wt, "test", "late.sh")
        with open(late, "w", encoding="utf-8") as handle:
            handle.write("#!/bin/sh\n" + "\n".join(f"# pad {i}" for i in range(35)) + "\nlate-tool-xyz --run\n")
        os.chmod(late, 0o755)
        brief = self._brief("# T\n## Acceptance\n- bash test/late.sh\n")
        ok, reason = tester_smoke.tester_smoke(brief, self.wt, "")
        self.assertFalse(ok)
        self.assertIn("late-tool-xyz", reason)

        cond = os.path.join(self.wt, "test", "cond.sh")
        with open(cond, "w", encoding="utf-8") as handle:
            handle.write("#!/bin/sh\nif command -v optional_tool; then optional_tool --version; fi\nexit 0\n")
        os.chmod(cond, 0o755)
        brief = self._brief("# T\n## Acceptance\n- bash test/cond.sh\n")
        ok, reason = tester_smoke.tester_smoke(brief, self.wt, "")
        self.assertTrue(ok, reason)


if __name__ == "__main__":
    unittest.main()
