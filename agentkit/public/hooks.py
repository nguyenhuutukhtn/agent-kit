"""Git hook installation for ``agent-kit public-guard install``."""

from __future__ import annotations

import os
import shlex
import textwrap
from dataclasses import dataclass
from pathlib import Path

from agentkit.public._git import REV_PARSE, run_git
from agentkit.public.config import TEXT_ENCODING
from agentkit.public.scanner import ScanError

HOOK_MARKER = "# agent-kit-public-guard hook v1"
PRE_COMMIT_HOOK = "pre-commit"
PRE_PUSH_HOOK = "pre-push"
HOOK_NAMES: tuple[str, ...] = (PRE_COMMIT_HOOK, PRE_PUSH_HOOK)
CHAINED_SUFFIX = ".agent-kit-chained"


@dataclass(frozen=True)
class HookInstallResult:
    """Summary of installing public-guard git hooks."""

    hooks_dir: Path
    installed: tuple[str, ...]
    chained: tuple[str, ...]


def resolve_hooks_dir(repo_dir: Path) -> Path:
    """Resolve the shared git hooks directory for ``repo_dir`` and all its worktrees.

    Uses ``core.hooksPath`` if explicitly configured; otherwise uses ``<git-common-dir>/hooks``
    so one install covers the main checkout and every worktree.

    Args:
        repo_dir: Any directory inside the git repository or one of its worktrees.

    Returns:
        Absolute path to the target git hooks directory.

    Raises:
        ScanError: If ``repo_dir`` is not inside a git repository.
    """
    resolved = repo_dir.resolve()
    configured = run_git(resolved, ["config", "--path", "--get", "core.hooksPath"], ScanError, check=False)
    if configured.returncode == 0 and configured.stdout.strip():
        raw_hooks = Path(configured.stdout.strip()).expanduser()
        if raw_hooks.is_absolute():
            return raw_hooks
        # Git resolves a relative core.hooksPath against the worktree root, not a nested cwd.
        toplevel = Path(run_git(resolved, [REV_PARSE, "--show-toplevel"], ScanError).stdout.strip())
        return (toplevel / raw_hooks).resolve()
    common_dir_out = run_git(resolved, [REV_PARSE, "--git-common-dir"], ScanError).stdout.strip()
    common_dir = Path(common_dir_out)
    if not common_dir.is_absolute():
        common_dir = (resolved / common_dir).resolve()
    return common_dir / "hooks"


def _default_agent_kit_bin() -> Path:
    """Return the checkout's ``bin/agent-kit`` path relative to this package."""
    return Path(__file__).resolve().parents[2] / "bin" / "agent-kit"


def _render_hook_script(hook_name: str, baked_bin: Path) -> str:
    """Build a bash 3.2-safe hook wrapper that runs public-guard and chains any user hook."""
    quoted_bin = shlex.quote(str(baked_bin))
    chained_name = f"{hook_name}{CHAINED_SUFFIX}"
    if hook_name == PRE_COMMIT_HOOK:
        guard_body = textwrap.dedent(f"""\
            if [[ "$guard_enabled" == "true" ]]; then
                "$agent_kit_bin" public-guard check --staged
            fi
            chained="$(dirname "$0")/{chained_name}"
            if [[ -x "$chained" ]]; then
                exec "$chained" "$@"
            fi
        """)
    else:
        guard_body = textwrap.dedent(f"""\
            stdin_file=$(mktemp "${{TMPDIR:-/tmp}}/public-guard-push.XXXXXX")
            trap 'rm -f "$stdin_file"' EXIT
            cat >"$stdin_file"
            if [[ "$guard_enabled" == "true" ]]; then
                "$agent_kit_bin" public-guard {PRE_PUSH_HOOK} <"$stdin_file"
            fi
            chained="$(dirname "$0")/{chained_name}"
            if [[ -x "$chained" ]]; then
                "$chained" "$@" <"$stdin_file"
            fi
        """)
    header = textwrap.dedent(f"""\
        #!/usr/bin/env bash
        {HOOK_MARKER}
        set -euo pipefail
        agent_kit_bin="${{AGENT_KIT_BIN:-}}"
        if [[ -z $agent_kit_bin ]]; then
            agent_kit_bin=$(command -v agent-kit 2>/dev/null || true)
        fi
        if [[ -z $agent_kit_bin && -x {quoted_bin} ]]; then
            agent_kit_bin={quoted_bin}
        fi
        if [[ -z $agent_kit_bin && -x "$HOME/.local/bin/agent-kit" ]]; then
            agent_kit_bin="$HOME/.local/bin/agent-kit"
        fi
        if [[ -z $agent_kit_bin ]]; then
            echo "public-guard: agent-kit not found on PATH" >&2
            exit 1
        fi
        guard_enabled=$("$agent_kit_bin" config public.guard)
    """)
    return header + guard_body


def _is_managed_hook(hook_path: Path) -> bool:
    if not hook_path.is_file() or hook_path.is_symlink():
        return False
    try:
        content = hook_path.read_text(encoding=TEXT_ENCODING, errors="replace")
    except OSError:
        return False
    return HOOK_MARKER in content


def install_guard_hooks(repo_dir: Path, agent_kit_bin: Path | None = None) -> HookInstallResult:
    """Install ``pre-commit`` and ``pre-push`` guard hooks into the shared git hooks dir.

    Idempotent: re-running refreshes managed hooks while keeping already-chained user hooks
    intact. Existing non-managed user hooks are renamed to ``<hook>.agent-kit-chained`` and
    invoked after the guard passes; refuses if a conflicting backup file already exists.

    Args:
        repo_dir: Repository or worktree path where hooks should be installed.
        agent_kit_bin: Optional explicit ``agent-kit`` executable path baked as fallback.

    Returns:
        ``HookInstallResult`` listing the hooks directory, installed hooks, and chained hooks.

    Raises:
        ScanError: If ``repo_dir`` is not a git repo or an existing hook cannot be safely chained.
    """
    hooks_dir = resolve_hooks_dir(repo_dir)
    hooks_dir.mkdir(parents=True, exist_ok=True)
    baked_bin = (agent_kit_bin or _default_agent_kit_bin()).resolve()

    installed: list[str] = []
    chained: list[str] = []
    for hook_name in HOOK_NAMES:
        hook_path = hooks_dir / hook_name
        chained_path = hooks_dir / f"{hook_name}{CHAINED_SUFFIX}"
        if os.path.lexists(hook_path):
            if _is_managed_hook(hook_path):
                if os.path.lexists(chained_path):
                    chained.append(hook_name)
            else:
                if os.path.lexists(chained_path):
                    raise ScanError(
                        f"refusing to overwrite existing hook {hook_path}: backup {chained_path} already exists"
                    )
                os.replace(hook_path, chained_path)
                chained.append(hook_name)
        hook_path.write_text(_render_hook_script(hook_name, baked_bin), encoding=TEXT_ENCODING)
        hook_path.chmod(0o755)
        installed.append(hook_name)
    return HookInstallResult(hooks_dir=hooks_dir, installed=tuple(installed), chained=tuple(chained))
