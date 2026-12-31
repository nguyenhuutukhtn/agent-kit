"""Pure chain outcome state predicates shared by the registry and shell helpers."""

from __future__ import annotations

from agentkit.shared import chain_state


def review_verdict_state(state: object) -> bool:
    """Return True for NEEDS-PM states produced by reviewer verdict findings.

    Args:
        state: Chain state text to classify.

    Returns:
        True when the state names a reviewer verdict outcome.
    """
    text = state if isinstance(state, str) else ""
    return text.startswith(
        (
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
    )


def replaceable(
    state: object,
    fix_ran: bool = False,
    verify_passed: bool = True,
    coder_failed: bool = False,
) -> bool:
    """Return True when a reviewer replacement may start from this state.

    Args:
        state: Chain state text to check.
        fix_ran: Whether a fix round already ran.
        verify_passed: Whether Verify passed after the last change.
        coder_failed: Whether the coder exited before finishing.

    Returns:
        True when a replacement is allowed, else False.
    """
    text = state if isinstance(state, str) else ""
    if coder_failed and (text.startswith("NEEDS-PM: coder exit ") or text == "NEEDS-PM: coder interrupted (resume)"):
        return True
    if text.startswith(("NEEDS-PM: verify failed:", "NEEDS-PM: verify timeout:", "NEEDS-PM: verify env:")) and (
        verify_passed is False
    ):
        return True
    if review_verdict_state(text) or text in (
        "READY (no review)",
        chain_state.READY,
        "READY (1 fix round)",
        "READY (2 fix rounds)",
        "NEEDS-PM: review input missing",
    ):
        return True
    if text.startswith(
        (
            "NEEDS-PM: stopped by agent-stop",
            "NEEDS-PM: no reviewer verdict",
            "NEEDS-PM: no tester verdict",
            chain_state.CHAIN_DIED,
        )
    ):
        return True
    # Only a chain that already ran its fix round may be replaced after a failed fix, route or
    # post-fix Verify: the replacement reruns Verify on the post-fix tree and reviews it.
    return bool(fix_ran) and (
        text == "NEEDS-PM: fix failed"
        or text.startswith("NEEDS-PM: route failed")
        or text.startswith(
            (
                "NEEDS-PM: verify failed after fix:",
                "NEEDS-PM: verify timeout after fix:",
                "NEEDS-PM: verify env after fix:",
            )
        )
    )
