"""Unit tests for agentkit.cli.static_check."""

from __future__ import annotations

import io
import os
import stat
import subprocess
import tempfile
import unittest
from collections.abc import Iterator
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock

import pytest

from agentkit.cli import static_check


def _write_fake_tool(bin_dir: str, name: str, log_file: str, exit_code: int = 0) -> str:
    path = os.path.join(bin_dir, name)
    body = f"#!/bin/sh\nprintf '%s %s\\n' '{name}' \"$*\" >> '{log_file}'\nexit {exit_code}\n"
    with open(path, "w", encoding="utf-8") as handle:
        handle.write(body)
    os.chmod(path, os.stat(path).st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)
    return path


class StaticCheckPyrightFallbackTest(unittest.TestCase):
    _td: tempfile.TemporaryDirectory[str]
    root: str
    bin_dir: str
    calls_log: str
    py_file: str

    def setUp(self) -> None:
        self._td = tempfile.TemporaryDirectory()
        self.addCleanup(self._td.cleanup)
        self.root = os.path.join(self._td.name, "repo")
        self.bin_dir = os.path.join(self._td.name, "bin")
        self.calls_log = os.path.join(self._td.name, "calls.log")
        os.makedirs(self.root)
        os.makedirs(self.bin_dir)
        self.py_file = os.path.join(self.root, "a.py")
        with open(self.py_file, "w", encoding="utf-8") as handle:
            handle.write("x = 1\n")

    def _run_main(
        self,
        *,
        require: bool,
        spec: str = "",
        argv: list[str] | None = None,
        env_extra: dict[str, str] | None = None,
    ) -> tuple[int, str, str]:
        values: dict[str, object] = {
            "repo.static": spec,
            "repo.base_branch": "main",
            "static.require": require,
        }
        env = {k: v for k, v in os.environ.items() if k != "AGENT_STATIC_REQUIRE"}
        env["PATH"] = self.bin_dir
        if env_extra:
            env.update(env_extra)
        out, err = io.StringIO(), io.StringIO()
        with (
            mock.patch.dict(os.environ, env, clear=True),
            mock.patch.object(static_check.cfg, "resolve_root", return_value=(self.root, "repo")),
            mock.patch.object(static_check.cfg, "load", return_value=values),
            redirect_stdout(out),
            redirect_stderr(err),
        ):
            rc = static_check.main(argv if argv is not None else ["--files", self.py_file])
        return rc, out.getvalue(), err.getvalue()

    def test_pyright_only_on_path_runs_pyright_and_passes_require(self) -> None:
        _write_fake_tool(self.bin_dir, "ruff", self.calls_log)
        _write_fake_tool(self.bin_dir, "pyright", self.calls_log)

        rc, out, err = self._run_main(require=True)

        self.assertEqual(rc, 0, f"stdout={out!r} stderr={err!r}")
        self.assertIn("static: pyright PASS", out)
        self.assertNotIn("basedpyright", out)
        self.assertEqual(err, "")
        with open(self.calls_log, encoding="utf-8") as handle:
            calls = handle.read()
        self.assertIn("pyright ", calls)
        self.assertIn("a.py", calls)

    def test_pyright_only_on_path_reports_failure(self) -> None:
        _write_fake_tool(self.bin_dir, "pyright", self.calls_log, exit_code=1)

        rc, out, _err = self._run_main(require=False)

        self.assertEqual(rc, 1)
        self.assertIn("static: pyright FAIL", out)
        self.assertNotIn("basedpyright", out)

    def test_basedpyright_preferred_when_both_on_path(self) -> None:
        _write_fake_tool(self.bin_dir, "ruff", self.calls_log)
        _write_fake_tool(self.bin_dir, "basedpyright", self.calls_log)
        _write_fake_tool(self.bin_dir, "pyright", self.calls_log)

        rc, out, err = self._run_main(require=True)

        self.assertEqual(rc, 0, f"stdout={out!r} stderr={err!r}")
        self.assertIn("static: basedpyright PASS", out)
        self.assertNotIn("static: pyright ", out)

    def test_explicit_basedpyright_does_not_fall_back_to_pyright(self) -> None:
        _write_fake_tool(self.bin_dir, "pyright", self.calls_log)

        rc, out, err = self._run_main(require=True, spec="python=basedpyright")

        self.assertEqual(rc, 3)
        self.assertIn("static: basedpyright skipped (not installed)", out)
        self.assertIn("basedpyright", err)

    def test_require_flag_missing_tool_exits_nonzero(self) -> None:
        sh_file = os.path.join(self.root, "a.sh")
        with open(sh_file, "w", encoding="utf-8") as handle:
            handle.write("echo hi\n")
        with open(os.path.join(self.root, "pyproject.toml"), "w", encoding="utf-8") as handle:
            handle.write("[tool.importlinter]\n")
        for tool in ("ruff", "basedpyright", "shellcheck", "shfmt"):
            _write_fake_tool(self.bin_dir, tool, self.calls_log)

        with mock.patch.object(static_check, "changed_files", return_value=["a.py", "a.sh"]):
            rc, out, err = self._run_main(require=False, argv=["--full", "--require"])

        self.assertEqual(rc, 3, f"stdout={out!r} stderr={err!r}")
        self.assertIn("static: lint-imports skipped (not installed)", out)
        self.assertIn("lint-imports", err)

    def test_require_env_missing_tool_exits_nonzero(self) -> None:
        _write_fake_tool(self.bin_dir, "ruff", self.calls_log)

        rc, out, err = self._run_main(require=False, env_extra={"AGENT_STATIC_REQUIRE": "1"})

        self.assertEqual(rc, 3, f"stdout={out!r} stderr={err!r}")
        self.assertIn("static: basedpyright skipped (not installed)", out)
        self.assertIn("basedpyright", err)

    def test_default_without_require_skips_missing_tool(self) -> None:
        _write_fake_tool(self.bin_dir, "ruff", self.calls_log)

        rc, out, err = self._run_main(require=False)

        self.assertEqual(rc, 0, f"stdout={out!r} stderr={err!r}")
        self.assertIn("static: basedpyright skipped (not installed)", out)
        self.assertEqual(err, "")


if __name__ == "__main__":
    unittest.main()


@pytest.fixture
def gate_repo() -> Iterator[Path]:
    """Create a temporary repository with legacy code on main."""
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory) / "repo"
        (root / "lib").mkdir(parents=True)
        _git(root, "init", "-q", "-b", "main")
        _git(root, "config", "user.email", "t@t")
        _git(root, "config", "user.name", "t")
        (root / "legacy.py").write_text(
            '"""Legacy module."""\n\n\ndef legacy_function():\n    return 1\n', encoding="utf-8"
        )
        (root / "lib" / "legacy.sh").write_text(
            "#!/usr/bin/env bash\n# Old function.\nlegacy_function() {\n    echo legacy\n}\n", encoding="utf-8"
        )
        _git(root, "add", "-A")
        _git(root, "commit", "-qm", "base")
        _git(root, "checkout", "-qb", "work")
        yield root


def _git(root: Path, *args: str) -> None:
    subprocess.run(["git", "-C", str(root), *args], check=True, capture_output=True)


def _run_gate(root: Path) -> tuple[int, str]:
    values: dict[str, object] = {
        "repo.static": "ts=",
        "repo.base_branch": "main",
        "static.require": False,
        "static.readability": True,
    }
    output_stream, error_stream = io.StringIO(), io.StringIO()
    with (
        mock.patch.object(static_check.cfg, "resolve_root", return_value=(str(root), "repo")),
        mock.patch.object(static_check.cfg, "load", return_value=values),
        redirect_stdout(output_stream),
        redirect_stderr(error_stream),
    ):
        code = static_check.main(["--base", "main"])
    return code, output_stream.getvalue() + error_stream.getvalue()


def test_public_function_needs_docstring(gate_repo: Path) -> None:
    """Test that the readability gate handles this case."""
    path = gate_repo / "added.py"
    path.write_text('"""Added module."""\n\ndef added_function():\n    return 1\n', encoding="utf-8")
    code, output = _run_gate(gate_repo)
    assert code == 1
    assert "added.py:3 D103" in output
    path.write_text(
        '"""Added module."""\n\ndef added_function():\n    """Return one."""\n    return 1\n', encoding="utf-8"
    )
    code, output = _run_gate(gate_repo)
    assert code == 0
    assert "static: readability PASS" in output


def test_public_method_needs_docstring(gate_repo: Path) -> None:
    """Test that the readability gate handles this case."""
    path = gate_repo / "methods.py"
    path.write_text(
        '"""Methods module."""\n\n\nclass Helper:\n    """Helper class."""\n\n'
        "    def compute(self):\n        return 1\n",
        encoding="utf-8",
    )
    code, output = _run_gate(gate_repo)
    assert code == 1
    assert "methods.py:7 D102" in output
    path.write_text(
        '"""Methods module."""\n\n\nclass Helper:\n    """Helper class."""\n\n'
        '    def compute(self):\n        """Compute one."""\n        return 1\n',
        encoding="utf-8",
    )
    code, output = _run_gate(gate_repo)
    assert code == 0
    assert "static: readability PASS" in output


def test_public_function_parameters_documented_in_args(gate_repo: Path) -> None:
    """Test that the readability gate handles this case."""
    path = gate_repo / "parameterized.py"
    path.write_text(
        '"""Parameterized module."""\n\n\ndef compute(value, *extra, **options):\n'
        '    """Compute a value.\n\n    Args:\n        value: Input value.\n    """\n    return value\n',
        encoding="utf-8",
    )
    code, output = _run_gate(gate_repo)
    assert code == 1
    assert "parameterized.py:4 D417" in output
    assert "'extra'" in output
    assert "'options'" in output
    path.write_text(
        '"""Parameterized module."""\n\n\ndef compute(value, *extra, **options):\n'
        '    """Compute a value.\n\n    Args:\n        value: Input value.\n'
        '        *extra: Extra values.\n        **options: Named options.\n    """\n    return value\n',
        encoding="utf-8",
    )
    code, output = _run_gate(gate_repo)
    assert code == 0
    assert "static: readability PASS" in output


def test_private_function_docstring_required_from_ten_body_lines(gate_repo: Path) -> None:
    """Test that the readability gate handles this case."""
    path = gate_repo / "private.py"
    nine_lines = (
        '"""Private module."""\n\n\ndef _helper():\n'
        + "".join(f"    value_{index} = {index}\n" for index in range(8))
        + "    return value_0\n"
    )
    path.write_text(nine_lines, encoding="utf-8")
    code, output = _run_gate(gate_repo)
    assert code == 0
    assert "static: readability PASS" in output
    ten_lines = (
        '"""Private module."""\n\n\ndef _helper():\n'
        + "".join(f"    value_{index} = {index}\n" for index in range(9))
        + "    return value_0\n"
    )
    path.write_text(ten_lines, encoding="utf-8")
    code, output = _run_gate(gate_repo)
    assert code == 1
    assert "private.py:4 D103" in output
    assert "non-public function" in output


def test_shell_function_positional_parameters_need_arguments_header(gate_repo: Path) -> None:
    """Test that the readability gate handles this case."""
    path = gate_repo / "lib" / "message.sh"
    path.write_text('#!/usr/bin/env bash\n# Print message.\nshow_message() {\n    echo "$1"\n}\n', encoding="utf-8")
    code, output = _run_gate(gate_repo)
    assert code == 1
    assert "lib/message.sh:3 missing-arguments-comment" in output
    path.write_text(
        "#!/usr/bin/env bash\n# Print message.\n# Arguments:\n"
        '#   $1 = message text\nshow_message() {\n    echo "$1"\n}\n',
        encoding="utf-8",
    )
    code, output = _run_gate(gate_repo)
    assert code == 0
    assert "static: readability PASS" in output
    path.write_text(
        '#!/usr/bin/env bash\n# Shift values.\nshift_values() {\n    shift\n    echo "$@"\n}\n', encoding="utf-8"
    )
    code, output = _run_gate(gate_repo)
    assert code == 1
    assert "lib/message.sh:3 missing-arguments-comment" in output
    # $0 is the script name, not a function parameter, so it needs no Arguments header.
    path.write_text(
        '#!/usr/bin/env bash\n# Print usage.\nshow_usage() {\n    echo "usage: $0 ${0##*/}"\n}\n', encoding="utf-8"
    )
    code, output = _run_gate(gate_repo)
    assert code == 0
    assert "static: readability PASS" in output


def test_shell_arguments_header_only_required_in_bin_and_lib(gate_repo: Path) -> None:
    """Test that the readability gate handles this case."""
    (gate_repo / "test").mkdir()
    path = gate_repo / "test" / "message.sh"
    path.write_text('#!/usr/bin/env bash\n# Print message.\nshow_message() {\n    echo "$1"\n}\n', encoding="utf-8")
    code, output = _run_gate(gate_repo)
    assert code == 0
    assert "static: readability PASS" in output


def test_untouched_undocumented_function_is_ignored(gate_repo: Path) -> None:
    """Test that the readability gate handles this case."""
    (gate_repo / "added.py").write_text(
        '"""Added module."""\n\n\ndef added_function():\n    """Return two."""\n    return 2\n', encoding="utf-8"
    )
    code, output = _run_gate(gate_repo)
    assert code == 0
    assert "static: readability PASS" in output
    assert "legacy.py:" not in output
    assert "lib/legacy.sh:" not in output


def test_changed_body_of_undocumented_function_is_checked(gate_repo: Path) -> None:
    """Test that the readability gate handles this case."""
    path = gate_repo / "legacy.py"
    path.write_text(
        '"""Legacy module."""\n\n\ndef legacy_function():\n    value = 1\n    return value\n', encoding="utf-8"
    )
    code, output = _run_gate(gate_repo)
    assert code == 1
    assert "legacy.py:4 D103" in output


def test_test_functions_do_not_need_docstrings(gate_repo: Path) -> None:
    """Test that the readability gate handles this case."""
    path = gate_repo / "test_added.py"
    path.write_text('"""Added tests."""\n\n\ndef test_something():\n    return 1\n', encoding="utf-8")
    code, output = _run_gate(gate_repo)
    assert code == 0
    assert "static: readability PASS" in output
    test_path = gate_repo / "agentkit" / "tests"
    test_path.mkdir(parents=True)
    (test_path / "helper.py").write_text(
        '"""Test helpers."""\n\n\ndef helper_function():\n    return 1\n', encoding="utf-8"
    )
    code, output = _run_gate(gate_repo)
    assert code == 0
    assert "static: readability PASS" in output
