"""Unit tests for agentkit.shared.deps."""
from __future__ import annotations

import unittest
from types import SimpleNamespace

from agentkit.shared import deps


class DepsTest(unittest.TestCase):
    def test_configure_and_unknown(self):
        old = {name: getattr(deps, name) for name in ("brief", "config", "models", "safefile")}
        try:
            fake = SimpleNamespace(name="x")
            deps.configure(brief=fake)
            self.assertIs(deps.brief, fake)
            with self.assertRaises(ValueError):
                deps.configure(bogus=fake)
            deps.configure(brief=old["brief"], config=old["config"], models=old["models"], safefile=old["safefile"])
        finally:
            deps.configure(**old)


if __name__ == "__main__":
    unittest.main()
