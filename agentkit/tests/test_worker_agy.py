"""Agy adapter: args, pre-ID commands, accounts/quota/model checks, resume, auto-resume, jail, prompts and parser."""

import json
import os
import unittest
from typing import cast

from agentkit.adapters.workers import agy_prompt, agy_quota, agy_record, agy_state
from agentkit.adapters.workers.agy_args import USAGE
from agentkit.ports.worker import ProcessResult
from agentkit.tests.test_worker_claude import HarnessApi
from agentkit.tests.worker_fakes import ROOT, Harness

CONV = "11111111-2222-3333-4444-555555555555"
LIBS = ("safefile.py", "ledger.py", "models.py", "agy_ask_mcp.py", "redact.py")
RESULT = json.dumps({"event": "result", "result": {"conversation_id": CONV, "status": "SUCCESS", "response": "done"}})
DENIED = (
    "\n".join(
        [
            json.dumps(
                {
                    "event": "step_update",
                    "step_update": {
                        "step_index": 1,
                        "state": "ERROR",
                        "step_type": "tool",
                        "tool_name": "run_command",
                        "tool_info": {"error": {"message": 'unsandboxed "rm x": user denied'}},
                    },
                }
            ),
            "jetski: no output produced",
            json.dumps(
                {
                    "event": "result",
                    "result": {
                        "conversation_id": CONV,
                        "status": "SUCCESS",
                        "response": "",
                        "denied_actions": [{"action": "command"}],
                    },
                }
            ),
        ]
    )
    + "\n"
)


def result_with_usage() -> str:
    step = json.dumps(
        {
            "event": "step_update",
            "step_update": {
                "state": "DONE",
                "usage": {"input_tokens": 10, "output_tokens": 5, "cache_read_tokens": 3, "thinking_tokens": 1},
            },
        }
    )
    return step + "\n" + RESULT + "\n"


def write_record(h: HarnessApi, run_id: str, holder: int = 4242, **fields: object) -> str:
    runs = os.path.join(h.tmp, "runs")
    os.makedirs(runs, exist_ok=True)
    h.store.base = runs
    record: dict[str, object] = {"id": run_id, "cwd": ROOT, "holder": holder, "status": "running", "capMinutes": 20}
    record.update(fields)
    path = h.store.run_path(run_id)
    with open(path, "w", encoding="utf-8") as handle:
        json.dump(record, handle)
    return path


def token(h: HarnessApi, name: str) -> None:
    accounts = h.env.get("AGENT_AGY_ACCOUNTS_DIR") or os.path.join(h.home, ".config/agent-kit/agy-accounts")
    path = os.path.join(accounts, name, ".gemini/antigravity-cli/antigravity-oauth-token")
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as handle:
        handle.write("tok")


def write_text(path: str, text: str) -> None:
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(text)


class Case(unittest.TestCase):
    def setUp(self) -> None:
        self.h = cast(
            HarnessApi,
            Harness(
                lib_files=LIBS,
                env={
                    "AGENT_KIT_JAIL": "off",
                    "AGENT_AGY_NO_MODEL_CHECK": "1",
                    "AGENT_KIT_NO_ADDENDUM": "1",
                },
            ),
        )
        self.addCleanup(self.h.cleanup)
        self.h.env["AGENT_RUNS_DIR"] = os.path.join(self.h.tmp, "runs")
        self.h.runner.on(("agent-kit", "config", "agents.allowed"), out="agy\n")

    def run_log(self, text: str, code: int = 0, record: bool = True) -> None:
        def hook(argv: list[str], env: dict[str, str]) -> ProcessResult:
            if "--jail-probe" in argv:
                return ProcessResult(0)
            run_id = argv[1]
            if record:
                write_record(self.h, run_id)
            self.h.logs.write(run_id + ".log", ("--- agent-run resume 0 ---\n" + text).encode("utf-8"))
            return ProcessResult(code)

        self.h.runner.on(("agent-run",), hook=hook)

    def launches(self) -> list[list[str]]:
        return [c[0] for c in self.h.runner.called(("agent-run",)) if "--jail-probe" not in c[0]]

    def reset_io(self) -> None:
        self.h.out.seek(0)
        self.h.out.truncate()
        self.h.err.seek(0)
        self.h.err.truncate()


class Parse(Case):
    def check(self, args: tuple[str, ...], code: int, err: str) -> None:
        self.assertEqual(self.h.launch("agy", *args), code, args)
        self.assertEqual(self.h.err.getvalue(), err, args)
        self.reset_io()

    def test_help_and_parse_errors(self) -> None:
        self.assertEqual(self.h.launch("agy", "--help"), 0)
        self.assertEqual(self.h.out.getvalue(), USAGE + "\n")
        self.reset_io()
        self.check(("a/b", "p"), 2, "bad ID: a/b\n")
        self.check(("ID1", "--model"), 2, "missing value for --model\n")
        self.check(("ID1", "--model", "", "p"), 2, "missing value for --model\n")
        self.check(("ID1", "--account"), 2, "")
        self.check(("ID1", "--zzz", "p"), 2, "unknown option --zzz\n")
        self.check(("ID1", "--zzz"), 2, "missing value for --zzz\n")
        self.check(("ID1",), 2, "no prompt\n")
        self.assertEqual(self.launches(), [])

    def test_validation_messages(self) -> None:
        cases = [
            (("ID1", "--auto-resume", "9", "p"), "agent-agy: invalid auto-resume: 9\n"),
            (("ID1", "--min-quota", "abc", "p"), "agent-agy: invalid min-quota: abc\n"),
            (("ID1", "--model", "claude-x", "p"), "agent-agy: claude models are reserved for the PM\n"),
            (("ID1", "--allow-claude", "--model", "claude-x", "p"), "agent-agy: invalid model: claude-x\n"),
            (("ID1", "--model", "gpt-4o", "p"), "agent-agy: invalid model: gpt-4o\n"),
            (("ID1", "--effort", "turbo", "p"), "agent-agy: invalid effort: turbo\n"),
            (("ID1", "--minutes", "-1", "p"), "agent-agy: invalid minutes: -1\n"),
            (("ID1", "--role", "boss", "p"), "agent-agy: invalid role: boss\n"),
            (("ID1", "--resume", "nope", "p"), "agent-agy: invalid conversation id: nope\n"),
        ]
        for args, err in cases:
            self.check(args, 2, err)
        self.assertEqual(self.launches(), [])


class Commands(Case):
    def test_quota_default_and_disallowed(self) -> None:
        self.h.env["SSH_CONNECTION"] = "ssh"
        self.h.runner.on(("agy",), hook=lambda argv, env: ProcessResult(0, b"row\t1\t90%\n"))
        self.assertEqual(self.h.launch("agy", "--quota"), 0)
        self.assertEqual(self.h.out.getvalue(), "row\t1\t90%\n")
        call = self.h.runner.called(("agy",))[0]
        self.assertEqual(call[0], ["agy", "-p", "/usage"])
        self.assertNotIn("SSH_CONNECTION", call[1])
        self.h.runner.on(("agent-kit", "config", "agents.allowed"), out="codex\n")
        self.reset_io()
        self.assertEqual(self.h.launch("agy", "--quota"), 3)
        self.assertIn("agent-agy: not in agents.allowed", self.h.err.getvalue())
        self.h.runner.on(("agent-kit", "root"), code=2)
        self.reset_io()
        self.assertEqual(self.h.launch("agy", "--quota"), 0)
        self.assertEqual(
            self.h.runner.called(("agent-kit", "config", "agents.allowed"))[-1][0][1:3], ["config", "agents.allowed"]
        )

    def test_quota_all_and_missing_account(self) -> None:
        accounts = os.path.join(self.h.tmp, "accounts")
        self.h.env["AGENT_AGY_ACCOUNTS_DIR"] = accounts
        token(self.h, "a")
        os.makedirs(os.path.join(accounts, "missing"))

        def hook(argv: list[str], env: dict[str, str]) -> ProcessResult:
            if (env.get("HOME") or "").endswith("/a"):
                return ProcessResult(0, b"x\ty\t91%\n")
            return ProcessResult(1)

        self.h.runner.on(("agy",), hook=hook)
        self.assertEqual(self.h.launch("agy", "--quota", "--account", "all"), 1)
        output = self.h.out.getvalue()
        self.assertIn("== default: quota unavailable", output)
        self.assertIn("== a\nx\ty\t91%", output)
        self.assertIn("== missing: not logged in", output)
        self.reset_io()
        self.assertEqual(self.h.launch("agy", "--quota", "--account", "missing"), 2)
        self.assertIn("account missing not logged in", self.h.err.getvalue())
        self.reset_io()
        self.assertEqual(self.h.launch("agy", "--quota", "--account", "absent"), 2)
        self.assertEqual(self.h.err.getvalue(), "")

    def test_models_flag_name_and_model_list(self) -> None:
        self.assertEqual(self.h.launch("agy", "--models", "extra"), 2)
        self.reset_io()
        self.h.runner.on(("agy",), out=b"gemini-4-hydrogen-low\tLow\nFetching\n")
        self.assertEqual(self.h.launch("agy", "--models"), 0)
        self.assertEqual(self.h.out.getvalue(), "gemini-4-hydrogen-low\n")
        cache = os.path.join(self.h.env["AGENT_RUNS_DIR"], "agy-models", "default.txt")
        with open(cache, encoding="utf-8") as handle:
            lines = handle.read().splitlines()
        self.assertTrue(lines[0].startswith("# "))
        self.assertEqual(lines[1], "gemini-4-hydrogen-low")
        self.h.runner.on(("agy",), code=1)
        self.reset_io()
        self.assertEqual(self.h.launch("agy", "--models"), 3)
        self.assertIn("model list unavailable (account default)", self.h.err.getvalue())

    def test_account_add_paths(self) -> None:
        self.assertEqual(self.h.launch("agy", "--account-add", "Bad_Name"), 2)
        self.reset_io()
        self.assertEqual(self.h.launch("agy", "--account-add", "auto"), 2)
        self.assertIn("reserved account name: auto", self.h.err.getvalue())
        self.reset_io()
        accounts = os.path.join(self.h.home, ".config/agent-kit/agy-accounts")
        os.makedirs(os.path.join(accounts, "link"))
        os.symlink(os.path.join(accounts, "nope"), os.path.join(accounts, "linked"))
        self.assertEqual(self.h.launch("agy", "--account-add", "linked"), 2)
        self.assertIn("is a symlink, refusing", self.h.err.getvalue())
        self.reset_io()

        def login(argv: list[str], env: dict[str, str]) -> ProcessResult:
            write_text(os.path.join(env["HOME"], ".gemini/antigravity-cli/antigravity-oauth-token"), "tok")
            return ProcessResult(0)

        self.h.runner.on(("agy",), hook=login)
        self.assertEqual(self.h.launch("agy", "--account-add", "fresh"), 0)
        self.assertEqual(self.h.out.getvalue().strip(), os.path.join(accounts, "fresh"))
        self.reset_io()
        self.h.runner.on(("agy",), hook=lambda a, e: ProcessResult(0))
        self.assertEqual(self.h.launch("agy", "--account-add", "gone"), 1)
        self.assertIn("did not finish; removed", self.h.err.getvalue())
        self.assertFalse(os.path.exists(os.path.join(accounts, "gone")))


class RunFlow(Case):
    def test_default_argv_prompt_out_record_and_ledger(self) -> None:
        self.run_log(RESULT + "\n")
        self.assertEqual(self.h.launch("agy", "ID1", "--auto-resume", "0", "prompt"), 0)
        self.assertEqual(
            self.h.logs.text("ID1.out"),
            "done\nusage: model=gemini-4-hydrogen-high provider=google requests=0 prompt=0 "
            "cached=0 output=0 reasoning=0\n",
        )
        argv = self.launches()[0]
        sep = argv.index("--")
        self.assertEqual(
            argv[:sep],
            ["agent-run", "ID1", "--minutes", "20", "--model", "gemini-4-hydrogen-high", "--launcher", "agent-agy"],
        )
        self.assertEqual(argv[sep + 1 : sep + 6], ["env", "-u", "SSH_CONNECTION", "-u", "SSH_CLIENT"])
        prompt = argv[argv.index("-p") + 1]
        self.assertTrue(prompt.startswith(agy_prompt.PREAMBLE_NORMAL + "\n\nprompt"))
        self.assertIn("agent-ask ID1 --inbox", prompt)
        self.assertIn(agy_prompt.footer("ID1", False), prompt)
        env = self.h.runner.called(("agent-run",))[0][1]
        self.assertEqual(
            json.loads(env["AGENT_RUN_RECORD_EXTRA"]),
            {
                "account": "default",
                "attached": False,
                "edit_only": False,
                "pnpm": False,
                "preset": "",
            },
        )
        self.assertEqual((env["AGENT_RUN_HOLDER"], env["AGENT_RUN_AGENT"]), ("4242", "agy"))
        path = os.path.join(self.h.env["AGENT_RUNS_DIR"], "ID1.run.json")
        with open(path, encoding="utf-8") as handle:
            saved = json.load(handle)
        self.assertEqual(saved["status"], "exit 0")
        self.assertNotIn("holder", saved)
        self.assertIn("ended", saved)
        self.assertEqual(self.h.logs.text("ID1.pm").splitlines()[-1].split(" ", 1)[1], "worker exit 0")
        ledger = self.h.runner.called(("ledger.py", "append"))[0][0]
        self.assertEqual(
            ledger[3:6], [os.path.join(ROOT, "build/logs"), "ID1", self.h.logs.text("ID1.out").splitlines()[-1]]
        )

    def test_resume_carries_fields_and_edit_only(self) -> None:
        accounts = os.path.join(self.h.tmp, "accounts")
        self.h.env["AGENT_AGY_ACCOUNTS_DIR"] = accounts
        write_text(os.path.join(accounts, "acc1/.gemini/antigravity-cli/antigravity-oauth-token"), "tok")
        self.h.store.records["ID1"] = {
            "cwd": ROOT,
            "account": "acc1",
            "model": "gemini-3-pro",
            "effort": "high",
            "capMinutes": 7,
            "edit_only": True,
        }
        self.h.logs.append("ID1.log", (RESULT + "\n").encode())
        self.run_log(RESULT + "\n")
        self.assertEqual(self.h.launch("agy", "ID1", "--resume", "last", "p"), 0)
        argv = self.launches()[0]
        self.assertIn("--append", argv)
        self.assertEqual(argv[argv.index("--minutes") + 1], "7")
        self.assertEqual(argv[argv.index("--model") + 1], "gemini-3-pro")
        self.assertEqual(argv[argv.index("--effort") + 1], "high")
        self.assertEqual(argv[argv.index("--conversation") + 1], CONV)
        self.assertEqual(argv[argv.index("--agent") + 1], "agent-kit-edit-only")
        self.assertEqual(argv[argv.index("--settings") + 1], agy_prompt.EDIT_SETTINGS)
        agy_index = argv.index("agy")
        self.assertIn("HOME=" + os.path.join(accounts, "acc1"), argv[argv.index("--") : agy_index])
        self.assertEqual(argv[agy_index - 1], "AGENT_KIT_ASK_ID=ID1")
        mcp = self.h.runner.called(("agy_ask_mcp.py", "--setup"))
        self.assertEqual(len(mcp), 1)
        self.assertEqual(mcp[0][0][-1], os.path.join(accounts, "acc1"))

    def test_resume_claude_flag_and_other_repo(self) -> None:
        self.h.store.records["ID1"] = {
            "cwd": ROOT,
            "model": "claude-sonnet-5-5-medium",
            "effort": "high",
            "capMinutes": 9,
        }
        self.h.logs.append("ID1.log", (RESULT + "\n").encode())
        self.assertEqual(self.h.launch("agy", "ID1", "--resume", "last", "p"), 2)
        self.assertIn("previous run used claude-sonnet-5-5-medium", self.h.err.getvalue())
        self.reset_io()
        self.run_log(RESULT + "\n")
        self.h.runner.on(
            ("agy",),
            out=b"Claude and GPT models\tWeekly Limit Remaining\t95%\tz\n"
            b"Claude and GPT models\tFive Hour Limit Remaining\t95%\tz\n",
        )
        self.assertEqual(self.h.launch("agy", "ID1", "--resume", "last", "--allow-claude", "p"), 0)
        self.assertEqual(self.launches()[0][self.launches()[0].index("--model") + 1], "claude-sonnet-5-5-medium")
        self.reset_io()
        self.h.store.records["OTHER"] = {"cwd": "/another/repo", "model": "claude-sonnet-5-5-medium", "capMinutes": 9}
        self.h.logs.append("OTHER.log", (RESULT + "\n").encode())
        self.run_log(RESULT + "\n")
        self.assertEqual(self.h.launch("agy", "OTHER", "--resume", "last", "p"), 0)
        self.assertIn("ignoring registry of OTHER from another repo (/another/repo)", self.h.err.getvalue())
        argv = self.launches()[-1]
        self.assertEqual(argv[argv.index("--model") + 1], "gemini-4-hydrogen-high")
        self.assertEqual(argv[argv.index("--minutes") + 1], "20")

    def test_addendum_preset_pnpm_and_unsafe_allow(self) -> None:
        self.h.env["AGENT_KIT_NO_ADDENDUM"] = "0"
        self.h.runner.on(("models.py", "addendum"), out=b"ADD", err=b"addendum: gemini-4\n")
        self.run_log(RESULT + "\n")
        self.assertEqual(self.h.launch("agy", "ID1", "--preset", "worktree", "--pnpm", "--allow", "curl jq", "p"), 0)
        argv = self.launches()[0]
        prompt = argv[argv.index("-p") + 1]
        self.assertIn("\n\nADD", prompt)
        self.assertIn("Do not run `git -C`", prompt)
        self.assertIn("one prefix rule", self.h.err.getvalue())
        self.assertIn("addendum gemini-4 (3 chars)", self.h.err.getvalue())
        settings = json.loads(argv[argv.index("--settings") + 1])
        allow = settings["permissions"]["allow"]
        self.assertIn("command(curl jq)", allow)
        self.assertIn("command(git rev-parse)", allow)
        self.assertIn("command(pnpm run verify)", allow)
        env = self.h.runner.called(("agent-run",))[-1][1]
        self.assertEqual(json.loads(env["AGENT_RUN_RECORD_EXTRA"])["preset"], "worktree")
        self.assertTrue(json.loads(env["AGENT_RUN_RECORD_EXTRA"])["pnpm"])
        before = len(self.launches())
        self.reset_io()
        self.assertEqual(self.h.launch("agy", "ID2", "--allow", "rm *", "--auto-resume", "0", "p"), 2)
        self.assertEqual(self.h.err.getvalue(), "agent-agy: unsafe --allow value\n")
        self.assertEqual(len(self.launches()), before)

    def test_edit_only_mcp_and_warning(self) -> None:
        self.run_log(RESULT + "\n")
        self.assertEqual(self.h.launch("agy", "ID1", "--edit-only", "--allow", "curl", "--auto-resume", "0", "p"), 0)
        argv = self.launches()[0]
        self.assertEqual(argv[argv.index("--agent") + 1], "agent-kit-edit-only")
        prompt = argv[argv.index("-p") + 1]
        self.assertTrue(prompt.startswith(agy_prompt.PREAMBLE_EDIT))
        self.assertNotIn("agent-ask", prompt)
        self.assertIn("edit-only ignores --allow", self.h.err.getvalue())
        mcp = self.h.runner.called(("agy_ask_mcp.py", "--setup"))
        self.assertEqual(mcp[0][0][-1], self.h.home)
        self.reset_io()
        before = len(self.launches())
        self.assertEqual(self.h.launch("agy", "ID2", "--edit-only", "--allow", "a; b", "p"), 2)
        self.assertEqual(self.h.err.getvalue(), "agent-agy: unsafe --allow value\n")
        self.assertEqual(len(self.launches()), before)

    def test_jail_probe_and_extra_account(self) -> None:
        self.h.env["AGENT_KIT_JAIL"] = "auto"
        self.h.env["AGENT_AGY_ACCOUNTS_DIR"] = os.path.join(self.h.tmp, "accounts")
        token(self.h, "acc1")
        self.run_log(RESULT + "\n")
        self.assertEqual(
            self.h.launch("agy", "ID1", "--account", "acc1", "--allow", "ls", "--auto-resume", "0", "p"), 0
        )
        calls = self.h.runner.called(("agent-run",))
        self.assertEqual(calls[0][0][1:], ["--jail-probe"])
        launch = calls[1]
        env = launch[1]
        self.assertEqual(env["AGENT_KIT_JAIL"], "require")
        self.assertEqual(env["AGENT_KIT_JAIL_AGY_HOME"], os.path.join(self.h.tmp, "accounts", "acc1"))
        self.assertIn("--jail", launch[0])
        self.assertIn("--dangerously-skip-permissions", launch[0])
        self.assertNotIn("--settings", launch[0])
        self.assertIn("--allow ignored inside the jail", self.h.err.getvalue())
        self.reset_io()
        self.h.runner.on(
            ("agent-run",),
            hook=lambda a, e: ProcessResult(2, b"bad jail\n") if "--jail-probe" in a else ProcessResult(0),
        )
        self.assertEqual(self.h.launch("agy", "ID2", "--auto-resume", "0", "p"), 2)
        self.assertEqual(self.h.err.getvalue(), "agent-agy: bad jail\n")

    def test_go_flag_jailed_and_default_account(self) -> None:
        tool_bin = os.path.join(self.h.tmp, "gobin")
        os.makedirs(tool_bin, exist_ok=True)
        go_path = os.path.join(tool_bin, "go")
        write_text(go_path, "#!/bin/sh\n")
        os.chmod(go_path, 0o755)
        self.h.env["PATH"] = tool_bin + os.pathsep + self.h.env.get("PATH", "")
        self.h.runner.on(("agent-kit", "config", "sandbox.mise_dir"), out=".\n")
        self.h.runner.on(("bash",), out="")

        def go_hook(argv: list[str], env: dict[str, str]) -> ProcessResult:
            if argv[1:] == ["env", "GOMODCACHE"]:
                return ProcessResult(0, b"/host/go/pkg/mod\n")
            if argv[1:] == ["env", "GOPRIVATE"]:
                return ProcessResult(0, b"private.invalid/*\n")
            if argv[1:] == ["env", "GONOSUMDB"]:
                return ProcessResult(0, b"\n")
            return ProcessResult(0)

        self.h.runner.on(("go",), hook=go_hook)
        self.run_log(RESULT + "\n")

        # Default (unjailed) account with --go: go on allow-list + host cache + GOPROXY=off.
        self.assertEqual(self.h.launch("agy", "ID-DEF", "--go", "--auto-resume", "0", "p"), 0)
        default_argv = self.launches()[-1]
        self.assertEqual(default_argv[default_argv.index("--flags") + 1], "go")
        settings = json.loads(default_argv[default_argv.index("--settings") + 1])
        self.assertIn("command(go)", settings["permissions"]["allow"])
        env_slice = default_argv[default_argv.index("--") + 1 : default_argv.index("agy")]
        self.assertIn("GOMODCACHE=/host/go/pkg/mod", env_slice)
        self.assertIn("GOPROXY=off", env_slice)
        self.assertIn("GOFLAGS=-mod=mod", env_slice)
        self.assertIn("-u", env_slice)
        self.assertEqual(env_slice[env_slice.index("GOPRIVATE") - 1], "-u")
        prompt = default_argv[default_argv.index("-p") + 1]
        self.assertIn("For Go, work offline:", prompt)
        self.assertIn('agent-ask ID-DEF "warm go <dir relative to ROOT>"', prompt)

        # Jailed extra account with --go: exact jailed Go env, no host GIT_CONFIG_GLOBAL.
        self.h.env["AGENT_KIT_JAIL"] = "auto"
        self.h.env["AGENT_AGY_ACCOUNTS_DIR"] = os.path.join(self.h.tmp, "accounts")
        token(self.h, "acc1")
        self.assertEqual(self.h.launch("agy", "ID-JAIL", "--account", "acc1", "--go", "--auto-resume", "0", "p"), 0)
        jailed_argv = self.launches()[-1]
        self.assertIn("--jail", jailed_argv)
        self.assertIn("--dangerously-skip-permissions", jailed_argv)
        jailed_slice = jailed_argv[jailed_argv.index("--") + 1 : jailed_argv.index("agy")]
        self.assertIn("GOMODCACHE=/tmp/agent-kit-cache/go-mod", jailed_slice)
        self.assertIn("GOPROXY=file:///tmp/agent-kit-cache/go-mod/cache/download", jailed_slice)
        self.assertIn("GONOSUMDB=private.invalid/*", jailed_slice)
        self.assertIn("GONOPROXY=", jailed_slice)
        self.assertIn("GOFLAGS=-mod=mod", jailed_slice)
        self.assertEqual(jailed_slice[jailed_slice.index("GOPRIVATE") - 1], "-u")
        self.assertFalse(any(item.startswith("GIT_CONFIG_GLOBAL=") for item in jailed_slice))

    def test_claude_gate_and_model_check(self) -> None:
        quota_row = b"Claude and GPT models\tWeekly Limit Remaining\t15%\tz\n"
        self.h.runner.on(
            ("agy",),
            hook=lambda a, e: ProcessResult(
                0, quota_row + b"Claude and GPT models\tFive Hour Limit Remaining\t100%\tz\n"
            ),
        )
        self.assertEqual(
            self.h.launch("agy", "ID1", "--allow-claude", "--min-quota", "20", "--model", "claude-opus-5-5-high", "p"),
            4,
        )
        self.assertIn("Claude pool low (weekly=15% five-hour=100%, min=20%)", self.h.err.getvalue())
        self.reset_io()
        del self.h.env["AGENT_AGY_NO_MODEL_CHECK"]
        self.h.runner.on(("agy",), hook=lambda a, e: ProcessResult(0, b"other-model\tOther\n"))
        self.assertEqual(self.h.launch("agy", "ID2", "--model", "gemini-4-hydrogen-low", "p"), 2)
        self.assertIn("model gemini-4-hydrogen-low not offered", self.h.err.getvalue())
        self.reset_io()
        self.run_log(RESULT + "\n")
        self.h.runner.on(("agy",), hook=lambda a, e: ProcessResult(0, b"gemini-4-hydrogen-low\tLow\n"))
        models = [c for c in self.h.runner.called(("agy",)) if c[0] == ["agy", "models"]]
        before = len(models)
        self.assertEqual(self.h.launch("agy", "ID3", "--model", "gemini-4-hydrogen-low", "--auto-resume", "0", "p"), 0)
        models = [c for c in self.h.runner.called(("agy",)) if c[0] == ["agy", "models"]]
        self.assertEqual(len(models), before + 1)
        before = len(models)
        self.assertEqual(self.h.launch("agy", "ID4", "--model", "gemini-4-hydrogen-low", "--auto-resume", "0", "p"), 0)
        models = [c for c in self.h.runner.called(("agy",)) if c[0] == ["agy", "models"]]
        self.assertEqual(len(models), before)


class AutoResume(Case):
    def test_blocked_once_then_success(self) -> None:
        count = {"n": 0}

        def hook(argv: list[str], env: dict[str, str]) -> ProcessResult:
            run_id = argv[1]
            write_record(self.h, run_id)
            if count["n"] == 0:
                self.h.logs.append(run_id + ".log", DENIED.encode())
            else:
                self.h.logs.append(run_id + ".log", ("--- agent-run resume 1 ---\n" + result_with_usage()).encode())
            count["n"] += 1
            return ProcessResult(0)

        self.h.runner.on(("agent-run",), hook=hook)
        self.assertEqual(self.h.launch("agy", "ID1", "prompt"), 0)
        launches = self.launches()
        self.assertEqual(len(launches), 2)
        second = launches[1]
        self.assertIn("--append", second)
        self.assertEqual(second[second.index("--conversation") + 1], CONV)
        self.assertIn("Your last action was denied by policy: rm x.", second[second.index("-p") + 1])
        self.assertIn("auto-resume 1/2", self.h.logs.text("ID1.pm"))
        self.assertIn("worker exit 0", self.h.logs.text("ID1.pm"))
        self.assertIn("requests=1 prompt=10", self.h.logs.text("ID1.out"))

    def test_under_two_minutes_and_repeat_stops(self) -> None:
        self.run_log(DENIED)
        self.assertEqual(self.h.launch("agy", "ID1", "--minutes", "1", "p"), 5)
        self.assertEqual(len(self.launches()), 1)
        self.assertIn("auto-resume skipped: under 2 min left", self.h.err.getvalue())
        h = cast(HarnessApi, Harness(lib_files=LIBS, env={"AGENT_KIT_JAIL": "off", "AGENT_AGY_NO_MODEL_CHECK": "1"}))
        self.addCleanup(h.cleanup)
        self.h = h
        h.env["AGENT_RUNS_DIR"] = os.path.join(h.tmp, "runs")
        h.runner.on(("agent-kit", "config", "agents.allowed"), out="agy\n")
        count = {"n": 0}

        def repeat(argv: list[str], env: dict[str, str]) -> ProcessResult:
            write_record(self.h, argv[1])
            self.h.logs.write(argv[1] + ".log", (f"--- agent-run resume {count['n']} ---\n" + DENIED).encode())
            count["n"] += 1
            return ProcessResult(0)

        h.runner.on(("agent-run",), hook=repeat)
        self.assertEqual(h.launch("agy", "ID2", "p"), 5)
        self.assertEqual(len(self.launches()), 2)
        self.assertEqual(self.h.logs.text("ID2.pm").count("auto-resume 1/2"), 1)
        self.assertEqual(self.h.logs.text("ID2.pm").count("auto-resume 2/2"), 0)

    def test_account_auto_switch_once(self) -> None:
        accounts = os.path.join(self.h.tmp, "accounts")
        self.h.env["AGENT_AGY_ACCOUNTS_DIR"] = accounts
        token(self.h, "a")
        token(self.h, "b")
        usage_a = {"n": 0}

        def agy_hook(argv: list[str], env: dict[str, str]) -> ProcessResult:
            home = env.get("HOME", "")
            if argv[1:] == ["models"]:
                return ProcessResult(0, b"gemini-4-hydrogen-high\tHigh\n")
            if argv[1:] == ["-p", "/usage"]:
                if home.endswith("/a"):
                    usage_a["n"] += 1
                    if usage_a["n"] == 1:
                        return ProcessResult(
                            0,
                            b"Gemini Models\tWeekly Limit Remaining\t95%\t2026-11-13T00:00:00Z\n"
                            b"Gemini Models\tFive Hour Limit Remaining\t95%\t2026-11-11T12:00:00Z\n",
                        )
                    return ProcessResult(
                        0,
                        b"Gemini Models\tWeekly Limit Remaining\t96%\t2026-11-13T00:00:00Z\n"
                        b"Gemini Models\tFive Hour Limit Remaining\t2%\t2026-11-11T12:00:00Z\n",
                    )
                if home.endswith("/b"):
                    return ProcessResult(
                        0,
                        b"Gemini Models\tWeekly Limit Remaining\t95%\t2026-11-20T00:00:00Z\n"
                        b"Gemini Models\tFive Hour Limit Remaining\t95%\t2026-11-11T12:00:00Z\n",
                    )
                return ProcessResult(1)
            return ProcessResult(0)

        runs = {"n": 0}

        def agent_run(argv: list[str], env: dict[str, str]) -> ProcessResult:
            run_id = argv[1]
            extra = json.loads(env["AGENT_RUN_RECORD_EXTRA"])
            write_record(self.h, run_id, account=extra["account"])
            if runs["n"] == 0:
                self.h.logs.append(run_id + ".log", b'{"event":"step_update","step_update":{"state":"ACTIVE"}}\n')
            else:
                self.h.logs.append(run_id + ".log", (RESULT + "\n").encode())
            runs["n"] += 1
            return ProcessResult(0)

        self.h.runner.on(("agy",), hook=agy_hook)
        self.h.runner.on(("agent-run",), hook=agent_run)
        self.assertEqual(self.h.launch("agy", "ID1", "--auto-resume", "0", "prompt"), 0)
        launches = self.launches()
        self.assertEqual(len(launches), 2)
        homes = [c[c.index("env") + 1] for c in launches]
        self.assertEqual(homes, ["HOME=" + os.path.join(accounts, "a"), "HOME=" + os.path.join(accounts, "b")])
        self.assertIn("Previous attempt stopped on quota.", launches[1][launches[1].index("-p") + 1])
        self.assertIn("worker hit quota on account a, switching to b", self.h.logs.text("ID1.pm"))
        with open(os.path.join(self.h.env["AGENT_RUNS_DIR"], "ID1.run.json"), encoding="utf-8") as handle:
            self.assertEqual(json.load(handle)["account"], "b")
        with open(os.path.join(self.h.env["AGENT_RUNS_DIR"], "agy-quota", "a.json"), encoding="utf-8") as handle:
            self.assertTrue(json.load(handle)["exhausted"])


class PureHelpers(unittest.TestCase):
    def test_quota_helpers(self) -> None:
        raw = "Gemini Models\tWeekly Limit Remaining\t95%\tz1\nGemini Models\tFive Hour Limit Remaining\t4%\tz2\n"
        self.assertEqual(agy_quota.quota_eval(raw, "gemini", 30), "0|z1|4|95|1|4%")
        low = agy_quota.quota_eval(raw, "gemini", 5)
        self.assertEqual(low.split("|")[:5], ["0", "z1", "4", "95", "1"])
        usage = (
            "Claude and GPT models\tWeekly Limit Remaining\t99%\tz\n"
            "Claude and GPT models\tFive Hour Limit Remaining\t98%\tz\n"
        )
        self.assertEqual(agy_quota.parse_usage(usage), ("99 98 98%", True))
        self.assertEqual(
            agy_quota.parse_usage("Claude and GPT models\tWeekly Limit Remaining\t99%\tz\n"), ("99 100 n/a", True)
        )
        self.assertEqual(agy_quota.parse_model_slugs("Fetching\nslug-1\tN\nbad_slug\tN\n"), ["slug-1"])
        self.assertEqual(agy_quota.model_pool("gemini-4-argon-high"), "argon")
        self.assertEqual(agy_quota.models_ttl("0"), 0)
        self.assertEqual(agy_quota.models_ttl("bad"), 86400)

    def test_parser_and_prompt_helpers(self) -> None:
        parsed = agy_state.parse_log(
            agy_state.ParseInput(DENIED.encode(), "m", "ID1", "/nonexistent", "", [0, 0, 0, 0, 0])
        )
        self.assertEqual(parsed.blocked, "blocked: denied command (redaction unavailable)")
        self.assertTrue(parsed.found_result)
        self.assertIn("usage: model=m provider=google requests=0", parsed.out)
        success = agy_state.ParseInput(
            result_with_usage().encode(), "m", "ID1", os.path.join(ROOT, "lib"), "", [1, 2, 3, 4, 5]
        )
        parsed = agy_state.parse_log(success)
        self.assertTrue(parsed.found_result)
        self.assertEqual(parsed.totals, [2, 12, 6, 9, 6])
        self.assertIn("requests=2 prompt=12 cached=6 output=9 reasoning=6", parsed.out)
        self.assertEqual(agy_state.last_conversation_id(result_with_usage()), CONV)
        self.assertIn("agent-brief verify ID1", agy_prompt.footer("ID1", True))
        self.assertEqual(
            agy_prompt.combined_warnings(["git diff", "curl jq"]),
            [
                'agent-agy: --allow "curl jq" is one prefix rule; use one --allow per command '
                "(e.g. --allow curl --allow jq)"
            ],
        )
        self.assertTrue(agy_prompt.unsafe("a; b"))
        self.assertFalse(agy_prompt.unsafe("npm test"))
        self.assertEqual(agy_prompt.result_notice("ID1", 5, "blocked: x")[1], "ID1 worker blocked: x")
        self.assertEqual(agy_prompt.result_notice("ID1", 0, None), ("worker exit 0", "ID1 exit 0", "ok"))

    def test_record_helpers(self) -> None:
        import tempfile

        with tempfile.TemporaryDirectory() as directory:
            path = os.path.join(directory, "ID1.run.json")
            write_text(path, json.dumps({"id": "ID1", "holder": 7, "status": "running"}))
            os.chmod(path, 0o640)
            agy_record.update_extras(path, "acc1", True, False, "worktree")
            with open(path, encoding="utf-8") as handle:
                record = json.load(handle)
            self.assertEqual(
                (record["account"], record["edit_only"], record["pnpm"], record["preset"]),
                ("acc1", True, False, "worktree"),
            )
            self.assertEqual(os.stat(path).st_mode & 0o777, 0o640)
            agy_record.set_verdict(path, agy_record.Verdict(9, 5, "blocked: x"))
            with open(path, encoding="utf-8") as handle:
                self.assertEqual(json.load(handle)["status"], "running")
            agy_record.set_verdict(path, agy_record.Verdict(7, 5, "blocked: x", None, 1, 20))
            with open(path, encoding="utf-8") as handle:
                record = json.load(handle)
            self.assertEqual((record["status"], record["capMinutes"], "holder" in record), ("blocked: x", 20, False))
            write_text(path, json.dumps({"holder": 7, "status": "running", "sub_status": "killed: cap"}))
            agy_record.set_verdict(path, agy_record.Verdict(7, 124))
            with open(path, encoding="utf-8") as handle:
                self.assertEqual(json.load(handle)["status"], "killed: cap")


if __name__ == "__main__":
    unittest.main()
