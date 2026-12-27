"""Command registry: one entry per ``bin/agent-*`` wrapper written by the installer."""

from __future__ import annotations

from dataclasses import dataclass
from pathlib import Path


@dataclass(frozen=True)
class Command:
    name: str


COMMANDS: tuple[Command, ...] = (
    Command("agent-agy"),
    Command("agent-answer"),
    Command("agent-ask"),
    Command("agent-asking"),
    Command("agent-brief"),
    Command("agent-chain"),
    Command("agent-claude"),
    Command("agent-codex"),
    Command("agent-deepseek"),
    Command("agent-fake"),
    Command("agent-glm"),
    Command("agent-kit"),
    Command("agent-netcheck"),
    Command("agent-notify"),
    Command("agent-opencode"),
    Command("agent-port-stop"),
    Command("agent-quota"),
    Command("agent-qwen"),
    Command("agent-review"),
    Command("agent-route"),
    Command("agent-run"),
    Command("agent-status"),
    Command("agent-stop"),
    Command("agent-task"),
    Command("agent-tell"),
    Command("agent-wait"),
    Command("agent-watch"),
)


def find_command(name: str) -> Command | None:
    return next((command for command in COMMANDS if command.name == name), None)


def _shell_double_quote(value: str) -> str:
    return value.replace("\\", "\\\\").replace('"', '\\"').replace("$", "\\$").replace("`", "\\`")


def render_wrapper(command: Command, root: str) -> str:
    return (
        "#!/usr/bin/env bash\n"
        f'root="{_shell_double_quote(root)}"; if [ -n "${{AGENT_KIT_RELEASE:-}}" ]; then '
        'release="$AGENT_KIT_RELEASE"; '
        'else [ -f "$root/current/.complete" ] || { '
        'echo "agent-kit: release incomplete: $root/current" >&2; exit 1; }; '
        'release="$(basename "$(cd -P "$root/current" && pwd)")"; fi; '
        'case "$release" in ""|.|..|*[!A-Za-z0-9._-]*) '
        'echo "agent-kit: release $release not installed" >&2; exit 1 ;; esac; '
        '[ -f "$root/releases/$release/.complete" ] || { '
        'echo "agent-kit: release $release not installed" >&2; exit 1; }\n'
        'if [ -f "$root/source" ]; then IFS= read -r AGENT_KIT_SOURCE < "$root/source"; export AGENT_KIT_SOURCE; fi\n'
        'export AGENT_KIT_HOME="$root" AGENT_KIT_RELEASE="$release" '
        'AGENT_KIT_PYTHON="$root/releases/$release/venv/bin/python" '
        f'PATH="$root/releases/$release/venv/bin:$PATH"  # exec "$root/current/bin/{command.name}" "$@"\n'
        f'exec "$root/releases/$release/bin/{command.name}" "$@"\n'
    )


def render_wrappers(root: str) -> dict[str, str]:
    return {command.name: render_wrapper(command, root) for command in COMMANDS}


def missing_commands(bin_dir: Path) -> list[str]:
    existing = {path.name for path in bin_dir.glob("agent-*") if path.is_file()}
    return sorted(existing - {command.name for command in COMMANDS})
