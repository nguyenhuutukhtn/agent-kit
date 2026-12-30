"""Pure chain stage transition table, edge routing and terminal state text."""

from __future__ import annotations

from collections.abc import Callable
from typing import Any, cast

from agentkit.chain.transition_table import NEEDS_PM_REASONS, STAGES, STAGES_WITH_QUALITY, TRANSITION_ROWS

_REVIEW_VERDICT_PREFIXES = (
    "NEEDS-PM: design finding",
    "NEEDS-PM: FIX without precise findings",
    "NEEDS-PM: FIX after one fix round",
    "NEEDS-PM: FIX after 2 fix rounds",
    "NEEDS-PM: BLOCK after ",
    "NEEDS-PM: fix rounds diverging",
    "NEEDS-PM: FIX findings did not decrease",
    "NEEDS-PM: no higher coder available for round 2",
    "NEEDS-PM: tester FAIL after ",
)

_VERIFY_FAIL_PREFIXES = (
    "NEEDS-PM: verify failed: ",
    "NEEDS-PM: verify timeout: ",
    "NEEDS-PM: verify env: ",
)

_VERIFY_KINDS = {3: "blocked", 4: "timeout", 5: "env"}

_REVIEW_ERROR_MESSAGES = {
    "cannot-read-base": "NEEDS-PM: cannot read base branch",
    "cannot-determine-base": "NEEDS-PM: cannot determine review base",
    "cannot-rotate-log": "NEEDS-PM: cannot rotate review log",
    "cannot-write-diff": "NEEDS-PM: cannot write review diff",
    "invalid-cmd": "NEEDS-PM: invalid reviewer command",
    "cannot-record-review": "NEEDS-PM: cannot record review",
    "invalid-timer": "NEEDS-PM: invalid review target timer",
}

_REBASE_SIMPLE_HALTS = {
    "catchup-failed": ("rebase-blocked", "NEEDS-PM: catch-up merge failed (see chain log)"),
    "catchup-note-failed": ("rebase-blocked", "NEEDS-PM: cannot add the catch-up note to the coder prompt"),
    "catchup-commit-failed": ("rebase-conflict", "NEEDS-PM: cannot commit the catch-up merge"),
}

_QUALITY_ERROR_TEMPLATES = {
    "diff-error": ("quality-error", "NEEDS-PM: cannot measure quality diff: {detail}"),
    "tier1-error": ("quality-error", "NEEDS-PM: quality tier 1 failed: {detail}"),
    "no-route": ("no-route", "NEEDS-PM: no quality route available"),
    "ask-declined": ("ask-declined", "NEEDS-PM: route pick declined for quality"),
    "checklist-error": ("template-error", "NEEDS-PM: cannot read quality checklist"),
    "tree-changed": ("tree-changed", "NEEDS-PM: quality reviewer changed the tree"),
    "no-verdict": ("no-verdict", "NEEDS-PM: quality produced no verdict (build/logs/{ident}-quality.log)"),
    "restore-no-verdict": (
        "quality-error",
        "NEEDS-PM: no quality verdict (reviewer output, VERDICT line and Impact section required)",
    ),
}

_FIX_SIMPLE_HALTS = {
    "no-route": ("no-route", "NEEDS-PM: no coding route available"),
    "ask-declined": ("ask-declined", "NEEDS-PM: route pick declined for code"),
    "no-higher-coder": ("no-higher-coder", "NEEDS-PM: no higher coder available for round 2"),
}


class TransitionError(ValueError):
    """Raised when a stage transition event is malformed or unknown."""


def _result(edge: str, next_stages: list[str], terminal: bool = False, state: str | None = None) -> dict[str, Any]:
    return {"edge": edge, "next": next_stages, "terminal": terminal, "state": state}


def _strip_needs_pm(text: str) -> str:
    return text[len("NEEDS-PM: ") :] if text.startswith("NEEDS-PM: ") else text


def _ensure_needs_pm(text: str) -> str:
    return text if text.startswith("NEEDS-PM:") else f"NEEDS-PM: {text}"


def _as_int(value: Any, default: int = 0) -> int:
    if value is None or isinstance(value, bool):
        return default
    try:
        return int(value)
    except (TypeError, ValueError) as exc:
        raise TransitionError(f"expected integer, got {value!r}") from exc


def _record_fix_rounds(record: dict[str, Any] | None, event: dict[str, Any]) -> int:
    if "fix_rounds" in event and event["fix_rounds"] is not None:
        return _as_int(event["fix_rounds"])
    if record and record.get("fix_rounds") is not None:
        return _as_int(record.get("fix_rounds"))
    return 0


def _handle_replace(_record: dict[str, Any] | None, event: dict[str, Any]) -> dict[str, Any]:
    """Classify the replacement tree mode, cap eligibility, and required Verify steps."""
    kind = event.get("event")
    if kind != "classify":
        raise TransitionError(f"unknown replace event: {kind!r}")
    state_text = str(event.get("state") or "")
    tree_matches = bool(event.get("tree_matches"))
    coder_failed = bool(event.get("coder_failed"))
    fix_ran = bool(event.get("fix_ran"))
    coder_changed = bool(event.get("coder_changed_tree"))
    coder_exit = str(event.get("coder_exit") or "")
    verify_passed = event.get("verify_passed", True) is not False

    is_pm_candidate = state_text.startswith(_REVIEW_VERDICT_PREFIXES) or state_text.startswith(_VERIFY_FAIL_PREFIXES)
    is_pm_fix = bool(is_pm_candidate) and not (
        state_text.startswith(_VERIFY_FAIL_PREFIXES) and (tree_matches or coder_failed)
    )
    if is_pm_fix:
        tree_mode = "pm-fix"
    elif coder_failed:
        tree_mode = "coder-failed"
    elif tree_matches:
        tree_mode = "same"
    elif fix_ran:
        tree_mode = "post-fix"
    else:
        tree_mode = "changed"

    if tree_mode == "coder-failed" and coder_exit == "124" and not coder_changed and tree_matches:
        return _result("cap-refused", [], terminal=True, state=None)

    reason = "replaced" if state_text == "running" else ("stopped" if "stopped by agent-stop" in state_text else "cap")
    if tree_mode in ("pm-fix", "changed") or not verify_passed:
        next_stages = ["verify", "review"]
    elif tree_mode == "post-fix":
        next_stages = ["verify-fix", "review"]
    else:
        next_stages = ["review"]
    return _result(f"{tree_mode}:{reason}", next_stages)


def _handle_rerun(_record: dict[str, Any] | None, event: dict[str, Any]) -> dict[str, Any]:
    """Compute the ordered stage list for a --rerun from a given stage."""
    kind = event.get("event")
    if kind != "plan":
        raise TransitionError(f"unknown rerun event: {kind!r}")
    from_stage = str(event.get("from_stage") or "")
    raw_reset = cast(list[Any], event.get("also_reset") or [])
    also_reset = [str(item) for item in raw_reset]
    plans: dict[str, list[str]] = {
        "code": ["code", "rebase", "verify", "test", "review", "join", "check"],
        "gate": ["gate", "rebase", "verify", "test", "review", "join", "check"],
        "verify": (["gate"] if "gate" in also_reset else []) + ["rebase", "verify", "test", "review", "join", "check"],
        "test": (["verify"] if "verify" in also_reset else []) + ["test", "review", "join", "check"],
        "review": (["verify"] if "verify" in also_reset else [])
        + (["test"] if "test" in also_reset else [])
        + ["review", "join", "check"],
        "quality": (["verify"] if "verify" in also_reset else []) + ["quality", "join", "check"],
        "join": ["verify", "test", "review", "join", "check"] if "verify" in also_reset else ["join", "check"],
        "check": ["verify", "test", "review", "join", "check"] if "verify" in also_reset else ["check"],
    }
    if from_stage not in plans:
        raise TransitionError(f"unknown rerun from_stage: {from_stage!r}")
    return _result("rerun", plans[from_stage])


def _handle_code(_record: dict[str, Any] | None, event: dict[str, Any]) -> dict[str, Any]:
    """Decide transitions for coding stage skips, approvals, questions, and exits."""
    kind = str(event.get("event") or "")
    simple_halts = {
        "no-route": ("no-route", "NEEDS-PM: no coding route available"),
        "ask-declined": ("ask-declined", "NEEDS-PM: route pick declined for code"),
        "open-question": ("open-question", "NEEDS-PM: worker ended with an open question"),
    }
    if kind in simple_halts:
        edge, state_text = simple_halts[kind]
        return _result(edge, [], terminal=True, state=state_text)
    if kind == "skip":
        return _result(str(event.get("reason") or "not-in-stages"), ["test", "review"])
    if kind in ("ask-route", "question", "approved-ask", "resumed-answer"):
        return _result(kind, ["code"])
    if kind == "template-error":
        detail = str(event.get("detail") or "template error")
        return _result("template-error", [], terminal=True, state=_ensure_needs_pm(detail))
    if kind == "pass":
        return _result("pass", ["rebase"])
    if kind == "exit":
        code = _as_int(event.get("exit_code"))
        if code == 0 or (code == 124 and bool(event.get("cap_continued"))):
            return _result("pass", ["gate"])
        state_text = "NEEDS-PM: coder interrupted (resume)" if code == 7 else f"NEEDS-PM: coder exit {code}"
        return _result(f"exit-{code}", [], terminal=True, state=state_text)
    raise TransitionError(f"unknown code event: {kind!r}")


def _handle_gate(_record: dict[str, Any] | None, event: dict[str, Any]) -> dict[str, Any]:
    """Decide transitions for the acceptance gate outcome."""
    kind = str(event.get("event") or "")
    if kind == "skip":
        return _result("pass", ["rebase"])
    if kind != "result":
        raise TransitionError(f"unknown gate event: {kind!r}")
    if bool(event.get("passed")):
        edge = "gate-rerun" if bool(event.get("rerun_gate")) else "pass"
        return _result(edge, ["rebase"])
    reason = str(event.get("reason") or "acceptance gate error")
    return _result("acceptance-gate", [], terminal=True, state=f"NEEDS-PM: acceptance gate: {reason}")


def _handle_rebase(_record: dict[str, Any] | None, event: dict[str, Any]) -> dict[str, Any]:
    """Decide transitions for precode catch-up, pre-verify rebase, and post-check probe."""
    kind = str(event.get("event") or "")
    if kind in ("clean", "up-to-date", "off", "skipped"):
        return _result(kind, ["verify"])
    if kind == "resolved":
        return _result("rebase-resolved", ["verify"])
    if kind in _REBASE_SIMPLE_HALTS:
        edge, state_text = _REBASE_SIMPLE_HALTS[kind]
        return _result(edge, [], terminal=True, state=state_text)
    if kind == "merge-in-progress":
        worktree = str(event.get("worktree") or "")
        return _result(
            "rebase-blocked",
            [],
            terminal=True,
            state=f"NEEDS-PM: merge in progress in {worktree}; commit or abort it",
        )
    if kind == "catchup-conflict":
        files = str(event.get("files") or "unknown")
        worktree = str(event.get("worktree") or "")
        text = (
            f"NEEDS-PM: rebase conflict: {files} (catch-up merge left in progress in {worktree}; resolve and commit it)"
        )
        return _result("rebase-conflict", [], terminal=True, state=text)
    if kind == "conflict":
        files = str(event.get("files") or "unknown")
        reason = str(event.get("reason") or "conflict")
        text = f"NEEDS-PM: rebase conflict: {files} ({reason}; branch left as before the rebase)"
        return _result("rebase-conflict", [], terminal=True, state=text)
    if kind == "blocked":
        reason = str(event.get("reason") or "blocked")
        return _result("rebase-blocked", [], terminal=True, state=f"NEEDS-PM: rebase blocked: {reason}")
    if kind == "post-check":
        return _handle_rebase_post_check(event)
    raise TransitionError(f"unknown rebase event: {kind!r}")


def _handle_rebase_post_check(event: dict[str, Any]) -> dict[str, Any]:
    """Decide whether a post-check base movement requires a rebase rerun or blocks."""
    probe_code = _as_int(event.get("probe_rc"))
    behind = _as_int(event.get("behind"))
    retry = _as_int(event.get("retry"))
    if probe_code == 1:
        reason = str(event.get("rebase_err") or "cannot check base")
        return _result("rebase-blocked", [], terminal=True, state=f"NEEDS-PM: rebase blocked: {reason}")
    if probe_code == 0 and behind > 0:
        if retry >= 2:
            ref = str(event.get("rebase_ref") or "base")
            text = f"NEEDS-PM: rebase blocked: base moved again after {retry} retries; still behind {ref}"
            return _result("rebase-blocked", [], terminal=True, state=text)
        return _result("base-moved-rerun", ["rebase"])
    return _result("pass", ["final"])


def _handle_verify(_record: dict[str, Any] | None, event: dict[str, Any]) -> dict[str, Any]:
    """Decide transitions for verify and verify-fix outcomes and infrastructure errors."""
    kind = str(event.get("event") or "")
    if kind != "result":
        raise TransitionError(f"unknown verify event: {kind!r}")
    status = _as_int(event.get("status"))
    infra_error = str(event.get("infra_error") or "")
    if infra_error and (status == 0 or infra_error != "cannot save review state"):
        return _result("verify-error", [], terminal=True, state=_ensure_needs_pm(infra_error))
    phase = str(event.get("phase") or "verify")
    if status != 0:
        vkind = _VERIFY_KINDS.get(status, "failed")
        failed = str(event.get("failed") or "")
        detail = str(event.get("detail") or "")
        suffix = f" ({detail})" if detail else ""
        if status != 3 and phase == "verify-fix":
            state_text = f"NEEDS-PM: verify {vkind} after fix: {failed}{suffix}"
        else:
            state_text = f"NEEDS-PM: verify {vkind}: {failed}{suffix}"
        return _result("verify-fail", [], terminal=True, state=state_text)
    next_stages = ["join"] if phase == "verify-fix" else ["test", "review"]
    return _result("pass", next_stages)


def _handle_fork(_record: dict[str, Any] | None, event: dict[str, Any]) -> dict[str, Any]:
    """Decide whether to enter the test/review/quality fork or skip directly to check."""
    kind = str(event.get("event") or "")
    if kind != "enter":
        raise TransitionError(f"unknown fork event: {kind!r}")
    if bool(event.get("no_review")):
        return _result("no-review", ["check"])
    run_test = bool(event.get("run_test"))
    run_review = bool(event.get("run_review"))
    quality_mode = str(event.get("quality_mode") or "off")
    if not run_test and not run_review and quality_mode == "off":
        return _result("not-in-stages", ["check"])
    next_stages = [
        name
        for name, enabled in (("test", run_test), ("review", run_review), ("quality", quality_mode != "off"))
        if enabled
    ]
    return _result("fork", next_stages or ["join"])


def _handle_test(_record: dict[str, Any] | None, event: dict[str, Any]) -> dict[str, Any]:
    """Decide transitions for tester skips, smoke faults, launch errors, and verdicts."""
    kind = str(event.get("event") or "")
    if kind == "skip":
        return _result(str(event.get("reason") or "size-S"), ["review"])
    if kind == "smoke-fail":
        return _result("harness", ["review"])
    if kind in ("no-route", "ask-declined", "template-error"):
        return _result(kind, ["join"])
    if kind == "result":
        if bool(event.get("nostart")):
            return _result("no-verdict", ["join"])
        verdict = str(event.get("verdict") or "none")
        edge_map = {"PASS": "verdict-pass", "FAIL": "verdict-fail"}
        return _result(edge_map.get(verdict, "no-verdict"), ["join"])
    raise TransitionError(f"unknown test event: {kind!r}")


def _review_no_verdict_state(event: dict[str, Any]) -> str:
    if bool(event.get("provider_down")):
        return "NEEDS-PM: no reviewer verdict (provider down)"
    if bool(event.get("start_failed")):
        return "NEEDS-PM: no reviewer verdict (reviewer start failed)"
    return "NEEDS-PM: no reviewer verdict"


def _review_error_state(event: dict[str, Any]) -> tuple[str, str]:
    """Map a review error cause to its stage edge and NEEDS-PM state text."""
    cause = str(event.get("cause") or "")
    detail = str(event.get("detail") or "")
    if cause in _REVIEW_ERROR_MESSAGES:
        return "review-error", _REVIEW_ERROR_MESSAGES[cause]
    if cause == "no-route":
        tried = str(event.get("tried") or "")
        text = (
            f"NEEDS-PM: no reviewer: quota ({tried})"
            if bool(event.get("quota_exhausted"))
            else "NEEDS-PM: no review route available"
        )
        return "no-route", text
    if cause == "quota":
        return "no-verdict", f"NEEDS-PM: no reviewer: quota ({event.get('tried') or ''})"
    if cause == "ask-declined":
        return "ask-declined", "NEEDS-PM: route pick declined for review"
    if cause == "template-error":
        return "template-error", _ensure_needs_pm(detail or "template error")
    if cause == "tree-changed":
        text = "NEEDS-PM: cannot read tree" if detail == "cannot read tree" else "NEEDS-PM: reviewer changed the tree"
        return "tree-changed", text
    if cause == "nostart":
        launch_log = str(event.get("launch_log") or "")
        return "no-verdict", f"NEEDS-PM: no reviewer verdict (nostart: {detail}; launch log {launch_log})"
    if cause == "no-verdict":
        return "no-verdict", _review_no_verdict_state(event)
    raise TransitionError(f"unknown review error cause: {cause!r}")


def _handle_review(_record: dict[str, Any] | None, event: dict[str, Any]) -> dict[str, Any]:
    """Decide transitions for review skips, errors, and verdicts."""
    kind = str(event.get("event") or "")
    if kind == "skip":
        return _result(str(event.get("reason") or "not-in-stages"), ["join"])
    if kind == "error":
        edge, state_text = _review_error_state(event)
        return _result(edge, [], terminal=True, state=state_text)
    if kind == "result":
        verdict = str(event.get("verdict") or "")
        if verdict == "PASS":
            return _result("verdict-pass", ["quality"])
        if verdict == "FIX":
            return _result("verdict-fix", ["quality"])
        raise TransitionError(f"unknown review verdict: {verdict!r}")
    raise TransitionError(f"unknown review event: {kind!r}")


def _handle_quality(_record: dict[str, Any] | None, event: dict[str, Any]) -> dict[str, Any]:
    """Decide transitions for quality skips, errors, and tier 2 verdicts."""
    kind = str(event.get("event") or "")
    if kind == "skip":
        return _result(str(event.get("reason") or "diff-below-threshold"), ["join"])
    if kind == "error":
        cause = str(event.get("cause") or "")
        detail = str(event.get("detail") or "")
        ident = str(event.get("id") or "")
        if cause == "template-error":
            return _result("template-error", [], terminal=True, state=_ensure_needs_pm(detail or "template error"))
        if cause not in _QUALITY_ERROR_TEMPLATES:
            raise TransitionError(f"unknown quality error cause: {cause!r}")
        edge, template = _QUALITY_ERROR_TEMPLATES[cause]
        return _result(edge, [], terminal=True, state=template.format(detail=detail, ident=ident))
    if kind == "result":
        block_count = _as_int(event.get("block_count"))
        verdict = str(event.get("verdict") or "")
        edge = "quality-block" if (block_count > 0 or verdict == "FIX") else "verdict-pass"
        return _result(edge, ["join"])
    raise TransitionError(f"unknown quality event: {kind!r}")


def _join_precheck(event: dict[str, Any]) -> dict[str, Any] | None:
    """Return an early terminal result when tree guard or stage infrastructure failed before join."""
    review_tree_error = str(event.get("review_tree_err") or "")
    if review_tree_error:
        return _result("tree-changed", [], terminal=True, state=_ensure_needs_pm(review_tree_error))
    join_tree_status = _as_int(event.get("join_tree_status"))
    if join_tree_status == 2:
        return _result("tree-error", [], terminal=True, state="NEEDS-PM: cannot read tree")
    if join_tree_status != 0:
        return _result("tree-changed", [], terminal=True, state="NEEDS-PM: reviewer changed the tree")
    test_verdict = str(event.get("test_verdict") or "")
    if test_verdict in ("template-error", "route-error", "declined"):
        detail = _strip_needs_pm(str(event.get("test_err") or "")) or "tester stage failed"
        return _result(test_verdict, [], terminal=True, state=f"NEEDS-PM: {detail}")
    for key, edge in (("review_error", "review-error"), ("quality_error", "quality-error")):
        text = str(event.get(key) or "")
        if text:
            return _result(edge, [], terminal=True, state=_ensure_needs_pm(text))
    if test_verdict == "held":
        reason = str(event.get("test_harness_reason") or "harness error")
        return _result("harness", [], terminal=True, state=_ensure_needs_pm(reason))
    return None


def _join_effective_verdict(event: dict[str, Any]) -> tuple[str, int]:
    """Compute effective review verdict and BLOCK count after severity filtering."""
    verdict = str(event.get("verdict") or "none")
    blocks = _as_int(event.get("rl_blocks"))
    other = _as_int(event.get("rl_other"))
    if verdict in ("PASS", "FIX"):
        if blocks > 0 or bool(event.get("has_design")) or bool(event.get("has_missing")):
            verdict = "FIX"
        elif verdict == "FIX" and other > 0:
            verdict = "PASS"
    quality_mode = str(event.get("quality_mode") or "off")
    quality_verdict = str(event.get("quality_verdict") or "")
    if (verdict == "FIX" or (quality_mode != "off" and quality_verdict == "FIX")) and bool(
        event.get("findings_nonempty")
    ):
        verdict = "FIX"
    return verdict, blocks


def _join_findings_halt(
    event: dict[str, Any], verdict: str, fix_rounds: int, max_fix_rounds: int
) -> dict[str, Any] | None:
    """Return a terminal halt when findings are missing, design-level, or missing input."""
    quality_mode = str(event.get("quality_mode") or "off")
    quality_verdict = str(event.get("quality_verdict") or "")
    if verdict == "FIX" or (quality_mode != "off" and quality_verdict == "FIX"):
        if bool(event.get("findings_write_failed")):
            return _result("route-error", [], terminal=True, state="NEEDS-PM: route failed")
        if bool(event.get("missing_input")):
            return _result("review-input-missing", [], terminal=True, state="NEEDS-PM: review input missing")
        if bool(event.get("has_design")):
            return _result("design-finding", [], terminal=True, state="NEEDS-PM: design finding")
        if not bool(event.get("findings_nonempty")):
            if fix_rounds >= max_fix_rounds and bool(event.get("replace")):
                return _result("budget-exhausted", [], terminal=True, state="NEEDS-PM: FIX after one fix round")
            return _result("imprecise-fix", [], terminal=True, state="NEEDS-PM: FIX without precise findings")
    if str(event.get("test_verdict") or "") == "none":
        return _result("no-tester-verdict", [], terminal=True, state="NEEDS-PM: no tester verdict")
    return None


def _join_budget_state(verdict: str, test_verdict: str, blocks: int, max_fix_rounds: int) -> str:
    """Format the NEEDS-PM state when all configured fix rounds are exhausted."""
    if verdict == "FIX" and blocks > 0:
        return f"NEEDS-PM: BLOCK after {max_fix_rounds} fix rounds"
    if max_fix_rounds == 1:
        if test_verdict == "FAIL" and verdict != "FIX":
            return "NEEDS-PM: tester FAIL after one fix round"
        return "NEEDS-PM: FIX after one fix round"
    if test_verdict == "FAIL" and verdict != "FIX":
        return f"NEEDS-PM: tester FAIL after {max_fix_rounds} fix rounds"
    return f"NEEDS-PM: FIX after {max_fix_rounds} fix rounds"


def _join_failure_edge(verdict: str, test_verdict: str, quality_mode: str, quality_verdict: str) -> str:
    if test_verdict == "FAIL" and verdict == "FIX":
        return "both-fail"
    if test_verdict == "FAIL":
        return "tester-fail"
    if quality_mode != "off" and quality_verdict == "FIX":
        return "quality-block"
    return "review-fix"


def _join_fix_path(
    event: dict[str, Any],
    verdict: str,
    blocks: int,
    fix_rounds: int,
    max_fix_rounds: int,
) -> dict[str, Any]:
    """Decide the fix-round edge or terminal halt once review/test/quality did not pass."""
    test_verdict = str(event.get("test_verdict") or "")
    quality_mode = str(event.get("quality_mode") or "off")
    quality_verdict = str(event.get("quality_verdict") or "")
    join_edge = _join_failure_edge(verdict, test_verdict, quality_mode, quality_verdict)
    if fix_rounds >= max_fix_rounds:
        return _result(
            join_edge, [], terminal=True, state=_join_budget_state(verdict, test_verdict, blocks, max_fix_rounds)
        )
    if bool(event.get("diverging")):
        return _result(f"{join_edge}:diverging", [], terminal=True, state="NEEDS-PM: fix rounds diverging")
    if fix_rounds >= 1 and test_verdict != "FAIL":
        previous_count = _as_int(event.get("prev_findings_count"))
        current_count = _as_int(event.get("cur_findings_count"))
        if previous_count > 0 and current_count >= previous_count:
            text = f"NEEDS-PM: FIX findings did not decrease ({current_count} vs {previous_count})"
            return _result(join_edge, [], terminal=True, state=text)
    return _result(join_edge, ["fix"])


def _handle_join(record: dict[str, Any] | None, event: dict[str, Any]) -> dict[str, Any]:
    """Evaluate combined review, test, and quality outcomes, fix budget, and divergence."""
    kind = str(event.get("event") or "")
    if kind == "skip":
        return _result(str(event.get("reason") or "not-in-stages"), ["check"])
    if kind == "triage-error":
        return _result("route-error", [], terminal=True, state="NEEDS-PM: fix-pick triage failed")
    if kind != "evaluate":
        raise TransitionError(f"unknown join event: {kind!r}")
    precheck = _join_precheck(event)
    if precheck is not None:
        return precheck
    fix_rounds = _record_fix_rounds(record, event)
    max_fix_rounds = _as_int(event.get("max_fix_rounds"), 1)
    verdict, blocks = _join_effective_verdict(event)
    halt = _join_findings_halt(event, verdict, fix_rounds, max_fix_rounds)
    if halt is not None:
        return halt
    test_verdict = str(event.get("test_verdict") or "")
    quality_mode = str(event.get("quality_mode") or "off")
    quality_verdict = str(event.get("quality_verdict") or "")
    if (
        verdict in ("PASS", "skipped")
        and test_verdict in ("PASS", "skipped")
        and (quality_mode == "off" or quality_verdict in ("PASS", "skipped"))
    ):
        return _result("pass", ["check"])
    return _join_fix_path(event, verdict, blocks, fix_rounds, max_fix_rounds)


def _fix_escalation_error(event: dict[str, Any]) -> dict[str, Any]:
    """Map escalated fix setup failures to their edge and state text."""
    cause = str(event.get("cause") or "")
    if cause == "invalid-pick":
        return _result("invalid-escalation", [], terminal=True, state="NEEDS-PM: invalid escalation pick")
    if cause == "build-escalated":
        return _result(
            "escalation-build-failed", [], terminal=True, state="NEEDS-PM: cannot build escalated fix command"
        )
    if cause == "build-round-3":
        return _result("round-3-build-failed", [], terminal=True, state="NEEDS-PM: cannot build round 3 fix command")
    if cause == "no-coder":
        round_number = _as_int(event.get("round"), 2)
        return _result(
            "no-coder-available",
            [],
            terminal=True,
            state=f"NEEDS-PM: no coder available for round {round_number}",
        )
    raise TransitionError(f"unknown fix escalation error: {cause!r}")


def _fix_result(event: dict[str, Any]) -> dict[str, Any]:
    """Map a fix coder exit to a failure halt or the verify-fix edge."""
    round_number = _as_int(event.get("round"), 1)
    exit_code = _as_int(event.get("exit_code"))
    if round_number <= 1:
        if exit_code != 0:
            return _result("fix-failed", [], terminal=True, state="NEEDS-PM: fix failed")
        edge = "tester-fail" if str(event.get("test_verdict") or "") == "FAIL" else "fix-round-1"
        return _result(edge, ["verify-fix"])
    if exit_code != 0:
        return _result(
            f"fix-round-{round_number}-failed",
            [],
            terminal=True,
            state=f"NEEDS-PM: escalated coder exit {exit_code}",
        )
    return _result(f"fix-round-{round_number}-escalated", ["verify-fix"])


def _handle_fix(_record: dict[str, Any] | None, event: dict[str, Any]) -> dict[str, Any]:
    """Decide fix round errors, escalated rounds 2/3, and verify-fix continuation."""
    kind = str(event.get("event") or "")
    if kind in _FIX_SIMPLE_HALTS:
        edge, state_text = _FIX_SIMPLE_HALTS[kind]
        return _result(edge, [], terminal=True, state=state_text)
    if kind == "escalation-error":
        return _fix_escalation_error(event)
    if kind == "prepare-error":
        if str(event.get("kind") or "snapshot") == "save-state":
            return _result("save-fix-state-failed", [], terminal=True, state="NEEDS-PM: cannot save fix state")
        return _result("fix-snapshot-failed", [], terminal=True, state="NEEDS-PM: fix snapshot failed")
    if kind == "template-error":
        detail = str(event.get("detail") or "template error")
        return _result("template-error", [], terminal=True, state=_ensure_needs_pm(detail))
    if kind == "route-failed":
        exit_code = _as_int(event.get("exit_code"))
        reason = str(event.get("reason") or "no output")
        return _result("route-failed", [], terminal=True, state=f"NEEDS-PM: route failed (exit {exit_code}: {reason})")
    if kind == "result":
        return _fix_result(event)
    raise TransitionError(f"unknown fix event: {kind!r}")


def _handle_check(_record: dict[str, Any] | None, event: dict[str, Any]) -> dict[str, Any]:
    """Decide check stage skip, tier 1 gate, cache reuse, and check command exit."""
    kind = str(event.get("event") or "")
    if kind == "skip":
        return _result(str(event.get("reason") or "not-in-stages"), ["rebase"])
    if kind == "tree-error":
        return _result("tree-error", [], terminal=True, state="NEEDS-PM: cannot read tree")
    if kind == "tier1-error":
        cause = str(event.get("cause") or "")
        return _result("quality-error", [], terminal=True, state=f"NEEDS-PM: quality tier 1 failed: {cause}")
    if kind == "tier1-block":
        return _result("quality-block", [], terminal=True, state="NEEDS-PM: quality BLOCK in check")
    if kind == "cache-hit":
        return _result("check-reuse", ["rebase"])
    if kind == "result":
        exit_code = _as_int(event.get("exit_code"))
        if exit_code != 0:
            return _result("check-fail", [], terminal=True, state=f"NEEDS-PM: check failed (exit {exit_code})")
        return _result("check-reuse" if bool(event.get("reused_output")) else "pass", ["rebase"])
    raise TransitionError(f"unknown check event: {kind!r}")


def _handle_final(record: dict[str, Any] | None, event: dict[str, Any]) -> dict[str, Any]:
    """Format final READY variants and finalize unanswered-question or rebase-undo states."""
    kind = str(event.get("event") or "")
    if kind == "ready":
        if bool(event.get("no_review")):
            state_text = "READY (no review)"
        else:
            fix_rounds = _record_fix_rounds(record, event)
            if fix_rounds == 1:
                state_text = "READY (1 fix round)"
            elif fix_rounds >= 2:
                state_text = f"READY ({fix_rounds} fix rounds)"
            else:
                state_text = "READY"
        return _result("ready", ["pr"], terminal=True, state=state_text)
    if kind == "finalize":
        pending_state = str(event.get("pending_state") or "")
        is_ready = bool(event.get("ready")) or pending_state.startswith("READY")
        if is_ready and bool(event.get("unanswered_question")):
            pending_state, is_ready = "NEEDS-PM: unanswered question", False
        if not is_ready and bool(event.get("rebase_undo")):
            files = str(event.get("rebase_files") or "") or "unknown"
            detail = _strip_needs_pm(pending_state)
            text = f"NEEDS-PM: rebase conflict: {files} ({detail}; branch left as before the rebase)"
            return _result("rebase-conflict", [], terminal=True, state=text)
        if is_ready:
            return _result("ready", ["pr"], terminal=True, state=pending_state)
        edge = "unanswered-question" if pending_state == "NEEDS-PM: unanswered question" else "needs-pm"
        return _result(edge, [], terminal=True, state=pending_state)
    raise TransitionError(f"unknown final event: {kind!r}")


def _handle_pr(_record: dict[str, Any] | None, event: dict[str, Any]) -> dict[str, Any]:
    """Decide PR stage start and completion edges."""
    kind = str(event.get("event") or "")
    if kind == "start":
        return _result("start", ["pr"])
    if kind == "result":
        status = str(event.get("status") or "")
        if status in ("pass", "fail"):
            return _result(status, [], terminal=True, state=None)
        raise TransitionError(f"unknown pr status: {status!r}")
    raise TransitionError(f"unknown pr event: {kind!r}")


_STAGE_HANDLERS: dict[str, Callable[[dict[str, Any] | None, dict[str, Any]], dict[str, Any]]] = {
    "replace": _handle_replace,
    "rerun": _handle_rerun,
    "code": _handle_code,
    "gate": _handle_gate,
    "rebase": _handle_rebase,
    "verify": _handle_verify,
    "fork": _handle_fork,
    "test": _handle_test,
    "review": _handle_review,
    "quality": _handle_quality,
    "join": _handle_join,
    "fix": _handle_fix,
    "check": _handle_check,
    "final": _handle_final,
    "pr": _handle_pr,
}


def next_stage(record: Any, event: Any) -> dict[str, Any]:
    """Compute the next pipeline stage(s), edge name, and terminal state text.

    Args:
        record: Current pipeline record dict (or None when not yet initialized).
        event: Stage event payload containing ``stage``, ``event``, and stage fields.

    Returns:
        Dict with keys ``edge`` (str), ``next`` (list[str]), ``terminal`` (bool),
        and ``state`` (str or None).

    Raises:
        TransitionError: When ``event`` is missing required fields or names an unknown
            stage, event kind, or invalid numeric field.
    """
    if not isinstance(event, dict):
        raise TransitionError("event payload must be a JSON object")
    typed_event = cast(dict[str, Any], event)
    stage = typed_event.get("stage")
    if not isinstance(stage, str) or stage not in _STAGE_HANDLERS:
        raise TransitionError(f"unknown stage: {stage!r}")
    if record is not None and not isinstance(record, dict):
        raise TransitionError("pipeline record must be a JSON object or null")
    return _STAGE_HANDLERS[stage](cast(dict[str, Any] | None, record), typed_event)


__all__ = [
    "NEEDS_PM_REASONS",
    "STAGES",
    "STAGES_WITH_QUALITY",
    "TRANSITION_ROWS",
    "TransitionError",
    "next_stage",
]
