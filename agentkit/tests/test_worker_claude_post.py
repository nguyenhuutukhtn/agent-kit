"""Claude adapter post-run: stream-json usage/out, report carry, killed markers, addendum, rate cache."""

import glob
import hashlib
import importlib.util
import json
import os
import unittest
from typing import cast

from agentkit.adapters.workers.claude import (
    CODER_PREAMBLE,
    QuotaModule,
    apply_rate_limit,
    parse_run,
    update_registry,
)
from agentkit.tests.test_worker_claude import (
    ROOT,
    Case,
    coder_rules,
    init_line,
    load_json,
    read_text,
    result_line,
    review_rules,
)


class PostRun(Case):
    def test_usage_line_out_text_and_ledger(self) -> None:
        runs = self.writable_runs()
        self.run_writes(result_line("VERDICT: PASS"))
        self.assertEqual(self.h.launch("claude", "ID1", "prompt"), 0)
        usage = (
            "usage: model=claude-haiku-5-5 provider=anthropic requests=2 prompt=35 cached=20 "
            "hit=57.1% miss=15 output=7 reasoning=3"
        )
        self.assertEqual(self.h.logs.text("ID1.out"), "VERDICT: PASS\n" + usage + "\n")
        self.assertEqual(self.h.out.getvalue(), usage + "\n")
        self.assertEqual(self.h.err.getvalue(), "permission denials: 1\n")
        ledger = self.h.runner.called(("ledger.py", "append"))
        self.assertEqual(len(ledger), 1)
        self.assertEqual(
            ledger[0][0][3:], [os.path.join(ROOT, "build/logs"), "ID1", usage, os.path.join(runs, "ID1.run.json")]
        )

    def test_no_result_gets_failed_text_and_unavailable_usage(self) -> None:
        self.run_writes("")
        self.assertEqual(self.h.launch("claude", "ID1", "p"), 0)
        out = self.h.logs.text("ID1.out")
        self.assertEqual(out, "FAILED: claude produced no result (exit 0)\nusage: unavailable (no result)\n")
        self.assertEqual(self.h.out.getvalue(), "usage: unavailable (no result)\n")

    def test_multiple_results_and_resume_marker_reset(self) -> None:
        log = "\n".join(
            [
                result_line("old answer", session="old"),
                "--- agent-run resume x",
                init_line("init-session"),
                "not json",
                result_line("first new", session=""),
                result_line("second new", session="final"),
            ]
        )
        self.run_writes(log)
        self.assertEqual(self.h.launch("claude", "ID1", "p"), 0)
        self.assertEqual(
            self.h.logs.text("ID1.out").split("usage:")[0], "first new\n\n--- resumed turn ---\nsecond new\n"
        )

    def test_error_result_sets_status_1(self) -> None:
        log = result_line("boom", subtype="error", is_error=True, terminal_reason="max_turns")
        self.run_writes(log)
        self.assertEqual(self.h.launch("claude", "ID1", "p"), 1)
        self.assertEqual(self.h.err.getvalue(), "permission denials: 1\nagent-claude: max_turns\n")

    def test_error_result_keeps_nonzero_status(self) -> None:
        self.run_writes(result_line("boom", is_error=True), code=7)
        self.assertEqual(self.h.launch("claude", "ID1", "p"), 7)
        self.assertIn("agent-claude: success\n", self.h.err.getvalue())

    def test_coding_out_carries_previous_report_but_review_does_not(self) -> None:
        self.h.logs.files["ID1.out"] = b"old report\nusage: old\n"
        self.run_writes(result_line("new report"))
        self.assertEqual(self.h.launch("claude", "ID1", "--role", "coding", "p"), 0)
        out = self.h.logs.text("ID1.out")
        self.assertTrue(out.startswith("old report\nusage: old\n\n--- resumed turn ---\nnew report\n"))
        self.h.out.seek(0)
        self.h.out.truncate()
        self.h.logs.files["ID1.out"] = b"old findings\n"
        self.h.logs.files.pop("ID1.log", None)
        self.assertEqual(self.h.launch("claude", "ID1", "--role", "review", "p"), 0)
        out = self.h.logs.text("ID1.out")
        self.assertTrue(out.startswith("new report\n"))
        self.assertNotIn("old findings", out)

    def test_killed_status_124_appends_first_killed_line(self) -> None:
        self.h.logs.files["ID1.killed"] = b"minute cap reached\nmore\n"
        self.run_writes(init_line("capped-session"), code=124)
        self.assertEqual(self.h.launch("claude", "ID1", "--minutes", "1", "p"), 124)
        out = self.h.logs.text("ID1.out")
        self.assertIn("KILLED: minute cap reached\n", out)
        self.assertNotIn("KILLED: more", out)
        self.assertNotIn("more\nusage:", out)
        self.assertIn("usage: unavailable (no result)\n", out)

    def test_killed_line_appended_after_report_text(self) -> None:
        self.h.logs.files["ID1.killed"] = b"minute cap reached\n"
        self.run_writes(init_line("s") + "\n" + result_line("partial"), code=124)
        self.assertEqual(self.h.launch("claude", "ID1", "p"), 124)
        out = self.h.logs.text("ID1.out")
        self.assertTrue(out.startswith("partial\nKILLED: minute cap reached\nusage: "))

    def test_out_write_failure_exits_3(self) -> None:
        self.h.logs.fail.add("ID1.out")
        self.run_writes(result_line())
        self.assertEqual(self.h.launch("claude", "ID1", "p"), 3)

    def test_addendum_success_and_word_rule(self) -> None:
        self.h.env["AGENT_KIT_NO_ADDENDUM"] = ""
        self.h.runner.on(("models.py", "addendum"), out=b"extra rule\n", err=b"addendum: claude-sonnet\n")
        self.run_writes(result_line())
        self.assertEqual(self.h.launch("claude", "ID1", "p"), 0)
        call = self.h.runner.called(("models.py", "addendum"))[0][0]
        self.assertEqual(
            call[1:],
            [
                os.path.join(self.h.tmp, "lib", "models.py"),
                "addendum",
                "--tool",
                "claude",
                "--model",
                "sonnet",
                "--role",
                "review",
            ],
        )
        self.assertEqual(self.h.err.getvalue(), "addendum: claude-sonnet\npermission denials: 1\n")
        rules = self.launches()[0][self.launches()[0].index("--append-system-prompt") + 1]
        self.assertEqual(rules, review_rules("ID1") + "\n\nextra rule")

    def test_addendum_failure_skips_but_launches(self) -> None:
        self.h.env["AGENT_KIT_NO_ADDENDUM"] = ""
        self.h.runner.on(("models.py", "addendum"), code=1, err=b"bad registry\n")
        self.run_writes(result_line())
        self.assertEqual(self.h.launch("claude", "ID1", "p"), 0)
        self.assertEqual(
            self.h.err.getvalue(), "bad registry\nagent-claude: registry addendum skipped\npermission denials: 1\n"
        )
        rules = self.launches()[0][self.launches()[0].index("--append-system-prompt") + 1]
        self.assertEqual(rules, review_rules("ID1"))

    def test_addendum_still_used_on_resume(self) -> None:
        self.h.env["AGENT_KIT_NO_ADDENDUM"] = ""
        self.h.store.records["ID1"] = {"cwd": ROOT, "session_id": "s"}
        self.h.runner.on(("models.py", "addendum"), out=b"extra rule\n")
        self.run_writes(result_line())
        self.assertEqual(self.h.launch("claude", "ID1", "--resume", "last", "p"), 0)
        self.assertEqual(len(self.h.runner.called(("models.py", "addendum"))), 1)
        rules = self.launches()[0][self.launches()[0].index("--append-system-prompt") + 1]
        self.assertEqual(rules, review_rules("ID1") + "\n\nextra rule")


class RateLimit(Case):
    def event(self, windows: dict[str, object]) -> str:
        return json.dumps({"type": "rate_limit_event", "rate_limit_info": {"unifiedWindows": windows}})

    def test_default_cache_writes_tagged_and_legacy_files(self) -> None:
        cache = os.path.join(self.h.tmp, "cache")
        self.h.env["AGENT_KIT_CACHE"] = cache
        self.h.env["CLAUDE_CONFIG_DIR"] = ""
        self.h.clock.t = 5000.0
        first = self.event({"seven_day": {"utilization": 0.20, "resetsAt": 1794800000.0}})
        second = self.event(
            {
                "five_hour": {"utilization": 0.07, "resetsAt": 1794867000},
                "seven_day": {"utilization": 0.61, "resetsAt": 1794888000},
            }
        )
        self.run_writes(first + "\n" + second + "\n" + result_line())
        self.assertEqual(self.h.launch("claude", "ID1", "p"), 0)
        data = load_json(os.path.join(cache, "claude-rate.json"))
        self.assertEqual(data["updated"], 5000)
        self.assertEqual(data["account"], "-")
        self.assertEqual(data["five_hour"], {"used_percentage": 7, "resets_at": 1794867000})
        self.assertEqual(data["seven_day"], {"used_percentage": 61, "resets_at": 1794888000})
        tagged = glob.glob(os.path.join(cache, "claude-rate.*.json"))
        self.assertEqual(len(tagged), 1)
        self.assertEqual(load_json(tagged[0])["account"], "-")

    def test_named_account_does_not_overwrite_legacy_default(self) -> None:
        cache = os.path.join(self.h.tmp, "cache")
        os.makedirs(cache)
        legacy = os.path.join(cache, "claude-rate.json")
        with open(legacy, "w", encoding="utf-8") as handle:
            handle.write('{"updated":1}')
        self.h.env["AGENT_KIT_CACHE"] = cache
        cfg = os.path.join(self.h.tmp, "claude-b")
        self.h.env["CLAUDE_CONFIG_DIR"] = cfg
        self.run_writes(self.event({"five_hour": {"utilization": 0.15, "resetsAt": 1794867000}}) + "\n" + result_line())
        self.assertEqual(self.h.launch("claude", "ID1", "p"), 0)
        self.assertEqual(read_text(legacy), '{"updated":1}')
        tag = hashlib.sha256(os.path.realpath(cfg).encode()).hexdigest()[:16]
        data = load_json(os.path.join(cache, f"claude-rate.{tag}.json"))
        self.assertEqual(data["account"], "claude-b")
        self.assertEqual(cast("dict[str, object]", data["five_hour"])["used_percentage"], 15)

    def test_invalid_windows_keep_previous_cache(self) -> None:
        cache = os.path.join(self.h.tmp, "cache")
        os.makedirs(cache)
        legacy = os.path.join(cache, "claude-rate.json")
        with open(legacy, "w", encoding="utf-8") as handle:
            handle.write('{"updated":1,"keep":true}')
        self.h.env["AGENT_KIT_CACHE"] = cache
        self.h.env["CLAUDE_CONFIG_DIR"] = ""
        bad = self.event(
            {
                "five_hour": {"utilization": True, "resetsAt": 1794867000},
                "seven_day": {"utilization": 1.5, "resetsAt": 1794867000},
            }
        )
        self.run_writes(bad + "\n" + result_line())
        self.assertEqual(self.h.launch("claude", "ID1", "p"), 0)
        self.assertEqual(read_text(legacy), '{"updated":1,"keep":true}')
        self.assertEqual([p for p in glob.glob(os.path.join(cache, "claude-rate.*.json"))], [])

    def test_apply_rate_limit_without_event_or_windows_is_silent(self) -> None:

        path = os.path.join(
            os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))), "lib", "quota.py"
        )
        spec = importlib.util.spec_from_file_location("test_claude_quota", path)
        assert spec is not None and spec.loader is not None
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        quota = cast(QuotaModule, module)
        env = {"AGENT_KIT_CACHE": os.path.join(self.h.tmp, "never")}
        apply_rate_limit(env, None, 1.0, quota)
        apply_rate_limit(env, {}, 1.0, quota)
        self.assertFalse(os.path.exists(os.path.join(self.h.tmp, "never")))


class PureParsing(unittest.TestCase):
    class StubUsage:
        def int_of(self, value: object) -> int:
            if isinstance(value, bool) or not isinstance(value, int | float):
                return 0
            return int(value)

        def line_of(self, *values: object) -> str:
            return "usage: " + " ".join(str(value) for value in values)

        def registry_usage(self, *values: object) -> dict[str, object]:
            return {"values": list(values)}

        def merge_registry(self, path: str, usage: dict[str, object]) -> None:
            pass

    def test_parse_skips_invalid_and_handles_non_string_result(self) -> None:
        usage = self.StubUsage()
        log = "bad\n" + json.dumps(
            {
                "type": "result",
                "result": 42,
                "session_id": "s",
                "usage": {"input_tokens": 2},
                "subtype": "success",
                "is_error": False,
                "num_turns": 1,
                "modelUsage": {"m": {}},
            }
        )
        parsed = parse_run(log, "model", 0, usage)
        self.assertEqual(parsed.text, "42")
        self.assertEqual(parsed.session, "s")
        self.assertEqual(parsed.usage_line, "usage: m anthropic 1 2 0 0 0")
        self.assertEqual(parsed.error, "")
        self.assertEqual(parsed.denials, 0)

    def test_update_registry_ignores_missing_or_bad_file(self) -> None:
        usage = self.StubUsage()
        missing = os.path.join(os.path.dirname(os.path.abspath(__file__)), "does-not-exist.json")
        update_registry(missing, {"x": 1}, "s", usage)

    def test_review_and_coder_rule_text(self) -> None:
        self.assertIn("path:line — BLOCK|SHOULD|NOTE: <fix>", review_rules("ID1"))
        self.assertIn("agent-ask ID1 --inbox; <command>. Missing information?", review_rules("ID1"))
        self.assertIn("Treat Owns as a planning hint (edit outside it without asking", CODER_PREAMBLE)
        self.assertTrue(
            coder_rules("ID1").endswith(
                "Before writing new code, reuse what the repo, the standard library or the platform already provides; "
                "write the minimum the brief needs, never cutting validation, error handling or tests."
            )
        )


if __name__ == "__main__":
    unittest.main()
