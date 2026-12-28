"""OpenCode adapter post-run: report/no-verdict out, usage ledger, killed marker, status pass-through, helpers."""

import json
import os
import shutil
import tempfile
import unittest

from agentkit.adapters.workers import opencode_state
from agentkit.ports.worker import INHERIT, ProcessResult
from agentkit.tests.test_worker_opencode import Case, step_finish, text_event


def _state_git(argv: list[str], stderr: str) -> ProcessResult:
    if "--porcelain" in argv:
        return ProcessResult(0, b" M f.txt\n")
    if "--absolute-git-dir" in argv or "--git-common-dir" in argv:
        return ProcessResult(0, b".git\n")
    if "rev-parse" in argv:
        return ProcessResult(0, b"abc\n")
    if "--name-only" in argv:
        return ProcessResult(0, b"f.txt\0")
    if "ls-files" in argv:
        if "--exclude-standard" in argv:
            return ProcessResult(0, b"u.txt\0build/logs/ID1.out\0")
        return ProcessResult(0, b"build/scratch/ID1/x\0build/keep.txt\0")
    if "diff" in argv:
        return ProcessResult(0, b"diff")
    return ProcessResult(0)


def _failing_git(argv: list[str], stderr: str) -> ProcessResult:
    return ProcessResult(1)


class PostRun(Case):
    def test_review_out_text_usage_and_ledger(self) -> None:
        self.h.runner.on(("usage.py", "opencode"), out="usage: model=fake-model provider=deploycom requests=1\n")
        self.h.runner.on(("ledger.py", "append"), code=0)
        self.run_writes(text_event("a:1 — fix one") + "\n" + text_event("VERDICT: FIX") + "\n" + step_finish() + "\n")
        self.assertEqual(self.h.launch("opencode", "ID1", "--role", "review", "p"), 0)
        self.assertEqual(
            self.h.logs.text("ID1.out"),
            "a:1 — fix one\nVERDICT: FIX\nusage: model=fake-model provider=deploycom requests=1\n",
        )
        usage = self.h.runner.called(("usage.py", "opencode"))[0]
        self.assertEqual(
            usage[0][2:],
            [
                "opencode",
                "--log",
                "-",
                "--model",
                "fake-model",
                "--provider",
                "deploycom",
                "--registry",
                "/runs/ID1.run.json",
            ],
        )
        self.assertEqual(usage[2], self.h.logs.files["ID1.log"])
        ledger = self.h.runner.called(("ledger.py", "append"))[0][0]
        self.assertEqual(
            ledger[3:],
            [
                os.path.join(self.root, "build", "logs"),
                "ID1",
                "usage: model=fake-model provider=deploycom requests=1",
                "/runs/ID1.run.json",
            ],
        )

    def test_non_review_out_is_log_plus_usage(self) -> None:
        self.run_writes("line one\nline two\n")
        self.assertEqual(self.h.launch("opencode", "ID1", "p"), 0)
        self.assertEqual(
            self.h.logs.text("ID1.out"),
            "line one\nline two\nusage: model=fake-model provider=deploycom requests=1\n",
        )
        self.assertEqual(self.h.runner.called(("usage.py", "opencode"))[0][2], b"line one\nline two\n")

    def test_denied_reason_and_empty_review_get_no_verdict(self) -> None:
        denied = (
            text_event("checking external path")
            + "\n\033[93m\033[1m! \033[0mpermission requested: external_directory (/usr/bin/*); auto-rejecting\n"
        )
        self.run_writes(denied)
        self.assertEqual(self.h.launch("opencode", "ID1", "--role", "review", "p"), 0)
        out = self.h.logs.text("ID1.out")
        self.assertIn("checking external path\n", out)
        self.assertIn("NO VERDICT: session stopped after denied external_directory (/usr/bin/*)\n", out)
        self.run_writes("")
        self.assertEqual(self.h.launch("opencode", "ID2", "--role", "review", "p"), 0)
        self.assertIn("NO VERDICT: session ended without a verdict\n", self.h.logs.text("ID2.out"))

    def test_review_not_started_writes_only_no_verdict(self) -> None:
        self.h.logs.files["ID1.log"] = b"stale\n"
        self.h.runner.on(("agent-run",), hook=lambda argv, env: ProcessResult(4))
        self.assertEqual(self.h.launch("opencode", "ID1", "--role", "review", "p"), 4)
        self.assertEqual(self.h.logs.text("ID1.out"), "NO VERDICT: reviewer did not start (agent-run exit 4)\n")
        self.assertEqual(self.h.runner.called(("usage.py",)), [])

    def test_review_wrapped_verdict_is_recognized(self) -> None:
        """A bold verdict line is kept and does not trigger NO VERDICT."""
        self.run_writes(
            text_event("a:1 — fix one") + "\n" + text_event("**VERDICT: PASS**") + "\n" + step_finish() + "\n"
        )
        self.assertEqual(self.h.launch("opencode", "ID1", "--role", "review", "p"), 0)
        output = self.h.logs.text("ID1.out")
        self.assertIn("**VERDICT: PASS**\n", output)
        self.assertNotIn("NO VERDICT:", output)

    def test_nonzero_status_with_new_verdict_keeps_verdict_and_status(self) -> None:
        self.run_writes(text_event("VERDICT: FIX") + "\n", code=4)
        self.assertEqual(self.h.launch("opencode", "ID1", "--role", "review", "p"), 4)
        self.assertIn("VERDICT: FIX\n", self.h.logs.text("ID1.out"))
        self.assertNotIn("reviewer did not start", self.h.logs.text("ID1.out"))

    def test_killed_status_appends_first_killed_line(self) -> None:
        self.h.logs.files["ID1.killed"] = b"wall-clock cap reached\nmore\n"
        self.run_writes("partial\n", code=124)
        self.assertEqual(self.h.launch("opencode", "ID1", "p"), 124)
        self.assertIn("KILLED: wall-clock cap reached\n", self.h.logs.text("ID1.out"))
        self.assertNotIn("KILLED: more", self.h.logs.text("ID1.out"))

    def test_status_75_writes_nothing(self) -> None:
        self.h.runner.on(("agent-run",), hook=lambda argv, env: ProcessResult(75))
        self.assertEqual(self.h.launch("opencode", "ID1", "p"), 75)
        self.assertEqual(self.h.logs.files, {})
        self.assertEqual(self.h.runner.called(("usage.py", "opencode")), [])

    def test_out_write_failure_exits_3(self) -> None:
        self.h.logs.fail.add("ID1.out")
        self.assertEqual(self.h.launch("opencode", "ID1", "p"), 3)


class PureHelpers(unittest.TestCase):
    def test_jsonl_parsers(self) -> None:
        log = "\n".join(
            [
                text_event("one", session="first"),
                "not json",
                json.dumps([1]),
                text_event("two", session="last"),
                step_finish("last"),
            ]
        )
        self.assertEqual(opencode_state.last_session(log), "last")
        self.assertEqual(opencode_state.last_session(""), "")
        self.assertEqual(opencode_state.report_text(log), "one\ntwo\n")
        self.assertEqual(opencode_state.filter_verdicts("VERDICT: PASS\na\nVERDICT: FIX\nb\n"), "a\nb\n")
        self.assertEqual(
            opencode_state.filter_verdicts("**VERDICT: PASS**\na\nVERDICT: **FIX**\n`VERDICT: FAIL`\nb\n"),
            "a\nb\n",
        )
        denied = "\033[93mpermission requested: external_directory (/usr/bin/*); auto-rejecting\n"
        self.assertEqual(
            opencode_state.denied_reason(denied),
            "session stopped after denied external_directory (/usr/bin/*)",
        )
        self.assertEqual(opencode_state.denied_reason("nothing\n"), "session ended without a verdict")

    def test_changed_paths(self) -> None:
        before = ["S\t M a.txt", "C\tabc", "G\t/repo/.git/config\t33188\th"]
        after = ["S\t M b.txt", "C\tdef", "G\t/repo/.git/config\t33188\tx"]
        self.assertEqual(opencode_state.changed_paths(before, before), "")
        self.assertEqual(
            opencode_state.changed_paths(before, after),
            "HEAD, Git metadata: /repo/.git/config, a.txt, b.txt",
        )
        self.assertEqual(opencode_state.changed_paths(["T\tf.txt\tx"], ["T\tf.txt\ty"]), "f.txt")
        self.assertEqual(opencode_state.changed_paths(["S\t M a.txt"], ["S\t M a.txt", "C\tnew"]), "HEAD")

    def test_parse_repos(self) -> None:
        root = os.path.join(os.path.dirname(__file__), "..", "..")
        self.assertEqual(opencode_state.parse_repos({"repos": [{"repo": "a", "worktree": root}]}), [("a", root)])
        self.assertEqual(opencode_state.parse_repos({"repo": "a", "worktree": root}), [("a", root)])
        bad_cases: list[object] = [
            {},
            {"repos": []},
            {"repos": [{"repo": "", "worktree": root}]},
            {"repos": [{"repo": "a", "worktree": "/nonexistent/ak-x"}]},
            [],
        ]
        for bad in bad_cases:
            with self.assertRaises(ValueError):
                opencode_state.parse_repos(bad)

    def state_directory(self) -> str:
        directory = tempfile.mkdtemp(prefix="ak-oc-state.")
        self.addCleanup(lambda: shutil.rmtree(directory, ignore_errors=True))
        for name, content in (
            ("f.txt", "one"),
            ("u.txt", "two"),
            ("build/keep.txt", "keep"),
            ("build/logs/ID1.out", "own"),
            ("build/scratch/ID1/x", "own"),
            (".git/config", "cfg"),
            (".git/hooks/a", "hook"),
            (".git/objects/o", "obj"),
            (".git/refs/r", "ref"),
        ):
            path = os.path.join(directory, name)
            os.makedirs(os.path.dirname(path), exist_ok=True)
            with open(path, "w", encoding="utf-8") as handle:
                handle.write(content)
        return directory

    def test_capture_state_hashes_files_and_filters_git_metadata(self) -> None:
        directory = self.state_directory()
        lines = opencode_state.capture_state(_state_git, [directory], "ID1")
        self.assertIsNotNone(lines)
        assert lines is not None
        text = "\n".join(lines)
        self.assertIn("S\t M f.txt", text)
        self.assertIn("C\tabc", text)
        self.assertIn("T\tf.txt\t", text)
        self.assertIn("U\tu.txt\t", text)
        self.assertIn("U\tbuild/keep.txt\t", text)
        self.assertNotIn("build/logs/ID1.out", text)
        self.assertNotIn("build/scratch/ID1/x", text)
        self.assertNotIn(".git/config", text)
        self.assertIn(".git/hooks/a", text)
        self.assertNotIn(".git/objects/o", text)
        self.assertNotIn(".git/refs/r", text)
        self.assertEqual(INHERIT, "inherit")

    def test_capture_state_returns_none_on_git_failure(self) -> None:
        directory = self.state_directory()
        self.assertIsNone(opencode_state.capture_state(_failing_git, [directory], "ID1"))


if __name__ == "__main__":
    unittest.main()
