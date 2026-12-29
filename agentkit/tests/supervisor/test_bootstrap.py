"""Unit tests for agentkit.supervisor.bootstrap: safe logs fd opening and record archiving."""

from __future__ import annotations

import datetime
import json
import os
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

from agentkit.supervisor import bootstrap

ROOT = Path(__file__).resolve().parents[3]


class BootstrapTest(unittest.TestCase):
    """Repository resolution, symlink-safe build/logs fd, and 7-day registry retention."""

    def setUp(self) -> None:
        """Create a temporary workspace for bootstrap tests."""
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = self.temporary.name

    def test_open_logs_descriptor_creates_and_refuses_symlinks(self) -> None:
        """open_logs_descriptor creates build/logs safely and rejects symlinked components."""
        repo = os.path.join(self.root, "repo")
        os.makedirs(repo)
        read_end, target_descriptor = os.pipe()
        os.close(read_end)
        self.addCleanup(os.close, target_descriptor)

        result = bootstrap.open_logs_descriptor(repo, target_descriptor=target_descriptor)
        self.assertEqual(result, target_descriptor)
        self.assertTrue(os.path.isdir(os.path.join(repo, "build", "logs")))

        outside = os.path.join(self.root, "outside")
        os.makedirs(outside)
        symlink_repo = os.path.join(self.root, "symlink-repo")
        os.makedirs(os.path.join(symlink_repo, "build"))
        os.symlink(outside, os.path.join(symlink_repo, "build", "logs"))
        with self.assertRaises(bootstrap.BootstrapError) as raised:
            bootstrap.open_logs_descriptor(symlink_repo, target_descriptor=target_descriptor)
        self.assertEqual(raised.exception.code, 2)
        self.assertIn("refusing unsafe directory: logs", raised.exception.message)

    def test_archive_old_records_moves_only_old_ended_runs(self) -> None:
        """Only non-running records unmodified and ended >= 7 days ago move to archive/."""
        runs_directory = os.path.join(self.root, "runs")
        os.makedirs(runs_directory)
        now = 1_800_000_000.0
        old_time = now - 8 * 86400
        old_ended = datetime.datetime.fromtimestamp(old_time, tz=datetime.UTC).strftime("%Y-%m-%dT%H:%M:%S%z")
        recent_ended = datetime.datetime.fromtimestamp(now - 86400, tz=datetime.UTC).strftime("%Y-%m-%dT%H:%M:%S%z")

        def write_run(name: str, payload: str, mtime: float) -> str:
            path = os.path.join(runs_directory, name)
            with open(path, "w", encoding="utf-8") as handle:
                handle.write(payload)
            os.utime(path, (mtime, mtime))
            return path

        write_run("OLD.run.json", json.dumps({"status": "exit 0", "ended": old_ended}), old_time)
        write_run("LIVE.run.json", json.dumps({"status": "running", "ended": old_ended}), old_time)
        write_run("SKIP.run.json", json.dumps({"status": "exit 0", "ended": old_ended}), old_time)
        write_run("RECENT.run.json", json.dumps({"status": "exit 0", "ended": recent_ended}), old_time)
        write_run("BAD.run.json", "{invalid", old_time)

        moved = bootstrap.archive_old_records(runs_directory, skip_name="SKIP.run.json", now=now)
        self.assertEqual(moved, 1)
        self.assertFalse(os.path.exists(os.path.join(runs_directory, "OLD.run.json")))
        self.assertTrue(os.path.isfile(os.path.join(runs_directory, "archive", "OLD.run.json")))
        self.assertTrue(os.path.isfile(os.path.join(runs_directory, "LIVE.run.json")))
        self.assertTrue(os.path.isfile(os.path.join(runs_directory, "SKIP.run.json")))
        self.assertTrue(os.path.isfile(os.path.join(runs_directory, "RECENT.run.json")))
        self.assertTrue(os.path.isfile(os.path.join(runs_directory, "BAD.run.json")))

        # Second collision keeps the first archived copy and writes the timestamped duplicate.
        write_run("OLD.run.json", json.dumps({"status": "exit 1", "ended": old_ended}), old_time)
        moved_again = bootstrap.archive_old_records(runs_directory, skip_name="SKIP.run.json", now=now)
        self.assertEqual(moved_again, 1)
        archived_names = sorted(os.listdir(os.path.join(runs_directory, "archive")))
        self.assertEqual(len(archived_names), 2)
        self.assertIn("OLD.run.json", archived_names)

    def test_resolve_repo_root_succeeds_in_repo_and_fails_outside(self) -> None:
        """resolve_repo_root resolves git toplevel and raises BootstrapError outside a workspace."""
        repo = os.path.join(self.root, "git-repo")
        os.makedirs(repo)
        subprocess.run(["git", "init", "-q", repo], check=True)
        script_path = str(ROOT / "bin" / "agent-run")
        previous = os.getcwd()
        try:
            os.chdir(repo)
            self.assertEqual(os.path.realpath(bootstrap.resolve_repo_root(script_path)), os.path.realpath(repo))
            outside = os.path.join(self.root, "outside-cwd")
            os.makedirs(outside)
            os.chdir(outside)
            with self.assertRaises(bootstrap.BootstrapError) as raised:
                bootstrap.resolve_repo_root(script_path)
            self.assertEqual(raised.exception.code, 2)
            self.assertIn("not inside a git repository", raised.exception.message)
        finally:
            os.chdir(previous)


if __name__ == "__main__":
    _ = time.time()
    unittest.main()
