#!/usr/bin/env python3
"""Read the compact metadata header at the top of an agent-kit brief."""

from __future__ import annotations

import json
import os
import re
import stat
import sys


KEYS = ("Repo", "Base", "Hotfix", "Version", "Parent")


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
    result: dict[str, object] = {
        "repo": repos,
        "base": base,
        "hotfix": hotfix,
        "version": found.get("Version", ""),
    }
    parent = found.get("Parent", "").strip()
    if parent:
        result["parent"] = parent
    return result


VERIFY_HEADING = re.compile(r"^## Verify[ \t\r]*$", re.M)


def verify_spec(text: str, worktree: str | dict[str, str], must_exist: bool = True):
    """Return (commands, resolved cwd) using agent-chain's Verify semantics.

    Raises BriefError with agent-chain's exact messages. must_exist=False skips the
    on-disk cwd probe so a caller can apply the same syntax to a git ref.
    """
    multi = isinstance(worktree, dict)
    match = VERIFY_HEADING.search(text)
    if not match:
        raise BriefError("brief has no ## Verify section")
    section = re.split(r"^## ", text[match.end():], maxsplit=1, flags=re.M)[0]
    block = re.search(r"^```sh[ \t\r]*\n(.*?)^```[ \t\r]*$", section, re.M | re.S)
    # Cwd directives inside a fence are commands, not metadata.
    outside = re.sub(r"^```[^\n]*\n(?:.*?^```[ \t\r]*$|.*\Z)", "", section, flags=re.M | re.S)
    if multi:
        repos = worktree
        groups = []
        current = None
        in_fence = False
        is_sh = False
        for line in section.splitlines():
            if re.match(r"^```", line):
                if not in_fence:
                    in_fence = True
                    is_sh = line.startswith("```sh")
                    if not is_sh:
                        continue
                    if current is None:
                        raise BriefError("multi-repo Verify needs Verify cwd: <Repo> before each group")
                    continue
                in_fence = is_sh = False
                continue
            if in_fence:
                # Only a ```sh body holds commands; other fences are examples and stay inert.
                if not is_sh:
                    continue
                if current is None:
                    raise BriefError("multi-repo Verify needs Verify cwd: <Repo> before each group")
                if line.strip() and not line.lstrip().startswith("#"):
                    groups[-1][1].append(line)
                continue
            directive = re.match(r"^[ \t]*Verify cwd:[ \t]*(.*?)[ \t\r]*$", line)
            if directive:
                raw = directive.group(1)
                repo = next((name for name in sorted(repos, key=len, reverse=True)
                             if raw == name or raw.startswith(name + "/")), None)
                if repo is None:
                    raise BriefError("unknown Verify cwd repo: " + raw)
                rel = raw[len(repo):].lstrip("/") or "."
                full = os.path.join(repos[repo], rel)
                if (os.path.isabs(rel) or ".." in rel.split("/")
                        or (must_exist and not os.path.isdir(full))
                        or os.path.commonpath([os.path.realpath(repos[repo]), os.path.realpath(full)])
                        != os.path.realpath(repos[repo])):
                    raise BriefError("Verify cwd must be a relative existing directory: " + raw)
                current = (repo, full)
                groups.append([current, []])
                continue
            bullet = re.match(r"^\s*-[ \t]+(.*?)\s*$", line)
            if bullet:
                if current is None:
                    raise BriefError("multi-repo Verify needs Verify cwd: <Repo> before each group")
                cmd = bullet.group(1)
                if len(cmd) >= 2 and cmd.startswith("`") and cmd.endswith("`"):
                    cmd = cmd[1:-1]
                if cmd.rstrip().endswith("\\"):
                    raise BriefError("Verify bullet command cannot end with a continuation backslash")
                if cmd.strip(): groups[-1][1].append(cmd)
        if in_fence:
            raise BriefError("## Verify has no sh block or bullet commands")
        pairs = []
        for (repo, cwd), commands in groups:
            pairs.extend((command, cwd) for command in commands)
        if not pairs:
            raise BriefError("## Verify has no sh block or bullet commands")
        return pairs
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
        print("usage: brief.py <brief-file> [--repo-mode] [--json | Repo | Base | Hotfix | Version | Parent]", file=sys.stderr)
        return 2
    if arguments[0] == "verify-json":
        arguments.pop(0)
        root = ""
        if "--root" in arguments:
            at = arguments.index("--root")
            if at + 1 >= len(arguments):
                print("usage: brief.py verify-json <brief> [<state>] [--root <dir>]", file=sys.stderr)
                return 2
            root = arguments[at + 1]
            del arguments[at:at + 2]
        if len(arguments) not in (1, 2):
            print("usage: brief.py verify-json <brief> [<state>] [--root <dir>]", file=sys.stderr)
            return 2
        brief_path = arguments[0]
        try:
            with open(brief_path, encoding="utf-8") as handle:
                text = handle.read()
            if len(arguments) == 2:
                with open(arguments[1], encoding="utf-8") as handle:
                    state = json.load(handle)
                entries = state["repos"]
                if len(entries) == 1:
                    entry = entries[0]
                    commands, cwd = verify_spec(text, entry["worktree"])
                    pairs = [(command, cwd) for command in commands]
                else:
                    repos = {entry["repo"]: entry["worktree"] for entry in entries}
                    pairs = verify_spec(text, repos)
            else:
                worktree = root or os.path.dirname(os.path.abspath(brief_path))
                commands, cwd = verify_spec(text, worktree)
                pairs = [(command, cwd) for command in commands]
            print(json.dumps(pairs, ensure_ascii=False))
            return 0
        except (BriefError, OSError, ValueError, KeyError, TypeError) as exc:
            print(str(exc), file=sys.stderr)
            return 2
    path = arguments.pop(0)
    repo_mode = False
    if arguments and arguments[0] == "--repo-mode":
        repo_mode = True
        arguments.pop(0)
    selector = arguments.pop(0) if arguments else "--json"
    if arguments or (selector != "--json" and selector not in KEYS):
        print("usage: brief.py <brief-file> [--repo-mode] [--json | Repo | Base | Hotfix | Version | Parent]", file=sys.stderr)
        return 2
    try:
        values = read_header(path, strict_hotfix=not repo_mode)
    except BriefError as exc:
        print(f"brief.py: {exc}", file=sys.stderr)
        return 2
    if selector == "--json":
        print(json.dumps(values, ensure_ascii=False, sort_keys=True))
    else:
        value = values.get(selector.lower(), "")
        if isinstance(value, list):
            for item in value:
                print(item)
        else:
            print(value)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())


def legacy_tooling_warnings(body: str) -> list[str]:
    """Warn when Input/Output plan lint/format edits to legacy files instead of recording config/baseline."""
    if re.search(r"per-file-ignores|format exclude|baseline file", body, re.I):
        return []
    edit = re.search(r"noqa|--fix\b|ruff format|legacy files", body, re.I)
    if not edit or not re.search(r"\b(?:ruff|lint\w*|format\w*|basedpyright|pyright|type-?check\w*)\b", body, re.I):
        return []
    return [f"mentions `{edit.group(0)}` for lint/format tooling, which edits legacy files outside Owns; record the debt in "
            "tool config instead (ruff `per-file-ignores`, ruff format `exclude`, basedpyright-baseline.json) and leave legacy files untouched"]
