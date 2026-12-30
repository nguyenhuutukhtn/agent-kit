"""Unit tests for agy quota floor resolution and shared route eligibility."""

import importlib.util
import os
import sys
import unittest
from unittest import mock

from agentkit.adapters.quota import core as quota_core
from agentkit.adapters.quota.common import QuotaRow
from agentkit.adapters.workers import agy_quota
from agentkit.ports.worker import ProcessResult
from agentkit.tests.test_worker_agy import RESULT, Case, token, write_text

CLAUDE_VALUES = {
    "acc4": (17, 100),
    "acc5": (17, 100),
    "acc6": (28, 100),
    "acc7": (17, 74),
    "acc8": (57, 19),
}
CLAUDE_ZERO_VALUES = {
    "acc4": (0, 100),
    "acc5": (17, 0),
    "acc6": (0, 0),
    "acc7": (0, 74),
    "acc8": (0, 19),
}


def claude_usage(weekly: int, five: int) -> bytes:
    return (
        f"Claude and GPT models\tWeekly Limit Remaining\t{weekly}%\tz\n"
        f"Claude and GPT models\tFive Hour Limit Remaining\t{five}%\tz\n"
    ).encode()


def claude_rows(values: dict[str, tuple[int, int]]) -> list[QuotaRow]:
    rows: list[QuotaRow] = []
    for account, (weekly, five) in values.items():
        rows.append({"pool": "agy-claude", "account": account, "window": "weekly", "remaining": weekly, "reset": "z"})
        rows.append({"pool": "agy-claude", "account": account, "window": "5h", "remaining": five, "reset": "z"})
    return rows


class _FixedQuota:
    VERCEL_MIN_USD = quota_core.VERCEL_MIN_USD
    account_minima = staticmethod(quota_core.account_minima)
    gate = staticmethod(quota_core.gate)

    def __init__(self, rows: list[QuotaRow]) -> None:
        self.rows = rows

    def collect_rows(self, pools: list[str]) -> tuple[list[QuotaRow], list[str]]:
        return self.rows, []


class FloorRules(Case):
    """Tests for registry quota floor resolution and shared eligibility."""

    def claude_hook(self, values: dict[str, tuple[int, int]]):
        def hook(argv: list[str], env: dict[str, str]) -> ProcessResult:
            name = os.path.basename(env.get("HOME", ""))
            if argv[1:] == ["-p", "/usage"] and name in values:
                return ProcessResult(0, claude_usage(*values[name]))
            return ProcessResult(1)

        self.h.runner.on(("agy",), hook=hook)

    def setup_accounts(self, values: dict[str, tuple[int, int]]) -> None:
        accounts = os.path.join(self.h.tmp, "accounts")
        self.h.env["AGENT_AGY_ACCOUNTS_DIR"] = accounts
        for name in values:
            token(self.h, name)
        self.claude_hook(values)

    def floor_file(self, text: str) -> str:
        path = os.path.join(self.h.tmp, "floor.toml")
        write_text(path, text)
        return path

    def launch_claude(self, floor_text: str, run_id: str = "ID1", *extra: str) -> int:
        with mock.patch.dict(os.environ, {"AGENT_KIT_MODELS": self.floor_file(floor_text)}):
            return self.h.launch(
                "agy",
                run_id,
                "--allow-claude",
                *extra,
                "--model",
                "claude-sonnet-5-5-medium",
                "--auto-resume",
                "0",
                "p",
            )

    def test_registry_floor_zero_accepts_observed_claude_accounts(self) -> None:
        self.setup_accounts(CLAUDE_VALUES)
        self.run_log(RESULT + "\n")
        code = self.launch_claude("[quota_floor]\nagy-claude = 0\n")
        self.assertEqual(code, 0)
        self.assertEqual(len(self.launches()), 1)
        self.assertIn("agent-agy: account acc4\n", self.h.err.getvalue())
        self.assertIn("agent-agy: Claude pool ok (weekly=17% five-hour=100%)\n", self.h.err.getvalue())

    def test_registry_floor_zero_refuses_zero_window_and_names_accounts(self) -> None:
        self.setup_accounts(CLAUDE_ZERO_VALUES)
        self.run_log(RESULT + "\n")
        code = self.launch_claude("[quota_floor]\nagy-claude = 0\n")
        self.assertEqual(code, 4)
        self.assertEqual(self.launches(), [])
        stderr = self.h.err.getvalue()
        self.assertIn("default: quota unavailable", stderr)
        for account, (weekly, five) in CLAUDE_ZERO_VALUES.items():
            self.assertIn(f"{account}: claude weekly {weekly}% five-hour {five}%", stderr)

    def test_floor_resolution_defaults_and_explicit_flags(self) -> None:
        self.setup_accounts({"acc4": (17, 100)})
        self.run_log(RESULT + "\n")
        code = self.launch_claude("[quota_floor]\ndefault = 0\n")
        self.assertEqual(code, 4)
        self.assertEqual(self.launches(), [])
        self.assertIn("acc4: claude weekly 17% five-hour 100%", self.h.err.getvalue())
        code = self.launch_claude("[quota_floor]\nagy-claude = 0\n", "ID2")
        self.assertEqual(code, 0)
        self.assertIn("agent-agy: account acc4\n", self.h.err.getvalue())
        self.reset_io()
        code = self.launch_claude("[quota_floor]\nagy-claude = 0\n", "ID3", "--account-min", "20")
        self.assertEqual(code, 4)
        self.assertIn("acc4: claude weekly 17% five-hour 100%", self.h.err.getvalue())
        self.reset_io()
        code = self.launch_claude("[quota_floor]\nagy-claude = 0\n", "ID4", "--min-quota", "20")
        self.assertEqual(code, 4)
        self.assertIn("Claude pool low (weekly=17% five-hour=100%, min=20%)", self.h.err.getvalue())

    def test_route_and_agy_pick_agree_on_observed_values(self) -> None:
        for values, expected in ((CLAUDE_VALUES, True), (CLAUDE_ZERO_VALUES, False)):
            rows = claude_rows(values)
            for account, (weekly, five) in values.items():
                raw = claude_usage(weekly, five).decode()
                agy_ok = agy_quota.quota_eval(raw, "claude", 0).split("|", 1)[0] == "1"
                route_ok = quota_core.gate([row for row in rows if row["account"] == account], "agy-claude", 0)[0] == 0
                self.assertEqual(agy_ok, route_ok, (account, weekly, five))
                self.assertEqual(agy_ok, expected, (account, weekly, five))
            status, account = quota_core.gate(rows, "agy-claude", 0)
            self.assertEqual(status == 0, expected)
            if expected:
                self.assertIsNotNone(account)

    def test_route_pick_option_uses_same_floor(self) -> None:
        repo = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
        lib = os.path.join(repo, "lib")
        if lib not in sys.path:
            sys.path.insert(0, lib)
        spec = importlib.util.spec_from_file_location("agy_floor_models_test", os.path.join(lib, "models.py"))
        assert spec is not None and spec.loader is not None
        models = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(models)

        def candidate() -> dict[str, object]:
            return {
                "name": "agy-sonnet-55",
                "tool": "agy",
                "quota_pool": "agy-claude",
                "launch": "agent-agy <ID> --allow-claude --model claude-sonnet-5-5-medium",
            }

        floors = {"default": 10, "agy-claude": 0}
        kept, skipped = models.apply_quota(_FixedQuota(claude_rows(CLAUDE_VALUES)), [candidate()], None, floors)
        self.assertEqual((len(kept), skipped), (1, []))
        self.assertEqual(kept[0]["quota"], "28%")
        self.assertTrue(str(kept[0]["launch"]).endswith(" --account acc6"))
        kept, skipped = models.apply_quota(_FixedQuota(claude_rows(CLAUDE_ZERO_VALUES)), [candidate()], None, floors)
        self.assertEqual(kept, [])
        self.assertEqual(skipped, [{"name": "agy-sonnet-55", "reason": "quota agy-claude 0% exhausted"}])


if __name__ == "__main__":
    unittest.main()
