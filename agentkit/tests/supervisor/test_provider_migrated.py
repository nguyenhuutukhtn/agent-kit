"""Unit tests for lib/provider.py profile validation and privacy refusals."""

from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Any
from unittest import mock

REPO = Path(__file__).resolve().parents[3]


def _provider_module() -> Any:
    lib = str(REPO / "lib")
    added = lib not in sys.path
    if added:
        sys.path.insert(0, lib)
    try:
        spec = importlib.util.spec_from_file_location("provider_test_module", REPO / "lib" / "provider.py")
        assert spec is not None and spec.loader is not None
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module
    finally:
        if added:
            sys.path.remove(lib)


class ProviderProfilesTest(unittest.TestCase):
    """Provider names, permissions, symlinks, missing keys, newlines and unsafe directories."""

    def setUp(self) -> None:
        """Create an isolated private profile directory."""
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.directory = os.path.join(self.temporary.name, "providers")
        os.makedirs(self.directory, mode=0o700)
        self.provider = _provider_module()
        self.environment = mock.patch.dict(os.environ, {"AGENT_KIT_PROVIDERS": self.directory})
        self.environment.start()
        self.addCleanup(self.environment.stop)

    def write_profile(self, name: str, payload: object, mode: int = 0o600) -> str:
        """Write one profile JSON file with the requested mode."""
        path = os.path.join(self.directory, name + ".json")
        with open(path, "w", encoding="utf-8") as handle:
            json.dump(payload, handle)
        os.chmod(path, mode)
        return path

    def refused(self, name: str, message: str) -> None:
        """Assert read_profile refuses the provider with exit 2 and a stderr reason."""
        stderr = io.StringIO()
        with contextlib.redirect_stderr(stderr), self.assertRaises(SystemExit) as raised:
            self.provider.read_profile(name, "agent-codex", "codex")
        self.assertEqual(raised.exception.code, 2)
        self.assertIn(message, stderr.getvalue())

    def test_invalid_and_reserved_names(self) -> None:
        """Invalid and reserved provider names are refused before any profile read."""
        self.refused("Bad!", "provider Bad!: invalid name")
        self.refused("../x", "provider ../x: invalid name")
        self.refused("openai", "provider openai: reserved name")

    def test_privacy_symlink_missing_key_newline_and_unsafe_directory(self) -> None:
        """Bad modes, links, missing keys, newline values, unsafe directories and unknown names fail."""
        payload = {
            "base_url": "https://gw.example.test/v1",
            "codex_base_url": "https://gw.example.test/codex/v1",
            "api_key": "sk-PROVIDER-SECRET-9",
        }
        self.write_profile("gw", payload, 0o644)
        self.refused("gw", "provider gw: not private (mode 0644)")
        os.chmod(os.path.join(self.directory, "gw.json"), 0o600)
        self.assertEqual(self.provider.read_profile("gw", "agent-codex", "codex"), payload)

        self.write_profile("target", payload)
        os.symlink(os.path.join(self.directory, "target.json"), os.path.join(self.directory, "link.json"))
        self.refused("link", "provider link: symlink")

        no_key = dict(payload)
        del no_key["api_key"]
        self.write_profile("nokey", no_key)
        self.refused("nokey", "provider nokey: missing api_key")

        newline = dict(payload, api_key="sk-PROVIDER-SECRET-9\n")
        self.write_profile("newline", newline)
        self.refused("newline", "provider newline: invalid api_key")

        self.refused("nope", "provider nope: not found")

        unsafe = os.path.join(self.temporary.name, "unsafe")
        os.makedirs(unsafe, mode=0o700)
        with open(os.path.join(unsafe, "ok.json"), "w", encoding="utf-8") as handle:
            json.dump(payload, handle)
        os.chmod(os.path.join(unsafe, "ok.json"), 0o600)
        os.chmod(unsafe, 0o775)
        os.environ["AGENT_KIT_PROVIDERS"] = unsafe
        self.refused("ok", "provider ok: unsafe directory")


if __name__ == "__main__":
    unittest.main()
