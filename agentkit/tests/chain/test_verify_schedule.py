"""Unit tests for Verify line scheduling order, serial mode and pass reuse state."""

from __future__ import annotations

import json
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]


class VerifyScheduleTest(unittest.TestCase):
    """Verify scheduling order, serial mode and pass reuse state."""

    def setUp(self):
        self._td = tempfile.TemporaryDirectory()
        self.addCleanup(self._td.cleanup)
        self.repo = Path(self._td.name) / "repo"
        self.repo.mkdir()
        subprocess.run(["git", "-C", str(self.repo), "init", "-q"], check=True, capture_output=True)
        self.work = Path(self._td.name) / "work"
        self.work.mkdir()
        self.brief = self.work / "brief.md"
        self.brief.write_text("Verify-serial: yes\n", encoding="utf-8")
        self.log = self.work / "verify.log"
        self.passfile = self.work / "pass.json"
        self.detail = self.work / "detail"
        self.flaky = self.work / "flaky"

    def run_verify(self, phase: str, commands: list[str], reuse: bool = False) -> int:
        pairs = self.work / "pairs.json"
        pairs.write_text(json.dumps([[cmd, str(self.repo)] for cmd in commands]), encoding="utf-8")
        args = [
            str(ROOT / "lib" / "verify.py"),
            str(pairs),
            "5",
            str(self.log),
            "",
            "/bin/true",
            "task",
            str(self.flaky),
            phase,
            "/bin/true",
            "other",
            "60",
            str(self.passfile),
            str(self.work / "full.log"),
            "verify.log",
            "1",
            "0",
            "yes",
            str(ROOT / "lib" / "verify_run.py"),
            str(self.detail),
        ]
        if reuse:
            args.append("1")
        return subprocess.run(["python3", *args], cwd=str(self.repo), timeout=60).returncode

    def test_serial_verify_passes_fresh_and_after_line2_failed_once(self):
        allow = self.work / "allow"
        allow.write_text("", encoding="utf-8")
        commands = [
            f'echo wrote > "{self.work}/written"',
            f'test -f "{allow}" && test -f "{self.work}/written" && '
            f'{{ if [ -e "{self.work}/failonce" ]; then rm -f "{self.work}/failonce"; exit 1; fi; }}',
        ]
        self.assertEqual(self.run_verify("verify", commands), 0)
        self.assertTrue((self.work / "written").exists())
        passed = json.loads(self.passfile.read_text(encoding="utf-8"))
        self.assertIn(command_key(commands[0], self.repo), passed)
        self.assertIn(command_key(commands[1], self.repo), passed)

        (self.work / "failonce").write_text("", encoding="utf-8")
        self.assertEqual(self.run_verify("verify", commands), 1)
        self.assertIn("Verify FAIL: test -f", self.log.read_text(encoding="utf-8"))
        self.assertEqual(self.run_verify("verify", commands), 0)
        lines = [line for line in self.log.read_text(encoding="utf-8").splitlines() if line.startswith("Verify PASS: ")]
        self.assertGreaterEqual(len(lines), 2)
        self.assertTrue(lines[-2].startswith("Verify PASS: echo wrote"))
        self.assertTrue(lines[-1].startswith("Verify PASS: test -f"))

    def test_passed_line_is_reused_in_verify_phase(self):
        marker = self.work / "ran"
        commands = [f'echo ran >> "{marker}"']
        self.assertEqual(self.run_verify("verify", commands), 0)
        self.assertEqual(self.run_verify("verify", commands, reuse=True), 0)
        self.assertEqual(marker.read_text(encoding="utf-8").splitlines(), ["ran"])
        self.assertIn("Verify reused:", self.log.read_text(encoding="utf-8"))

    def test_failed_line_clears_cached_pass_on_rerun(self):
        fail = self.work / "fail"
        commands = [
            f'echo one > "{self.work}/one"',
            f'test ! -e "{fail}"',
        ]
        self.assertEqual(self.run_verify("verify", commands), 0)
        passed = json.loads(self.passfile.read_text(encoding="utf-8"))
        self.assertIn(command_key(commands[1], self.repo), passed)

        fail.write_text("", encoding="utf-8")
        self.assertEqual(self.run_verify("verify", commands), 1)
        passed = json.loads(self.passfile.read_text(encoding="utf-8"))
        self.assertIn(command_key(commands[0], self.repo), passed)
        self.assertNotIn(command_key(commands[1], self.repo), passed)
        self.assertEqual(self.run_verify("verify", commands, reuse=True), 1)

        fail.unlink()
        self.assertEqual(self.run_verify("verify", commands, reuse=True), 0)
        self.assertIn("Verify reused: tree unchanged", self.log.read_text(encoding="utf-8"))

    def test_serial_rerun_with_reuse_preserves_order_and_reuses_passed_line(self):
        order = self.work / "order"
        written = self.work / "written"
        failonce = self.work / "failonce"
        failonce.write_text("", encoding="utf-8")
        commands = [
            f'echo 1 >> "{order}" && echo wrote > "{written}"',
            f'echo 2 >> "{order}" && test -f "{written}" && test ! -e "{failonce}"',
        ]
        self.assertEqual(self.run_verify("verify", commands), 1)
        self.assertEqual(order.read_text(encoding="utf-8").splitlines(), ["1", "2"])
        passed = json.loads(self.passfile.read_text(encoding="utf-8"))
        self.assertIn(command_key(commands[0], self.repo), passed)
        self.assertNotIn(command_key(commands[1], self.repo), passed)

        failonce.unlink()
        self.log.write_text("", encoding="utf-8")
        self.assertEqual(self.run_verify("verify", commands, reuse=True), 0)
        self.assertEqual(order.read_text(encoding="utf-8").splitlines(), ["1", "2", "2"])
        rerun_lines = self.log.read_text(encoding="utf-8").splitlines()
        pass_lines = [line for line in rerun_lines if line.startswith("Verify PASS: ")]
        self.assertEqual(len(pass_lines), 2)
        self.assertTrue(pass_lines[0].startswith("Verify PASS: echo 1"))
        self.assertTrue(pass_lines[1].startswith("Verify PASS: echo 2"))
        self.assertIn("Verify reused: tree unchanged", rerun_lines)

        (self.repo / "changed.txt").write_text("v1\n", encoding="utf-8")
        written.unlink()
        order.write_text("", encoding="utf-8")
        self.assertEqual(self.run_verify("verify", commands, reuse=True), 0)
        self.assertEqual(order.read_text(encoding="utf-8").splitlines(), ["1", "2"])


def command_key(command: str, cwd: Path) -> str:
    return str(cwd) + "\0" + command


if __name__ == "__main__":
    unittest.main()
