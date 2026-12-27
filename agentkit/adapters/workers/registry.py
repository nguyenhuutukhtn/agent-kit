"""Worker registry: one row per launcher name. Adding a provider = one adapter module + one row here."""

from __future__ import annotations

from agentkit.adapters.workers.agy import AgyProvider
from agentkit.adapters.workers.base import Row
from agentkit.adapters.workers.claude import ClaudeProvider
from agentkit.adapters.workers.codex import CodexProvider
from agentkit.adapters.workers.deepseek import DeepseekProvider
from agentkit.adapters.workers.opencode import OpenCodeProvider
from agentkit.adapters.workers.qwen import QwenProvider

ROWS = {
    "agy": Row(AgyProvider, agent="agy"),
    "claude": Row(ClaudeProvider, agent="claude"),
    "codex": Row(CodexProvider, agent="codex"),
    "deepseek": Row(DeepseekProvider, agent="deepseek"),
    # glm = deepcode with a preset model; failover attempts re-run agent-deepseek, as the old exec did.
    "glm": Row(
        DeepseekProvider,
        agent="glm",
        env=(("AGENT_DEEPSEEK_AGENT", "glm"), ("AGENT_RUN_AGENT", "glm")),
        preset=("--model", "zai-org/glm-5.3-flash"),
        gate_first=True,
        relaunch="agent-deepseek",
    ),
    "opencode": Row(OpenCodeProvider, agent="opencode"),
    "qwen": Row(QwenProvider, agent="qwen"),
}


def create(name, ctx):
    row = ROWS[name]
    return row.adapter(ctx, row)
