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


def read_header(path: str, strict_hotfix: bool = True) -> dict[str, object]:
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
                    if key in KEYS and key not in found:
                        value = value.strip()
                        if len(value) >= 2 and value.startswith("`") and value.endswith("`"):
                            value = value[1:-1]
                        found[key] = value
    except (OSError, UnicodeError) as exc:
        raise BriefError(f"cannot read {path}: {exc}") from exc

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
