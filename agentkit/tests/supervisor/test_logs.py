"""Unit tests for agentkit.supervisor.logs: rotation, safe writes, ask handling and loop counts."""

from __future__ import annotations

import os
import tempfile
import unittest

from agentkit.supervisor import logs


class LogsTest(unittest.TestCase):
    """Rotation and safe build/logs operations through a directory descriptor."""

    def setUp(self) -> None:
        """Create a temporary logs directory and open its descriptor."""
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.directory = self.temp.name
        flags = os.O_RDONLY | getattr(os, "O_DIRECTORY", 0)
        self.fd = os.open(self.directory, flags)
        self.addCleanup(os.close, self.fd)

    def _path(self, name: str) -> str:
        return os.path.join(self.directory, name)

    def _write(self, name: str, data: bytes) -> None:
        with open(self._path(name), "wb") as handle:
            handle.write(data)

    def _read(self, name: str) -> bytes:
        with open(self._path(name), "rb") as handle:
            return handle.read()

    def test_fresh_rotation_and_resume_marker(self) -> None:
        """Fresh opens rotate .log/.out; append keeps the log and writes one resume marker."""
        self._write("C1.log", b"first\n")
        descriptor = logs.open_worker_log(self.fd, "C1.log", append=False, stamp="2026-01-01T00:00:00+0000")
        os.write(descriptor, b"second\n")
        os.close(descriptor)
        self.assertEqual(self._read("C1.log"), b"second\n")
        self.assertEqual(self._read("C1.1.log"), b"first\n")
        descriptor = logs.open_worker_log(self.fd, "C1.log", append=False, stamp="stamp")
        os.write(descriptor, b"third\n")
        os.close(descriptor)
        self.assertEqual(self._read("C1.2.log"), b"second\n")
        self.assertFalse(os.path.exists(self._path("C1.3.log")))

        self._write("C5.log", b"initial\n")
        descriptor = logs.open_worker_log(self.fd, "C5.log", append=True, stamp="STAMP")
        os.write(descriptor, b"appended\n")
        os.close(descriptor)
        content = self._read("C5.log")
        self.assertIn(b"initial\n", content)
        self.assertIn(b"--- agent-run resume STAMP ---\n", content)
        self.assertTrue(content.endswith(b"appended\n"))

    def test_empty_and_symlink_previous_logs(self) -> None:
        """An empty, symlinked or hardlinked previous log is dropped without touching targets."""
        self._write("C3.log", b"")
        descriptor = logs.open_worker_log(self.fd, "C3.log", append=False, stamp="stamp")
        os.write(descriptor, b"fresh\n")
        os.close(descriptor)
        self.assertEqual(sorted(name for name in os.listdir(self.directory) if name.startswith("C3.")), ["C3.log"])
        self._write("outside-target.txt", b"outside\n")
        os.symlink(self._path("outside-target.txt"), self._path("C4.log"))
        descriptor = logs.open_worker_log(self.fd, "C4.log", append=False, stamp="stamp")
        os.write(descriptor, b"fresh\n")
        os.close(descriptor)
        self.assertEqual(self._read("outside-target.txt"), b"outside\n")
        self.assertFalse(os.path.islink(self._path("C4.log")))
        self.assertFalse(os.path.exists(self._path("C4.1.log")))

    def test_output_rotation_keeps_three(self) -> None:
        """Fresh opens rotate <ID>.out newest first and keep at most three previous outputs."""
        self._write("C2.out", b"old0\n")
        for number in range(1, 5):
            descriptor = logs.open_worker_log(self.fd, "C2.log", append=False, stamp="stamp")
            os.close(descriptor)
            self._write("C2.out", f"run{number}\n".encode())
        self.assertEqual(self._read("C2.out.1"), b"run3\n")
        self.assertEqual(self._read("C2.out.2"), b"run2\n")
        self.assertEqual(self._read("C2.out.3"), b"run1\n")
        self.assertFalse(os.path.exists(self._path("C2.out.4")))

    def test_append_refusals_release_safe_appends(self) -> None:
        """Symlink and hardlink targets are refused for worker logs and PM appends."""
        self._write("target.txt", b"sentinel\n")
        os.symlink(self._path("target.txt"), self._path("C6.log"))
        with self.assertRaises(logs.LogError) as raised:
            logs.open_worker_log(self.fd, "C6.log", append=True, stamp="stamp")
        self.assertEqual(raised.exception.code, 75)
        self.assertIn("refusing unsafe worker log", raised.exception.message)
        self.assertEqual(self._read("target.txt"), b"sentinel\n")

        self.assertTrue(logs.safe_append(self.fd, "NEW.pm", "one"))
        self.assertTrue(logs.safe_append(self.fd, "NEW.pm", "two"))
        self.assertEqual(self._read("NEW.pm"), b"one\ntwo\n")
        os.symlink(self._path("target.txt"), self._path("SYM.pm"))
        self.assertFalse(logs.safe_append(self.fd, "SYM.pm", "bad"))
        os.link(self._path("target.txt"), self._path("HARD.pm"))
        self.assertFalse(logs.safe_append(self.fd, "HARD.pm", "bad"))
        self.assertEqual(self._read("target.txt"), b"sentinel\n")
        self.assertTrue(logs.is_regular(self.fd, "NEW.pm"))
        self.assertFalse(logs.is_regular(self.fd, "C6.log"))
        self.assertFalse(logs.is_regular(self.fd, "HARD.pm"))

    def test_publish_and_copy_operations(self) -> None:
        """Publishing renames safe files; brief copies refuse links and keep sources."""
        os.makedirs(self._path("private"))
        source = self._path("private/T.killed")
        with open(source, "wb") as handle:
            handle.write(b"reason\n")
        self.assertTrue(logs.publish(self.fd, source, "T.killed"))
        self.assertFalse(os.path.exists(source))
        self.assertEqual(self._read("T.killed"), b"reason\n")
        self.assertFalse(logs.publish(self.fd, self._path("missing"), "NONE.killed"))
        self._write("target.txt", b"sentinel\n")
        os.symlink(self._path("target.txt"), self._path("LINK.killed"))
        with self.assertRaises(logs.LogError):
            logs.publish(self.fd, self._path("LINK.killed"), "LINK.killed")
        self.assertEqual(self._read("target.txt"), b"sentinel\n")

        os.makedirs(self._path("docs"))
        self._write("docs/T.md", b"brief\n")
        logs.create_copy(self.fd, self.directory, self._path("docs/T.md"), "T.brief.md")
        self.assertEqual(self._read("T.brief.md"), b"brief\n")
        self.assertTrue(os.path.exists(self._path("docs/T.md")))
        os.link(self._path("docs/T.md"), self._path("docs/HARD.md"))
        with self.assertRaises(logs.LogError) as raised:
            logs.create_copy(self.fd, self.directory, self._path("docs/HARD.md"), "HARD.brief.md")
        self.assertIn("refusing unsafe copy source", raised.exception.message)
        outside = os.path.join(self.temp.name, "outside-brief.md")
        with open(outside, "wb") as handle:
            handle.write(b"outside\n")
        logs.create_copy(self.fd, os.path.join(self.directory, "docs"), outside, "OUT.brief.md")
        self.assertEqual(self._read("OUT.brief.md"), b"outside\n")

    def test_clean_stale_entries(self) -> None:
        """Stale protocol files and directories are removed while other logs stay."""
        for name in ("R.killed", "R.netreq", "R.netseq", "R.netres.7", "R.netreq.lock", "OTHER.log"):
            self._write(name, b"x\n")
        os.mkdir(self._path("R.netres.tree"))
        logs.clean_stale(self.fd, "R")
        remaining = set(os.listdir(self.directory))
        self.assertEqual(remaining, {"OTHER.log"})

    def test_clear_ask_and_held(self) -> None:
        """Stale questions are cleared with note text; held detection uses stat and answer order."""
        self._write("A.ask", b"one\ntwo " + b"x" * 400)
        cleared, previous = logs.clear_ask(self.fd, "A")
        self.assertTrue(cleared)
        self.assertEqual(len(previous), 300)
        self.assertTrue(previous.startswith("one two x"))
        self.assertFalse(os.path.exists(self._path("A.ask")))
        self.assertFalse(os.path.exists(self._path("A.answer")))

        self._write("B.ask", b"question\n")
        self._write("B.answer", b"answer\n")
        os.utime(self._path("B.answer"), (2000, 2000))
        os.utime(self._path("B.ask"), (1000, 1000))
        cleared, previous = logs.clear_ask(self.fd, "B")
        self.assertEqual((cleared, previous), (False, ""))
        self.assertFalse(os.path.exists(self._path("B.ask")))

        self._write("target.txt", b"sentinel\n")
        os.symlink(self._path("target.txt"), self._path("C.ask"))
        self.assertEqual(logs.clear_ask(self.fd, "C"), (False, ""))
        self.assertTrue(os.path.islink(self._path("C.ask")))
        self.assertEqual(self._read("target.txt"), b"sentinel\n")

        self._write("H.ask", b"question\n")
        self.assertTrue(logs.is_held(self.fd, "H"))
        self._write("H.answer", b"answer\n")
        os.utime(self._path("H.ask"), (2000, 2000))
        os.utime(self._path("H.answer"), (1000, 1000))
        self.assertTrue(logs.is_held(self.fd, "H"))
        os.utime(self._path("H.answer"), (3000, 3000))
        self.assertFalse(logs.is_held(self.fd, "H"))
        self._write("H.ask", b"")
        self.assertFalse(logs.is_held(self.fd, "H"))
        os.symlink(self._path("target.txt"), self._path("S.ask"))
        self.assertFalse(logs.is_held(self.fd, "S"))

    def test_repeat_count_reads_last_two_hundred_lines(self) -> None:
        """Loop detector counts one non-empty line repeated in the last 200 log lines."""
        lines = ["repeat"] * 25 + [f"line{number}" for number in range(175)]
        self._write("L.log", ("\n".join(lines) + "\n").encode())
        self.assertEqual(logs.repeat_count(self.fd, "L.log"), 25)
        self._write("M.log", ("\n".join(["repeat"] * 24 + [f"line{number}" for number in range(176)]) + "\n").encode())
        self.assertEqual(logs.repeat_count(self.fd, "M.log"), 24)
        self._write("target.txt", b"x\n")
        os.symlink(self._path("target.txt"), self._path("N.log"))
        self.assertIsNone(logs.repeat_count(self.fd, "N.log"))


if __name__ == "__main__":
    unittest.main()
