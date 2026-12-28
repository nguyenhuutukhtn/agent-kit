"""Unit tests for the lib/models.py key schema, forward compatibility, and CLI snapshots."""

from __future__ import annotations

import ast
import contextlib
import hashlib
import importlib.util
import io
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Any
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parents[3]
MODELS_PATH = REPO_ROOT / "lib" / "models.py"
SHIPPED_PATH = REPO_ROOT / "share" / "models.toml"

CAPTURED_JSON = {
    "shipped": (14203, "5b2217e7c6f4255746ae4b377fc16a79729cf624a546da0ebade4da7fa28bf1f"),
    "override": (14201, "49281a3cf9a9fe1ee9ba3174578f4a22d2da13b03cca6bd2c2bb18e2c70d8007"),
    "complete": (14641, "b9adf2ea08cb822ef21cef9818e623e87dade1058866e830824f2e3f2e31313d"),
}
OVERRIDE_FIXTURE = '[model.codex-terra]\neffort = "high"\n'
COMPLETE_FIXTURE = (
    "[model.added]\n"
    'tool="codex"\n'
    'id="added"\n'
    'family="gpt"\n'
    'roles=["coding"]\n'
    'cost_class="subscription"\n'
    'quota_pool="codex"\n'
    'effort=""\n'
    "minutes_S=1\n"
    "minutes_M=2\n"
    "minutes_L=3\n"
    'launch="agent-codex {ID}"\n'
    'prompt_addendum=""\n'
    'prompt_addendum_review=""\n'
    "constraints=[]\n"
    "ask_first=false\n"
    'status="active"\n'
    'until=""\n'
    'note="test"\n'
)


def _load_models_module() -> Any:
    """Load lib/models.py as an isolated module with lib/ importable for its lazy config import."""
    lib = str(MODELS_PATH.parent)
    if lib not in sys.path:
        sys.path.insert(0, lib)
    spec = importlib.util.spec_from_file_location("agentkit_models_schema_test", MODELS_PATH)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _header_model_keys(text: str) -> set[str]:
    """Extract model key names from the share/models.toml header field list."""
    keys: set[str] = set()
    in_fields = False
    for line in text.splitlines():
        if line.startswith("# Fields per [model."):
            in_fields = True
            continue
        if not in_fields:
            continue
        if not line.startswith("#"):
            break
        if line.strip() == "#":
            break
        match = re.match(r"^#\s{2,}([A-Za-z_][A-Za-z0-9_]*(?:\s*/\s*[A-Za-z_][A-Za-z0-9_]*)*)(?:\s|$)", line)
        if match is None:
            continue
        for name in re.split(r"\s*/\s*", match.group(1)):
            keys.add(name)
    return keys


def _header_key_problems(keys: set[str], text: str) -> list[str]:
    """Describe declared keys missing from the header and header names that are undeclared."""
    fields = _header_model_keys(text)
    return [f"missing field: {key}" for key in sorted(keys - fields)] + [
        f"undeclared field: {key}" for key in sorted(fields - keys)
    ]


class ModelsSchemaTest(unittest.TestCase):
    """Checks the declarative key table, header docs, forward compatibility and CLI snapshots."""

    def setUp(self) -> None:
        """Create a throwaway home and registry directory."""
        self._temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self._temporary.cleanup)
        self.root = Path(self._temporary.name)
        self.home = self.root / "home"
        self.home.mkdir()
        self.models = self.root / "models.toml"

    def _write(self, text: str, name: str = "models.toml") -> Path:
        path = self.root / name
        path.write_text(text, encoding="utf-8")
        return path

    def _run(
        self,
        *args: str,
        models_path: Path | None = None,
        script: Path = MODELS_PATH,
        now: str = "2026-11-12T00:00:00Z",
    ) -> subprocess.CompletedProcess[str]:
        env = dict(os.environ)
        env["HOME"] = str(self.home)
        env["AGENT_KIT_MODELS"] = str(self.models if models_path is None else models_path)
        env["AGENT_KIT_NOW"] = now
        for name in ("AGENT_KIT_SHARE", "AGENT_KIT_LIB"):
            env.pop(name, None)
        return subprocess.run(
            [sys.executable, str(script), *args],
            cwd=self.root,
            env=env,
            capture_output=True,
            text=True,
            check=False,
        )

    def test_key_table_declares_types_required_and_choices(self) -> None:
        """Every key declares a type, required flag, and enum/range values."""
        module = _load_models_module()
        keys: dict[str, tuple[Any, ...]] = module.KEYS
        for key, spec in keys.items():
            self.assertIn(spec[0], {"str", "int", "bool", "list", "enum"}, key)
            self.assertIsInstance(spec[1], bool, key)
            if spec[0] == "enum":
                self.assertIsInstance(spec[2], tuple, key)
                self.assertTrue(spec[2], key)
            if spec[0] == "int":
                self.assertIsInstance(spec[2], int, key)
                self.assertIsInstance(spec[3], int, key)
                self.assertLess(spec[2], spec[3], key)
        self.assertEqual(module.MODEL_KEYS, {key for key, spec in keys.items() if spec[1]})
        self.assertEqual(module.ENUMS, {key: set(spec[2]) for key, spec in keys.items() if spec[0] == "enum"})
        for key in ("providers", "accounts", "like", "peak_utc"):
            self.assertIn(key, keys)
            self.assertFalse(keys[key][1], key)

    def test_each_key_is_declared_once_in_source(self) -> None:
        """The KEYS dict literal has no duplicate key entries."""
        tree = ast.parse(MODELS_PATH.read_text(encoding="utf-8"))
        tables = [
            node.value
            for node in ast.walk(tree)
            if isinstance(node, ast.Assign)
            and len(node.targets) == 1
            and isinstance(node.targets[0], ast.Name)
            and node.targets[0].id == "KEYS"
            and isinstance(node.value, ast.Dict)
        ]
        found = [
            item.value
            for table in tables
            for item in table.keys
            if isinstance(item, ast.Constant) and isinstance(item.value, str)
        ]
        self.assertEqual(len(found), len(set(found)), "duplicate key in KEYS")

    def test_header_fields_must_match_declared_keys(self) -> None:
        """Every declared model key is listed in the shipped header and no other field is."""
        module = _load_models_module()
        keys: set[str] = set(module.KEYS)
        text = SHIPPED_PATH.read_text(encoding="utf-8")
        self.assertEqual(_header_key_problems(keys, text), [])
        header = "# Fields per [model.<name>]:\n#   tool        launcher\n#   peak_utc    window\n\n"
        self.assertEqual(_header_key_problems({"tool", "peak_utc"}, header), [])
        self.assertIn("missing field: accounts", _header_key_problems({"tool", "peak_utc", "accounts"}, header))
        self.assertIn(
            "undeclared field: future",
            _header_key_problems({"tool", "peak_utc"}, header.replace("peak_utc", "peak_utc / future")),
        )

    def test_unknown_key_section_and_pools_warn_and_are_ignored(self) -> None:
        """Unknown override keys, sections and pool names warn once and leave results unchanged."""
        key_path = self._write('[model.codex-terra]\nunknown = "value"\n', "key.toml")
        key = self._run("--json", models_path=key_path)
        warning = f"models: {key_path}:2: unknown key unknown (ignored; newer agent-kit?)\n"
        self.assertEqual((key.returncode, key.stderr), (0, warning))
        self.assertIn('"codex-terra"', key.stdout)
        section_path = self._write('[future]\nthing = "x"\n', "section.toml")
        section = self._run("--json", models_path=section_path)
        section_warning = f"models: {section_path}:1: unknown section future (ignored; newer agent-kit?)\n"
        self.assertEqual((section.returncode, section.stderr), (0, section_warning))
        pool_path = self._write("[pool_limits]\nunknown-pool = 2\n", "pool.toml")
        pool = self._run("--json", models_path=pool_path)
        pool_warning = f"models: {pool_path}:2: unknown pool unknown-pool (ignored; newer agent-kit?)\n"
        self.assertEqual((pool.returncode, pool.stderr), (0, pool_warning))
        floor_path = self._write("[quota_floor]\nunknown-pool = 5\n", "floor.toml")
        floor = self._run("--json", models_path=floor_path)
        floor_warning = f"models: {floor_path}:2: unknown key unknown-pool (ignored; newer agent-kit?)\n"
        self.assertEqual((floor.returncode, floor.stderr), (0, floor_warning))

    def test_warning_is_emitted_once_per_path_and_line_per_process(self) -> None:
        """Repeated loads warn only once for the same path and line."""
        path = self._write('[model.codex-terra]\nunknown = "value"\n', "once.toml")
        module = _load_models_module()
        captured = io.StringIO()
        with (
            mock.patch.dict(
                os.environ,
                {"AGENT_KIT_MODELS": str(path), "AGENT_KIT_NOW": "2026-11-12T00:00:00Z", "HOME": str(self.home)},
            ),
            contextlib.redirect_stderr(captured),
        ):
            module.load_registry()
            module.load_registry()
        self.assertEqual(captured.getvalue().count("unknown key unknown (ignored"), 1)

    def test_strict_check_rejects_unknowns_while_known_errors_stay_hard(self) -> None:
        """--check hard-fails unknown keys/sections/pools and known-key value errors stay hard."""
        key_path = self._write('[model.codex-terra]\nbogus = "x"\n', "check-key.toml")
        check = self._run("--check", models_path=key_path)
        self.assertEqual((check.returncode, check.stdout), (2, ""))
        self.assertIn(f"{key_path}:2: unknown key 'bogus'", check.stderr)
        explicit = self._run("--check", str(key_path))
        self.assertEqual(explicit.returncode, 2)
        self.assertIn(f"{key_path}:2: unknown key 'bogus'", explicit.stderr)
        section_path = self._write("[future]\nx = 1\n", "check-section.toml")
        section = self._run("--check", models_path=section_path)
        self.assertEqual(section.returncode, 2)
        self.assertIn(f"{section_path}:1: unknown section [future]", section.stderr)
        pool_path = self._write("[pool_limits]\nunknown-pool = 2\n", "check-pool.toml")
        pool = self._run("--check", models_path=pool_path)
        self.assertEqual(pool.returncode, 2)
        self.assertIn(f"{pool_path}:2: unknown pool 'unknown-pool'", pool.stderr)
        good_path = self._write('[model.codex-terra]\neffort = "high"\n', "check-good.toml")
        good = self._run("--check", models_path=good_path)
        self.assertEqual((good.returncode, good.stdout, good.stderr), (0, "", ""))
        bad_value = self._write('[model.codex-terra]\ncost_class = "cheap"\n', "bad-value.toml")
        value = self._run("--json", models_path=bad_value)
        self.assertEqual(value.returncode, 2)
        self.assertIn("invalid cost_class value 'cheap'", value.stderr)

    def test_missing_override_warns_only_under_check(self) -> None:
        """A missing AGENT_KIT_MODELS path warns only when --check runs."""
        missing = self.root / "missing.toml"
        normal = self._run("--all", models_path=missing)
        self.assertEqual((normal.returncode, normal.stderr), (0, ""))
        checked = self._run("--check", models_path=missing)
        self.assertEqual(checked.returncode, 0)
        self.assertIn(str(missing), checked.stderr)
        self.assertIn("not found", checked.stderr)

    def test_addendum_prints_no_override_warning(self) -> None:
        """The addendum subcommand suppresses unknown-key warnings on stderr."""
        path = self._write('[model.luna-relay]\nunknown_key = "bad"\n', "addendum.toml")
        result = self._run(
            "addendum", "--tool", "codex", "--model", "gpt-6-luna", "--provider", "luna-relay", models_path=path
        )
        self.assertEqual((result.returncode, result.stderr), (0, "addendum: luna-relay\n"))
        self.assertIn("Append to the report after each Do item", result.stdout)

    def test_peak_window_parser_is_shared_by_validation_and_in_peak(self) -> None:
        """The shared peak parser validates windows and drives end-exclusive in_peak checks."""
        module = _load_models_module()
        self.assertEqual(module.parse_peak_window("mon-fri 01:00-04:00"), ({0, 1, 2, 3, 4}, 60, 240))
        self.assertEqual(module.parse_peak_window("mon,wed 01:00-02:00"), ({0, 2}, 60, 120))
        self.assertEqual(module.parse_peak_window("sun 00:00-24:00"), ({6}, 0, 1440))
        for bad in ("mon 10:00-09:00", "xyz 01:00-02:00", "mon,mon 01:00-02:00", "mon 01:00-24:01"):
            self.assertIsNone(module.parse_peak_window(bad), bad)
        path = self._write('[model.deepseek-flash]\npeak_utc = ["mon-fri 01:00-04:00"]\n', "peak.toml")
        inside = self._run("peak", "--tool", "deepseek", models_path=path, now="2026-11-25T02:00:00Z")
        self.assertEqual((inside.returncode, inside.stdout), (0, "peak deepseek-flash\n"))
        end = self._run("peak", "--tool", "deepseek", models_path=path, now="2026-11-25T04:00:00Z")
        self.assertEqual((end.returncode, end.stdout), (1, ""))

    def test_json_snapshot_for_shipped_and_test_fixtures(self) -> None:
        """--json output for the shipped file and test/models.sh JSON fixtures matches the capture."""
        fixtures = {"shipped": None, "override": OVERRIDE_FIXTURE, "complete": COMPLETE_FIXTURE}
        missing = self.root / "no-override.toml"
        for name, text in fixtures.items():
            models_path = missing
            if text is not None:
                models_path = self._write(text, f"{name}.toml")
            result = self._run("--json", models_path=models_path)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stderr, "")
            encoded = result.stdout.encode("utf-8")
            size, digest = CAPTURED_JSON[name]
            self.assertEqual(len(encoded), size, name)
            self.assertEqual(hashlib.sha256(encoded).hexdigest(), digest, name)


if __name__ == "__main__":
    unittest.main()
