"""CLI entry for `agent-task gate` and the detached gate worker."""

from __future__ import annotations

import os
import sys

from agentkit.gate import core, worker

USAGE = "usage: agentkit.gate gate ID [--force] | worker"


def gate_args(args: list[str]) -> tuple[str | None, bool]:
    force = False
    rest: list[str] = []
    for arg in args:
        if arg == "--force":
            force = True
        else:
            rest.append(arg)
    if len(rest) != 1 or rest[0].startswith("-"):
        return None, force
    return rest[0], force


def main(argv: list[str] | None = None) -> int:
    args = sys.argv[1:] if argv is None else argv
    if not args or args[0] not in ("gate", "worker"):
        print(USAGE, file=sys.stderr)
        return 2
    if args[0] == "worker":
        if len(args) != 1:
            print(USAGE, file=sys.stderr)
            return 2
        return worker.worker_main()
    ident, force = gate_args(args[1:])
    if ident is None:
        print(USAGE, file=sys.stderr)
        return 2
    code, line = core.enqueue(ident, force, os.getcwd())
    print(line)
    return code


if __name__ == "__main__":
    sys.exit(main())
