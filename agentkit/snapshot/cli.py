"""CLI dispatch for ``agent-kit snapshot`` subcommands."""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys
from typing import Any, cast

import agentkit.snapshot.detail as detail
import agentkit.snapshot.io as snapshot_io
import agentkit.snapshot.metrics as metrics
import agentkit.snapshot.rows as rows
import agentkit.snapshot.tokens as tokens
from agentkit.snapshot.compat import redact, runstatus


def _handle_default() -> int:
    """Print the main dashboard snapshot JSON (runs, chains, activity, stats, feed)."""
    runs, skipped = snapshot_io.records("", ".run.json")
    chains, bad = snapshot_io.records("chains", ".json", True)
    run_rows = [rows.run_row(run) for run in runs]
    run_rows = [row for row in run_rows if snapshot_io.recent(row, row["status"])]
    run_rows.sort(key=lambda row: (row["status"] == "running", snapshot_io.timestamp(row["started"])), reverse=True)
    recent_chains = [chain for chain in chains if snapshot_io.recent(chain, chain.get("state"))]
    chain_rows = [rows.chain_row(chain) for chain in recent_chains]
    chain_rows.sort(key=lambda row: (row["state"] == "running", snapshot_io.timestamp(row["started"])), reverse=True)
    recent_runs = [run for run in runs if snapshot_io.recent(run, "")]
    payload = {
        "generated": snapshot_io.NOW.isoformat(),
        "runs": run_rows[:50],
        "chains": chain_rows[:50],
        "skipped": skipped + bad,
        "activity": metrics.activity(runs),
        "stats": metrics.week_stats(recent_chains),
        "feed": metrics.feed(recent_runs, recent_chains),
    }
    print(json.dumps(payload))
    return 0


def _handle_quota() -> int:
    """Run ``agent-quota --json`` and print wrapped, redacted quota rows."""
    result: dict[str, Any] = {"generated": snapshot_io.NOW.isoformat(), "quota": []}
    try:
        bin_dir = os.environ.get("AGENT_KIT_SNAPSHOT_BIN_DIR")
        binary = os.path.join(bin_dir, "agent-quota") if bin_dir else shutil.which("agent-quota")
        if not binary:
            raise OSError("agent-quota not found: set AGENT_KIT_BIN_DIR or add it to PATH")
        proc = subprocess.run([binary, "--json"], capture_output=True, text=True, check=True, timeout=40)
        parsed = json.loads(proc.stdout)
        result["quota"] = parsed
        if isinstance(parsed, list):
            for row in cast("list[object]", parsed):
                if isinstance(row, dict):
                    typed = cast("dict[str, Any]", row)
                    if typed.get("remaining") == "error":
                        typed["reset"] = redact.redact(" ".join(str(typed.get("reset", "")).split()), limit=120)
    except (OSError, ValueError, subprocess.CalledProcessError, subprocess.TimeoutExpired) as exc:
        error: object = getattr(exc, "stderr", None) or str(exc)
        if isinstance(error, bytes):
            error = error.decode("utf-8", "replace")
        result["error"] = " ".join(str(error).splitlines())
    print(json.dumps(result))
    return 0


def _handle_links(ident: str) -> int:
    """Print PR/MR links for chain ``ident``."""
    chains, _ = snapshot_io.records("chains", ".json", True)
    chain = next((item for item in chains if item["id"] == ident), None)
    print(json.dumps({"id": ident, "links": detail.find_links(chain) if chain else []}))
    return 0


def _handle_image(ident: str, name: str) -> int:
    """Print a base64 data URL payload for screenshot ``name`` of chain ``ident``."""
    chains, _ = snapshot_io.records("chains", ".json", True)
    chain = next((item for item in chains if item["id"] == ident), None)
    data = detail.read_shot(chain, name) if chain else None
    if not data:
        print("image not found", file=sys.stderr)
        return 1
    print(json.dumps({"id": ident, "name": name, "data": data}))
    return 0


def _handle_answer(ident: str) -> int:
    """Deliver an answer read from stdin to a waiting worker ``ident`` via ``agent-answer``."""
    answer = sys.stdin.read().strip()
    if not answer or len(answer) > 2000:
        print("empty answer" if not answer else "answer too long", file=sys.stderr)
        return 2
    record = runstatus.read_record(ident)
    if not record or not rows.waiting(record, runstatus.derive(record))[0]:
        print("not waiting", file=sys.stderr)
        return 3
    bin_dir = os.environ.get("AGENT_KIT_SNAPSHOT_BIN_DIR")
    binary = os.path.join(bin_dir, "agent-answer") if bin_dir else (shutil.which("agent-answer") or "agent-answer")
    try:
        proc = subprocess.run([binary, ident, answer], capture_output=True, text=True)
    except OSError as exc:
        print(" ".join(str(exc).splitlines()), file=sys.stderr)
        return 4
    if proc.returncode:
        print(" ".join(proc.stderr.splitlines()) or "answer failed", file=sys.stderr)
        return 4
    print(json.dumps({"id": ident, "delivered": True}))
    return 0


def _read_run_log_tail(run: dict[str, Any] | None) -> tuple[str | None, str | None]:
    """Read safe log tail for ``run`` or return a note when the log lies outside ``cwd``."""
    if not run or not isinstance(run.get("log"), str) or not isinstance(run.get("cwd"), str):
        return None, None
    cwd_abs = os.path.abspath(str(run["cwd"]))
    log_abs = os.path.abspath(str(run["log"]))
    expected = os.path.join(cwd_abs, "build", "logs", os.path.basename(str(run["log"])))
    if log_abs == expected:
        return snapshot_io.safe_read(str(run["cwd"]), os.path.basename(str(run["log"])), True), None
    if os.path.commonpath((cwd_abs, log_abs)) != cwd_abs:
        return None, "log outside repo: " + str(run["log"])
    return None, None


def _handle_detail(ident: str) -> int:
    """Print detailed snapshot JSON (brief, report, review, timing, cost, log tail) for ``ident``."""
    runs, _ = snapshot_io.records("", ".run.json")
    chains, _ = snapshot_io.records("chains", ".json", True)
    run = next((item for item in runs if item["id"] == ident), None)
    chain = next((item for item in chains if item["id"] == ident), None)
    chain_root = str(chain.get("logs_root") or chain.get("root")) if chain else ""
    full = snapshot_io.safe_read(chain_root, ident + ".chain.md", full=True) if chain else None
    summary = full.encode("utf-8")[-65536:].decode("utf-8", "ignore") if full is not None else None
    verdict, findings = detail.parse_summary(full)
    tail, log_note = _read_run_log_tail(run)
    brief_text = detail.brief_file(chain) if chain else None
    payload = {
        "id": ident,
        "route": metrics.chain_route(chain, brief_text, full) if chain else None,
        "timing": metrics.chain_timing(chain) if chain else None,
        "cost": metrics.chain_cost(chain) if chain else None,
        "bug": metrics.chain_bug(chain, brief_text) if chain else None,
        "report": detail.report_file(chain) if chain else None,
        "review": detail.review_text(full),
        "brief": brief_text,
        "shots": detail.list_shots(chain) if chain else [],
        "run": rows.run_row(run) if run else None,
        "chain": rows.chain_row(chain) if chain else None,
        "summary": summary,
        "log_tail": tail,
        "log_note": log_note,
        "verdict": verdict,
        "findings": findings,
    }
    print(json.dumps(payload))
    return 0 if run or chain else 1


def main(args: list[str]) -> int:
    """Dispatch ``snapshot.py`` CLI subcommands and return the process exit code.

    Args:
        args: command-line arguments excluding the script name.

    Returns:
        Exit code (0 on success, 1 on not found, 2 on invalid args, 3/4 on answer errors).
    """
    if args == ["--tokens"]:
        print(json.dumps(tokens.token_snapshot()))
        return 0
    if not args:
        return _handle_default()
    if args == ["--quota"]:
        return _handle_quota()
    if len(args) == 2 and args[0] == "--links" and snapshot_io.ID.fullmatch(args[1]):
        return _handle_links(args[1])
    if len(args) == 3 and args[0] == "--image" and snapshot_io.ID.fullmatch(args[1]):
        return _handle_image(args[1], args[2])
    if len(args) != 2 or args[0] not in ("--detail", "--answer") or not snapshot_io.ID.fullmatch(args[1]):
        print("invalid arguments or id", file=sys.stderr)
        return 2
    return _handle_answer(args[1]) if args[0] == "--answer" else _handle_detail(args[1])
