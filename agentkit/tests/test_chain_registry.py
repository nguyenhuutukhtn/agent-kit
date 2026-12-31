"""Unit tests for chain_registry liveness probing and dead-record persistence."""

from __future__ import annotations

import contextlib
import datetime
import importlib
import io
import json
import os
import shutil
import signal
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Any
from unittest import mock

LIB = Path(__file__).resolve().parents[2] / "lib"
if str(LIB) not in sys.path:
    sys.path.insert(0, str(LIB))
chain_registry = importlib.import_module("chain_registry")
chain_state = chain_registry.chain_state


class ChainRegistryLivenessTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.dir = os.path.join(self.tmp.name, "chains")
        os.makedirs(self.dir)
        directory = mock.patch.object(chain_registry, "DIRECTORY", self.dir)
        directory.start()
        self.addCleanup(directory.stop)
        self.real_start = chain_registry.process_start(os.getpid())
        self.assertTrue(self.real_start)

    def _write(self, ident: str, **fields: object) -> str:
        record: dict[str, object] = {
            "id": ident,
            "state": "running",
            "root": self.tmp.name,
            "logs_root": self.tmp.name,
            "pid": os.getpid(),
            "pid_start": self.real_start,
        }
        record.update(fields)
        path = os.path.join(self.dir, ident + ".json")
        with open(path, "w", encoding="utf-8") as f:
            json.dump(record, f)
        return path

    def _disk(self, path: str) -> dict[str, object]:
        with open(path, encoding="utf-8") as f:
            return json.load(f)

    def test_probe_error_leaves_record_unchanged_and_unpersisted(self) -> None:
        path = self._write("unknown", pid_start="stale-start")
        with open(path, "rb") as f:
            before = f.read()
        with (
            mock.patch.object(chain_registry, "process_start", side_effect=OSError("ps failed")),
            mock.patch.object(chain_registry, "write") as write,
        ):
            record = chain_registry.read(path, persist_dead=True)
        self.assertEqual(record["state"], "running")
        write.assert_not_called()
        with open(path, "rb") as f:
            self.assertEqual(f.read(), before)
        with (
            mock.patch.object(chain_registry.os, "kill", side_effect=PermissionError),
            mock.patch.object(chain_registry, "write") as write,
        ):
            record = chain_registry.read(path, persist_dead=True)
        self.assertEqual(record["state"], "running")
        write.assert_not_called()
        with open(path, "rb") as f:
            self.assertEqual(f.read(), before)

    def test_dead_pid_is_persisted_once(self) -> None:
        path = self._write("dead", pid=99999999, pid_start="old-start")
        with mock.patch.object(chain_registry, "write", wraps=chain_registry.write) as write:
            record = chain_registry.read(path)
            self.assertEqual(record["state"], "NEEDS-PM: chain died")
            self.assertEqual(self._disk(path)["state"], "running")
            write.assert_not_called()
            persisted = chain_registry.read(path, persist_dead=True)
            self.assertEqual(persisted["state"], "NEEDS-PM: chain died")
            self.assertEqual(self._disk(path)[chain_state.STATE_FIELD], chain_state.LIFECYCLE_DONE)
            pipeline = self._disk(os.path.join(self.dir, "dead.pipeline.json"))
            self.assertEqual(pipeline[chain_state.STATE_FIELD], chain_state.CHAIN_DIED)
            self.assertFalse(chain_registry.persist_dead("dead", path))
            self.assertEqual(write.call_count, 1)

    def test_reused_pid_is_dead(self) -> None:
        path = self._write("reused", pid=os.getpid(), pid_start="older-process")
        record = chain_registry.read(path)
        self.assertEqual(record["state"], "NEEDS-PM: chain died")
        self.assertTrue(chain_registry.persist_dead("reused", path))
        self.assertEqual(self._disk(path)[chain_state.STATE_FIELD], chain_state.LIFECYCLE_DONE)
        self.assertEqual(chain_registry.read(path, check_live=False)[chain_state.STATE_FIELD], chain_state.CHAIN_DIED)

    def test_concurrent_chain_write_wins_over_persist(self) -> None:
        path = self._write("race", pid=os.getpid(), pid_start="stale-start")
        real_probe = chain_registry.probe
        calls: list[int] = []

        def probe(pid: object, started: object) -> bool | None:
            if not calls:
                calls.append(1)
                updated: dict[str, object] = {
                    "id": "race",
                    "state": "running",
                    "root": self.tmp.name,
                    "logs_root": self.tmp.name,
                    "pid": os.getpid(),
                    "pid_start": self.real_start,
                    "phase": "review",
                }
                with open(path, "w", encoding="utf-8") as f:
                    json.dump(updated, f)
                return False
            return real_probe(pid, started)

        with mock.patch.object(chain_registry, "probe", side_effect=probe):
            chain_registry.read(path, persist_dead=True)
        disk = self._disk(path)
        self.assertEqual(disk["state"], "running")
        self.assertEqual(disk["phase"], "review")
        self.assertEqual(disk["pid_start"], self.real_start)


class ChainRegistryPolicyTest(unittest.TestCase):
    """In-process admission, wait, phase, stop and replaceable policy tests."""

    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.runs = os.path.join(self.tmp.name, "runs")
        self.dir = os.path.join(self.runs, "chains")
        os.makedirs(self.dir)
        for patcher in (
            mock.patch.object(chain_registry, "DIRECTORY", self.dir),
            mock.patch.dict(os.environ, {"AGENT_RUNS_DIR": self.runs}),
        ):
            patcher.start()
            self.addCleanup(patcher.stop)
        self.real_start = chain_registry.process_start(os.getpid())
        self.assertTrue(self.real_start)

    def _clear(self) -> None:
        shutil.rmtree(self.dir, ignore_errors=True)
        os.makedirs(self.dir, exist_ok=True)

    def _brief(self, name: str, owns: str) -> str:
        path = os.path.join(self.tmp.name, f"{name}.md")
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(f"# Brief\nOwns: `{owns}`\n\n## Goal\n")
        return path

    def _admit(
        self,
        ident: str,
        root: str,
        pool: str,
        brief_path: str,
        **options: Any,
    ) -> tuple[int, str, str]:
        maximum = int(options.get("maximum", 0))
        repo = str(options.get("repo", "/repo"))
        account = str(options.get("account", ""))
        extra_env: dict[str, str] | None = options.get("extra_env")
        args = [ident, repo, root, str(os.getpid()), pool, brief_path, str(maximum)]
        if account:
            args += [root, json.dumps([root]), "normal", "deepseek", account]
        stdout, stderr = io.StringIO(), io.StringIO()
        env = dict(extra_env or {})
        with (
            mock.patch.dict(os.environ, env),
            contextlib.redirect_stdout(stdout),
            contextlib.redirect_stderr(stderr),
        ):
            code = chain_registry.admit(args)
        return code, stdout.getvalue(), stderr.getvalue()

    def _state(self, ident: str, value: str, started: str | None = None, **extra: Any) -> str:
        path = os.path.join(self.dir, f"{ident}.json")
        record: dict[str, Any] = {
            "id": ident,
            "root": self.tmp.name,
            "logs_root": self.tmp.name,
            "state": value,
            "pid": os.getpid(),
            "pid_start": self.real_start,
        }
        if started is not None:
            record["started"] = started
        record.update(extra)
        with open(path, "w", encoding="utf-8") as handle:
            json.dump(record, handle)
        return path

    def _ago(self, seconds: int) -> str:
        return (datetime.datetime.now(datetime.UTC) - datetime.timedelta(seconds=seconds)).isoformat()

    def _run_wait(
        self,
        args: list[str],
        *,
        env: dict[str, str] | None = None,
        on_sleep: Any = None,
        monotonic_step: float = 0.0,
    ) -> tuple[int, str, str]:
        clock = [0.0]

        def fake_monotonic() -> float:
            return clock[0]

        def fake_sleep(seconds: float) -> None:
            clock[0] += monotonic_step or max(seconds, 0.1)
            if on_sleep is not None:
                on_sleep(clock[0])

        stdout, stderr = io.StringIO(), io.StringIO()
        merged_env = {"AGENT_CHAIN_WAIT_REGISTER_SECONDS": "1", "AGENT_CHAIN_WAIT_POLL_SECONDS": "0.1"}
        if env:
            merged_env.update(env)
        with (
            mock.patch.dict(os.environ, merged_env),
            mock.patch.object(chain_registry.time, "monotonic", side_effect=fake_monotonic),
            mock.patch.object(chain_registry.time, "sleep", side_effect=fake_sleep),
            contextlib.redirect_stdout(stdout),
            contextlib.redirect_stderr(stderr),
        ):
            code = chain_registry.wait(args)
        return code, stdout.getvalue(), stderr.getvalue()

    def test_replaceable_entry_flags_and_missing_verify_passed(self) -> None:
        entry_path = os.path.join(self.dir, "legacy.entry")
        with open(entry_path, "w", encoding="utf-8") as handle:
            json.dump({"id": "legacy", "fix_ran": False}, handle)
        self.assertEqual(chain_registry.entry_flags("legacy", chain_registry.DIRECTORY), (False, True, False))
        self.assertTrue(chain_registry.replaceable("READY (no review)", fix_ran=False, verify_passed=True))
        self.assertTrue(chain_registry.replaceable("NEEDS-PM: verify failed: cmd", fix_ran=False, verify_passed=False))
        self.assertFalse(chain_registry.replaceable("NEEDS-PM: verify failed: cmd", fix_ran=False, verify_passed=True))

    def test_replaceable_after_route_failure_with_fix_ran(self) -> None:
        self.assertTrue(chain_registry.replaceable("NEEDS-PM: route failed (exit 1: boom)", fix_ran=True))
        self.assertFalse(chain_registry.replaceable("NEEDS-PM: route failed (exit 1: boom)", fix_ran=False))
        self.assertTrue(chain_registry.replaceable("NEEDS-PM: fix failed", fix_ran=True))
        self.assertTrue(chain_registry.replaceable("NEEDS-PM: verify failed after fix: cmd", fix_ran=True))
        self.assertTrue(chain_registry.replaceable("NEEDS-PM: coder exit 124", coder_failed=True))

    def _read_json(self, path: str) -> dict[str, Any]:
        with open(path, encoding="utf-8") as handle:
            return json.load(handle)

    def _write_json(self, path: str, payload: dict[str, Any]) -> None:
        with open(path, "w", encoding="utf-8") as handle:
            json.dump(payload, handle)

    def test_admit_limits_roots_and_owns(self) -> None:
        brief_a = self._brief("pa", "test/")
        brief_b = self._brief("pb", "test/chain.sh")
        brief_c = self._brief("pc", "other/file")

        self._clear()
        self._admit("A", "/a", "a", brief_a)
        code, _, stderr = self._admit("B", "/b", "b", brief_c, maximum=1)
        self.assertEqual(code, 2)
        self.assertIn("A", stderr)

        self._clear()
        self._admit("A", "/a", "a", brief_a)
        rec_path = os.path.join(self.dir, "A.json")
        data = self._read_json(rec_path)
        del data["roots"]
        self._write_json(rec_path, data)
        code, _, stderr = self._admit("B", "/a", "b", brief_c)
        self.assertEqual(code, 2)
        self.assertIn("A", stderr)

        self._clear()
        self._admit("A", "/a", "a", brief_a)
        code, _, stderr = self._admit("B", "/b", "b", brief_b)
        self.assertEqual(code, 0)
        self.assertEqual(stderr.count("warning"), 1)
        self.assertIn("A", stderr)
        self.assertIn("test/chain.sh", stderr)

        brief_glob = self._brief("pgl", "lib/task-*.sh")
        brief_quality = self._brief("pq", "lib/quality.py")
        brief_start = self._brief("ptg", "lib/task-start.sh")
        self._clear()
        self._admit("A", "/a", "a", brief_glob)
        self.assertEqual(self._admit("B", "/b", "b", brief_quality), (0, "", ""))
        self._clear()
        self._admit("A", "/a", "a", brief_glob)
        code, _, stderr = self._admit("B", "/b", "b", brief_start)
        self.assertEqual(code, 0)
        self.assertIn("lib/task-start.sh", stderr)

        annotated = os.path.join(self.tmp.name, "annotated.md")
        with open(annotated, "w", encoding="utf-8") as handle:
            handle.write("# Brief\nOwns: `src/{one,two}/**` (`test/chain.sh`)\n\n## Goal\n")
        self._clear()
        self._admit("A", "/a", "a", annotated)
        self.assertEqual(self._admit("B", "/b", "b", brief_b)[0], 0)
        expanded = self._brief("expanded", "src/two/file")
        self._clear()
        self._admit("A", "/a", "a", annotated)
        code, _, stderr = self._admit("B", "/b", "b", expanded)
        self.assertEqual(code, 0)
        self.assertIn("warning", stderr)

        self._clear()
        self._admit("A", "/a", "a", brief_a)
        self.assertEqual(self._admit("B", "/b", "b", brief_c)[0], 0)
        self._clear()
        self._admit("A", "/a", "a", brief_a)
        code, _, stderr = self._admit("B", "/b", "a", brief_c)
        self.assertEqual((code, stderr.strip()), (2, "agent-chain: pool a limit 1 reached: A"))

    def test_admit_pool_limits_accounts_and_liveness(self) -> None:
        brief_a = self._brief("pa", "test/")
        brief_c = self._brief("pc", "other/file")
        brief_d = self._brief("pd", "third/file")
        brief_e = self._brief("pe", "fourth/file")
        brief_f = self._brief("pf", "fifth/file")
        brief_g = self._brief("pg", "sixth/file")

        self._clear()
        self.assertEqual(self._admit("A", "/a", "codex", brief_a)[0], 0)
        self.assertEqual(self._admit("B", "/b", "deepseek", brief_c)[0], 0)
        self.assertEqual(self._admit("C", "/c", "claude", brief_d)[0], 0)

        self._clear()
        for ident, root, brief in (("O1", "/o1", brief_a), ("O2", "/o2", brief_c), ("O3", "/o3", brief_d)):
            self.assertEqual(self._admit(ident, root, "opencode-free", brief)[0], 0)
        code, _, stderr = self._admit("O4", "/o4", "opencode-free", brief_e)
        self.assertEqual(code, 2)
        for token in ("opencode-free", "limit 3", "O1", "O2", "O3"):
            self.assertIn(token, stderr)

        self._clear()
        self.assertEqual(self._admit("C1", "/c1", "codex", brief_a, repo="/repo1")[0], 0)
        code, _, stderr = self._admit("C2", "/c2", "codex", brief_c, repo="/repo1")
        self.assertEqual(code, 2)
        self.assertIn("limit 1", stderr)
        self.assertIn("C1", stderr)
        code, _, stderr = self._admit("C3", "/c3", "codex", brief_a, repo="/repo2")
        self.assertEqual(code, 2)
        self.assertIn("C1", stderr)

        codex_two = os.path.join(self.tmp.name, "codex-two.toml")
        with open(codex_two, "w", encoding="utf-8") as handle:
            handle.write("[pool_limits]\ncodex = 2\n")
        self.assertEqual(
            self._admit("C4", "/c4", "codex", brief_c, repo="/repo2", extra_env={"AGENT_KIT_MODELS": codex_two})[0], 0
        )
        code, _, stderr = self._admit(
            "C5", "/c5", "codex", brief_d, repo="/repo3", extra_env={"AGENT_KIT_MODELS": codex_two}
        )
        self.assertEqual(code, 2)
        self.assertIn("limit 2", stderr)

        agy_accounts = os.path.join(self.tmp.name, "agy-accounts.toml")
        with open(agy_accounts, "w", encoding="utf-8") as handle:
            handle.write(
                '[model.agy-hydrogen-high]\naccounts = ["acc1", "acc2", "acc3", "acc4", "acc5"]\n'
                '[model.agy-neon-high]\naccounts = ["acc9"]\n'
            )
        self._clear()
        agy_env = {"AGENT_KIT_MODELS": agy_accounts}
        self.assertEqual(self._admit("G1", "/g1", "agy-gemini", brief_a, account="acc1", extra_env=agy_env)[0], 0)
        code, _, stderr = self._admit("GD", "/gd", "agy-gemini", brief_c, account="acc1", extra_env=agy_env)
        self.assertEqual(code, 2)
        self.assertIn("acc1", stderr)
        self.assertIn("G1", stderr)
        for ident, root, brief, acct in (
            ("G2", "/g2", brief_c, "acc2"),
            ("G3", "/g3", brief_d, "acc3"),
            ("G4", "/g4", brief_e, "acc4"),
            ("G5", "/g5", brief_f, "acc5"),
        ):
            self.assertEqual(self._admit(ident, root, "agy-gemini", brief, account=acct, extra_env=agy_env)[0], 0)
        code, _, stderr = self._admit("G6", "/g6", "agy-gemini", brief_g, account="acc6", extra_env=agy_env)
        self.assertEqual(code, 2)
        self.assertIn("limit 5", stderr)

        agy_override = os.path.join(self.tmp.name, "agy-override.toml")
        with open(agy_override, "w", encoding="utf-8") as handle:
            handle.write(
                "[pool_limits]\nagy-gemini = 2\n[model.agy-hydrogen-high]\n"
                'accounts = ["acc1", "acc2", "acc3", "acc4", "acc5"]\n'
            )
        self._clear()
        override_env = {"AGENT_KIT_MODELS": agy_override}
        self.assertEqual(self._admit("O1", "/o1", "agy-gemini", brief_a, account="acc1", extra_env=override_env)[0], 0)
        self.assertEqual(self._admit("O2", "/o2", "agy-gemini", brief_c, account="acc2", extra_env=override_env)[0], 0)
        code, _, stderr = self._admit("O3", "/o3", "agy-gemini", brief_d, account="acc3", extra_env=override_env)
        self.assertEqual(code, 2)
        self.assertIn("limit 2", stderr)

        self._clear()
        self._admit("A", "/a", "a", brief_a)
        code, _, stderr = self._admit("B", "/b", "", brief_c)
        self.assertEqual(
            (code, stderr.strip()),
            (2, "agent-chain: B has unknown quota pool (coder line has no resolvable --model)"),
        )
        self._clear()
        self._admit("A", "/a", "", brief_a)
        code, _, stderr = self._admit("B", "/b", "b", brief_c)
        self.assertEqual((code, stderr.strip()), (2, "agent-chain: A has unknown quota pool"))

        for field, bad_value in (("pid", 99999999), ("pid_start", "recycled process")):
            self._clear()
            self._admit("A", "/a", "a", brief_a)
            rec_path = os.path.join(self.dir, "A.json")
            data = self._read_json(rec_path)
            data[field] = bad_value
            self._write_json(rec_path, data)
            self.assertEqual(self._admit("B", "/b", "a", brief_a, maximum=1)[0], 0)

    def test_wait_states_new_flag_and_delayed(self) -> None:
        self._clear()
        self._state("A", "NEEDS-PM: failed")
        self._state("B", "running")
        self.assertEqual(self._run_wait(["A", "B", "--minutes", "1"])[0], 6)
        self._state("A", "READY")
        self._state("B", "READY (1 fix round)")
        self.assertEqual(self._run_wait(["A", "B", "--minutes", "1"])[0], 0)
        code, _, stderr = self._run_wait(["missing", "--minutes", "1"])
        self.assertEqual(code, 7)
        self.assertEqual(stderr.splitlines(), ["no such chain missing"])

        for bad_args in ([], ["A", "--minutes", "0"], ["A", "--minutes"], ["bad/id"]):
            code, _, stderr = self._run_wait(bad_args)
            self.assertEqual(code, 2, bad_args)
            self.assertIn("usage:", stderr)

        def set_after(ident: str, state_value: str, started: str | None = None) -> Any:
            def hook(elapsed_seconds: float) -> None:
                if elapsed_seconds >= 0.2:
                    self._state(ident, state_value, started)

            return hook

        self._clear()
        code, stdout, _ = self._run_wait(
            ["delayed"],
            env={"AGENT_CHAIN_WAIT_REGISTER_SECONDS": "3"},
            on_sleep=set_after("delayed", "READY"),
        )
        self.assertEqual(code, 0)
        self.assertIn("delayed READY", stdout)

        self._state("old", "READY", self._ago(600))
        code, stdout, _ = self._run_wait(["old"])
        self.assertEqual(code, 0)
        self.assertIn("old READY", stdout)
        code, _, stderr = self._run_wait(["old", "--new"])
        self.assertEqual(code, 2)
        self.assertIn("no new chain old", stderr)
        code, _, stderr = self._run_wait(["--new", "old", "--minutes", "1"])
        self.assertEqual(code, 2)
        self.assertIn("no new chain old", stderr)

        self._state("recent", "NEEDS-PM: failed", self._ago(5))
        code, stdout, _ = self._run_wait(["recent", "--new"])
        self.assertEqual(code, 6)
        self.assertIn("recent NEEDS-PM: failed", stdout)

        self._state("old", "running", self._ago(600))
        code, _, _ = self._run_wait(["old", "--new", "--minutes", "1"], monotonic_step=30.0)
        self.assertEqual(code, 3)

        code, stdout, _ = self._run_wait(
            ["relaunched", "--new"],
            on_sleep=set_after("relaunched", "READY (1 fix round)", self._ago(0)),
        )
        self.assertEqual(code, 0)
        self.assertIn("relaunched READY (1 fix round)", stdout)

        self._state("rewritten", "READY", self._ago(600))
        code, stdout, _ = self._run_wait(
            ["rewritten", "--new"],
            on_sleep=set_after("rewritten", "NEEDS-PM: failed", self._ago(0)),
        )
        self.assertEqual(code, 6)
        self.assertIn("rewritten NEEDS-PM: failed", stdout)

        self._state("long", "running", self._ago(600))
        code, stdout, stderr = self._run_wait(
            ["long", "--new"],
            on_sleep=set_after("long", "NEEDS-PM: no reviewer verdict", self._ago(600)),
        )
        self.assertEqual(code, 6)
        self.assertNotIn("no new chain", stderr)
        self.assertIn("long NEEDS-PM: no reviewer verdict", stdout)

        self._state("stale", "READY", self._ago(600))
        self._state("other", "READY (1 fix round)", self._ago(5))
        code, stdout, stderr = self._run_wait(["stale", "other", "--new"])
        self.assertEqual(code, 2)
        self.assertIn("no new chain stale", stderr)
        self.assertIn("other READY (1 fix round)", stdout)

    def test_wait_dead_registration_and_questions(self) -> None:
        self._state("swapping", "NEEDS-PM: stopped by agent-stop", self._ago(600))
        marker_dir = os.path.join(self.dir, "swapping.replacing")
        os.makedirs(marker_dir, exist_ok=True)
        with open(os.path.join(marker_dir, "owner"), "w", encoding="utf-8") as handle:
            json.dump([os.getpid(), self.real_start], handle)
        try:
            code, _, _ = self._run_wait(["swapping", "--new", "--minutes", "1"], monotonic_step=30.0)
            self.assertEqual(code, 3)
        finally:
            shutil.rmtree(marker_dir, ignore_errors=True)

        dead_path = self._state("dead", "running", pid=99999999)
        code, stdout, _ = self._run_wait(["dead", "--minutes", "1"])
        self.assertEqual(code, 6)
        self.assertIn("dead NEEDS-PM: chain died", stdout)
        self.assertEqual(self._read_json(dead_path)[chain_state.STATE_FIELD], chain_state.LIFECYCLE_DONE)
        self.assertEqual(
            chain_registry.read(dead_path, check_live=False)[chain_state.STATE_FIELD], chain_state.CHAIN_DIED
        )

        self._state("dead", "running", pid=99999999)
        with mock.patch.object(chain_registry, "write", side_effect=OSError("disk full")):
            code, stdout, _ = self._run_wait(["dead", "--minutes", "1"])
        self.assertEqual(code, 6)
        self.assertIn("dead NEEDS-PM: chain died", stdout)

        reused_path = self._state("reused", "running", pid_start="recycled")
        code, _, _ = self._run_wait(["reused", "--minutes", "1"])
        self.assertEqual(code, 6)
        self.assertEqual(self._read_json(reused_path)[chain_state.STATE_FIELD], chain_state.LIFECYCLE_DONE)
        self.assertEqual(
            chain_registry.read(reused_path, check_live=False)[chain_state.STATE_FIELD], chain_state.CHAIN_DIED
        )

        for value, expected in (("60s", 60), ("", 60), ("nan", 60), ("inf", 60), ("-5", 0)):
            stdout_stream, stderr_stream = io.StringIO(), io.StringIO()
            with (
                mock.patch.dict(os.environ, {"AGENT_CHAIN_WAIT_REGISTER_SECONDS": value}),
                mock.patch.object(chain_registry.time, "monotonic", side_effect=[0, 0, expected]),
                contextlib.redirect_stdout(stdout_stream),
                contextlib.redirect_stderr(stderr_stream),
            ):
                code = chain_registry.wait(["not-registered"])
            self.assertEqual(code, 7, value)
            self.assertIn("no such chain not-registered", stderr_stream.getvalue())

        self._clear()
        self._state("A", "running")
        logs_dir = os.path.join(self.tmp.name, "build", "logs")
        os.makedirs(logs_dir, exist_ok=True)
        with open(os.path.join(logs_dir, "A.ask"), "w", encoding="utf-8") as handle:
            handle.write("Which option?")
        with open(os.path.join(self.runs, "A.run.json"), "w", encoding="utf-8") as handle:
            json.dump({"id": "A", "status": "running", "runner": os.getpid(), "cwd": self.tmp.name}, handle)
        code, stdout, _ = self._run_wait(["A", "--minutes", "1"])
        self.assertEqual(code, 4)
        self.assertIn("question: Which option?", stdout)

    def test_phase_and_incomplete_arguments(self) -> None:
        for incomplete in ([], ["phase"], ["phase", "missing"]):
            stderr = io.StringIO()
            with contextlib.redirect_stderr(stderr):
                code = chain_registry.main(incomplete)
            self.assertEqual(code, 2, incomplete)
            self.assertNotIn("Traceback", stderr.getvalue())

        finished_path = self._state("finished", "READY")
        before = Path(finished_path).read_bytes()
        self.assertEqual(chain_registry.main(["phase", "absent", "verify", "ignored"]), 0)
        self.assertEqual(chain_registry.main(["phase", "finished", "verify", "ignored"]), 0)
        self.assertEqual(Path(finished_path).read_bytes(), before)
        self.assertFalse(os.path.exists(os.path.join(self.dir, "absent.json")))

        phase_path = self._state("phase", "running")
        self.assertEqual(chain_registry.main(["phase", "phase", "verify", "a\n\t\x1b" + ("x" * 210)]), 0)
        updated = self._read_json(phase_path)
        self.assertEqual(updated["phase_detail"], ("a   " + ("x" * 210))[:200])
        self.assertTrue(updated["phase_started"])
        self.assertEqual(chain_registry.main(["phase", "phase", "review"]), 0)
        self.assertEqual(self._read_json(phase_path)["phase_detail"], "")

    def test_stop_resumes_on_failure_and_skips_malformed_pid(self) -> None:
        record = {"id": "T", "pid": 12345, "pid_start": "original", "state": "running"}
        signals: list[tuple[int, int]] = []
        stderr = io.StringIO()

        def record_signal(pid: int, sig: int) -> None:
            signals.append((pid, sig))

        with (
            mock.patch.object(chain_registry, "live_records", return_value=[record]),
            mock.patch.object(chain_registry, "process_start", return_value="original"),
            mock.patch.object(chain_registry.os, "kill", side_effect=record_signal),
            mock.patch.object(chain_registry.subprocess, "check_output", side_effect=OSError("failure")),
            contextlib.redirect_stderr(stderr),
        ):
            self.assertEqual(chain_registry.stop(["T"]), 1)
        self.assertEqual(signals, [(12345, signal.SIGSTOP), (12345, signal.SIGCONT)])
        with mock.patch.object(chain_registry, "live_records", return_value=[dict(record, pid=None)]):
            self.assertEqual(chain_registry.stop(["T"]), 0)


if __name__ == "__main__":
    unittest.main()
