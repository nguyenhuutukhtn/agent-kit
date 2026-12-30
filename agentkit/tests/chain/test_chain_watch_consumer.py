"""Regression test for the unchanged wait consumer `agentkit.chain_watch` (outside the brief's Owns)."""

from __future__ import annotations

import datetime
import unittest
from collections.abc import Callable
from typing import Any, cast

from agentkit import chain_watch
from agentkit.chain import transitions

CUTOFF = datetime.datetime(2026, 12, 30, 12, 0, tzinfo=datetime.UTC)
SHOULD_WATCH = cast(Callable[[dict[str, Any], datetime.datetime], bool], cast(Any, chain_watch).should_watch)


class ChainWatchConsumerTest(unittest.TestCase):
    """Checks terminal and nonterminal transition states against the wait consumer."""

    def test_ready_and_needs_pm_states_from_transitions_stay_terminal_to_wait_consumer(self) -> None:
        ready = transitions.next_stage(None, {"stage": "final", "event": "ready", "no_review": False, "fix_rounds": 1})
        needs_pm = transitions.next_stage(None, {"stage": "code", "event": "no-route"})
        self.assertEqual(ready["state"], "READY (1 fix round)")
        self.assertEqual(needs_pm["state"], "NEEDS-PM: no coding route available")
        for result in (ready, needs_pm):
            state = result["state"]
            assert state is not None
            old = {"state": state, "started": (CUTOFF - datetime.timedelta(minutes=1)).isoformat()}
            fresh = {"state": state, "started": (CUTOFF + datetime.timedelta(minutes=1)).isoformat()}
            self.assertFalse(SHOULD_WATCH(old, CUTOFF))
            self.assertTrue(SHOULD_WATCH(fresh, CUTOFF))
        self.assertTrue(SHOULD_WATCH({"state": "running", "started": CUTOFF.isoformat()}, CUTOFF))

    def test_nonterminal_transition_has_no_terminal_state_for_wait_consumer(self) -> None:
        result = transitions.next_stage(
            None,
            {
                "stage": "join",
                "event": "evaluate",
                "join_tree_status": 0,
                "verdict": "",
                "findings": {},
                "fix_rounds": 0,
                "max_fix_rounds": 3,
                "review": True,
                "tester": False,
                "quality": False,
            },
        )
        self.assertFalse(result["terminal"])
        self.assertIsNone(result["state"])
        self.assertEqual(result["next"], ["fix"])


if __name__ == "__main__":
    unittest.main()
