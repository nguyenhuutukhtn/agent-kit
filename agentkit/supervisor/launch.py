"""Worker launch command assembly and log-redirected exec."""

from __future__ import annotations

import os
import time
from collections.abc import Sequence
from dataclasses import dataclass
from typing import NoReturn

from agentkit.supervisor import logs


@dataclass(frozen=True)
class LaunchSpec:
    """Parameters needed to open the worker log and exec the worker command."""

    log_name: str
    root: str
    token: str
    append: bool
    jail_prefix: Sequence[str]
    command: Sequence[str]


def build_launch_command(jail_prefix: Sequence[str], command: Sequence[str]) -> list[str]:
    """Prefix the worker command with jail_prefix and `--` when jailed.

    Args:
        jail_prefix: Sandbox wrapper argv prefix, or empty when unjailed.
        command: Worker argv to execute.
    """
    if jail_prefix:
        return [*jail_prefix, "--", *command]
    return list(command)


def exec_worker(spec: LaunchSpec, logs_descriptor: int = 9) -> NoReturn:
    """Open the worker log through logs_descriptor, redirect stdio, and exec the worker.

    Args:
        spec: Launch parameters including log name, root, token, jail prefix, and command.
        logs_descriptor: Open directory descriptor for build/logs.
    """
    command = build_launch_command(spec.jail_prefix, spec.command)
    descriptor = logs.open_worker_log(
        logs_descriptor,
        spec.log_name,
        append=spec.append,
        stamp=time.strftime("%Y-%m-%dT%H:%M:%S%z"),
    )
    os.dup2(descriptor, 1)
    os.dup2(descriptor, 2)
    if descriptor not in (1, 2):
        os.close(descriptor)
    os.close(logs_descriptor)
    os.environ.pop("AGENT_RUN_FD9", None)
    os.environ.pop("AGENT_RUN_ROOT", None)
    os.environ["AGENT_RUN_TOKEN"] = spec.token
    os.chdir(spec.root)
    os.execvp(command[0], command)
