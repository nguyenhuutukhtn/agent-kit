"""Unit tests for chain_registry liveness probing and dead-record persistence."""

from __future__ import annotations

import importlib
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest import mock

LIB = Path(__file__).resolve().parents[2] / "lib"
if str(LIB) not in sys.path:
    sys.path.insert(0, str(LIB))
chain_registry = importlib.import_module("chain_registry")


class ChainRegistryLivenessTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.dir = os.path.join(self.tmp.name, "chains")
        os.makedirs(self.dir)
        directory = mock.patch.object(chain_registry, "DIRECTORY", self.dir)
        directory.start()
        self.addCleanup(directory.stop)
        self.real_start = chain_registry.process_start(os.getpid())
        self.assertTrue(self.real_start)

    def _write(self, ident: str, **fields: object) -> str:
        record: dict[str, object] = {
            "id": ident,
            "state": "running",
            "root": self.tmp.name,
            "logs_root": self.tmp.name,
            "pid": os.getpid(),
            "pid_start": self.real_start,
        }
        record.update(fields)
        path = os.path.join(self.dir, ident + ".json")
        with open(path, "w", encoding="utf-8") as f:
            json.dump(record, f)
        return path

    def _disk(self, path: str) -> dict[str, object]:
        with open(path, encoding="utf-8") as f:
            return json.load(f)

    def test_probe_error_leaves_record_unchanged_and_unpersisted(self) -> None:
        path = self._write("unknown", pid_start="stale-start")
        with open(path, "rb") as f:
            before = f.read()
        with (
            mock.patch.object(chain_registry, "process_start", side_effect=OSError("ps failed")),
            mock.patch.object(chain_registry, "write") as write,
        ):
            record = chain_registry.read(path, persist_dead=True)
        self.assertEqual(record["state"], "running")
        write.assert_not_called()
        with open(path, "rb") as f:
            self.assertEqual(f.read(), before)
        with (
            mock.patch.object(chain_registry.os, "kill", side_effect=PermissionError),
            mock.patch.object(chain_registry, "write") as write,
        ):
            record = chain_registry.read(path, persist_dead=True)
        self.assertEqual(record["state"], "running")
        write.assert_not_called()
        with open(path, "rb") as f:
            self.assertEqual(f.read(), before)

    def test_dead_pid_is_persisted_once(self) -> None:
        path = self._write("dead", pid=99999999, pid_start="old-start")
        with mock.patch.object(chain_registry, "write", wraps=chain_registry.write) as write:
            record = chain_registry.read(path)
            self.assertEqual(record["state"], "NEEDS-PM: chain died")
            self.assertEqual(self._disk(path)["state"], "running")
            write.assert_not_called()
            persisted = chain_registry.read(path, persist_dead=True)
            self.assertEqual(persisted["state"], "NEEDS-PM: chain died")
            self.assertEqual(self._disk(path)["state"], "NEEDS-PM: chain died")
            self.assertFalse(chain_registry.persist_dead("dead", path))
            self.assertEqual(write.call_count, 1)

    def test_reused_pid_is_dead(self) -> None:
        path = self._write("reused", pid=os.getpid(), pid_start="older-process")
        record = chain_registry.read(path)
        self.assertEqual(record["state"], "NEEDS-PM: chain died")
        self.assertTrue(chain_registry.persist_dead("reused", path))
        self.assertEqual(self._disk(path)["state"], "NEEDS-PM: chain died")

    def test_concurrent_chain_write_wins_over_persist(self) -> None:
        path = self._write("race", pid=os.getpid(), pid_start="stale-start")
        real_probe = chain_registry.probe
        calls: list[int] = []

        def probe(pid: object, started: object) -> bool | None:
            if not calls:
                calls.append(1)
                updated: dict[str, object] = {
                    "id": "race",
                    "state": "running",
                    "root": self.tmp.name,
                    "logs_root": self.tmp.name,
                    "pid": os.getpid(),
                    "pid_start": self.real_start,
                    "phase": "review",
                }
                with open(path, "w", encoding="utf-8") as f:
                    json.dump(updated, f)
                return False
            return real_probe(pid, started)

        with mock.patch.object(chain_registry, "probe", side_effect=probe):
            chain_registry.read(path, persist_dead=True)
        disk = self._disk(path)
        self.assertEqual(disk["state"], "running")
        self.assertEqual(disk["phase"], "review")
        self.assertEqual(disk["pid_start"], self.real_start)


if __name__ == "__main__":
    unittest.main()
