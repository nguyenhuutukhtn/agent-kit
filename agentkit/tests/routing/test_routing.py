"""Unit tests for agentkit.routing.select."""
from __future__ import annotations

import unittest
from unittest import mock

from agentkit.routing import select
from agentkit.shared import deps
from agentkit.tests._fakes import BRIEF, FakeConfig, FakeModels, FakeRegistryError, FakeSafefile, model_data


class RoutingTest(unittest.TestCase):
    def setUp(self):
        self.data = model_data()
        deps.configure(brief=BRIEF, config=FakeConfig(), models=FakeModels(self.data), safefile=FakeSafefile())

    def test_coder_family_and_tester_role(self):
        deps.configure(brief=BRIEF, config=FakeConfig(), models=FakeModels({
            "model.codex-x": {"id": "gpt-6.1-terra", "family": "gpt", "tool": "codex"},
            "model.claude-y": {"id": "sonnet", "family": "claude-fam", "tool": "claude"},
        }), safefile=FakeSafefile())
        self.assertEqual(select.coder_family("codex", "gpt-6.1-terra"), "gpt")
        self.assertEqual(select.coder_family("claude", "sonnet"), "claude-fam")
        self.assertEqual(select.coder_family("codex", "minimax/minimax-m3.1-flash"), "minimax")
        self.assertEqual(select.coder_family("agy", "claude-3"), "claude")
        self.assertEqual(select.coder_family("agy", "gemini-4-hydrogen-high"), "gemini")
        self.assertEqual(select.coder_family("qwen", "x"), "qwen")
        self.assertEqual(select.coder_family("unknown"), "")
        self.assertEqual(select.tester_role_for_tool("opencode"), "review")
        self.assertEqual(select.tester_role_for_tool("claude"), "review")
        self.assertEqual(select.tester_role_for_tool("codex"), "qc")
        self.assertEqual(select.tester_role_for_tool("agy"), "qc")

    def test_parse_pick_output_formats(self):
        single = select.parse_pick_output(
            '{"name":"m","tool":"codex","id":"gpt-6.1-terra","launch":"agent-codex <ID> --model gpt-6.1-terra","ask":"no"}',
            role="review", run_id="R1",
        )
        self.assertEqual(len(single), 1)
        cand = single[0]
        self.assertEqual(cand["name"], "m")
        self.assertEqual(cand["tool"], "codex")
        self.assertEqual(cand["id"], "gpt-6.1-terra")
        self.assertEqual(cand["argv"][1], "R1")
        self.assertIn("--role", cand["argv"])
        self.assertEqual(cand["argv"][cand["argv"].index("--role") + 1], "review")
        self.assertEqual(cand["argv"][cand["argv"].index("--sandbox") + 1], "read-only")
        self.assertFalse(cand["ask"])

        listed = select.parse_pick_output(
            '[{"name":"a","tool":"deepseek","id":"deepseek-v4.1-flash"}]', role="qc", run_id="R2"
        )
        self.assertEqual(listed[0]["argv"], ["agent-deepseek", "R2", "--model", "deepseek-v4.1-flash", "--role", "qc"])
        self.assertEqual(listed[0]["spec"], "deepseek")

        lines = (
            "1 codex-sol gpt subscription quota=80% effort=high minutes=20 ask=no account=a1\n"
            "    agent-codex <ID> --model gpt-6.1-sol --account a1\n"
        )
        parsed = select.parse_pick_output(lines, role="coding", run_id="R3")
        self.assertEqual(parsed[0]["name"], "codex-sol")
        self.assertEqual(parsed[0]["account"], "a1")
        self.assertEqual(parsed[0]["effort"], "high")
        self.assertEqual(parsed[0]["minutes"], 20)
        self.assertEqual(parsed[0]["spec"], "codex:gpt-6.1-sol")
        self.assertEqual(select.parse_pick_output("", "coding", "R"), [])
        self.assertEqual(select.parse_pick_output("not json", "coding", "R"), [])
        self.assertEqual(select.parse_pick_output('[{"name":"x"}]', "coding", "R"), [])

    def test_normalize_candidate_roles_and_flags(self):
        cand = select._normalize_candidate(
            {"launch": "agent-opencode <ID> --role coding --model opencode/foo --minutes 45", "name": "oc", "ask": "yes"},
            role="qc", run_id="T1",
        )
        self.assertEqual(cand["argv"][cand["argv"].index("--role") + 1], "review")
        self.assertEqual(cand["minutes"], 45)
        self.assertTrue(cand["ask"])
        self.assertEqual(cand["spec"], "opencode:opencode/foo")
        self.assertEqual(cand["launch"], " ".join(cand["argv"]))
        claude = select._normalize_candidate({"tool": "claude", "id": "sonnet"}, role="coding", run_id="C1")
        self.assertEqual(claude["argv"], ["agent-claude", "C1", "--model", "sonnet", "--role", "coding"])
        agy = select._normalize_candidate({"tool": "agy", "id": "claude-3", "account": "a1"}, role="qc", run_id="A1")
        self.assertIn("--allow-claude", agy["argv"])
        self.assertEqual(agy["argv"][agy["argv"].index("--account") + 1], "a1")
        self.assertEqual(agy["argv"][agy["argv"].index("--role") + 1], "qc")
        self.assertIsNone(select._normalize_candidate({}, role="coding", run_id="X"))
        self.assertEqual(select._flag_value(["--model", "m"], "--model"), "m")
        self.assertEqual(select._set_flag_value(["--model", "m"], "--model", "n"), ["--model", "n"])
        self.assertEqual(select._set_flag_value([], "--model", "n"), ["--model", "n"])

    def test_select_escalation_candidate(self):
        def cand(name, tool, model_id, cost_class, ask=False):
            return {
                "name": name, "tool": tool, "id": model_id, "family": "gpt",
                "cost_class": cost_class, "account": "", "provider": "",
                "quota_pool": "codex", "effort": "", "minutes": 30, "ask": ask,
                "spec": f"{tool}:{model_id}", "launch": f"agent-{tool} X --model {model_id}",
                "argv": [f"agent-{tool}", "X", "--model", model_id], "note": "",
            }

        no_terra = [
            cand("codex-sol", "codex", "gpt-6.1-sol", "subscription"),
            cand("deepseek-flash", "deepseek", "deepseek-v4.1-flash", "pay-per-use"),
            cand("luna-relay", "codex", "gpt-6-luna", "free-temp"),
        ]
        picked = select._select_escalation_candidate(no_terra, "coding", "codex", "gpt-6.1-terra", "codex-terra")
        self.assertIsNotNone(picked)
        self.assertEqual(picked["name"], "codex-sol")

        no_sol = [
            cand("codex-terra", "codex", "gpt-6.1-terra", "subscription"),
            cand("deepseek-flash", "deepseek", "deepseek-v4.1-flash", "pay-per-use"),
        ]
        self.assertIsNone(select._select_escalation_candidate(no_sol, "coding", "codex", "gpt-6.1-sol", "codex-sol"))

        full = [
            cand("codex-sol", "codex", "gpt-6.1-sol", "subscription"),
            cand("codex-terra", "codex", "gpt-6.1-terra", "subscription"),
            cand("deepseek-flash", "deepseek", "deepseek-v4.1-flash", "pay-per-use"),
            cand("luna-relay", "codex", "gpt-6-luna", "free-temp"),
        ]
        picked_agy = select._select_escalation_candidate(full, "coding", "agy", "gemini-4-hydrogen-high", "agy-hydrogen-high")
        self.assertIsNotNone(picked_agy)
        self.assertEqual(picked_agy["name"], "codex-terra")
        self.assertIsNone(select._select_escalation_candidate(full, "coding", "codex", "gpt-6-astra", "codex-astra"))

        cheaper_first = [
            cand("codex-terra", "codex", "gpt-6.1-terra", "medium"),
            cand("codex-sol", "codex", "gpt-6.1-sol", "scarce"),
        ]
        picked_order = select._select_escalation_candidate(cheaper_first, "coding", "codex", "gpt-6.1-terra", "codex-terra")
        self.assertEqual(picked_order["name"], "codex-sol")

    def test_resolve_coder_model_key(self):
        data = {
            "model.c1": {"tool": "codex", "id": "m1", "provider": "p1"},
            "model.c2": {"tool": "codex", "id": "m2", "provider": "p2"},
            "model.c3": {"tool": "codex", "id": "m3", "tool_default": True},
            "model.c4": {"tool": "claude", "id": "m4"},
        }
        self.assertEqual(select.resolve_coder_model_key(data, "codex", "m1", "p1"), "c1")
        self.assertEqual(select.resolve_coder_model_key(data, "codex", "m1", "p2"), "c1")
        self.assertEqual(select.resolve_coder_model_key(data, "codex"), "c3")
        self.assertEqual(select.resolve_coder_model_key(data, "claude"), "c4")
        self.assertIsNone(select.resolve_coder_model_key(data, "qwen"))
        self.assertEqual(select.resolve_coder_model_key(data, "codex", "m2"), "c2")

    def test_pick_stage_route_uses_subprocess(self):
        proc = mock.Mock(returncode=0, stdout='[{"name":"a","tool":"codex","id":"gpt-6.1-terra"}]')
        with mock.patch.object(select.subprocess, "run", return_value=proc) as run:
            choice = select.pick_stage_route("coding", "M", "low", "ID")
            self.assertEqual(choice["name"], "a")
            self.assertEqual(run.call_args.args[0][:2], ["agent-route", "pick"])

        failing = mock.Mock(returncode=1, stdout="")
        with mock.patch.object(select.subprocess, "run", return_value=failing):
            self.assertIsNone(select.pick_stage_route("coding", "M", "low", "ID"))
        with mock.patch.object(select.subprocess, "run", side_effect=OSError("no route")):
            self.assertIsNone(select.pick_stage_route("coding", "M", "low", "ID"))

        first_empty = mock.Mock(returncode=0, stdout="")
        second = mock.Mock(returncode=0, stdout='[{"name":"ask","tool":"codex","id":"gpt-6.1-sol"}]')
        with mock.patch.object(select.subprocess, "run", side_effect=[first_empty, second]):
            choice = select.pick_stage_route("coding", "M", "low", "ID")
            self.assertEqual(choice["name"], "ask")

    def test_pick_stage_route_qc_skips_agy(self):
        out = '[{"name":"g","tool":"agy","id":"x"},{"name":"c","tool":"codex","id":"y"}]'
        proc = mock.Mock(returncode=0, stdout=out)
        with mock.patch.object(select.subprocess, "run", return_value=proc):
            self.assertEqual(select.pick_stage_route("qc", "M", "low", "ID")["name"], "c")
            self.assertEqual(select.pick_stage_route("coding", "M", "low", "ID")["name"], "g")
        only = mock.Mock(returncode=0, stdout='[{"name":"g","tool":"agy","id":"x"}]')
        with mock.patch.object(select.subprocess, "run", return_value=only):
            self.assertIsNone(select.pick_stage_route("qc", "M", "low", "ID"))


if __name__ == "__main__":
    unittest.main()
