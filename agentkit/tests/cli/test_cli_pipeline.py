"""Unit tests for agentkit.cli.pipeline."""
from __future__ import annotations

import io
import json
import os
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from typing import Any

from agentkit.chain import state
from agentkit.cli import pipeline as cli
from agentkit.shared import deps
from agentkit.tests._fakes import BRIEF, FakeConfig, FakeModels, FakeSafefile, model_data


def run_cli(args):
    out, err = io.StringIO(), io.StringIO()
    with redirect_stdout(out), redirect_stderr(err):
        code = cli.main(list(args))
    return code, out.getvalue(), err.getvalue()


class CliTest(unittest.TestCase):
    def setUp(self):
        self._td = tempfile.TemporaryDirectory()
        self.addCleanup(self._td.cleanup)
        self.root = self._td.name
        self.runs = os.path.join(self.root, "runs")
        self._old_runs = os.environ.get("AGENT_RUNS_DIR")
        os.environ["AGENT_RUNS_DIR"] = self.runs
        self.addCleanup(self._restore_env)
        self.models = FakeModels(model_data())
        deps.configure(brief=BRIEF, config=FakeConfig(), models=self.models, safefile=FakeSafefile())

    def _restore_env(self):
        if self._old_runs is None:
            os.environ.pop("AGENT_RUNS_DIR", None)
        else:
            os.environ["AGENT_RUNS_DIR"] = self._old_runs

    def test_dispatch_codes_and_state_subcommands(self):
        self.assertEqual(run_cli([])[0], 2)
        self.assertEqual(run_cli(["unknown"])[0], 2)
        self.assertEqual(run_cli(["init", "P1", "--quality"])[0], 0)
        rec = state.read_pipeline("P1")
        self.assertIn("quality", [s["name"] for s in rec["stages"]])
        self.assertEqual(run_cli(["stage", "P1", "code", "running", "--agent", "codex", "--inc-attempt", "--started", "now"])[0], 0)
        code = next(s for s in state.read_pipeline("P1")["stages"] if s["name"] == "code")
        self.assertEqual((code["status"], code["agent"], code["attempt"]), ("running", "codex", 1))
        self.assertEqual(run_cli(["stage", "P1", "code", "pass", "--ended", "__NULL__", "--tree", "abc"])[0], 0)
        self.assertEqual(run_cli(["stage", "P1", "code", "pass", "--bogus"])[0], 2)
        self.assertEqual(run_cli(["top", "P1", "--state", "held", "--fix-rounds", "2", "--tree", "__NULL__"])[0], 0)
        rec = state.read_pipeline("P1")
        self.assertEqual((rec["state"], rec["fix_rounds"], rec["tree"]), ("held", 2, None))
        self.assertEqual(run_cli(["pool-wait", "P1", "verify", "a", "", "c"])[0], 0)
        verify = next(s for s in state.read_pipeline("P1")["stages"] if s["name"] == "verify")
        self.assertEqual((verify["edge"], verify["agent"], verify["model"], verify["account"]), ("pool-wait", "a", None, "c"))
        self.assertEqual(run_cli(["reset-from", "P1", "verify", "test"])[0], 0)
        self.assertEqual(next(s for s in state.read_pipeline("P1")["stages"] if s["name"] == "test")["status"], "pending")

    def test_plan_prompt_route_and_model_commands(self):
        brief = os.path.join(self.root, "brief.md")
        with open(brief, "w", encoding="utf-8") as handle:
            handle.write("# T\nSize: S · Owns: `a.py`\n## Output\n- one\n")
        self.assertEqual(run_cli(["should-test", brief])[0], 1)
        self.assertEqual(run_cli(["should-test", brief, "0", "1"])[0], 1)
        bad_brief = os.path.join(self.root, "bad.md")
        with open(bad_brief, "w", encoding="utf-8") as handle:
            handle.write("Size: M · Stages: nope\n")
        code, _out, err = run_cli(["should-test", bad_brief])
        self.assertEqual(code, 2)
        self.assertIn("unknown stage nope", err)

        code, out, _err = run_cli(["stage-plan", brief])
        self.assertEqual(code, 0)
        self.assertFalse(json.loads(out)["run_test"])
        code, out, _err = run_cli(["stage-plan", brief, "--sh", "--force-test"])
        self.assertEqual(code, 0)
        self.assertIn("PLAN_RUN_TEST=1", out)
        self.assertIn("BRIEF_SIZE=S", out)
        self.assertEqual(run_cli(["stage-plan", bad_brief])[0], 2)

        prompt_dir = os.path.join(self.root, "docs", "prompts")
        os.makedirs(prompt_dir)
        with open(os.path.join(prompt_dir, "review"), "w", encoding="utf-8") as handle:
            handle.write("R={{id}} {{result_file}}\n")
        ctx = os.path.join(self.root, "ctx.json")
        with open(ctx, "w", encoding="utf-8") as handle:
            json.dump({"id": "P"}, handle)
        out_file = os.path.join(self.root, "out.txt")
        self.assertEqual(run_cli(["render-prompt", "review", self.root, out_file, ctx])[0], 0)
        with open(out_file, encoding="utf-8") as handle:
            self.assertEqual(handle.read(), "R=P none\n")
        with open(os.path.join(prompt_dir, "review"), "w", encoding="utf-8") as handle:
            handle.write("{{bad}}\n")
        self.assertEqual(run_cli(["render-prompt", "review", self.root, out_file, ctx])[0], 2)

        self.assertEqual(run_cli(["coder-family", "codex", "gpt-6.1-terra"])[1].strip(), "gpt")
        self.assertEqual(run_cli(["coder-model-info", "codex", "gpt-6.1-terra", ""])[1].strip(), "gpt-6.1-terra")
        self.assertEqual(run_cli(["coder-model-info", "codex", "unknown-id", ""])[1].strip(), "unknown-id")
        code, out, _err = run_cli(["resume-cmd", self.root, "R1", "next", "agent-codex", "R1", "--model", "m", "old"])
        self.assertEqual(code, 0)
        self.assertEqual(json.loads(out)[-2:], ["last", "next"])
        deps.models.data = None
        self.assertEqual(run_cli(["coder-model-info", "codex", "m", ""])[1].strip(), "m")
        deps.models.data = model_data()

    def test_acceptance_question_and_cache_commands(self):
        brief = os.path.join(self.root, "brief.md")
        with open(brief, "w", encoding="utf-8") as handle:
            handle.write("# T\n## Output\n- one\n")
        self.assertEqual(run_cli(["acceptance-text", brief])[1], "## Output\n- one\n")
        os.makedirs(os.path.join(self.root, "docs", "reports"))
        report = os.path.join(self.root, "docs", "reports", "A1.md")
        with open(report, "w", encoding="utf-8") as handle:
            handle.write("- one — a.py:1\n")
        self.assertEqual(run_cli(["acceptance-gate", brief, self.root, "A1"])[0], 0)
        os.unlink(report)
        code, out, _err = run_cli(["acceptance-gate", brief, self.root, "A1"])
        self.assertEqual(code, 1)
        self.assertIn("Report file missing", out)
        with open(report, "w", encoding="utf-8") as handle:
            handle.write("- one — not done\n")
        code, out, _err = run_cli(["acceptance-gate", brief, self.root, "A1"])
        self.assertEqual(code, 1)
        self.assertIn("not done", out)

        root2 = os.path.join(self.root, "logsroot")
        os.makedirs(os.path.join(root2, "build", "logs"))
        with open(os.path.join(root2, "build", "logs", "Q.ask"), "w", encoding="utf-8") as handle:
            handle.write("Question?")
        code, out, _err = run_cli(["question-state", root2, "Q"])
        self.assertEqual(code, 0)
        self.assertTrue(json.loads(out)["unanswered"])
        with open(os.path.join(root2, "build", "logs", "Q.answer"), "w", encoding="utf-8") as handle:
            handle.write("Answer!\n")
        code, out, _err = run_cli(["read-answer", root2, "Q"])
        self.assertEqual((code, out), (0, "Answer!\n"))

        self.assertEqual(run_cli(["check-cache-set", "C1", "repo", "hash", "0", "head"])[0], 0)
        code, out, _err = run_cli(["check-cache-get", "C1", "repo", "hash", "head"])
        self.assertEqual(code, 0)
        self.assertTrue(out.strip())
        self.assertEqual(run_cli(["check-cache-get", "C1", "repo", "other", "head"])[0], 1)
        self.assertEqual(run_cli(["check-cache-clear", "C1"])[0], 0)
        self.assertEqual(run_cli(["check-cache-get", "C1", "repo", "hash", "head"])[0], 1)

        snap = os.path.join(self.root, "snap.json")
        with open(snap, "w", encoding="utf-8") as handle:
            json.dump({"files": {"a": "1"}}, handle)
        code, out, _err = run_cli(["tree-hash", snap])
        self.assertEqual(code, 0)
        self.assertEqual(out.strip(), state.tree_hash({"files": {"a": "1"}}))

    def test_known_reds_validate_rerun_and_escalate(self):
        listed = os.path.join(self.root, "reds.md")
        with open(listed, "w", encoding="utf-8") as handle:
            handle.write("`test/a.sh`\n")
        log = os.path.join(self.root, "check.log")
        with open(log, "w", encoding="utf-8") as handle:
            handle.write("STEP test FAIL\nFAIL test/a.sh\n")
        self.assertEqual(run_cli(["known-reds", listed, log, "1"])[0], 0)
        with open(log, "w", encoding="utf-8") as handle:
            handle.write("STEP test FAIL\nFAIL test/other.sh\n")
        code, out, _err = run_cli(["known-reds", listed, log, "1"])
        self.assertEqual(code, 1)
        self.assertIn("UNKNOWN-RED test/other.sh", out)
        self.assertEqual(run_cli(["known-reds", listed, log, "124"])[0], 1)

        state.init_pipeline("V1")
        state.update_stage("V1", "code", status="pass")
        state.update_stage("V1", "verify", status="pass")
        state.update_stage("V1", "test", status="skipped")
        entry = os.path.join(self.root, "entry.json")
        with open(entry, "w", encoding="utf-8") as handle:
            json.dump({"tree_hash": state.tree_hash({"files": {"a": "1"}})}, handle)
        code, out, _err = run_cli(["validate-rerun", "V1", "review", state.tree_hash({"files": {"a": "1"}}), entry])
        self.assertEqual((code, out), (0, "\n"))
        code, _out, err = run_cli(["validate-rerun", "V1", "nope", "h", entry])
        self.assertEqual(code, 2)
        self.assertIn("unknown stage", err)

        self.models.data = model_data()
        self.assertEqual(run_cli(["escalate", "codex", "gpt-6.1-terra", "", "30", "E1"])[0], 0)
        self.models.data = None
        self.assertEqual(run_cli(["escalate", "codex", "gpt-6.1-terra", "", "30", "E1"])[0], 2)

    def test_outside_owns_and_verify_record(self):
        brief = os.path.join(self.root, "brief.md")
        with open(brief, "w", encoding="utf-8") as handle:
            handle.write("# T\nOwns: `a.py`\n")
        code, out, _err = run_cli(["outside-owns", brief, self.root, "ID"])
        self.assertEqual(code, 0)
        self.assertEqual(out, "\n")

        config_script = os.path.join(self.root, "config.py")
        with open(config_script, "w", encoding="utf-8") as handle:
            handle.write("import sys\nprint('typecheck-cmd' if sys.argv[1] == 'repo.typecheck' else '')\n")
        cfg = FakeConfig()
        cfg.__file__ = config_script
        deps.configure(brief=BRIEF, config=cfg, models=self.models, safefile=FakeSafefile())
        self.assertEqual(run_cli(["verify-record", self.root, "other-cmd"])[0], 1)
        self.assertEqual(run_cli(["verify-reused", self.root, "other-cmd"])[0], 1)

    def _mass_gate(self, n: int, header: str = "", report_extra: str = "") -> Any:
        import subprocess
        repo = os.path.join(self.root, "repo")
        os.makedirs(os.path.join(repo, "docs", "reports"))
        subprocess.run(["git", "init", "-q", repo], check=True)
        for i in range(n):
            with open(os.path.join(repo, f"legacy{i}.py"), "w", encoding="utf-8") as handle:
                handle.write("x = 1\n")
        brief = os.path.join(repo, "docs", "tasks.md")
        with open(brief, "w", encoding="utf-8") as handle:
            handle.write(f"# T\nOwns: `src/`{header}\n\n## Output\n\n1. One\n")
        with open(os.path.join(repo, "docs", "reports", "ID.md"), "w", encoding="utf-8") as handle:
            handle.write("| Output | Evidence |\n|---|---|\n| One | src/a.py |\n" + report_extra)
        return run_cli(["acceptance-gate", brief, repo, "ID", repo])

    def test_mass_edit_stops_over_limit(self):
        code, out, _err = self._mass_gate(6, report_extra="\nOutside Owns: legacy0.py\n")
        self.assertEqual(code, 1)
        self.assertIn("6 files outside Owns (limit 5)", out)
        self.assertIn("legacy0.py", out)

    def test_mass_edit_allowed_header_passes(self):
        code, out, _err = self._mass_gate(6, header=" · Mass-edit: allowed — one-off rename", report_extra="\nOutside Owns: legacy*.py\n")
        self.assertEqual((code, out), (0, ""))

    def test_few_outside_with_line_passes(self):
        code, out, _err = self._mass_gate(3, report_extra="\nOutside Owns: legacy0.py legacy1.py legacy2.py\n")
        self.assertEqual((code, out), (0, ""))


if __name__ == "__main__":
    unittest.main()
