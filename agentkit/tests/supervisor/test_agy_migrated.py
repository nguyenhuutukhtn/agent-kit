"""Unit flows moved out of test/run.sh for the agy launcher (parser, questions, auto-resume, gates)."""

from __future__ import annotations

import json
import os
import unittest
from pathlib import Path
from typing import Protocol, cast

from agentkit.adapters.workers import agy_prompt, agy_state
from agentkit.ports.worker import ProcessResult
from agentkit.tests.test_worker_agy import CONV, DENIED, RESULT, Case, result_with_usage, write_record
from agentkit.tests.test_worker_claude import HarnessApi, RunnerApi
from agentkit.tests.worker_fakes import ROOT

REPO = Path(__file__).resolve().parents[3]
FIXTURE = REPO / "test" / "fixtures" / "agy-ask-noanswer.jsonl"
ASK_QUESTION = "Should verify commands be prefixed with cd wt/web-app@task-OTP-0/web-app && or run directly?"


def _error_event(command: str) -> str:
    return json.dumps(
        {
            "event": "step_update",
            "step_update": {
                "state": "ERROR",
                "step_type": "tool",
                "tool_name": "run_command",
                "tool_info": {
                    "error": {
                        "message": (
                            f'permission check failed for unsandboxed "{command}": '
                            f"user denied permission to run command:\n{command}"
                        )
                    }
                },
            },
        }
    )


def _result_event(actions: list[dict[str, object]], conversation: bool = True) -> str:
    result: dict[str, object] = {"status": "SUCCESS", "response": "", "denied_actions": actions}
    if conversation:
        result["conversation_id"] = CONV
    return json.dumps({"event": "result", "result": result})


class ParseFlows(unittest.TestCase):
    """Parser outcomes for denial redaction, question text and no-result streams."""

    def parse(self, raw: str, *, question: str = "", redact_dir: str | None = None, run_id: str = "OTP-0-fix3"):
        """Parse one log stream with the real or a missing redactor."""
        return agy_state.parse_log(
            agy_state.ParseInput(
                raw.encode("utf-8"),
                "m",
                run_id,
                redact_dir if redact_dir is not None else str(REPO / "lib"),
                question,
                [0, 0, 0, 0, 0],
            )
        )

    def fixture_lines(self) -> list[str]:
        """Lines of the shared agy ask/read_file fixture."""
        return FIXTURE.read_text(encoding="utf-8").splitlines()

    def test_redacts_secret_denied_summary_and_missing_redactor(self) -> None:
        """Denied summaries redact secrets with the redactor and fail closed when it is missing."""
        secret = (
            "curl -s -X POST https://uat.example/login -H 'Authorization: Bearer tok-SEKRET-1' "
            '-d \'{"email":"a@b.c" "password":"PW-SEKRET-2"}\''
        )
        raw = (
            "\n".join([_error_event(secret), "jetski: no output produced", _result_event([{"action": "command"}])])
            + "\n"
        )
        parsed = self.parse(raw)
        self.assertIsNotNone(parsed.blocked)
        assert parsed.blocked is not None
        self.assertTrue(parsed.blocked.startswith("blocked: curl"))
        self.assertNotIn("SEKRET", parsed.out)
        missing = self.parse(raw, redact_dir="/nonexistent")
        self.assertEqual(missing.blocked, "blocked: denied command (redaction unavailable)")

        no_redactor = self.parse("\n".join(self.fixture_lines()[2:]) + "\n", redact_dir="/nonexistent")
        self.assertEqual(no_redactor.blocked, "blocked: denied read_file")
        self.assertIn("blocked: denied read_file\n", no_redactor.out)

    def test_unknown_and_non_command_denials(self) -> None:
        """Unknown command denials name the command; non-command denials ignore an earlier command."""
        unknown = (
            "\n".join(
                [
                    json.dumps(
                        {
                            "event": "step_update",
                            "step_update": {
                                "state": "ERROR",
                                "step_type": "tool",
                                "tool_name": "run_command",
                                "tool_info": {
                                    "error": {"message": "denied permission to run command:\nfind README.md"}
                                },
                            },
                        }
                    ),
                    _result_event([{"action": "command"}]),
                ]
            )
            + "\n"
        )
        self.assertEqual(self.parse(unknown).blocked, "blocked: find README.md")
        other = (
            "\n".join(
                [
                    json.dumps(
                        {
                            "event": "step_update",
                            "step_update": {
                                "step_index": 1,
                                "state": "DONE",
                                "step_type": "tool",
                                "tool_name": "run_command",
                                "tool_info": {"parameters": {"CommandLine": "stale command"}},
                            },
                        }
                    ),
                    json.dumps(
                        {
                            "event": "step_update",
                            "step_update": {
                                "step_index": 2,
                                "state": "ACTIVE",
                                "step_type": "tool",
                                "tool_name": "other_tool",
                            },
                        }
                    ),
                    "jetski: no output produced",
                    _result_event([{"action": "other"}]),
                ]
            )
            + "\n"
        )
        self.assertEqual(self.parse(other).blocked, "blocked: denied other")

    def test_done_state_denial_names_command(self) -> None:
        """A done-state run_command denial is reported with its command line."""
        raw = (
            "\n".join(
                [
                    json.dumps(
                        {
                            "event": "step_update",
                            "step_update": {
                                "step_index": 89,
                                "state": "ACTIVE",
                                "step_type": "tool",
                                "tool_name": "run_command",
                                "tool_info": {"parameters": {"CommandLine": "bash -n bin/agent-agy"}},
                            },
                        }
                    ),
                    json.dumps(
                        {
                            "event": "step_update",
                            "step_update": {
                                "step_index": 89,
                                "state": "DONE",
                                "step_type": "tool",
                                "tool_name": "run_command",
                                "tool_info": {"parameters": {"CommandLine": "bash -n bin/agent-agy"}},
                            },
                        }
                    ),
                    "jetski: no output produced",
                    _result_event([{"action": "command"}]),
                ]
            )
            + "\n"
        )
        self.assertEqual(self.parse(raw).blocked, "blocked: bash -n bin/agent-agy")

    def test_read_file_denial_names_path(self) -> None:
        """A read_file denial from the fixture reports the denied path."""
        parsed = self.parse("\n".join(self.fixture_lines()[2:]) + "\n")
        self.assertEqual(parsed.blocked, "blocked: denied read_file: ~/.config/mise/config.toml")

    def test_question_lifecycle_parses(self) -> None:
        """Unanswered questions are parsed for the run id, ask-command denials keep both, other ids ignore asks."""
        lines = self.fixture_lines()
        unanswered = self.parse("\n".join(lines) + "\n")
        self.assertEqual(unanswered.asked, f"asked, no answer: {ASK_QUESTION}")
        self.assertIn(f"asked, no answer: {ASK_QUESTION}", unanswered.out)

        askcmd = (
            "\n".join(
                lines[:2]
                + [
                    _error_event("sed -n 1p README.md"),
                    "jetski: no output produced",
                    _result_event([{"action": "command"}]),
                ]
            )
            + "\n"
        )
        parsed = self.parse(askcmd)
        self.assertEqual(parsed.blocked, f"blocked: sed -n 1p README.md (asked, no answer: {ASK_QUESTION})")

        empty_step = "\n".join(lines[5:7] + [lines[7]]) + "\n"
        self.assertEqual(self.parse(empty_step).blocked, "blocked: denied read_file: ~/.config/mise/config.toml")

        other_id = self.parse("\n".join(lines) + "\n", run_id="OTHER-ID")
        self.assertIsNone(other_id.asked)
        self.assertEqual(other_id.blocked, "blocked: denied read_file: ~/.config/mise/config.toml")

        answered_lines = [line.replace("NO ANSWER within 15 minutes", "ANSWER: yes, prefix with cd") for line in lines]
        answered = self.parse("\n".join(answered_lines) + "\n")
        self.assertIsNone(answered.asked)
        self.assertEqual(answered.blocked, "blocked: denied read_file: ~/.config/mise/config.toml")

    def test_no_result_event_output(self) -> None:
        """A stream without a result event reports the no-result line and no found result."""
        parsed = self.parse("")
        self.assertFalse(parsed.found_result)
        self.assertEqual(parsed.out, "agy: no result event\n")
        self.assertEqual(agy_prompt.result_notice("ID1", 1, None), ("worker exit 1", "ID1 exit 1", "warn"))


class _SpawnRunner(RunnerApi, Protocol):
    spawned: list[list[str]]


class Flows(Case):
    """Agy launcher flows: brief rules, resume notes, questions, auto-resume, gates and config."""

    def new_harness(self) -> HarnessApi:
        """Create a fresh fake-port harness for an agy scenario."""
        Case.setUp(self)
        return self.h

    def test_brief_rule_present_only_with_brief(self) -> None:
        """A task brief adds agent-brief verify to allow rules and prompt; missing brief does not."""
        briefs = os.path.join(self.h.tmp, "briefs")
        os.makedirs(briefs)
        with open(os.path.join(briefs, "T9.md"), "w", encoding="utf-8") as handle:
            handle.write("# T9\n")
        self.h.runner.on(("agent-kit", "config", "pm.briefs_dir"), out=briefs + "\n")
        self.run_log(RESULT + "\n")
        self.assertEqual(self.h.launch("agy", "T9", "--auto-resume", "0", "prompt"), 0)
        argv = self.launches()[0]
        settings = json.loads(argv[argv.index("--settings") + 1])
        self.assertIn("command(agent-brief verify T9)", settings["permissions"]["allow"])
        prompt = argv[argv.index("-p") + 1]
        self.assertIn(
            "Run Verify only with `agent-brief verify T9` (all) or `agent-brief verify T9 <n>` (one command)",
            prompt,
        )
        self.reset_io()
        with open(os.path.join(briefs, "T9.md"), "w", encoding="utf-8"):
            pass
        os.unlink(os.path.join(briefs, "T9.md"))
        self.assertEqual(self.h.launch("agy", "AGY-NOBRIEF", "--auto-resume", "0", "prompt"), 0)
        argv = self.launches()[-1]
        settings = json.loads(argv[argv.index("--settings") + 1])
        self.assertFalse(any("agent-brief verify" in rule for rule in settings["permissions"]["allow"]))
        self.assertNotIn("agent-brief verify", argv[argv.index("-p") + 1])

    def test_resume_reports_previous_verdict_and_clean_ignores_it(self) -> None:
        """Resume reports a previous denied or unanswered status; a clean previous run ignores it."""
        self.h.store.records["ID1"] = {"cwd": ROOT, "status": "blocked: done"}
        self.h.logs.files["ID1.log"] = (RESULT + "\n").encode()
        self.run_log(RESULT + "\n")
        self.assertEqual(self.h.launch("agy", "ID1", "--resume", "last", "p"), 0)
        self.assertIn("agent-agy: previous run denied: done", self.h.err.getvalue())
        self.reset_io()
        self.h.store.records["ID1"] = {"cwd": ROOT, "status": "asked, no answer: q?"}
        self.h.logs.files["ID1.log"] = (RESULT + "\n").encode()
        self.assertEqual(self.h.launch("agy", "ID1", "--resume", "last", "p"), 0)
        self.assertIn("agent-agy: previous run asked, no answer: q?", self.h.err.getvalue())
        self.reset_io()
        self.h.store.records["ID1"] = {"cwd": ROOT, "status": "exit 0"}
        self.h.logs.files["ID1.log"] = (RESULT + "\n").encode()
        self.assertEqual(self.h.launch("agy", "ID1", "--resume", "last", "p"), 0)
        self.assertNotIn("previous run", self.h.err.getvalue())
        self.assertNotIn("blocked:", self.h.logs.text("ID1.out"))

    def test_question_file_controls_run_and_resume(self) -> None:
        """A fresh question makes the run asked 5 and resume removes the ask file."""

        def safefile(argv: list[str], _env: dict[str, str]) -> ProcessResult:
            if "mtime" in argv:
                return ProcessResult(0, str(1000 * 1_000_000_000).encode() + b"\n")
            if "remove" in argv:
                self.h.logs.files.pop("ID1.ask", None)
            return ProcessResult(0)

        self.h.runner.on(("safefile.py", "--root"), hook=safefile)
        self.h.logs.files["ID1.ask"] = b"q?"
        self.run_log(RESULT + "\n")
        self.assertEqual(self.h.launch("agy", "ID1", "--auto-resume", "0", "p"), 5)
        self.assertIn("asked, no answer: q?", self.h.logs.text("ID1.out"))
        self.assertIn("ID1.ask", self.h.logs.files)
        self.assertEqual(self.h.launch("agy", "ID1", "--resume", "last", "a"), 0)
        self.assertNotIn("ID1.ask", self.h.logs.files)

    def test_stale_and_symlink_questions_are_ignored(self) -> None:
        """An old ask or a refused ask path does not make the run asked."""
        self.h.logs.files["ID1.ask"] = b"old question"
        self.h.runner.on(("safefile.py", "--root"), out="1\n")
        self.run_log(RESULT + "\n")
        self.assertEqual(self.h.launch("agy", "ID1", "--auto-resume", "0", "p"), 0)
        self.assertNotIn("asked, no answer", self.h.logs.text("ID1.out"))
        self.assertEqual(self.h.logs.files["ID1.ask"], b"old question")
        self.h.logs.files["ID2.ask"] = b"linked"
        self.h.runner.on(("safefile.py", "--root"), code=3)
        self.assertEqual(self.h.launch("agy", "ID2", "--auto-resume", "0", "p"), 0)
        self.assertNotIn("asked, no answer", self.h.logs.text("ID2.out"))

    def test_no_result_event_exits_one_and_notes_pm(self) -> None:
        """A run with no result event exits 1, writes the no-result output and records worker exit 1."""
        no_result = json.dumps(
            {"event": "step_update", "step_update": {"conversation_id": "x", "step_index": 1, "state": "ACTIVE"}}
        )
        self.run_log(no_result + "\n")
        self.assertEqual(self.h.launch("agy", "ID1", "--auto-resume", "0", "p"), 1)
        self.assertEqual(self.h.logs.text("ID1.out"), "agy: no result event\n")
        self.assertIn("worker exit 1", self.h.logs.text("ID1.pm"))

    def _auto_hook(self, outcomes: list[tuple[str, int]]) -> dict[str, int]:
        """Agent-run hook that writes the next log text and returns its exit code."""
        state = {"n": 0}

        def hook(argv: list[str], env: dict[str, str]) -> ProcessResult:
            run_id = argv[1]
            write_record(self.h, run_id)
            index = state["n"]
            text, code = outcomes[min(index, len(outcomes) - 1)]
            self.h.logs.write(run_id + ".log", (f"--- agent-run resume {index} ---\n" + text).encode())
            state["n"] += 1
            return ProcessResult(code)

        self.h.runner.on(("agent-run",), hook=hook)
        return state

    def test_auto_resume_caps_off_and_no_conversation(self) -> None:
        """Auto-resume stops at its cap, is off at zero, and needs a conversation id."""
        self._auto_hook([(DENIED, 0), (DENIED.replace("rm x", "cmd two"), 0), (DENIED.replace("rm x", "cmd three"), 0)])
        self.assertEqual(self.h.launch("agy", "ID1", "p"), 5)
        self.assertEqual(len(self.launches()), 3)
        pm = self.h.logs.text("ID1.pm")
        self.assertEqual(pm.count(" (auto-resume 1/2)"), 1)
        self.assertEqual(pm.count(" (auto-resume 2/2)"), 1)
        self.assertIn("worker blocked: cmd three", pm)

        self.h = self.new_harness()
        self._auto_hook([(DENIED, 0)])
        self.assertEqual(self.h.launch("agy", "ID2", "--auto-resume", "0", "p"), 5)
        self.assertEqual(len(self.launches()), 1)

        no_cid = (
            "\n".join(
                [
                    _error_event("rm x"),
                    "jetski: no output produced",
                    _result_event([{"action": "command"}], conversation=False),
                ]
            )
            + "\n"
        )
        self.h = self.new_harness()
        self._auto_hook([(no_cid, 0)])
        self.assertEqual(self.h.launch("agy", "ID3", "p"), 5)
        self.assertEqual(len(self.launches()), 1)

    def test_auto_resume_prompt_timeout_and_refused_resume(self) -> None:
        """Auto-resume carries the remaining print timeout and a refused resume keeps the blocked verdict."""
        self._auto_hook([(DENIED, 0), (result_with_usage(), 0)])
        self.assertEqual(self.h.launch("agy", "ID1", "--minutes", "20", "p"), 0)
        second = self.launches()[1]
        timeout_index = second.index("--print-timeout")
        self.assertIn(second[timeout_index + 1], {"19m", "20m"})

        self.h = self.new_harness()
        h = self.h
        notifier = os.path.join(h.tmp, "bin", "agent-notify")
        os.makedirs(os.path.dirname(notifier), exist_ok=True)
        with open(notifier, "w", encoding="utf-8"):
            pass
        os.chmod(notifier, 0o755)
        self._auto_hook([(DENIED, 0), (DENIED, 75)])
        self.assertEqual(self.h.launch("agy", "ID2", "p"), 5)
        self.assertIn("worker blocked: rm x", self.h.logs.text("ID2.pm"))
        self.assertEqual(len(cast(_SpawnRunner, self.h.runner).spawned), 1)

    def test_config_allow_rules_and_unsafe_rejected(self) -> None:
        """agy.allow rules reach settings; an unsafe configured rule rejects the run before launch."""
        self.h.runner.on(("agent-kit", "config", "agy.allow"), out="npm test\nmake check\n")
        self.run_log(RESULT + "\n")
        self.assertEqual(self.h.launch("agy", "ID1", "--auto-resume", "0", "p"), 0)
        argv = self.launches()[0]
        allow = json.loads(argv[argv.index("--settings") + 1])["permissions"]["allow"]
        self.assertIn("command(npm test)", allow)
        self.assertIn("command(make check)", allow)
        self.reset_io()
        self.h = self.new_harness()
        h = self.h
        h.runner.on(("agent-kit", "config", "agy.allow"), out="a; b\n")
        self.run_log(RESULT + "\n")
        self.assertEqual(self.h.launch("agy", "ID2", "--auto-resume", "0", "p"), 2)
        self.assertIn("unsafe --allow value", self.h.err.getvalue())
        self.assertEqual(self.launches(), [])

    def test_headless_flags_prompt_argument_and_ssh_unset(self) -> None:
        """Headless flags, one-argument prompt, and SSH environment unsets reach the launched worker."""
        self.h.env.update(
            SSH_CONNECTION="1.2.3.4 1234 5.6.7.8 22",
            SSH_CLIENT="1.2.3.4 1234 22",
            SSH_TTY="/dev/pts/9",
            SSH_AUTH_SOCK="/tmp/ssh-agent.sock",
        )
        tricky = "$(touch /tmp/nope) \"double\" 'single'"
        self.run_log(RESULT + "\n")
        self.assertEqual(
            self.h.launch(
                "agy",
                "ID1",
                "--model",
                "gemini-4-hydrogen-high",
                "--effort",
                "high",
                "--minutes",
                "15",
                "--role",
                "review",
                "--allow",
                "npm test",
                tricky,
            ),
            0,
        )
        argv = self.launches()[0]
        sep = argv.index("--")
        worker = argv[sep + 1 :]
        for name in ("SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY", "SSH_AUTH_SOCK"):
            index = worker.index(name)
            self.assertEqual(worker[index - 1], "-u")
        expected_prompt = agy_prompt.PREAMBLE_NORMAL + "\n\n" + tricky + agy_prompt.footer("ID1", False)
        self.assertEqual(worker[worker.index("-p") + 1], expected_prompt)
        self.assertEqual(worker[worker.index("--model") + 1], "gemini-4-hydrogen-high")
        self.assertEqual(worker[worker.index("--effort") + 1], "high")
        self.assertEqual(worker[worker.index("--mode") + 1], "accept-edits")
        self.assertEqual(worker[worker.index("--output-format") + 1], "stream-json")
        self.assertEqual(worker[worker.index("--print-timeout") + 1], "15m")
        expected_allow = [f"command({item})" for item in agy_prompt.BASE_ALLOW] + ["command(npm test)"]
        self.assertEqual(json.loads(worker[worker.index("--settings") + 1])["permissions"]["allow"], expected_allow)
        self.assertEqual(argv[argv.index("--role") + 1], "review")
        self.assertEqual(argv[argv.index("--minutes") + 1], "15")

    def test_gate_and_quota_extra_args(self) -> None:
        """The agy gate refuses disallowed runs and quota commands reject extra arguments."""
        self.h.runner.on(("agent-kit", "config", "agents.allowed"), out="codex\n")
        self.assertEqual(self.h.launch("agy", "AGY-NOALLOW", "prompt"), 3)
        self.assertIn("agent-agy: not in agents.allowed", self.h.err.getvalue())
        self.assertEqual(self.launches(), [])
        self.h = self.new_harness()
        self.assertEqual(self.h.launch("agy", "--quota", "extra"), 2)
        self.assertEqual(self.h.launch("agy", "--quota", "--allow-claude"), 2)
        self.assertEqual(self.h.runner.called(("agy",)), [])

    def test_blocked_pm_line_notification_denied_exit_and_preset_rules(self) -> None:
        """A blocked run exits 5, writes one warn PM note/notification, and preset settings stay safe."""
        notifier = os.path.join(self.h.tmp, "bin", "agent-notify")
        os.makedirs(os.path.dirname(notifier), exist_ok=True)
        with open(notifier, "w", encoding="utf-8"):
            pass
        os.chmod(notifier, 0o755)
        self.run_log(DENIED.replace("rm x", "sed -n 1p README.md"))
        self.assertEqual(
            self.h.launch("agy", "ID1", "--auto-resume", "0", "--preset", "worktree", "--pnpm", "prompt"), 5
        )
        self.assertIn("blocked: sed -n 1p README.md", self.h.logs.text("ID1.out"))
        with open(self.h.store.run_path("ID1"), encoding="utf-8") as handle:
            self.assertEqual(json.load(handle)["status"], "blocked: sed -n 1p README.md")
        pm = self.h.logs.text("ID1.pm")
        self.assertIn("worker blocked: sed -n 1p README.md", pm)
        self.assertNotIn("worker exit", pm)
        spawned = cast(_SpawnRunner, self.h.runner).spawned
        self.assertEqual(len(spawned), 1)
        self.assertEqual(
            spawned[0][1:],
            ["ID1 worker blocked: sed -n 1p README.md", "agent-agy/gemini-4-hydrogen-high", "--level", "warn"],
        )
        argv = self.launches()[0]
        settings = json.loads(argv[argv.index("--settings") + 1])
        allow = settings["permissions"]["allow"]
        required = agy_prompt.PRESET_ALLOW + agy_prompt.PNPM_ALLOW
        self.assertTrue(all(f"command({item})" in allow for item in required))
        self.assertNotIn("command(sed -n)", allow)
        self.assertNotIn("command(rg)", allow)
        self.assertTrue(agy_prompt.PREAMBLE_BASE in argv[argv.index("-p") + 1])

    def test_claude_pool_five_hour_missing_and_failure(self) -> None:
        """Claude pool gates: low five-hour and missing/failed usage block, exactly 20% passes."""
        rows = {
            "low": "Claude and GPT models\tWeekly Limit Remaining\t100%\tz\n"
            "Claude and GPT models\tFive Hour Limit Remaining\t19%\tz\n",
            "exact": "Claude and GPT models\tWeekly Limit Remaining\t100%\tz\n"
            "Claude and GPT models\tFive Hour Limit Remaining\t20%\tz\n",
            "missing": "Gemini Models\tWeekly Limit Remaining\t99%\tz\n",
        }
        self.h.runner.on(("agy",), hook=lambda a, e: ProcessResult(0, rows["low"].encode()))
        self.assertEqual(
            self.h.launch("agy", "ID1", "--allow-claude", "--min-quota", "20", "--model", "claude-opus-5-5-high", "p"),
            4,
        )
        self.assertIn(
            "agent-agy: Claude pool low (weekly=100% five-hour=19%, min=20%): use real Claude",
            self.h.err.getvalue(),
        )
        self.reset_io()
        self.run_log(RESULT + "\n")
        self.h.runner.on(("agy",), hook=lambda a, e: ProcessResult(0, rows["exact"].encode()))
        self.assertEqual(
            self.h.launch("agy", "ID2", "--allow-claude", "--min-quota", "20", "--model", "claude-opus-5-5-high", "p"),
            0,
        )
        self.reset_io()
        self.h.runner.on(("agy",), hook=lambda a, e: ProcessResult(0, rows["missing"].encode()))
        self.assertEqual(
            self.h.launch("agy", "ID3", "--allow-claude", "--min-quota", "20", "--model", "claude-opus-5-5-high", "p"),
            4,
        )
        self.assertIn(
            "agent-agy: Claude pool low (weekly=?% five-hour=n/a, min=20%): use real Claude",
            self.h.err.getvalue(),
        )
        self.reset_io()
        self.h.runner.on(("agy",), hook=lambda a, e: ProcessResult(1))
        self.assertEqual(
            self.h.launch("agy", "ID4", "--allow-claude", "--min-quota", "20", "--model", "claude-opus-5-5-high", "p"),
            4,
        )
        self.assertIn(
            "agent-agy: Claude pool low (weekly=?% five-hour=n/a, min=20%): use real Claude",
            self.h.err.getvalue(),
        )

    def test_claude_min_quota_override_and_gemini_skips_quota(self) -> None:
        """A higher min-quota raises the gate; invalid values are exit 2 and Gemini skips the usage call."""
        row = "Claude and GPT models\tWeekly Limit Remaining\t40%\tz\n"
        quota_rows = row + "Claude and GPT models\tFive Hour Limit Remaining\t100%\tz\n"
        self.h.runner.on(("agy",), hook=lambda a, e: ProcessResult(0, quota_rows.encode()))
        self.assertEqual(
            self.h.launch("agy", "ID1", "--allow-claude", "--min-quota", "50", "--model", "claude-opus-5-5-high", "p"),
            4,
        )
        self.assertIn(
            "agent-agy: Claude pool low (weekly=40% five-hour=100%, min=50%): use real Claude",
            self.h.err.getvalue(),
        )
        self.reset_io()
        self.assertEqual(
            self.h.launch("agy", "ID2", "--allow-claude", "--min-quota", "abc", "--model", "claude-opus-5-5-high", "p"),
            2,
        )
        self.reset_io()
        self.assertEqual(
            self.h.launch(
                "agy",
                "ID3",
                "--allow-claude",
                "--min-quota",
                "18446744073709551716",
                "--model",
                "claude-opus-5-5-high",
                "p",
            ),
            2,
        )
        calls: list[list[str]] = []
        self.h = self.new_harness()
        h = self.h
        h.runner.on(("agy",), hook=lambda a, e: (calls.append(list(a)), ProcessResult(0))[1])
        self.run_log(RESULT + "\n")
        self.assertEqual(self.h.launch("agy", "ID4", "--allow-claude", "--model", "gemini-4-argon-medium", "p"), 0)
        self.assertFalse(any(call[1:3] == ["-p", "/usage"] for call in calls))


if __name__ == "__main__":
    unittest.main()
