"""Unit tests for chain stage timing aggregation and the --timings summary."""

from __future__ import annotations

import datetime
import json
import os
import tempfile
import unittest
from typing import Any, cast
from unittest import mock

from agentkit.chain import state, timings
from agentkit.cli import pipeline


def _record(
    ident: str,
    started: datetime.datetime,
    ended: datetime.datetime,
    rows: list[dict[str, Any]] | None,
) -> dict[str, Any]:
    data: dict[str, Any] = {
        "id": ident,
        "state": "READY",
        "started": started.isoformat(),
        "ended": ended.isoformat(),
    }
    if rows is not None:
        data["timings"] = rows
    return data


def _row(stage: str, seconds: float) -> dict[str, Any]:
    return {
        "stage": stage,
        "start": "2026-01-01T00:00:00+00:00",
        "end": "2026-01-01T00:00:00+00:00",
        "seconds": seconds,
        "note": "",
    }


class TimingsSummaryTest(unittest.TestCase):
    """Summary grouping, median and window filter."""

    def setUp(self) -> None:
        """Create a temporary chain-records directory and fixed now."""
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.now = datetime.datetime(2026, 1, 2, 12, 0, tzinfo=datetime.UTC)

    def _write(self, record: dict[str, Any]) -> None:
        path = os.path.join(self.temp.name, str(record["id"]) + ".json")
        with open(path, "w", encoding="utf-8") as handle:
            json.dump(record, handle)

    def test_aggregates_stage_groups_and_median(self) -> None:
        """Group seconds sum by stage group and the median ignores rows without timings."""
        recent = self.now - datetime.timedelta(hours=2)
        self._write(
            _record(
                "A",
                recent,
                recent + datetime.timedelta(seconds=40),
                [
                    _row("code", 10),
                    _row("gate", 2),
                    _row("verify", 5),
                    _row("review", 4),
                    _row("fix", 3),
                    _row("test", 1),
                    _row("quality", 2),
                    _row("check", 6),
                    _row("join", 1),
                    _row("rebase", 1),
                    _row("pr", 1),
                ],
            )
        )
        second = self.now - datetime.timedelta(hours=3)
        self._write(
            _record(
                "B",
                second,
                second + datetime.timedelta(seconds=15),
                [
                    _row("code", 4),
                    _row("review", 2),
                ],
            )
        )
        no_timings = self.now - datetime.timedelta(hours=4)
        self._write(_record("C", no_timings, no_timings + datetime.timedelta(seconds=5), None))

        summary = timings.summarize(self.temp.name, since_hours=24, now=self.now)
        rows = {row["chain"]: row for row in summary["rows"]}
        self.assertEqual(list(rows), ["C", "B", "A"])
        self.assertEqual(
            (rows["A"]["code"], rows["A"]["verify"], rows["A"]["review"], rows["A"]["fix"]),
            (10.0, 5.0, 4.0, 3.0),
        )
        self.assertEqual(
            (rows["A"]["test/quality"], rows["A"]["check"], rows["A"]["other"], rows["A"]["total"]),
            (3.0, 6.0, 5.0, 40.0),
        )
        self.assertEqual((rows["B"]["code"], rows["B"]["other"], rows["B"]["total"]), (4.0, 0.0, 15.0))
        self.assertTrue(all(rows["C"][column] is None for column in timings.SUMMARY_COLUMNS))
        median = summary["median"]
        self.assertEqual(median["chain"], "median")
        self.assertEqual((median["code"], median["review"], median["fix"], median["total"]), (7.0, 3.0, 1.5, 27.5))

        text = timings.format_text(summary)
        self.assertIn("median", text)
        self.assertIn("-", text)
        as_json = json.loads(timings.format_json(summary))
        self.assertEqual(as_json["rows"], summary["rows"])

    def test_pr_stage_records_duration_and_refreshes_report(self) -> None:
        """record_pr measures from the recorded pr start and rewrites the report table."""
        runs = os.path.join(self.temp.name, "runs")
        chains = os.path.join(runs, "chains")
        os.makedirs(chains)
        logs_root = os.path.join(self.temp.name, "repo")
        os.makedirs(os.path.join(logs_root, "build", "logs"))
        started = self.now - datetime.timedelta(seconds=5)
        with open(os.path.join(chains, "PR1.json"), "w", encoding="utf-8") as handle:
            json.dump(
                {
                    "id": "PR1",
                    "state": "READY",
                    "started": started.isoformat(),
                    "ended": self.now.isoformat(),
                    "logs_root": logs_root,
                    "timings": [_row("code", 3)],
                },
                handle,
            )
        with open(os.path.join(logs_root, "build", "logs", "PR1.chain.md"), "w", encoding="utf-8") as handle:
            handle.write("# Chain PR1\n\nState: READY\n\n## Timings\n\n| old |\n")
        with mock.patch.dict(os.environ, {"AGENT_RUNS_DIR": runs}):
            state.init_pipeline("PR1")
            state.update_stage("PR1", "pr", status="running", started=started.isoformat(), ended=None)
            updated = state.record_pr("PR1", "pass", "https://example.test/pr/1")
            assert updated is not None
            stages = cast(list[dict[str, Any]], updated["stages"])
            pr_stage = next(s for s in stages if s["name"] == "pr")
            self.assertEqual(
                (pr_stage["status"], pr_stage["started"], pr_stage["url"]),
                ("pass", started.isoformat(), "https://example.test/pr/1"),
            )
            self.assertTrue(pr_stage["ended"])
            state.init_pipeline("PR2")
            self.assertIsNotNone(state.start_pr("PR2"))
            record2 = state.read_pipeline("PR2")
            assert record2 is not None
            stages2 = cast(list[dict[str, Any]], record2["stages"])
            pr2 = next(s for s in stages2 if s["name"] == "pr")
            self.assertEqual(pr2["status"], "running")
            self.assertTrue(pr2["started"])
            self.assertIsNone(state.start_pr("NOPE"))
            with open(os.path.join(chains, "PR1.json"), encoding="utf-8") as handle:
                saved = json.load(handle)
            pr_rows = [row for row in saved["timings"] if row["stage"] == "pr"]
            self.assertEqual(len(pr_rows), 1)
            self.assertGreaterEqual(pr_rows[0]["seconds"], 4.5)
            self.assertEqual(pr_rows[0]["start"], started.isoformat())
            with open(os.path.join(logs_root, "build", "logs", "PR1.chain.md"), encoding="utf-8") as handle:
                report = handle.read()
            self.assertIn("| pr |", report)
            self.assertIn("| code |", report)
            self.assertEqual(report.count("## Timings"), 1)

    def test_append_timing_keeps_existing_rows(self) -> None:
        """Appending a rerun timing row keeps earlier rows in order."""
        runs = os.path.join(self.temp.name, "runs-append")
        chains = os.path.join(runs, "chains")
        os.makedirs(chains)
        first = timings.make_row("code", start="2026-01-01T00:00:00+00:00", end="2026-01-01T00:00:03+00:00")
        with open(os.path.join(chains, "A1.json"), "w", encoding="utf-8") as handle:
            json.dump({"id": "A1", "state": "READY", "timings": [first]}, handle)
        second = timings.make_row("review", seconds=2, note="rerun")
        with mock.patch.dict(os.environ, {"AGENT_RUNS_DIR": runs}):
            saved = timings.append_timing("A1", second)
            self.assertEqual(saved, second)
            with open(os.path.join(chains, "A1.json"), encoding="utf-8") as handle:
                record = json.load(handle)
        self.assertEqual([row["stage"] for row in record["timings"]], ["code", "review"])
        self.assertEqual(record["timings"][0], first)

    def test_gate_only_rerun_failure_adds_no_stale_code_row(self) -> None:
        """A failed gate-only rerun appends no code/fix row from the original code start."""
        runs = os.path.join(self.temp.name, "runs")
        chains = os.path.join(runs, "chains")
        os.makedirs(chains)
        old_start = "2026-01-01T00:00:00+00:00"
        old_end = "2026-01-01T00:10:00+00:00"
        gate_end = "2026-01-01T03:00:00+00:00"
        with open(os.path.join(chains, "G1.json"), "w", encoding="utf-8") as handle:
            json.dump(
                {
                    "id": "G1",
                    "state": "READY",
                    "started": old_start,
                    "ended": old_end,
                    "timings": [
                        timings.make_row("code", start=old_start, end=old_end),
                        timings.make_row("gate", start=old_end, end=old_end, note="pass"),
                    ],
                },
                handle,
            )
        with mock.patch.dict(os.environ, {"AGENT_RUNS_DIR": runs}):
            state.init_pipeline("G1", fix_rounds=1)
            state.update_stage("G1", "code", status="running", started=old_start, ended=None)
            state.update_stage("G1", "code", status="pass", started=old_start, ended=old_end)
            code = pipeline.main(["stage", "G1", "code", "fail", "--ended", gate_end, "--edge", "acceptance-gate"])
            self.assertEqual(code, 0)
            with open(os.path.join(chains, "G1.json"), encoding="utf-8") as handle:
                saved = json.load(handle)
            self.assertEqual([row["stage"] for row in saved["timings"]], ["code", "gate"])

            state.init_pipeline("G2")
            state.update_stage("G2", "code", status="running", started=old_start, ended=None)
            with open(os.path.join(chains, "G2.json"), "w", encoding="utf-8") as handle:
                json.dump({"id": "G2", "state": "running", "started": old_start, "timings": []}, handle)
            code = pipeline.main(["stage", "G2", "code", "fail", "--ended", gate_end, "--edge", "acceptance-gate"])
            self.assertEqual(code, 0)
            with open(os.path.join(chains, "G2.json"), encoding="utf-8") as handle:
                saved = json.load(handle)
            self.assertEqual([row["stage"] for row in saved["timings"]], ["code"])
            self.assertEqual((saved["timings"][0]["start"], saved["timings"][0]["end"]), (old_start, gate_end))

    def test_since_filters_old_records(self) -> None:
        """The since window includes only chains started inside it."""
        old = self.now - datetime.timedelta(hours=48)
        self._write(_record("OLD", old, old + datetime.timedelta(seconds=10), [_row("code", 10)]))
        fresh = self.now - datetime.timedelta(hours=1)
        self._write(_record("NEW", fresh, fresh + datetime.timedelta(seconds=20), [_row("code", 20)]))

        default_rows = timings.summarize(self.temp.name, now=self.now)["rows"]
        self.assertEqual([row["chain"] for row in default_rows], ["NEW"])
        wide_rows = timings.summarize(self.temp.name, since_hours=72, now=self.now)["rows"]
        self.assertEqual([row["chain"] for row in wide_rows], ["OLD", "NEW"])
        narrow_rows = timings.summarize(self.temp.name, since_hours=0.5, now=self.now)["rows"]
        self.assertEqual(narrow_rows, [])


if __name__ == "__main__":
    unittest.main()
