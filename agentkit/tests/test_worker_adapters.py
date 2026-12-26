"""Adapter differences: deepseek (sessions, markers, providers, failover), glm row, qwen; RunRecord + file store."""
import json
import os
import tempfile
import unittest

from agentkit.adapters.local import FileRunStore
from agentkit.adapters.workers import deepseek_failover as fo
from agentkit.adapters.workers.base import footer
from agentkit.adapters.workers.deepseek import find_session, parse_provider_env, run_failed_text
from agentkit.ports.worker import ProcessResult
from agentkit.shared.run_record import RunRecord
from agentkit.tests.worker_fakes import ROOT, Harness


class Case(unittest.TestCase):
    def setUp(self):
        self.h = Harness()
        self.addCleanup(self.h.cleanup)

    def run_writes(self, text, code=0, session=None):
        def hook(argv, env):
            self.h.logs.append(argv[1] + ".log", text.encode())
            if session:
                self.h.session_file(session, "agent-ask %s --inbox" % argv[1])
            return ProcessResult(code)
        self.h.runner.on(("agent-run",), hook=hook)


class DeepseekSessions(Case):
    def test_scan_picks_newest_footer_match_since_start(self):
        self.h.session_file("old", "agent-ask ID1 --inbox", mtime=10)
        self.h.session_file("other", "unrelated", mtime=3000)
        self.h.session_file("own", "x agent-ask ID1 --inbox y", mtime=2500)
        self.h.session_file("legacy", "agent-ask ID1 --inbox", mtime=2400, legacy=True)
        self.assertEqual(find_session(self.h.home, ROOT, 1000, "agent-ask ID1 --inbox"), "own")
        self.assertEqual(find_session(self.h.home, ROOT, 2450, "agent-ask ID1 --inbox"), "own")
        self.assertEqual(find_session(self.h.home, ROOT, 2600, "agent-ask ID1 --inbox"), "")

    def test_start_failure_marker_and_no_session(self):
        self.run_writes("Execution failed before a session was created.\n", code=1)
        self.h.session_file("unrelated", "other run")
        self.assertEqual(self.h.launch("deepseek", "ID1", "p"), 1)
        out = self.h.logs.text("ID1.out")
        self.assertNotIn("session:", out)
        self.assertIn("FAILED: deepcode start failed (no session created)\n", out)
        self.assertTrue(out.endswith("usage: unavailable (no session)\n"))

    def test_resume_of_unknown_session(self):
        self.h.logs.files["ID1.log"] = b"earlier\nExecution failed before a session was created.\n"
        self.run_writes('--- agent-run resume x\nNo saved session found with ID "ghost".\n', code=1)
        self.assertEqual(self.h.launch("deepseek", "ID1", "--resume", "ghost", "again"), 1)
        out = self.h.logs.text("ID1.out")
        self.assertIn("FAILED: deepcode resume failed (unknown session)\n", out)
        self.assertNotIn("session: ghost", out)

    def test_run_failure_classes(self):
        self.assertEqual(run_failed_text("Execution failed: HTTP 502\n", 3, 1),
                         "deepcode run failed after 3s exit 1 (provider error (retryable)): Execution failed: HTTP 502")
        self.assertEqual(run_failed_text("x\nExecution failed before a session was created.\n", 5, 1),
                         "deepcode run failed after 5s exit 1 (provider error (retryable)): "
                         "Execution failed before a session was created.")
        self.assertEqual(run_failed_text("boom\n", 0, 3),
                         "deepcode run failed after 0s exit 3 (local failure): no error line in log")

    def test_run_failure_marker_uses_elapsed(self):
        def hook(argv, env):
            self.h.logs.append("ID1.log", b"Execution failed: HTTP 502\n")
            self.h.session_file("s1", "agent-ask ID1 --inbox")
            self.h.clock.t += 42
            return ProcessResult(1)
        self.h.runner.on(("agent-run",), hook=hook)
        self.h.launch("deepseek", "ID1", "p")
        out = self.h.logs.text("ID1.out")
        self.assertIn("FAILED: deepcode run failed after 42s exit 1 (provider error (retryable)): "
                      "Execution failed: HTTP 502\n", out)
        strike = self.h.runner.called(("provider.py", "strike"))[0][0]
        self.assertEqual(strike[3:], ["--name", "default", "--reason", "http 5xx", "--label", "agent-deepseek"])

    def test_timeout_strike_and_exit_0_has_no_marker(self):
        self.run_writes("Execution failed: Request timed out\n", code=2, session="s1")
        self.h.launch("deepseek", "ID1", "--provider", "gw", "p")
        strike = self.h.runner.called(("provider.py", "strike"))[0][0]
        self.assertEqual(strike[4:8], ["gw", "--reason", "timeout", "--label"])
        h = self.h = Harness()
        self.addCleanup(h.cleanup)
        self.run_writes("Execution failed: HTTP 502\n", code=0, session="s1")
        h.launch("deepseek", "ID1", "p")
        self.assertNotIn("FAILED", h.logs.text("ID1.out"))
        self.assertEqual(h.runner.called(("provider.py", "strike")), [])


class DeepseekProviders(Case):
    def test_profile_env_reaches_worker_only(self):
        self.h.env["AGENT_KIT_PROVIDER_KEY"] = "stale"
        self.h.runner.on(("provider.py", "env"), out="AGENT_KIT_PROVIDER_BASE_URL='https://gw/v1'\n"
                         "AGENT_KIT_PROVIDER_MODEL=pm\nAGENT_KIT_PROVIDER_KEY='sk-1 2'\n")
        self.h.launch("deepseek", "ID1", "--provider", "gw", "p")
        env = self.h.agent_run_env()
        self.assertEqual((env["DEEPCODE_BASE_URL"], env["DEEPCODE_API_KEY"], env["DEEPCODE_MODEL"]),
                         ("https://gw/v1", "sk-1 2", "pm"))
        self.assertNotIn("AGENT_KIT_PROVIDER_KEY", env)
        self.assertNotIn("sk-1 2", " ".join(self.h.agent_run()))

    def test_profile_failure_exits_2(self):
        self.h.runner.on(("provider.py", "env"), code=2)
        self.assertEqual(self.h.launch("deepseek", "ID1", "--provider", "gw", "p"), 2)
        self.assertEqual(self.h.runner.called(("agent-run",)), [])

    def test_provider_not_allowed(self):
        self.h.runner.on(("provider.py", "allowed"), code=1)
        self.assertEqual(self.h.launch("deepseek", "ID1", "p"), 2)
        self.assertEqual(self.h.err.getvalue(), "agent-deepseek: provider default: not allowed in this repo\n")

    def test_model_carried_only_with_same_provider(self):
        self.h.store.records["ID1"] = {"model": "m1", "provider": "gw"}
        self.h.runner.on(("provider.py", "env"), out="AGENT_KIT_PROVIDER_MODEL=other-model\n")
        self.h.launch("deepseek", "ID1", "--resume", "s1", "--provider", "other", "p")
        self.assertEqual(self.h.agent_run_env()["DEEPCODE_MODEL"], "other-model")

    def test_provider_flag_conflicts(self):
        self.assertEqual(self.h.launch("deepseek", "ID1", "--provider", "a", "--providers", "b", "p"), 2)
        self.assertEqual(self.h.err.getvalue(), "agent-deepseek: --provider and --providers are mutually exclusive\n")
        h = self.h = Harness()
        self.addCleanup(h.cleanup)
        self.assertEqual(h.launch("deepseek", "ID1", "--providers", "A,", "p"), 2)
        self.assertEqual(h.err.getvalue(), "agent-deepseek: invalid providers list\n")

    def test_resume_on_down_provider_exits_75(self):
        self.h.runner.on(("provider.py", "status"), code=3)
        self.assertEqual(self.h.launch("deepseek", "ID1", "--resume", "s1", "--providers", "a,b", "p"), 75)
        self.assertEqual(self.h.logs.text("ID1.out"), "provider default down; cannot resume on it\n")

    def test_parse_provider_env(self):
        self.assertEqual(parse_provider_env("A='x\ny'\nB=2\n"), {"A": "x\ny", "B": "2"})


class Failover(Case):
    def attempts(self, results):
        """Relaunch fake: each attempt appends its output to <ID>.out and returns the next status."""
        seq = list(results)

        def hook(argv, env):
            code, text = seq.pop(0)
            self.h.logs.append("ID1.out", text.encode())
            return ProcessResult(code)
        self.h.runner.on(("agent-x",), hook=hook)

    def test_down_provider_skipped_then_next_succeeds(self):
        self.h.runner.on(("provider.py", "plan"), out="a\nb\n")
        self.h.runner.on(("provider.py", "probe"), hook=lambda argv, env: ProcessResult(
            3 if argv[argv.index("--name") + 1] == "a" else 0, b"agent-deepseek: provider a down (dns)\n"))
        self.attempts([(0, "ok\nusage: output=5\n")])
        self.assertEqual(self.h.launch("deepseek", "ID1", "--model", "m", "--providers", "a,b", "p"), 0)
        relaunch = self.h.runner.called(("agent-x",))
        self.assertEqual(relaunch[0][0][1:], ["ID1", "--provider", "b", "--model", "m", "p"])
        self.assertEqual(relaunch[0][1]["AGENT_KIT_FAILOVER_APPEND"], "0")
        self.assertEqual(self.h.err.getvalue(), "agent-deepseek: provider a down (dns)\n")

    def test_retry_once_then_next_provider_appends(self):
        self.h.runner.on(("provider.py", "plan"), out="default\nb\n")
        probes = iter([0, 3, 0])
        self.h.runner.on(("provider.py", "probe"), hook=lambda argv, env: ProcessResult(
            next(probes), b"agent-deepseek: provider default down (http 5xx)"))
        self.attempts([(1, "Execution failed: HTTP 503\nusage: unavailable\n"),
                       (1, "Execution failed: HTTP 503\nusage: model=m output=0\n"),
                       (0, "fine\nusage: output=9\n")])
        self.assertEqual(self.h.launch("deepseek", "ID1", "--providers", "default,b", "p"), 0)
        calls = self.h.runner.called(("agent-x",))
        self.assertEqual([c[0][1:3] for c in calls], [["ID1", "p"], ["ID1", "p"], ["ID1", "--provider"]])
        self.assertEqual([c[1]["AGENT_KIT_FAILOVER_APPEND"] for c in calls], ["0", "1", "1"])
        out = self.h.logs.text("ID1.out")
        self.assertIn("provider default: http 5xx; retrying once\n", out)
        self.assertIn("provider default down (http 5xx); retrying on b\n", out)

    def test_no_usable_provider_exits_75(self):
        self.h.runner.on(("provider.py", "plan"), out="a\n")
        self.h.runner.on(("provider.py", "status"), code=3)
        self.attempts([(1, "usage: unavailable\n")])
        self.assertEqual(self.h.launch("deepseek", "ID1", "--providers", "a", "p"), 75)
        out = self.h.logs.text("ID1.out")
        self.assertTrue(out.endswith("provider a down (provider failure repeated)\n"
                                     "agent-deepseek: no usable provider (a)\n"), out)

    def test_attempt_refused_and_failure_with_output_pass_through(self):
        self.h.runner.on(("provider.py", "plan"), out="a\n")
        self.attempts([(75, "")])
        self.assertEqual(self.h.launch("deepseek", "ID1", "--providers", "a", "p"), 75)
        h = self.h = Harness()
        self.addCleanup(h.cleanup)
        h.runner.on(("provider.py", "plan"), out="a\n")
        self.attempts([(4, "usage: output=3\n")])
        self.assertEqual(h.launch("deepseek", "ID1", "--providers", "a", "p"), 4)

    def test_plan_usage_error_exits_2(self):
        self.h.runner.on(("provider.py", "plan"), code=2)
        self.assertEqual(self.h.launch("deepseek", "ID1", "--providers", "a", "p"), 2)

    def test_helpers(self):
        self.assertEqual(fo.drop_providers(["ID", "--providers", "a", "--model", "m", "p"]), ["ID", "--model", "m", "p"])
        self.assertTrue(fo.no_output("usage: model=x output=0 reasoning=0"))
        self.assertFalse(fo.no_output("usage: output=07"))
        self.assertEqual(fo.probe_reason("x: provider a down (dns fail)"), "dns fail")
        self.assertEqual(fo.failure_kind("a\nExecution failed: HTTP 504 x"), "http 5xx")
        self.assertEqual(fo.failure_kind(" Execution failed: HTTP 504"), "")

    def test_health_reason(self):
        cache = tempfile.mkdtemp()
        self.addCleanup(lambda: __import__("shutil").rmtree(cache))
        with open(os.path.join(cache, "provider-health.json"), "w") as handle:
            json.dump({"a": {"reason": "dns"}, "b": []}, handle)
        env = {"AGENT_KIT_CACHE": cache}
        self.assertEqual([fo.health_reason(env, n) for n in ("a", "b", "c")],
                         ["dns", "provider failure repeated", "provider failure repeated"])


class GlmRow(Case):
    def test_gate_and_root_come_before_flag_parsing(self):
        self.h.runner.on(("agent-kit", "root"), code=2)
        self.assertEqual(self.h.launch("glm", "--help"), 2)
        self.assertEqual(self.h.out.getvalue(), "")

    def test_not_allowed(self):
        self.h.runner.on(("agent-kit", "config", "agents.allowed"), out="deepseek\n")
        self.assertEqual(self.h.launch("glm", "ID1", "p"), 3)
        self.assertEqual(self.h.err.getvalue(), "agent-glm: not in agents.allowed for %s\n" % ROOT)

    def test_preset_model_env_and_override(self):
        self.h.launch("glm", "ID1", "p")
        argv, env = self.h.agent_run(), self.h.agent_run_env()
        self.assertEqual(argv[4:8], ["--launcher", "agent-deepseek", "--model", "zai-org/glm-5.3-flash"])
        self.assertEqual((env["AGENT_RUN_AGENT"], env["DEEPCODE_MODEL"]), ("glm", "zai-org/glm-5.3-flash"))
        self.assertNotIn("AGENT_DEEPSEEK_AGENT", env)
        self.assertEqual(len(self.h.runner.called(("agent-kit", "config", "agents.allowed"))), 1)
        h = self.h = Harness()
        self.addCleanup(h.cleanup)
        h.launch("glm", "ID1", "--model", "other", "p")
        self.assertEqual(h.agent_run_env()["DEEPCODE_MODEL"], "other")


class Qwen(Case):
    def test_exec_argv(self):
        self.assertEqual(self.h.launch("qwen", "Q1", "--role", "review", "--model", "qm", "--minutes", "3", "p"), 0)
        self.assertEqual(self.h.agent_run(), [
            "agent-run", "Q1", "--role", "review", "--minutes", "3", "--model", "qm", "--launcher", "agent-qwen",
            "--jail", "--", "qwen", "p" + footer("Q1"), "-m", "qm", "--yolo", "--sandbox", "sandbox-exec", "-o",
            "stream-json"])
        self.assertEqual(len(self.h.runner.calls), 2)  # root + gate only: no post-run, usage or notify
        self.assertEqual(self.h.dirs, [])

    def test_empty_model_keeps_dash_m(self):
        self.h.launch("qwen", "Q1", "--model", "", "p")
        argv = self.h.agent_run()
        self.assertNotIn("--model", argv)
        self.assertEqual(argv[argv.index("-m") + 1], "")

    def test_parse_errors(self):
        cases = [(["Q1", "--zzz"], 2, "unknown option --zzz\n", ""), (["Q1", "--role"], 2, "", "usage: agent-qwen"),
                 (["Q1", "--role", "boss", "p"], 2, "", "invalid role\n"), (["Q1", "--minutes"], 1, "", "unbound"),
                 (["--help"], 2, "no prompt\n", "")]
        for args, code, out, err in cases:
            h = Harness()
            self.addCleanup(h.cleanup)
            self.assertEqual(h.launch("qwen", *args), code, args)
            self.assertEqual(h.out.getvalue(), out, args)
            self.assertIn(err, h.err.getvalue(), args)
            self.assertEqual(h.runner.calls, [], args)

    def test_not_allowed(self):
        self.h.runner.on(("agent-kit", "config", "agents.allowed"), out="glm\n")
        self.assertEqual(self.h.launch("qwen", "Q1", "p"), 3)
        self.assertEqual(self.h.runner.execs, [])


class Records(unittest.TestCase):
    def test_run_record(self):
        self.assertEqual(RunRecord.parse("[1]").data, {})
        self.assertEqual(RunRecord.parse("{bad").data, {})
        record = RunRecord({"model": "m", "capMinutes": 7, "effort": True, "cwd": "/a"})
        self.assertEqual(record.carried(), {"model": "m", "effort": "", "capMinutes": "7", "provider": ""})
        self.assertTrue(record.belongs_to("/a"))
        self.assertFalse(record.belongs_to("/b"))
        self.assertTrue(RunRecord({"cwd": 3}).belongs_to("/b"))

    def test_file_store(self):
        runs = tempfile.mkdtemp()
        self.addCleanup(lambda: __import__("shutil").rmtree(runs))
        store = FileRunStore(runs)
        self.assertEqual(store.load_run("X").data, {})
        with open(store.run_path("X"), "w") as handle:
            handle.write('{"id": "X"}')
        self.assertEqual(store.load_run("X").data, {"id": "X"})
        with open(store.run_path("Y"), "wb") as handle:
            handle.write(b"\xff")
        self.assertEqual(store.load_run("Y").data, {})


if __name__ == "__main__":
    unittest.main()
