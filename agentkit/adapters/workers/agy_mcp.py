"""Edit-only MCP setup helper for the agy adapter (delegates to lib/agy_ask_mcp.py)."""

from __future__ import annotations

import sys

from agentkit.adapters.workers.contract import Runner


def setup(runner: Runner, env: dict[str, str], script: str, home: str) -> int:
    return runner.run([sys.executable, script, "--setup", home], env=env).code
