"""Compatibility and golden tests for the single chain state source."""

from __future__ import annotations

import contextlib
import datetime
import io
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from re import search
from typing import Any, cast
from unittest import mock

from agentkit.chain import report, timings
from agentkit.cli import check_detach
from agentkit.cli import pipeline as pipeline_cli
from agentkit.shared import chain_state, release_pins
from agentkit.tests.chain.state_source_fixture import GOLDENS, LIB, ROOT, ChainStateDirsMixin, chain_registry

CODE_STAGE = chain_state.CODE_STAGE
CODER_EXIT = chain_state.CODER_EXIT_FIELD
DONE = chain_state.DONE
FLAKY_FILE = chain_state.FLAKY_FILE
HELD = chain_state.HELD
JSON_SUFFIX = chain_state.JSON_SUFFIX
NAME_FIELD = chain_state.NAME_FIELD
PHASE_FIELD = chain_state.PHASE_FIELD
PIPELINE_SUFFIX = chain_state.PIPELINE_SUFFIX
READY = chain_state.READY
RUNNING = chain_state.RUNNING
RUNS_DIR_ENV = chain_state.RUNS_DIR_ENV
SKIPPED = chain_state.SKIPPED
STAGES_FIELD = chain_state.STAGES_FIELD
STATE_FIELD = chain_state.STATE_FIELD
STATUS_FIELD = chain_state.STATUS_FIELD
TEST_VERDICT_FIELD = chain_state.TEST_VERDICT_FIELD
TEXT_ENCODING = chain_state.TEXT_ENCODING
VERDICT_FIELD = chain_state.VERDICT_FIELD


def _review_attempt(verdict: str) -> dict[str, Any]:
    return {
        "reviewer": "deepseek",
        "effort": "low",
        "start": "2026-12-30T10:00:00+00:00",
        "end": "2026-12-30T10:01:00+00:00",
        "elapsed": 60,
        "end_reason": VERDICT_FIELD,
        VERDICT_FIELD: verdict,
        "archive": None,
    }


class LegacyRegistryCompatibilityTest(ChainStateDirsMixin):
    """Readers keep legacy registry values and prefer a valid pipeline record."""

    def setUp(self) -> None:
        super().setUp()
        for patcher in (
            mock.patch.object(chain_registry, "DIRECTORY", self.chains),
            mock.patch.dict(os.environ, {RUNS_DIR_ENV: self.runs}),
        ):
            patcher.start()
            self.addCleanup(patcher.stop)

    def _run_wait(self, ident: str) -> tuple[int, str]:
        stdout = io.StringIO()
        with (
            mock.patch.dict(os.environ, {"AGENT_CHAIN_WAIT_REGISTER_SECONDS": "0"}),
            contextlib.redirect_stdout(stdout),
        ):
            code = chain_registry.wait([ident])
        return code, stdout.getvalue()

    def test_legacy_fixture_reads_without_pipeline(self) -> None:
        record, path = self.write_legacy()
        self.assertEqual(chain_registry.read(path, check_live=False), record)
        self.assertEqual(cast(Any, check_detach)._chain_state(record["id"]), record[STATE_FIELD])
        code, output = self._run_wait(record["id"])
        self.assertEqual(code, 6)
        self.assertIn(record["id"] + " " + record[STATE_FIELD], output)

    def test_valid_pipeline_wins_and_bad_pipeline_falls_back(self) -> None:
        record, path = self.write_legacy()
        expected = "READY (2 fix rounds)"
        self.write_pipeline(record["id"], self.pipeline_payload(record["id"], expected))
        projected = chain_registry.read(path, check_live=False)
        assert projected is not None
        self.assertEqual(projected[STATE_FIELD], expected)
        self.assertEqual(projected[PHASE_FIELD], record[PHASE_FIELD])
        self.assertEqual(cast(Any, check_detach)._chain_state(record["id"]), expected)
        code, output = self._run_wait(record["id"])
        self.assertEqual(code, 0)
        self.assertIn(f"{record['id']} {expected}", output)
        for malformed in ("{bad", json.dumps(self.pipeline_payload(record["id"], stages=[])), "[]", "null"):
            self.write_pipeline(record["id"], malformed)
            fallback = chain_registry.read(path, check_live=False)
            assert fallback is not None
            self.assertEqual(fallback[STATE_FIELD], record[STATE_FIELD], malformed)
            self.assertEqual(cast(Any, check_detach)._chain_state(record["id"]), record[STATE_FIELD])

    def test_dead_chain_reports_pipeline_stage_and_persists_source(self) -> None:
        ident = "DEAD-CHAIN"
        expected = "NEEDS-PM: chain died in code"
        record = dict(
            id=ident,
            root=self.temporary.name,
            pid=99999999,
            pid_start="fixture-start",
            **{STATE_FIELD: RUNNING},
        )
        path = os.path.join(self.chains, ident + JSON_SUFFIX)
        Path(path).write_text(json.dumps(record), encoding=TEXT_ENCODING)
        self.write_pipeline(ident, self.pipeline_payload(ident, RUNNING, [self.stage_record(CODE_STAGE, RUNNING)]))
        read_record = chain_registry.read(path, persist_dead=True)
        assert read_record is not None
        self.assertEqual(read_record[STATE_FIELD], expected)
        raw = json.loads(Path(path).read_text(encoding=TEXT_ENCODING))
        self.assertEqual(raw[STATE_FIELD], DONE)
        pipeline = json.loads(Path(self.chains, ident + PIPELINE_SUFFIX).read_text(encoding=TEXT_ENCODING))
        self.assertEqual(pipeline[STATE_FIELD], expected)
        self.assertEqual(pipeline["reason"], expected)
        code_record = next(stage for stage in pipeline[STAGES_FIELD] if stage[NAME_FIELD] == CODE_STAGE)
        self.assertEqual((code_record[STATUS_FIELD], code_record["edge"]), ("fail", "chain-died"))

    def test_release_pins_use_pipeline_precedence(self) -> None:
        record, path = self.write_legacy()
        record["release"] = "legacy-release"
        Path(path).write_text(json.dumps(record), encoding=TEXT_ENCODING)
        self.assertEqual(release_pins.live_releases(self.runs), set())
        self.write_pipeline(record["id"], self.pipeline_payload(record["id"], RUNNING))
        self.assertEqual(release_pins.live_releases(self.runs), {"legacy-release"})
        running = dict(record, id="LIVE-LEGACY", **{STATE_FIELD: RUNNING})
        Path(self.chains, "LIVE-LEGACY" + JSON_SUFFIX).write_text(json.dumps(running), encoding=TEXT_ENCODING)
        self.assertIn("legacy-release", release_pins.live_releases(self.runs))
        self.write_pipeline(record["id"], self.pipeline_payload(record["id"], READY))

    def test_live_held_pipeline_projects_to_running(self) -> None:
        ident = "LIVE-HELD"
        pid_start = chain_registry.process_start(os.getpid())
        self.write_legacy(
            ident,
            **{STATE_FIELD: RUNNING},
            pid=os.getpid(),
            pid_start=pid_start,
            root=self.repo,
            logs_root=self.repo,
        )
        self.write_pipeline(
            ident,
            self.pipeline_payload(ident, HELD, [self.stage_record(CODE_STAGE, HELD, question="Need input?")]),
        )
        path = os.path.join(self.chains, ident + JSON_SUFFIX)
        projected = chain_registry.read(path, check_live=False)
        assert projected is not None
        self.assertEqual(projected[STATE_FIELD], RUNNING)
        stdout = io.StringIO()
        with (
            mock.patch.dict(os.environ, {"AGENT_CHAIN_WAIT_REGISTER_SECONDS": "0"}),
            contextlib.redirect_stdout(stdout),
        ):
            code = chain_registry.wait([ident])
        self.assertEqual(code, 4)
        self.assertIn(ident + " " + RUNNING, stdout.getvalue())
        self.assertIn("question: Need input?", stdout.getvalue())
        env = os.environ.copy()
        env[RUNS_DIR_ENV] = self.runs
        env["AGENT_KIT_PYTHON"] = sys.executable
        result = subprocess.run(
            [str(ROOT / "bin" / "agent-chain"), "--rerun", ident, "--from", CODE_STAGE],
            cwd=self.repo,
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
            check=False,
        )
        self.assertEqual(result.returncode, 2, result.stderr)
        self.assertIn(ident + " is still running", result.stderr)

    def test_finished_held_not_live_for_admission_and_stop(self) -> None:
        ident = "DONE-HELD"
        self.write_legacy(
            ident,
            **{STATE_FIELD: DONE},
            pid=12345,
            pid_start="fixture-start",
            repo=self.repo,
            root=self.repo,
            logs_root=self.repo,
            pool="codex",
        )
        self.write_pipeline(ident, self.pipeline_payload(ident, "HELD: worker question"))
        self.assertNotIn(ident, [r["id"] for r in chain_registry.live_records()])
        kills: list[tuple[int, int]] = []

        def record_kill(pid: int, sig: int) -> None:
            kills.append((pid, sig))

        with (
            mock.patch.object(chain_registry, "process_start", return_value="fixture-start"),
            mock.patch.object(chain_registry.os, "kill", side_effect=record_kill),
            mock.patch.object(chain_registry.subprocess, "check_output", return_value=""),
        ):
            self.assertEqual(chain_registry.stop([ident]), 0)
        self.assertEqual(kills, [])
        brief = Path(self.repo, "new-brief.md")
        brief.write_text("# Brief\nOwns: `src/**`\n", encoding=TEXT_ENCODING)
        args = ["NEW-CHAIN", self.repo, self.repo, str(os.getpid()), "", str(brief), "1"]
        stdout, stderr = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(stdout), contextlib.redirect_stderr(stderr):
            code = chain_registry.admit(args)
        self.assertEqual(code, 0, stderr.getvalue())

    def test_finish_writes_lifecycle_not_outcome_state(self) -> None:
        ident = "FINISHED"
        record = dict(id=ident, root=self.temporary.name, **{STATE_FIELD: RUNNING, PHASE_FIELD: "check"})
        path = os.path.join(self.chains, ident + JSON_SUFFIX)
        Path(path).write_text(json.dumps(record), encoding=TEXT_ENCODING)
        self.write_pipeline(ident, self.pipeline_payload(ident, "NEEDS-PM: verify failed: true"))
        self.assertEqual(chain_registry.main(["finish", ident]), 0)
        raw = json.loads(Path(path).read_text(encoding=TEXT_ENCODING))
        self.assertEqual((raw[STATE_FIELD], raw[PHASE_FIELD]), (DONE, DONE))
        projected = chain_registry.read(path, check_live=False)
        assert projected is not None
        self.assertEqual(projected[STATE_FIELD], "NEEDS-PM: verify failed: true")


class PipelineWriteFailureTest(unittest.TestCase):
    """Failed state/reason pipeline writes report the ID and operation and fail."""

    def test_stage_and_top_write_failures_are_reported(self) -> None:
        for command, argv, target, operation in (
            ("stage", ["stage", "WRITE-FAIL", CODE_STAGE, RUNNING, "--state", RUNNING], "update_stage", "stage"),
            ("top", ["top", "WRITE-FAIL", "--state", READY, "--reason", "__NULL__"], "update_top", "top"),
        ):
            stderr = io.StringIO()
            with (
                mock.patch.object(pipeline_cli, target, side_effect=OSError("disk full")),
                contextlib.redirect_stderr(stderr),
            ):
                code = pipeline_cli.main(argv)
            self.assertEqual(code, 1, command)
            message = stderr.getvalue()
            self.assertIn("WRITE-FAIL", message)
            self.assertIn(operation, message)
            self.assertIn("disk full", message)


class ChainReportGoldenTest(unittest.TestCase):
    """chain.md renders from the pipeline record byte-identically for three states."""

    def setUp(self) -> None:
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.base = Path(self.temporary.name)

    def _artifact_files(self, scenario: str) -> dict[str, Any]:
        if scenario == "ready":
            return {
                STATE_FIELD: f"{READY} (1 fix round)",
                VERDICT_FIELD: "PASS",
                TEST_VERDICT_FIELD: SKIPPED,
                "review_cmd": "agent-deepseek GOLD-review",
                CODER_EXIT: "0",
                FLAKY_FILE: "",
                "log": "Verify PASS: true\n",
                "findings": "",
                "review_out": "VERDICT: PASS\n",
                "attempts": [_review_attempt("PASS")],
                "review_levels": [],
            }
        if scenario == "needs-pm":
            return {
                STATE_FIELD: "NEEDS-PM: design finding",
                VERDICT_FIELD: "FIX",
                TEST_VERDICT_FIELD: SKIPPED,
                "review_cmd": "agent-deepseek GOLD-review",
                CODER_EXIT: "0",
                FLAKY_FILE: "test/a.sh\ntest/b.sh\n",
                "log": "Verify PASS: true\n",
                "findings": "src/a.py:1 — BLOCK: fix it\n",
                "review_out": "DESIGN: decide\nVERDICT: FIX\n",
                "attempts": [_review_attempt("FIX")],
                "review_levels": [
                    "BLOCK\t0\tsrc/a.py:1 — BLOCK: fix it",
                    "SHOULD\t0\tsrc/b.py:2 — SHOULD: tidy",
                ],
            }
        return {
            STATE_FIELD: HELD,
            VERDICT_FIELD: chain_state.NONE_VALUE,
            TEST_VERDICT_FIELD: "",
            "review_cmd": "none",
            CODER_EXIT: "not-run",
            FLAKY_FILE: "",
            "log": "",
            "findings": "",
            "review_out": None,
            "attempts": [],
            "review_levels": [],
        }

    def _render(self, scenario: str, golden_name: str) -> None:
        artifacts = self._artifact_files(scenario)
        repo = self.base / scenario / "repo"
        logs = repo / "build" / "logs"
        logs.mkdir(parents=True)
        chains = self.base / scenario / "runs" / "chains"
        chains.mkdir(parents=True)
        private = self.base / scenario / "private"
        private.mkdir(parents=True)
        review_levels = self.base / scenario / "rl"
        review_levels.mkdir(parents=True)
        (logs / "GOLD.chain.log").write_text(artifacts["log"], encoding=TEXT_ENCODING)
        (logs / "GOLD.chain-findings.txt").write_text(artifacts["findings"], encoding=TEXT_ENCODING)
        if artifacts["review_out"] is not None:
            (logs / "GOLD-review.out").write_text(artifacts["review_out"], encoding=TEXT_ENCODING)
        (private / FLAKY_FILE).write_text(artifacts[FLAKY_FILE], encoding=TEXT_ENCODING)
        (private / "quality-findings").write_text("", encoding=TEXT_ENCODING)
        if artifacts["review_levels"]:
            (review_levels / "rl.seen").write_text("\n".join(artifacts["review_levels"]) + "\n", encoding=TEXT_ENCODING)
        timing_rows = [
            {
                "stage": CODE_STAGE,
                "start": "2026-12-30T10:00:00+00:00",
                "end": "2026-12-30T10:00:10+00:00",
                "seconds": 10.0,
                "note": "pass",
            },
            {
                "stage": "verify",
                "start": "2026-12-30T10:00:11+00:00",
                "end": "2026-12-30T10:00:15+00:00",
                "seconds": 4.0,
                "note": "pass",
            },
        ]
        registry_record = {
            "id": "GOLD",
            "root": str(repo),
            "logs_root": str(repo),
            "started": "2026-12-30T09:59:00+00:00",
            STATE_FIELD: DONE,
            PHASE_FIELD: DONE,
            "ended": "2026-12-30T10:00:20+00:00",
            "review_attempts": artifacts["attempts"],
            "timings": timing_rows,
        }
        (chains / f"GOLD{JSON_SUFFIX}").write_text(json.dumps(registry_record), encoding=TEXT_ENCODING)
        pipeline_record: dict[str, Any] = dict(id="GOLD", **{STATE_FIELD: artifacts[STATE_FIELD]})
        pipeline_record[STAGES_FIELD] = []
        pipeline_record["reason"] = None
        (chains / f"GOLD{PIPELINE_SUFFIX}").write_text(json.dumps(pipeline_record), encoding=TEXT_ENCODING)
        context = {
            "ident": "GOLD",
            "logs_directory": str(logs),
            "private_directory": str(private),
            "review_levels_directory": str(review_levels),
            "fix_stat": "",
            "coder_cmd": "agent-agy GOLD prompt ",
            CODER_EXIT: artifacts[CODER_EXIT],
            "reviewer_cmd": artifacts["review_cmd"],
            VERDICT_FIELD: artifacts[VERDICT_FIELD],
            "rebase_note": "",
            "no_review": False,
            TEST_VERDICT_FIELD: artifacts[TEST_VERDICT_FIELD],
            "test_cmd": "none",
            "test_error": "",
            "plan_test_skip_edge": "size-S",
            "tester_added": "",
            "quality_enabled": False,
            "quality_verdict": "",
            "quality_skip_edge": "",
            "quality_diff": "0",
            "lib_directory": str(LIB),
        }
        golden = (GOLDENS / golden_name).read_text(encoding=TEXT_ENCODING)
        match = search(r"Total wall time: [^\n]+ -> ([^)]+)\)", golden)
        assert match is not None
        captured_now = datetime.datetime.fromisoformat(match.group(1))
        with mock.patch.object(timings, "now_utc", return_value=captured_now):
            rendered = report.render_chain_md(pipeline_record, context, str(chains), str(LIB))
        self.assertEqual(rendered, golden)

    def test_ready_golden(self) -> None:
        self._render("ready", "chain-ready.md")

    def test_needs_pm_golden(self) -> None:
        self._render("needs-pm", "chain-needs-pm.md")

    def test_held_golden(self) -> None:
        self._render(HELD, "chain-held.md")


if __name__ == "__main__":
    unittest.main()
