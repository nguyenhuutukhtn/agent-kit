"""Unit tests for agentkit.chain.check_skip no-code-change decisions."""

from __future__ import annotations

import io
import os
import subprocess
import tempfile
import unittest
from contextlib import redirect_stdout

from agentkit.chain import check_skip

GUIDE = "docs/guide.md"
DOC = "doc\n"


class CheckSkipClassifyTest(unittest.TestCase):
    """Path classification and Markdown-as-test-input detection."""

    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = os.path.realpath(temporary.name)

    def write(self, relative: str, data: str = "x\n") -> str:
        target = os.path.join(self.root, relative)
        os.makedirs(os.path.dirname(target), exist_ok=True)
        with open(target, "w", encoding="utf-8") as handle:
            handle.write(data)
        return target

    def test_docs_and_assets_are_non_code(self) -> None:
        self.assertFalse(check_skip.path_is_code(self.root, GUIDE, []))
        self.assertFalse(check_skip.path_is_code(self.root, "README.md", []))
        self.assertFalse(check_skip.path_is_code(self.root, "docs/assets/demo.mp4", []))
        self.assertFalse(check_skip.path_is_code(self.root, "img/logo.PNG", []))
        self.assertFalse(check_skip.path_is_code(self.root, "docs/STATUS.md", ["docs/STATUS.md"]))

    def test_source_script_test_config_and_unknown_paths_are_code(self) -> None:
        for path in ("src/app.py", "bin/run", "test/check.sh", ".agent-kit.toml", "uv.lock", "data.bin", "Makefile"):
            self.assertTrue(check_skip.path_is_code(self.root, path, []), path)
        self.assertFalse(check_skip.path_is_code(self.root, "test/fixtures/data.bin", ["test/*"]))

    def test_markdown_read_by_tests_counts_as_code(self) -> None:
        self.write("test/check.sh", f"cat {GUIDE}\n")
        self.assertTrue(check_skip.path_is_code(self.root, GUIDE, []))
        self.assertFalse(check_skip.path_is_code(self.root, "docs/other.md", []))

    def test_suite_map_mapping_marks_markdown_as_code(self) -> None:
        self.write("test/suite-map.txt", f"docs/*.md none\n{GUIDE} suites\n")
        self.assertTrue(check_skip.path_is_code(self.root, GUIDE, []))
        self.assertFalse(check_skip.path_is_code(self.root, "docs/readme.md", []))

    def test_markdown_under_test_directory_counts_as_code(self) -> None:
        self.assertTrue(check_skip.path_is_code(self.root, "test/fixtures/input.md", []))
        self.assertTrue(check_skip.path_is_code(self.root, "tests/data/input.md", []))


class CheckSkipGitTest(unittest.TestCase):
    """Diff classification against a real merge-base in a temporary repository."""

    def setUp(self) -> None:
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = os.path.realpath(temporary.name)
        self.git("init", "-q", "-b", "main")
        self.git("config", "user.email", "test@example.com")
        self.git("config", "user.name", "Test")
        self.write("file.txt", "base\n")
        self.write("test/read.sh", "cat docs/input.md\n")
        self.git("add", "-A")
        self.git("commit", "-qm", "base")
        self.base = self.git("rev-parse", "HEAD").stdout.strip()

    def git(self, *arguments: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(["git", *arguments], cwd=self.root, check=True, capture_output=True, text=True)

    def commit(self, message: str) -> None:
        self.git("add", "-A")
        self.git("commit", "-qm", message)

    def write(self, relative: str, text: str) -> None:
        target = os.path.join(self.root, relative)
        os.makedirs(os.path.dirname(target), exist_ok=True)
        with open(target, "w", encoding="utf-8") as handle:
            handle.write(text)

    def assert_skip(self, expected: bool) -> None:
        skip, detail = check_skip.evaluate(self.root, self.base, [])
        self.assertEqual(skip, expected, detail)

    def test_docs_only_diff_skips(self) -> None:
        self.write(GUIDE, DOC)
        self.commit("docs")
        self.assert_skip(True)

    def test_assets_only_diff_skips(self) -> None:
        self.write("docs/assets/demo.mp4", "video\n")
        self.write("docs/assets/logo.png", "image\n")
        self.commit("assets")
        self.assert_skip(True)

    def test_mixed_diff_runs(self) -> None:
        self.write(GUIDE, DOC)
        self.write("src/app.py", "print(1)\n")
        self.commit("mixed")
        self.assert_skip(False)

    def test_untracked_code_file_runs(self) -> None:
        self.write(GUIDE, DOC)
        self.assert_skip(True)
        self.write("src/new.py", "print(2)\n")
        self.assert_skip(False)

    def test_staged_code_file_runs(self) -> None:
        self.write("src/new.py", "print(2)\n")
        self.git("add", "src/new.py")
        self.assert_skip(False)

    def test_ignored_paths_skip(self) -> None:
        self.write("docs/STATUS.md", "status\n")
        self.commit("status")
        skip, _ = check_skip.evaluate(self.root, self.base, ["docs/STATUS.md", "docs/tasks/*"])
        self.assertTrue(skip)

    def test_markdown_test_input_runs(self) -> None:
        self.write("docs/input.md", "fixture\n")
        self.commit("input doc")
        self.assert_skip(False)
        self.write("test/suite-map.txt", "docs/*.md none\ndocs/mapped.md suite\n")
        self.write("docs/mapped.md", "mapped\n")
        skip, _ = check_skip.evaluate(self.root, self.base, [])
        self.assertFalse(skip)

    def test_missing_or_invalid_merge_base_runs(self) -> None:
        self.write(GUIDE, DOC)
        self.commit("docs")
        for bad in ("", "missing", "0" * 40, "-bad"):
            skip, _ = check_skip.evaluate(self.root, bad, [])
            self.assertFalse(skip, bad)

    def test_cli_prints_skip_line_and_exit_codes(self) -> None:
        self.write(GUIDE, DOC)
        output = io.StringIO()
        with redirect_stdout(output):
            code = check_skip.main(["check", self.root, self.base, ""])
        self.assertEqual((code, output.getvalue()), (0, check_skip.SKIP_LINE + "\n"))
        self.assertEqual(check_skip.main(["check", self.root, self.base]), 2)
        self.assertEqual(check_skip.main(["check", self.root, "missing", ""]), 1)


if __name__ == "__main__":
    unittest.main()
