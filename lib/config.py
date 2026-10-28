#!/usr/bin/env python3
"""Read the deliberately small .agent-kit.toml configuration format."""

from __future__ import annotations

import os
import re
import subprocess
import sys


DEFAULTS = {
    "repo.forge": "github",
    "repo.base_branch": "main",
    "repo.branch_prefix": "task/",
    "repo.check": "",
    "repo.code_delta": "",
    "repo.regen_paths": [],
    "pm.pm_dir": "docs",
    "pm.briefs_dir": "",
    "pm.attribution": "default",
    "agents.allowed": ["codex", "deepseek", "qwen", "claude"],
    "review.post": "inline",
    "review.label": "AI review",
}
ARRAY_KEYS = {"repo.regen_paths", "agents.allowed"}
ENUMS = {
    "repo.forge": {"github", "gitlab"},
    "pm.attribution": {"default", "none"},
    "review.post": {"inline", "summary", "none"},
}
SECTION = re.compile(r"^\[([A-Za-z0-9_-]+)\]$")
ASSIGN = re.compile(r"^([A-Za-z0-9_-]+)\s*=\s*(.*?)\s*$")


class ConfigError(Exception):
    pass


def git_root() -> str:
    try:
        return subprocess.check_output(
            ["git", "rev-parse", "--show-toplevel"], text=True, stderr=subprocess.DEVNULL
        ).strip()
    except subprocess.CalledProcessError as exc:
        raise ConfigError("not inside a git repository") from exc


def strip_comment(line: str) -> str:
    quoted = False
    escaped = False
    out = []
    for char in line:
        if escaped:
            out.append(char)
            escaped = False
        elif quoted and char == "\\":
            out.append(char)
            escaped = True
        elif char == '"':
            out.append(char)
            quoted = not quoted
        elif char == "#" and not quoted:
            break
        else:
            out.append(char)
    if quoted:
        raise ConfigError("unterminated string")
    return "".join(out).strip()


def parse_string(raw: str) -> str:
    if len(raw) < 2 or raw[0] != '"' or raw[-1] != '"':
        raise ConfigError("expected a quoted string")
    value = []
    escaped = False
    for char in raw[1:-1]:
        if escaped:
            if char not in {'"', "\\", "n", "t"}:
                raise ConfigError(f"unsupported escape \\{char}")
            value.append({"n": "\n", "t": "\t"}.get(char, char))
            escaped = False
        elif char == "\\":
            escaped = True
        elif char == '"':
            raise ConfigError("unescaped quote in string")
        else:
            value.append(char)
    if escaped:
        raise ConfigError("unterminated escape")
    return "".join(value)


def split_array(raw: str) -> list[str]:
    inner = raw[1:-1].strip()
    if not inner:
        return []
    values = []
    start = 0
    quoted = False
    escaped = False
    for index, char in enumerate(inner):
        if escaped:
            escaped = False
        elif quoted and char == "\\":
            escaped = True
        elif char == '"':
            quoted = not quoted
        elif char == "," and not quoted:
            values.append(parse_string(inner[start:index].strip()))
            start = index + 1
    if quoted:
        raise ConfigError("unterminated array string")
    values.append(parse_string(inner[start:].strip()))
    return values


def parse_value(raw: str):
    if raw.startswith("[") and raw.endswith("]"):
        return split_array(raw)
    if raw in ("true", "false"):
        return raw == "true"
    return parse_string(raw)


def load(root: str) -> dict:
    values = {key: value[:] if isinstance(value, list) else value for key, value in DEFAULTS.items()}
    path = os.path.join(root, ".agent-kit.toml")
    if not os.path.exists(path):
        return effective_paths(values, root)
    section = ""
    seen = set()
    with open(path, encoding="utf-8") as handle:
        for number, original in enumerate(handle, 1):
            try:
                line = strip_comment(original)
            except ConfigError as exc:
                raise ConfigError(f"{path}:{number}: {exc}") from exc
            if not line:
                continue
            match = SECTION.match(line)
            if match:
                section = match.group(1)
                if section not in {key.split(".", 1)[0] for key in DEFAULTS}:
                    raise ConfigError(f"{path}:{number}: unknown section {section}")
                continue
            match = ASSIGN.match(line)
            if not match or not section:
                raise ConfigError(f"{path}:{number}: invalid syntax")
            key = f"{section}.{match.group(1)}"
            if key not in DEFAULTS:
                raise ConfigError(f"{path}:{number}: unknown key {key}")
            if key in seen:
                raise ConfigError(f"{path}:{number}: duplicate key {key}")
            try:
                value = parse_value(match.group(2))
            except ConfigError as exc:
                raise ConfigError(f"{path}:{number}: {key}: {exc}") from exc
            if (key in ARRAY_KEYS) != isinstance(value, list) or isinstance(value, bool):
                expected = "an array of strings" if key in ARRAY_KEYS else "a string"
                raise ConfigError(f"{path}:{number}: {key}: expected {expected}")
            if key in ENUMS and value not in ENUMS[key]:
                choices = ", ".join(sorted(ENUMS[key]))
                raise ConfigError(f"{path}:{number}: {key}: expected one of {choices}")
            values[key] = value
            seen.add(key)
    return effective_paths(values, root)


def effective_paths(values: dict, root: str) -> dict:
    pm_dir = values["pm.pm_dir"]
    if not os.path.isabs(pm_dir):
        pm_dir = os.path.join(root, pm_dir)
    values["pm.pm_dir"] = os.path.normpath(pm_dir)
    briefs_dir = values["pm.briefs_dir"] or os.path.join(pm_dir, "tasks")
    if not os.path.isabs(briefs_dir):
        briefs_dir = os.path.join(root, briefs_dir)
    values["pm.briefs_dir"] = os.path.normpath(briefs_dir)
    return values


def emit(value) -> None:
    if isinstance(value, list):
        for item in value:
            print(item)
    elif isinstance(value, bool):
        print(str(value).lower())
    else:
        print(value)


def main() -> int:
    if len(sys.argv) != 2:
        print("usage: config.py <section.key> | --dump", file=sys.stderr)
        return 2
    requested = sys.argv[1]
    try:
        values = load(git_root())
        if requested == "--dump":
            for key in DEFAULTS:
                value = values[key]
                if isinstance(value, list):
                    rendered = "[" + ", ".join(repr(item) for item in value) + "]"
                    print(f"{key} = {rendered}")
                else:
                    print(f"{key} = {value}")
        elif requested not in values:
            raise ConfigError(f"unknown key {requested}")
        else:
            emit(values[requested])
    except ConfigError as exc:
        print(f"agent-kit config: {exc}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
