"""Claude adapter: args, discovery, resume from run.json, jail, prompts, stream-json post-run and cache."""

import io
import json
import os
import unittest
from collections.abc import Callable
from typing import Protocol, cast

from agentkit.adapters.workers.claude import (
    CODER_PREAMBLE,
    REVIEW_ALLOWED,
    REVIEW_RULES,
    carried_text,
)
from agentkit.ports.worker import ProcessResult
from agentkit.tests.worker_fakes import ROOT, Harness

Hook = Callable[[list[str], dict[str, str]], ProcessResult | None]
Call = tuple[list[str], dict[str, str], bytes | None]


class RunnerApi(Protocol):
    calls: list[Call]
    execs: list[tuple[list[str], dict[str, str]]]

    def on(
        self, k: tuple[str, ...], code: int = 0, out: object = b"", err: object = b"", hook: Hook | None = None
    ) -> None: ...

    def called(self, k: tuple[str, ...]) -> list[Call]: ...


class LogsApi(Protocol):
    files: dict[str, bytes]
    fail: set[str]

    def text(self, name: str) -> str: ...

    def read(self, name: str, *, quiet: bool = False) -> bytes | None: ...

    def append(self, name: str, data: bytes) -> bool: ...

    def write(self, name: str, data: bytes) -> bool: ...


class ClockApi(Protocol):
    t: float

    def now(self) -> float: ...


class StoreApi(Protocol):
    records: dict[str, dict[str, object]]
    base: str

    def run_path(self, run_id: str) -> str: ...

    def load_run(self, run_id: str) -> object: ...


class HarnessApi(Protocol):
    tmp: str
    home: str
    runner: RunnerApi
    logs: LogsApi
    clock: ClockApi
    store: StoreApi
    env: dict[str, str]
    dirs: list[str]
    out: io.StringIO
    err: io.StringIO

    def cleanup(self) -> None: ...

    def launch(self, name: str, *args: str) -> int: ...


def make_claude(h: HarnessApi, name: str = "claude") -> str:
    path = os.path.join(h.tmp, name)
    with open(path, "w", encoding="utf-8") as handle:
        handle.write("#!/bin/sh\n")
    os.chmod(path, 0o755)
    return path


def result_line(text: str = "VERDICT: PASS", session: str = "abc-123", **extra: object) -> str:
    event: dict[str, object] = {
        "type": "result",
        "subtype": "success",
        "is_error": False,
        "result": text,
        "session_id": session,
        "num_turns": 2,
        "permission_denials": [{}],
        "usage": {
            "input_tokens": 10,
            "cache_creation_input_tokens": 5,
            "cache_read_input_tokens": 20,
            "output_tokens": 7,
            "output_tokens_details": {"thinking_tokens": 3},
        },
        "modelUsage": {"claude-haiku-5-5": {}},
    }
    event.update(extra)
    return json.dumps(event)


def init_line(session: str) -> str:
    return json.dumps({"type": "system", "subtype": "init", "session_id": session})


def review_rules(run_id: str) -> str:
    return REVIEW_RULES.format(id=run_id)


def read_text(path: str) -> str:
    with open(path, encoding="utf-8") as handle:
        return handle.read()


def load_json(path: str) -> dict[str, object]:
    return cast("dict[str, object]", json.loads(read_text(path)))


def coder_rules(run_id: str) -> str:
    from agentkit.adapters.workers import base

    footer = cast("Callable[[str], str]", base.__dict__["footer"])
    return CODER_PREAMBLE + "\n" + footer(run_id).lstrip("\n")


class Case(unittest.TestCase):
    def setUp(self) -> None:
        raw = Harness(env={"AGENT_KIT_JAIL": "off"})
        self.h = cast(HarnessApi, raw)
        self.addCleanup(self.h.cleanup)
        self.claude = make_claude(self.h)
        self.h.env["CLAUDE_BIN"] = self.claude
        self.h.runner.on(("agent-kit", "config", "agents.allowed"), out="claude\n")

    def run_writes(self, text: str, code: int = 0) -> None:
        def hook(argv: list[str], env: dict[str, str]) -> ProcessResult:
            self.h.logs.append(argv[1] + ".log", text.encode())
            return ProcessResult(code)

        self.h.runner.on(("agent-run",), hook=hook)

    def launches(self) -> list[list[str]]:
        return [call[0] for call in self.h.runner.called(("agent-run",)) if "--jail-probe" not in call[0]]

    def probes(self) -> list[list[str]]:
        return [call[0] for call in self.h.runner.called(("agent-run",)) if "--jail-probe" in call[0]]

    def writable_runs(self) -> str:
        runs = os.path.join(self.h.tmp, "runs")
        os.makedirs(runs, exist_ok=True)
        self.h.store.base = runs
        return runs


class ParseArgs(Case):
    def check(self, args: tuple[str, ...], code: int, err: str = "") -> None:
        self.assertEqual(self.h.launch("claude", *args), code, args)
        self.assertEqual(self.h.err.getvalue(), err, args)
        self.assertEqual(self.launches(), [])
        self.h.err.seek(0)
        self.h.err.truncate()

    def test_errors(self) -> None:
        self.check(("a/b", "p"), 2, "bad ID: a/b\n")
        self.check(("ID1", "--model"), 2, "missing value for --model\n")
        self.check(("ID1", "--role", "", "p"), 2, "missing value for --role\n")
        self.check(("ID1", "--zzz"), 2, "missing value for --zzz\n")
        self.check(("ID1", "--zzz", "p"), 2, "unknown flag --zzz\n")
        self.check(("ID1", "--role", "coder", "p"), 2, "invalid role: coder (review|coding)\n")
        self.check(("ID1", "--role", "qc", "p"), 2, "invalid role: qc (review|coding)\n")
        self.check(("ID1",), 2, "agent-claude: expected one prompt\n")
        self.check(("ID1", "p", "extra"), 2, "agent-claude: expected one prompt\n")
        self.check(("--help",), 2, "agent-claude: expected one prompt\n")

    def test_defaults_and_free_effort(self) -> None:
        self.run_writes(result_line())
        self.assertEqual(self.h.launch("claude", "ID1", "--effort", "medium", "p"), 0)
        argv = self.launches()[0]
        self.assertEqual(
            argv[1:16],
            [
                "ID1",
                "--role",
                "review",
                "--minutes",
                "20",
                "--model",
                "sonnet",
                "--sandbox",
                "read-only",
                "--launcher",
                "agent-claude",
                "--effort",
                "medium",
                "--",
                self.claude,
            ],
        )
        self.assertEqual(argv[argv.index("--effort") + 1], "medium")

    def test_role_gate_precedes_discovery_and_resume(self) -> None:
        self.h.env["CLAUDE_BIN"] = os.path.join(self.h.tmp, "missing")
        self.h.runner.on(("agent-kit", "config", "agents.allowed"), out="deepseek\n")
        self.assertEqual(self.h.launch("claude", "ID1", "--resume", "last", "p"), 3)
        self.assertEqual(self.h.err.getvalue(), "agent-claude: not in agents.allowed for /repo\n")
        self.assertEqual(self.h.runner.called(("perl",)), [])
        self.assertEqual(self.launches(), [])


class ClaudeArgv(Case):
    def test_review_argv_and_prompt(self) -> None:
        self.run_writes(result_line())
        self.assertEqual(
            self.h.launch("claude", "ID1", "--model", "opus", "--effort", "high", "--minutes", "3", "prompt"), 0
        )
        argv = self.launches()[0]
        self.assertEqual(
            argv,
            [
                "agent-run",
                "ID1",
                "--role",
                "review",
                "--minutes",
                "3",
                "--model",
                "opus",
                "--sandbox",
                "read-only",
                "--launcher",
                "agent-claude",
                "--effort",
                "high",
                "--",
                self.claude,
                "-p",
                "--model",
                "opus",
                "--output-format",
                "stream-json",
                "--verbose",
                "--tools",
                "Read,Grep,Glob,Bash",
                "--allowedTools",
                REVIEW_ALLOWED,
                "--permission-prompts",
                "none",
                "--strict-mcp-config",
                "--setting-sources",
                "",
                "--append-system-prompt",
                review_rules("ID1"),
                "--name",
                "agent-kit ID1",
                "--effort",
                "high",
                "prompt",
            ],
        )
        self.assertEqual(self.h.dirs, [ROOT])
        self.assertNotIn("--settings", argv)

    def test_coding_argv_and_claude_sandbox_settings(self) -> None:
        self.run_writes(result_line())
        self.assertEqual(
            self.h.launch("claude", "ID1", "--role", "coding", "--model", "opus", "--minutes", "5", "p"), 0
        )
        argv = self.launches()[0]
        runs_real = os.path.realpath(os.path.join(self.h.home, ".agent-runs"))
        self.assertEqual(
            argv[:14],
            [
                "agent-run",
                "ID1",
                "--role",
                "coding",
                "--minutes",
                "5",
                "--model",
                "opus",
                "--sandbox",
                "workspace-write",
                "--launcher",
                "agent-claude",
                "--",
                self.claude,
            ],
        )
        self.assertNotIn("--jail", argv)
        self.assertEqual(argv[argv.index("--tools") + 1], "Read,Edit,Write,Grep,Glob,Bash")
        self.assertEqual(argv[argv.index("--allowedTools") + 1], "Read,Grep,Glob,Bash,Edit(//repo/**),Write(//repo/**)")
        self.assertEqual(argv[argv.index("--permission-mode") + 1], "acceptEdits")
        self.assertEqual(argv[argv.index("--setting-sources") + 1], "")
        settings = json.loads(argv[argv.index("--settings") + 1])
        self.assertEqual(
            settings["sandbox"],
            {
                "enabled": True,
                "autoAllowBashIfSandboxed": True,
                "allowUnsandboxedCommands": False,
                "failIfUnavailable": True,
                "filesystem": {"allowWrite": [ROOT, runs_real]},
            },
        )
        self.assertEqual(argv[argv.index("--append-system-prompt") + 1], coder_rules("ID1"))
        self.assertEqual(self.h.runner.called(("agent-run",))[0][1]["AGENT_RUNS_DIR"], runs_real)
        self.assertEqual(self.h.dirs, [ROOT])

    def test_symlinked_root_and_runs_realpath_grants(self) -> None:
        repo = os.path.join(self.h.tmp, "actual-repo")
        os.makedirs(repo)
        link = os.path.join(self.h.tmp, "link-repo")
        os.symlink(repo, link)
        runs = os.path.join(self.h.tmp, "actual-runs")
        os.makedirs(runs)
        runs_link = os.path.join(self.h.tmp, "link-runs")
        os.symlink(runs, runs_link)
        self.h.runner.on(("agent-kit", "root"), out=link + "\n")
        self.h.env["AGENT_RUNS_DIR"] = runs_link
        self.run_writes(result_line())
        self.assertEqual(self.h.launch("claude", "ID1", "--role", "coding", "p"), 0)
        argv = self.launches()[0]
        root = os.path.realpath(repo)
        self.assertEqual(
            argv[argv.index("--allowedTools") + 1],
            f"Read,Grep,Glob,Bash,Edit(//{root.lstrip('/')}/**),Write(//{root.lstrip('/')}/**)",
        )
        settings = json.loads(argv[argv.index("--settings") + 1])
        self.assertEqual(settings["sandbox"]["filesystem"]["allowWrite"], [root, os.path.realpath(runs)])
        self.assertEqual(self.h.runner.called(("agent-run",))[0][1]["AGENT_RUNS_DIR"], os.path.realpath(runs))

    def test_unsafe_root_is_refused_for_coding(self) -> None:
        for root in ("/repo,comma", "/repo space"):
            self.h.runner.on(("agent-kit", "root"), out=root + "\n")
            self.assertEqual(self.h.launch("claude", "ID1", "--role", "coding", "p"), 2, root)
            self.assertEqual(self.h.err.getvalue(), "agent-claude: repository path cannot contain a comma or space\n")
            self.assertEqual(self.launches(), [])
            self.h.err.seek(0)
            self.h.err.truncate()


class Discovery(Case):
    def test_missing_binary_exits_127(self) -> None:
        self.h.env["CLAUDE_BIN"] = os.path.join(self.h.tmp, "missing")
        self.h.env["PATH"] = "/nonexistent"
        self.assertEqual(self.h.launch("claude", "ID1", "p"), 127)
        self.assertEqual(self.h.err.getvalue(), "agent-claude: claude binary not found\n")
        self.assertEqual(self.launches(), [])

    def test_falls_back_to_path_and_runs_version_probe(self) -> None:
        bin_dir = os.path.join(self.h.tmp, "bin")
        os.makedirs(bin_dir)
        fallback = make_claude(self.h, "bin/claude")
        self.h.env.pop("CLAUDE_BIN")
        self.h.env["PATH"] = bin_dir
        seen: list[list[str]] = []

        def probe_hook(argv: list[str], env: dict[str, str]) -> ProcessResult:
            seen.append(argv)
            return ProcessResult(0)

        self.h.runner.on(("perl",), hook=probe_hook)
        self.run_writes(result_line())
        self.assertEqual(self.h.launch("claude", "ID1", "p"), 0)
        self.assertEqual(seen[0][4:], [fallback, "--version"])
        self.assertEqual(self.launches()[0][self.launches()[0].index("--") + 1], fallback)

    def test_failed_probe_falls_through(self) -> None:
        bin_dir = os.path.join(self.h.tmp, "bin")
        os.makedirs(bin_dir)
        path_claude = make_claude(self.h, "bin/claude")
        self.h.env.pop("CLAUDE_BIN")
        self.h.env["PATH"] = bin_dir

        def probe_hook(argv: list[str], env: dict[str, str]) -> ProcessResult:
            return ProcessResult(1 if argv[4] == path_claude else 0)

        self.h.runner.on(("perl",), hook=probe_hook)
        local = os.path.join(self.h.home, ".claude", "local")
        os.makedirs(local)
        local_claude = make_claude(self.h, os.path.relpath(os.path.join(local, "claude"), self.h.tmp))
        self.run_writes(result_line())
        self.assertEqual(self.h.launch("claude", "ID1", "p"), 0)
        self.assertEqual(self.launches()[0][self.launches()[0].index("--") + 1], local_claude)


class Resume(Case):
    def test_last_uses_run_json_session_and_carries_fields(self) -> None:
        self.h.store.records["ID1"] = {
            "cwd": ROOT,
            "session_id": "from-record",
            "model": "m1",
            "effort": "high",
            "capMinutes": 7,
            "role": "coding",
        }
        self.run_writes(result_line())
        self.assertEqual(self.h.launch("claude", "ID1", "--resume", "last", "p"), 0)
        argv = self.launches()[0]
        self.assertEqual(
            argv[1:17],
            [
                "ID1",
                "--append",
                "--role",
                "coding",
                "--minutes",
                "7",
                "--model",
                "m1",
                "--sandbox",
                "workspace-write",
                "--launcher",
                "agent-claude",
                "--effort",
                "high",
                "--",
                self.claude,
            ],
        )
        self.assertEqual(argv[argv.index("--resume") + 1], "from-record")
        self.assertEqual(argv[argv.index("--append-system-prompt") + 1], coder_rules("ID1"))

    def test_last_without_session_exits_2_before_discovery(self) -> None:
        self.h.env["CLAUDE_BIN"] = os.path.join(self.h.tmp, "missing")
        self.assertEqual(self.h.launch("claude", "ID1", "--resume", "last", "p"), 2)
        self.assertEqual(self.h.err.getvalue(), "agent-claude: no session recorded for ID1\n")
        self.assertEqual(self.h.runner.called(("perl",)), [])
        self.assertEqual(self.launches(), [])

    def test_explicit_flags_win_and_other_repo_is_ignored_silently(self) -> None:
        self.h.store.records["ID1"] = {
            "cwd": "/elsewhere",
            "session_id": "s",
            "model": "m1",
            "effort": "high",
            "capMinutes": 7,
            "role": "coding",
        }
        self.run_writes(result_line())
        self.assertEqual(
            self.h.launch(
                "claude",
                "ID1",
                "--resume",
                "s9",
                "--model",
                "m2",
                "--effort",
                "low",
                "--minutes",
                "3",
                "--role",
                "review",
                "p",
            ),
            0,
        )
        argv = self.launches()[0]
        self.assertEqual(argv[argv.index("--model") + 1], "m2")
        self.assertEqual(argv[argv.index("--minutes") + 1], "3")
        self.assertEqual(argv[argv.index("--role") + 1], "review")
        self.assertEqual(argv[argv.index("--effort") + 1], "low")
        self.assertEqual(argv[argv.index("--resume") + 1], "s9")
        self.assertNotIn("--settings", argv)
        self.assertEqual(self.h.err.getvalue(), "permission denials: 1\n")

    def test_other_repo_does_not_carry_last_session(self) -> None:
        self.h.store.records["ID1"] = {"cwd": "/elsewhere", "session_id": "s", "model": "m1"}
        self.assertEqual(self.h.launch("claude", "ID1", "--resume", "last", "p"), 2)
        self.assertEqual(self.h.err.getvalue(), "agent-claude: no session recorded for ID1\n")

    def test_legacy_record_without_role_defaults_to_review(self) -> None:
        self.h.store.records["ID1"] = {"cwd": ROOT, "session_id": "s"}
        self.run_writes(result_line())
        self.assertEqual(self.h.launch("claude", "ID1", "--resume", "last", "p"), 0)
        argv = self.launches()[0]
        self.assertEqual(argv[argv.index("--role") + 1], "review")
        self.assertEqual(argv[argv.index("--sandbox") + 1], "read-only")
        self.assertEqual(argv[argv.index("--tools") + 1], "Read,Grep,Glob,Bash")

    def test_carried_value_types(self) -> None:
        self.assertEqual(carried_text({"k": "x"}, "k"), "x")
        self.assertEqual(carried_text({"k": "x\ny"}, "k"), "")
        self.assertEqual(carried_text({"k": 5}, "k"), "5")
        self.assertEqual(carried_text({"k": True}, "k"), "")
        self.assertEqual(carried_text({}, "k"), "")
        self.h.store.records["ID1"] = {
            "cwd": ROOT,
            "session_id": "s",
            "model": "bad\nmodel",
            "effort": 5,
            "capMinutes": "07",
            "role": "boss",
        }
        self.run_writes(result_line())
        self.assertEqual(self.h.launch("claude", "ID1", "--resume", "last", "p"), 0)
        argv = self.launches()[0]
        self.assertEqual(argv[argv.index("--model") + 1], "sonnet")
        self.assertEqual(argv[argv.index("--minutes") + 1], "20")
        self.assertEqual(argv[argv.index("--role") + 1], "review")
        self.assertEqual(argv[argv.index("--effort") + 1], "5")

    def test_post_run_updates_run_json_usage_and_session(self) -> None:
        runs = self.writable_runs()
        path = os.path.join(runs, "ID1.run.json")
        with open(path, "w", encoding="utf-8") as handle:
            json.dump({"id": "ID1", "cwd": ROOT}, handle)
        self.run_writes(result_line("VERDICT: PASS"))
        self.assertEqual(self.h.launch("claude", "ID1", "prompt"), 0)
        record = load_json(path)
        self.assertEqual(record["id"], "ID1")
        self.assertEqual(record["session_id"], "abc-123")
        usage = cast("dict[str, object]", record["usage"])
        self.assertEqual(usage["prompt"], 35)
        self.assertEqual(usage["cached"], 20)
        self.assertEqual(usage["model"], "claude-haiku-5-5")
        self.assertEqual(usage["provider"], "anthropic")


class Jail(Case):
    def test_jail_available_requires_jail_and_cleans_temp_file(self) -> None:
        self.h.env["AGENT_KIT_JAIL"] = "auto"
        runs = os.path.realpath(os.path.join(self.h.home, ".agent-runs"))
        jail_dir = os.path.join(runs, "tmp", "jail-ID1")
        os.makedirs(jail_dir, exist_ok=True)
        jail_file = os.path.join(jail_dir, "claude.json")
        with open(jail_file, "w", encoding="utf-8") as handle:
            handle.write("{}")

        def hook(argv: list[str], env: dict[str, str]) -> ProcessResult:
            if "--jail-probe" in argv:
                return ProcessResult(0)
            return ProcessResult(75)

        self.h.runner.on(("agent-run",), hook=hook)
        self.assertEqual(self.h.launch("claude", "ID1", "--role", "coding", "p"), 75)
        self.assertEqual(len(self.probes()), 1)
        self.assertEqual(self.h.dirs, [ROOT])
        calls = self.h.runner.called(("agent-run",))
        launch_call = [call for call in calls if "--jail-probe" not in call[0]][0]
        argv = launch_call[0]
        self.assertEqual(argv[argv.index("--sandbox") + 1], "danger-full-access")
        self.assertIn("--jail", argv)
        self.assertNotIn("--settings", argv)
        self.assertEqual(launch_call[1]["AGENT_KIT_JAIL"], "require")
        self.assertEqual(self.h.env["AGENT_KIT_JAIL"], "auto")
        self.assertFalse(os.path.exists(jail_file))

    def test_probe_failure_falls_back_with_warning(self) -> None:
        self.h.env["AGENT_KIT_JAIL"] = "auto"

        def hook(argv: list[str], env: dict[str, str]) -> ProcessResult:
            if "--jail-probe" in argv:
                return ProcessResult(1, b"first reason\nsecond reason\n")
            return ProcessResult(75)

        self.h.runner.on(("agent-run",), hook=hook)
        self.assertEqual(self.h.launch("claude", "ID1", "--role", "coding", "p"), 75)
        self.assertEqual(
            self.h.err.getvalue(),
            "agent-claude: jail unavailable (first reason second reason); using the Claude sandbox\n",
        )
        argv = self.launches()[0]
        self.assertEqual(argv[argv.index("--sandbox") + 1], "workspace-write")
        self.assertNotIn("--jail", argv)
        self.assertIn("--settings", argv)

    def test_probe_error_code_2_aborts(self) -> None:
        self.h.env["AGENT_KIT_JAIL"] = "auto"

        def hook(argv: list[str], env: dict[str, str]) -> ProcessResult:
            if "--jail-probe" in argv:
                return ProcessResult(2, b"bad jail config\n")
            return ProcessResult(0)

        self.h.runner.on(("agent-run",), hook=hook)
        self.assertEqual(self.h.launch("claude", "ID1", "--role", "coding", "p"), 2)
        self.assertEqual(self.h.err.getvalue(), "agent-claude: bad jail config\n")
        self.assertEqual(self.launches(), [])
