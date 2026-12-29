"""Unit tests for the load-scaled suite time budget."""

import os
import unittest
from unittest import mock

from agentkit.tests.test_suites import suite_timeout


class SuiteBudgetTest(unittest.TestCase):
    """Load-scaled suite time budgets."""

    def test_load_scaled_budget(self):
        cpus = os.cpu_count() or 1
        with mock.patch.dict(os.environ, {}, clear=False):
            os.environ.pop("AGENT_TEST_SUITE_TIMEOUT", None)
            os.environ["AGENT_TEST_LOAD"] = str(cpus * 2)
            self.assertGreaterEqual(suite_timeout("unit"), 600.0)
            self.assertGreaterEqual(suite_timeout("run"), 1800.0)
            os.environ["AGENT_TEST_LOAD"] = str(cpus)
            self.assertEqual(suite_timeout("unit"), 300.0)
            os.environ["AGENT_TEST_LOAD"] = str(cpus / 2)
            self.assertEqual(suite_timeout("unit"), 300.0)
            self.assertEqual(suite_timeout("run"), 900.0)
