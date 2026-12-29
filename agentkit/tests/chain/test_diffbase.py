"""Unit tests for review/quality diff base resolution."""

from __future__ import annotations

import os
import subprocess
import tempfile
import unittest

from agentkit.chain import diffbase


class DiffBaseTest(unittest.TestCase):
    """Merge-base and fallback diff base resolution."""

    def setUp(self):
        self._td = tempfile.TemporaryDirectory()
        self.addCleanup(self._td.cleanup)
        self.root = self._td.name

    def git(self, *args: str, check: bool = True) -> str:
        proc = subprocess.run(["git", "-C", self.root, *args], capture_output=True, text=True, check=check)
        return proc.stdout.strip()

    def init_repo(self):
        self.git("init", "-q", "-b", "main")
        self.git("config", "user.email", "test@example.com")
        self.git("config", "user.name", "test")
        with open(os.path.join(self.root, "base.txt"), "w", encoding="utf-8") as handle:
            handle.write("base\n")
        self.git("add", ".")
        self.git("commit", "-qm", "base")

    def test_merge_base_keeps_main_only_file_out_of_diff(self):
        self.init_repo()
        self.git("checkout", "-qb", "task")
        with open(os.path.join(self.root, "work.txt"), "w", encoding="utf-8") as handle:
            handle.write("work\n")
        self.git("add", ".")
        self.git("commit", "-qm", "work")
        self.git("checkout", "-q", "main")
        with open(os.path.join(self.root, "main-only.txt"), "w", encoding="utf-8") as handle:
            handle.write("main only\n")
        self.git("add", ".")
        self.git("commit", "-qm", "main-only")
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        self.git("checkout", "-q", "task")
        base, note = diffbase.resolve_diff_base(self.root, "main")
        self.assertEqual(note, "")
        self.assertEqual(base, self.git("merge-base", "HEAD", "origin/main"))
        diff = self.git("diff", "--no-color", "--no-ext-diff", "--no-textconv", base)
        self.assertIn("work.txt", diff)
        self.assertNotIn("main-only.txt", diff)

    def test_no_merge_base_falls_back_to_origin_and_notes_it(self):
        self.init_repo()
        self.git("update-ref", "refs/remotes/origin/main", "HEAD")
        self.git("checkout", "--orphan", "other", "-q")
        self.git("rm", "-rfq", ".")
        with open(os.path.join(self.root, "other.txt"), "w", encoding="utf-8") as handle:
            handle.write("other\n")
        self.git("add", ".")
        self.git("commit", "-qm", "other")
        base, note = diffbase.resolve_diff_base(self.root, "main")
        self.assertEqual(note, "diff base: origin/main (no merge-base)")
        self.assertEqual(base, self.git("rev-parse", "origin/main"))


if __name__ == "__main__":
    unittest.main()
