import json
import os
import subprocess
import threading
import unittest
from typing import Any
from unittest import mock

from agentkit.chain import state
from agentkit.gate import core, report, worker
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
            self.assertIn("Full gate: PENDING dddddddd ffffffff ", body)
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
            self.assertIn("Full gate: RUNNING dddddddd ffffffff ", body)
            self.assertEqual(body.count(report.BLOCK_START), 1)
            self.assertEqual(body.count("Intro body\nsecond line\n"), 1)
            stage = self.stage_for("T1")
            self.assertEqual(stage["status"], "running")
            self.assertEqual(stage["started"], "2026-12-27T10:00:00+00:00")
            self.assertIsNone(stage["reason"])

            rec.update(state="pass", ended="2026-12-27T10:01:00+00:00", duration=12.5)
            report.report(rec)
            body = self.read_text(body_file)
            self.assertIn("Full gate: GREEN dddddddd ffffffff 2026-12-27T10:01:00+00:00 12.5s ", body)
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
            self.assertIn("Full gate: RED dddddddd ffffffff 2026-12-27T10:02:00+00:00 4.0s ", body)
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
            "tree": "fedcba9876543210",
            "tree_key": "abcdef1234567890",
            "ended": "2026-12-27T10:00:00+00:00",
            "duration": 3.2,
            "log": "/tmp/gate.log",
        }
        block = report.render_block(rec)
        self.assertIn("Full gate: RED 12345678 fedcba98 2026-12-27T10:00:00+00:00 3.2s /tmp/gate.log", block)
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

    def test_two_reporters_same_pr_are_serialized(self) -> None:
        """Concurrent PR reporters serialize read-check-edit so the newer block wins."""
        body_file = os.path.join(self.dir, "pr-body-race.md")
        with open(body_file, "w", encoding="utf-8") as handle:
            handle.write("Race PR body\n")
        repo = self.make_repo("pr-race-repo", self.write_script("prrace", "exit 0\n"))
        with self.patched_env({"GH_BODY_FILE": body_file}):
            older = self.report_record(repo, ident="PRR1", state_name="pass")
            older.update(sha="1" * 40, tree="2" * 40, ended="2026-12-27T10:00:00+00:00", duration=1.0)
            newer = self.report_record(repo, ident="PRR1", state_name="pass")
            newer.update(sha="3" * 40, tree="4" * 40, ended="2026-12-27T11:00:00+00:00", duration=2.0)
            real_read = report.read_pr_body
            real_locked = report.locked
            older_read = threading.Event()
            release_older = threading.Event()
            lock_waiter = threading.Event()
            lock_calls: list[str] = []
            read_calls = 0

            def paused_read(cwd: str, branch: str) -> str | None:
                nonlocal read_calls
                result = real_read(cwd, branch)
                read_calls += 1
                if read_calls == 1:
                    older_read.set()
                    release_older.wait(timeout=5.0)
                return result

            def tracking_locked(path: str, **kwargs: Any) -> Any:
                lock_calls.append(path)
                if len(lock_calls) == 2:
                    lock_waiter.set()
                return real_locked(path, **kwargs)

            errors: list[Exception] = []

            def run_recorder(rec: dict[str, Any]) -> None:
                try:
                    report.report(rec)
                except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as exc:
                    errors.append(exc)

            with (
                mock.patch.object(report, "read_pr_body", side_effect=paused_read),
                mock.patch.object(report, "locked", side_effect=tracking_locked),
            ):
                older_thread = threading.Thread(target=run_recorder, args=(older,))
                older_thread.start()
                self.assertTrue(older_read.wait(timeout=5.0))
                newer_thread = threading.Thread(target=run_recorder, args=(newer,))
                newer_thread.start()
                self.assertTrue(lock_waiter.wait(timeout=5.0))
                self.assertTrue(newer_thread.is_alive())
                release_older.set()
                older_thread.join(timeout=10.0)
                newer_thread.join(timeout=10.0)
            self.assertFalse(older_thread.is_alive())
            self.assertFalse(newer_thread.is_alive())
            self.assertEqual(errors, [])
            body = self.read_text(body_file)
            self.assertIn("Full gate: GREEN 33333333 44444444 ", body)
            self.assertNotIn("Full gate: GREEN 11111111 22222222 ", body)
            self.assertEqual(body.count(report.BLOCK_START), 1)

    def _commit_file(self, repo: str, name: str, content: str) -> tuple[str, str]:
        with open(os.path.join(repo, name), "w", encoding="utf-8") as handle:
            handle.write(content)
        subprocess.run(["git", "-C", repo, "add", name], check=True)
        subprocess.run(["git", "-C", repo, "commit", "-qm", f"update {name}"], check=True)
        sha = subprocess.run(
            ["git", "-C", repo, "rev-parse", "HEAD"], check=True, capture_output=True, text=True
        ).stdout.strip()
        tree = subprocess.run(
            ["git", "-C", repo, "rev-parse", "HEAD^{tree}"], check=True, capture_output=True, text=True
        ).stdout.strip()
        return sha, tree

    def test_newest_job_wins_pr_and_pipeline_when_older_finishes_late(self) -> None:
        """Newer jobs keep PR and pipeline state when an older job finishes late."""
        body_file = os.path.join(self.dir, "pr-body-order.md")
        with open(body_file, "w", encoding="utf-8") as handle:
            handle.write("Order PR body\n")
        repo = self.make_repo("order-repo", self.write_script("ord", "exit 0\n"))
        sha1, tree1 = self._commit_file(repo, "f.txt", "v1\n")
        extra = {"GH_BODY_FILE": body_file}
        with self.patched_env(extra), mock.patch.object(core, "spawn_worker_if_needed"):
            code1, line1 = core.enqueue("ORD1", False, repo)
            self.assertEqual(code1, 0)
            rec1 = self.record_for(self.key8(line1))
            assert rec1 is not None
            key1 = str(rec1["key"])
            claimed1 = worker.claim(rec1)
            assert claimed1 is not None
            self.assertIn(f"Full gate: RUNNING {sha1[:8]} {tree1[:8]} ", self.read_text(body_file))

            sha2, tree2 = self._commit_file(repo, "f.txt", "v2\n")
            code2, line2 = core.enqueue("ORD1", False, repo)
            self.assertEqual(code2, 0)
            rec2 = self.record_for(self.key8(line2))
            assert rec2 is not None
            key2 = str(rec2["key"])
            self.assertNotEqual(key1, key2)
            self.assertEqual(self.stage_for("ORD1")["status"], "pending")
            self.assertEqual(self.stage_for("ORD1")["key"], key2)
            core.report_record(key2, rec2)
            self.assertIn(f"Full gate: PENDING {sha2[:8]} {tree2[:8]} ", self.read_text(body_file))

            worker.finish(claimed1, worker.Attempt(False, 1, 0.0), 1.0)
            saved1 = core.read_record(key1)
            assert saved1 is not None
            self.assertEqual(saved1["state"], "fail")
            self.assertEqual(saved1["exit_code"], 1)
            self.assertIn(f"Full gate: PENDING {sha2[:8]} {tree2[:8]} ", self.read_text(body_file))
            self.assertEqual(self.stage_for("ORD1")["status"], "pending")
            self.assertEqual(self.stage_for("ORD1")["key"], key2)

            claimed2 = worker.claim(rec2)
            assert claimed2 is not None
            worker.finish(claimed2, worker.Attempt(False, 0, 0.0), 1.0)
            self.assertIn(f"Full gate: GREEN {sha2[:8]} {tree2[:8]} ", self.read_text(body_file))
            self.assertEqual(self.stage_for("ORD1")["status"], "pass")
            self.assertEqual(self.stage_for("ORD1")["key"], key2)

            core.report_record(key1, saved1)
            self.assertIn(f"Full gate: GREEN {sha2[:8]} {tree2[:8]} ", self.read_text(body_file))
            self.assertEqual(self.stage_for("ORD1")["status"], "pass")
            self.assertEqual(self.stage_for("ORD1")["key"], key2)

            sha3, tree3 = self._commit_file(repo, "f.txt", "v3\n")
            code3, line3 = core.enqueue("ORD1", False, repo)
            self.assertEqual(code3, 0)
            rec3 = self.record_for(self.key8(line3))
            assert rec3 is not None
            key3 = str(rec3["key"])
            claimed3 = worker.claim(rec3)
            assert claimed3 is not None

            in_read = threading.Event()
            release_read = threading.Event()
            real_read = report.read_pr_body

            def blocking_read(cwd: str, branch: str) -> str | None:
                result = real_read(cwd, branch)
                if not in_read.is_set():
                    in_read.set()
                    release_read.wait(timeout=5.0)
                return result

            with mock.patch.object(report, "read_pr_body", side_effect=blocking_read):
                fin = threading.Thread(target=worker.finish, args=(claimed3, worker.Attempt(False, 0, 0.0), 0.5))
                fin.start()
                self.assertTrue(in_read.wait(timeout=5.0))
                sha4, tree4 = self._commit_file(repo, "f.txt", "v4\n")
                code4, line4 = core.enqueue("ORD1", False, repo)
                self.assertEqual(code4, 0)
                rec4 = self.record_for(self.key8(line4))
                assert rec4 is not None
                key4 = str(rec4["key"])
                release_read.set()
                fin.join(timeout=10.0)
            self.assertFalse(fin.is_alive())
            saved3 = core.read_record(key3)
            assert saved3 is not None
            self.assertEqual(saved3["state"], "pass")
            self.assertNotIn(f"Full gate: GREEN {sha3[:8]} {tree3[:8]} ", self.read_text(body_file))
            self.assertEqual(self.stage_for("ORD1")["status"], "pending")
            self.assertEqual(self.stage_for("ORD1")["key"], key4)
            core.report_record(key4, rec4)
            self.assertIn(f"Full gate: PENDING {sha4[:8]} {tree4[:8]} ", self.read_text(body_file))

    def test_enqueue_during_worker_shutdown_is_not_lost(self) -> None:
        """Jobs enqueued while the worker shuts down are still run."""
        repo1 = self.make_repo("shut-repo1", self.write_script("sh1", "exit 0\n"))
        repo2 = self.make_repo("shut-repo2", self.write_script("sh2", "exit 0\n"))
        repo3 = self.make_repo("shut-repo3", self.write_script("sh3", "exit 0\n"))
        with self.patched_env({"GH_NO_PR": "1"}), mock.patch.object(core, "spawn_worker_if_needed") as spawner:
            code1, line1 = core.enqueue("SH1", False, repo1)
            self.assertEqual(code1, 0)
            k1 = self.key8(line1)

            in_join = threading.Event()
            release_reporter = threading.Event()
            real_report_all = worker.report_all_pending
            paused_once = False

            def pause_during_shutdown(
                events: dict[tuple[str, object], threading.Event],
                lock: threading.Lock,
                stamps: dict[str, tuple[int, int, int]],
                stop: threading.Event | None = None,
            ) -> None:
                nonlocal paused_once
                real_report_all(events, lock, stamps, stop)
                if not paused_once and stop is not None:
                    paused_once = True
                    if stop.wait(timeout=5.0):
                        in_join.set()
                        release_reporter.wait(timeout=5.0)

            k2_box: list[str] = []
            k3_box: list[str] = []
            real_release = worker.release_worker_lock
            released_once = False

            def enqueue_before_unlock(lock_fd: int) -> None:
                nonlocal released_once
                if not released_once:
                    released_once = True
                    self.assertFalse(core.worker_lock_available())
                    code3, line3 = core.enqueue("SH3", False, repo3)
                    self.assertEqual(code3, 0)
                    k3_box.append(self.key8(line3))
                real_release(lock_fd)

            with (
                mock.patch.object(worker, "report_all_pending", side_effect=pause_during_shutdown),
                mock.patch.object(worker, "release_worker_lock", side_effect=enqueue_before_unlock),
            ):
                runner = threading.Thread(target=worker.worker_main)
                runner.start()
                self.assertTrue(in_join.wait(timeout=5.0))
                self.assertFalse(core.worker_lock_available())
                code2, line2 = core.enqueue("SH2", False, repo2)
                self.assertEqual(code2, 0)
                k2_box.append(self.key8(line2))
                release_reporter.set()
                runner.join(timeout=15.0)

            self.assertFalse(runner.is_alive())
            self.assertTrue(core.worker_lock_available())
            self.assertEqual(len(k2_box), 1)
            self.assertEqual(len(k3_box), 1)
            for key in (k1, k2_box[0], k3_box[0]):
                rec = self.record_for(key)
                assert rec is not None
                self.assertEqual(rec["state"], "pass", rec)
            self.assertEqual(spawner.call_count, 3)

    def test_pr_block_uses_git_tree_hash_prefix_not_check_key(self) -> None:
        """PR block uses the tree hash prefix rather than the check key."""
        body_file = os.path.join(self.dir, "pr-body-tree.md")
        with open(body_file, "w", encoding="utf-8") as handle:
            handle.write("Tree PR body\n")
        repo = self.make_repo("tree-repo", self.write_script("treeok", "exit 0\n"))
        expected_sha = subprocess.run(
            ["git", "-C", repo, "rev-parse", "HEAD"], check=True, capture_output=True, text=True
        ).stdout.strip()
        expected_tree = subprocess.run(
            ["git", "-C", repo, "rev-parse", "HEAD^{tree}"], check=True, capture_output=True, text=True
        ).stdout.strip()
        extra = {"GH_BODY_FILE": body_file}
        self.env.update(extra)
        lock = self.hold_worker_lock()
        try:
            result = self.gate(repo, "TH1")
        finally:
            os.close(lock)
        self.assertEqual(result.returncode, 0, result.stderr)
        key = self.key8(result.stdout)
        self.addCleanup(self.cleanup_record, key)
        with self.patched_env(extra):
            self.assertEqual(self.run_worker(), 0)
            rec = self.wait_state(key, {"pass"})
            self.assertEqual(rec["tree"], expected_tree)
            self.assertNotEqual(rec["tree"], rec["key"])
            self.assertNotEqual(rec["tree"], rec["sha"])
            body = self.read_text(body_file)
            self.assertIn(f"Full gate: GREEN {expected_sha[:8]} {expected_tree[:8]} ", body)
            self.assertNotIn(f"Full gate: GREEN {expected_sha[:8]} {str(rec['key'])[:8]} ", body)

            legacy = dict(rec)
            legacy.pop("tree", None)
            report.report(legacy)
            self.assertEqual(legacy.get("tree"), expected_tree)
            self.assertIn(f"Full gate: GREEN {expected_sha[:8]} {expected_tree[:8]} ", self.read_text(body_file))

    def test_gitlab_forge_reports_unsupported_once_visibly(self) -> None:
        """Unsupported forges report once and visibly."""
        gh_log = os.path.join(self.dir, "gh-gitlab.log")
        script = self.write_script("glok", "exit 0\n")
        repo = self.make_repo("gitlab-repo", script)
        config_path = os.path.join(repo, ".agent-kit.toml")
        with open(config_path, encoding="utf-8") as handle:
            text = handle.read().replace('forge = "github"', 'forge = "gitlab"')
        with open(config_path, "w", encoding="utf-8") as handle:
            handle.write(text)
        subprocess.run(["git", "-C", repo, "add", ".agent-kit.toml"], check=True)
        subprocess.run(["git", "-C", repo, "commit", "-qm", "gitlab forge"], check=True)
        self.env["GH_LOG"] = gh_log
        lock = self.hold_worker_lock()
        try:
            first = self.gate(repo, "GL1")
            second = self.gate(repo, "GL1")
        finally:
            os.close(lock)
        self.assertEqual(first.returncode, 0, first.stderr)
        key = self.key8(first.stdout)
        self.addCleanup(self.cleanup_record, key)
        self.assertIn("forge unsupported", first.stderr)
        self.assertEqual(second.returncode, 0, second.stderr)
        self.assertEqual(second.stdout.strip(), f"gate attached {key}")
        self.assertNotIn("forge unsupported", second.stderr)
        queued = self.record_for(key)
        assert queued is not None
        self.assertEqual(queued["pr"], "none")
        self.assertEqual(queued["report_error"], "forge unsupported")
        with self.patched_env({"GH_LOG": gh_log}):
            self.assertEqual(self.run_worker(), 0)
            done = self.wait_state(key, {"pass"})
            self.assertEqual(done["state"], "pass")
            self.assertEqual(done["pr"], "none")
            self.assertEqual(done["report_error"], "forge unsupported")
            self.assertFalse(os.path.exists(gh_log))
            self.assertEqual(self.stage_for("GL1")["status"], "pass")
            self.assertIn("forge unsupported", core.describe_gate(done))


if __name__ == "__main__":
    unittest.main()
