"""Prompt text, allow rules and settings JSON for the agy adapter."""

from __future__ import annotations

import json

from agentkit.shared import go_env

PREAMBLE_BASE = (
    "Edit with file tools, not sed or python. Explore with read_file and grep. If a command is denied, do not retry "
    "it: use another tool or run `agent-ask`.\n"
    "Do not probe for tools with which or command -v; run the command you need directly. Run one-line commands only, "
    "no \\ line continuations."
)
PREAMBLE_NORMAL = PREAMBLE_BASE + (
    "\nDo not run `git -C`; your branch is checked by the PM. Run commands from the current directory only."
)
PREAMBLE_EDIT = (
    "No shell: you have file tools only. When information is missing, call the ask_pm tool; if it says the PM has not "
    "answered yet, call it again with the same question. Do not run checks or Verify; the PM runs them after you "
    "finish. Do not use manage_task."
)
BASE_ALLOW = [
    "git status",
    "git diff",
    "git log",
    "git show",
    "git ls-files",
    "ls",
    "cat",
    "head",
    "tail",
    "wc",
    "grep",
    "agent-ask",
    "agent-status",
    "node --test",
    "bash test/run.sh",
    "bash test/forge.sh",
    "bash test/cache.sh",
    "bash test/task-ws.sh",
    "bash test/gitlab.sh",
]
PRESET_ALLOW = ["git branch --show-current", "git rev-parse", "find", "grep -rn", "pwd"]
GO_ALLOW = ["go"]
PNPM_ALLOW = [
    "pnpm run verify",
    "pnpm run test",
    "pnpm run typecheck",
    "pnpm run lint",
    "pnpm run format",
    "pnpm exec vitest",
    "pnpm exec prettier",
    "bash scripts/check.sh",
]
PREFIX_COMMANDS = {
    "curl",
    "jq",
    "python3",
    "python",
    "node",
    "npm",
    "pnpm",
    "mkdir",
    "bash",
    "sh",
    "sed",
    "awk",
    "grep",
    "find",
    "git",
}
BAD_ALLOW = set("*\r\n&;|$`><")
EDIT_SETTINGS = '{"permissions":{"allow":["mcp(agentkit/ask_pm)"]}}'


def footer(run_id: str, has_brief: bool, *, go: bool = False) -> str:
    """Build the agy worker prompt footer with callback, verify, and optional Go rules.

    Args:
        run_id: Worker task/run ID for callback and verify instructions.
        has_brief: True when a task brief exists for ``run_id``.
        go: True when ``--go`` is enabled so offline Go instructions are included.

    Returns:
        Prompt footer string beginning with two newlines.
    """
    text = (
        f"\n\nRun at most one agent-ask {run_id} --inbox per major step (new notes = instructions); if a question "
        f'is open, end the run.\nMissing information? Run: agent-ask {run_id} --no-wait "<question>", then end the '
        "run unless a task step can still be done without the answer. Never poll for an answer or use manage_task to "
        "check agent-ask."
    )
    if has_brief:
        text += (
            f"\nRun Verify only with `agent-brief verify {run_id}` (all) or `agent-brief verify {run_id} <n>` (one "
            "command); never cd, --dir or -C."
        )
    if go:
        text += "\n" + go_env.go_prompt_note(run_id)
    text += (
        "\nLarge output (JSON, logs, long lists): filter it with a short python3 or jq command that prints only what "
        "you need; never read it raw."
    )
    text += "\nDo not read PM state files: STATUS.md, HISTORY.md, token_log.md, scorecard.jsonl."
    text += (
        "\nReading code: locate with grep -n (or rg -n) first, then read at most about 150 lines per sed -n range; "
        "never cat a file over 16 KB."
    )
    text += (
        "\nBefore writing new code, reuse what the repo, the standard library or the platform already provides; write "
        "the minimum the brief needs, never cutting validation, error handling or tests."
    )
    return text


def combined_warnings(values: list[str]) -> list[str]:
    warnings: list[str] = []
    for value in values:
        words = value.split()
        if words and any(word in PREFIX_COMMANDS for word in words[1:]):
            warnings.append(
                f'agent-agy: --allow "{value}" is one prefix rule; use one --allow per command '
                "(e.g. --allow curl --allow jq)"
            )
    return warnings


def unsafe(value: str) -> bool:
    return not value.strip() or any(ch in BAD_ALLOW for ch in value)


def policy_allows(*, preset: str, go: bool, pnpm: bool) -> list[str]:
    """Return built-in allow-list prefixes enabled by agy CLI policy flags.

    Args:
        preset: Preset name (for example ``"worktree"``) or empty string.
        go: True when ``--go`` is enabled.
        pnpm: True when ``--pnpm`` is enabled.

    Returns:
        Combined list of command prefixes to append to ``extra_allow``.
    """
    rules: list[str] = []
    if preset == "worktree":
        rules.extend(PRESET_ALLOW)
    if go:
        rules.extend(GO_ALLOW)
    if pnpm:
        rules.extend(PNPM_ALLOW)
    return rules


def settings_json(extra: list[str]) -> str:
    allowed = BASE_ALLOW + list(extra)
    payload = {"permissions": {"allow": [f"command({item})" for item in allowed]}}
    return json.dumps(payload, separators=(",", ":"))


def result_notice(run_id: str, status: int, blocked: str | None) -> tuple[str, str, str]:
    """Verdict text, notification title and level for a finished run."""
    if status == 5 and blocked is not None:
        if blocked.startswith("asked, no answer: "):
            verdict = "worker asked, no answer: " + blocked[len("asked, no answer: ") :]
        else:
            verdict = "worker " + blocked
        return verdict, f"{run_id} {verdict}", "warn"
    if status == 7:
        verdict = f"worker stream interrupted (resume: agent-agy {run_id} --resume last)"
        return verdict, f"{run_id} stream interrupted", "warn"
    verdict = f"worker exit {status}"
    return verdict, f"{run_id} exit {status}", "ok" if status == 0 else "warn"
