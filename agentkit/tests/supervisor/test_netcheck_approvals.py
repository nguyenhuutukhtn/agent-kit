"""Unit tests for netcheck approval config, manifests and snapshot execution."""

from __future__ import annotations

import contextlib
import importlib.util
import io
import os
import tempfile
import unittest
from pathlib import Path
from typing import Any
from unittest import mock

from agentkit.supervisor import netcheck

ROOT = Path(__file__).resolve().parents[3]


def _config_module() -> Any:
    spec = importlib.util.spec_from_file_location("netcheck_test_config", ROOT / "lib" / "config.py")
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class NetcheckApprovalTest(unittest.TestCase):
    """Approval validation, snapshot states, manifest refusals and snapshot execution."""

    def setUp(self) -> None:
        """Create an isolated repository and runs directory."""
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.root = os.path.join(self.temporary.name, "repo")
        self.runs = os.path.join(self.temporary.name, "runs")
        os.makedirs(self.root)
        os.makedirs(self.runs)
        self.environment = mock.patch.dict(os.environ, {"AGENT_RUNS_DIR": self.runs})
        self.environment.start()
        self.addCleanup(self.environment.stop)
        self.config = _config_module()
        self.write("test/net-live.py", "print('live output')\n")

    def write(self, relative: str, text: str) -> str:
        """Write a file below the repository root."""
        path = os.path.join(self.root, relative)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(text)
        return path

    def configure(self, entries: list[str]) -> None:
        """Write sandbox.net_checks entries into the repository config."""
        quoted = ", ".join('"' + entry + '"' for entry in entries)
        self.write(".agent-kit.toml", f"[sandbox]\nnet_checks = [{quoted}]\n")

    def approve(self, name: str) -> tuple[int, str, str]:
        """Approve one check capturing status, stdout and stderr."""
        out, stderr_output = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(stderr_output):
            self.config.approve_check(self.root, "repo", name)
        return 0, out.getvalue(), stderr_output.getvalue()

    def snapshot_lines(self) -> dict[str, list[str]]:
        """Run net_snapshot and map check names to pipe-separated fields."""
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            self.config.net_snapshot(self.root, "repo")
        lines: dict[str, list[str]] = {}
        for line in out.getvalue().splitlines():
            parts = line.split("|")
            lines[parts[0]] = parts
        return lines

    def test_validate_net_check_entry_and_empty_pin(self) -> None:
        """Bad entries name the entry and every check needs at least one pinned path."""
        with self.assertRaises(self.config.ConfigError) as raised:
            self.config.validate_net_check("bad|test/net-live.py|test/net-live.py|0")
        self.assertIn("bad sandbox.net_checks entry 'bad|test/net-live.py|test/net-live.py|0'", str(raised.exception))
        with self.assertRaises(self.config.ConfigError) as raised:
            self.config.validate_net_check("empty|test/net-live.py||5")
        self.assertIn("at least one pinned path is required", str(raised.exception))

    def test_approve_summary_and_snapshot_states(self) -> None:
        """Approved state is 1, unapproved 0, changed entry 2, changed file 2 and re-approval 1 again."""
        live = "live|test/net-live.py|test/net-live.py|5"
        unapproved = "unapproved|test/net-live.py|test/net-live.py"
        self.configure([live, unapproved])
        status, out, _stderr = self.approve("live")
        self.assertEqual(status, 0)
        self.assertRegex(out, r"^approved live: 1 files, [0-9]+ bytes$")
        lines = self.snapshot_lines()
        self.assertEqual(lines["live"][4], "1")
        self.assertEqual(lines["unapproved"][4], "0")

        self.configure(["live|test/net-live.py|test/net-live.py|4", unapproved])
        self.assertEqual(self.snapshot_lines()["live"][4], "2")

        self.configure([live, unapproved])
        self.write("test/net-live.py", "print('live output')\n# edited\n")
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            status = self.config.verify_approval(self.config.authority_path(self.root), "live", self.root)
        self.assertEqual((status, out.getvalue()), (1, "test/net-live.py\n"))
        self.approve("live")
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(self.config.verify_approval(self.config.authority_path(self.root), "live", self.root), 0)
        self.assertEqual(self.snapshot_lines()["live"][4], "1")

    def test_edited_directory_member_and_approval_snapshot_execution(self) -> None:
        """Editing a pinned directory member invalidates it; execution uses only the approved snapshot."""
        self.write("test/node_modules/pkg/value.txt", "approved dependency\n")
        self.configure(["deps|test/net-live.py|test/node_modules|5"])
        self.approve("deps")
        self.assertEqual(self.snapshot_lines()["deps"][4], "1")
        self.write("test/node_modules/pkg/value.txt", "poisoned dependency\n")
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            status = self.config.verify_approval(self.config.authority_path(self.root), "deps", self.root)
        self.assertEqual((status, out.getvalue()), (1, "test/node_modules\n"))

        self.write("test/snapshot/data.txt", "approved snapshot\n")
        self.configure(["snapshot|test/snapshot/check.py|test/snapshot|5"])
        self.approve("snapshot")
        snapshot_tree = self.snapshot_lines()["snapshot"][5]
        self.write("test/snapshot/data.txt", "worker edit\n")
        output = os.path.join(self.temporary.name, "snapshot.out")
        request = netcheck.NetCheckRequest(
            root=snapshot_tree,
            command="python3 -c \"print(open('test/snapshot/data.txt').read().strip())\"",
            timeout=5,
            output=output,
            path=os.environ.get("PATH", "/usr/bin:/bin"),
            home=self.runs,
            lang="C.UTF-8",
            term="xterm",
            repo=self.root,
        )
        self.assertEqual(netcheck.run_net_check(request), 0)
        with open(output, encoding="utf-8") as handle:
            self.assertEqual(handle.read().strip(), "approved snapshot")

    def test_manifest_refusals_and_absolute_warning(self) -> None:
        """Symlink, hardlink and FIFO pinned files are refused; absolute paths warn but approve."""
        self.write("test/net-live.py", "print('live output')\n")
        os.makedirs(os.path.join(self.root, "test/pindir"))
        with open(os.path.join(self.temporary.name, "outside"), "w", encoding="utf-8") as handle:
            handle.write("outside\n")
        os.symlink(os.path.join(self.temporary.name, "outside"), os.path.join(self.root, "test/pindir/escape"))
        self.configure(["escape|test/net-live.py|test/pindir|5"])
        with self.assertRaises(self.config.ConfigError) as raised:
            self.approve("escape")
        self.assertIn("pinned path refused: test/pindir/escape: symlink", str(raised.exception))

        os.makedirs(os.path.join(self.root, "test/hardpin"))
        with open(os.path.join(self.temporary.name, "hard-source"), "w", encoding="utf-8") as handle:
            handle.write("external hardlink source\n")
        os.link(os.path.join(self.temporary.name, "hard-source"), os.path.join(self.root, "test/hardpin/value.txt"))
        self.configure(["hardpin|test/net-live.py|test/hardpin|5"])
        with self.assertRaises(self.config.ConfigError) as raised:
            self.approve("hardpin")
        self.assertIn("hardlinked file", str(raised.exception))

        os.makedirs(os.path.join(self.root, "test/fifopin"))
        os.mkfifo(os.path.join(self.root, "test/fifopin/pipe"))
        self.configure(["fifopin|test/net-live.py|test/fifopin|5"])
        with self.assertRaises(self.config.ConfigError) as raised:
            self.approve("fifopin")
        self.assertIn("special file", str(raised.exception))

        self.write("test/absolute-path.txt", f"repo={self.root}\n")
        self.configure(["absolute|test/net-live.py|test/absolute-path.txt|5"])
        _status, _out, stderr_text = self.approve("absolute")
        self.assertIn(
            "warning: pinned file test/absolute-path.txt contains repository absolute path",
            stderr_text,
        )


if __name__ == "__main__":
    unittest.main()
