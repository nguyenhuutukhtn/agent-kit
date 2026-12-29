"""Unit tests for agentkit.chain.state."""
from __future__ import annotations

import os
import tempfile
import unittest
from unittest import mock

from agentkit.chain import state
from agentkit.shared import deps
from agentkit.tests._fakes import BRIEF, FakeConfig, FakeModels, FakeSafefile


class StateTest(unittest.TestCase):
    def setUp(self):
        self._td = tempfile.TemporaryDirectory()
        self.addCleanup(self._td.cleanup)
        self.root = self._td.name
        self.runs = os.path.join(self.root, "runs")
        patcher = mock.patch.dict(os.environ, {"AGENT_RUNS_DIR": self.runs})
        patcher.start()
        self.addCleanup(patcher.stop)
        deps.configure(brief=BRIEF, config=FakeConfig(), models=FakeModels(), safefile=FakeSafefile())

    def test_pipeline_record_roundtrip_and_stage_updates(self):
        record = state.init_pipeline("T1", tree="abc")
        self.assertEqual([s["name"] for s in record["stages"]], list(state.STAGES))
        self.assertEqual(state.pipeline_path("T1"), os.path.join(self.runs, "chains", "T1.pipeline.json"))
        self.assertTrue(os.path.isfile(state.pipeline_path("T1")))

        updated = state.update_stage(
            "T1", "code", status="running", agent="codex", model="gpt-6.1-terra",
            account="acc", started="now", inc_attempt=True, edge="pool-wait", question="q",
        )
        code = next(s for s in updated["stages"] if s["name"] == "code")
        self.assertEqual(code["status"], "running")
        self.assertEqual(code["agent"], "codex")
        self.assertEqual(code["attempt"], 1)
        self.assertIsNotNone(code["started"])
        self.assertEqual(code["question"], "q")

        state.update_stage("T1", "code", status="pass", ended="now", diff_lines=12, state="running", fix_rounds=2, tree="def")
        top = state.update_top("T1", state="held", fix_rounds=3, tree="ghi")
        self.assertEqual(top["state"], "held")
        self.assertEqual(top["fix_rounds"], 3)
        self.assertEqual(top["tree"], "ghi")
        code = next(s for s in top["stages"] if s["name"] == "code")
        self.assertEqual(code["diff_lines"], 12)
        self.assertEqual(top["diff_lines"], 12)

        pool = state.set_pool_wait("T1", "verify", agent="agent", model="m", account="a")
        verify = next(s for s in pool["stages"] if s["name"] == "verify")
        self.assertEqual((verify["status"], verify["edge"], verify["question"]), ("pending", "pool-wait", None))
        self.assertEqual((verify["agent"], verify["model"], verify["account"]), ("agent", "m", "a"))
        self.assertEqual(state.read_pipeline("T1")["state"], "held")
        self.assertIsNone(state.read_pipeline("missing"))

    def test_quality_stage_and_validation(self):
        record = state.init_pipeline("Q1", quality_enabled=True)
        self.assertIn("quality", [s["name"] for s in record["stages"]])
        self.assertTrue(record["quality_enabled"])
        state.update_stage("Q1", "quality", status="pass")
        with self.assertRaises(ValueError):
            state.update_stage("Q1", "nope", status="pass")
        with self.assertRaises(ValueError):
            state.update_stage("Q1", "code", status="invalid")
        with self.assertRaises(ValueError):
            state.reset_from("Q1", "nope")

    def test_reset_mark_dead_and_questions(self):
        state.init_pipeline("R1")
        state.update_stage("R1", "code", status="pass")
        state.update_stage("R1", "verify", status="running", started="now", question="old")
        self.assertEqual(state.running_stage("R1"), "verify")
        reset = state.reset_from("R1", "verify")
        verify = next(s for s in reset["stages"] if s["name"] == "verify")
        self.assertEqual((verify["status"], verify["started"], verify["question"]), ("pending", None, None))
        self.assertEqual(reset["state"], "running")

        state.update_stage("R1", "verify", status="held", edge="question", question="Need input?")
        self.assertEqual(state.held_question("R1"), "Need input?")
        dead = state.mark_dead("R1", "custom dead")
        self.assertEqual(dead, "custom dead")
        rec = state.read_pipeline("R1")
        self.assertEqual(rec["state"], "custom dead")
        verify = next(s for s in rec["stages"] if s["name"] == "verify")
        self.assertEqual((verify["status"], verify["edge"], verify["question"]), ("fail", "chain-died", None))

        logs = os.path.join(self.root, "logsroot")
        os.makedirs(os.path.join(logs, "build", "logs"))
        ask = os.path.join(logs, "build", "logs", "QS.ask")
        with open(ask, "w", encoding="utf-8") as handle:
            handle.write("Question?\n")
        q = state.question_state(logs, "QS")
        self.assertTrue(q["unanswered"])
        self.assertEqual(q["question"], "Question?")
        ans = os.path.join(logs, "build", "logs", "QS.answer")
        with open(ans, "w", encoding="utf-8") as handle:
            handle.write("Answer!\n")
        q2 = state.question_state(logs, "QS")
        self.assertFalse(q2["unanswered"])
        self.assertEqual(state.read_answer_text(logs, "QS"), "Answer!")
        os.unlink(ans)
        inbox = os.path.join(logs, "build", "logs", "QS.inbox")
        with open(inbox, "w", encoding="utf-8") as handle:
            handle.write("one\ntwo\n")
        self.assertEqual(state.read_answer_text(logs, "QS", 1), "two")

    def test_held_question_skips_answered_logs_root(self):
        state.init_pipeline("H1")
        state.update_stage("H1", "code", status="held", edge="question", question="Q?")
        chains = os.path.join(self.runs, "chains")
        with open(os.path.join(chains, "H1.json"), "w", encoding="utf-8") as handle:
            handle.write('{"logs_root": "' + self.root.replace("\\", "\\\\") + '"}')
        os.makedirs(os.path.join(self.root, "build", "logs"), exist_ok=True)
        with open(os.path.join(self.root, "build", "logs", "H1.ask"), "w", encoding="utf-8") as handle:
            handle.write("Q?")
        with open(os.path.join(self.root, "build", "logs", "H1.answer"), "w", encoding="utf-8") as handle:
            handle.write("A")
        self.assertIsNone(state.held_question("H1"))

    def test_question_state_shell_assignments(self):
        root = os.path.join(self.root, "shell-root")
        os.makedirs(os.path.join(root, "build", "logs"), exist_ok=True)
        with open(os.path.join(root, "build", "logs", "Q1.ask"), "w", encoding="utf-8") as handle:
            handle.write("Which storage backend?\n")
        from typing import Any, cast
        data = cast(Any, state.question_state)(root, "Q1")
        shell = state.question_state_shell(cast(dict[str, Any], data))
        self.assertIn("QS_UNANSWERED=1", shell)
        self.assertIn("QS_QUESTION='Which storage backend?'", shell)
        self.assertIn("QS_INBOX_LINES=", shell)

    def test_tree_hash(self):
        a = {"files": {"b": "2", "a": "1"}}
        b = {"files": {"a": "1", "b": "2"}}
        self.assertEqual(state.tree_hash(a), state.tree_hash(b))
        self.assertNotEqual(state.tree_hash(a), state.tree_hash({"files": {"a": "1", "b": "3"}}))
        outside = {"files": {"a": "1"}, "outside_files": {"z": "9"}}
        self.assertNotEqual(state.tree_hash(outside), state.tree_hash({"files": {"a": "1"}}))
        self.assertEqual(state.tree_hash("not-a-dict"), state.tree_hash({}))

    def test_validate_rerun_capped_coder_with_edits_continues_to_verify(self):
        state.init_pipeline("V2")
        state.update_stage("V2", "code", status="fail")
        state.update_stage("V2", "verify", status="pass")
        state.update_stage("V2", "test", status="skipped")
        base = state.tree_hash({"files": {"a": "1"}})
        entry = {"tree_hash": base, "coder_failed": True, "coder_exit": 124, "coder_changed_tree": True}
        ok, also, err = state.validate_rerun("V2", "review", base, entry)
        self.assertTrue(ok, err)
        self.assertIn("verify", also)
        untouched = {"tree_hash": base, "coder_failed": True, "coder_exit": 124}
        ok, _, err = state.validate_rerun("V2", "review", base, untouched)
        self.assertFalse(ok)
        self.assertIn("upstream stage code has not passed", err)

    def test_validate_rerun_pm_commits_accepts_failed_code(self):
        state.init_pipeline("PM1")
        state.update_stage("PM1", "code", status="fail", edge="rebase-blocked")
        state.update_stage("PM1", "verify", status="pass")
        state.update_stage("PM1", "test", status="skipped")
        base = state.tree_hash({"files": {"a": "1"}})
        ok, _, _ = state.validate_rerun("PM1", "verify", base, {"tree_hash": base})
        self.assertFalse(ok)
        for stage in ("verify", "review"):
            ok, also, err = state.validate_rerun("PM1", stage, base, {"tree_hash": base, "pm_commits": True})
            self.assertTrue(ok, err)
            self.assertIn("verify", also)
        ok, _, err = state.validate_rerun("PM1", "gate", base, {"pm_commits": True})
        self.assertTrue(ok, err)

    def test_validate_rerun_from_review_with_pending_verify_runs_verify_first(self):
        state.init_pipeline("PM3")
        state.update_stage("PM3", "code", status="fail", edge="rebase-conflict")
        base = state.tree_hash({"files": {"a": "1"}})
        ok, also, err = state.validate_rerun("PM3", "review", base, {"tree_hash": base, "pm_commits": True})
        self.assertTrue(ok, err)
        self.assertIn("verify", also)
        ok, _, err = state.validate_rerun("PM3", "review", base, {"tree_hash": base})
        self.assertFalse(ok)
        self.assertIn("upstream stage code has not passed", err)

    def test_mark_dead_sets_reason(self):
        state.init_pipeline("DEAD1")
        state.update_stage("DEAD1", "verify", status="running")
        msg = state.mark_dead("DEAD1")
        record = state.read_pipeline("DEAD1")
        self.assertEqual(record["reason"], msg)
        self.assertEqual({s["name"]: s["reason"] for s in record["stages"] if s["reason"]}, {"verify": msg})

    def test_pr_stage_and_reason(self):
        state.init_pipeline("PR1")
        record = state.read_pipeline("PR1")
        self.assertEqual([s["name"] for s in record["stages"]][-2:], ["check", "pr"])
        pr = record["stages"][-1]
        self.assertEqual((pr["status"], pr["url"], pr["reason"]), ("pending", None, None))
        self.assertIsNone(state.record_pr("NOPE", "pass", "u"))
        state.update_stage("PR1", "review", status="fail")
        state.update_top("PR1", state="NEEDS-PM: review failed", reason="NEEDS-PM: review failed")
        record = state.read_pipeline("PR1")
        self.assertEqual(record["reason"], "NEEDS-PM: review failed")
        self.assertEqual({s["name"]: s["reason"] for s in record["stages"] if s["reason"]}, {"review": "NEEDS-PM: review failed"})
        state.update_top("PR1", state="READY", reason=None)
        record = state.read_pipeline("PR1")
        self.assertIsNone(record["reason"])
        self.assertTrue(all(s["reason"] is None for s in record["stages"]))
        state.record_pr("PR1", "pass", "https://x/pr/1")
        pr = state.read_pipeline("PR1")["stages"][-1]
        self.assertEqual((pr["status"], pr["url"], pr["reason"]), ("pass", "https://x/pr/1", None))
        self.assertTrue(pr["started"] and pr["ended"])
        state.record_pr("PR1", "fail", "refusing: dirty")
        pr = state.read_pipeline("PR1")["stages"][-1]
        self.assertEqual((pr["status"], pr["url"], pr["reason"]), ("fail", None, "refusing: dirty"))

    def test_pm_fixed_status_counts_as_passed_and_cli_records_it(self):
        import subprocess
        from agentkit.cli import pipeline as cli
        state.init_pipeline("PM2")
        state.update_stage("PM2", "code", status="fail", edge="rebase-conflict")
        repo = os.path.join(self.root, "pmrepo")
        os.makedirs(repo)
        git = lambda *a: subprocess.run(["git", "-C", repo, "-c", "user.name=t", "-c", "user.email=t@t", *a],
                                        check=True, capture_output=True, text=True).stdout.strip()
        git("init", "-q")
        git("commit", "-q", "--allow-empty", "-m", "one")
        state.update_top("PM2", head=git("rev-parse", "HEAD"))
        self.assertFalse(cli._has_pm_commits("PM2", repo))
        git("commit", "-q", "--allow-empty", "-m", "pm fix")
        self.assertTrue(cli._has_pm_commits("PM2", repo))
        base = state.tree_hash({"files": {"a": "1"}})
        entry = os.path.join(self.root, "pm2.json")
        with open(entry, "w", encoding="utf-8") as handle:
            handle.write('{"tree_hash": "%s"}' % base)
        self.assertEqual(cli._cmd_validate_rerun(["validate-rerun", "PM2", "verify", base, entry, repo]), 0)
        code = next(st for st in state.read_pipeline("PM2")["stages"] if st["name"] == "code")
        self.assertEqual(code["status"], "pm-fixed")
        ok, _, err = state.validate_rerun("PM2", "review", base, {"tree_hash": base})
        self.assertFalse(ok)  # verify has not passed; code no longer blocks
        self.assertNotIn("stage code", err)

    def test_validate_rerun(self):
        state.init_pipeline("V1")
        state.update_stage("V1", "code", status="pass", state="running")
        state.update_stage("V1", "verify", status="pass")
        state.update_stage("V1", "test", status="skipped")
        ok, also, err = state.validate_rerun("V1", "nope", state.tree_hash({"files": {"a": "1"}}), {})
        self.assertFalse(ok)
        self.assertIn("unknown stage: nope", err)
        self.assertIn("gate", err)

        entry = {"tree_hash": state.tree_hash({"files": {"a": "1"}})}
        ok, also, err = state.validate_rerun("V1", "review", state.tree_hash({"files": {"a": "1"}}), entry)
        self.assertTrue(ok, err)
        self.assertEqual(also, [])

        changed = state.tree_hash({"files": {"a": "2"}})
        ok, also, err = state.validate_rerun("V1", "review", changed, entry)
        self.assertTrue(ok, err)
        self.assertIn("verify", also)
        self.assertIn("test", also)

        state.update_stage("V1", "review", status="pass")
        ok, also, err = state.validate_rerun("V1", "join", changed, entry)
        self.assertTrue(ok, err)
        self.assertIn("review", also)
        state.update_stage("V1", "join", status="pass")
        ok, also, err = state.validate_rerun("V1", "check", changed, entry)
        self.assertTrue(ok, err)
        self.assertIn("review", also)

        state.update_stage("V1", "code", status="fail", edge="acceptance-gate")
        ok, also, err = state.validate_rerun("V1", "verify", changed, entry)
        self.assertTrue(ok, err)
        self.assertIn("gate", also)
        ok, also, err = state.validate_rerun("V1", "gate", changed, entry)
        self.assertTrue(ok, err)
        state.update_stage("V1", "code", status="pending", edge=None)
        ok, also, err = state.validate_rerun("V1", "gate", changed, entry)
        self.assertFalse(ok)
        self.assertIn("cannot rerun from gate", err)

    def test_check_cache(self):
        self.assertIsNone(state.read_check_cache("C1", "repo", "h", "head"))
        state.write_check_cache("C1", "repo", "h", 0, "head")
        self.assertEqual(state.read_check_cache("C1", "repo", "h", "head")["exit_code"], 0)
        self.assertIsNone(state.read_check_cache("C1", "repo", "h2", "head"))
        self.assertIsNone(state.read_check_cache("C1", "other", "h", "head"))
        self.assertIsNone(state.read_check_cache("C1", "repo", "h", "other"))
        state.write_check_cache("C1", "repo", "h", 1, "head")
        self.assertIsNone(state.read_check_cache("C1", "repo", "h", "head"))
        self.assertTrue(os.path.isfile(state.check_cache_path("C1")))


if __name__ == "__main__":
    unittest.main()
