"""Regression test for the `agent-chain --wait` consumer while a coder question is open."""

from __future__ import annotations

import json
import unittest

from agentkit.tests.chain.chain_fixture import SOURCE, ChainFixture


class WaitConsumerRegressionTest(unittest.TestCase):
    """`agent-chain --wait` reports the open question, then READY after the answer."""

    def setUp(self):
        self.fx = ChainFixture()
        self.addCleanup(self.fx.cleanup)

    def test_wait_reports_question_then_ready_after_answer(self):
        answer_dir = self.fx.root / "answer"
        answer_dir.mkdir()
        script = answer_dir / "coder.sh"
        script.write_text(
            "#!/usr/bin/env bash\n"
            "id=$1; shift\n"
            'if [[ " $* " == *" --resume "* ]]; then exit 0; fi\n'
            'mkdir -p build/logs; printf "Which db?\\n" > "build/logs/$id.ask"; exit 0\n',
            encoding="utf-8",
        )
        script.chmod(0o755)
        self.fx.write_brief("# task\nSize: S\nLane: quick\n\n## Verify\n\n- true\n")
        proc = self.fx.popen(
            self.fx.command(extra=["--no-review"]),
            extra_env={"CODER_SCRIPT": str(script)},
        )
        try:
            pipe = self.fx.runs / "chains" / "task.pipeline.json"

            def held() -> bool:
                try:
                    data = json.loads(pipe.read_text(encoding="utf-8"))
                except (OSError, ValueError):
                    return False
                return any(
                    stage.get("name") == "code" and stage.get("status") == "held" for stage in data.get("stages", [])
                )

            self.assertTrue(self.fx.wait_for(held, 30), "chain did not hold on the coder question")
            wait_args = [str(SOURCE / "bin" / "agent-chain"), "--wait", "task", "--minutes", "1"]
            wait_env = {"AGENT_CHAIN_WAIT_POLL_SECONDS": "0.05"}
            result = self.fx.run(wait_args, extra_env=wait_env, timeout=30)
            self.assertEqual(result.returncode, 4, (result.stdout, result.stderr))
            self.assertIn("question: Which db?", result.stdout)
            answer = self.fx.repo / "build" / "logs" / "task.answer"
            ask = self.fx.repo / "build" / "logs" / "task.ask"
            answer.write_text("Use sqlite\n", encoding="utf-8")
            ask.unlink(missing_ok=True)
            _stdout, stderr = proc.communicate(timeout=60)
        finally:
            if proc.poll() is None:
                proc.kill()
        self.assertEqual(proc.returncode, 0, stderr)
        result = self.fx.run(wait_args, extra_env=wait_env, timeout=30)
        self.assertEqual(result.returncode, 0, (result.stdout, result.stderr))
        self.assertIn("task READY", result.stdout)


if __name__ == "__main__":
    unittest.main()
