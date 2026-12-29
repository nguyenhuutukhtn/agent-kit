"""Unit tests for tester route refusal and tester-added test file rules."""

from __future__ import annotations

import unittest

from agentkit.chain import tester
from agentkit.routing import select
from agentkit.shared.paths import is_build_path, is_test_path


class TesterTest(unittest.TestCase):
    """Tester route refusal and test-file classification rules."""

    def test_agy_tester_route_refused_explicit_and_derived_specs(self):
        message = "tester agy cannot run a headless shell; pick another --tester"
        self.assertEqual(tester.tester_route_refusal("agy:gemini-4-argon-medium", True), message)
        self.assertEqual(tester.tester_route_refusal("agy:agy-sonnet-55", True), message)
        self.assertEqual(tester.tester_route_refusal("agy:gemini-4-argon-medium", False), "")
        self.assertEqual(tester.tester_route_refusal("opencode:opencode-go", True), "")
        self.assertEqual(tester.tester_route_refusal("codex:gpt-6-luna", True), "")
        self.assertEqual(select.tester_role_for_tool("opencode"), "qc")
        self.assertEqual(select.tester_role_for_tool("claude"), "review")
        self.assertEqual(select.tester_role_for_tool("agy"), "qc")

    def test_tester_added_test_files_ignore_build_and_existing_files(self):
        before = {"files": {"agentkit/tests/old.py": "h", "tracked": "t"}, "outside_files": {}}
        after = {
            "files": {
                "agentkit/tests/old.py": "h2",
                "agentkit/tests/new.py": "n",
                "tracked": "t",
                "build/artifact.txt": "b",
                "docs/note.md": "d",
            },
            "outside_files": {"test/added.sh": "s", "build/out.log": "l"},
        }
        self.assertEqual(
            tester.tester_added_test_files(before, after),
            ["agentkit/tests/new.py", "test/added.sh"],
        )
        self.assertEqual(tester.tester_added_test_files({}, {"files": {"build/x": "1"}}), [])

    def test_path_classification_distinguishes_single_repo_and_workspace_paths(self):
        self.assertTrue(is_test_path("test/new.sh"))
        self.assertTrue(is_test_path("agentkit/tests/new.py"))
        self.assertFalse(is_test_path("src/test/file.py"))
        self.assertFalse(is_test_path("src/agentkit/tests/file.py"))
        self.assertTrue(is_build_path("build"))
        self.assertTrue(is_build_path("build/out.txt"))
        self.assertFalse(is_build_path("src/build/file.py"))

        self.assertTrue(is_test_path("repo/test/file.py", workspace_prefixed=True))
        self.assertTrue(is_test_path("repo/agentkit/tests/file.py", workspace_prefixed=True))
        self.assertFalse(is_test_path("repo/src/test/file.py", workspace_prefixed=True))
        self.assertTrue(is_build_path("repo/build/file.py", workspace_prefixed=True))
        self.assertFalse(is_build_path("repo/src/build/file.py", workspace_prefixed=True))

        after_single = {"files": {"test/a.sh": "1", "src/test/b.py": "2", "src/build/c.py": "3"}}
        self.assertEqual(tester.tester_added_test_files({}, after_single), ["test/a.sh"])
        after_ws = {"files": {"repo/test/a.sh": "1", "repo/src/test/b.py": "2", "repo/build/c.txt": "3"}}
        self.assertEqual(tester.tester_added_test_files({}, after_ws, workspace_prefixed=True), ["repo/test/a.sh"])


if __name__ == "__main__":
    unittest.main()
