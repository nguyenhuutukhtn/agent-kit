"""Unit tests for agent-run registry fields and bootstrap archive edge cases."""

from __future__ import annotations

import dataclasses
import json
import os
import tempfile
import unittest
from unittest import mock

from agentkit.supervisor import bootstrap, registry


class RegistryFieldsTest(unittest.TestCase):
    """Registry records keep the agent-run activity fields and omit empty optionals."""

    def setUp(self) -> None:
        """Create a temporary directory for record writes."""
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.directory = self.temporary.name

    def _fields(self) -> registry.RecordFields:
        return registry.RecordFields(
            run_id="R",
            agent="deepcode",
            pid=10,
            runner=11,
            cwd="/repo",
            started="2026-01-01T00:00:00+0000",
            log="/repo/build/logs/R.log",
            status="exit 0",
        )

    def test_role_and_activity_fields_recorded(self) -> None:
        """Role, model, effort, capMinutes, provider and launcher reach the record."""
        record = registry.build_record(
            dataclasses.replace(
                self._fields(),
                role="qc",
                model="review-model",
                effort="high",
                minutes="7",
                provider="gw",
                launcher="agent-codex",
                brief="/repo/build/logs/R.brief.md",
            )
        )
        self.assertEqual(record["role"], "qc")
        self.assertEqual(record["model"], "review-model")
        self.assertEqual(record["effort"], "high")
        self.assertEqual(record["capMinutes"], 7)
        self.assertEqual(record["provider"], "gw")
        self.assertEqual(record["launcher"], "agent-codex")
        self.assertEqual(record["brief"], "/repo/build/logs/R.brief.md")

    def test_role_after_minutes(self) -> None:
        """A role supplied after --minutes is recorded with the cap."""
        record = registry.build_record(dataclasses.replace(self._fields(), minutes="1", role="qc"))
        self.assertEqual((record["role"], record["capMinutes"]), ("qc", 1))

    def test_plain_record_omits_model_and_effort_and_keeps_order(self) -> None:
        """A default run has no model/effort keys and keeps the documented key order."""
        record = registry.build_record(
            dataclasses.replace(self._fields(), ended="2026-01-01T00:01:00+0000", minutes="20")
        )
        self.assertEqual(
            list(record),
            ["id", "agent", "pid", "runner", "cwd", "started", "log", "status", "ended", "capMinutes"],
        )
        self.assertNotIn("model", record)
        self.assertNotIn("effort", record)
        self.assertEqual(record["capMinutes"], 20)

    def test_effort_without_model_keeps_model_absent(self) -> None:
        """An explicit effort does not add an empty model key."""
        record = registry.build_record(dataclasses.replace(self._fields(), effort="low"))
        self.assertEqual(record["effort"], "low")
        self.assertNotIn("model", record)

    def test_activity_record_is_valid_json(self) -> None:
        """Records with activity keys write as valid JSON with the extra fragment applied."""
        record = registry.build_record(
            dataclasses.replace(
                self._fields(),
                model="review-model",
                effort="high",
                minutes="7",
                record_extra=registry.record_extra_fragment("{}"),
            )
        )
        path = os.path.join(self.directory, "R.run.json")
        registry.write_record(path, record, 4242)
        with open(path, encoding="utf-8") as handle:
            loaded = json.load(handle)
        self.assertEqual((loaded["model"], loaded["effort"], loaded["capMinutes"]), ("review-model", "high", 7))


class ArchiveEdgeTest(unittest.TestCase):
    """Bootstrap archive failures stay non-fatal and collisions keep the previous copy."""

    def setUp(self) -> None:
        """Create a temporary runs directory."""
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.runs = os.path.join(self.temporary.name, "runs")
        os.makedirs(self.runs)

    def test_archive_failure_does_not_raise_or_drop_record(self) -> None:
        """An archive move failure leaves the source record in place and returns zero moves."""
        path = os.path.join(self.runs, "OLD.run.json")
        with open(path, "w", encoding="utf-8") as handle:
            json.dump({"status": "exit 0", "ended": "2000-01-01T00:00:00+0000"}, handle)
        os.utime(path, (946684800, 946684800))
        with mock.patch.object(bootstrap, "_move_to_archive", side_effect=PermissionError("denied")):
            moved = bootstrap.archive_old_records(self.runs, now=1_800_000_000.0)
        self.assertEqual(moved, 0)
        self.assertTrue(os.path.isfile(path))

    def test_archive_collision_preserves_previous_record_name(self) -> None:
        """A collision keeps the first archived record and stores the new one with its timestamp."""
        archive = os.path.join(self.runs, "archive")
        os.makedirs(archive)
        old_path = os.path.join(self.runs, "OLD.run.json")
        with open(old_path, "w", encoding="utf-8") as handle:
            json.dump({"status": "exit 0", "ended": "2000-01-01T00:00:00+0000"}, handle)
        os.utime(old_path, (946684800, 946684800))
        with open(os.path.join(archive, "OLD.run.json"), "w", encoding="utf-8") as handle:
            json.dump({"status": "exit 1", "ended": "2000-01-01T00:00:00+0000"}, handle)
        moved = bootstrap.archive_old_records(self.runs, now=1_800_000_000.0)
        self.assertEqual(moved, 1)
        self.assertFalse(os.path.exists(old_path))
        with open(os.path.join(archive, "OLD.run.json"), encoding="utf-8") as handle:
            self.assertEqual(json.load(handle)["status"], "exit 1")
        self.assertTrue(os.path.isfile(os.path.join(archive, "OLD-20000101T000000+0000.run.json")))


if __name__ == "__main__":
    unittest.main()
