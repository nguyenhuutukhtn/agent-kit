"""Render ``build/logs/<ID>.chain.md`` from the pipeline record and run artifacts."""

from __future__ import annotations

import datetime
import importlib.util
import json
import os
import sys
from typing import Any, cast

from agentkit.chain import timings
from agentkit.shared import chain_state


def _read_text(path: str) -> str:
    """Read a text artifact, returning an empty string when it is absent.

    Args:
        path: File path to read.
    """
    try:
        with open(path, encoding=chain_state.TEXT_ENCODING, errors="replace") as handle:
            return handle.read()
    except OSError:
        return ""


def _elapsed(start: object) -> int:
    """Return whole seconds since an ISO timestamp, or 0 when unreadable.

    Args:
        start: Start timestamp string.
    """
    try:
        moment = datetime.datetime.fromisoformat(cast(str, start))
        current = datetime.datetime.now(datetime.UTC)
        return max(0, int((current - moment).total_seconds()))
    except (TypeError, ValueError):
        return 0


def _attempt_summary(ident: str, directory: str) -> str:
    """Render the review attempt list from the registry record.

    Args:
        ident: Chain identifier.
        directory: Directory holding chain records.
    """
    try:
        path = os.path.join(directory, ident + chain_state.JSON_SUFFIX)
        with open(path, encoding=chain_state.TEXT_ENCODING) as handle:
            data: object = json.load(handle)
    except (OSError, ValueError, TypeError):
        data = None
    record = cast(dict[str, Any], data) if isinstance(data, dict) else {}
    lines = ["", "Review attempts:"]
    for item in cast(list[Any], record.get("review_attempts") or []):
        if not isinstance(item, dict):
            continue
        attempt = cast(dict[str, Any], item)
        elapsed = attempt.get("elapsed")
        if elapsed is None:
            elapsed = _elapsed(attempt.get("start"))
        lines.append(
            f"- {attempt.get('reviewer')} · {elapsed}s · {attempt.get('end_reason') or 'running'}"
            f" · verdict {attempt.get('verdict') or 'none'} · archive {attempt.get('archive') or 'none'}"
        )
    return "\n".join(lines) + "\n"


def _review_summary(directory: str, state: str, lib_directory: str) -> str:
    """Render the review-levels summary using the legacy helper module.

    Args:
        directory: Review-level history directory.
        state: Effective chain state text.
        lib_directory: Directory holding the legacy helper modules.
    """
    path = os.path.join(lib_directory, "review_levels.py")
    try:
        spec = importlib.util.spec_from_file_location("agentkit_chain_report_review_levels", path)
        if spec is None or spec.loader is None:
            return ""
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return str(module.summary(directory, state))
    except (OSError, ImportError, AttributeError):
        return ""


def _test_lines(context: dict[str, Any]) -> list[str]:
    """Build tester-related report lines from the render context.

    Args:
        context: Render context supplied by the chain shell.
    """
    test_verdict = str(context.get(chain_state.TEST_VERDICT_FIELD) or "")
    if test_verdict == chain_state.SKIPPED:
        skip_edge = str(context.get("plan_test_skip_edge") or "")
        if skip_edge == "size-S":
            return ["tester: skipped (Size S, Risk low)"]
        return [f"test: skipped ({skip_edge or chain_state.SKIPPED})"]
    if not test_verdict:
        return []
    test_label = "nostart" if "(nostart:" in str(context.get("test_error") or "") else test_verdict
    return [f"Tester: `{context.get('test_cmd') or 'none'}`", f"Test verdict: {test_label}"]


def _quality_line(context: dict[str, Any]) -> str | None:
    """Build the quality summary line, or None when quality is disabled.

    Args:
        context: Render context supplied by the chain shell.
    """
    if not context.get("quality_enabled"):
        return None
    quality_verdict = str(context.get("quality_verdict") or "")
    if quality_verdict == chain_state.SKIPPED:
        skip_edge = context.get("quality_skip_edge") or chain_state.SKIPPED
        return f"quality: skipped ({skip_edge}, {context.get('quality_diff') or '0'} changed lines)"
    if quality_verdict and quality_verdict != chain_state.NONE_VALUE:
        return f"Quality verdict: {quality_verdict}"
    return None


def _header_lines(ident: str, state: str, context: dict[str, Any]) -> list[str]:
    """Build the chain report header and summary lines.

    Args:
        ident: Chain identifier.
        state: Effective chain state from the pipeline record.
        context: Render context supplied by the chain shell.
    """
    lines = [
        f"# Chain {ident}",
        "",
        f"State: {state}",
        f"Coder: `{context.get('coder_cmd') or ''}`",
        f"Coder exit: {context.get(chain_state.CODER_EXIT_FIELD) or ''}",
        f"Reviewer: `{context.get('reviewer_cmd') or ''}`",
        f"Verdict: {context.get(chain_state.VERDICT_FIELD) or ''}",
    ]
    if context.get("rebase_note"):
        lines.append(f"Rebase: {context['rebase_note']}")
    if context.get("no_review"):
        lines.append("review: skipped (Lane: quick)")
    lines.extend(_test_lines(context))
    if context.get("tester_added"):
        lines.append(f"Tester added: {context['tester_added']}")
    quality = _quality_line(context)
    if quality:
        lines.append(quality)
    return lines


def render_chain_md(
    pipeline_record: dict[str, Any],
    context: dict[str, Any],
    chains_directory: str,
    lib_directory: str | None = None,
) -> str:
    """Render one chain markdown report from the pipeline record and artifacts.

    Args:
        pipeline_record: Pipeline record whose top-level ``state`` is the report state.
        context: Render context with shell values and artifact directory paths.
        chains_directory: Directory holding chain records (attempts and timings).
        lib_directory: Directory holding the legacy review-levels helper.

    Returns:
        The complete ``chain.md`` text.
    """
    ident = str(pipeline_record.get("id") or context.get("ident") or "")
    state = str(pipeline_record.get(chain_state.STATE_FIELD) or "")
    logs_directory = str(context.get("logs_directory") or "")
    private_directory = str(context.get("private_directory") or "")
    review_directory = str(context.get("review_levels_directory") or "")
    library_directory = lib_directory or str(context.get("lib_directory") or "")

    parts = ["\n".join(_header_lines(ident, state, context)) + "\n\n"]
    flaky_path = os.path.join(private_directory, chain_state.FLAKY_FILE)
    if os.path.isfile(flaky_path) and os.path.getsize(flaky_path) > 0:
        parts.append("Flaky: " + ", ".join(_read_text(flaky_path).splitlines()) + "\n")
    chain_log = _read_text(os.path.join(logs_directory, ident + ".chain.log"))
    findings = _read_text(os.path.join(logs_directory, ident + ".chain-findings.txt"))
    parts.append(chain_log)
    parts.append(_attempt_summary(ident, chains_directory))
    quality_findings_path = os.path.join(private_directory, "quality-findings")
    if (
        context.get("quality_enabled")
        and os.path.isfile(quality_findings_path)
        and os.path.getsize(quality_findings_path) > 0
    ):
        parts.append("\nQuality findings:\n" + _read_text(quality_findings_path))
    parts.append("\nFindings:\n" + findings)
    parts.append(_review_summary(review_directory, state, library_directory))
    parts.append("\nReviewer output:\n" + _read_text(os.path.join(logs_directory, ident + "-review.out")))
    test_verdict = str(context.get(chain_state.TEST_VERDICT_FIELD) or "")
    if test_verdict and test_verdict != chain_state.SKIPPED:
        parts.append("\nTester output:\n" + _read_text(os.path.join(logs_directory, ident + "-test.out")))
    parts.append("\nFix round diff stat:\n")
    fix_stat = str(context.get("fix_stat") or "")
    if fix_stat:
        parts.append(_read_text(fix_stat))
    parts.append(timings.render_report(ident, directory=chains_directory))
    return "".join(parts)


def main(argv: list[str]) -> int:
    """Render one chain report from command arguments to stdout.

    Args:
        argv: Report arguments in the shell-defined positional order, ending with lib directory.

    Returns:
        0 on success, 2 on bad arguments.
    """
    if len(argv) != 22:
        return 2
    (
        ident,
        rendered_state,
        logs_directory,
        private_directory,
        review_levels_directory,
        fix_stat,
        coder_cmd,
        coder_exit,
        reviewer_cmd,
        verdict,
        rebase_note,
        no_review,
        test_verdict,
        test_cmd,
        test_error,
        plan_test_skip_edge,
        tester_added,
        quality_enabled,
        quality_verdict,
        quality_skip_edge,
        quality_diff,
        lib_directory,
    ) = argv
    context: dict[str, Any] = {
        "ident": ident,
        "logs_directory": logs_directory,
        "private_directory": private_directory,
        "review_levels_directory": review_levels_directory,
        "fix_stat": fix_stat,
        "coder_cmd": coder_cmd,
        chain_state.CODER_EXIT_FIELD: coder_exit,
        "reviewer_cmd": reviewer_cmd,
        chain_state.VERDICT_FIELD: verdict,
        "rebase_note": rebase_note,
        "no_review": no_review == "1",
        chain_state.TEST_VERDICT_FIELD: test_verdict,
        "test_cmd": test_cmd,
        "test_error": test_error,
        "plan_test_skip_edge": plan_test_skip_edge,
        "tester_added": tester_added,
        "quality_enabled": quality_enabled == "1",
        "quality_verdict": quality_verdict,
        "quality_skip_edge": quality_skip_edge,
        "quality_diff": quality_diff,
    }
    chains_directory = timings.chains_dir()
    pipeline_record = chain_state.read_pipeline(ident, chains_directory) or dict(id=ident)
    pipeline_record = dict(pipeline_record)
    pipeline_record[chain_state.STATE_FIELD] = rendered_state
    sys.stdout.write(render_chain_md(pipeline_record, context, chains_directory, lib_directory))
    return 0


__all__ = ["render_chain_md"]


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
