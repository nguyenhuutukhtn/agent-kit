"""Unit tests for agentkit.chain.check_reuse clean-merge decision helpers."""

from __future__ import annotations

import io
import unittest
from unittest import mock

from agentkit.chain import check_reuse


class CheckReusePolicyTest(unittest.TestCase):
    """Pure clean-merge check reuse conditions (a), (b) and (c)."""

    def test_clean_merge_accepts_disjoint_paths_and_suites(self) -> None:
        self.assertEqual(check_reuse.merge_tree_error(0, "abc123", "abc123"), "")
        self.assertEqual(check_reuse.shared_paths_error(["file.txt", "task.py"], ["other.txt", "main.py"]), "")
        task_select = "SELECT 2/6 suites (base 1234567): static-full suite-file\n"
        main_select = "SELECT 2/6 suites (base 1234567): static-full suite-other\n"
        self.assertEqual(check_reuse.suites_disjoint_error(task_select, main_select), "")
        none_select = "SELECT 0/6 suites (base 1234567): none\n"
        self.assertEqual(check_reuse.suites_disjoint_error(none_select, main_select), "")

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

    def test_clean_merge_rejects_intersecting_suites(self) -> None:
        task_select = "SELECT 1/6 suites (base 1234567): suite-file\n"
        main_select = "SELECT 2/6 suites (base 1234567): suite-file suite-other\n"
        error = check_reuse.suites_disjoint_error(task_select, main_select)
        self.assertEqual(error, "clean-merge reuse: no (c: suites selected on both sides: suite-file)")

    def test_clean_merge_rejects_select_all(self) -> None:
        normal = "SELECT 1/6 suites (base 1234567): suite-file\n"
        select_all = "SELECT all (all.txt changed)\n"
        self.assertEqual(
            check_reuse.suites_disjoint_error(normal, select_all),
            "clean-merge reuse: no (c: SELECT all on the main side)",
        )
        self.assertEqual(
            check_reuse.suites_disjoint_error(select_all, normal),
            "clean-merge reuse: no (c: SELECT all on the task side)",
        )
        self.assertEqual(
            check_reuse.suites_disjoint_error("noise\n", normal),
            "clean-merge reuse: no (c: no valid task-side SELECT line)",
        )
        self.assertEqual(
            check_reuse.suites_disjoint_error(normal, "noise\n"),
            "clean-merge reuse: no (c: no valid main-side SELECT line)",
        )
        # Verify CLI main NUL-separated stdin wiring.
        stdout = io.StringIO()
        with (
            mock.patch.object(check_reuse.sys, "stdin", io.StringIO(f"{normal}\0{select_all}")),
            mock.patch.object(check_reuse.sys, "stdout", stdout),
        ):
            code = check_reuse.main(["suites-disjoint"])
        self.assertEqual(code, 1)
        self.assertIn("SELECT all on the main side", stdout.getvalue())


if __name__ == "__main__":
    unittest.main()
