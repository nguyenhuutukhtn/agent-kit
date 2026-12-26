"""Unit tests for agentkit.shared.pipeline_view."""

from __future__ import annotations

import json
import os
import tempfile
import unittest

from agentkit.shared.pipeline_view import chain_pipeline


class PipelineViewTest(unittest.TestCase):
    def _write(self, runs: str, text: str) -> None:
        os.makedirs(os.path.join(runs, "chains"))
        with open(os.path.join(runs, "chains", "X.pipeline.json"), "w", encoding="utf-8") as f:
            f.write(text)

    def test_missing_and_invalid(self):
        with tempfile.TemporaryDirectory() as runs:
            self.assertIsNone(chain_pipeline(runs, "X"))
            self._write(runs, "{bad")
            self.assertIsNone(chain_pipeline(runs, "X"))

    def test_no_stages_list(self):
        with tempfile.TemporaryDirectory() as runs:
            self._write(runs, json.dumps({"stages": 3}))
            self.assertIsNone(chain_pipeline(runs, "X"))

    def test_passthrough_filters(self):
        with tempfile.TemporaryDirectory() as runs:
            self._write(
                runs,
                json.dumps(
                    {
                        "fix_rounds": "x",
                        "reason": "r",
                        "stages": [{"name": "code", "status": "done", "extra": 1}, {"status": "no name"}, "junk"],
                    }
                ),
            )
            out = chain_pipeline(runs, "X")
            assert out is not None
            self.assertEqual(out["fix_rounds"], 0)
            self.assertEqual(out["reason"], "r")
            self.assertEqual(len(out["stages"]), 1)
            self.assertEqual(out["stages"][0]["name"], "code")
            self.assertNotIn("extra", out["stages"][0])
            self.assertIsNone(out["stages"][0]["agent"])

    def test_redacts_and_bounds_text(self):
        with tempfile.TemporaryDirectory() as runs:
            self._write(
                runs,
                json.dumps(
                    {
                        "reason": "failed with password=hunter2",
                        "stages": [{"name": "code", "status": "held", "question": "use token=abcd1234 " + "x" * 5000}],
                    }
                ),
            )
            out = chain_pipeline(runs, "X")
            assert out is not None
            self.assertNotIn("hunter2", out["reason"])
            q = out["stages"][0]["question"]
            self.assertNotIn("abcd1234", q)
            self.assertLessEqual(len(q), 2001)


if __name__ == "__main__":
    unittest.main()
