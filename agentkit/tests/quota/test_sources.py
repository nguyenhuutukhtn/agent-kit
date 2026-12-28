"""Fixture-based tests for quota source adapters."""

import json
import os
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from agentkit.adapters.quota import agy, claude, codex, opencode_go, vercel


class SourceFixtures(unittest.TestCase):
    """Each quota adapter reads its fixture without network access."""

    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)

    def test_codex(self):
        (self.root / "rollout-test.jsonl").write_text(
            '{"payload":{"model_provider":"openai"}}\n'
            '{"rate_limits":{"primary":{"window_minutes":300,"used_percent":25}}}\n'
        )
        with patch.dict(os.environ, {"AGENT_QUOTA_CODEX_DIR": str(self.root)}):
            self.assertEqual(codex.codex_rows()[0]["remaining"], 75)

    def test_claude(self):
        (self.root / "claude-rate.json").write_text(
            json.dumps({"updated": 1893456000, "five_hour": {"used_percentage": 30, "resets_at": None}})
        )
        with (
            patch.object(claude, "cache_dir", return_value=self.root),
            patch.object(claude, "refresh_claude_accounts"),
            patch.dict(os.environ, {"AGENT_KIT_NOW": "2030-01-01T00:00:00Z"}),
        ):
            self.assertEqual(claude.claude_rows()[0]["remaining"], 70)

    def test_opencode_go(self):
        auth = self.root / "auth.json"
        auth.write_text('{"opencode-go":{"key":"fixture"}}')
        (self.root / "opencode-go-usage.json").write_text(
            json.dumps({"updated": 1893456000, "windows": {"5h": {"remaining": 63, "resets_at": None}}})
        )
        with (
            patch.object(opencode_go, "cache_dir", return_value=self.root),
            patch.dict(os.environ, {"AGENT_KIT_OPENCODE_AUTH": str(auth), "AGENT_KIT_NOW": "2030-01-01T00:00:00Z"}),
        ):
            self.assertEqual(opencode_go.opencode_go_rows()[0]["remaining"], 63)

    def test_vercel(self):
        (self.root / "vercel-credits.json").write_text(json.dumps({"read": 100, "balance": 2.5}))

        def read_profile(*_args: str) -> dict[str, str]:
            return {"api_key": "fixture"}

        def exec_module(_module: object) -> None:
            return None

        provider = SimpleNamespace(BASE_KEY={}, read_profile=read_profile)
        spec = SimpleNamespace(loader=SimpleNamespace(exec_module=exec_module))
        with (
            patch.object(vercel, "cache_dir", return_value=self.root),
            patch.object(vercel.time, "time", return_value=100),
            patch.object(vercel.importlib.util, "spec_from_file_location", return_value=spec),
            patch.object(vercel.importlib.util, "module_from_spec", return_value=provider),
        ):
            self.assertEqual(vercel.vercel_rows()[0].get("balance_usd"), 2.5)

    def test_agy(self):
        result = SimpleNamespace(returncode=0, stdout="== default:\nGemini Models\tWeekly Limit Remaining\t42%\tsoon\n")
        with (
            patch.object(agy.subprocess, "run", return_value=result),
            patch.object(agy, "agy_label", return_value=None),
        ):
            self.assertEqual(agy.agy_rows()[0]["remaining"], 42)
