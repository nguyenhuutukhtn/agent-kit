"""Unit tests for agentkit.chain.check_reuse clean-merge decision helpers."""

from __future__ import annotations

import io
import unittest
from unittest import mock

from agentkit.chain import check_reuse


class CheckReusePolicyTest(unittest.TestCase):
    """Pure clean-merge check reuse conditions (a) and (b)."""

    def test_clean_merge_accepts_disjoint_changed_paths(self) -> None:
        self.assertEqual(check_reuse.merge_tree_error(0, "abc123", "abc123"), "")
        self.assertEqual(check_reuse.shared_paths_error(["file.txt", "task.py"], ["other.txt", "main.py"]), "")

    def test_clean_merge_rejects_non_pure_auto_merge(self) -> None:
        self.assertEqual(
            check_reuse.merge_tree_error(1, "", "headtree123456"),
            "clean-merge reuse: no (a: git merge-tree exited 1)",
        )
        self.assertEqual(
            check_reuse.merge_tree_error(0, "111111111111aaaa", "222222222222bbbb"),
            "clean-merge reuse: no (a: merge-tree 111111111111 differs from HEAD tree 222222222222)",
        )

    def test_clean_merge_rejects_shared_changed_path(self) -> None:
        error = check_reuse.shared_paths_error(["file.txt", "only-task.txt"], ["file.txt", "other.txt"])
        self.assertEqual(error, "clean-merge reuse: no (b: paths changed on both sides: file.txt)")

    def test_shared_paths_cli_wiring(self) -> None:
        stdout = io.StringIO()
        with (
            mock.patch.object(check_reuse.sys, "stdin", io.StringIO("file.txt\0file.txt")),
            mock.patch.object(check_reuse.sys, "stdout", stdout),
        ):
            code = check_reuse.main(["shared-paths"])
        self.assertEqual(code, 1)
        self.assertEqual(stdout.getvalue(), "clean-merge reuse: no (b: paths changed on both sides: file.txt)\n")


if __name__ == "__main__":
    unittest.main()
