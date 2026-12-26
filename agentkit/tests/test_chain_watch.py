import datetime
import os
import tempfile
import unittest

from agentkit import chain_watch as cw

CUT = datetime.datetime(2026, 1, 1, 12, 0, tzinfo=datetime.timezone.utc)


class ShouldWatchTest(unittest.TestCase):
    def test_running_always(self):
        self.assertTrue(cw.should_watch({'state': 'running', 'started': 'junk'}, CUT))

    def test_old_ready_and_needs_pm_skipped(self):
        for state in ('READY', 'NEEDS-PM: x'):
            self.assertFalse(cw.should_watch({'state': state, 'started': '2026-01-01T11:00:00+00:00'}, CUT))

    def test_fast_ready_after_cutoff_watched(self):
        for state in ('READY', 'NEEDS-PM: x'):
            self.assertTrue(cw.should_watch({'state': state, 'started': '2026-01-01T12:00:05+00:00'}, CUT))
            self.assertTrue(cw.should_watch({'state': state, 'started': '2026-01-01T12:00:05'}, CUT))

    def test_bad_started_terminal_skipped(self):
        self.assertFalse(cw.should_watch({'state': 'READY', 'started': None}, CUT))


class InRepoTest(unittest.TestCase):
    def test_matches(self):
        with tempfile.TemporaryDirectory() as d:
            d = os.path.realpath(d)
            self.assertTrue(cw.in_repo({'id': 'a', 'state': 'running', 'root': d + '/x'}, d, None))
            self.assertTrue(cw.in_repo({'id': 'a', 'state': 'running', 'repo': d}, '/nowhere', d))
            self.assertFalse(cw.in_repo({'id': 'a', 'state': 'running', 'root': '/elsewhere'}, d, d))
            self.assertFalse(cw.in_repo({'id': 'a', 'root': d}, d, None))


class EnvSecondsTest(unittest.TestCase):
    def test_values(self):
        self.assertEqual(cw.env_seconds('5', 60), 5)
        self.assertEqual(cw.env_seconds('inf', 60), 60)
        self.assertEqual(cw.env_seconds('x', 60), 60)
        self.assertEqual(cw.env_seconds('0', 2, positive=True), 2)
        self.assertEqual(cw.env_seconds('0', 60), 0)


if __name__ == '__main__':
    unittest.main()
