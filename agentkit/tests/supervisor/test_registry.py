"""Unit tests for agentkit.supervisor.registry: record writes, extras and resume lookups."""

from __future__ import annotations

import contextlib
import dataclasses
import io
import json
import os
import tempfile
import unittest
from pathlib import Path

from agentkit.supervisor import registry

ROOT = Path(__file__).resolve().parents[3]


class RegistryTest(unittest.TestCase):
    """Run record construction, atomic writes and resume helpers."""

    def setUp(self) -> None:
        """Create a temporary directory for run records."""
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.directory = self.temp.name

    def _fields(self) -> registry.RecordFields:
        return registry.RecordFields(
            run_id="T",
            agent="bash",
            pid=10,
            runner=11,
            cwd="/repo",
            started="2026-01-01T00:00:00+0000",
            log="/repo/build/logs/T.log",
            status="exit 0",
        )

    def test_record_extra_validation(self) -> None:
        """AGENT_RUN_RECORD_EXTRA accepts only the allowed keys and exact types."""
        fragment = registry.record_extra_fragment(
            '{"account":"a","attached":false,"edit_only":true,"pnpm":false,"preset":"p"}'
        )
        self.assertEqual(fragment, ',"account":"a","attached":false,"edit_only":true,"pnpm":false,"preset":"p"')
        self.assertEqual(registry.record_extra_fragment("{}"), "")
        for bad in (
            '{"closed":true}',
            '{"account":true}',
            '{"attached":1}',
            '{"edit_only":1}',
            '{"pnpm":"yes"}',
            "[1]",
            "{",
        ):
            with self.assertRaises(ValueError):
                registry.record_extra_fragment(bad)

    def test_build_record_order_and_optional_fields(self) -> None:
        """Records keep the bash key order and omit empty optional fields."""
        record = registry.build_record(dataclasses.replace(self._fields(), ended="E", minutes="20"))
        self.assertEqual(
            list(record), ["id", "agent", "pid", "runner", "cwd", "started", "log", "status", "ended", "capMinutes"]
        )
        self.assertEqual(record["ended"], "E")
        self.assertEqual(record["capMinutes"], 20)
        full = dataclasses.replace(
            self._fields(),
            brief="/r/b.md",
            role="qc",
            model="m",
            effort="high",
            sandbox="read-only",
            flags="-x",
            provider="p",
            launcher="agent-codex",
            release="r1",
            minutes="07",
            record_extra=',"account":"a"',
            jail_requested=True,
            jail_active=False,
            jail_reason="off",
            ended="E",
        )
        record = registry.build_record(full)
        self.assertEqual(record["capMinutes"], 7)
        keys = list(record)
        self.assertEqual(keys[:9], ["id", "agent", "pid", "runner", "cwd", "started", "log", "status", "ended"])
        self.assertEqual(keys[-3:], ["account", "jail", "jailReason"])
        self.assertEqual(record["jail"], False)
        self.assertEqual(record["jailReason"], "off")
        self.assertEqual(record["release"], "r1")

    def test_holder_status_rule(self) -> None:
        """A holder keeps status running and moves the real status to sub_status."""
        fields = dataclasses.replace(self._fields(), status="exit 2", holder="0", ended="ignored")
        record = registry.build_record(fields)
        self.assertEqual(record["status"], "running")
        self.assertEqual(record["sub_status"], "exit 2")
        self.assertEqual(record["holder"], 0)
        self.assertNotIn("ended", record)
        plain = registry.build_record(dataclasses.replace(self._fields(), status="running", holder="12"))
        self.assertEqual(plain["status"], "running")
        self.assertNotIn("sub_status", plain)

    def test_write_record_escapes_and_is_atomic(self) -> None:
        """Control characters in string fields round-trip as valid JSON with a trailing newline."""
        record = registry.build_record(dataclasses.replace(self._fields(), agent="agent\nwith\ttab\x01", ended="E"))
        path = os.path.join(self.directory, "T.run.json")
        registry.write_record(path, record, 4242)
        with open(path, encoding="utf-8") as handle:
            text = handle.read()
        self.assertTrue(text.endswith("\n"))
        self.assertEqual(json.loads(text)["agent"], "agent\nwith\ttab\x01")
        self.assertEqual(os.listdir(self.directory), ["T.run.json"])

    def test_carry_record_and_other_repo_guard(self) -> None:
        """Carry reads brief/role/launcher only from a record of the same checkout."""
        runfile = os.path.join(self.directory, "R.run.json")
        cwd = os.path.join(self.directory, "repo")
        os.makedirs(cwd)
        record = {"cwd": cwd, "brief": "/b.md", "role": "review", "launcher": "agent-codex"}
        with open(runfile, "w", encoding="utf-8") as handle:
            json.dump(record, handle)
        self.assertEqual(registry.carry_record(runfile, "R", cwd), "/b.md\nreview\nagent-codex")
        other = dict(record, cwd=os.path.join(self.directory, "other"))
        with open(runfile, "w", encoding="utf-8") as handle:
            json.dump(other, handle)
        capture = io.StringIO()
        with contextlib.redirect_stderr(capture):
            carried = registry.carry_record(runfile, "R", cwd)
        self.assertEqual(carried, "\n\n")
        self.assertIn("ignoring registry of R from another repo", capture.getvalue())
        self.assertEqual(registry.carry_record(os.path.join(self.directory, "missing.json"), "R", cwd), "\n\n")

    def test_resume_live_pid(self) -> None:
        """Only a running record with a real pid yields the live pid."""
        runfile = os.path.join(self.directory, "L.run.json")
        running = {"id": "L", "status": "running", "runner": os.getpid(), "pid": 12345}
        with open(runfile, "w", encoding="utf-8") as handle:
            json.dump(running, handle)
        lib_dir = str(ROOT / "lib")
        self.assertEqual(registry.resume_live_pid(runfile, lib_dir), "12345")
        running["status"] = "exit 0"
        with open(runfile, "w", encoding="utf-8") as handle:
            json.dump(running, handle)
        self.assertEqual(registry.resume_live_pid(runfile, lib_dir), "")


if __name__ == "__main__":
    unittest.main()
