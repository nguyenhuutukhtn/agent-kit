"""CLI entry point for the release venv."""

from __future__ import annotations

import sys

from agentkit.cli.install import InstallError
from agentkit.cli.rollback import rollback_command

USAGE = "usage: python -m agentkit.cli agent-kit --version | rollback [sha]"


def _version() -> str:
    return "0.2.0"


def main(argv: list[str]) -> int:
    args = argv[1:] if argv[:1] == ["agent-kit"] else argv
    if args == ["--version"]:
        print(f"agent-kit {_version()}")
        return 0
    if args[:1] == ["rollback"]:
        return rollback_command(args[1:])
    print(USAGE, file=sys.stderr)
    return 2


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except InstallError as exc:
        print(f"agent-kit: {exc}", file=sys.stderr)
        sys.exit(2)
