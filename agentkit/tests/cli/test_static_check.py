"""Unit tests for agentkit.cli.static_check."""

from __future__ import annotations

import io
import os
import stat
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from unittest import mock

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
