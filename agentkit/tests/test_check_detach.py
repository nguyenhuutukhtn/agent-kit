import datetime
import json
import os
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from typing import Any

from agentkit.cli import check_detach as cd
from agentkit.shared import procs

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))


class DetachTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.dir = os.path.realpath(self.tmp.name)
        subprocess.run(["git", "init", "-q", self.dir], check=True)
        self.env = dict(
            os.environ,
            AGENT_RUNS_DIR=os.path.join(self.dir, "runs"),
            PYTHONPATH=ROOT,
            AGENT_CHAIN_WAIT_POLL_SECONDS="0.1",
            AGENT_CHAIN_WAIT_REGISTER_SECONDS="1",
        )
        self.log = os.path.join(self.dir, "build", "logs", "T.detach.txt")
        self.marker = os.path.join(self.dir, "pr-ran")

    def start(self, check: list[str], pr: bool = True) -> dict[str, Any]:
        args = ["start", "T", self.log, json.dumps(check)]
        if pr:
            args += ["--pr-cmd", json.dumps(["sh", "-c", f"touch '{self.marker}'; echo https://example.test/pr/1"])]
        cmd = [sys.executable, "-m", "agentkit.cli.check_detach", *args]
        subprocess.run(cmd, cwd=self.dir, env=self.env, check=True, capture_output=True)
        return self.record()

    def record(self) -> dict[str, Any]:
        with open(os.path.join(self.dir, "runs", "checks", "T.json")) as f:
            data: Any = json.load(f)
        return data

    def until(self, state: str, seconds: float = 10) -> dict[str, Any]:
        end = time.time() + seconds
        while time.time() < end:
            rec = self.record()
            if rec["state"] == state:
                return rec
            time.sleep(0.1)
        self.fail(f"state {state} not reached: {self.record()}")

    def read(self) -> dict[str, Any] | None:
        old = os.environ.get("AGENT_RUNS_DIR")
        os.environ["AGENT_RUNS_DIR"] = self.env["AGENT_RUNS_DIR"]
        try:
            return cd.read("T")
        finally:
            if old is None:
                del os.environ["AGENT_RUNS_DIR"]
            else:
                os.environ["AGENT_RUNS_DIR"] = old

    def test_survives_parent_exit_then_pass_runs_pr(self):
        rec = self.start(["sh", "-c", "sleep 1; echo checked"])  # the starting process has already exited
        self.assertEqual(rec["state"], "running")
        os.kill(rec["pid"], 0)
        done = self.until("pass")
        self.assertEqual(done["pr_url"], "https://example.test/pr/1")
        self.assertTrue(os.path.exists(self.marker))
        with open(self.log) as f:
            self.assertIn("checked", f.read())

    def test_fail_skips_pr(self):
        self.start(["sh", "-c", "exit 3"])
        self.assertEqual(self.until("fail")["pr_url"], None)
        self.assertFalse(os.path.exists(self.marker))

    def _reap(self, child: subprocess.Popen[bytes]) -> None:
        if child.poll() is None:
            child.kill()
        child.wait(timeout=10)

    def test_liveness_alive_dead_and_zombie(self):
        live = subprocess.Popen(["sleep", "30"])
        self.addCleanup(self._reap, live)
        dead = subprocess.Popen(["true"])
        dead.wait()
        zombie = subprocess.Popen([sys.executable, "-c", "pass"])
        self.addCleanup(self._reap, zombie)
        deadline = time.time() + 10
        while not procs.is_zombie(zombie.pid) and time.time() < deadline:
            time.sleep(0.01)
        self.assertTrue(procs.is_zombie(zombie.pid))
        directory = os.path.join(self.dir, "runs", "checks")
        os.makedirs(directory, exist_ok=True)

        def state_for(pid: int) -> str:
            with open(os.path.join(directory, "T.json"), "w") as f:
                json.dump(
                    {
                        "id": "T",
                        "state": "running",
                        "pid": pid,
                        "repo": cd.repo_key(self.dir),
                        "started": datetime.datetime.now(datetime.UTC).isoformat(),
                    },
                    f,
                )
            rec = self.read()
            assert rec is not None
            return str(rec["state"])

        self.assertEqual(state_for(live.pid), "running")
        self.assertEqual(state_for(dead.pid), "died")
        self.assertEqual(state_for(zombie.pid), "died")

    def test_killed_check_is_died(self):
        rec = self.start(["sh", "-c", "sleep 30"])
        os.killpg(rec["pid"], signal.SIGKILL)
        time.sleep(0.3)
        rec = self.read()
        self.assertIsNotNone(rec)
        assert rec is not None
        self.assertEqual(rec["state"], "died")

    def test_waiter_wakes_on_finished_check(self):
        self.start(["sh", "-c", "sleep 1"])
        p = subprocess.run(
            [sys.executable, "-m", "agentkit.cli.check_detach", "wait", "--all", "--minutes", "1"],
            cwd=self.dir,
            env=self.env,
            capture_output=True,
            text=True,
            timeout=30,
        )
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn("T check pass", p.stdout)
        self.assertIn(self.log, p.stdout)

    def test_waiter_reports_died_and_fail(self):
        self.start(["sh", "-c", "exit 1"])
        self.until("fail")
        p = subprocess.run(
            [sys.executable, "-m", "agentkit.cli.check_detach", "wait", "T"],
            cwd=self.dir,
            env=self.env,
            capture_output=True,
            text=True,
            timeout=30,
        )
        self.assertEqual(p.returncode, 8, p.stderr)

    def wait(self, *args: str, timeout: int = 30) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, "-m", "agentkit.cli.check_detach", "wait", *args],
            cwd=self.dir,
            env=self.env,
            capture_output=True,
            text=True,
            timeout=timeout,
        )

    def test_wait_without_id_prints_usage(self):
        for args in ([], ["--minutes", "1"]):
            p = self.wait(*args)
            self.assertEqual(p.returncode, 2)
            self.assertIn("usage:", p.stderr)

    def test_wait_rejects_unknown_flags_and_bad_minutes(self):
        for args in (
            ["T", "--bogus"],
            ["--all", "--bogus"],
            ["T", "--minutes"],
            ["--all", "--minutes"],
            ["T", "--minutes", "abc"],
            ["--all", "--minutes", "0"],
            ["T", "--minutes", "-5"],
        ):
            p = self.wait(*args, timeout=5)
            self.assertEqual(p.returncode, 2, (args, p.stderr))
            self.assertIn("usage:", p.stderr, args)

    def test_explicit_id_reports_old_finished_check(self):
        self.start(["sh", "-c", "exit 0"], pr=False)
        self.until("pass")
        time.sleep(0.2)
        rec = self.record()
        rec["finished"] = "2020-01-01T00:00:00+00:00"
        cd.os.environ["AGENT_RUNS_DIR"] = self.env["AGENT_RUNS_DIR"]
        try:
            cd.write(rec)
        finally:
            del cd.os.environ["AGENT_RUNS_DIR"]
        self.assertEqual(self.wait("T").returncode, 0)
        p = self.wait("--all", "--new", "--minutes", "1")
        self.assertEqual(p.returncode, 2)  # old finished: not watched

    def _live_chain(self) -> subprocess.Popen[bytes]:
        chain = subprocess.Popen(["sleep", "20"])
        self.addCleanup(chain.kill)
        chains = os.path.join(self.dir, "runs", "chains")
        os.makedirs(chains, exist_ok=True)
        with open(os.path.join(chains, "C.json"), "w") as f:
            json.dump(
                {
                    "id": "C",
                    "state": "RUNNING",
                    "pid": chain.pid,
                    "repo": cd.repo_key(self.dir),
                    "started": datetime.datetime.now(datetime.UTC).isoformat(),
                },
                f,
            )
        return chain

    def _wait_all_proc(self, poll: str) -> subprocess.Popen[str]:
        self.env["AGENT_CHAIN_WAIT_POLL_SECONDS"] = poll
        return subprocess.Popen(
            [sys.executable, "-m", "agentkit.cli.check_detach", "wait", "--all", "--minutes", "1"],
            cwd=self.dir,
            env=self.env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )

    def test_wait_all_reports_check_finished_between_polls(self):
        # a live chain keeps the wait going while a check starts and ends between two polls
        self._live_chain()
        waiter = self._wait_all_proc("3")
        time.sleep(0.5)
        self.start(["sh", "-c", "exit 0"], pr=False)
        self.until("pass")
        out, err = waiter.communicate(timeout=30)
        self.assertIn("T check pass", out, err)

    def _chain(self, state: str) -> None:
        chains = os.path.join(self.dir, "runs", "chains")
        os.makedirs(chains, exist_ok=True)
        with open(os.path.join(chains, "T.json"), "w") as f:
            json.dump(
                {"id": "T", "state": state, "repo": cd.repo_key(self.dir), "started": "2020-01-01T00:00:00+00:00"}, f
            )

    def test_explicit_id_prefers_running_check_over_terminal_chain(self):
        self._chain("READY")
        self.start(["sh", "-c", "sleep 1; exit 0"], pr=False)
        p = self.wait("T", "--minutes", "1")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn("T check pass", p.stdout)

    def test_explicit_id_watches_check_while_chain_running(self):
        self._chain("running")
        self.start(["sh", "-c", "sleep 1; exit 0"], pr=False)
        p = self.wait("T", "--minutes", "1")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn("T check pass", p.stdout)

    def _gate(
        self, key: str, ident: str, state: str, duration: float = 1.5, ended: str | None = None
    ) -> dict[str, Any]:
        directory = os.path.join(self.dir, "runs", "test-gate")
        os.makedirs(directory, exist_ok=True)
        now = datetime.datetime.now(datetime.UTC).isoformat()
        terminal = state not in ("queued", "running")
        rec: dict[str, Any] = {
            "key": key,
            "id": ident,
            "state": state,
            "duration": duration,
            "log": os.path.join(self.dir, "build", "logs", ident + ".gate.txt"),
            "enqueued": now,
            "ended": (now if ended is None else ended) if terminal else ended,
        }
        if state == "running":
            rec["pid"] = os.getpid()
        with open(os.path.join(directory, key + ".json"), "w") as f:
            json.dump(rec, f)
        return rec

    def test_waiter_reports_gate_states_and_exit_codes(self) -> None:
        for state, code in (("pass", 0), ("fail", 8), ("starved", 10), ("died", 9)):
            with self.subTest(state=state):
                self._gate("k", "G", state)
                p = self.wait("G", "--minutes", "1")
                self.assertEqual(p.returncode, code, p.stderr)
                self.assertIn(f"gate G {state} 1.5s {os.path.join(self.dir, 'build', 'logs', 'G.gate.txt')}", p.stdout)

    def test_wait_all_reports_fresh_gate_and_ignores_old(self) -> None:
        self._gate("k", "G", "pass")
        p = self.wait("--all", "--minutes", "1")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn("gate G pass", p.stdout)
        self._gate("k", "G", "pass", ended="2020-01-01T00:00:00+00:00")
        old = self.wait("--all", "--new", "--minutes", "1")
        self.assertEqual(old.returncode, 2, old.stderr)

    def test_wait_all_wakes_on_gate_finished_between_polls(self) -> None:
        self._live_chain()
        self._gate("k", "G", "queued")
        waiter = self._wait_all_proc("0.1")
        time.sleep(0.3)
        self._gate("k", "G", "pass")
        out, err = waiter.communicate(timeout=30)
        self.assertEqual(waiter.returncode, 0, err)
        self.assertIn("gate G pass", out)

    def test_dead_gate_worker_pid_is_died_for_wait(self) -> None:
        rec = self._gate("kd", "GD", "running")
        proc = subprocess.Popen(["true"])
        proc.wait()
        rec["pid"] = proc.pid
        directory = os.path.join(self.dir, "runs", "test-gate")
        with open(os.path.join(directory, "kd.json"), "w") as f:
            json.dump(rec, f)
        p = self.wait("GD", "--minutes", "1")
        self.assertEqual(p.returncode, 9, p.stderr)
        self.assertIn("gate GD died", p.stdout)

    def test_wait_all_without_new_reports_fresh_finished_check(self):
        self.start(["sh", "-c", "exit 0"], pr=False)
        self.until("pass")
        time.sleep(0.2)
        p = self.wait("--all", "--minutes", "1")
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertIn("T check pass", p.stdout)


if __name__ == "__main__":
    unittest.main()
