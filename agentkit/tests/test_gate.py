import contextlib
import fcntl
import json
import os
import re
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from collections.abc import Callable, Generator
from typing import Any, cast
from unittest import mock

from agentkit.chain import state
from agentkit.gate import core, report, worker
from agentkit.shared import procs

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))


class GateBase(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.dir = os.path.realpath(self.tmp.name)
        self.runs = os.path.join(self.dir, "runs")
        self.fakebin = os.path.join(self.dir, "fakebin")
        os.makedirs(self.fakebin, exist_ok=True)
        self.install_gh()
        self.env = dict(os.environ)
        self.env.pop("AGENT_KIT_LIB", None)
        self.env.update(
            {
                "AGENT_RUNS_DIR": self.runs,
                "AGENT_GATE_LOADAVG": "0",
                "AGENT_GATE_CPUS": "4",
                "AGENT_GATE_SAMPLE_SECONDS": "0.01",
                "AGENT_GATE_POLL_SECONDS": "0.05",
                "AGENT_GATE_KILL_GRACE_SECONDS": "0.2",
                "AGENT_NOTIFY": "0",
                "AGENT_KIT_JAIL": "off",
                "PYTHONPATH": ROOT,
                "PATH": self.fakebin + os.pathsep + os.path.join(ROOT, "bin") + os.pathsep + os.environ.get("PATH", ""),
            }
        )

    def install_gh(self) -> None:
        path = os.path.join(self.fakebin, "gh")
        script = """#!/usr/bin/env bash
printf '%s\n' "$*" >> "${GH_LOG:-/dev/null}"
if [[ -n ${GH_HIT_FILE:-} ]]; then : > "$GH_HIT_FILE"; fi
if [[ -n ${GH_WAIT_FILE:-} ]]; then
    while [[ ! -e $GH_WAIT_FILE ]]; do sleep 0.02; done
fi
if [[ -n ${GH_BODY_DIR:-} ]]; then
    body_path="$GH_BODY_DIR/${3//\\//_}.md"
    pr_url="https://example.test/pr/${3##*/}"
else
    body_path="${GH_BODY_FILE:-}"
    pr_url="https://example.test/pr/1"
fi
if [[ $1 == pr && $2 == view ]]; then
    if [[ "$*" == *"--json body"* ]]; then
        if [[ -n ${GH_ERR:-} ]]; then echo "$GH_ERR" >&2; exit 1; fi
        if [[ -n ${GH_NO_PR:-} ]]; then echo 'no pull requests found for branch' >&2; exit 1; fi
        python3 -c 'import json,sys; print(json.dumps({"body": open(sys.argv[1], "rb").read().decode()}))' \
            "${body_path:?}"
    elif [[ "$*" == *"--json url"* ]]; then
        echo "$pr_url"
    elif [[ "$*" == *"--json title"* ]]; then
        if [[ -n ${GH_TITLE_ERR:-} ]]; then echo "$GH_TITLE_ERR" >&2; exit 1; fi
        echo "T1 - test"
    fi
elif [[ $1 == pr && $2 == edit ]]; then
    if [[ -n ${GH_EDIT_ERR:-} ]]; then echo "$GH_EDIT_ERR" >&2; exit 1; fi
    shift 2
    while [[ $# -gt 0 ]]; do
        case $1 in
            --body-file)
                cp "$2" "${body_path:?}"
                if [[ -n ${GH_BODY_LOG:-} ]]; then cat "$2" >> "$GH_BODY_LOG"; fi
                shift 2
                ;;
            --title) shift 2 ;;
            *) shift ;;
        esac
    done
    echo "$pr_url"
else
    exit 1
fi
"""
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(script)
        os.chmod(path, 0o755)

    def gate_env(self) -> dict[str, str]:
        return {
            "AGENT_RUNS_DIR": self.runs,
            "AGENT_KIT_LIB": os.path.join(ROOT, "lib"),
            "AGENT_GATE_LOADAVG": "0",
            "AGENT_GATE_CPUS": "4",
            "AGENT_GATE_SAMPLE_SECONDS": "0.01",
            "AGENT_GATE_POLL_SECONDS": "0.05",
            "AGENT_GATE_KILL_GRACE_SECONDS": "0.2",
            "PATH": self.env["PATH"],
        }

    @contextlib.contextmanager
    def patched_env(self, extra: dict[str, str] | None = None) -> Generator[None, None, None]:
        values = self.gate_env()
        if extra:
            values.update(extra)
        with mock.patch.dict(os.environ, values):
            yield

    def write_script(self, name: str, body: str) -> str:
        path = os.path.join(self.dir, name + ".sh")
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(body)
        return path

    def make_repo(self, name: str, script: str) -> str:
        repo = os.path.join(self.dir, name)
        os.makedirs(repo)
        subprocess.run(["git", "init", "-q", "-b", "main", repo], check=True)
        subprocess.run(["git", "-C", repo, "config", "user.email", "t@example.test"], check=True)
        subprocess.run(["git", "-C", repo, "config", "user.name", "T"], check=True)
        config = (
            '[repo]\nforge = "github"\nbase_branch = "main"\n'
            f'check = "sh {script}"\ncheck_ignore_paths = ["docs/STATUS.md"]\n'
        )
        with open(os.path.join(repo, ".agent-kit.toml"), "w", encoding="utf-8") as handle:
            handle.write(config)
        with open(os.path.join(repo, ".gitignore"), "w", encoding="utf-8") as handle:
            handle.write("build/\n")
        subprocess.run(["git", "-C", repo, "add", ".agent-kit.toml", ".gitignore"], check=True)
        subprocess.run(["git", "-C", repo, "commit", "-qm", "init"], check=True)
        return repo

    def gate(self, repo: str, ident: str, *args: str) -> subprocess.CompletedProcess[str]:
        command = [os.path.join(ROOT, "bin", "agent-task"), "gate", ident, *args]
        return subprocess.run(command, cwd=repo, env=self.env, capture_output=True, text=True, timeout=30)

    def key8(self, text: str, word: str = "queued") -> str:
        match = re.search(rf"^gate {word} ([0-9a-f]{{8}})$", text, re.MULTILINE)
        self.assertIsNotNone(match, text)
        assert match is not None
        return match.group(1)

    def record_for(self, prefix: str) -> dict[str, Any] | None:
        queue = os.path.join(self.runs, "test-gate")
        try:
            names = os.listdir(queue)
        except OSError:
            return None
        for name in names:
            if not (name.startswith(prefix) and name.endswith(".json")):
                continue
            try:
                with open(os.path.join(queue, name), encoding="utf-8") as handle:
                    data: Any = json.load(handle)
            except (OSError, ValueError):
                return None
            if isinstance(data, dict):
                return cast(dict[str, Any], data)
        return None

    def wait_until(self, predicate: Callable[[], bool], timeout: float = 10.0) -> None:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if predicate():
                return
            time.sleep(0.02)
        self.fail("condition not met in time")

    def wait_state(self, prefix: str, states: set[str], timeout: float = 10.0) -> dict[str, Any]:
        found: list[dict[str, Any]] = []

        def ready() -> bool:
            rec = self.record_for(prefix)
            if rec and rec.get("state") in states:
                found.append(rec)
                return True
            return False

        self.wait_until(ready, timeout)
        return found[0]

    def run_worker(self) -> int:
        with self.patched_env():
            return worker.worker_main()

    def hold_worker_lock(self) -> int:
        queue = os.path.join(self.runs, "test-gate")
        os.makedirs(queue, exist_ok=True)
        fd = os.open(os.path.join(queue, "worker.lock"), os.O_RDWR | os.O_CREAT | os.O_APPEND, 0o600)
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return fd

    def line_count(self, path: str) -> int:
        try:
            with open(path, encoding="utf-8") as handle:
                return len(handle.read().splitlines())
        except OSError:
            return 0

    def read_text(self, path: str) -> str:
        with open(path, encoding="utf-8") as handle:
            return handle.read()

    def has_yields(self, key: str, expected: int) -> bool:
        rec = self.record_for(key)
        return bool(rec and rec.get("yields") == expected)

    def other_ticket(self) -> str:
        queue = os.path.join(os.path.realpath(os.path.join(self.runs, "locks")), "heavy.queue")
        os.makedirs(queue, exist_ok=True)
        path = os.path.join(queue, f"{time.time_ns():020d}-{os.getpid()}-other")
        with open(path, "w", encoding="utf-8"):
            pass
        self.addCleanup(lambda: os.path.exists(path) and os.unlink(path))
        return path

    def cleanup_record(self, prefix: str) -> None:
        rec = self.record_for(prefix)
        if not rec:
            return
        for field in ("job_pid", "pid"):
            pid = rec.get(field)
            if isinstance(pid, int) and pid != os.getpid():
                with contextlib.suppress(OSError):
                    os.killpg(pid, signal.SIGKILL)

    def report_record(self, repo: str, ident: str = "T1", state_name: str = "queued") -> dict[str, Any]:
        spec = core.GateSpec(
            root=repo,
            common=os.path.realpath(os.path.join(repo, ".git")),
            check_cmd="true",
            full_cmd="AGENT_TEST_ALL=1 true",
            patterns=[],
            base_branch="main",
            base_sha="a" * 40,
            key="b" * 40,
            check_key="c" * 40,
            sha="d" * 40,
            tree="f" * 40,
            log=os.path.join(repo, "build", "logs", ident + ".gate.txt"),
        )
        rec = core.make_record(spec, ident)
        rec["state"] = state_name
        if state_name != "queued":
            rec["started"] = "2026-12-27T10:00:00+00:00"
        return rec

    def stages_of(self, ident: str) -> list[dict[str, Any]]:
        path = os.path.join(self.runs, "chains", ident + ".pipeline.json")
        with open(path, encoding="utf-8") as handle:
            record: Any = json.load(handle)
        return cast(list[dict[str, Any]], record["stages"])

    def write_pipeline(self, ident: str, payload: dict[str, Any]) -> None:
        directory = os.path.join(self.runs, "chains")
        os.makedirs(directory, exist_ok=True)
        with open(os.path.join(directory, ident + ".pipeline.json"), "w", encoding="utf-8") as handle:
            json.dump(payload, handle)

    def stage_for(self, ident: str, name: str = state.FULL_GATE_STAGE) -> dict[str, Any]:
        return next(s for s in self.stages_of(ident) if s["name"] == name)


class GateTest(GateBase):
    def test_gate_enqueue_and_worker_report_to_pr_and_pipeline(self) -> None:
        body_file = os.path.join(self.dir, "pr-body-int.md")
        body_log = os.path.join(self.dir, "pr-body-int.log")
        gh_log = os.path.join(self.dir, "gh-int.log")
        with open(body_file, "w", encoding="utf-8") as handle:
            handle.write("Initial\n")
        repo = self.make_repo("report-int-repo", self.write_script("ok4", "exit 0\n"))
        extra = {"GH_BODY_FILE": body_file, "GH_BODY_LOG": body_log, "GH_LOG": gh_log}
        self.env.update(extra)
        lock = self.hold_worker_lock()
        try:
            result = self.gate(repo, "I1")
        finally:
            os.close(lock)
        self.assertEqual(result.returncode, 0, result.stderr)
        key = self.key8(result.stdout)
        self.addCleanup(self.cleanup_record, key)
        rec = self.record_for(key)
        assert rec is not None
        self.assertEqual(rec["state"], "queued")
        self.assertIsNone(rec["pr"])
        self.assertFalse(os.path.exists(gh_log))
        self.assertEqual(self.read_text(body_file), "Initial\n")
        self.assertEqual(self.stage_for("I1")["status"], "pending")
        with self.patched_env(extra):
            self.assertEqual(self.run_worker(), 0)
            done = self.wait_state(key, {"pass"})
            self.assertEqual(done["state"], "pass")
            self.assertEqual(done["pr"], "https://example.test/pr/1")
            history = self.read_text(body_log)
            self.assertIn("Full gate: PENDING", history)
            self.assertIn("Full gate: RUNNING", history)
            self.assertIn("Full gate: GREEN", history)
            body = self.read_text(body_file)
            self.assertTrue(body.startswith("Initial\n"))
            self.assertIn("Full gate: GREEN", body)
            self.assertEqual(body.count(report.BLOCK_START), 1)
            self.assertEqual(self.stage_for("I1")["status"], "pass")

    def test_enqueue_returns_without_calling_forge(self) -> None:
        gh_log = os.path.join(self.dir, "gh-stalled.log")
        never_released = os.path.join(self.dir, "never-release")
        repo = self.make_repo("enqueue-fast-repo", self.write_script("ok5", "exit 0\n"))
        self.env.update({"GH_LOG": gh_log, "GH_WAIT_FILE": never_released})
        lock = self.hold_worker_lock()
        try:
            result = self.gate(repo, "NQ1")
        finally:
            os.close(lock)
        self.assertEqual(result.returncode, 0, result.stderr)
        key = self.key8(result.stdout)
        self.addCleanup(self.cleanup_record, key)
        self.assertFalse(os.path.exists(gh_log))
        rec = self.record_for(key)
        assert rec is not None
        self.assertEqual(rec["state"], "queued")
        self.assertEqual(self.stage_for("NQ1")["status"], "pending")
        repo2 = self.make_repo("enqueue-fast-repo2", self.write_script("ok5b", "exit 0\n"))
        with (
            self.patched_env({"GH_LOG": gh_log, "GH_WAIT_FILE": never_released}),
            mock.patch.object(report, "_report_pr", side_effect=AssertionError("forge called on enqueue")),
            mock.patch.object(core, "spawn_worker_if_needed"),
        ):
            code, line = core.enqueue("NQ2", False, repo2)
        self.assertEqual(code, 0)
        self.assertTrue(line.startswith("gate queued "))
        self.assertEqual(self.stage_for("NQ2")["status"], "pending")

    def test_record_persisted_before_report_when_forge_blocks_or_raises(self) -> None:
        repo = self.make_repo("persist-repo", self.write_script("ok6", "exit 0\n"))
        hit = os.path.join(self.dir, "gh-hit")
        release = os.path.join(self.dir, "gh-release")
        body_file = os.path.join(self.dir, "pr-body-block.md")
        with open(body_file, "w", encoding="utf-8") as handle:
            handle.write("Body\n")
        extra = {
            "GH_BODY_FILE": body_file,
            "GH_HIT_FILE": hit,
            "GH_WAIT_FILE": release,
            "GH_ERR": "forge down",
        }
        with self.patched_env(extra):
            rec = self.report_record(repo, ident="P1", state_name="running")
            rec["pid"] = os.getpid()
            full_key = str(rec["key"])
            core.write_record(full_key, rec)
            done = threading.Thread(target=worker.finish, args=(rec, worker.Attempt(False, 0, 0.0), 1.2))
            done.start()
            try:
                self.wait_until(lambda: os.path.exists(hit))
                mid = core.read_record(full_key)
                assert mid is not None
                self.assertEqual(mid["state"], "pass")
                self.assertIsNotNone(mid["ended"])
                self.assertEqual(mid["exit_code"], 0)
                self.assertTrue(core.has_reuse(str(rec["repo"]), full_key))
            finally:
                with open(release, "w", encoding="utf-8"):
                    pass
                done.join(timeout=10.0)
            self.assertFalse(done.is_alive())
            after = core.read_record(full_key)
            assert after is not None
            self.assertEqual(after["state"], "pass")
            self.assertIn("forge down", str(after["report_error"]))

            cases: list[tuple[str, str, Callable[[dict[str, Any]], None]]] = [
                ("pass", "pass", lambda r: worker.finish(r, worker.Attempt(False, 0, 0.0), 0.5)),
                ("fail", "fail", lambda r: worker.finish(r, worker.Attempt(False, 1, 0.0), 0.5)),
                ("starved", "starved", lambda r: worker.finish(r, worker.Attempt(True, 143, 0.0), 0.5)),
                ("err", "fail", lambda r: worker.finish_error(r, "boom", 0.5)),
            ]
            for tag, expected, trigger in cases:
                item = self.report_record(repo, ident=f"R{tag}", state_name="running")
                item["key"] = (tag * 10).ljust(40, "0")[:40]
                item["pid"] = os.getpid()
                item["yields"] = 2 if expected == "starved" else 0
                item_key = str(item["key"])
                core.write_record(item_key, item)
                seen_states: list[str] = []

                def failing_report(
                    snap: dict[str, Any],
                    k: str = item_key,
                    seen: list[str] = seen_states,
                ) -> dict[str, Any]:
                    raw = core.read_record(k)
                    assert raw is not None
                    seen.append(str(raw["state"]))
                    snap["state"] = "running"
                    raise RuntimeError("forge exploded")

                with mock.patch.object(report, "report", side_effect=failing_report), self.assertRaises(RuntimeError):
                    trigger(item)
                self.assertEqual(seen_states, [expected])
                persisted = core.read_record(item_key)
                assert persisted is not None
                self.assertEqual(persisted["state"], expected)

            dead = subprocess.Popen(["true"])
            dead.wait()
            died = self.report_record(repo, ident="RD", state_name="running")
            died["key"] = "9" * 40
            died["pid"] = dead.pid
            core.write_record("9" * 40, died)
            died_seen: list[str] = []

            def failing_died_report(snap: dict[str, Any]) -> dict[str, Any]:
                with open(core.record_path("9" * 40), encoding="utf-8") as handle:
                    raw: Any = json.load(handle)
                died_seen.append(str(raw["state"]))
                snap["state"] = "running"
                raise RuntimeError("forge exploded")

            with mock.patch.object(report, "report", side_effect=failing_died_report), self.assertRaises(RuntimeError):
                core.read_record("9" * 40)
            self.assertEqual(died_seen, ["died"])
            persisted_died = core.read_record("9" * 40)
            assert persisted_died is not None
            self.assertEqual(persisted_died["state"], "died")

            def mutating_report(snap: dict[str, Any]) -> dict[str, Any]:
                snap["state"] = "running"
                snap["pr"] = "https://example.test/pr/9"
                snap["report_error"] = "warn"
                return snap

            with mock.patch.object(report, "report", side_effect=mutating_report):
                core.report_record(full_key, after)
            checked = core.read_record(full_key)
            assert checked is not None
            self.assertEqual(checked["state"], "pass")
            self.assertEqual(checked["pr"], "https://example.test/pr/9")
            self.assertEqual(checked["report_error"], "warn")

    def test_enqueue_attach_reuse_refuse_and_force(self) -> None:
        marker = os.path.join(self.dir, "ran")
        script = self.write_script("ok", f"echo ok >> '{marker}'\nexit 0\n")
        repo = self.make_repo("r1", script)
        with open(os.path.join(repo, "dirty.txt"), "w", encoding="utf-8") as handle:
            handle.write("dirty\n")
        dirty = self.gate(repo, "T1")
        self.assertEqual(dirty.returncode, 2)
        self.assertIn("gate refused: dirty tree", dirty.stdout)
        forced_dirty = self.gate(repo, "T1", "--force")
        self.assertEqual(forced_dirty.returncode, 2)
        self.assertIn("gate refused: dirty tree", forced_dirty.stdout)
        os.unlink(os.path.join(repo, "dirty.txt"))
        lock = self.hold_worker_lock()
        try:
            first = self.gate(repo, "T1")
            key = self.key8(first.stdout)
            second = self.gate(repo, "T1")
            self.assertEqual(second.returncode, 0)
            self.assertEqual(second.stdout.strip(), f"gate attached {key}")
        finally:
            os.close(lock)
        self.addCleanup(self.cleanup_record, key)
        self.assertEqual(self.run_worker(), 0)
        rec = self.wait_state(key, {"pass"})
        self.assertEqual(rec["yields"], 0)
        self.assertEqual(rec["exit_code"], 0)
        reused = self.gate(repo, "T1")
        self.assertEqual(reused.returncode, 0)
        self.assertEqual(reused.stdout.strip(), f"gate reused {key}")
        with open(marker, encoding="utf-8") as handle:
            self.assertEqual(handle.read().count("ok"), 1)
        self.write_script("ok", f"echo ok >> '{marker}'\nexit 1\n")
        forced = self.gate(repo, "T1", "--force")
        self.assertEqual(forced.stdout.strip(), f"gate queued {key}")
        self.assertEqual(self.run_worker(), 0)
        failed = self.wait_state(key, {"fail"})
        self.assertNotEqual(failed["exit_code"], 0)
        again = self.gate(repo, "T1")
        self.assertEqual(again.returncode, 0)
        self.assertEqual(again.stdout.strip(), f"gate fail {key}")
        lock = self.hold_worker_lock()
        try:
            requeued = self.gate(repo, "T1", "--force")
            self.assertEqual(requeued.stdout.strip(), f"gate queued {key}")
        finally:
            os.close(lock)

    def test_worker_spawns_detached_and_exits(self) -> None:
        marker = os.path.join(self.dir, "spawned")
        script = self.write_script("spawn", f"echo ran > '{marker}'\n")
        repo = self.make_repo("spawn-repo", script)
        result = self.gate(repo, "S1")
        self.assertEqual(result.returncode, 0, result.stderr)
        key = self.key8(result.stdout)
        self.addCleanup(self.cleanup_record, key)
        rec = self.wait_state(key, {"pass"})
        self.assertEqual(rec["state"], "pass")
        queue = os.path.join(self.runs, "test-gate")
        lock_path = os.path.join(queue, "worker.lock")

        def unlocked() -> bool:
            with open(lock_path, "a+", encoding="utf-8") as handle:
                try:
                    fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    return False
                fcntl.flock(handle, fcntl.LOCK_UN)
                return True

        self.wait_until(unlocked)
        self.wait_until(lambda: not core.alive(rec.get("pid")))

    def test_temp_worktree_at_sha_nice_and_record_fields(self) -> None:
        out = os.path.join(self.dir, "env.out")
        script = self.write_script(
            "env",
            f"printf '%s\\n' \"$PWD\" > '{out}'\n"
            f"git rev-parse HEAD >> '{out}'\n"
            f"printf '%s\\n' \"${{AGENT_TEST_ALL:-}}\" >> '{out}'\n"
            f"ps -o ni= -p $$ | tr -d ' ' >> '{out}'\n"
            "echo log-line\n",
        )
        repo = self.make_repo("env-repo", script)
        head = subprocess.run(
            ["git", "-C", repo, "rev-parse", "HEAD"], check=True, capture_output=True, text=True
        ).stdout.strip()
        expected_nice = str(min(os.nice(0) + 10, 19))
        result = self.gate(repo, "E1")
        key = self.key8(result.stdout)
        self.addCleanup(self.cleanup_record, key)
        rec = self.wait_state(key, {"pass"})
        with open(out, encoding="utf-8") as handle:
            lines = handle.read().splitlines()
        worktree, seen_sha, test_all, nice = lines[:4]
        self.assertEqual(seen_sha, head)
        self.assertEqual(rec["sha"], head)
        self.assertEqual(test_all, "1")
        self.assertEqual(nice, expected_nice)
        self.assertNotEqual(os.path.realpath(worktree), os.path.realpath(repo))
        self.assertFalse(os.path.exists(worktree))
        self.assertTrue(rec["command"].startswith("AGENT_TEST_ALL=1 "))
        self.assertEqual(rec["id"], "E1")
        self.assertEqual(rec["repo"], os.path.realpath(os.path.join(repo, ".git")))
        self.assertEqual(rec["log"], os.path.join(repo, "build", "logs", "E1.gate.txt"))
        self.assertIn("hostlock_wait", rec)
        self.assertIsNotNone(rec["enqueued"])
        self.assertIsNotNone(rec["started"])
        self.assertIsNotNone(rec["ended"])
        self.assertGreaterEqual(rec["duration"], 0)
        self.assertTrue(os.path.isfile(rec["log"]))

    def test_fifo_order_and_worker_exit(self) -> None:
        order = os.path.join(self.dir, "order")
        one = self.write_script("one", f"printf 'one\\n' >> '{order}'\n")
        two = self.write_script("two", f"printf 'two\\n' >> '{order}'\n")
        repo1 = self.make_repo("fifo1", one)
        repo2 = self.make_repo("fifo2", two)
        lock = self.hold_worker_lock()
        keys: list[str] = []
        try:
            keys.append(self.key8(self.gate(repo1, "F1").stdout))
            keys.append(self.key8(self.gate(repo2, "F2").stdout))
        finally:
            os.close(lock)
        for key in keys:
            self.addCleanup(self.cleanup_record, key)
        self.assertEqual(self.run_worker(), 0)
        for key in keys:
            self.wait_state(key, {"pass"})
        with open(order, encoding="utf-8") as handle:
            self.assertEqual(handle.read().splitlines(), ["one", "two"])

    def test_idle_predicate_lock_tickets_load_and_prefix(self) -> None:
        with self.patched_env():
            self.assertTrue(worker.is_idle_now())
            self.assertEqual(worker.build_job_command("true", False), ["nice", "-n", "10", "bash", "-c", "true"])
            with_ionice = worker.build_job_command("true", True)
            self.assertEqual(with_ionice[:3], ["nice", "-n", "10"])
            self.assertIn("ionice", with_ionice)
            locks = os.path.join(os.path.realpath(os.path.join(self.runs, "locks")), "heavy.lock")
            os.makedirs(os.path.dirname(locks), exist_ok=True)
            with open(locks, "a+", encoding="utf-8") as handle:
                fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
                self.assertFalse(worker.is_idle_now())
                fcntl.flock(handle, fcntl.LOCK_UN)
            self.assertTrue(worker.is_idle_now())
            ticket = self.other_ticket()
            self.assertFalse(worker.is_idle_now())
            os.unlink(ticket)
            self.assertTrue(worker.is_idle_now())
            queue = os.path.dirname(ticket)
            dead_proc = subprocess.Popen(["true"])
            dead_proc.wait()
            dead_pid = dead_proc.pid
            selftest = os.path.join(queue, f"{time.time_ns():020d}-{os.getpid()}-selftest")
            with open(selftest, "w", encoding="utf-8"):
                pass
            self.addCleanup(lambda: os.path.exists(selftest) and os.unlink(selftest))
            self.assertTrue(worker.is_idle_now())
            dead_ticket = os.path.join(queue, f"{time.time_ns():020d}-{dead_pid}-other")
            with open(dead_ticket, "w", encoding="utf-8"):
                pass
            self.addCleanup(lambda: os.path.exists(dead_ticket) and os.unlink(dead_ticket))
            self.assertTrue(worker.is_idle_now())
            high = self.gate_env()
            high["AGENT_GATE_LOADAVG"] = "100"
            high["AGENT_GATE_CPUS"] = "2"
            with mock.patch.dict(os.environ, high):
                self.assertFalse(worker.load_ok())
                self.assertFalse(worker.is_idle_now())
            low = dict(high, AGENT_GATE_LOADAVG="0")
            with mock.patch.dict(os.environ, low):
                self.assertTrue(worker.is_idle_now())

    def test_idle_needs_two_consecutive_samples(self) -> None:
        state = {"value": True, "calls": 0}

        def fake_idle() -> bool:
            state["calls"] += 1
            return bool(state["value"])

        sleeps: list[float] = []
        with (
            mock.patch.object(worker, "is_idle_now", side_effect=fake_idle),
            mock.patch.object(worker, "sample_interval", return_value=0.0),
            mock.patch.object(worker.time, "sleep", side_effect=sleeps.append),
        ):
            worker.wait_for_idle()
        self.assertEqual(state["calls"], 2)
        self.assertEqual(len(sleeps), 1)
        sleeps.clear()
        state["value"] = False
        state["calls"] = 0
        seq = iter([True, False, True, True])
        with (
            mock.patch.object(worker, "is_idle_now", side_effect=lambda: next(seq)),
            mock.patch.object(worker, "sample_interval", return_value=0.0),
            mock.patch.object(worker.time, "sleep", side_effect=sleeps.append),
        ):
            worker.wait_for_idle()
        self.assertEqual(len(sleeps), 3)

    def test_yield_requeues_and_counts(self) -> None:
        starts = os.path.join(self.dir, "starts")
        script = self.write_script(
            "yield",
            f"echo start >> '{starts}'\nif [ \"$(grep -c start '{starts}')\" -eq 1 ]; then sleep 30; fi\nexit 0\n",
        )
        repo = self.make_repo("yield-repo", script)
        result = self.gate(repo, "Y1")
        key = self.key8(result.stdout)
        self.addCleanup(self.cleanup_record, key)

        self.wait_until(lambda: self.line_count(starts) == 1)
        ticket = self.other_ticket()
        self.wait_until(lambda: self.has_yields(key, 1))
        os.unlink(ticket)
        rec = self.wait_state(key, {"pass"})
        self.assertEqual(rec["yields"], 1)
        with open(starts, encoding="utf-8") as handle:
            self.assertEqual(len(handle.read().splitlines()), 2)

    def test_yield_three_times_starves_and_needs_force(self) -> None:
        starts = os.path.join(self.dir, "starve-starts")
        script = self.write_script("starve", f"echo start >> '{starts}'\nsleep 30\n")
        repo = self.make_repo("starve-repo", script)
        result = self.gate(repo, "Z1")
        key = self.key8(result.stdout)
        self.addCleanup(self.cleanup_record, key)
        for expected in (1, 2, 3):
            self.wait_until(lambda expected=expected: self.line_count(starts) == expected)
            ticket = self.other_ticket()
            self.wait_until(lambda expected=expected: self.has_yields(key, expected))
            rec = self.record_for(key)
            assert rec is not None
            self.assertEqual(rec["state"], "starved" if expected == 3 else "queued")
            os.unlink(ticket)
        rec = self.wait_state(key, {"starved"})
        self.assertNotEqual(rec["exit_code"], 0)
        again = self.gate(repo, "Z1")
        self.assertEqual(again.returncode, 0)
        self.assertEqual(again.stdout.strip(), f"gate starved {key}")
        lock = self.hold_worker_lock()
        try:
            forced = self.gate(repo, "Z1", "--force")
            self.assertEqual(forced.stdout.strip(), f"gate queued {key}")
        finally:
            os.close(lock)
        with open(starts, encoding="utf-8") as handle:
            self.assertEqual(len(handle.read().splitlines()), 3)

    def test_failure_parsing_and_reuse_only_on_green(self) -> None:
        marker = os.path.join(self.dir, "fail-marker")
        script = self.write_script(
            "fail",
            f"if [ -e '{marker}' ]; then\n"
            "  echo 'FAIL suite-a exit 1'\n"
            "  echo 'FAILED tests/test_x.py::test_one'\n"
            "  exit 1\n"
            "fi\nexit 0\n",
        )
        repo = self.make_repo("fail-repo", script)
        lock = self.hold_worker_lock()
        try:
            result = self.gate(repo, "X1")
        finally:
            os.close(lock)
        key = self.key8(result.stdout)
        self.addCleanup(self.cleanup_record, key)
        self.assertEqual(self.run_worker(), 0)
        pass_rec = self.wait_state(key, {"pass"})
        common = str(pass_rec["repo"])
        full_key = str(pass_rec["key"])
        check_key = str(pass_rec["check_key"])
        with open(core.reuse_path(common, full_key), encoding="utf-8") as handle:
            self.assertRegex(handle.read(), r"^pass [0-9]{4}-[0-9]{2}-[0-9]{2}\n$")
        self.assertTrue(core.has_reuse(common, check_key))
        with open(marker, "w", encoding="utf-8"):
            pass
        lock = self.hold_worker_lock()
        try:
            forced = self.gate(repo, "X1", "--force")
        finally:
            os.close(lock)
        self.assertEqual(forced.stdout.strip(), f"gate queued {key}")
        self.assertEqual(self.run_worker(), 0)
        fail_rec = self.wait_state(key, {"fail"})
        self.assertIn("suite-a", fail_rec["failing"])
        self.assertIn("tests/test_x.py::test_one", fail_rec["failing"])
        self.assertFalse(os.path.exists(core.reuse_path(common, full_key)))
        self.assertFalse(core.has_reuse(common, check_key))

    def test_liveness_alive_dead_and_zombie(self) -> None:
        def reap(child: subprocess.Popen[bytes]) -> None:
            if child.poll() is None:
                child.kill()
            child.wait(timeout=10)

        live = subprocess.Popen(["sleep", "30"])
        self.addCleanup(reap, live)
        dead = subprocess.Popen(["true"])
        dead.wait()
        zombie = subprocess.Popen([sys.executable, "-c", "pass"])
        self.addCleanup(reap, zombie)
        deadline = time.time() + 10
        while not procs.is_zombie(zombie.pid) and time.time() < deadline:
            time.sleep(0.01)
        self.assertTrue(procs.is_zombie(zombie.pid))
        self.assertTrue(core.alive(live.pid))
        self.assertFalse(core.alive(dead.pid))
        self.assertFalse(core.alive(zombie.pid))

    def test_died_record_detection(self) -> None:
        script = self.write_script("died", "exit 0\n")
        repo = self.make_repo("died-repo", script)
        lock = self.hold_worker_lock()
        try:
            result = self.gate(repo, "D1")
        finally:
            os.close(lock)
        key = self.key8(result.stdout)
        self.addCleanup(self.cleanup_record, key)
        with self.patched_env():
            queued = self.record_for(key)
            assert queued is not None
            full_key = str(queued["key"])
            dead = subprocess.Popen(["true"])
            dead.wait()
            queued.update(state="running", pid=dead.pid, started=core.now_iso())
            core.write_record(full_key, queued)
            marked = core.read_record(full_key)
            assert marked is not None
            self.assertEqual(marked["state"], "died")
            self.assertIsNotNone(marked["ended"])


if __name__ == "__main__":
    unittest.main()
