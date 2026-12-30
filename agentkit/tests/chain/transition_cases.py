"""Table-driven case data for agentkit.chain.transitions unit tests."""

from __future__ import annotations

from typing import Any

CaseSpec = tuple[dict[str, Any] | None, dict[str, Any], list[str], bool, str | None]


def event(stage: str, event_kind: str, /, **extra: Any) -> dict[str, Any]:
    """Build one stage transition event dictionary."""
    payload: dict[str, Any] = {"stage": stage, "event": event_kind}
    payload.update(extra)
    return payload


def _next(payload: dict[str, Any], expected_next: list[str]) -> CaseSpec:
    return (None, payload, expected_next, False, None)


def _halt(payload: dict[str, Any], state: str | None = None) -> CaseSpec:
    return (None, payload, [], True, state)


def capped_replace_event() -> dict[str, Any]:
    return event(
        "replace",
        "classify",
        state="NEEDS-PM: coder exit 124",
        tree_matches=True,
        coder_failed=True,
        coder_exit="124",
        coder_changed_tree=False,
    )


def join_review_fix_event(**extra: Any) -> dict[str, Any]:
    payload = event("join", "evaluate", verdict="FIX", rl_blocks=1, findings_nonempty=True, test_verdict="skipped")
    payload.update(extra)
    return payload


def join_quality_fix_event(**extra: Any) -> dict[str, Any]:
    payload = event(
        "join",
        "evaluate",
        verdict="PASS",
        quality_mode="threshold",
        quality_verdict="FIX",
        findings_nonempty=True,
        test_verdict="skipped",
    )
    payload.update(extra)
    return payload


def join_imprecise_fix_event(**extra: Any) -> dict[str, Any]:
    payload = event(
        "join",
        "evaluate",
        verdict="FIX",
        findings_nonempty=False,
        fix_rounds=0,
        max_fix_rounds=1,
        test_verdict="skipped",
    )
    payload.update(extra)
    return payload


TRANSITION_CASES: dict[tuple[str, str, str], CaseSpec] = {
    ("replace", "verify", "pm-fix"): _next(
        event("replace", "classify", state="NEEDS-PM: design finding", tree_matches=True), ["verify", "review"]
    ),
    ("replace", "verify", "changed"): _next(
        event("replace", "classify", state="READY", tree_matches=False), ["verify", "review"]
    ),
    ("replace", "verify", "coder-failed"): _next(
        event(
            "replace",
            "classify",
            state="NEEDS-PM: coder exit 3",
            tree_matches=True,
            coder_failed=True,
            coder_exit="3",
            verify_passed=False,
        ),
        ["verify", "review"],
    ),
    ("replace", "verify-fix", "post-fix"): _next(
        event("replace", "classify", state="running", tree_matches=False, fix_ran=True, verify_passed=True),
        ["verify-fix", "review"],
    ),
    ("replace", "review", "same"): _next(
        event("replace", "classify", state="READY", tree_matches=True, verify_passed=True), ["review"]
    ),
    ("replace", "halt", "cap-refused"): _halt(capped_replace_event()),
    ("rerun", "code", "rerun"): _next(
        event("rerun", "plan", from_stage="code", also_reset=[]),
        ["code", "rebase", "verify", "test", "review", "join", "check"],
    ),
    ("rerun", "gate", "rerun"): _next(
        event("rerun", "plan", from_stage="gate", also_reset=[]),
        ["gate", "rebase", "verify", "test", "review", "join", "check"],
    ),
    ("rerun", "verify", "rerun"): _next(
        event("rerun", "plan", from_stage="verify", also_reset=["gate"]),
        ["gate", "rebase", "verify", "test", "review", "join", "check"],
    ),
    ("rerun", "test", "rerun"): _next(
        event("rerun", "plan", from_stage="test", also_reset=[]), ["test", "review", "join", "check"]
    ),
    ("rerun", "review", "rerun"): _next(
        event("rerun", "plan", from_stage="review", also_reset=[]), ["review", "join", "check"]
    ),
    ("rerun", "quality", "rerun"): _next(
        event("rerun", "plan", from_stage="quality", also_reset=[]), ["quality", "join", "check"]
    ),
    ("rerun", "join", "rerun"): _next(event("rerun", "plan", from_stage="join", also_reset=[]), ["join", "check"]),
    ("rerun", "check", "rerun"): _next(event("rerun", "plan", from_stage="check", also_reset=[]), ["check"]),
    ("code", "fork", "not-in-stages"): _next(event("code", "skip", reason="not-in-stages"), ["test", "review"]),
    ("code", "halt", "no-route"): _halt(event("code", "no-route"), "NEEDS-PM: no coding route available"),
    ("code", "code", "ask-route"): _next(event("code", "ask-route"), ["code"]),
    ("code", "halt", "ask-declined"): _halt(event("code", "ask-declined"), "NEEDS-PM: route pick declined for code"),
    ("code", "code", "approved-ask"): _next(event("code", "approved-ask"), ["code"]),
    ("code", "halt", "template-error"): _halt(
        event("code", "template-error", detail="docs/prompts/code:1: unknown placeholder {{x}}"),
        "NEEDS-PM: docs/prompts/code:1: unknown placeholder {{x}}",
    ),
    ("code", "code", "question"): _next(event("code", "question"), ["code"]),
    ("code", "code", "resumed-answer"): _next(event("code", "resumed-answer"), ["code"]),
    ("code", "halt", "open-question"): _halt(
        event("code", "open-question"), "NEEDS-PM: worker ended with an open question"
    ),
    ("code", "halt", "exit-N"): _halt(
        event("code", "exit", exit_code=3, cap_continued=False), "NEEDS-PM: coder exit 3"
    ),
    ("code", "gate", "pass"): _next(event("code", "exit", exit_code=124, cap_continued=True), ["gate"]),
    ("gate", "rebase", "pass"): _next(event("gate", "result", passed=True, rerun_gate=False), ["rebase"]),
    ("gate", "rebase", "gate-rerun"): _next(event("gate", "result", passed=True, rerun_gate=True), ["rebase"]),
    ("gate", "halt", "acceptance-gate"): _halt(
        event("gate", "result", passed=False, reason="missing bullet 2"), "NEEDS-PM: acceptance gate: missing bullet 2"
    ),
    ("rebase", "halt", "rebase-blocked"): _halt(
        event("rebase", "blocked", reason="cannot fetch origin/main"),
        "NEEDS-PM: rebase blocked: cannot fetch origin/main",
    ),
    ("rebase", "halt", "rebase-conflict"): _halt(
        event("rebase", "conflict", files="a.py", reason="coder exit 1"),
        "NEEDS-PM: rebase conflict: a.py (coder exit 1; branch left as before the rebase)",
    ),
    ("rebase", "verify", "rebase-resolved"): _next(event("rebase", "resolved"), ["verify"]),
    ("rebase", "verify", "clean"): _next(event("rebase", "clean"), ["verify"]),
    ("rebase", "verify", "up-to-date"): _next(event("rebase", "up-to-date"), ["verify"]),
    ("rebase", "verify", "off"): _next(event("rebase", "off"), ["verify"]),
    ("rebase", "verify", "skipped"): _next(event("rebase", "skipped"), ["verify"]),
    ("rebase", "rebase", "base-moved-rerun"): _next(
        event("rebase", "post-check", probe_rc=0, behind=2, retry=0, rebase_ref="sha"), ["rebase"]
    ),
    ("rebase", "final", "pass"): _next(event("rebase", "post-check", probe_rc=0, behind=0, retry=0), ["final"]),
    ("verify", "halt", "verify-error"): _halt(
        event("verify", "result", status=0, infra_error="cannot save Verify evidence"),
        "NEEDS-PM: cannot save Verify evidence",
    ),
    ("verify", "halt", "verify-fail"): _halt(
        event("verify", "result", status=4, phase="verify-fix", failed="pytest", detail="log build/logs/x.log"),
        "NEEDS-PM: verify timeout after fix: pytest (log build/logs/x.log)",
    ),
    ("verify", "fork", "pass"): _next(event("verify", "result", status=0, phase="verify"), ["test", "review"]),
    ("verify", "join", "pass"): _next(event("verify", "result", status=0, phase="verify-fix"), ["join"]),
    ("fork", "check", "no-review"): _next(event("fork", "enter", no_review=True), ["check"]),
    ("fork", "check", "not-in-stages"): _next(
        event("fork", "enter", no_review=False, run_test=False, run_review=False, quality_mode="off"), ["check"]
    ),
    ("fork", "test", "fork"): _next(
        event("fork", "enter", no_review=False, run_test=True, run_review=True, quality_mode="threshold"),
        ["test", "review", "quality"],
    ),
    ("test", "review", "size-S"): _next(event("test", "skip", reason="size-S"), ["review"]),
    ("test", "review", "no-tester"): _next(event("test", "skip", reason="no-tester"), ["review"]),
    ("test", "review", "not-in-stages"): _next(event("test", "skip", reason="not-in-stages"), ["review"]),
    ("test", "review", "Tester: none"): _next(event("test", "skip", reason="Tester: none"), ["review"]),
    ("test", "review", "no-review"): _next(event("test", "skip", reason="no-review"), ["review"]),
    ("test", "review", "harness"): _next(event("test", "smoke-fail"), ["review"]),
    ("test", "join", "no-route"): _next(event("test", "no-route"), ["join"]),
    ("test", "join", "ask-declined"): _next(event("test", "ask-declined"), ["join"]),
    ("test", "join", "template-error"): _next(event("test", "template-error"), ["join"]),
    ("test", "join", "verdict-pass"): _next(event("test", "result", verdict="PASS"), ["join"]),
    ("test", "join", "verdict-fail"): _next(event("test", "result", verdict="FAIL"), ["join"]),
    ("test", "join", "no-verdict"): _next(event("test", "result", verdict="none"), ["join"]),
    ("review", "join", "no-review"): _next(event("review", "skip", reason="no-review"), ["join"]),
    ("review", "join", "not-in-stages"): _next(event("review", "skip", reason="not-in-stages"), ["join"]),
    ("review", "halt", "review-error"): _halt(
        event("review", "error", cause="cannot-read-base"), "NEEDS-PM: cannot read base branch"
    ),
    ("review", "halt", "no-route"): _halt(
        event("review", "error", cause="no-route"), "NEEDS-PM: no review route available"
    ),
    ("review", "halt", "ask-declined"): _halt(
        event("review", "error", cause="ask-declined"), "NEEDS-PM: route pick declined for review"
    ),
    ("review", "halt", "template-error"): _halt(
        event("review", "error", cause="template-error", detail="bad template"), "NEEDS-PM: bad template"
    ),
    ("review", "halt", "tree-changed"): _halt(
        event("review", "error", cause="tree-changed", detail="changed"), "NEEDS-PM: reviewer changed the tree"
    ),
    ("review", "halt", "no-verdict"): _halt(
        event("review", "error", cause="no-verdict"), "NEEDS-PM: no reviewer verdict"
    ),
    ("review", "quality", "verdict-pass"): _next(event("review", "result", verdict="PASS"), ["quality"]),
    ("review", "quality", "verdict-fix"): _next(event("review", "result", verdict="FIX"), ["quality"]),
    ("quality", "join", "no-review"): _next(event("quality", "skip", reason="no-review"), ["join"]),
    ("quality", "join", "diff-below-threshold"): _next(
        event("quality", "skip", reason="diff-below-threshold"), ["join"]
    ),
    ("quality", "halt", "quality-error"): _halt(
        event("quality", "error", cause="tier1-error", detail="git diff failed"),
        "NEEDS-PM: quality tier 1 failed: git diff failed",
    ),
    ("quality", "halt", "no-route"): _halt(
        event("quality", "error", cause="no-route"), "NEEDS-PM: no quality route available"
    ),
    ("quality", "halt", "ask-declined"): _halt(
        event("quality", "error", cause="ask-declined"), "NEEDS-PM: route pick declined for quality"
    ),
    ("quality", "halt", "template-error"): _halt(
        event("quality", "error", cause="checklist-error"), "NEEDS-PM: cannot read quality checklist"
    ),
    ("quality", "halt", "tree-changed"): _halt(
        event("quality", "error", cause="tree-changed"), "NEEDS-PM: quality reviewer changed the tree"
    ),
    ("quality", "halt", "no-verdict"): _halt(
        event("quality", "error", cause="no-verdict", id="T1"),
        "NEEDS-PM: quality produced no verdict (build/logs/T1-quality.log)",
    ),
    ("quality", "join", "quality-block"): _next(event("quality", "result", verdict="PASS", block_count=1), ["join"]),
    ("quality", "join", "verdict-pass"): _next(event("quality", "result", verdict="PASS", block_count=0), ["join"]),
    ("join", "check", "no-review"): _next(event("join", "skip", reason="no-review"), ["check"]),
    ("join", "check", "not-in-stages"): _next(event("join", "skip", reason="not-in-stages"), ["check"]),
    ("join", "halt", "tree-changed"): _halt(
        event("join", "evaluate", join_tree_status=1), "NEEDS-PM: reviewer changed the tree"
    ),
    ("join", "halt", "tree-error"): _halt(event("join", "evaluate", join_tree_status=2), "NEEDS-PM: cannot read tree"),
    ("join", "halt", "template-error"): _halt(
        event("join", "evaluate", test_verdict="template-error", test_err="bad prompt"), "NEEDS-PM: bad prompt"
    ),
    ("join", "halt", "route-error"): _halt(
        event("join", "evaluate", test_verdict="route-error", test_err="no qc route available"),
        "NEEDS-PM: no qc route available",
    ),
    ("join", "halt", "declined"): _halt(
        event("join", "evaluate", test_verdict="declined", test_err="route pick declined for test"),
        "NEEDS-PM: route pick declined for test",
    ),
    ("join", "halt", "review-error"): _halt(
        event("join", "evaluate", review_error="NEEDS-PM: no review route available"),
        "NEEDS-PM: no review route available",
    ),
    ("join", "halt", "quality-error"): _halt(
        event("join", "evaluate", quality_error="NEEDS-PM: no quality route available"),
        "NEEDS-PM: no quality route available",
    ),
    ("join", "halt", "harness"): _halt(
        event("join", "evaluate", test_verdict="held", test_harness_reason="harness: missing stub"),
        "NEEDS-PM: harness: missing stub",
    ),
    ("join", "halt", "review-input-missing"): _halt(
        event("join", "evaluate", verdict="FIX", missing_input=True, test_verdict="skipped"),
        "NEEDS-PM: review input missing",
    ),
    ("join", "halt", "design-finding"): _halt(
        event("join", "evaluate", verdict="FIX", has_design=True, test_verdict="skipped"), "NEEDS-PM: design finding"
    ),
    ("join", "halt", "budget-exhausted"): _halt(
        join_imprecise_fix_event(fix_rounds=1, max_fix_rounds=1, replace=True),
        "NEEDS-PM: FIX after one fix round",
    ),
    ("join", "halt", "imprecise-fix"): _halt(join_imprecise_fix_event(), "NEEDS-PM: FIX without precise findings"),
    ("join", "halt", "no-tester-verdict"): _halt(
        event("join", "evaluate", verdict="PASS", test_verdict="none"), "NEEDS-PM: no tester verdict"
    ),
    ("join", "check", "pass"): _next(
        event(
            "join", "evaluate", verdict="PASS", test_verdict="PASS", quality_mode="threshold", quality_verdict="PASS"
        ),
        ["check"],
    ),
    ("join", "fix", "review-fix"): _next(join_review_fix_event(fix_rounds=0, max_fix_rounds=1), ["fix"]),
    ("join", "fix", "quality-block"): _next(join_quality_fix_event(fix_rounds=0, max_fix_rounds=1), ["fix"]),
    ("join", "fix", "both-fail"): _next(
        event(
            "join",
            "evaluate",
            verdict="FIX",
            rl_blocks=1,
            findings_nonempty=True,
            test_verdict="FAIL",
            fix_rounds=0,
            max_fix_rounds=1,
        ),
        ["fix"],
    ),
    ("join", "fix", "tester-fail"): _next(
        event("join", "evaluate", verdict="PASS", test_verdict="FAIL", fix_rounds=0, max_fix_rounds=1), ["fix"]
    ),
    ("join", "halt", "review-fix:diverging"): _halt(
        join_review_fix_event(fix_rounds=1, max_fix_rounds=2, diverging=True),
        "NEEDS-PM: fix rounds diverging",
    ),
    ("join", "halt", "quality-block:diverging"): _halt(
        join_quality_fix_event(fix_rounds=1, max_fix_rounds=2, diverging=True),
        "NEEDS-PM: fix rounds diverging",
    ),
    ("join", "halt", "both-fail:diverging"): _halt(
        event(
            "join",
            "evaluate",
            verdict="FIX",
            rl_blocks=1,
            findings_nonempty=True,
            test_verdict="FAIL",
            fix_rounds=1,
            max_fix_rounds=2,
            diverging=True,
        ),
        "NEEDS-PM: fix rounds diverging",
    ),
    ("join", "halt", "tester-fail:diverging"): _halt(
        event("join", "evaluate", verdict="PASS", test_verdict="FAIL", fix_rounds=1, max_fix_rounds=2, diverging=True),
        "NEEDS-PM: fix rounds diverging",
    ),
    ("join", "halt", "review-fix"): _halt(
        join_review_fix_event(rl_blocks=2, fix_rounds=1, max_fix_rounds=1),
        "NEEDS-PM: BLOCK after 1 fix rounds",
    ),
    ("join", "halt", "quality-block"): _halt(
        join_quality_fix_event(fix_rounds=1, max_fix_rounds=1), "NEEDS-PM: FIX after one fix round"
    ),
    ("join", "halt", "both-fail"): _halt(
        event(
            "join",
            "evaluate",
            verdict="FIX",
            rl_blocks=1,
            findings_nonempty=True,
            test_verdict="FAIL",
            fix_rounds=2,
            max_fix_rounds=2,
        ),
        "NEEDS-PM: BLOCK after 2 fix rounds",
    ),
    ("join", "halt", "tester-fail"): _halt(
        event("join", "evaluate", verdict="PASS", test_verdict="FAIL", fix_rounds=1, max_fix_rounds=1),
        "NEEDS-PM: tester FAIL after one fix round",
    ),
    ("fix", "halt", "fix-snapshot-failed"): _halt(
        event("fix", "prepare-error", kind="snapshot"), "NEEDS-PM: fix snapshot failed"
    ),
    ("fix", "halt", "save-fix-state-failed"): _halt(
        event("fix", "prepare-error", kind="save-state"), "NEEDS-PM: cannot save fix state"
    ),
    ("fix", "halt", "template-error"): _halt(
        event("fix", "template-error", detail="bad fix tpl"), "NEEDS-PM: bad fix tpl"
    ),
    ("fix", "halt", "no-route"): _halt(event("fix", "no-route"), "NEEDS-PM: no coding route available"),
    ("fix", "halt", "ask-declined"): _halt(event("fix", "ask-declined"), "NEEDS-PM: route pick declined for code"),
    ("fix", "halt", "no-higher-coder"): _halt(
        event("fix", "no-higher-coder"), "NEEDS-PM: no higher coder available for round 2"
    ),
    ("fix", "halt", "invalid-escalation"): _halt(
        event("fix", "escalation-error", cause="invalid-pick"), "NEEDS-PM: invalid escalation pick"
    ),
    ("fix", "halt", "escalation-build-failed"): _halt(
        event("fix", "escalation-error", cause="build-escalated"),
        "NEEDS-PM: cannot build escalated fix command",
    ),
    ("fix", "halt", "round-3-build-failed"): _halt(
        event("fix", "escalation-error", cause="build-round-3"), "NEEDS-PM: cannot build round 3 fix command"
    ),
    ("fix", "halt", "no-coder-available"): _halt(
        event("fix", "escalation-error", cause="no-coder", round=3), "NEEDS-PM: no coder available for round 3"
    ),
    ("fix", "halt", "route-failed"): _halt(
        event("fix", "route-failed", exit_code=4, reason="boom"), "NEEDS-PM: route failed (exit 4: boom)"
    ),
    ("fix", "halt", "fix-failed"): _halt(event("fix", "result", round=1, exit_code=1), "NEEDS-PM: fix failed"),
    ("fix", "halt", "fix-round-2-failed"): _halt(
        event("fix", "result", round=2, exit_code=5), "NEEDS-PM: escalated coder exit 5"
    ),
    ("fix", "halt", "fix-round-3-failed"): _halt(
        event("fix", "result", round=3, exit_code=5), "NEEDS-PM: escalated coder exit 5"
    ),
    ("fix", "verify-fix", "fix-round-1"): _next(
        event("fix", "result", round=1, exit_code=0, test_verdict="PASS"), ["verify-fix"]
    ),
    ("fix", "verify-fix", "tester-fail"): _next(
        event("fix", "result", round=1, exit_code=0, test_verdict="FAIL"), ["verify-fix"]
    ),
    ("fix", "verify-fix", "fix-round-2-escalated"): _next(
        event("fix", "result", round=2, exit_code=0, test_verdict="PASS"), ["verify-fix"]
    ),
    ("fix", "verify-fix", "fix-round-3-escalated"): _next(
        event("fix", "result", round=3, exit_code=0, test_verdict="PASS"), ["verify-fix"]
    ),
    ("check", "rebase", "not-in-stages"): _next(event("check", "skip", reason="not-in-stages"), ["rebase"]),
    ("check", "halt", "tree-error"): _halt(event("check", "tree-error"), "NEEDS-PM: cannot read tree"),
    ("check", "halt", "quality-error"): _halt(
        event("check", "tier1-error", cause="bad diff"), "NEEDS-PM: quality tier 1 failed: bad diff"
    ),
    ("check", "halt", "quality-block"): _halt(event("check", "tier1-block"), "NEEDS-PM: quality BLOCK in check"),
    ("check", "rebase", "check-reuse"): _next(event("check", "cache-hit"), ["rebase"]),
    ("check", "halt", "check-fail"): _halt(event("check", "result", exit_code=2), "NEEDS-PM: check failed (exit 2)"),
    ("check", "rebase", "pass"): _next(event("check", "result", exit_code=0, reused_output=False), ["rebase"]),
    ("final", "pr", "ready"): (None, event("final", "ready", no_review=False, fix_rounds=0), ["pr"], True, "READY"),
    ("final", "halt", "unanswered-question"): _halt(
        event("final", "finalize", pending_state="READY", ready=True, unanswered_question=True),
        "NEEDS-PM: unanswered question",
    ),
    ("final", "halt", "rebase-conflict"): _halt(
        event(
            "final",
            "finalize",
            pending_state="NEEDS-PM: verify failed: t",
            ready=False,
            rebase_undo=True,
            rebase_files="a.py",
        ),
        "NEEDS-PM: rebase conflict: a.py (verify failed: t; branch left as before the rebase)",
    ),
    ("final", "halt", "needs-pm"): _halt(
        event("final", "finalize", pending_state="NEEDS-PM: fix failed", ready=False), "NEEDS-PM: fix failed"
    ),
    ("pr", "pr", "start"): _next(event("pr", "start"), ["pr"]),
    ("pr", "done", "pass"): _halt(event("pr", "result", status="pass")),
    ("pr", "halt", "fail"): _halt(event("pr", "result", status="fail")),
}

SAMPLE_NEEDS_PM_EVENTS: tuple[dict[str, Any], ...] = (
    event("code", "template-error", detail="docs/prompts/code:1: unknown placeholder {{x}}"),
    event("gate", "result", passed=False, reason="missing bullet 2"),
    join_review_fix_event(fix_rounds=1, max_fix_rounds=1),
    event("rebase", "catchup-note-failed"),
    event("rebase", "catchup-commit-failed"),
    event("review", "error", cause="cannot-determine-base"),
    event("quality", "error", cause="diff-error", detail="git error"),
    event("review", "error", cause="cannot-read-base"),
    event("quality", "error", cause="checklist-error"),
    event("check", "tree-error"),
    event("review", "error", cause="cannot-record-review"),
    event("review", "error", cause="cannot-rotate-log"),
    event("fix", "prepare-error", kind="save-state"),
    event("verify", "result", status=0, infra_error="cannot save review state"),
    event("verify", "result", status=0, infra_error="cannot save Verify evidence"),
    event("review", "error", cause="cannot-write-diff"),
    event("rebase", "catchup-failed"),
    event("check", "result", exit_code=2),
    event("code", "exit", exit_code=3),
    event("code", "exit", exit_code=7),
    event("join", "evaluate", verdict="FIX", has_design=True, test_verdict="skipped"),
    event("fix", "result", round=2, exit_code=5),
    event("fix", "result", round=1, exit_code=1),
    join_review_fix_event(fix_rounds=1, max_fix_rounds=2, diverging=True),
    event("fix", "prepare-error", kind="snapshot"),
    join_quality_fix_event(fix_rounds=2, max_fix_rounds=2),
    join_quality_fix_event(fix_rounds=1, max_fix_rounds=1),
    join_review_fix_event(fix_rounds=1, max_fix_rounds=2, prev_findings_count=3, cur_findings_count=3),
    join_imprecise_fix_event(),
    event("join", "evaluate", test_verdict="held", test_harness_reason="harness: missing script"),
    event("review", "error", cause="invalid-timer"),
    event("review", "error", cause="invalid-cmd"),
    event("rebase", "merge-in-progress", worktree="/tmp/wt"),
    event("code", "no-route"),
    event("fix", "no-higher-coder"),
    event("join", "evaluate", test_verdict="route-error", test_err="no qc route available"),
    event("quality", "error", cause="no-route"),
    event("quality", "error", cause="restore-no-verdict"),
    event("review", "error", cause="no-route"),
    event("review", "error", cause="no-verdict"),
    event("review", "error", cause="nostart", detail="refused", launch_log="build/logs/T1-review.launch.log"),
    event("review", "error", cause="no-verdict", provider_down=True),
    event("review", "error", cause="no-verdict", start_failed=True),
    event("review", "error", cause="quota", tried="agy-1"),
    event("join", "evaluate", verdict="PASS", test_verdict="none"),
    event(
        "join",
        "evaluate",
        test_verdict="route-error",
        test_err="no tester verdict (nostart: refused; launch log build/logs/T1-test.launch.log)",
    ),
    event("check", "tier1-block"),
    event("quality", "error", cause="no-verdict", id="T1"),
    event("quality", "error", cause="tree-changed"),
    event("check", "tier1-error", cause="bad diff"),
    event("rebase", "blocked", reason="cannot fetch origin/main"),
    event("rebase", "conflict", files="a.py", reason="coder exit 1"),
    event("rebase", "catchup-conflict", files="a.py", worktree="/tmp/wt"),
    event("join", "evaluate", verdict="FIX", missing_input=True, test_verdict="skipped"),
    event("review", "error", cause="tree-changed", detail="changed"),
    event("join", "evaluate", verdict="FIX", findings_write_failed=True, test_verdict="skipped"),
    event("fix", "route-failed", exit_code=4, reason="boom"),
    event("code", "ask-declined"),
    event("join", "evaluate", verdict="PASS", test_verdict="FAIL", fix_rounds=2, max_fix_rounds=2),
    event("join", "evaluate", verdict="PASS", test_verdict="FAIL", fix_rounds=1, max_fix_rounds=1),
    event("join", "evaluate", test_verdict="route-error", test_err=""),
    event("final", "finalize", pending_state="READY", ready=True, unanswered_question=True),
    event("verify", "result", status=1, phase="verify", failed="pytest", detail="log build/logs/T1.verify.log"),
    event("verify", "result", status=1, phase="verify-fix", failed="pytest", detail="log build/logs/T1.verify.log"),
    event("code", "open-question"),
    event("join", "triage-error"),
    event("fix", "escalation-error", cause="invalid-pick"),
    event("fix", "escalation-error", cause="build-escalated"),
    event("fix", "escalation-error", cause="build-round-3"),
    event("fix", "escalation-error", cause="no-coder", round=3),
)
