"""Unit tests for agentkit.chain.fix policy helpers."""

from __future__ import annotations

import io
import unittest
from unittest import mock

from agentkit.chain import fix


class FixPolicyTest(unittest.TestCase):
    """Pure fix-round marker, route-retry, cap-continue and coder-exit helpers."""

    def test_failed_marker_ignores_stale_output_before_offset(self) -> None:
        empty = fix.LogSlice(b"", 0, 0)
        stale = b"FAILED: deepcode start failed (no session created)\n"
        self.assertEqual(fix.failed_marker_from_bytes(fix.LogSlice(stale, len(stale), len(stale)), empty), "")
        appended = stale + b"FAILED: deepcode resume failed (no session created)\n"
        self.assertEqual(
            fix.failed_marker_from_bytes(fix.LogSlice(appended, len(stale), len(appended)), empty),
            "deepcode resume failed (no session created)",
        )
        # Shorter rewritten .out resets offset to 0.
        replaced = b"FAILED: fresh error\n"
        self.assertEqual(fix.failed_marker_from_bytes(fix.LogSlice(replaced, 999, len(replaced)), empty), "fresh error")
        # Mid-line offset inside a rewritten line still belongs to this attempt.
        self.assertEqual(fix.failed_marker_from_bytes(fix.LogSlice(replaced, 5, len(replaced)), empty), "fresh error")
        # Falls back to .log when .out has no fresh marker.
        log_data = b"ok\nFAILED: log reason\n"
        self.assertEqual(
            fix.failed_marker_from_bytes(
                fix.LogSlice(stale, len(stale), len(stale)),
                fix.LogSlice(log_data, 3, len(log_data)),
            ),
            "log reason",
        )
        # Caps extracted reason at 160 characters.
        long_reason = b"FAILED: " + (b"x" * 200) + b"\n"
        self.assertEqual(
            len(fix.failed_marker_from_bytes(fix.LogSlice(long_reason, 0, len(long_reason)), empty)),
            160,
        )
        # A >1 MiB file with a pre-attempt offset above 1 MiB must not reset to 0 and return a stale prefix marker.
        one_mib = 1024 * 1024
        oversized_prefix = stale + (b"a" * (one_mib - len(stale)))
        self.assertEqual(
            fix.failed_marker_from_bytes(
                fix.LogSlice(oversized_prefix, one_mib + 512, one_mib + 1024),
                empty,
            ),
            "",
        )

    def test_route_start_failure_reason_and_retry(self) -> None:
        self.assertTrue(fix.should_retry_route_reason("deepcode start failed (no session created)"))
        self.assertTrue(fix.should_retry_route_reason("deepcode resume failed (no session created)"))
        self.assertFalse(fix.should_retry_route_reason("boom"))
        self.assertFalse(fix.should_retry_route_reason("no output"))
        self.assertEqual(fix.route_last_line_from_text("line 1\n  boom   here \n\n"), "boom here")
        self.assertEqual(fix.route_last_line_from_text("   \n\n"), "no output")
        self.assertEqual(len(fix.route_last_line_from_text("z" * 200)), 160)
        # CLI main handles failed-marker length-prefixed stdin payload with real file sizes.
        out_data = b"FAILED: deepcode resume failed (no session created)\n"
        fake_stdin = mock.Mock(buffer=io.BytesIO(out_data))
        stdout = io.StringIO()
        with mock.patch.object(fix.sys, "stdin", fake_stdin), mock.patch.object(fix.sys, "stdout", stdout):
            exit_code = fix.main(["failed-marker", str(len(out_data)), "0", str(len(out_data)), "0", "0", "0"])
        self.assertEqual(exit_code, 0)
        self.assertEqual(stdout.getvalue().strip(), "deepcode resume failed (no session created)")

    def test_fix_cap_continue_retry_and_async_paths(self) -> None:
        self.assertTrue(fix.is_fix_cap_exit(124, "", "task"))
        self.assertTrue(fix.is_fix_cap_exit(1, "task exit 124\nextra\n", "task"))
        self.assertFalse(fix.is_fix_cap_exit(1, "task exit 1\n", "task"))
        self.assertFalse(fix.is_fix_cap_exit(1, "other exit 124\n", "task"))
        self.assertFalse(fix.is_fix_cap_exit(0, "task exit 124\n", "task"))

    def test_coder_failure_state_message(self) -> None:
        self.assertEqual(fix.coder_failure_state(7), "NEEDS-PM: coder interrupted (resume)")
        self.assertEqual(fix.coder_failure_state(3), "NEEDS-PM: coder exit 3")
        self.assertEqual(fix.coder_failure_state(124), "NEEDS-PM: coder exit 124")


if __name__ == "__main__":
    unittest.main()
