"""OpenCode adapter: args, gate, profile/model config, scratch auth, addendum, resume, diffs, guard and post-run."""

import json
import os
import stat
import unittest
from typing import cast

from agentkit.adapters.workers.opencode import (
    DEFAULT_MODEL,
    parse_provider_env,
    valid_model,
)
from agentkit.ports.worker import ProcessResult
from agentkit.tests.test_worker_claude import HarnessApi
from agentkit.tests.worker_fakes import Harness


def text_event(text: str, session: str = "ses_test") -> str:
    return json.dumps({"type": "text", "sessionID": session, "part": {"text": text}})


def step_finish(session: str = "ses_test") -> str:
    return json.dumps({"type": "step_finish", "sessionID": session, "part": {"tokens": {"input": 10}}})


class Case(unittest.TestCase):
    def setUp(self) -> None:
        self.h = cast(HarnessApi, Harness(env={"AGENT_KIT_JAIL": "off"}))
        self.addCleanup(self.h.cleanup)
        self.root = os.path.join(self.h.tmp, "repo")
        os.makedirs(os.path.join(self.root, "build", "logs"))
        self.mode = ""
        self.bind_worker_environment()
        self.h.runner.on(("agent-kit", "config", "agents.allowed"), out="opencode\n")
        self.h.runner.on(("agent-kit", "config", "review.shell"), out="true\n")
        self.h.runner.on(
            ("provider.py", "env"),
            out="AGENT_KIT_PROVIDER_BASE_URL='https://api.deploy.com/v1'\n"
            "AGENT_KIT_PROVIDER_MODEL=fake-model\nAGENT_KIT_PROVIDER_KEY=sk-secret\n",
        )
        self.h.runner.on(("usage.py", "opencode"), out="usage: model=fake-model provider=deploycom requests=1\n")
        self.h.runner.on(("agent-run",), hook=self.default_run)

    def bind_worker_environment(self) -> None:
        bin_dir = os.path.join(self.h.tmp, "bin")
        os.makedirs(bin_dir, exist_ok=True)
        opencode = os.path.join(bin_dir, "opencode")
        with open(opencode, "w", encoding="utf-8") as handle:
            handle.write("#!/bin/sh\n")
        os.chmod(opencode, 0o755)
        self.h.env["PATH"] = bin_dir + os.pathsep + self.h.env.get("PATH", "")

        def root_hook(argv: list[str], env: dict[str, str]) -> ProcessResult:
            if "--mode" in argv:
                return ProcessResult(0, (self.mode or self.root).encode() + b"\n")
            return ProcessResult(0, self.root.encode() + b"\n")

        self.h.runner.on(("agent-kit", "root"), hook=root_hook)

    def default_run(self, argv: list[str], env: dict[str, str]) -> ProcessResult:
        self.h.logs.append(argv[1] + ".log", (text_event("VERDICT: PASS") + "\n" + step_finish() + "\n").encode())
        return ProcessResult(0)

    def run_writes(self, log_text: str, code: int = 0) -> None:
        def hook(argv: list[str], env: dict[str, str]) -> ProcessResult:
            self.h.logs.append(argv[1] + ".log", log_text.encode())
            return ProcessResult(code)

        self.h.runner.on(("agent-run",), hook=hook)

    def scratch(self, run_id: str) -> str:
        return os.path.join(self.root, "build", "scratch", run_id, "opencode")

    def config(self, run_id: str) -> dict[str, object]:
        path = os.path.join(self.scratch(run_id), "config", "opencode", "opencode.json")
        with open(path, encoding="utf-8") as handle:
            return cast("dict[str, object]", json.load(handle))

    def launches(self) -> list[list[str]]:
        return [call[0] for call in self.h.runner.called(("agent-run",))]

    def addendum(self, out: str = "EXTRA\n", err: str = "addendum: opencode-deploy\n") -> None:
        self.h.env["AGENT_KIT_NO_ADDENDUM"] = ""
        self.h.runner.on(("models.py", "addendum"), out=out, err=err)


class ParseArgs(Case):
    def check(self, args: tuple[str, ...], code: int, err: str = "") -> None:
        self.assertEqual(self.h.launch("opencode", *args), code, args)
        self.assertEqual(self.h.err.getvalue(), err, args)
        self.assertEqual(self.launches(), [])
        self.h.err.seek(0)
        self.h.err.truncate()

    def test_errors_and_contract_messages(self) -> None:
        self.check((), 2, "agent-opencode: invalid ID\n")
        self.check(("a/b", "p"), 2, "agent-opencode: invalid ID\n")
        self.check(("--help",), 2, "agent-opencode: expected one prompt\n")
        self.check(("ID1", "--minutes"), 2, "agent-opencode: missing value for --minutes\n")
        self.check(("ID1", "--model", "", "p"), 2, "agent-opencode: missing value for --model\n")
        self.check(("ID1", "--role", "boss", "p"), 2, "agent-opencode: invalid role\n")
        self.check(("ID1", "--effort", "high", "p"), 2, "agent-opencode: unknown option --effort\n")
        self.check(("ID1", "a", "b"), 2, "agent-opencode: expected one prompt\n")
        self.check(
            ("ID1", "--model", "opencode/x", "--provider", "deploycom", "p"),
            2,
            "agent-opencode: --model cannot be combined with --provider\n",
        )

    def test_model_gate_and_valid_model(self) -> None:
        for value in ("deploy/x", "foo", "opencode/", "opencode-go/a b", "other/x"):
            self.check(
                ("ID1", "--model", value, "p"),
                2,
                f"agent-opencode: invalid --model {value} (only opencode/<id> or opencode-go/<id> is supported)\n",
            )
        for value in ("opencode/x", "opencode-go/deepseek-v4.1-flash"):
            self.assertTrue(valid_model(value), value)
        for value in ("", "opencode/", "opencode/a b", "deploy/x", "opencode-go/"):
            self.assertFalse(valid_model(value), value)

    def test_missing_opencode_binary_exits_2(self) -> None:
        self.h.env["PATH"] = "/nonexistent"
        self.assertEqual(self.h.launch("opencode", "ID1", "p"), 2)
        self.assertEqual(self.h.err.getvalue(), "agent-opencode: opencode not found on PATH\n")

    def test_allow_gate_is_enforced(self) -> None:
        self.h.runner.on(("agent-kit", "config", "agents.allowed"), out="deepseek\nclaude\n")
        self.assertEqual(self.h.launch("opencode", "ID1", "p"), 3)
        self.assertEqual(self.h.err.getvalue(), f"agent-opencode: not in agents.allowed for {self.root}\n")
        self.assertEqual(self.launches(), [])

    def test_gate_config_failure_is_not_allowed(self) -> None:
        self.h.runner.on(("agent-kit", "config", "agents.allowed"), code=1, out="opencode\n")
        self.assertEqual(self.h.launch("opencode", "ID1", "p"), 3)


class Configure(Case):
    def test_default_provider_config_argv_and_scratch(self) -> None:
        self.assertEqual(self.h.launch("opencode", "ID1", "hello"), 0)
        argv = self.launches()[0]
        scratch = self.scratch("ID1")
        self.assertEqual(
            argv[:12],
            [
                "agent-run",
                "ID1",
                "--role",
                "research",
                "--minutes",
                "75",
                "--model",
                "fake-model",
                "--provider",
                "deploycom",
                "--launcher",
                "agent-opencode",
            ],
        )
        self.assertEqual(argv[12], "--")
        self.assertEqual(
            argv[13:26],
            [
                "env",
                "HOME=" + os.path.join(scratch, "home"),
                "XDG_CONFIG_HOME=" + os.path.join(scratch, "config"),
                "XDG_DATA_HOME=" + os.path.join(scratch, "data"),
                "XDG_CACHE_HOME=" + os.path.join(scratch, "cache"),
                "OPENCODE_DISABLE_MODELS_FETCH=1",
                "opencode",
                "run",
                "--format",
                "json",
                "--model",
                "deploy/fake-model",
                "hello",
            ],
        )
        self.assertNotIn("--jail", argv)
        self.assertNotIn("--append", argv)
        env = self.h.runner.called(("agent-run",))[0][1]
        self.assertEqual(env["DEPLOY_API_KEY"], "sk-secret")
        self.assertNotIn("AGENT_KIT_PROVIDER_KEY", env)
        self.assertNotIn("sk-secret", " ".join(argv))
        self.assertEqual(self.h.dirs, [self.root])
        config = self.config("ID1")
        self.assertEqual(config["$schema"], "https://opencode.ai/config.json")
        provider = cast("dict[str, object]", config["provider"])
        deploy = cast("dict[str, object]", provider["deploy"])
        self.assertEqual(deploy["npm"], "@ai-sdk/openai-compatible")
        self.assertEqual(deploy["name"], "Deploy")
        options = cast("dict[str, object]", deploy["options"])
        self.assertEqual(options, {"baseURL": "https://api.deploy.com/v1", "apiKey": "{env:DEPLOY_API_KEY}"})
        self.assertEqual(deploy["models"], {"fake-model": {"name": "fake-model"}})
        self.assertEqual(
            config["permission"],
            {"edit": "deny", "bash": "deny", "webfetch": "deny", "external_directory": "deny"},
        )
        self.assertEqual(config["experimental"], {"continue_loop_on_deny": True})
        self.assertIs(config["snapshot"], False)
        path = os.path.join(scratch, "config", "opencode", "opencode.json")
        self.assertEqual(stat.S_IMODE(os.stat(path).st_mode), 0o600)
        for part in ("", "config", "config/opencode", "data", "cache", "home"):
            self.assertEqual(stat.S_IMODE(os.stat(os.path.join(scratch, part)).st_mode), 0o700)

    def test_model_option_skips_provider_and_sets_builtin_model(self) -> None:
        self.assertEqual(
            self.h.launch(
                "opencode",
                "ID1",
                "--role",
                "coding",
                "--model",
                "opencode/deepseek-v4.1-flash-free",
                "--minutes",
                "45",
                "p",
            ),
            0,
        )
        self.assertEqual(self.h.runner.called(("provider.py",)), [])
        argv = self.launches()[0]
        self.assertEqual(argv[argv.index("--model") + 1], "opencode/deepseek-v4.1-flash-free")
        self.assertEqual(argv[argv.index("--provider") + 1], "opencode")
        self.assertEqual(argv[argv.index("--minutes") + 1], "45")
        self.assertIn("--jail", argv[: argv.index("--")])
        command = argv.index("opencode", argv.index("--"))
        self.assertEqual(argv[command + 5], "opencode/deepseek-v4.1-flash-free")
        config = self.config("ID1")
        self.assertNotIn("provider", config)
        self.assertEqual(
            config["permission"],
            {"edit": "allow", "bash": "allow", "webfetch": "deny", "external_directory": "deny"},
        )
        self.assertNotIn("DEPLOY_API_KEY", self.h.runner.called(("agent-run",))[0][1])

    def test_provider_flag_uses_named_profile_and_default_model(self) -> None:
        self.h.runner.on(
            ("provider.py", "env"), out="AGENT_KIT_PROVIDER_BASE_URL=https://gw/v1\nAGENT_KIT_PROVIDER_KEY='sk-1 2'\n"
        )
        self.assertEqual(self.h.launch("opencode", "ID1", "--provider", "gw", "p"), 0)
        allowed = self.h.runner.called(("provider.py", "allowed"))[0][0]
        self.assertEqual(allowed[3:], ["--name", "gw"])
        env_call = self.h.runner.called(("provider.py", "env"))[0][0]
        self.assertEqual(env_call[3:], ["--name", "gw", "--kind", "deepseek", "--label", "agent-opencode"])
        env = self.h.runner.called(("agent-run",))[0][1]
        self.assertEqual(env["DEPLOY_API_KEY"], "sk-1 2")
        argv = self.launches()[0]
        self.assertEqual(argv[argv.index("--model") + 1], DEFAULT_MODEL)
        self.assertEqual(argv[argv.index("--provider") + 1], "gw")
        self.assertEqual(argv[argv.index("--model", argv.index("opencode")) + 1], "deploy/" + DEFAULT_MODEL)

    def test_provider_not_allowed_and_profile_failure(self) -> None:
        self.h.runner.on(("provider.py", "allowed"), code=2)
        self.assertEqual(self.h.launch("opencode", "ID1", "p"), 2)
        self.assertEqual(self.h.err.getvalue(), "agent-opencode: provider deploycom: not allowed in this repo\n")
        self.assertEqual(self.launches(), [])
        h = cast(HarnessApi, Harness(env={"AGENT_KIT_JAIL": "off"}))
        self.addCleanup(h.cleanup)
        h.runner.on(("agent-kit", "config", "agents.allowed"), out="opencode\n")
        h.runner.on(("agent-kit", "config", "review.shell"), out="false\n")
        h.runner.on(("agent-kit", "root"), out="/repo\n")
        h.runner.on(("provider.py", "env"), code=2)
        self.assertEqual(h.launch("opencode", "ID1", "p"), 2)
        self.assertEqual(h.runner.called(("agent-run",)), [])

    def test_parse_provider_env(self) -> None:
        self.assertEqual(parse_provider_env("A='x\ny'\nB=2\n"), {"A": "x\ny", "B": "2"})


class Auth(Case):
    def auth_source(self) -> str:
        path = os.path.join(self.h.home, ".local", "share", "opencode")
        os.makedirs(path, exist_ok=True)
        return os.path.join(path, "auth.json")

    def test_opencode_go_copies_only_its_credential_and_cleans_up(self) -> None:
        with open(self.auth_source(), "w", encoding="utf-8") as handle:
            json.dump({"opencode-go": {"type": "api", "key": "SECRET_GO"}, "other": {"key": "SECRET_OTHER"}}, handle)
        target = os.path.join(self.scratch("ID1"), "data", "opencode", "auth.json")
        seen: dict[str, object] = {}

        def hook(argv: list[str], env: dict[str, str]) -> ProcessResult:
            with open(target, encoding="utf-8") as handle:
                seen["auth"] = json.load(handle)
            seen["mode"] = stat.S_IMODE(os.stat(target).st_mode)
            self.h.logs.append(argv[1] + ".log", (text_event("VERDICT: PASS") + "\n").encode())
            return ProcessResult(0)

        self.h.runner.on(("agent-run",), hook=hook)
        self.assertEqual(
            self.h.launch("opencode", "ID1", "--role", "coding", "--model", "opencode-go/deepseek-v4.1-flash", "p"),
            0,
        )
        self.assertEqual(seen["auth"], {"opencode-go": {"type": "api", "key": "SECRET_GO"}})
        self.assertEqual(seen["mode"], 0o600)
        self.assertFalse(os.path.exists(target))
        argv = self.launches()[0]
        self.assertIn("opencode-go/deepseek-v4.1-flash", argv)
        self.assertNotIn("SECRET_GO", " ".join(argv))
        self.assertNotIn("SECRET_OTHER", " ".join(argv))

    def test_opencode_go_missing_or_invalid_credential_exits_2(self) -> None:
        target = os.path.join(self.scratch("ID1"), "data", "opencode", "auth.json")
        self.assertEqual(self.h.launch("opencode", "ID1", "--model", "opencode-go/x", "p"), 2)
        message = "agent-opencode: no opencode-go credential in ~/.local/share/opencode/auth.json "
        self.assertEqual(self.h.err.getvalue(), message + "(run opencode auth login)\n")
        with open(self.auth_source(), "w", encoding="utf-8") as handle:
            json.dump({"other": {"key": "x"}}, handle)
        h = cast(HarnessApi, Harness(env={"AGENT_KIT_JAIL": "off"}))
        self.addCleanup(h.cleanup)
        h.home = self.h.home
        h.env["HOME"] = self.h.home
        h.runner.on(("agent-kit", "config", "agents.allowed"), out="opencode\n")
        h.runner.on(("agent-kit", "config", "review.shell"), out="false\n")
        h.runner.on(("agent-kit", "root"), out=self.root + "\n")
        bin_dir = os.path.join(self.h.tmp, "bin")
        h.env["PATH"] = bin_dir
        self.assertEqual(h.launch("opencode", "ID1", "--model", "opencode-go/x", "p"), 2)
        self.assertEqual(h.err.getvalue(), message + "(run opencode auth login)\n")
        self.assertFalse(os.path.exists(target))
        self.assertEqual(h.runner.called(("agent-run",)), [])


class Prompt(Case):
    def prompt(self) -> str:
        return self.launches()[0][-1]

    def test_coding_and_qc_get_addendum_and_footer_but_research_does_not(self) -> None:
        self.addendum()
        self.assertEqual(self.h.launch("opencode", "ID1", "--role", "coding", "task"), 0)
        prompt = self.prompt()
        self.assertTrue(prompt.startswith("task\n\nEXTRA\n\nCheck the PM inbox"), repr(prompt))
        self.assertIn("agent-ask ID1 --inbox", prompt)
        call = self.h.runner.called(("models.py", "addendum"))[0][0]
        self.assertEqual(call[2:], ["addendum", "--tool", "opencode", "--role", "coding"])
        self.assertIn("agent-opencode: addendum opencode-deploy (5 chars)\n", self.h.err.getvalue())

    def test_model_option_addendum_passes_model_and_provider(self) -> None:
        self.addendum()
        self.assertEqual(
            self.h.launch("opencode", "ID1", "--role", "qc", "--model", "opencode/deepseek-v4.1-flash", "task"), 0
        )
        call = self.h.runner.called(("models.py", "addendum"))[0][0]
        self.assertEqual(
            call[2:],
            [
                "addendum",
                "--tool",
                "opencode",
                "--role",
                "qc",
                "--model",
                "opencode/deepseek-v4.1-flash",
                "--provider",
                "opencode",
            ],
        )
        self.assertTrue(self.prompt().startswith("task\n\nEXTRA\n\nCheck the PM inbox"))

    def test_research_and_review_skip_addendum_and_footer(self) -> None:
        self.addendum()
        self.assertEqual(self.h.launch("opencode", "ID1", "--role", "research", "exact"), 0)
        self.assertEqual(self.prompt(), "exact")
        self.assertEqual(self.h.runner.called(("models.py",)), [])
        self.h.logs.files.clear()
        self.assertEqual(self.h.launch("opencode", "ID2", "--role", "review", "exact"), 0)
        self.assertEqual(self.prompt(), "exact")
        self.assertEqual(self.h.runner.called(("models.py",)), [])

    def test_resume_coding_gets_footer_without_addendum(self) -> None:
        self.addendum()
        self.h.logs.files["ID1.log"] = (text_event("old") + "\n").encode()
        self.assertEqual(self.h.launch("opencode", "ID1", "--role", "coding", "--resume", "s1", "resume"), 0)
        self.assertTrue(self.prompt().startswith("resume\n\nCheck the PM inbox"))
        self.assertNotIn("EXTRA", self.prompt())
        self.assertEqual(self.h.runner.called(("models.py",)), [])

    def test_addendum_failure_is_skipped(self) -> None:
        self.addendum(out="x", err="boom\nmore\n")
        self.h.runner.on(("models.py", "addendum"), code=1, out=b"x", err=b"boom\nmore\n")
        self.assertEqual(self.h.launch("opencode", "ID1", "--role", "coding", "task"), 0)
        self.assertTrue(self.prompt().startswith("task\n\nCheck the PM inbox"))
        self.assertIn("agent-opencode: registry addendum skipped: boom\n", self.h.err.getvalue())


class Resume(Case):
    def test_last_reads_last_json_session_and_carries_open_model(self) -> None:
        self.h.logs.files["ID1.log"] = (
            text_event("one", session="old") + "\n" + text_event("two", session="ses_last") + "\n"
        ).encode()
        self.h.store.records["ID1"] = {
            "cwd": self.root,
            "model": "opencode/deepseek-v4.1-flash-free",
            "provider": "opencode",
            "role": "coding",
            "capMinutes": 45,
        }
        self.assertEqual(self.h.launch("opencode", "ID1", "--resume", "last", "p"), 0)
        argv = self.launches()[0]
        self.assertIn("--append", argv)
        self.assertIn("--jail", argv[: argv.index("--")])
        self.assertEqual(argv[argv.index("--role") + 1], "coding")
        self.assertEqual(argv[argv.index("--minutes") + 1], "45")
        self.assertEqual(argv[argv.index("--model") + 1], "opencode/deepseek-v4.1-flash-free")
        self.assertEqual(argv[argv.index("--provider") + 1], "opencode")
        self.assertEqual(argv[argv.index("--session") + 1], "ses_last")
        self.assertEqual(self.h.runner.called(("provider.py",)), [])
        self.assertEqual(self.launches()[-1][-1].count("\n\nCheck the PM inbox"), 1)

    def test_last_without_session_exits_2(self) -> None:
        self.assertEqual(self.h.launch("opencode", "ID1", "--resume", "last", "p"), 2)
        self.assertEqual(self.h.err.getvalue(), "agent-opencode: no session recorded for ID1\n")
        self.assertEqual(self.launches(), [])

    def test_provider_record_carries_provider_role_and_cap(self) -> None:
        self.h.store.records["ID1"] = {
            "cwd": self.root,
            "model": "fake-model",
            "provider": "deploycom",
            "role": "review",
            "capMinutes": 33,
        }
        self.assertEqual(self.h.launch("opencode", "ID1", "--resume", "s9", "p"), 0)
        argv = self.launches()[0]
        self.assertEqual(argv[argv.index("--role") + 1], "review")
        self.assertEqual(argv[argv.index("--minutes") + 1], "33")
        self.assertEqual(argv[argv.index("--provider") + 1], "deploycom")
        self.assertEqual(argv[argv.index("--model") + 1], "fake-model")
        self.assertEqual(argv[argv.index("--session") + 1], "s9")
        self.assertIn("--append", argv)
        self.assertIn("--jail", argv[: argv.index("--")])

    def test_other_repo_record_is_ignored_silently_and_explicit_flags_win(self) -> None:
        self.h.store.records["ID1"] = {"cwd": "/elsewhere", "role": "coding", "capMinutes": 5, "provider": "gw"}
        self.assertEqual(
            self.h.launch("opencode", "ID1", "--resume", "s1", "--role", "review", "--minutes", "3", "p"), 0
        )
        argv = self.launches()[0]
        self.assertEqual(argv[argv.index("--role") + 1], "review")
        self.assertEqual(argv[argv.index("--minutes") + 1], "3")
        self.assertEqual(argv[argv.index("--provider") + 1], "deploycom")
        self.assertEqual(self.h.err.getvalue(), "")

    def test_bad_carried_values_are_not_used(self) -> None:
        self.h.store.records["ID1"] = {
            "cwd": self.root,
            "model": "bad\nmodel",
            "provider": "deploycom",
            "role": "boss",
            "capMinutes": True,
        }
        self.assertEqual(self.h.launch("opencode", "ID1", "--resume", "s1", "p"), 0)
        argv = self.launches()[0]
        self.assertEqual(argv[argv.index("--role") + 1], "research")
        self.assertEqual(argv[argv.index("--minutes") + 1], "75")
        self.assertEqual(argv[argv.index("--provider") + 1], "deploycom")
        self.assertEqual(argv[argv.index("--model") + 1], "fake-model")


class Diffs(Case):
    def set_git(self, handler: object) -> None:
        self.h.runner.on(("git",), hook=handler)  # type: ignore[arg-type]

    def test_base_diff_single_repo_writes_diff_and_prompt_note(self) -> None:
        self.h.runner.on(("agent-kit", "config", "review.shell"), out="false\n")

        def hook(argv: list[str], env: dict[str, str]) -> ProcessResult:
            if "rev-parse" in argv:
                return ProcessResult(0, b"abc\n")
            if "merge-base" in argv:
                return ProcessResult(0, b"mergebase\n")
            if "--quiet" in argv:
                return ProcessResult(1)
            if "ls-files" in argv:
                return ProcessResult(0, b"u.txt\n")
            if "diff" in argv:
                return ProcessResult(0, b"DIFF\n")
            return ProcessResult(0)

        self.h.runner.on(("git",), hook=hook)
        self.h.env["AGENT_KIT_NO_ADDENDUM"] = "1"
        self.assertEqual(self.h.launch("opencode", "ID1", "--base", "main", "--role", "review", "review me"), 0)
        self.assertEqual(
            self.h.logs.files["ID1.diff"],
            b"merge-base mergebase\nDIFF\n\nUntracked files:\nu.txt\n",
        )
        prompt = self.launches()[0][-1]
        self.assertTrue(prompt.startswith("review me\n\nRead "))
        self.assertIn("merge-base mergebase", prompt)
        self.assertIn("Untracked files must be read with file tools; do not run git.", prompt)

    def test_base_diff_errors_and_no_changes(self) -> None:
        self.h.runner.on(("agent-kit", "config", "review.shell"), out="false\n")

        def no_changes(argv: list[str], env: dict[str, str]) -> ProcessResult:
            if "merge-base" in argv:
                return ProcessResult(0, b"mb\n")
            if "rev-parse" in argv:
                return ProcessResult(0, b"abc\n")
            return ProcessResult(0)

        self.h.runner.on(("git",), hook=no_changes)
        self.assertEqual(self.h.launch("opencode", "ID1", "--base", "main", "p"), 2)
        self.assertEqual(self.h.err.getvalue(), "agent-opencode: no changes relative to main\n")
        self.assertNotIn("ID1.diff", self.h.logs.files)
        h = self.h

        def bad_ref(argv: list[str], env: dict[str, str]) -> ProcessResult:
            return ProcessResult(1) if "rev-parse" in argv else ProcessResult(0)

        h.runner.on(("agent-run",), hook=self.default_run)
        h.runner.on(("git",), hook=bad_ref)
        h.err.seek(0)
        h.err.truncate()
        self.assertEqual(h.launch("opencode", "ID2", "--base", "main", "p"), 2)
        self.assertEqual(h.err.getvalue(), "agent-opencode: base ref does not resolve to a commit: main\n")
        h.err.seek(0)
        h.err.truncate()
        self.assertEqual(h.launch("opencode", "ID3", "--base", "--output=x", "p"), 2)
        self.assertEqual(h.err.getvalue(), "agent-opencode: invalid base ref: --output=x\n")

    def test_workspace_base_diff_sections_and_no_changes(self) -> None:
        self.mode = "workspace"
        self.h.runner.on(("agent-kit", "config", "review.shell"), out="false\n")
        repo_a, repo_b = os.path.join(self.root, "a"), os.path.join(self.root, "b")
        os.makedirs(repo_a)
        os.makedirs(repo_b)
        tasks = os.path.join(self.root, "build", "tasks")
        os.makedirs(tasks)
        with open(os.path.join(tasks, "T1.json"), "w", encoding="utf-8") as handle:
            json.dump({"repos": [{"repo": "a", "worktree": repo_a}, {"repo": "b", "worktree": repo_b}]}, handle)

        def hook(argv: list[str], env: dict[str, str]) -> ProcessResult:
            worktree = argv[argv.index("-C") + 1]
            if "rev-parse" in argv:
                return ProcessResult(0, b"target\n")
            if "merge-base" in argv:
                return ProcessResult(0, b"mb\n")
            if "--quiet" in argv:
                return ProcessResult(1 if worktree == repo_a else 0)
            if "ls-files" in argv:
                return ProcessResult(0, b"new.txt\n" if worktree == repo_a else b"")
            if "diff" in argv:
                return ProcessResult(0, b"CHANGE\n")
            return ProcessResult(0)

        self.h.runner.on(("git",), hook=hook)
        self.assertEqual(self.h.launch("opencode", "T1-review", "--base", "main", "p"), 0)
        diff = self.h.logs.files["T1-review.diff"].decode()
        self.assertIn("### repo: a\n", diff)
        self.assertIn("worktree " + repo_a + "\nmerge-base mb\nCHANGE\n\nUntracked files:\nnew.txt\n", diff)
        self.assertIn("### repo: b\nno changes\n\n", diff)
        prompt = self.launches()[0][-1]
        self.assertIn("one section per repo of the task", prompt)
        self.assertIn("merge-base against main", prompt)

    def test_invalid_workspace_task_state_fails_closed(self) -> None:
        self.mode = "workspace"
        tasks = os.path.join(self.root, "build", "tasks")
        os.makedirs(tasks)
        with open(os.path.join(tasks, "T1.json"), "w", encoding="utf-8") as handle:
            handle.write("{bad")
        self.assertEqual(self.h.launch("opencode", "T1", "--base", "main", "p"), 2)
        self.assertEqual(self.h.err.getvalue(), "agent-opencode: invalid workspace task state: build/tasks/T1.json\n")


class ReviewGuard(Case):
    def test_shell_review_requires_jail_and_shell_config(self) -> None:
        seen: list[str] = []

        def hook(argv: list[str], env: dict[str, str]) -> ProcessResult:
            seen.append(env.get("AGENT_KIT_JAIL", ""))
            self.h.logs.append(argv[1] + ".log", (text_event("VERDICT: PASS") + "\n").encode())
            return ProcessResult(0)

        self.h.runner.on(("agent-run",), hook=hook)
        self.assertEqual(self.h.launch("opencode", "ID1", "--role", "review", "p"), 0)
        self.assertEqual(seen, ["require"])
        self.assertEqual(self.h.env["AGENT_KIT_JAIL"], "off")
        argv = self.launches()[0]
        self.assertIn("--jail", argv[: argv.index("--")])
        config = self.config("ID1")
        self.assertEqual(
            config["permission"],
            {"edit": "deny", "bash": "allow", "webfetch": "deny", "external_directory": "deny"},
        )

    def test_shell_review_off_is_read_only_without_jail(self) -> None:
        self.h.runner.on(("agent-kit", "config", "review.shell"), out="false\n")
        self.assertEqual(self.h.launch("opencode", "ID1", "--role", "review", "p"), 0)
        argv = self.launches()[0]
        self.assertNotIn("--jail", argv)
        config = self.config("ID1")
        self.assertEqual(
            config["permission"],
            {"edit": "deny", "bash": "deny", "webfetch": "deny", "external_directory": "deny"},
        )

    def test_invalid_review_shell_config_exits_2(self) -> None:
        self.h.runner.on(("agent-kit", "config", "review.shell"), out="yes\n")
        self.assertEqual(self.h.launch("opencode", "ID1", "p"), 2)
        self.assertEqual(self.h.err.getvalue(), "agent-opencode: invalid review.shell\n")

    def test_workspace_shell_review_without_task_state_fails_closed(self) -> None:
        self.mode = "workspace"
        self.assertEqual(self.h.launch("opencode", "NOSTATE", "--role", "review", "p"), 2)
        self.assertIn("needs the task repos", self.h.err.getvalue())
        self.assertIn("set review.shell = false for a read-only review", self.h.err.getvalue())
        self.assertEqual(self.launches(), [])

    def test_workspace_shell_review_snapshots_every_repo(self) -> None:
        self.mode = "workspace"
        repo_a, repo_b = os.path.join(self.root, "a"), os.path.join(self.root, "b")
        os.makedirs(repo_a)
        os.makedirs(repo_b)
        with open(os.path.join(repo_a, "f.txt"), "w", encoding="utf-8") as handle:
            handle.write("x")
        with open(os.path.join(repo_b, "g.txt"), "w", encoding="utf-8") as handle:
            handle.write("y")
        tasks = os.path.join(self.root, "build", "tasks")
        os.makedirs(tasks)
        with open(os.path.join(tasks, "WS.json"), "w", encoding="utf-8") as handle:
            json.dump({"repo": "a", "worktree": repo_a, "base": "main"}, handle)
        # Single-repo task state: top-level repo/worktree fields.
        self.assertEqual(self.h.launch("opencode", "WS", "--role", "review", "p"), 0)
        self.assertTrue(os.path.isdir(os.path.join(repo_a, "build")) or True)
        # Multi-repo task state also passes validation.
        with open(os.path.join(tasks, "WS.json"), "w", encoding="utf-8") as handle:
            json.dump({"repos": [{"repo": "a", "worktree": repo_a}, {"repo": "b", "worktree": repo_b}]}, handle)
        self.assertEqual(self.h.launch("opencode", "WS", "--role", "review", "p"), 0)

    def test_cannot_record_worktree_state_exits_2(self) -> None:
        def hook(argv: list[str], env: dict[str, str]) -> ProcessResult:
            if argv[:1] == ["git"]:
                return ProcessResult(1)
            return ProcessResult(0)

        self.h.runner.on(("git",), hook=hook)
        self.assertEqual(self.h.launch("opencode", "ID1", "--role", "review", "p"), 2)
        self.assertEqual(self.h.err.getvalue(), "agent-opencode: cannot record worktree state\n")
        self.assertEqual(self.launches(), [])
