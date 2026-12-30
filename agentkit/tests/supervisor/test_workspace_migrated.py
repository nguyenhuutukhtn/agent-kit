"""Unit tests for Codex workspace worker argv ordering moved from test/run.sh."""

from __future__ import annotations

import unittest

from agentkit.ports.worker import ProcessResult
from agentkit.tests.test_worker_codex import Case, root_of


class WorkspaceCodex(Case):
    """Workspace Codex runs add skip-git-repo-check before an explicit resume id."""

    def test_workspace_root_adds_skip_git_check_and_resume_ordering(self) -> None:
        """Workspace mode passes --skip-git-repo-check before resume and adds no writable roots."""
        h = self.make()
        root = root_of(h)
        h.runner.on(("agent-kit", "root"), hook=lambda argv, env: ProcessResult(0, (root + "\nworkspace\n").encode()))
        self.assertEqual(h.launch("codex", "WS-CODEX", "--model", "test-model", "workspace prompt"), 0)
        argv = self.launches(h)[0]
        self.assertIn("--skip-git-repo-check", argv)
        self.assertIn("workspace prompt", argv[-1])
        self.assertEqual(h.launch("codex", "WS-RESUME", "--resume", "S", "--model", "test-model", "resume prompt"), 0)
        resume_argv = self.launches(h)[1]
        joined = " ".join(resume_argv)
        self.assertIn("--skip-git-repo-check resume S", joined)
        self.assertNotIn("writable_roots", joined)


if __name__ == "__main__":
    unittest.main()
