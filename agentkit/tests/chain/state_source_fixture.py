"""Shared fixtures and directory setup for chain state-source tests."""

from __future__ import annotations

import importlib
import json
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Any, cast

from agentkit.shared.chain_state import (
    CHAIN_DIED,
    CODE_STAGE,
    DONE,
    FLAKY_FILE,
    HELD,
    JSON_SUFFIX,
    NAME_FIELD,
    PHASE_FIELD,
    PIPELINE_SUFFIX,
    READY,
    RUNNING,
    RUNS_DIR_ENV,
    SKIPPED,
    STAGES_FIELD,
    STATE_FIELD,
    STATUS_FIELD,
    TEST_VERDICT_FIELD,
    TEXT_ENCODING,
    VERDICT_FIELD,
)

__all__ = [
    "CHAIN_DIED",
    "CODE_STAGE",
    "DONE",
    "FLAKY_FILE",
    "FIXTURE",
    "GOLDENS",
    "HELD",
    "JSON_SUFFIX",
    "LIB",
    "NAME_FIELD",
    "PHASE_FIELD",
    "PIPELINE_SUFFIX",
    "READY",
    "ROOT",
    "RUNNING",
    "RUNS_DIR_ENV",
    "SKIPPED",
    "STAGES_FIELD",
    "STATE_FIELD",
    "STATUS_FIELD",
    "TEST_VERDICT_FIELD",
    "TEXT_ENCODING",
    "VERDICT_FIELD",
    "ChainStateDirsMixin",
    "chain_registry",
    "load_legacy_fixture",
]

ROOT = Path(__file__).resolve().parents[3]
LIB = ROOT / "lib"
if str(LIB) not in sys.path:
    sys.path.insert(0, str(LIB))
chain_registry = importlib.import_module("chain_registry")

FIXTURE = Path(__file__).resolve().parent / "fixtures" / "legacy-registry.json"
GOLDENS = Path(__file__).resolve().parent / "goldens"


def load_legacy_fixture() -> dict[str, Any]:
    """Load and return the checked-in sanitized legacy chain registry fixture.

    Returns:
        Parsed dictionary from ``fixtures/legacy-registry.json``.
    """
    return cast(dict[str, Any], json.loads(FIXTURE.read_text(encoding=TEXT_ENCODING)))


class ChainStateDirsMixin(unittest.TestCase):
    """Base test case with temporary runs/chains directories and record writers."""

    temporary: tempfile.TemporaryDirectory[str]
    repo: str
    runs: str
    chains: str

    def setUp(self) -> None:
        """Create isolated temporary repository, runs and chains directories."""
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.repo = self.temporary.name
        runs_path = Path(self.repo) / "runs"
        chains_path = runs_path / "chains"
        chains_path.mkdir(parents=True)
        self.runs = str(runs_path)
        self.chains = str(chains_path)

    def write_legacy(self, ident: str | None = None, **updates: object) -> tuple[dict[str, Any], str]:
        """Write a legacy chain registry record based on the sanitized fixture.

        Args:
            ident: Optional chain ID overriding the fixture's default ID.
            **updates: Additional fields merged into the fixture record before writing.

        Returns:
            Tuple of the written record dictionary and its JSON file path.
        """
        record = load_legacy_fixture()
        if ident is not None:
            record["id"] = ident
        record.update(updates)
        path = Path(self.chains) / f"{record['id']}{JSON_SUFFIX}"
        path.write_text(json.dumps(record), encoding=TEXT_ENCODING)
        return record, str(path)

    def write_pipeline(self, ident: str, payload: object) -> None:
        """Write raw text or JSON payload to ``<ident>.pipeline.json``.

        Args:
            ident: Chain identifier whose pipeline record file is written.
            payload: Raw string content or JSON-serializable object to persist.
        """
        text = payload if isinstance(payload, str) else json.dumps(payload)
        (Path(self.chains) / f"{ident}{PIPELINE_SUFFIX}").write_text(text, encoding=TEXT_ENCODING)

    def pipeline_payload(
        self,
        ident: str,
        state: str | None = None,
        stages: list[dict[str, Any]] | None = None,
        **extra: object,
    ) -> dict[str, Any]:
        payload: dict[str, Any] = dict(id=ident, **extra)
        if state is not None:
            payload[STATE_FIELD] = state
        if stages is not None:
            payload[STAGES_FIELD] = stages
        return payload

    def stage_record(self, name: str, status: str, **extra: object) -> dict[str, Any]:
        return dict(name=name, status=status, **extra)
