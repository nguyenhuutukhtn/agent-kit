"""Tests for the typed run, chain and check record models, schema snapshots and writers."""

from __future__ import annotations

import importlib
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Any, cast
from unittest import mock

from agentkit.cli import check_detach
from agentkit.shared import records
from agentkit.shared import run_record as legacy_run_record

ROOT = Path(__file__).resolve().parents[3]
FIXTURES = Path(__file__).resolve().parent / "fixtures" / "records"
SCHEMAS = Path(__file__).resolve().parent / "schemas"
LIB = ROOT / "lib"
if str(LIB) not in sys.path:
    sys.path.insert(0, str(LIB))
chain_registry = importlib.import_module("chain_registry")

SCHEMA_MODELS = (
    ("run_record", records.RunRecord),
    ("chain_record", records.ChainRecord),
    ("check_record", records.CheckRecord),
)


def _fixture(name: str) -> tuple[str, dict[str, Any]]:
    text = (FIXTURES / name).read_text(encoding="utf-8")
    return text, json.loads(text)


def _same_order(left: Any, right: Any) -> bool:
    if isinstance(left, dict) and isinstance(right, dict):
        left_map = cast(dict[str, Any], left)
        right_map = cast(dict[str, Any], right)
        if list(left_map) != list(right_map):
            return False
        return all(_same_order(left_map[key], right_map[key]) for key in left_map)
    if isinstance(left, list) and isinstance(right, list):
        left_list = cast(list[Any], left)
        right_list = cast(list[Any], right)
        return len(left_list) == len(right_list) and all(
            _same_order(a, b) for a, b in zip(left_list, right_list, strict=True)
        )
    return bool(left == right)


def _compact(value: Any) -> str:
    return json.dumps(value, sort_keys=True, separators=(",", ":"))


def _schema_text(schema: dict[str, Any]) -> str:
    lines = ["{"]
    top_keys = sorted(schema)
    for top_index, top_key in enumerate(top_keys):
        top_comma = "," if top_index < len(top_keys) - 1 else ""
        value = schema[top_key]
        if top_key == "$defs":
            lines.append('  "$defs": {')
            definitions = sorted(cast(dict[str, Any], value).items())
            for def_index, (name, definition) in enumerate(definitions):
                def_comma = "," if def_index < len(definitions) - 1 else ""
                lines.append("    " + json.dumps(name) + ": {")
                definition_map = cast(dict[str, Any], definition)
                inner_keys = sorted(definition_map)
                for inner_index, inner_key in enumerate(inner_keys):
                    inner_comma = "," if inner_index < len(inner_keys) - 1 else ""
                    inner_value = definition_map[inner_key]
                    if inner_key == "properties":
                        lines.append('      "properties": {')
                        entries = sorted(cast(dict[str, Any], inner_value).items())
                        for entry_index, (entry_name, entry_value) in enumerate(entries):
                            entry_comma = "," if entry_index < len(entries) - 1 else ""
                            lines.append(
                                "        " + json.dumps(entry_name) + ": " + _compact(entry_value) + entry_comma
                            )
                        lines.append("      }" + inner_comma)
                    else:
                        lines.append("      " + json.dumps(inner_key) + ": " + _compact(inner_value) + inner_comma)
                lines.append("    }" + def_comma)
            lines.append("  }" + top_comma)
        elif top_key == "properties":
            lines.append('  "properties": {')
            entries = sorted(cast(dict[str, Any], value).items())
            for entry_index, (entry_name, entry_value) in enumerate(entries):
                entry_comma = "," if entry_index < len(entries) - 1 else ""
                lines.append("    " + json.dumps(entry_name) + ": " + _compact(entry_value) + entry_comma)
            lines.append("  }" + top_comma)
        else:
            lines.append("  " + json.dumps(top_key) + ": " + _compact(value) + top_comma)
    lines.append("}")
    return "\n".join(lines) + "\n"


class RecordModelTest(unittest.TestCase):
    """Schema snapshots, round-trips, preservation and malformed reader behaviour."""

    def test_schema_snapshots_match_models(self) -> None:
        """The checked-in JSON Schema snapshots match the three dataclass models."""
        try:
            from pydantic import TypeAdapter
        except ImportError:
            self.skipTest("pydantic is only installed in the test environment")
        for name, model in SCHEMA_MODELS:
            schema = TypeAdapter(model).json_schema()
            actual = _schema_text(schema)
            snapshot = SCHEMAS / (name + ".schema.json")
            self.assertTrue(snapshot.is_file(), f"missing schema snapshot {snapshot}")
            self.assertEqual(actual, snapshot.read_text(encoding="utf-8"), name)

    def test_real_records_round_trip(self) -> None:
        """Captured run, hook, chain and check records parse and dump byte-identically."""
        cases = (
            ("run-record.json", records.RunRecord),
            ("hook-run-record.json", records.RunRecord),
            ("chain-record.json", records.ChainRecord),
            ("check-record.json", records.CheckRecord),
            ("check-fail-record.json", records.CheckRecord),
        )
        for name, model in cases:
            text, raw = _fixture(name)
            parsed = model.parse(text)
            self.assertIsNotNone(parsed, name)
            assert parsed is not None
            dumped = parsed.dump()
            self.assertTrue(_same_order(dumped, raw), name)
            self.assertEqual(json.dumps(dumped), json.dumps(raw), name)

    def test_writer_bytes_match_old_writers(self) -> None:
        """Chain and check writers keep the old bytes, keys, types and order for captured inputs."""
        with tempfile.TemporaryDirectory() as temporary, mock.patch.object(chain_registry, "DIRECTORY", temporary):
            _, raw_chain = _fixture("chain-record.json")
            chain_registry.write(raw_chain)
            path = Path(temporary) / (raw_chain["id"] + ".json")
            self.assertEqual(path.read_bytes(), json.dumps(raw_chain).encode("utf-8"))
            self.assertEqual(chain_registry.read(str(path), check_live=False), raw_chain)
        for name in ("check-record.json", "check-fail-record.json"):
            with tempfile.TemporaryDirectory() as temporary:
                _, raw_check = _fixture(name)
                with mock.patch.dict(os.environ, {"AGENT_RUNS_DIR": temporary}):
                    check_detach.write(raw_check)
                    path = Path(temporary) / "checks" / (raw_check["id"] + ".json")
                    self.assertEqual(path.read_bytes(), json.dumps(raw_check).encode("utf-8"))
                    self.assertEqual(check_detach.read(raw_check["id"]), raw_check)

    def test_extra_fields_keep_position_on_read_modify_write(self) -> None:
        """Unknown fields survive read-modify-write in their original key positions."""
        raw = {
            "id": "X",
            "futureTop": {"keep": True},
            "repo": "r",
            "state": "running",
            "pid": 1,
            "started": "s",
            "phase": "code",
            "root": "root",
            "logs_root": "root",
            "futureTail": [1, 2],
        }
        with tempfile.TemporaryDirectory() as temporary:
            path = os.path.join(temporary, "X.json")
            with mock.patch.object(chain_registry, "DIRECTORY", temporary):
                chain_registry.write(raw)
                loaded = chain_registry.read(path, check_live=False)
                assert loaded is not None
                loaded["state"] = "READY"
                chain_registry.write(loaded)
                with open(path, encoding="utf-8") as handle:
                    stored = json.load(handle)
        expected_keys = list(raw)
        self.assertEqual(list(stored), expected_keys)
        self.assertEqual(stored["state"], "READY")
        self.assertEqual(stored["futureTop"], {"keep": True})
        self.assertEqual(stored["futureTail"], [1, 2])
        self.assertEqual(list(stored)[1], "futureTop")
        self.assertEqual(list(stored)[-1], "futureTail")
        model = records.ChainRecord.parse(json.dumps(raw))
        assert model is not None
        model.state = "READY"
        self.assertEqual(list(model.dump()), expected_keys)
        self.assertEqual(model.dump()["futureTop"], {"keep": True})

    def test_malformed_records_return_none_without_traceback(self) -> None:
        """Malformed JSON and non-object records are skipped by the model and owned readers."""
        for text in ("{bad", "", "[]", "null", "3"):
            self.assertIsNone(records.ChainRecord.parse(text))
            self.assertIsNone(records.CheckRecord.parse(text))
            self.assertIsNone(records.RunRecord.parse(text))
            legacy_parse = cast(Any, legacy_run_record.RunRecord).parse
            self.assertEqual(legacy_parse(text).data, {})
        with tempfile.TemporaryDirectory() as temporary:
            chain_path = os.path.join(temporary, "bad.json")
            check_path = os.path.join(temporary, "checks", "bad.json")
            os.makedirs(os.path.dirname(check_path), exist_ok=True)
            for content in ("{bad", "[]", "null", "3"):
                Path(chain_path).write_text(content, encoding="utf-8")
                Path(check_path).write_text(content, encoding="utf-8")
                self.assertIsNone(chain_registry.read(chain_path, check_live=False))
                with mock.patch.dict(os.environ, {"AGENT_RUNS_DIR": temporary}):
                    self.assertIsNone(check_detach.read("bad"))
            Path(chain_path).write_text('{"id": "bad"}', encoding="utf-8")
            self.assertIsNone(chain_registry.read(chain_path, check_live=True))
            self.assertEqual(chain_registry.read(chain_path, check_live=False), {"id": "bad"})
            Path(check_path).write_text('{"id": "other"}', encoding="utf-8")
            with mock.patch.dict(os.environ, {"AGENT_RUNS_DIR": temporary}):
                self.assertIsNone(check_detach.read("bad"))
            Path(chain_path).write_text("[]", encoding="utf-8")
            self.assertIsNone(cast(Any, check_detach)._chain_state("bad"))
            Path(chain_path).write_bytes(b"\xff")
            Path(check_path).write_bytes(b"\xff")
            self.assertIsNone(chain_registry.read(chain_path, check_live=False))
            self.assertIsNone(cast(Any, check_detach)._chain_state("bad"))
            with mock.patch.dict(os.environ, {"AGENT_RUNS_DIR": temporary}):
                self.assertIsNone(check_detach.read("bad"))

    def test_old_writer_records_read_by_new_model(self) -> None:
        """Old records with missing optional fields and old nested attempts still parse and dump."""
        minimal_chain = (
            '{"id":"OLD","state":"running","pid":99999999,"pid_start":"x","root":"<ROOT>","logs_root":"<ROOT>"}'
        )
        parsed = records.ChainRecord.parse(minimal_chain)
        assert parsed is not None
        self.assertEqual(parsed.dump(), json.loads(minimal_chain))
        self.assertEqual(cast(Any, parsed).id, "OLD")
        attempt_chain = (
            '{"id":"OLD2","state":"READY","repo":"r","root":"r","roots":["r"],"logs_root":"r",'
            '"pid":1,"pid_start":"s","pool":"p","owns":[],"owns_raw":[],"brief":"b",'
            '"started":"t","phase":"done","review_attempts":[{"reviewer":"w","start":"t","end":null,'
            '"elapsed":null,"end_reason":null,"verdict":null,"archive":null}]}'
        )
        parsed_attempt = records.ChainRecord.parse(attempt_chain)
        assert parsed_attempt is not None
        self.assertEqual(parsed_attempt.dump(), json.loads(attempt_chain))
        self.assertEqual(list(parsed_attempt.dump()), list(json.loads(attempt_chain)))
        self.assertNotIn("effort", parsed_attempt.dump()["review_attempts"][0])
        minimal_check = '{"id":"C","repo":"r","state":"running","pid":1,"started":"s"}'
        parsed_check = records.CheckRecord.parse(minimal_check)
        assert parsed_check is not None
        self.assertEqual(parsed_check.dump(), json.loads(minimal_check))
        run_text, _ = _fixture("run-record.json")
        legacy_type = cast(Any, legacy_run_record.RunRecord)
        legacy = legacy_type.parse(run_text)
        self.assertEqual(legacy.text("id"), "AK-verdict-one")
        self.assertTrue(legacy.belongs_to("<HOME>/Projects/personal/agent-kit-AK-verdict-one"))

    def test_no_type_coercion_and_exclude_unset(self) -> None:
        """Values keep their original JSON types and unset fields are not emitted."""
        raw = '{"id":"T","repo":"r","state":"running","pid":"42","started":"s","finished":null,"log":"l","pr_url":null}'
        parsed = records.CheckRecord.parse(raw)
        assert parsed is not None
        self.assertEqual(cast(Any, parsed).pid, "42")
        self.assertEqual(parsed.dump(), json.loads(raw))
        self.assertEqual(list(parsed.dump()), list(json.loads(raw)))
        partial = records.CheckRecord.from_data({"id": "T", "state": "running"})
        self.assertEqual(partial.dump(), {"id": "T", "state": "running"})
        constructor = cast(Any, records.CheckRecord)
        constructed = constructor(
            id="T",
            repo="r",
            state="running",
            pid=1,
            started="s",
            finished=None,
            log="l",
            pr_url=None,
        )
        self.assertEqual(
            list(constructed.dump()), ["id", "repo", "state", "pid", "started", "finished", "log", "pr_url"]
        )


if __name__ == "__main__":
    unittest.main()
