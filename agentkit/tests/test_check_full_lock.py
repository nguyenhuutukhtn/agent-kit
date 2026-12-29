"""Regression tests for agent-task check host-lock behavior and check records."""

from __future__ import annotations

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

from agentkit.tests.conftest import INSTALL_ENV_VARS

ROOT = Path(__file__).resolve().parents[2]


class CheckFullLockRegressionTest(unittest.TestCase):
    """Consumer regression: agent-task check keeps whole-run locks for plain checks and records test/all.sh passes."""

    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.scratch = Path(temporary.name)
        home = self.scratch / "home"
        home.mkdir()
        self.repo = self.scratch / "repo"
        self.repo.mkdir()
        self.all_marker = self.scratch / "all-held"
        self.plain_marker = self.scratch / "plain-held"
        self.environment = dict(
            os.environ,
            PATH=f"{ROOT / 'bin'}:{os.environ.get('PATH', '')}",
            HOME=str(home),
            AGENT_RUNS_DIR=str(self.scratch / "runs"),
            AGENT_NOTIFY="0",
            AGENT_KIT_JAIL="off",
            MARKER_ALL=str(self.all_marker),
            MARKER_PLAIN=str(self.plain_marker),
        )
        lock_env = (
            "AGENT_HOSTLOCK_HELD",
            "AGENT_HOSTLOCK_STATUS",
            "AGENT_HOSTLOCK_MAX_WAIT",
            "AGENT_HOSTLOCK_PARENT",
        )
        for name in (*lock_env, *INSTALL_ENV_VARS):
            self.environment.pop(name, None)
        self.git("init", "-q", "-b", "main")
        self.git("config", "user.email", "test@example.com")
        self.git("config", "user.name", "Test")
        origin = self.scratch / "origin.git"
        subprocess.run(["git", "init", "-q", "--bare", str(origin)], check=True, capture_output=True)
        self.write("file.txt", "initial\n")
        self.write("docs/STATUS.md", "status\n")
        self.write(".gitignore", "build/\n")
        self.write(
            ".agent-kit.toml",
            '[repo]\nforge = "github"\nbase_branch = "main"\ncheck = "bash test/all.sh"\n\n'
            '[pm]\npm_dir = "docs"\nbriefs_dir = "docs/tasks"\nattribution = "none"\n',
        )
        self.write(
            "test/all.sh",
            '#!/usr/bin/env bash\nprintf \'%s\\n\' "${AGENT_HOSTLOCK_HELD-unset}" > "$MARKER_ALL"\n',
        )
        self.write(
            "test/plain.sh",
            '#!/usr/bin/env bash\nprintf \'%s\\n\' "${AGENT_HOSTLOCK_HELD-unset}" > "$MARKER_PLAIN"\n',
        )
        self.git("add", "-A")
        self.git("commit", "-qm", "initial")
        self.git("remote", "add", "origin", str(origin))
        self.git("push", "-q", "-u", "origin", "main")
        self.write("docs/tasks/T1.md", "# T1 — Yield test\n\n## Goal\nG\n\n## Acceptance\nA\n")
        self.command(["agent-task", "start", "T1"])
        self.write("file.txt", "work\n")
        self.git("commit", "-qam", "work")

    def command(self, arguments: list[str]) -> subprocess.CompletedProcess[str]:
        """Run an agent-kit command in the fixture repository.

        Args:
            arguments: command and arguments to execute.

        Returns:
            Completed process with captured text output.
        """
        return subprocess.run(
            arguments,
            cwd=self.repo,
            env=self.environment,
            text=True,
            capture_output=True,
        )

    def git(self, *arguments: str) -> None:
        """Run git in the fixture repository.

        Args:
            *arguments: git arguments.
        """
        subprocess.run(["git", *arguments], cwd=self.repo, check=True, capture_output=True, text=True)

    def write(self, relative: str, text: str) -> None:
        """Write a fixture file relative to the repository.

        Args:
            relative: path inside the fixture repository.
            text: file contents.
        """
        target = self.repo / relative
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text, encoding="utf-8")

    def test_full_check_keeps_records_and_plain_check_keeps_whole_run_lock(self) -> None:
        first = self.command(["agent-task", "check", "T1"])
        self.assertEqual(first.returncode, 0, first.stderr)
        self.assertIn("CHECK PASS T1", first.stdout)
        self.assertEqual(self.all_marker.read_text(encoding="utf-8").strip(), "unset")
        reused = self.command(["agent-task", "check", "T1"])
        self.assertEqual(reused.returncode, 0, reused.stderr)
        self.assertIn("check reused (", reused.stdout)
        self.write(
            ".agent-kit.toml",
            '[repo]\nforge = "github"\nbase_branch = "main"\ncheck = "bash test/plain.sh"\n\n'
            '[pm]\npm_dir = "docs"\nbriefs_dir = "docs/tasks"\nattribution = "none"\n',
        )
        self.git("add", ".agent-kit.toml")
        self.git("commit", "-qm", "plain check")
        plain = self.command(["agent-task", "check", "T1", "--force"])
        self.assertEqual(plain.returncode, 0, plain.stderr)
        self.assertIn("CHECK PASS T1", plain.stdout)
        self.assertIn("heavy@", self.plain_marker.read_text(encoding="utf-8"))
