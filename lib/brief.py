#!/usr/bin/env python3
"""Read the compact metadata header at the top of an agent-kit brief."""

from __future__ import annotations

import json
import os
import re
import stat
import sys


KEYS = ("Repo", "Base", "Hotfix", "Version")


class BriefError(Exception):
    pass


def read_raw_header(path: str) -> dict[str, str]:
    """Return every header value exactly as written (Base not normalised)."""
    flags = os.O_RDONLY | getattr(os, "O_NONBLOCK", 0)
    try:
        descriptor = os.open(path, flags)
    except OSError as exc:
        raise BriefError(f"cannot read {path}: {exc.strerror or exc}") from exc
    metadata = os.fstat(descriptor)
    if not stat.S_ISREG(metadata.st_mode):
        os.close(descriptor)
        raise BriefError(f"cannot read {path}: not a regular file")

    found: dict[str, str] = {}
    try:
        with os.fdopen(descriptor, encoding="utf-8") as handle:
            for line in handle:
                if line.startswith("## "):
                    break
                if line.startswith("<!--"):
                    continue
                for segment in line.rstrip("\r\n").split(" · "):
                    if ": " not in segment:
                        continue
                    key, value = segment.split(": ", 1)
                    key = key.strip()
                    if key not in found:
                        value = value.strip()
                        if len(value) >= 2 and value.startswith("`") and value.endswith("`"):
                            value = value[1:-1]
                        found[key] = value
    except (OSError, UnicodeError) as exc:
        raise BriefError(f"cannot read {path}: {exc}") from exc
    return found


def read_header(path: str, strict_hotfix: bool = True) -> dict[str, object]:
    found = read_raw_header(path)
    hotfix = found.get("Hotfix", "no")
    if strict_hotfix and hotfix not in ("yes", "no"):
        raise BriefError("Hotfix must be yes or no")
    base = found.get("Base", "")
    base = re.sub(r"(?<!/)@[^@/]+$", "", base)
    if base.startswith("origin/"):
        base = base[len("origin/") :]
    repos = []
    for item in found.get("Repo", "").split(","):
        item = item.strip()
        if not item:
            continue
        if item.endswith("/"):
            item = item[:-1]
        if item.startswith("./"):
            item = item[2:]
        if os.path.isabs(item) or ".." in item.split("/"):
            raise BriefError(f"invalid Repo path: {item}")
        repos.append(item)
    return {
        "repo": repos,
        "base": base,
        "hotfix": hotfix,
        "version": found.get("Version", ""),
    }


VERIFY_HEADING = re.compile(r"^## Verify[ \t\r]*$", re.M)


def verify_spec(text: str, worktree: str, must_exist: bool = True) -> tuple[list[str], str]:
    """Return (commands, resolved cwd) using agent-chain's Verify semantics.

    Raises BriefError with agent-chain's exact messages. must_exist=False skips the
    on-disk cwd probe so a caller can apply the same syntax to a git ref.
    """
    match = VERIFY_HEADING.search(text)
    if not match:
        raise BriefError("brief has no ## Verify section")
    section = re.split(r"^## ", text[match.end():], maxsplit=1, flags=re.M)[0]
    block = re.search(r"^```sh[ \t\r]*\n(.*?)^```[ \t\r]*$", section, re.M | re.S)
    # Cwd directives inside a fence are commands, not metadata.
    outside = re.sub(r"^```[^\n]*\n(?:.*?^```[ \t\r]*$|.*\Z)", "", section, flags=re.M | re.S)
    cwd_match = re.search(r"^[ \t]*Verify cwd:[ \t]*(.*?)[ \t\r]*$", outside, re.M)
    cwd = cwd_match.group(1) if cwd_match else "."
    if (not cwd or os.path.isabs(cwd) or ".." in cwd.split("/")
            or (must_exist and not os.path.isdir(os.path.join(worktree, cwd)))
            or os.path.commonpath([os.path.realpath(worktree), os.path.realpath(os.path.join(worktree, cwd))])
            != os.path.realpath(worktree)):
        raise BriefError("Verify cwd must be a relative existing directory: " + cwd)
    if block:
        commands = block.group(1)
    else:
        commands = []
        for line in outside.splitlines():
            bullet = re.match(r"^\s*-[ \t]+(.*?)\s*$", line)
            if bullet:
                command = bullet.group(1)
                if len(command) >= 2 and command.startswith("`") and command.endswith("`"):
                    command = command[1:-1]
                if command.rstrip().endswith("\\"):
                    raise BriefError("Verify bullet command cannot end with a continuation backslash")
                if command.strip():
                    commands.append(command)
        if not commands:
            raise BriefError("## Verify has no sh block or bullet commands")
        commands = "\n".join(commands) + "\n"
    return [line for line in commands.splitlines() if line.strip() and not line.lstrip().startswith("#")], os.path.join(worktree, cwd)


def main() -> int:
    arguments = sys.argv[1:]
    if not arguments:
        print("usage: brief.py <brief-file> [--repo-mode] [--json | Repo | Base | Hotfix | Version]", file=sys.stderr)
        return 2
    path = arguments.pop(0)
    repo_mode = False
    if arguments and arguments[0] == "--repo-mode":
        repo_mode = True
        arguments.pop(0)
    selector = arguments.pop(0) if arguments else "--json"
    if arguments or (selector != "--json" and selector not in KEYS):
        print("usage: brief.py <brief-file> [--repo-mode] [--json | Repo | Base | Hotfix | Version]", file=sys.stderr)
        return 2
    try:
        values = read_header(path, strict_hotfix=not repo_mode)
    except BriefError as exc:
        print(f"brief.py: {exc}", file=sys.stderr)
        return 2
    if selector == "--json":
        print(json.dumps(values, ensure_ascii=False, sort_keys=True))
    else:
        value = values[selector.lower()]
        if isinstance(value, list):
            for item in value:
                print(item)
        else:
            print(value)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
