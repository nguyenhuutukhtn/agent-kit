"""Shared worker flow (agentkit.adapters.workers.base) with fake ports: args, gate, resume, prompt, argv, post-run."""
import unittest

from agentkit.adapters.workers.base import current_run_text, footer, last_session
from agentkit.ports.worker import ProcessResult
from agentkit.tests.worker_fakes import ROOT, Harness

FOOTER_START = "\n\nCheck the PM inbox only by prefixing a command you already run: agent-ask ID1 --inbox; <command>"


class Case(unittest.TestCase):
    def setUp(self):
        self.h = Harness()
        self.addCleanup(self.h.cleanup)

    def run_writes(self, text, code=0):
        """agent-run fake: write <ID>.log like the real one, then exit with code."""
        def hook(argv, env):
            run_id = argv[1]
            self.h.logs.append(run_id + ".log", text.encode())
            return ProcessResult(code)
        self.h.runner.on(("agent-run",), hook=hook)


class ParseArgs(Case):
    def check(self, args, code, err="", out=""):
        self.assertEqual(self.h.launch("deepseek", *args), code)
        self.assertEqual(self.h.err.getvalue(), err)
        self.assertEqual(self.h.out.getvalue(), out)
        self.assertEqual(self.h.runner.called(("agent-run",)), [])

    def test_bad_id(self):
        self.check(["a/b", "p"], 2, "bad ID: a/b\n")

    def test_missing_value(self):
        self.check(["ID1", "--resume"], 2, "missing value for --resume\n")

    def test_empty_value(self):
        self.check(["ID1", "--resume", "", "p"], 2, "missing value for --resume\n")

    def test_unknown_flag(self):
        self.check(["ID1", "--zzz", "p"], 2, "unknown flag --zzz\n")

    def test_invalid_role_and_effort(self):
        self.check(["ID1", "--role", "boss", "p"], 2, "invalid role: boss\n")
        self.h = Harness()
        self.check(["ID1", "--effort", "medium", "p"], 2, "invalid effort: medium\n")

    def test_no_prompt_on_stdout(self):
        self.check(["--help"], 2, out="no prompt\n")

    def test_no_root_passes_status(self):
        self.h.runner.on(("agent-kit", "root"), code=2)
        self.check(["ID1", "p"], 2)


class AllowGate(Case):
    def test_not_allowed_exits_3_before_anything_runs(self):
        self.h.runner.on(("agent-kit", "config", "agents.allowed"), out="codex\n")
        self.assertEqual(self.h.launch("deepseek", "ID1", "p"), 3)
        self.assertEqual(self.h.err.getvalue(), "agent-deepseek: not in agents.allowed for %s\n" % ROOT)
        self.assertEqual(self.h.runner.called(("agent-run",)), [])
        self.assertEqual(self.h.logs.files, {})

    def test_config_failure_is_not_allowed(self):
        self.h.runner.on(("agent-kit", "config", "agents.allowed"), code=1, out="deepseek\n")
        self.assertEqual(self.h.launch("deepseek", "ID1", "p"), 3)

    def test_env_agent_name_is_gated_and_cleared(self):
        self.h.env["AGENT_DEEPSEEK_AGENT"] = "other"
        self.assertEqual(self.h.launch("deepseek", "ID1", "p"), 3)
        self.assertEqual(self.h.err.getvalue(), "agent-other: not in agents.allowed for %s\n" % ROOT)
        self.assertNotIn("AGENT_DEEPSEEK_AGENT", self.h.env)


class Resume(Case):
    def test_last_uses_last_valid_session_line(self):
        self.h.logs.files["ID1.log"] = b"session: s1\nsession: bad/id\nx\nsession: s2 \n"
        self.assertEqual(self.h.launch("deepseek", "ID1", "--resume", "last", "p"), 0)
        argv = self.h.agent_run()
        self.assertEqual(argv[argv.index("deepcode"):argv.index("deepcode") + 4], ["deepcode", "-x", "-r", "s2"])
        self.assertIn("--append", argv)

    def test_last_without_session_exits_2(self):
        self.assertEqual(self.h.launch("deepseek", "ID1", "--resume", "last", "p"), 2)
        self.assertEqual(self.h.err.getvalue(), "agent-deepseek: no session recorded for ID1\n")
        self.assertEqual(self.h.runner.called(("agent-run",)), [])

    def test_carries_model_effort_cap_provider(self):
        self.h.store.records["ID1"] = {"cwd": ROOT, "model": "m1", "effort": "high", "capMinutes": 7,
                                       "provider": "gw"}
        self.h.runner.on(("provider.py", "env"), out="AGENT_KIT_PROVIDER_BASE_URL=u\nAGENT_KIT_PROVIDER_KEY=k\n")
        self.h.launch("deepseek", "ID1", "--resume", "s1", "p")
        argv = self.h.agent_run()
        self.assertEqual(argv[1:13], ["ID1", "--minutes", "7", "--launcher", "agent-deepseek", "--model", "m1",
                                      "--effort", "high", "--provider", "gw", "--append"])
        env = self.h.agent_run_env()
        self.assertEqual((env["DEEPCODE_MODEL"], env["DEEPCODE_REASONING_EFFORT"]), ("m1", "high"))

    def test_explicit_flags_win(self):
        self.h.store.records["ID1"] = {"model": "m1", "effort": "high", "capMinutes": 7}
        self.h.launch("deepseek", "ID1", "--resume", "s1", "--model", "m2", "--effort", "low", "--minutes", "3", "p")
        argv = self.h.agent_run()
        self.assertEqual(argv[2:10], ["--minutes", "3", "--launcher", "agent-deepseek", "--model", "m2", "--effort",
                                      "low"])

    def test_record_of_other_repo_is_ignored(self):
        self.h.store.records["ID1"] = {"cwd": "/elsewhere", "model": "m1", "capMinutes": 7}
        self.h.launch("deepseek", "ID1", "--resume", "s1", "p")
        self.assertIn("agent-deepseek: ignoring registry of ID1 from another repo (/elsewhere)", self.h.err.getvalue())
        self.assertEqual(self.h.agent_run()[2:4], ["--minutes", "20"])
        self.assertNotIn("DEEPCODE_MODEL", self.h.agent_run_env())

    def test_invalid_carried_provider_exits_2(self):
        self.h.store.records["ID1"] = {"provider": "Bad!"}
        self.assertEqual(self.h.launch("deepseek", "ID1", "--resume", "s1", "p"), 2)
        self.assertEqual(self.h.err.getvalue(), "agent-deepseek: provider Bad!: invalid name\n")

    def test_bad_cap_and_bool_fields_are_not_carried(self):
        self.h.store.records["ID1"] = {"capMinutes": True, "effort": "medium"}
        self.h.launch("deepseek", "ID1", "--resume", "s1", "p")
        self.assertEqual(self.h.agent_run()[2:5], ["--minutes", "20", "--launcher"])
        self.assertNotIn("DEEPCODE_REASONING_EFFORT", self.h.agent_run_env())


class Prompt(Case):
    def prompt(self):
        argv = self.h.agent_run()
        return argv[argv.index("-p") + 1]

    def test_footer(self):
        text = footer("ID1")
        self.assertTrue(text.startswith(FOOTER_START))
        self.assertIn('Missing information? Run: agent-ask ID1 "<question>"', text)
        self.assertTrue(text.endswith("never cutting validation, error handling or tests."))
        self.assertEqual(text.count("\n"), 7)

    def test_fresh_prompt_gets_addendum_and_footer(self):
        del self.h.env["AGENT_KIT_NO_ADDENDUM"]
        self.h.runner.on(("models.py", "addendum"), out="ADD\n\n", err="addendum: deepseek/m1\n")
        self.h.launch("deepseek", "ID1", "--model", "m1", "--role", "review", "task")
        self.assertEqual(self.prompt(), "task\n\nADD" + footer("ID1"))
        self.assertEqual(self.h.err.getvalue(), "agent-deepseek: addendum deepseek/m1 (4 chars)\n")
        call = self.h.runner.called(("models.py", "addendum"))[0][0]
        self.assertEqual(call[2:], ["addendum", "--tool", "deepseek", "--model", "m1", "--provider", "", "--role",
                                    "review"])

    def test_addendum_failure_is_skipped(self):
        del self.h.env["AGENT_KIT_NO_ADDENDUM"]
        self.h.runner.on(("models.py", "addendum"), code=1, out="x", err="boom\nmore\n")
        self.h.launch("deepseek", "ID1", "task")
        self.assertEqual(self.prompt(), "task" + footer("ID1"))
        self.assertEqual(self.h.err.getvalue(), "agent-deepseek: registry addendum skipped: boom\n")

    def test_no_addendum_when_disabled_or_resuming(self):
        self.h.launch("deepseek", "ID1", "task")
        self.assertEqual(self.prompt(), "task" + footer("ID1"))
        self.assertEqual(self.h.runner.called(("models.py",)), [])
        h2 = self.h = Harness(env={"AGENT_KIT_NO_ADDENDUM": ""})
        self.addCleanup(h2.cleanup)
        h2.launch("deepseek", "ID1", "--resume", "s1", "task")
        self.assertEqual(h2.runner.called(("models.py",)), [])


class AgentRunArgv(Case):
    def test_fresh_argv(self):
        self.h.launch("deepseek", "ID1", "--role", "coding", "--effort", "max", "--model", "m", "--minutes", "9", "p")
        self.assertEqual(self.h.agent_run(), [
            "agent-run", "ID1", "--role", "coding", "--minutes", "9", "--launcher", "agent-deepseek", "--model", "m",
            "--effort", "max", "--jail", "--", "deepcode", "-x", "-p", "p" + footer("ID1")])
        self.assertEqual(self.h.dirs, [ROOT])

    def test_ambient_worker_env_cleared(self):
        self.h.env.update(REASONING_EFFORT="x", MODEL="y", DEEPCODE_MODEL="z", DEEPCODE_REASONING_EFFORT="w")
        self.h.launch("deepseek", "ID1", "p")
        env = self.h.agent_run_env()
        for name in ("REASONING_EFFORT", "MODEL", "DEEPCODE_MODEL", "DEEPCODE_REASONING_EFFORT"):
            self.assertNotIn(name, env)


class ExitCodes(Case):
    def test_75_leaves_logs_untouched_and_drops_snapshot(self):
        self.h.runner.on(("agent-run",), code=75)
        self.assertEqual(self.h.launch("deepseek", "ID1", "--resume", "s1", "p"), 75)
        self.assertEqual(self.h.logs.files, {})
        snapshot = self.h.runner.called(("usage.py", "snapshot"))[0][0]
        self.assertTrue(snapshot[-1].endswith("/tmp/usage.ID1.before.4242"))
        self.assertEqual(self.h.runner.called(("usage.py", "deepcode")), [])

    def test_worker_status_passes_through(self):
        self.run_writes("out\n", code=7)
        self.h.session_file("s1", "agent-ask ID1 --inbox")
        self.assertEqual(self.h.launch("deepseek", "ID1", "p"), 7)
        self.assertIn("session: s1\n", self.h.logs.text("ID1.out"))

    def test_124_gets_killed_marker_not_failed(self):
        self.run_writes("x\n", code=124)
        self.h.logs.files["ID1.killed"] = b"wall-clock cap 0m reached\nmore\n"
        self.assertEqual(self.h.launch("deepseek", "ID1", "p"), 124)
        out = self.h.logs.text("ID1.out")
        self.assertIn("KILLED: wall-clock cap 0m reached\n", out)
        self.assertNotIn("FAILED:", out)

    def test_log_write_failure_exits_3(self):
        self.run_writes("x\n")
        self.h.logs.fail.add("ID1.out")
        self.assertEqual(self.h.launch("deepseek", "ID1", "p"), 3)


class PostRun(Case):
    def test_out_is_log_plus_usage_and_ledger(self):
        self.run_writes("answer\n")
        self.h.session_file("s1", "agent-ask ID1 --inbox")
        self.h.runner.on(("usage.py", "deepcode"), out="usage: model=m output=5\n")
        self.h.launch("deepseek", "ID1", "--provider", "gw", "p")
        self.assertEqual(self.h.logs.text("ID1.log"), "answer\nsession: s1\n")
        self.assertEqual(self.h.logs.text("ID1.out"), "answer\nsession: s1\nusage: model=m output=5\n")
        usage = self.h.runner.called(("usage.py", "deepcode"))[0][0]
        self.assertEqual(usage[3:], ["--root", ROOT, "--session", "s1", "--registry", "/runs/ID1.run.json",
                                     "--provider", "gw"])
        ledger = self.h.runner.called(("ledger.py", "append"))[0][0]
        self.assertEqual(ledger[3:], [ROOT + "/build/logs", "ID1", "usage: model=m output=5", "/runs/ID1.run.json"])

    def test_no_session_usage_unavailable(self):
        self.run_writes("x\n")
        self.h.launch("deepseek", "ID1", "p")
        self.assertTrue(self.h.logs.text("ID1.out").endswith("usage: unavailable (no session)\n"))
        self.assertEqual(self.h.runner.called(("usage.py", "deepcode")), [])

    def test_resume_usage_uses_snapshot(self):
        self.run_writes("x\n")
        self.h.launch("deepseek", "ID1", "--resume", "s1", "p")
        usage = self.h.runner.called(("usage.py", "deepcode"))[0][0]
        self.assertEqual(usage[usage.index("--before") + 1], self.h.tmp + "/home/.agent-runs/tmp/usage.ID1.before.4242")

    def test_no_usage_helper_no_usage_line(self):
        h = self.h = Harness(lib_files=("safefile.py", "provider.py"))
        self.addCleanup(h.cleanup)
        self.run_writes("x\n")
        h.launch("deepseek", "ID1", "p")
        self.assertEqual(h.logs.text("ID1.out"), "x\n")

    def test_tokencap_note_goes_to_stderr_pm_and_notifier(self):
        self.run_writes("x\n")
        self.h.session_file("s1", "agent-ask ID1 --inbox")
        self.h.runner.on(("tokencap.py", "check"), out="token cap: 90%\n")
        import os
        notifier = os.path.join(self.h.tmp, "bin", "agent-notify")
        os.makedirs(os.path.dirname(notifier))
        with open(notifier, "w"):
            pass
        os.chmod(notifier, 0o755)
        self.h.launch("deepseek", "ID1", "p")
        self.assertEqual(self.h.err.getvalue(), "token cap: 90%\n")
        self.assertEqual(self.h.logs.text("ID1.pm"), "2026-12-26T10:00:00+0000 token cap: 90%\n")
        self.assertEqual(self.h.runner.spawned, [[notifier, "ID1", "token cap: 90%", "--level", "warn"]])
        check = self.h.runner.called(("tokencap.py", "check"))[0][0]
        self.assertEqual(check[-1], ROOT + "/docs/scorecard.jsonl")


class PureHelpers(unittest.TestCase):
    def test_last_session(self):
        self.assertEqual(last_session("session: a\r\nsession: b\rsession: \n"), "b")
        self.assertEqual(last_session("nothing"), "")

    def test_current_run_text_after_last_resume_marker(self):
        log = b"one\n--- agent-run resume 1\ntwo\n--- agent-run resume 2\nthree\nfour"
        self.assertEqual(current_run_text(log), "three\nfour\n")
        self.assertEqual(current_run_text(b"\xffa\n"), "�a\n")


if __name__ == "__main__":
    unittest.main()
