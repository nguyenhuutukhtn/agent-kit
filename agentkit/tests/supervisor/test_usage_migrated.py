"""Unit tests for lib/usage.py session-index and codex-log usage parsing."""

from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import os
import tempfile
import types
import unittest
from pathlib import Path
from typing import Any
from unittest import mock

REPO = Path(__file__).resolve().parents[3]


def _usage_module() -> Any:
    spec = importlib.util.spec_from_file_location("usage_test_module", REPO / "lib" / "usage.py")
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class UsageMigratedTest(unittest.TestCase):
    """Deepcode index, direct cache fields, resume delta, codex turns and unavailable lines."""

    def setUp(self) -> None:
        """Create isolated home and repository directories."""
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.home = os.path.join(self.temporary.name, "home")
        self.repo = os.path.join(self.temporary.name, "repo")
        os.makedirs(self.home)
        os.makedirs(self.repo)
        self.usage = _usage_module()
        self.environment = mock.patch.dict(os.environ, {"HOME": self.home})
        self.environment.start()
        self.addCleanup(self.environment.stop)

    def write_index(self, values: dict[str, object]) -> str:
        """Write the deepcode session index under the hashed project directory."""
        project = self.usage.deepcode_roots(self.repo)[1]
        path = os.path.join(self.home, ".deepcode", "projects", project, "sessions-index.json")
        os.makedirs(os.path.dirname(path), exist_ok=True)
        usage = {
            "prompt_tokens": values["prompt"],
            "completion_tokens": values["completion"],
            "prompt_tokens_details": {"cached_tokens": values["cached"]},
            "completion_tokens_details": {"reasoning_tokens": values["reasoning"]},
        }
        if values["direct"] != "-":
            usage["prompt_cache_hit_tokens"] = int(values["direct"])  # type: ignore[arg-type]
        entry = {
            "id": "fake-session",
            "usage": usage,
            "usagePerModel": {str(values["model"]): {"total_reqs": values["requests"]}},
        }
        with open(path, "w", encoding="utf-8") as handle:
            json.dump({"version": 1, "entries": [entry]}, handle)
        return path

    def run_deepcode(self, registry: str = "", before: str = "", provider: str = "") -> str:
        """Run the deepcode usage subcommand capturing stdout."""
        stdout = io.StringIO()
        args = types.SimpleNamespace(
            root=self.repo, session="fake-session", before=before or None, registry=registry or None, provider=provider
        )
        with contextlib.redirect_stdout(stdout):
            self.assertEqual(self.usage.cmd_deepcode(args), 0)
        return stdout.getvalue()

    def test_deepseek_session_index_and_no_api_key_leak(self) -> None:
        """Session index usage prints one line and merges the usage object without the API key."""
        os.makedirs(os.path.join(self.home, ".deepcode"), exist_ok=True)
        with open(os.path.join(self.home, ".deepcode", "settings.json"), "w", encoding="utf-8") as handle:
            json.dump({"env": {"BASE_URL": "https://api.example.test/v1", "API_KEY": "sk-SECRET-123"}}, handle)
        self.write_index(
            {
                "prompt": 1000,
                "direct": "-",
                "cached": 900,
                "completion": 50,
                "reasoning": 20,
                "requests": 3,
                "model": "m-x",
            }
        )
        registry = os.path.join(self.temporary.name, "U-DS.run.json")
        with open(registry, "w", encoding="utf-8") as handle:
            json.dump({"id": "U-DS"}, handle)
        output = self.run_deepcode(registry=registry)
        self.assertEqual(
            output,
            "usage: model=m-x provider=api.example.test requests=3 prompt=1000 cached=900 "
            "hit=90.0% miss=100 output=50 reasoning=20\n",
        )
        with open(registry, encoding="utf-8") as handle:
            merged = json.load(handle)
        self.assertEqual(merged["usage"]["cached"], 900)
        self.assertNotIn("sk-SECRET-123", output)
        with open(registry, encoding="utf-8") as handle:
            self.assertNotIn("sk-SECRET-123", handle.read())
        self.assertEqual(
            self.run_deepcode(provider="gw"),
            "usage: model=m-x provider=gw requests=3 prompt=1000 cached=900 "
            "hit=90.0% miss=100 output=50 reasoning=20\n",
        )

    def test_direct_cache_fields_and_resume_delta(self) -> None:
        """Direct prompt_cache_hit_tokens wins; a --before snapshot subtracts prior totals."""
        self.write_index(
            {
                "prompt": 1000,
                "direct": "700",
                "cached": 900,
                "completion": 50,
                "reasoning": 20,
                "requests": 3,
                "model": "m-x",
            }
        )
        self.assertEqual(
            self.run_deepcode(),
            "usage: model=m-x provider= requests=3 prompt=1000 cached=700 hit=70.0% miss=300 output=50 reasoning=20\n",
        )
        before = os.path.join(self.temporary.name, "before.json")
        with open(before, "w", encoding="utf-8") as handle:
            json.dump({"prompt": 1000, "cached": 900, "output": 50, "reasoning": 20, "requests": 3}, handle)
        self.write_index(
            {
                "prompt": 1600,
                "direct": "-",
                "cached": 1500,
                "completion": 80,
                "reasoning": 30,
                "requests": 5,
                "model": "m-x",
            }
        )
        self.assertEqual(
            self.run_deepcode(before=before),
            "usage: model=m-x provider= requests=2 prompt=600 cached=600 hit=100.0% miss=0 output=30 reasoning=10\n",
        )

    def test_codex_turns_after_resume_marker(self) -> None:
        """Codex usage sums turn.completed events after the last resume marker."""
        log = os.path.join(self.temporary.name, "cx.log")
        with open(log, "w", encoding="utf-8") as handle:
            handle.write(
                json.dumps(
                    {
                        "type": "turn.completed",
                        "usage": {
                            "input_tokens": 100,
                            "cached_input_tokens": 50,
                            "output_tokens": 10,
                            "reasoning_output_tokens": 1,
                        },
                    }
                )
                + "\n"
            )
            handle.write(
                json.dumps(
                    {
                        "type": "turn.completed",
                        "usage": {
                            "input_tokens": 200,
                            "cached_input_tokens": 150,
                            "output_tokens": 20,
                            "reasoning_output_tokens": 2,
                        },
                    }
                )
                + "\n"
            )
        stdout = io.StringIO()
        args = types.SimpleNamespace(log=log, model="test-model", provider="", registry=None)
        with contextlib.redirect_stdout(stdout):
            self.assertEqual(self.usage.cmd_codex(args), 0)
        self.assertEqual(
            stdout.getvalue(),
            "usage: model=test-model provider=openai requests=2 prompt=300 cached=200 "
            "hit=66.7% miss=100 output=30 reasoning=3\n",
        )
        with open(log, "w", encoding="utf-8") as handle:
            handle.write("earlier\n--- agent-run resume 1 ---\n")
            handle.write(
                json.dumps(
                    {
                        "type": "turn.completed",
                        "usage": {
                            "input_tokens": 40,
                            "cached_input_tokens": 40,
                            "output_tokens": 4,
                            "reasoning_output_tokens": 0,
                        },
                    }
                )
                + "\n"
            )
        stdout = io.StringIO()
        with contextlib.redirect_stdout(stdout):
            self.assertEqual(self.usage.cmd_codex(args), 0)
        self.assertEqual(
            stdout.getvalue(),
            "usage: model=test-model provider=openai requests=1 prompt=40 cached=40 "
            "hit=100.0% miss=0 output=4 reasoning=0\n",
        )

    def test_unavailable_line_and_no_completed_turn(self) -> None:
        """Missing sessions and logs without turn.completed print one unavailable line and exit 0."""
        self.assertEqual(self.run_deepcode(), "usage: unavailable (session not found)\n")
        log = os.path.join(self.temporary.name, "empty.log")
        with open(log, "w", encoding="utf-8"):
            pass
        stdout = io.StringIO()
        args = types.SimpleNamespace(log=log, model="m", provider="", registry=None)
        with contextlib.redirect_stdout(stdout):
            self.assertEqual(self.usage.cmd_codex(args), 0)
        self.assertEqual(stdout.getvalue(), "usage: unavailable (no completed turn)\n")


if __name__ == "__main__":
    unittest.main()
