import json
import os
import threading
import unittest
from typing import Any
from unittest import mock

from agentkit.chain import state
from agentkit.gate import core, report
from agentkit.tests.test_gate import GateBase


class GateReportTest(GateBase):
    def test_report_pr_block_and_pipeline_transitions(self) -> None:
        body_file = os.path.join(self.dir, "pr-body.md")
        with open(body_file, "w", encoding="utf-8") as handle:
            handle.write("Intro body\nsecond line\n")
        repo = self.make_repo("report-repo", self.write_script("ok", "exit 0\n"))
        extra = {"GH_BODY_FILE": body_file, "GH_LOG": os.path.join(self.dir, "gh.log")}
        with self.patched_env(extra):
            rec = self.report_record(repo)
            report.report(rec)
            body = self.read_text(body_file)
            self.assertTrue(body.startswith("Intro body\nsecond line\n"))
            self.assertIn("Full gate: PENDING dddddddd bbbbbbbb ", body)
            self.assertEqual(body.count(report.BLOCK_START), 1)
            self.assertEqual(rec["pr"], "https://example.test/pr/1")
            self.assertIsNone(rec["report_error"])
            stage = self.stage_for("T1")
            self.assertEqual(stage["status"], "pending")
            self.assertEqual(stage["key"], "b" * 40)
            self.assertEqual(stage["log"], rec["log"])

            rec.update(state="running", started="2026-12-27T10:00:00+00:00")
            report.report(rec)
            body = self.read_text(body_file)
            self.assertIn("Full gate: RUNNING dddddddd bbbbbbbb ", body)
            self.assertEqual(body.count(report.BLOCK_START), 1)
            self.assertEqual(body.count("Intro body\nsecond line\n"), 1)
            stage = self.stage_for("T1")
            self.assertEqual(stage["status"], "running")
            self.assertEqual(stage["started"], "2026-12-27T10:00:00+00:00")
            self.assertIsNone(stage["reason"])

            rec.update(state="pass", ended="2026-12-27T10:01:00+00:00", duration=12.5)
            report.report(rec)
            body = self.read_text(body_file)
            self.assertIn("Full gate: GREEN dddddddd bbbbbbbb 2026-12-27T10:01:00+00:00 12.5s ", body)
            stage = self.stage_for("T1")
            self.assertEqual(stage["status"], "pass")
            self.assertEqual(stage["ended"], "2026-12-27T10:01:00+00:00")
            self.assertIsNone(stage["reason"])

            rec.update(
                state="fail",
                ended="2026-12-27T10:02:00+00:00",
                duration=4.0,
                failing=["suite-a", "tests/test_x.py::test_one"],
            )
            report.report(rec)
            body = self.read_text(body_file)
            self.assertIn("Full gate: RED dddddddd bbbbbbbb 2026-12-27T10:02:00+00:00 4.0s ", body)
            self.assertIn("\nsuite-a\ntests/test_x.py::test_one\n", body)
            self.assertEqual(body.count(report.BLOCK_START), 1)
            self.assertEqual(body.count("Intro body\nsecond line\n"), 1)
            stage = self.stage_for("T1")
            self.assertEqual(stage["status"], "fail")
            self.assertEqual(stage["reason"], "fail")

            rec.update(state="pass", ended="2026-12-27T10:03:00+00:00", duration=5.0, failing=[])
            report.report(rec)
            body = self.read_text(body_file)
            self.assertEqual(body.count(report.BLOCK_START), 1)
            self.assertNotIn("Full gate: RED", body)
            self.assertIn("Full gate: GREEN", body)
            self.assertEqual(self.stage_for("T1")["status"], "pass")

    def test_report_preserves_crlf_outside_block(self) -> None:
        repo = self.make_repo("report-crlf-repo", self.write_script("okcrlf", "exit 0\n"))
        body_file = os.path.join(self.dir, "pr-body-crlf.md")
        original = b"Intro\r\nsecond line\r\nthird\rodd\n"
        with open(body_file, "wb") as handle:
            handle.write(original)
        with self.patched_env({"GH_BODY_FILE": body_file}):
            rec = self.report_record(repo, ident="C1")
            report.report(rec)
            with open(body_file, "rb") as handle:
                first = handle.read()
            block = report.render_block(rec).encode()
            self.assertTrue(first.startswith(original + b"\n" + block))
            prefix = b"Head\r\nline\r"
            suffix = b"\r\ntail\rcrlf\r\n"
            with open(body_file, "wb") as handle:
                handle.write(prefix + block + suffix)
            rec.update(state="pass", ended="2026-12-27T10:05:00+00:00", duration=1.0)
            report.report(rec)
            with open(body_file, "rb") as handle:
                second = handle.read()
            self.assertEqual(second, prefix + report.render_block(rec).encode() + suffix)
            self.assertEqual(second.count(report.BLOCK_START.encode()), 1)

    def test_report_no_pr_and_forge_error(self) -> None:
        repo = self.make_repo("report-err-repo", self.write_script("ok2", "exit 0\n"))
        body_file = os.path.join(self.dir, "pr-body-err.md")
        with open(body_file, "w", encoding="utf-8") as handle:
            handle.write("Original body\n")
        with self.patched_env({"GH_BODY_FILE": body_file, "GH_NO_PR": "1"}):
            rec = self.report_record(repo, ident="N1")
            report.report(rec)
            self.assertEqual(rec["pr"], "none")
            self.assertIsNone(rec["report_error"])
            self.assertEqual(self.read_text(body_file), "Original body\n")
            self.assertEqual(self.stage_for("N1")["status"], "pending")
        with self.patched_env({"GH_BODY_FILE": body_file, "GH_ERR": "HTTP 401: Bad credentials"}):
            rec = self.report_record(repo, ident="E1", state_name="pass")
            rec["ended"] = "2026-12-27T10:04:00+00:00"
            rec["duration"] = 1.0
            report.report(rec)
            self.assertEqual(rec["state"], "pass")
            self.assertIn("401", str(rec["report_error"]))
            self.assertEqual(self.read_text(body_file), "Original body\n")
            self.assertEqual(self.stage_for("E1")["status"], "pass")

    def test_report_red_names_cap_internal_error_and_block_replace(self) -> None:
        names = [f"t{i}" for i in range(12)]
        rec: dict[str, Any] = {
            "state": "fail",
            "failing": names,
            "sha": "1234567890abcdef",
            "tree_key": "abcdef1234567890",
            "ended": "2026-12-27T10:00:00+00:00",
            "duration": 3.2,
            "log": "/tmp/gate.log",
        }
        block = report.render_block(rec)
        self.assertIn("Full gate: RED 12345678 abcdef12 2026-12-27T10:00:00+00:00 3.2s /tmp/gate.log", block)
        for name in names[:10]:
            self.assertIn("\n" + name + "\n", block)
        self.assertNotIn("\nt10\n", block)
        self.assertIn("... +2 more", block)
        rec.update(failing=[], error="boom")
        block = report.render_block(rec)
        self.assertIn("(no failing names: boom)", block)
        rec.update(state="died", failing=[], error="")
        block = report.render_block(rec)
        self.assertIn("Full gate: DIED", block)
        self.assertIn("(no failing names: died)", block)
        first = report.apply_block("top\n", block)
        self.assertEqual(first.count(report.BLOCK_START), 1)
        rec.update(state="pass", ended="2026-12-27T10:05:00+00:00", duration=1.0)
        second = report.apply_block(first, report.render_block(rec))
        self.assertTrue(second.startswith("top\n"))
        self.assertEqual(second.count(report.BLOCK_START), 1)
        self.assertIn("Full gate: GREEN", second)
        self.assertNotIn("Full gate: DIED", second)

    def test_report_pipeline_old_file_and_no_gate_unchanged(self) -> None:
        repo = self.make_repo("report-old-repo", self.write_script("ok3", "exit 0\n"))
        old = {
            "id": "OLD",
            "state": "running",
            "fix_rounds": 0,
            "tree": None,
            "stages": [{"name": name, "status": "pass" if name == "code" else "pending"} for name in state.STAGES],
        }
        dead = {
            "id": "DEAD",
            "state": "running",
            "fix_rounds": 0,
            "tree": None,
            "stages": [{"name": name, "status": "running" if name == "code" else "pending"} for name in state.STAGES],
        }
        with self.patched_env({"GH_BODY_FILE": os.path.join(self.dir, "unused.md"), "GH_NO_PR": "1"}):
            self.write_pipeline("OLD", old)
            self.assertNotIn(state.FULL_GATE_STAGE, [s["name"] for s in self.stages_of("OLD")])
            state.update_stage("OLD", "verify", status="pass")
            self.assertNotIn(state.FULL_GATE_STAGE, [s["name"] for s in self.stages_of("OLD")])
            rec = self.report_record(repo, ident="OLD")
            report.report(rec)
            stages = {s["name"]: s for s in self.stages_of("OLD")}
            self.assertEqual(stages["code"]["status"], "pass")
            self.assertEqual(stages["verify"]["status"], "pass")
            self.assertEqual(stages[state.FULL_GATE_STAGE]["status"], "pending")
            self.write_pipeline("DEAD", dead)
            self.assertEqual(state.running_stage("DEAD"), "code")
            message = state.mark_dead("DEAD")
            self.assertIn("code", str(message))
            self.assertNotIn(state.FULL_GATE_STAGE, [s["name"] for s in self.stages_of("DEAD")])
            self.assertEqual(self.stages_of("DEAD")[0]["status"], "fail")

    def test_queued_jobs_show_pending_while_another_job_runs(self) -> None:
        body_dir = os.path.join(self.dir, "pr-bodies")
        os.makedirs(body_dir, exist_ok=True)
        for ident in ("Q1", "Q2", "Q3"):
            with open(os.path.join(body_dir, f"task_{ident}.md"), "w", encoding="utf-8") as handle:
                handle.write(f"PR body for {ident}\n")
        started = os.path.join(self.dir, "q1.started")
        release = os.path.join(self.dir, "q1.release")
        script1 = self.write_script(
            "q1",
            f": > '{started}'\nwhile [ ! -e '{release}' ]; do sleep 0.02; done\nexit 0\n",
        )
        repo1 = self.make_repo("q1-repo", script1)
        repo2 = self.make_repo("q2-repo", self.write_script("q2", "exit 0\n"))
        repo3 = self.make_repo("q3-repo", self.write_script("q3", "exit 0\n"))
        self.env["GH_BODY_DIR"] = body_dir
        try:
            r1 = self.gate(repo1, "Q1")
            self.assertEqual(r1.returncode, 0, r1.stderr)
            k1 = self.key8(r1.stdout)
            self.addCleanup(self.cleanup_record, k1)
            self.wait_until(lambda: os.path.exists(started))
            self.wait_until(lambda: "Full gate: RUNNING" in self.read_text(os.path.join(body_dir, "task_Q1.md")))

            r2 = self.gate(repo2, "Q2")
            r3 = self.gate(repo3, "Q3")
            self.assertEqual(r2.returncode, 0, r2.stderr)
            self.assertEqual(r3.returncode, 0, r3.stderr)
            k2 = self.key8(r2.stdout)
            k3 = self.key8(r3.stdout)
            self.addCleanup(self.cleanup_record, k2)
            self.addCleanup(self.cleanup_record, k3)

            body2 = os.path.join(body_dir, "task_Q2.md")
            body3 = os.path.join(body_dir, "task_Q3.md")
            self.wait_until(
                lambda: (
                    "Full gate: PENDING" in self.read_text(body2)
                    and "Full gate: PENDING" in self.read_text(body3)
                    and (self.record_for(k2) or {}).get("pr") == "https://example.test/pr/Q2"
                    and (self.record_for(k3) or {}).get("pr") == "https://example.test/pr/Q3"
                )
            )
            rec1 = self.record_for(k1)
            rec2 = self.record_for(k2)
            rec3 = self.record_for(k3)
            assert rec1 is not None and rec2 is not None and rec3 is not None
            self.assertEqual(rec1["state"], "running")
            self.assertEqual(rec2["state"], "queued")
            self.assertEqual(rec3["state"], "queued")
            self.assertEqual(self.stage_for("Q2")["status"], "pending")
            self.assertEqual(self.stage_for("Q3")["status"], "pending")
        finally:
            with open(release, "w", encoding="utf-8"):
                pass

        for key, ident in ((k1, "Q1"), (k2, "Q2"), (k3, "Q3")):
            done = self.wait_state(key, {"pass"})
            self.assertEqual(done["state"], "pass")
            body_path = os.path.join(body_dir, f"task_{ident}.md")

            def _is_green(path: str = body_path) -> bool:
                return "Full gate: GREEN" in self.read_text(path)

            self.wait_until(_is_green)
            text = self.read_text(body_path)
            self.assertIn("Full gate: GREEN", text)
            self.assertEqual(text.count(report.BLOCK_START), 1)

    def test_report_writeback_preserves_state_change_between_read_and_write(self) -> None:
        repo = self.make_repo("race-repo", self.write_script("race", "exit 0\n"))
        with self.patched_env():
            rec = self.report_record(repo, ident="RC1", state_name="queued")
            key = str(rec["key"])
            core.write_record(key, rec)

            def update_during_report(snap: dict[str, Any]) -> dict[str, Any]:
                newer = dict(rec)
                newer.update(state="running", pid=os.getpid(), started="2026-12-27T11:00:00+00:00")
                core.write_record(key, newer)
                snap["pr"] = "https://example.test/pr/stale"
                snap["report_error"] = "stale"
                return snap

            with mock.patch.object(report, "report", side_effect=update_during_report):
                core.report_record(key, rec)
            after_report = core.read_record(key)
            assert after_report is not None
            self.assertEqual(after_report["state"], "running")
            self.assertIsNone(after_report["pr"])
            self.assertIsNone(after_report["report_error"])

            rec2 = self.report_record(repo, ident="RC2", state_name="queued")
            key2 = "e" * 40
            rec2["key"] = key2
            core.write_record(key2, rec2)
            newer2 = dict(rec2)
            newer2.update(state="running", pid=os.getpid(), started="2026-12-27T11:05:00+00:00")

            in_writeback = False
            in_read = threading.Event()
            writer_done = threading.Event()
            real_load = json.load

            def mark_pr(snap: dict[str, Any]) -> dict[str, Any]:
                nonlocal in_writeback
                snap["pr"] = "https://example.test/pr/RC2"
                snap["report_error"] = None
                in_writeback = True
                return snap

            def slow_load(fp: Any, *args: Any, **kwargs: Any) -> Any:
                result: Any = real_load(fp, *args, **kwargs)
                if in_writeback and not in_read.is_set():
                    in_read.set()
                    writer_done.wait(timeout=0.15)
                return result

            def concurrent_writer() -> None:
                in_read.wait(timeout=5.0)
                core.write_record(key2, newer2)
                writer_done.set()

            writer = threading.Thread(target=concurrent_writer)
            writer.start()
            try:
                with (
                    mock.patch.object(report, "report", side_effect=mark_pr),
                    mock.patch.object(json, "load", side_effect=slow_load),
                ):
                    core.report_record(key2, rec2)
            finally:
                writer.join(timeout=10.0)
            self.assertFalse(writer.is_alive())
            final = core.read_record(key2)
            assert final is not None
            self.assertEqual(final["state"], "running")
            self.assertEqual(final["started"], "2026-12-27T11:05:00+00:00")


if __name__ == "__main__":
    unittest.main()
