"""CLI parsing for `agent-chain --timings [--since <hours>] [--json]`."""

from __future__ import annotations

import json
import sys

from agentkit.chain import timings

USAGE = "usage: agent-chain --timings [--since <hours>] [--json]"


def _parse(argv: list[str]) -> tuple[float, bool] | None:
    """Parse --since and --json arguments, returning None on invalid input."""
    since = 24.0
    as_json = False
    index = 0
    while index < len(argv):
        argument = argv[index]
        if argument == "--json":
            as_json = True
            index += 1
        elif argument == "--since" and index + 1 < len(argv):
            try:
                since = float(argv[index + 1])
            except ValueError:
                return None
            if since <= 0:
                return None
            index += 2
        else:
            return None
    return since, as_json


def main(argv: list[str]) -> int:
    """Print the chain timings summary as a table or JSON.

    Args:
        argv: Command-line arguments after --timings.
    """
    parsed = _parse(argv)
    if parsed is None:
        print(USAGE, file=sys.stderr)
        return 2
    since, as_json = parsed
    summary = timings.summarize(since_hours=since)
    if as_json:
        sys.stdout.write(json.dumps(summary, indent=2) + "\n")
    else:
        sys.stdout.write(timings.format_text(summary))
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
