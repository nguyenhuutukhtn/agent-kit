"""Switch ``agent-kit current`` back to a previous complete release."""

from __future__ import annotations

import sys
from pathlib import Path

from agentkit.cli.install import (
    InstallError,
    complete_releases,
    current_release,
    default_bin_dir,
    default_home,
    default_root,
    install_commands,
    read_previous,
    refresh_compat,
    resolve_release,
    switch_current,
    write_previous,
)


def rollback(root: Path, bin_dir: Path, requested: str | None = None) -> str:
    current = current_release(root)
    if requested:
        chosen = resolve_release(root, requested)
    else:
        previous = read_previous(root)
        if previous and (root / "releases" / previous / ".complete").is_file():
            chosen = previous
        else:
            candidates = [path for path in complete_releases(root) if path.name != current]
            if not candidates:
                raise InstallError("no previous release")
            candidates.sort(key=lambda path: path.stat().st_mtime, reverse=True)
            chosen = candidates[0].name
    if chosen == current:
        print(f"agent-kit: current is {chosen}")
        return chosen
    switch_current(root, chosen, record_previous=False)
    if current:
        write_previous(root, current)
    release = root / "releases" / chosen
    refresh_compat(root, release)
    install_commands(bin_dir, release)
    print(f"agent-kit: current -> {chosen}")
    return chosen


def rollback_command(args: list[str]) -> int:
    if len(args) > 1 or (args and args[0].startswith("-")):
        print("usage: agent-kit rollback [sha]", file=sys.stderr)
        return 2
    try:
        home = default_home()
        rollback(default_root(), default_bin_dir(home), args[0] if args else None)
    except InstallError as exc:
        print(f"agent-kit rollback: {exc}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    sys.exit(rollback_command(sys.argv[1:]))
