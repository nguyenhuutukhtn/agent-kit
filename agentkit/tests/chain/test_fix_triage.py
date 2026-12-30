"""Unit tests for fix-round triage, Owns/hunk selection, PM overrides, and follow-up pruning."""

from __future__ import annotations

import importlib.util
import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Any

from agentkit.brief.markdown import header_segment
from agentkit.brief.owns import owns_paths
from agentkit.chain import fix_triage
from agentkit.tests.chain.chain_fixture import ChainFixture

REPO_ROOT = Path(__file__).resolve().parents[3]
REVIEW_LEVELS_PATH = REPO_ROOT / "lib" / "review_levels.py"


def _load_review_levels() -> Any:
    spec = importlib.util.spec_from_file_location("agentkit_review_levels_test", REVIEW_LEVELS_PATH)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def _brief_owns(brief_text: str) -> tuple[str, ...]:
    return tuple(owns_paths(header_segment(brief_text, "Owns") or ""))


class FixTriageUnitTest(unittest.TestCase):
    """Tests pure finding triage rules, diff hunk margins, and override matching."""

    def test_in_scope_picks_blocks_and_nearby_owned_should_and_note(self) -> None:
        """in-scope selects BLOCKs plus owned SHOULD/NOTE within +/- 20 lines of diff hunks."""
        owns = _brief_owns("# T1\nOwns: `src/app.py`, `src/utils/`\n")
        diff_text = (
            "diff --git a/src/app.py b/src/app.py\n"
            "--- a/src/app.py\n"
            "+++ b/src/app.py\n"
            "@@ -50,2 +50,4 @@\n"
            "+line50\n+line51\n+line52\n+line53\n"
        )
        hunks = fix_triage.parse_diff_hunks(diff_text)
        findings = fix_triage.parse_findings_text(
            "\n".join(
                [
                    "other/outside.py:5 — BLOCK: critical bug",
                    "src/app.py:30 — SHOULD: upper boundary minus 20",
                    "src/app.py:73 — NOTE: lower boundary plus 20",
                    "src/app.py:29 — SHOULD: one line outside margin",
                    "src/app.py:74 — NOTE: one line past margin",
                ]
            )
        )
        scope = fix_triage.TriageScope(fix_scope="in-scope", owns=owns, diff_hunks=hunks)
        triage = fix_triage.triage_findings(findings, scope=scope)
        self.assertEqual(
            [item.prompt_line for item in triage.picked],
            [
                "other/outside.py:5 — critical bug",
                "src/app.py:30 — SHOULD: upper boundary minus 20",
                "src/app.py:73 — NOTE: lower boundary plus 20",
            ],
        )
        self.assertEqual(
            [item.canonical for item in triage.followups],
            [
                "src/app.py:29 — SHOULD: one line outside margin",
                "src/app.py:74 — NOTE: one line past margin",
            ],
        )
        self.assertEqual(triage.unmatched_overrides, [])
        self.assertFalse(triage.used_override)

    def test_out_of_owns_should_is_excluded_even_when_in_diff_hunks(self) -> None:
        """SHOULD/NOTE outside Owns stay follow-ups even when their lines are in the diff."""
        owns = _brief_owns("# T1\nOwns: `src/owned.py`\n")
        hunks = {"src/owned.py": [(10, 12)], "src/foreign.py": [(10, 12)]}
        findings = fix_triage.parse_findings_text(
            "\n".join(
                [
                    "src/owned.py:10 — BLOCK: fix contract",
                    "src/owned.py:11 — SHOULD: simplify loop",
                    "src/foreign.py:11 — SHOULD: tidy unrelated file",
                    "src/foreign.py:12 — NOTE: unrelated nit",
                ]
            )
        )
        scope = fix_triage.TriageScope(fix_scope="in-scope", owns=owns, diff_hunks=hunks)
        triage = fix_triage.triage_findings(findings, scope=scope)
        self.assertEqual(
            [item.canonical for item in triage.picked],
            [
                "src/owned.py:10 — BLOCK: fix contract",
                "src/owned.py:11 — SHOULD: simplify loop",
            ],
        )
        self.assertEqual(
            [item.canonical for item in triage.followups],
            [
                "src/foreign.py:11 — SHOULD: tidy unrelated file",
                "src/foreign.py:12 — NOTE: unrelated nit",
            ],
        )

    def test_block_scope_excludes_in_scope_should_and_note(self) -> None:
        """fix_scope=block sends only BLOCK findings into the fix prompt."""
        owns = _brief_owns("# T1\nOwns: `src/owned.py`\n")
        hunks = {"src/owned.py": [(10, 15)]}
        findings = fix_triage.parse_findings_text(
            "src/owned.py:10 — BLOCK: must fix\nsrc/owned.py:12 — SHOULD: nice cleanup\n"
        )
        scope = fix_triage.TriageScope(fix_scope="block", owns=owns, diff_hunks=hunks)
        triage = fix_triage.triage_findings(findings, scope=scope)
        self.assertEqual([item.canonical for item in triage.picked], ["src/owned.py:10 — BLOCK: must fix"])
        self.assertEqual([item.canonical for item in triage.followups], ["src/owned.py:12 — SHOULD: nice cleanup"])

    def test_override_replaces_whole_pick_blocks_included(self) -> None:
        """PM override replaces every auto-picked finding, including omitting BLOCKs."""
        findings = fix_triage.parse_findings_text(
            "\n".join(
                [
                    "src/a.py:10 — BLOCK: major issue",
                    "src/a.py:15 — SHOULD: clean helper",
                    "src/b.py:20 — NOTE: rename local",
                ]
            )
        )
        scope = fix_triage.TriageScope(fix_scope="in-scope", owns=("src/a.py",), diff_hunks={"src/a.py": [(10, 20)]})
        triage = fix_triage.triage_findings(
            findings,
            scope=scope,
            override_lines=["src/b.py:20 — NOTE: rename local"],
        )
        self.assertTrue(triage.used_override)
        self.assertEqual([item.canonical for item in triage.picked], ["src/b.py:20 — NOTE: rename local"])
        self.assertEqual([item.canonical for item in triage.followups], ["src/a.py:15 — SHOULD: clean helper"])
        self.assertEqual(triage.unmatched_overrides, [])

    def test_unmatched_override_lines_are_ignored_and_logged(self) -> None:
        """Override lines not matching a canonical finding line are logged and ignored."""
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            logs_dir = root / "build" / "logs"
            logs_dir.mkdir(parents=True)
            rldir = root / "rl"
            rldir.mkdir()
            (rldir / "rl.block").write_text("src/a.py:10 — major issue\n", encoding="utf-8")
            (rldir / "rl.other").write_text("src/a.py:15 — SHOULD: clean helper\n", encoding="utf-8")
            (logs_dir / "T1.fix-pick.txt").write_text(
                "src/a.py:15 — SHOULD: clean helper\nsrc/a.py:10 — major issue\nsrc/missing.py:99 — BLOCK: invented\n",
                encoding="utf-8",
            )
            out_path = root / "findings.txt"
            proc = subprocess.run(
                [
                    sys.executable,
                    "-m",
                    "agentkit.chain.fix_triage",
                    "pick",
                    str(root),
                    "T1",
                    str(rldir),
                    "",
                    str(root),
                    "main",
                    "in-scope",
                    str(out_path),
                    "--include-review",
                    "1",
                ],
                cwd=str(REPO_ROOT),
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(out_path.read_text(encoding="utf-8"), "src/a.py:15 — SHOULD: clean helper\n")
            self.assertEqual(proc.stdout.strip(), "1 1")
            self.assertIn("fix-pick: unmatched override line (ignored): src/a.py:10 — major issue", proc.stderr)
            self.assertIn(
                "fix-pick: unmatched override line (ignored): src/missing.py:99 — BLOCK: invented",
                proc.stderr,
            )

    def test_symlink_override_is_refused(self) -> None:
        """A symlink at build/logs/<ID>.fix-pick.txt is refused safely."""
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            logs_dir = root / "build" / "logs"
            logs_dir.mkdir(parents=True)
            target = root / "outside.txt"
            target.write_text("src/a.py:1 — BLOCK: x\n", encoding="utf-8")
            os.symlink(target, logs_dir / "T1.fix-pick.txt")
            with self.assertRaises(ValueError):
                fix_triage.read_override_lines(str(root), "T1")

    def test_drop_picked_prunes_only_picked_non_block_followups(self) -> None:
        """review_levels.drop_picked removes picked SHOULD/NOTE while keeping unpicked and BLOCK rows."""
        review_levels = _load_review_levels()
        with tempfile.TemporaryDirectory() as directory:
            seen_path = Path(directory) / "rl.seen"
            seen_path.write_text(
                "BLOCK\t0\tsrc/a.py:10 — bug\n"
                "SHOULD\t0\tsrc/a.py:12 — SHOULD: picked nit\n"
                "NOTE\t0\tsrc/b.py:5 — NOTE: deferred nit\n",
                encoding="utf-8",
            )
            review_levels.drop_picked(directory, ["src/a.py:10 — bug", "src/a.py:12 — SHOULD: picked nit"])
            remaining = seen_path.read_text(encoding="utf-8").splitlines()
            self.assertEqual(
                remaining,
                [
                    "BLOCK\t0\tsrc/a.py:10 — bug",
                    "NOTE\t0\tsrc/b.py:5 — NOTE: deferred nit",
                ],
            )
            summary_text = review_levels.summary(directory, "READY (1 fix round)")
            self.assertIn("- src/b.py:5 — NOTE: deferred nit", summary_text)
            self.assertNotIn("picked nit", summary_text)


class FixTriageChainIntegrationTest(unittest.TestCase):
    """End-to-end chain fixture checks for verdict invariance, in-scope triage, and 3 fix rounds."""

    def setUp(self) -> None:
        """Create an isolated chain fixture with scripted reviewer responses."""
        self.fixture = ChainFixture()
        self.addCleanup(self.fixture.cleanup)
        self._install_sequenced_fake()

    def _install_sequenced_fake(self) -> None:
        fake_path = self.fixture.bin / "fake"
        fake_path.write_text(
            f"""#!/usr/bin/env bash
name=${{0##*/}}
printf '%s' "$name" >> "{self.fixture.root}/calls"
for arg in "$@"; do printf '\\t%s' "$arg" >> "{self.fixture.root}/calls"; done
printf '\\n' >> "{self.fixture.root}/calls"
case $name in
  agent-agy|agent-deepseek|agent-codex|agent-claude|agent-opencode)
    id=${{1:-}}
    case $id in
      *-review)
        count=0; [[ -f "{self.fixture.root}/rev-count" ]] && count=$(cat "{self.fixture.root}/rev-count")
        count=$((count + 1)); echo "$count" > "{self.fixture.root}/rev-count"
        mkdir -p build/logs
        echo 'session: abc' > "build/logs/$id.log"
        cat "${{REVIEW_SEQ_DIR}}/$count" > "build/logs/$id.out"
        ;;
      *-test)
        mkdir -p build/logs
        printf 'VERDICT: PASS\\n' > "build/logs/$id.out"
        ;;
      *)
        if [[ -n ${{CODER_SCRIPT:-}} ]]; then bash "$CODER_SCRIPT" "$@"; fi
        ;;
    esac ;;
  agent-route)
    cp "$2" "{self.fixture.root}/routed.txt"
    if [[ -n ${{FIX_SCRIPT:-}} ]]; then bash "$FIX_SCRIPT" "$@"; fi
    exit 0 ;;
  agent-task) exit 0 ;;
  agent-notify) exit 0 ;;
  agent-status) echo "${{1:-}} exit 0"; exit 0 ;;
esac
""",
            encoding="utf-8",
        )
        fake_path.chmod(0o755)

    def _write_seq(self, outputs: list[str]) -> Path:
        seq_dir = self.fixture.root / "seq"
        seq_dir.mkdir(exist_ok=True)
        for index, content in enumerate(outputs, 1):
            (seq_dir / str(index)).write_text(content, encoding="utf-8")
        return seq_dir

    def test_in_scope_should_only_does_not_start_fix_round(self) -> None:
        """A review with only in-scope SHOULD/NOTE passes without triggering a fix round."""
        self.fixture.write_brief("# T\nOwns: `tracked`\n\n## Verify\n```sh\ntrue\n```\n")
        coder = self.fixture.root / "coder.sh"
        coder.write_text("echo edited >> tracked\n", encoding="utf-8")
        seq = self._write_seq(["tracked:1 — SHOULD: rename line\nVERDICT: FIX\n"])
        proc = self.fixture.run(
            self.fixture.command("T", extra=["--reviewer", "deepseek", "--no-tester"]),
            extra_env={"CODER_SCRIPT": str(coder), "REVIEW_SEQ_DIR": str(seq)},
        )
        self.assertEqual(proc.returncode, 0, proc.stderr + proc.stdout)
        self.assertFalse((self.fixture.root / "routed.txt").exists())
        summary = (self.fixture.repo / "build" / "logs" / "T.chain.md").read_text(encoding="utf-8")
        self.assertIn("State: READY", summary)
        self.assertIn("- tracked:1 — SHOULD: rename line", summary)

    def test_in_scope_should_sent_to_fix_and_only_leftover_noted(self) -> None:
        """BLOCK + in-scope SHOULD go to the fix prompt; fixed SHOULD leaves Follow-ups."""
        self.fixture.write_brief("# T\nOwns: `tracked`\n\n## Verify\n```sh\ntrue\n```\n")
        coder = self.fixture.root / "coder.sh"
        coder.write_text("echo edited >> tracked\n", encoding="utf-8")
        seq = self._write_seq(
            [
                "tracked:1 — BLOCK: wrong value\n"
                "tracked:2 — SHOULD: polish owned line\n"
                "other.txt:1 — SHOULD: out of owns\n"
                "VERDICT: FIX\n",
                "VERDICT: PASS\n",
            ]
        )
        proc = self.fixture.run(
            self.fixture.command("T", extra=["--reviewer", "deepseek", "--no-tester"]),
            extra_env={"CODER_SCRIPT": str(coder), "REVIEW_SEQ_DIR": str(seq), "FIX_SCOPE": "in-scope"},
        )
        self.assertEqual(proc.returncode, 0, proc.stderr + proc.stdout)
        routed = (self.fixture.root / "routed.txt").read_text(encoding="utf-8")
        self.assertIn("tracked:1 — wrong value", routed)
        self.assertIn("tracked:2 — SHOULD: polish owned line", routed)
        self.assertNotIn("out of owns", routed)
        summary = (self.fixture.repo / "build" / "logs" / "T.chain.md").read_text(encoding="utf-8")
        self.assertIn("State: READY (1 fix round)", summary)
        self.assertIn("- other.txt:1 — SHOULD: out of owns", summary)
        self.assertNotIn("- tracked:2 — SHOULD: polish owned line", summary)

    def test_three_fix_rounds_continue_while_blocks_drop(self) -> None:
        """max_fix_rounds=3 runs rounds 1, 2, and 3 while BLOCK count strictly drops."""
        self.fixture.write_brief("# T\nSize: S\nRisk: low\nOwns: `tracked`\n\n## Verify\n```sh\ntrue\n```\n")
        coder = self.fixture.root / "coder.sh"
        coder.write_text("echo edited >> tracked\n", encoding="utf-8")
        models_file = self.fixture.root / "models.toml"
        models_file.write_text(
            '[routing]\ncoding_high = ["codex-sol", "codex-terra"]\n',
            encoding="utf-8",
        )
        seq = self._write_seq(
            [
                "tracked:1 — BLOCK: one\ntracked:2 — BLOCK: two\ntracked:3 — BLOCK: three\nVERDICT: FIX\n",
                "tracked:1 — BLOCK: one\ntracked:2 — BLOCK: two\nVERDICT: FIX\n",
                "tracked:1 — BLOCK: one\nVERDICT: FIX\n",
                "VERDICT: PASS\n",
            ]
        )
        args = [
            str(REPO_ROOT / "bin" / "agent-chain"),
            "T3",
            "--brief",
            "brief.md",
            "--reviewer",
            "deepseek",
            "--no-tester",
            "--",
            "agent-codex",
            "T3",
            "--model",
            "gpt-6.1-terra",
            "prompt",
        ]
        proc = self.fixture.run(
            args,
            extra_env={
                "CODER_SCRIPT": str(coder),
                "REVIEW_SEQ_DIR": str(seq),
                "MAX_FIX_ROUNDS": "3",
                "DIVERGE_PCT": "1000",
                "AGENT_KIT_MODELS": str(models_file),
                "AGENT_KIT_NOW": "2026-11-26T11:00:00Z",
            },
        )
        self.assertEqual(proc.returncode, 0, proc.stderr + proc.stdout)
        record = json.loads((self.fixture.runs / "chains" / "T3.pipeline.json").read_text(encoding="utf-8"))
        self.assertEqual(record["state"], "READY (3 fix rounds)")
        self.assertEqual(record["fix_rounds"], 3)


if __name__ == "__main__":
    unittest.main()
