"""Codex adapter: args, gate, jail probe, providers/proxy/failover, resume, cache flags, prompts and post-run."""

import os
import unittest
from dataclasses import dataclass
from typing import cast

from agentkit.adapters.workers.codex import (
    DEFAULT_MODEL,
    last_usage_line,
)
from agentkit.adapters.workers.codex_state import last_thread_id
from agentkit.ports.worker import ProcessResult
from agentkit.tests.test_worker_claude import HarnessApi
from agentkit.tests.worker_fakes import Harness

CODEX_LIBS = (
    "safefile.py",
    "usage.py",
    "ledger.py",
    "provider.py",
    "models.py",
    "tokencap.py",
    "quota.py",
    "codex_proxy.py",
    "toolpick.sh",
    "flutter-sdk.sh",
)
USAGE_LINE = (
    "usage: model=gpt-6-luna provider=openai requests=1 prompt=10 cached=0 hit=0.0% miss=10 output=2 reasoning=0"
)
GOOD_RECORD = {"cwd": "ROOT"}


@dataclass
class RunSpec:
    log_text: str | None = "log\n"
    code: int = 0
    result_text: str | None = "answer"
    probe: ProcessResult | None = None


def root_of(h: HarnessApi) -> str:
    return os.path.join(h.tmp, "repo")


def make_tool(path: str) -> None:
    with open(path, "w", encoding="utf-8") as handle:
        handle.write("#!/bin/sh\n")
    os.chmod(path, 0o755)


def thread_event(thread: str) -> str:
    return f'{{"type":"thread.started","thread_id":"{thread}"}}\n'


class Case(unittest.TestCase):
    def setUp(self) -> None:
        self.h = self.make()
        self.root = root_of(self.h)

    def make(self, env: dict[str, str] | None = None) -> HarnessApi:
        merged = {"AGENT_KIT_JAIL": "off"}
        merged.update(env or {})
        h = cast(HarnessApi, Harness(lib_files=CODEX_LIBS, env=merged))
        self.addCleanup(h.cleanup)
        root = root_of(h)
        os.makedirs(os.path.join(root, "build", "logs"), exist_ok=True)
        h.runner.on(("agent-kit", "root"), hook=lambda argv, env: ProcessResult(0, (root + "\nrepo\n").encode()))
        h.runner.on(("agent-kit", "config", "agents.allowed"), out="codex\n")
        h.runner.on(("usage.py", "codex"), out=USAGE_LINE + "\n")
        self.install_run(h)
        return h

    def write_run(self, h: HarnessApi, argv: list[str], spec: RunSpec) -> ProcessResult:
        if spec.log_text is not None:
            h.logs.append(argv[1] + ".log", spec.log_text.encode())
        if spec.result_text is not None and "-o" in argv:
            path = argv[argv.index("-o") + 1]
            with open(path, "wb") as handle:
                handle.write(spec.result_text.encode())
        return ProcessResult(spec.code)

    def install_run(self, h: HarnessApi, spec: RunSpec | None = None) -> None:
        run_spec = spec or RunSpec()

        def hook(argv: list[str], env: dict[str, str]) -> ProcessResult:
            if len(argv) > 1 and argv[1] == "--jail-probe":
                return run_spec.probe if run_spec.probe is not None else ProcessResult(0)
            return self.write_run(h, argv, run_spec)

        h.runner.on(("agent-run",), hook=hook)

    def launches(self, h: HarnessApi | None = None) -> list[list[str]]:
        target = h or self.h
        return [
            call[0]
            for call in target.runner.called(("agent-run",))
            if not (len(call[0]) > 1 and call[0][1] == "--jail-probe")
        ]

    def probes(self, h: HarnessApi | None = None) -> list[list[str]]:
        target = h or self.h
        return [
            call[0]
            for call in target.runner.called(("agent-run",))
            if len(call[0]) > 1 and call[0][1] == "--jail-probe"
        ]

    def check_run_args(self, argv: list[str], expected: str) -> None:
        self.assertEqual(argv[: argv.index("--")], ["agent-run", *expected.split()])

    def cache_harness(self, h: HarnessApi, flutter_copy: str | None = None) -> str:
        tool_bin = os.path.join(h.tmp, "toolbin")
        os.makedirs(tool_bin, exist_ok=True)
        for name in ("go", "pnpm", "node", "flutter", "npm"):
            make_tool(os.path.join(tool_bin, name))
        h.env["PATH"] = tool_bin
        root = root_of(h)

        def bash_hook(argv: list[str], env: dict[str, str]) -> ProcessResult:
            script = argv[2] if len(argv) > 2 else ""
            if "flutter_sdk_prepare" in script:
                return ProcessResult(0, (flutter_copy or os.path.join(root, "build", "flutter-sdk", "3.27.0")).encode())
            return ProcessResult(0)

        def pnpm_hook(argv: list[str], env: dict[str, str]) -> ProcessResult:
            if "--version" in argv:
                return ProcessResult(0, b"10.0.0\n")
            return ProcessResult(0)

        h.runner.on(("bash",), hook=bash_hook)
        h.runner.on(("pnpm",), hook=pnpm_hook)
        return tool_bin


class ParseArgs(Case):
    def check(self, args: tuple[str, ...], code: int, err: str = "", out: str = "") -> None:
        self.assertEqual(self.h.launch("codex", *args), code, args)
        self.assertEqual(self.h.err.getvalue(), err, args)
        self.assertEqual(self.h.out.getvalue(), out, args)
        self.assertEqual(self.launches(), [])
        self.h.err.seek(0)
        self.h.out.seek(0)
        self.h.err.truncate()
        self.h.out.truncate()

    def test_errors_and_contract_messages(self) -> None:
        self.check(("a/b", "p"), 2, "agent-codex: invalid run ID\n")
        self.check(("--help",), 2, out="no prompt\n")
        self.check(("ID1", "--minutes"), 2, "missing value for --minutes\n")
        self.check(("ID1", "--model", "", "p"), 2, "missing value for --model\n")
        self.check(("ID1", "--role"), 2, "missing value for --role\n")
        self.check(("ID1", "--role", "", "p"), 2, "invalid role: \n")
        self.check(("ID1", "--role", "boss", "p"), 2, "invalid role: boss\n")
        self.check(("ID1", "--zzz", "p"), 2, out="unknown flag --zzz\n")
        self.check(("ID1",), 2, out="no prompt\n")

    def test_allow_gate_and_root_failure(self) -> None:
        self.h.runner.on(("agent-kit", "config", "agents.allowed"), out="deepseek\n")
        self.assertEqual(self.h.launch("codex", "ID1", "p"), 3)
        self.assertEqual(self.h.err.getvalue(), f"agent-codex: not in agents.allowed for {self.root}\n")
        h = self.make()
        h.runner.on(("agent-kit", "root"), hook=lambda argv, env: ProcessResult(2))
        self.assertEqual(h.launch("codex", "ID1", "p"), 2)
        self.assertEqual(self.launches(h), [])


class ArgvAndDefaults(Case):
    def test_defaults_argv_prompt_and_cleanup(self) -> None:
        self.assertEqual(self.h.launch("codex", "ID1", "hello"), 0)
        argv = self.launches()[0]
        result_path = argv[argv.index("-o") + 1]
        self.assertEqual(
            argv[: argv.index("-o") + 2],
            [
                "agent-run",
                "ID1",
                "--minutes",
                "20",
                "--model",
                DEFAULT_MODEL,
                "--effort",
                "low",
                "--sandbox",
                "workspace-write",
                "--launcher",
                "agent-codex",
                "--jail",
                "--",
                "codex",
                "exec",
                "--json",
                "-m",
                DEFAULT_MODEL,
                "-c",
                "model_reasoning_effort=low",
                "-c",
                "model_reasoning_summary=concise",
                "-s",
                "workspace-write",
                "-o",
                result_path,
            ],
        )
        self.assertTrue(result_path.endswith("/result.out"))
        self.assertIn("/tmp/jail-ID1/agent-codex.", result_path)
        prompt = argv[-1]
        self.assertTrue(prompt.startswith("hello\n\nCheck the PM inbox only by prefixing"), prompt)
        self.assertIn("agent-ask ID1 --inbox", prompt)
        self.assertIn("never cutting validation, error handling or tests.", prompt)
        self.assertNotIn("--role", argv[: argv.index("--")])
        self.assertIn("--jail", argv[: argv.index("--")])
        self.assertNotIn("--append", argv[: argv.index("--")])
        self.assertEqual(self.h.dirs, [self.root])
        self.assertFalse(os.path.exists(os.path.dirname(result_path)))
        self.assertEqual(self.probes(), [])
        self.assertEqual(self.h.logs.text("ID1.out"), "answer\n" + USAGE_LINE + "\n")

    def test_role_model_effort_minutes_and_read_only(self) -> None:
        self.assertEqual(
            self.h.launch(
                "codex",
                "ID1",
                "--role",
                "review",
                "--model",
                "gpt-x",
                "--effort",
                "high",
                "--minutes",
                "9",
                "--sandbox",
                "read-only",
                "p",
                "ignored",
            ),
            0,
        )
        argv = self.launches()[0]
        self.check_run_args(
            argv,
            "ID1 --role review --minutes 9 --model gpt-x --effort high --sandbox read-only --launcher agent-codex",
        )
        self.assertIn(" -s read-only ".replace("  ", " "), " " + " ".join(argv) + " ")
        self.assertEqual(argv[-1].split("\n\nCheck", 1)[0], "p")
        self.assertEqual(self.probes(), [])
        self.assertEqual(self.h.runner.called(("agent-kit", "config", "sandbox.loopback_modes")), [])


class AddendumAndFooter(Case):
    def test_fresh_gets_addendum_and_resume_skips_it(self) -> None:
        self.h.env["AGENT_KIT_NO_ADDENDUM"] = ""
        self.h.runner.on(("models.py", "addendum"), out="EXTRA\n", err="addendum: codex-deploy\n")
        self.assertEqual(self.h.launch("codex", "ID1", "task"), 0)
        prompt = self.launches()[0][-1]
        self.assertTrue(prompt.startswith("task\n\nEXTRA\n\nCheck the PM inbox"), prompt)
        call = self.h.runner.called(("models.py", "addendum"))[0][0]
        self.assertEqual(
            call[2:],
            ["addendum", "--tool", "codex", "--model", DEFAULT_MODEL, "--provider", "", "--role", ""],
        )
        self.assertIn("agent-codex: addendum codex-deploy (5 chars)\n", self.h.err.getvalue())
        self.assertEqual(self.h.launch("codex", "ID2", "--resume", "s1", "again"), 0)
        self.assertTrue(self.launches()[1][-1].startswith("again\n\nCheck the PM inbox"))
        self.assertEqual(len(self.h.runner.called(("models.py", "addendum"))), 1)

    def test_addendum_failure_is_skipped(self) -> None:
        self.h.env["AGENT_KIT_NO_ADDENDUM"] = ""
        self.h.runner.on(("models.py", "addendum"), code=1, out="x", err="boom\nmore\n")
        self.assertEqual(self.h.launch("codex", "ID1", "task"), 0)
        self.assertTrue(self.launches()[0][-1].startswith("task\n\nCheck the PM inbox"))
        self.assertIn("agent-codex: registry addendum skipped: boom\n", self.h.err.getvalue())


class Resume(Case):
    def test_last_reads_last_valid_thread_id(self) -> None:
        self.h.logs.files["ID1.log"] = (
            "not json\n" + thread_event("bad/id") + thread_event("th1") + thread_event("th2")
        ).encode()
        self.assertEqual(self.h.launch("codex", "ID1", "--resume", "last", "p"), 0)
        argv = self.launches()[0]
        self.assertIn("--append", argv[: argv.index("--")])
        tail = argv[argv.index("--") :]
        self.assertEqual(tail[tail.index("resume") + 1], "th2")
        self.assertEqual(last_thread_id(thread_event("ok") + thread_event("bad/id")), "ok")

    def test_last_without_session_exits_2(self) -> None:
        self.assertEqual(self.h.launch("codex", "ID1", "--resume", "last", "p"), 2)
        self.assertEqual(self.h.err.getvalue(), "agent-codex: no session recorded for ID1\n")
        self.assertEqual(self.launches(), [])

    def test_carries_fields_and_provider(self) -> None:
        self.h.store.records["ID1"] = {
            "cwd": self.root,
            "model": "gpt-x",
            "effort": "high",
            "capMinutes": 9,
            "sandbox": "read-only",
            "provider": "gw",
        }
        self.h.runner.on(
            ("provider.py", "env"),
            out=(
                "AGENT_KIT_PROVIDER_BASE_URL=https://gw/v1\n"
                "AGENT_KIT_PROVIDER_MODEL=other-model\nAGENT_KIT_PROVIDER_KEY=sk-secret\n"
            ),
        )
        self.h.runner.on(("provider.py", "limits"), out="\n1000\n")
        self.assertEqual(self.h.launch("codex", "ID1", "--resume", "s1", "p"), 0)
        argv = self.launches()[0]
        self.check_run_args(
            argv,
            "ID1 --append --minutes 9 --model gpt-x --effort high --sandbox read-only "
            "--launcher agent-codex --provider gw",
        )
        self.assertIn("resume", argv[argv.index("--") :])
        self.assertIn('model_providers.gw.base_url="https://gw/v1"', argv)
        self.assertIn("model_context_window=1000", argv)
        self.assertNotIn("--jail", argv[: argv.index("--")])
        env = self.h.runner.called(("agent-run",))[0][1]
        self.assertEqual(env["AGENT_KIT_PROVIDER_KEY"], "sk-secret")
        self.assertNotIn("sk-secret", " ".join(argv))

    def test_other_repo_record_is_ignored(self) -> None:
        self.h.store.records["ID1"] = {
            "cwd": "/elsewhere",
            "model": "gpt-carried",
            "effort": "high",
            "capMinutes": 9,
            "sandbox": "danger-full-access",
            "provider": "gw",
            "flags": "go",
        }
        self.assertEqual(self.h.launch("codex", "ID1", "--resume", "s1", "p"), 0)
        self.assertEqual(
            self.h.err.getvalue(),
            "agent-codex: ignoring registry of ID1 from another repo (/elsewhere)\n",
        )
        argv = self.launches()[0]
        self.check_run_args(
            argv,
            f"ID1 --append --minutes 20 --model {DEFAULT_MODEL} --effort low "
            "--sandbox workspace-write --launcher agent-codex --jail",
        )
        self.assertNotIn("--flags", argv)
        self.assertNotIn("--provider", argv)

    def test_invalid_carried_provider_exits_2(self) -> None:
        self.h.store.records["ID1"] = {"cwd": self.root, "provider": "Bad!"}
        self.assertEqual(self.h.launch("codex", "ID1", "--resume", "s1", "p"), 2)
        self.assertEqual(self.h.err.getvalue(), "agent-codex: provider Bad!: invalid name\n")
        self.assertEqual(self.launches(), [])

    def test_explicit_flags_override_carried_and_other_provider_drops_model(self) -> None:
        self.h.store.records["ID1"] = {
            "cwd": self.root,
            "model": "gpt-carried",
            "effort": "high",
            "capMinutes": 7,
            "sandbox": "read-only",
            "provider": "gw",
        }
        self.h.runner.on(
            ("provider.py", "env"),
            out=(
                "AGENT_KIT_PROVIDER_BASE_URL=https://other/v1\nAGENT_KIT_PROVIDER_MODEL=other-model\n"
                "AGENT_KIT_PROVIDER_KEY=sk-1\n"
            ),
        )
        self.assertEqual(
            self.h.launch(
                "codex",
                "ID1",
                "--resume",
                "s1",
                "--model",
                "gpt-explicit",
                "--effort",
                "low",
                "--minutes",
                "3",
                "--provider",
                "other",
                "p",
            ),
            0,
        )
        argv = self.launches()[0]
        self.assertEqual(argv[argv.index("--model") + 1], "gpt-explicit")
        self.assertEqual(argv[argv.index("--effort") + 1], "low")
        self.assertEqual(argv[argv.index("--minutes") + 1], "3")
        self.assertIn("model_provider=other", argv)
        self.assertIn('model_providers.other.base_url="https://other/v1"', argv)
        self.assertEqual(self.h.launch("codex", "ID2", "--resume", "s1", "--provider", "other", "p"), 0)
        self.assertEqual(self.launches()[1][self.launches()[1].index("--model") + 1], "other-model")

    def test_provider_profile_model_and_different_provider_uses_profile_model(self) -> None:
        self.h.store.records["ID1"] = {"cwd": self.root, "model": "gpt-carried", "provider": "gw"}

        def env_hook(argv: list[str], env: dict[str, str]) -> ProcessResult:
            name = argv[argv.index("--name") + 1]
            model = "other-model" if name == "other" else "gw-model"
            return ProcessResult(
                0,
                f"AGENT_KIT_PROVIDER_BASE_URL=https://{name}/v1\n"
                f"AGENT_KIT_PROVIDER_MODEL={model}\nAGENT_KIT_PROVIDER_KEY=sk-1\n".encode(),
            )

        self.h.runner.on(("provider.py", "env"), hook=env_hook)
        self.assertEqual(self.h.launch("codex", "ID1", "--resume", "s1", "p"), 0)
        self.assertEqual(self.launches()[0][self.launches()[0].index("--model") + 1], "gpt-carried")
        self.assertEqual(self.h.launch("codex", "ID2", "--resume", "s5", "--provider", "other", "p"), 0)
        argv = self.launches()[1]
        self.assertEqual(argv[argv.index("--model") + 1], "other-model")
        self.assertIn("model_provider=other", argv)

    def test_provider_resume_down_exits_75(self) -> None:
        self.h.store.records["ID1"] = {"cwd": self.root, "provider": "b"}
        self.h.runner.on(("provider.py", "status"), code=3)
        self.assertEqual(self.h.launch("codex", "ID1", "--resume", "s1", "--providers", "a,b", "p"), 75)
        self.assertEqual(self.h.logs.text("ID1.out"), "provider b down; cannot resume on it\n")
        self.assertEqual(self.h.err.getvalue(), "provider b down; cannot resume on it\n")
        self.assertEqual(self.launches(), [])
        status = self.h.runner.called(("provider.py", "status"))[0][0]
        self.assertEqual(status[3:], ["--name", "b"])

    def test_carried_sandbox_falls_back_when_probe_fails(self) -> None:
        h = self.make({"AGENT_KIT_JAIL": "auto"})
        h.store.records["ID1"] = {"cwd": root_of(h), "sandbox": "danger-full-access"}
        self.install_run(h, RunSpec(probe=ProcessResult(1, b"no bwrap\n")))
        self.assertEqual(h.launch("codex", "ID1", "--resume", "s1", "p"), 0)
        argv = self.launches(h)[0]
        self.assertEqual(argv[argv.index("--sandbox") + 1], "workspace-write")
        self.assertIn("--jail", argv[: argv.index("--")])
        self.assertEqual(h.err.getvalue(), "agent-codex: jail unavailable (no bwrap); using workspace-write\n")


class Failover(Case):
    def attempts(self, outcomes: list[tuple[int, str]]) -> None:
        remaining = list(outcomes)

        def hook(argv: list[str], env: dict[str, str]) -> ProcessResult:
            code, text = remaining.pop(0)
            self.h.logs.append("ID1.out", text.encode())
            return ProcessResult(code)

        self.h.runner.on(("agent-x",), hook=hook)

    def test_down_provider_skipped_then_next_succeeds(self) -> None:
        self.h.runner.on(("provider.py", "plan"), out="a\nb\n")

        def probe_hook(argv: list[str], env: dict[str, str]) -> ProcessResult:
            name = argv[argv.index("--name") + 1]
            if name == "a":
                return ProcessResult(3, b"agent-codex: provider a down (dns)\n")
            return ProcessResult(0)

        self.h.runner.on(("provider.py", "probe"), hook=probe_hook)
        self.attempts(
            [(0, "ok\nusage: model=m provider=p requests=1 prompt=1 cached=0 hit=0.0% miss=1 output=1 reasoning=0\n")]
        )
        self.assertEqual(self.h.launch("codex", "ID1", "--model", "m", "--providers", "a,b", "p"), 0)
        relaunch = self.h.runner.called(("agent-x",))[0]
        self.assertEqual(relaunch[0][1:], ["ID1", "--provider", "b", "--model", "m", "p"])
        self.assertEqual(relaunch[1]["AGENT_KIT_FAILOVER_APPEND"], "0")
        self.assertEqual(self.h.err.getvalue(), "agent-codex: provider a down (dns)\n")
        self.assertEqual(self.launches(), [])

    def test_failed_attempt_probes_down_and_retries_next_with_note(self) -> None:
        self.h.runner.on(("provider.py", "plan"), out="a\nb\n")
        calls = {"a": 0}

        def probe_hook(argv: list[str], env: dict[str, str]) -> ProcessResult:
            name = argv[argv.index("--name") + 1]
            if name == "a":
                calls["a"] += 1
                if calls["a"] > 1:
                    return ProcessResult(3, b"agent-codex: provider a down (http 503)\n")
            return ProcessResult(0)

        self.h.runner.on(("provider.py", "probe"), hook=probe_hook)
        self.attempts(
            [
                (1, "failed\nusage: unavailable (no completed turn)\n"),
                (
                    0,
                    "fixed\nusage: model=m provider=p requests=1 prompt=1 cached=0 hit=0.0% miss=1 "
                    "output=1 reasoning=0\n",
                ),
            ]
        )
        self.assertEqual(self.h.launch("codex", "ID1", "--providers", "a,b", "p"), 0)
        calls_made = self.h.runner.called(("agent-x",))
        self.assertEqual(
            [c[0][1:] for c in calls_made],
            [["ID1", "--provider", "a", "p"], ["ID1", "--provider", "b", "p"]],
        )
        self.assertEqual([c[1]["AGENT_KIT_FAILOVER_APPEND"] for c in calls_made], ["0", "1"])
        lines = self.h.logs.text("ID1.out").splitlines()
        usage = [i for i, line in enumerate(lines) if line.startswith("usage: ")]
        notes = [i for i, line in enumerate(lines) if line == "provider a down (http 503); retrying on b"]
        self.assertEqual(len(usage), 2)
        self.assertEqual(len(notes), 1)
        self.assertLess(usage[0], notes[0])
        self.assertLess(notes[0], usage[1])

    def test_output_tokens_prevent_failover(self) -> None:
        self.h.runner.on(("provider.py", "plan"), out="a\nb\n")
        self.attempts(
            [
                (7, "usage: model=x provider=p requests=1 prompt=1 cached=0 hit=0.0% miss=1 output=5 reasoning=0\n"),
            ]
        )
        self.assertEqual(self.h.launch("codex", "ID1", "--providers", "a,b", "p"), 7)
        self.assertEqual(len(self.h.runner.called(("agent-x",))), 1)
        self.assertEqual(len(self.h.runner.called(("provider.py", "probe"))), 1)
        self.assertEqual(self.h.err.getvalue(), "")
        self.assertEqual(last_usage_line("usage: a\nusage: output=0\n"), "usage: output=0")

    def test_no_usable_provider_exits_75_with_notes(self) -> None:
        self.h.runner.on(("provider.py", "plan"), out="a\n")
        probes = iter([0, 3])
        self.h.runner.on(
            ("provider.py", "probe"),
            hook=lambda argv, env: ProcessResult(next(probes), b"agent-codex: provider a down (dns)\n"),
        )
        self.attempts([(1, "usage: unavailable\n")])
        self.assertEqual(self.h.launch("codex", "ID1", "--providers", "a", "p"), 75)
        self.assertEqual(
            self.h.err.getvalue(),
            "agent-codex: provider a down (dns)\nagent-codex: no usable provider (a)\n",
        )
        out = self.h.logs.text("ID1.out")
        self.assertTrue(out.endswith("provider a down (dns)\nagent-codex: no usable provider (a)\n"), out)

    def test_child_refusal_and_plan_error_pass_through(self) -> None:
        self.h.runner.on(("provider.py", "plan"), out="a\n")
        self.attempts([(75, "")])
        self.assertEqual(self.h.launch("codex", "ID1", "--providers", "a", "p"), 75)
        self.assertEqual(self.h.err.getvalue(), "")
        h = self.make()
        h.runner.on(("provider.py", "plan"), code=2)
        self.assertEqual(h.launch("codex", "ID1", "--providers", "a", "p"), 2)
        self.assertEqual(self.launches(h), [])

    def test_provider_flag_conflicts(self) -> None:
        self.assertEqual(self.h.launch("codex", "ID1", "--provider", "a", "--providers", "b", "p"), 2)
        self.assertEqual(self.h.err.getvalue(), "agent-codex: --provider and --providers are mutually exclusive\n")
        h = self.make()
        self.assertEqual(h.launch("codex", "ID1", "--providers", "A,", "p"), 2)
        self.assertEqual(h.err.getvalue(), "agent-codex: invalid providers list\n")


class JailAndLoopback(Case):
    def test_jail_off_is_silent_and_explicit_danger_needs_jail(self) -> None:
        self.assertEqual(self.h.launch("codex", "ID1", "p"), 0)
        self.assertEqual(self.probes(), [])
        self.assertEqual(self.h.err.getvalue(), "")
        self.assertIn("--jail", self.launches()[0][: self.launches()[0].index("--")])
        self.assertEqual(self.h.launch("codex", "ID2", "--sandbox", "danger-full-access", "p"), 2)
        self.assertEqual(
            self.h.err.getvalue(),
            "agent-codex: danger-full-access needs the jail: disabled by configuration\n",
        )

    def test_probe_success_escalates_to_danger_full_access(self) -> None:
        h = self.make({"AGENT_KIT_JAIL": "auto"})
        self.assertEqual(h.launch("codex", "ID1", "p"), 0)
        self.assertEqual(len(self.probes(h)), 1)
        argv = self.launches(h)[0]
        self.assertEqual(argv[argv.index("--sandbox") + 1], "danger-full-access")
        self.assertIn("-s", argv)
        self.assertIn("danger-full-access", argv)
        self.assertEqual(h.err.getvalue(), "")

    def test_probe_failure_falls_back_and_errors_propagate(self) -> None:
        h = self.make({"AGENT_KIT_JAIL": "auto"})
        self.install_run(h, RunSpec(probe=ProcessResult(1, b"no bwrap\n")))
        self.assertEqual(h.launch("codex", "ID1", "p"), 0)
        argv = self.launches(h)[0]
        self.assertEqual(argv[argv.index("--sandbox") + 1], "workspace-write")
        self.assertEqual(h.err.getvalue(), "agent-codex: jail unavailable (no bwrap); using workspace-write\n")
        h2 = self.make({"AGENT_KIT_JAIL": "auto"})
        self.install_run(h2, RunSpec(probe=ProcessResult(2, b"bad jail config\n")))
        self.assertEqual(h2.launch("codex", "ID1", "p"), 2)
        self.assertEqual(h2.err.getvalue(), "agent-codex: bad jail config\n")
        self.assertEqual(self.launches(h2), [])
        h3 = self.make({"AGENT_KIT_JAIL": "auto"})
        self.install_run(h3, RunSpec(probe=ProcessResult(1, b"probe failed\n")))
        self.assertEqual(h3.launch("codex", "ID1", "--sandbox", "danger-full-access", "p"), 2)
        self.assertEqual(h3.err.getvalue(), "agent-codex: danger-full-access needs the jail: probe failed\n")

    def test_cache_flags_skip_probe_and_invalid_id_refused(self) -> None:
        self.cache_harness(self.h)
        self.assertEqual(self.h.launch("codex", "ID1", "--go", "p"), 0)
        self.assertEqual(self.probes(), [])
        argv = self.launches()[0]
        self.assertNotIn("--jail", argv[: argv.index("--")])
        self.assertEqual(argv[argv.index("--sandbox") + 1], "workspace-write")
        h = self.make()
        self.assertEqual(h.launch("codex", "../evil", "p"), 2)
        self.assertEqual(h.err.getvalue(), "agent-codex: invalid run ID\n")

    def test_loopback_modes_and_workspace_root(self) -> None:
        h = self.make({"AGENT_KIT_JAIL": "off"})
        self.cache_harness(h)
        root = root_of(h)
        h.runner.on(("go",), out=os.path.join(root, "go-cache") + "\n")
        os.makedirs(os.path.join(root, "go-cache"), exist_ok=True)
        h.runner.on(("agent-kit", "config", "sandbox.loopback_modes"), out="go\n")
        self.assertEqual(h.launch("codex", "ID1", "--go", "p"), 0)
        argv = self.launches(h)[0]
        self.assertIn("sandbox_workspace_write.network_access=true", argv)
        prompt = argv[-1]
        self.assertIn("this mode has full network access", prompt)
        self.assertIn("warm go <dir relative to ROOT>", prompt)
        self.assertEqual(h.launch("codex", "ID2", "--pnpm", "p"), 0)
        self.assertNotIn("sandbox_workspace_write.network_access=true", self.launches(h)[1])
        h.runner.on(("agent-kit", "root"), hook=lambda a, e: ProcessResult(0, (root + "\nworkspace\n").encode()))
        h.runner.on(("agent-kit", "config", "sandbox.loopback_modes"), out="pnpm\n")
        self.assertEqual(h.launch("codex", "ID3", "--pnpm", "p"), 0)
        argv3 = self.launches(h)[2]
        self.assertIn("--skip-git-repo-check", argv3)
        self.assertIn("sandbox_workspace_write.network_access=true", argv3)
        self.assertIn("For pnpm, work offline:", argv3[-1])

    def test_loopback_npm_flutter_gradle_and_config_error(self) -> None:
        h = self.make({"AGENT_KIT_JAIL": "off"})
        self.cache_harness(h)
        root = root_of(h)
        h.runner.on(("agent-kit", "config", "sandbox.loopback_modes"), out="npm\nflutter\n")
        self.assertEqual(h.launch("codex", "ID1", "--npm", "p"), 0)
        self.assertIn("sandbox_workspace_write.network_access=true", self.launches(h)[0])
        self.assertEqual(h.launch("codex", "ID2", "--flutter", "p"), 0)
        self.assertIn("sandbox_workspace_write.network_access=true", self.launches(h)[1])
        self.assertIn("For Flutter, work offline:", self.launches(h)[1][-1])
        self._seed_gradle(h)
        h.runner.on(("agent-kit", "config", "sandbox.loopback_modes"), out="gradle\n")
        self.assertEqual(h.launch("codex", "ID3", "--gradle", "p"), 0)
        argv = self.launches(h)[2]
        self.assertIn("sandbox_workspace_write.network_access=true", argv)
        self.assertIn("This Gradle session has full network access (opt-in)", argv[-1])
        self.assertTrue(
            os.path.isfile(
                os.path.join(root, "build", "gradle-home", "wrapper", "dists", "gradle-9.0-bin", "hash", "dist.txt")
            )
        )
        h.runner.on(("agent-kit", "config", "sandbox.loopback_modes"), code=2)
        self.assertEqual(h.launch("codex", "ID4", "p"), 2)
        self.assertEqual(len(self.launches(h)), 3)

    def _seed_gradle(self, h: HarnessApi) -> None:
        root = root_of(h)
        wrapper = os.path.join(root, "gradle", "wrapper")
        os.makedirs(wrapper, exist_ok=True)
        with open(os.path.join(wrapper, "gradle-wrapper.properties"), "w", encoding="utf-8") as handle:
            handle.write("distributionUrl=https\\://services.gradle.org/distributions/gradle-9.0-bin.zip\n")
        source = os.path.join(h.home, ".gradle", "wrapper", "dists", "gradle-9.0-bin", "hash")
        os.makedirs(source, exist_ok=True)
        with open(os.path.join(source, "dist.txt"), "w", encoding="utf-8") as handle:
            handle.write("cached distribution\n")
