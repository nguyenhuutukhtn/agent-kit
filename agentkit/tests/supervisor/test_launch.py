"""Unit tests for agentkit.supervisor.launch: jail prefix assembly and worker exec setup."""

from __future__ import annotations

import os
import tempfile
import unittest
from unittest import mock

from agentkit.supervisor import launch


class _StopExecError(Exception):
    pass


class LaunchTest(unittest.TestCase):
    """Launch prefix construction and log-redirected exec preparation."""

    def test_build_launch_command_with_and_without_jail(self) -> None:
        """A non-empty jail prefix prepends itself and `--`; an empty prefix keeps command intact."""
        self.assertEqual(launch.build_launch_command([], ["bash", "-c", "true"]), ["bash", "-c", "true"])
        self.assertEqual(
            launch.build_launch_command(["bwrap", "--ro-bind", "/", "/"], ["codex", "exec"]),
            ["bwrap", "--ro-bind", "/", "/", "--", "codex", "exec"],
        )

    def test_exec_worker_redirects_stdio_cleans_env_and_execs(self) -> None:
        """exec_worker opens the log, dup2s stdio, strips bootstrap env, chdirs, and execvps."""
        with tempfile.TemporaryDirectory() as temporary:
            log_path = os.path.join(temporary, "W.log")
            opened = os.open(log_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
            spec = launch.LaunchSpec(
                log_name="W.log",
                root=temporary,
                token="tok123",
                append=True,
                jail_prefix=["jail-bin", "--flag"],
                command=["worker", "arg1"],
            )
            env_patch = {"AGENT_RUN_FD9": "1", "AGENT_RUN_ROOT": temporary, "KEEP": "yes"}
            with (
                mock.patch.dict(os.environ, env_patch, clear=False),
                mock.patch("agentkit.supervisor.logs.open_worker_log", return_value=opened) as mock_open,
                mock.patch("os.dup2") as mock_dup2,
                mock.patch("os.close") as mock_close,
                mock.patch("os.chdir") as mock_chdir,
                mock.patch("os.execvp", side_effect=_StopExecError) as mock_execvp,
            ):
                with self.assertRaises(_StopExecError):
                    launch.exec_worker(spec, logs_descriptor=9)
                self.assertNotIn("AGENT_RUN_FD9", os.environ)
                self.assertNotIn("AGENT_RUN_ROOT", os.environ)
                self.assertEqual(os.environ["AGENT_RUN_TOKEN"], "tok123")
                self.assertEqual(os.environ["KEEP"], "yes")

            mock_open.assert_called_once()
            self.assertEqual(mock_open.call_args.args, (9, "W.log"))
            self.assertTrue(mock_open.call_args.kwargs["append"])
            self.assertEqual(mock_dup2.call_args_list, [mock.call(opened, 1), mock.call(opened, 2)])
            self.assertEqual(mock_close.call_args_list, [mock.call(opened), mock.call(9)])
            mock_chdir.assert_called_once_with(temporary)
            mock_execvp.assert_called_once_with("jail-bin", ["jail-bin", "--flag", "--", "worker", "arg1"])
            os.close(opened)


if __name__ == "__main__":
    unittest.main()
