"""Unit tests for agentkit.chain.rebase policy helpers."""

from __future__ import annotations

import os
import tempfile
import unittest

from agentkit.chain import rebase


class RebasePolicyTest(unittest.TestCase):
    """Pure rebase and catch-up policy helpers."""

    def test_rebase_method_auto_pushed_merges_unpushed_rebases(self) -> None:
        self.assertEqual(rebase.rebase_method("auto", pushed=True), "merge")
        self.assertEqual(rebase.rebase_method("auto", pushed=False), "rebase")

    def test_rebase_method_off_uses_pushed_state(self) -> None:
        self.assertEqual(rebase.rebase_method("off", pushed=True), "merge")
        self.assertEqual(rebase.rebase_method("off", pushed=False), "rebase")

    def test_rebase_method_forced_merge_skips_pushed_state(self) -> None:
        self.assertEqual(rebase.rebase_method("merge", pushed=True), "merge")
        self.assertEqual(rebase.rebase_method("merge", pushed=False), "merge")

    def test_rebase_method_forced_rebase_skips_pushed_state(self) -> None:
        self.assertEqual(rebase.rebase_method("rebase", pushed=True), "rebase")
        self.assertEqual(rebase.rebase_method("rebase", pushed=False), "rebase")

    def test_rebase_method_forced_overrides_pushed_state(self) -> None:
        self.assertEqual(rebase.rebase_method("merge", pushed=False), "merge")
        self.assertEqual(rebase.rebase_method("rebase", pushed=True), "rebase")

    def test_precode_merge_marker_and_config_override(self) -> None:
        marked = "## Decisions\nCatch-up: merge\n"
        self.assertTrue(rebase.precode_merge_requested("auto", marked))
        self.assertFalse(rebase.precode_merge_requested("auto", "no marker\n"))
        self.assertEqual(rebase.rebase_method("rebase", pushed=True), "rebase")
        self.assertFalse(rebase.precode_merge_requested("rebase", marked))
        self.assertTrue(rebase.precode_merge_requested("merge", ""))

    def test_base_moved_action_retries_then_blocks(self) -> None:
        self.assertEqual(rebase.base_moved_action(0, 0), "none")
        self.assertEqual(rebase.base_moved_action(1, 0), "rerun")
        self.assertEqual(rebase.base_moved_action(1, 1), "rerun")
        self.assertEqual(rebase.base_moved_action(1, 2), "block")

    def test_conflict_markers_standard_and_size_ten(self) -> None:
        self.assertTrue(rebase.has_conflict_markers("<<<<<<< HEAD\nleft\n=======\n"))
        self.assertTrue(rebase.has_conflict_markers("<" * 10 + " HEAD\nleft\n"))
        self.assertTrue(rebase.has_conflict_markers("<<<<<<< HEAD\n", strict=True))
        self.assertFalse(rebase.has_conflict_markers("<" * 10 + " HEAD\n", strict=True))
        self.assertFalse(rebase.has_conflict_markers("resolved\ntwo\n"))
        self.assertFalse(rebase.has_conflict_markers("<<<<<<<\n", strict=True))

    def test_fetch_source_uses_origin_or_remote_url(self) -> None:
        self.assertEqual(rebase.fetch_source(True, "https://example.test/repo.git"), "origin")
        self.assertEqual(rebase.fetch_source(False, "https://example.test/repo.git"), "https://example.test/repo.git")

    def test_merge_in_progress_markers(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            self.assertFalse(rebase.merge_in_progress(td))
            for name in ("MERGE_HEAD", "CHERRY_PICK_HEAD", "rebase-merge", "rebase-apply"):
                path = os.path.join(td, name)
                if name.startswith("rebase"):
                    os.mkdir(path)
                else:
                    open(path, "w", encoding="utf-8").close()
                self.assertTrue(rebase.merge_in_progress(td), name)
                os.rmdir(path) if name.startswith("rebase") else os.unlink(path)

    def test_other_briefs_text_reads_base_brief(self) -> None:
        calls: list[list[str]] = []

        def runner(args: list[str]) -> tuple[int, str]:
            calls.append(args)
            if args[2] == "show" and args[3].endswith(":docs/tasks/other.md"):
                return 0, "# OTHER-BRIEF-MARKER-4242\n"
            if args[2] == "show":
                return 1, ""
            if args[2] == "log":
                return 0, "removed brief text\n"
            return 2, ""

        text = rebase.other_briefs_text(
            "/repo", "BASE", ["docs/tasks/other.md", "docs/tasks/removed.md"], runner=runner
        )
        self.assertIn("--- docs/tasks/other.md\n# OTHER-BRIEF-MARKER-4242\n", text)
        self.assertIn("--- docs/tasks/removed.md\nremoved brief text\n", text)
        self.assertNotIn("removed brief text\n\n", text)
        self.assertEqual(calls[0], ["-C", "/repo", "show", "BASE:docs/tasks/other.md"])
        self.assertEqual(calls[1], ["-C", "/repo", "show", "BASE:docs/tasks/removed.md"])
        self.assertEqual(
            calls[2], ["-C", "/repo", "log", "-p", "--format=", "-n", "1", "BASE", "--", "docs/tasks/removed.md"]
        )

    def test_other_briefs_text_caps_bytes_per_brief(self) -> None:
        brief = "a" + "é" * 4000
        text = rebase.other_briefs_text("/repo", "BASE", ["docs/tasks/other.md"], runner=lambda args: (0, brief))
        body = text[len("--- docs/tasks/other.md\n") : -1]
        self.assertLessEqual(len(body.encode("utf-8")), 6000)
        self.assertEqual(body, "a" + "é" * 2999)
        tiny = rebase.other_briefs_text("/repo", "BASE", ["x"], limit=3, runner=lambda args: (0, "ééé"))
        self.assertEqual(tiny, "--- x\né\n")


if __name__ == "__main__":
    unittest.main()
