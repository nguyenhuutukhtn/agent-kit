"""Unit tests for the lib/config.py key schema, forward compatibility, and standalone loading."""

from __future__ import annotations

import ast
import importlib.util
import os
import re
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Any, cast

REPO_ROOT = Path(__file__).resolve().parents[3]
CONFIG_PATH = REPO_ROOT / "lib" / "config.py"
DOCS_PATH = REPO_ROOT / "docs" / "config.md"

EXPECTED_DEFAULT_DUMP = (
    "repo.forge = github\n"
    "repo.forge_host = \n"
    "repo.base_branch = main\n"
    "repo.branch_prefix = task/\n"
    "repo.check = \n"
    "repo.typecheck = \n"
    "repo.known_reds = docs/known-reds.md\n"
    "repo.code_delta = \n"
    "repo.regen_paths = []\n"
    "repo.check_ignore_paths = []\n"
    "repo.static = \n"
    "static.require = False\n"
    "static.readability = False\n"
    "pm.pm_dir = {root}/docs\n"
    "pm.status_keep_days = 5\n"
    "pm.max_workers = 0\n"
    "pm.briefs_dir = {root}/docs/tasks\n"
    "pm.attribution = default\n"
    "pr.body = short\n"
    "agents.allowed = ['codex', 'deepseek', 'qwen', 'claude']\n"
    "sandbox.net_checks = []\n"
    "sandbox.loopback_modes = []\n"
    "sandbox.mise_dir = .\n"
    "sandbox.jail = auto\n"
    "sandbox.jail_rw = []\n"
    "sandbox.jail_hide = []\n"
    "review.post = inline\n"
    "review.label = AI review\n"
    "review.target_minutes = 10\n"
    "review.cap_minutes = 0\n"
    "review.shell = True\n"
    "chain.max_fix_rounds = 1\n"
    "chain.fix_scope = in-scope\n"
    "chain.catch_up = auto\n"
    "verify.max_suites = 4\n"
    "verify.parallel = 3\n"
    "verify.retry_max_minutes = 3\n"
    "verify.lock_wait_minutes = 60\n"
    "chain.diverge_growth_pct = 30\n"
    "chain.mass_edit_limit = 5\n"
    "quality.enabled = False\n"
    "quality.diff_lines = 1000\n"
    "quality.max_file_lines = 800\n"
    "quality.max_function_lines = 120\n"
    "quality.max_growth_lines = 100\n"
    "quality.max_growth_percent = 5\n"
    "quality.duplicate_lines = 8\n"
    "quality.literal_count = 5\n"
    "quality.exclude_paths = ['build/*', 'docs/STATUS.md', 'docs/token_log.md', 'docs/scorecard.jsonl', '"
    "docs/HISTORY.md', 'docs/tasks/*', 'docs/reports/*', 'test/fixtures/*', '**/fixtures/*', '**/__snapsh"
    "ots__/*', '**/package-lock.json', '**/pnpm-lock.yaml', '**/yarn.lock', '*.min.js', '*.min.css', '*.s"
    "nap', '*.lock']\n"
    "quality.checklist = \n"
    "caps.token_hard = False\n"
    "hostlock.selftest = False\n"
    "notify.os = True\n"
    "notify.sound = True\n"
    "workspace.repos = []\n"
    "workspace.worktrees_dir = wt\n"
    "workspace.setup = \n"
    "agy.allow = []\n"
    "providers.allowed = []\n"
    "providers.down_minutes = 15\n"
    "tracker.kind = \n"
    "tracker.post = False\n"
    "tracker.retest_transition = \n"
    "tracker.deploy_check = \n"
    "tracker.deploy_env = \n"
    "public.guard = False\n"
)


def _load_config_module() -> Any:
    """Load lib/config.py as an isolated module."""
    spec = importlib.util.spec_from_file_location("agentkit_config_schema_test", CONFIG_PATH)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _docs_key_rows(text: str) -> set[str]:
    """Return key names from the docs/config.md key table."""
    rows: set[str] = set()
    for line in text.splitlines():
        match = re.match(r"^\| ([a-z][a-z0-9_-]*\.[a-z0-9_-]+) \|", line)
        if match is not None:
            rows.add(match.group(1))
    return rows


def _key_doc_problems(keys: set[str], text: str) -> list[str]:
    """Describe declared keys missing a doc row and rows naming undeclared keys."""
    rows = _docs_key_rows(text)
    missing = sorted(keys - rows)
    extra = sorted(rows - keys)
    return [f"missing row: {key}" for key in missing] + [f"undeclared row: {key}" for key in extra]


class ConfigSchemaTest(unittest.TestCase):
    """Checks the declarative key table, docs table, forward compatibility and CLI snapshots."""

    def setUp(self) -> None:
        """Create a throwaway git repository with a config path."""
        self._temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self._temporary.cleanup)
        self.root = os.path.realpath(self._temporary.name)
        subprocess.run(["git", "init", "-q", self.root], check=True)
        self.config_path = os.path.join(self.root, ".agent-kit.toml")

    def _write_config(self, text: str) -> None:
        with open(self.config_path, "w", encoding="utf-8") as handle:
            handle.write(text)

    def _run(self, *args: str, script: Path = CONFIG_PATH) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, str(script), *args],
            cwd=self.root,
            capture_output=True,
            text=True,
            check=False,
        )

    def test_key_table_declares_types_defaults_and_values(self) -> None:
        """Every key has one of the five types, a default and enum/range values."""
        module = _load_config_module()
        keys = cast(dict[str, tuple[Any, ...]], module.KEYS)
        defaults = cast(dict[str, Any], module.DEFAULTS)
        self.assertEqual(list(keys), list(defaults))
        for key, spec in keys.items():
            self.assertIn(spec[0], {"str", "int", "bool", "array", "enum"}, key)
            self.assertEqual(defaults[key], spec[1], key)
            if spec[0] == "enum":
                self.assertIn(spec[1], spec[2], key)
            if spec[0] == "int":
                low, high, message = spec[2], spec[3], spec[4]
                self.assertIsInstance(message, str, key)
                self.assertGreaterEqual(spec[1], low, key)
                if high is not None:
                    self.assertLessEqual(spec[1], high, key)

    def test_each_key_is_declared_once_in_source(self) -> None:
        """The KEYS dict literal has no duplicate key entries."""
        tree = ast.parse(CONFIG_PATH.read_text(encoding="utf-8"))
        found: list[str] = []
        for node in ast.walk(tree):
            if (
                isinstance(node, ast.Assign)
                and len(node.targets) == 1
                and isinstance(node.targets[0], ast.Name)
                and node.targets[0].id == "KEYS"
                and isinstance(node.value, ast.Dict)
            ):
                for item in node.value.keys:
                    if isinstance(item, ast.Constant) and isinstance(item.value, str):
                        found.append(item.value)
        self.assertEqual(len(found), len(set(found)), "duplicate key in KEYS")

    def test_docs_table_matches_declared_keys(self) -> None:
        """Every declared key has a docs/config.md row and every row names a declared key."""
        module = _load_config_module()
        keys = set(cast(dict[str, Any], module.KEYS))
        text = DOCS_PATH.read_text(encoding="utf-8")
        self.assertEqual(_key_doc_problems(keys, text), [])
        rows = "| a.b | x | y |\n"
        self.assertEqual(_key_doc_problems({"a.b"}, rows), [])
        self.assertIn("missing row: a.c", _key_doc_problems({"a.b", "a.c"}, rows))
        self.assertIn("undeclared row: a.d", _key_doc_problems({"a.b"}, rows + "| a.d | x | y |\n"))

    def test_unknown_key_is_ignored_with_one_warning(self) -> None:
        """An unknown config key warns once, ignores its value and leaves stdout and exit code unchanged."""
        self._write_config('[pm]\nmax_workers = 3\nbogus_key = "nope"\n')
        value_with = self._run("pm.max_workers")
        dump_with = self._run("--dump")
        warning = f"config: {self.config_path}:3: unknown key pm.bogus_key (ignored; newer agent-kit?)\n"
        self.assertEqual((value_with.returncode, value_with.stdout, value_with.stderr), (0, "3\n", warning))
        self.assertEqual(dump_with.returncode, 0)
        self.assertEqual(dump_with.stderr, warning)
        self._write_config("[pm]\nmax_workers = 3\n")
        value_clean = self._run("pm.max_workers")
        dump_clean = self._run("--dump")
        self.assertEqual((value_clean.returncode, value_clean.stdout, value_clean.stderr), (0, "3\n", ""))
        self.assertEqual(dump_clean.stdout, dump_with.stdout)

    def test_unknown_section_warns_once_and_ignores_its_keys(self) -> None:
        """An unknown section header warns once; its keys are ignored silently."""
        self._write_config('[future]\nthing = "x"\n[pm]\nmax_workers = 2\n')
        result = self._run("pm.max_workers")
        warning = f"config: {self.config_path}:1: unknown section future (ignored; newer agent-kit?)\n"
        self.assertEqual((result.returncode, result.stdout, result.stderr), (0, "2\n", warning))

    def test_strict_check_rejects_unknown_key_and_section(self) -> None:
        """--check hard-fails on unknown keys and sections, while known-key type errors stay hard errors."""
        self._write_config('[pm]\nbogus_key = "nope"\n')
        check = self._run("--check")
        self.assertEqual(check.returncode, 2)
        self.assertEqual(check.stdout, "")
        self.assertIn(f"{self.config_path}:2: unknown key pm.bogus_key", check.stderr)
        self._write_config('[future]\nthing = "x"\n')
        section_check = self._run("--check")
        self.assertEqual(section_check.returncode, 2)
        self.assertIn(f"{self.config_path}:1: unknown section future", section_check.stderr)
        self._write_config('[pm]\nmax_workers = "bad"\n')
        bad_value = self._run("pm.max_workers")
        self.assertEqual(bad_value.returncode, 2)
        self.assertIn("pm.max_workers: expected an integer >= 0", bad_value.stderr)

    def test_config_and_models_have_no_module_import_cycle(self) -> None:
        """Importing either module first works and neither pulls the other at module level."""
        for order in ("models, config", "config, models"):
            code = f"import sys; sys.path.insert(0, 'lib'); import {order}"
            result = subprocess.run(
                [sys.executable, "-c", code], cwd=REPO_ROOT, capture_output=True, text=True, check=False
            )
            self.assertEqual(result.returncode, 0, f"{order}: {result.stderr}")
        for module_name, other_name in (("models", "config"), ("config", "models")):
            code = f"import sys; sys.path.insert(0, 'lib'); import {module_name}; print('{other_name}' in sys.modules)"
            result = subprocess.run(
                [sys.executable, "-c", code], cwd=REPO_ROOT, capture_output=True, text=True, check=False
            )
            self.assertEqual(result.stdout.strip(), "False", module_name)

    def test_copied_config_runs_alone(self) -> None:
        """A copied lib/config.py works without lib/models.py or the agentkit package nearby."""
        self._write_config("[pm]\nmax_workers = 4\n")
        with tempfile.TemporaryDirectory() as directory:
            copy = Path(directory) / "config.py"
            copy.write_bytes(CONFIG_PATH.read_bytes())
            result = self._run("pm.max_workers", script=copy)
        self.assertEqual((result.returncode, result.stdout, result.stderr), (0, "4\n", ""))

    def test_max_fix_rounds_and_fix_scope_validation(self) -> None:
        """chain.max_fix_rounds accepts 1..3 and rejects 4; chain.fix_scope accepts block and in-scope."""
        self._write_config("[chain]\nmax_fix_rounds = 3\n")
        accepted = self._run("chain.max_fix_rounds")
        self.assertEqual((accepted.returncode, accepted.stdout, accepted.stderr), (0, "3\n", ""))

        self._write_config("[chain]\nmax_fix_rounds = 4\n")
        rejected = self._run("chain.max_fix_rounds")
        self.assertEqual(rejected.returncode, 2)
        self.assertIn("chain.max_fix_rounds: expected 1..3", rejected.stderr)

        self._write_config("")
        default_scope = self._run("chain.fix_scope")
        self.assertEqual((default_scope.returncode, default_scope.stdout, default_scope.stderr), (0, "in-scope\n", ""))

        self._write_config('[chain]\nfix_scope = "block"\n')
        block_scope = self._run("chain.fix_scope")
        self.assertEqual((block_scope.returncode, block_scope.stdout, block_scope.stderr), (0, "block\n", ""))

        self._write_config('[chain]\nfix_scope = "all"\n')
        bad_scope = self._run("chain.fix_scope")
        self.assertEqual(bad_scope.returncode, 2)
        self.assertIn("chain.fix_scope: expected one of block, in-scope", bad_scope.stderr)

    def test_dump_snapshot_for_defaults_and_repo_config(self) -> None:
        """--dump output matches the captured snapshots byte for byte."""
        default_dump = self._run("--dump")
        self.assertEqual(default_dump.returncode, 0, default_dump.stderr)
        self.assertEqual(default_dump.stdout, EXPECTED_DEFAULT_DUMP.replace("{root}", self.root))
        expected_repo = EXPECTED_DEFAULT_DUMP.replace("{root}", str(REPO_ROOT))
        for old, new in (
            ("public.guard = False\n", "public.guard = True\n"),
            ("repo.check = \n", "repo.check = bash test/all.sh\n"),
            (
                "repo.check_ignore_paths = []\n",
                "repo.check_ignore_paths = ['docs/STATUS.md', 'docs/token_log.md', 'docs/scorecard.jsonl', "
                "'docs/HISTORY.md', 'docs/tasks/*', 'docs/reports/*']\n",
            ),
            ("static.readability = False\n", "static.readability = True\n"),
            (
                "agents.allowed = ['codex', 'deepseek', 'qwen', 'claude']\n",
                "agents.allowed = ['codex', 'deepseek', 'glm', 'qwen', 'agy', 'claude', 'opencode']\n",
            ),
            ("pm.max_workers = 0\n", "pm.max_workers = 2\n"),
            ("chain.max_fix_rounds = 1\n", "chain.max_fix_rounds = 3\n"),
            ("quality.enabled = False\n", "quality.enabled = True\n"),
            ("hostlock.selftest = False\n", "hostlock.selftest = True\n"),
        ):
            expected_repo = expected_repo.replace(old, new)
        repo_result = subprocess.run(
            [sys.executable, str(CONFIG_PATH), "--dump"],
            cwd=REPO_ROOT,
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(repo_result.returncode, 0, repo_result.stderr)
        self.assertEqual(repo_result.stdout, expected_repo)

    def test_check_ignore_paths_default_validation_and_array(self) -> None:
        """repo.check_ignore_paths defaults to empty, rejects non-array, and prints array items."""
        default = self._run("repo.check_ignore_paths")
        self.assertEqual((default.returncode, default.stdout), (0, ""))
        self._write_config('[repo]\ncheck_ignore_paths = "docs/STATUS.md"\n')
        bad = self._run("repo.check_ignore_paths")
        self.assertEqual(bad.returncode, 2)
        self._write_config('[repo]\ncheck_ignore_paths = ["docs/STATUS.md", "docs/tasks/*"]\n')
        good = self._run("repo.check_ignore_paths")
        self.assertEqual((good.returncode, good.stdout), (0, "docs/STATUS.md\ndocs/tasks/*\n"))

    def test_max_workers_range_and_type(self) -> None:
        """pm.max_workers defaults to 0, accepts integers >= 0, and rejects strings."""
        self.assertEqual(self._run("pm.max_workers").stdout.strip(), "0")
        for value in ("2", "0", "3"):
            self._write_config(f"[pm]\nmax_workers = {value}\n")
            result = self._run("pm.max_workers")
            self.assertEqual((result.returncode, result.stdout.strip()), (0, value))
        self._write_config('[pm]\nmax_workers = "two"\n')
        self.assertEqual(self._run("pm.max_workers").returncode, 2)

    def test_invalid_enum_and_unknown_cli_key_exit_2(self) -> None:
        """Invalid enum values and unknown queried keys exit 2 and name the key."""
        self._write_config('[review]\npost = "loud"\n')
        invalid = self._run("review.post")
        self.assertEqual(invalid.returncode, 2)
        self.assertIn("review.post", invalid.stderr)
        os.unlink(self.config_path)
        unknown = self._run("repo.foo")
        self.assertEqual(unknown.returncode, 2)
        self.assertIn("repo.foo", unknown.stderr)

    def test_unescaped_interior_quotes_rejected(self) -> None:
        """Unescaped interior quotes in string and array values exit 2 naming the key."""
        self._write_config('[repo]\nbase_branch = "main" "develop"\n')
        string_result = self._run("repo.base_branch")
        self.assertEqual(string_result.returncode, 2)
        self.assertIn("base_branch", string_result.stderr)
        self._write_config('[agents]\nallowed = ["codex" "claude"]\n')
        array_result = self._run("agents.allowed")
        self.assertEqual(array_result.returncode, 2)
        self.assertIn("allowed", array_result.stderr)

    def test_pr_body_enum_values(self) -> None:
        """pr.body defaults to short, accepts full, and rejects invalid enum values."""
        self.assertEqual(self._run("pr.body").stdout.strip(), "short")
        self._write_config('[pr]\nbody = "full"\n')
        self.assertEqual(self._run("pr.body").stdout.strip(), "full")
        self._write_config('[pr]\nbody = "verbose"\n')
        bad = self._run("pr.body")
        self.assertEqual(bad.returncode, 2)
        self.assertIn("pr.body", bad.stderr)


if __name__ == "__main__":
    unittest.main()
