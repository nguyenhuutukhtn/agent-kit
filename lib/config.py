#!/usr/bin/env python3
"""Read the deliberately small .agent-kit.toml configuration format."""

from __future__ import annotations

import os
import re
import glob
import hashlib
import json
import shlex
import shutil
import stat
import subprocess
import sys
import tempfile
from typing import cast


def shipped_share_file(relative: str) -> "str | None":
    """First existing shipped `share/<relative>` file (checkout, AGENT_KIT_SHARE, user install, AGENT_KIT_LIB)."""
    candidates = [os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "share", relative)]
    env_share = os.environ.get("AGENT_KIT_SHARE")
    if env_share:
        candidates.append(os.path.join(os.path.expanduser(env_share), "share", relative))
    candidates.append(os.path.join(os.path.expanduser("~/.local/share/agent-kit/share"), relative))
    env_lib = os.environ.get("AGENT_KIT_LIB")
    if env_lib:
        candidates.append(os.path.join(os.path.dirname(os.path.realpath(os.path.expanduser(env_lib))), "share", relative))
    return next((c for c in candidates if os.path.isfile(c)), None)

KEYS = {
    "repo.forge": ("enum", "github", ("github", "gitlab")),
    "repo.forge_host": ("str", ""),
    "repo.base_branch": ("str", "main"),
    "repo.branch_prefix": ("str", "task/"),
    "repo.check": ("str", ""),
    "repo.typecheck": ("str", ""),
    "repo.known_reds": ("str", "docs/known-reds.md"),
    "repo.code_delta": ("str", ""),
    "repo.regen_paths": ("array", []),
    "repo.check_ignore_paths": ("array", []),
    "repo.static": ("str", ""),
    "static.require": ("bool", False),
    "static.readability": ("bool", False),
    "pm.pm_dir": ("str", "docs"),
    "pm.status_keep_days": ("int", 5, 0, None, "expected a nonnegative integer"),
    "pm.max_workers": ("int", 0, 0, None, "expected an integer >= 0"),
    "pm.briefs_dir": ("str", ""),
    "pm.attribution": ("enum", "default", ("default", "none")),
    "pr.body": ("enum", "short", ("short", "full")),
    "agents.allowed": ("array", ["codex", "deepseek", "qwen", "claude"]),
    "sandbox.net_checks": ("array", []),
    "sandbox.loopback_modes": ("array", []),
    "sandbox.mise_dir": ("str", "."),
    "sandbox.jail": ("enum", "auto", ("auto", "require", "off")),
    "sandbox.jail_rw": ("array", []),
    "sandbox.jail_hide": ("array", []),
    "review.post": ("enum", "inline", ("inline", "summary", "none")),
    "review.label": ("str", "AI review"),
    "review.target_minutes": ("int", 10, 1, None, "expected positive integer"),
    "review.cap_minutes": ("int", 0, 0, None, "expected nonnegative integer"),
    "review.shell": ("bool", True),
    "chain.max_fix_rounds": ("int", 1, 1, 3, "expected 1..3"),
    "chain.fix_scope": ("enum", "in-scope", ("block", "in-scope")),
    "chain.catch_up": ("enum", "auto", ("auto", "merge", "rebase", "off", "at-check")),
    "verify.max_suites": ("int", 4, 1, None, "expected positive integer"),
    "verify.parallel": ("int", 3, 1, None, "expected positive integer"),
    "verify.retry_max_minutes": ("int", 3, 0, None, "expected nonnegative integer"),
    "verify.lock_wait_minutes": ("int", 60, 1, None, "expected positive integer"),
    "chain.diverge_growth_pct": ("int", 30, 0, None, "expected nonnegative integer"),
    "chain.mass_edit_limit": ("int", 5, 0, None, "expected nonnegative integer"),
    "quality.enabled": ("bool", False),
    "quality.diff_lines": ("int", 1000, 1, None, "expected positive integer"),
    "quality.max_file_lines": ("int", 800, 1, None, "expected positive integer"),
    "quality.max_function_lines": ("int", 120, 1, None, "expected positive integer"),
    "quality.max_growth_lines": ("int", 100, 0, None, "expected nonnegative integer"),
    "quality.max_growth_percent": ("int", 5, 0, None, "expected nonnegative integer"),
    "quality.duplicate_lines": ("int", 8, 1, None, "expected positive integer"),
    "quality.literal_count": ("int", 5, 1, None, "expected positive integer"),
    "quality.exclude_paths": ("array", [
        "build/*", "docs/STATUS.md", "docs/token_log.md", "docs/scorecard.jsonl", "docs/HISTORY.md",
        "docs/tasks/*", "docs/reports/*", "test/fixtures/*", "**/fixtures/*", "**/__snapshots__/*",
        "**/package-lock.json", "**/pnpm-lock.yaml", "**/yarn.lock", "*.min.js", "*.min.css", "*.snap", "*.lock",
    ]),
    "quality.checklist": ("str", ""),
    "caps.token_hard": ("bool", False),
    "hostlock.selftest": ("bool", False),
    "notify.os": ("bool", True),
    "notify.sound": ("bool", True),
    "workspace.repos": ("array", []),
    "workspace.worktrees_dir": ("str", "wt"),
    "workspace.setup": ("str", ""),
    "agy.allow": ("array", []),
    "providers.allowed": ("array", []),
    "providers.down_minutes": ("int", 15, 1, None, "expected positive integer"),
    "tracker.kind": ("enum", "", ("", "meegle")),
    "tracker.post": ("bool", False),
    "tracker.retest_transition": ("str", ""),
    "tracker.deploy_check": ("str", ""),
    "tracker.deploy_env": ("str", ""),
    "public.guard": ("bool", False),
}
DEFAULTS = {key: spec[1][:] if isinstance(spec[1], list) else spec[1] for key, spec in KEYS.items()}
# Cache-flag modes of agent-codex (--go, --pnpm, --npm, --flutter, --gradle); sandbox.loopback_modes names a subset.
CACHE_MODES = ("go", "pnpm", "npm", "flutter", "gradle")
ARRAY_KEYS = {key for key, spec in KEYS.items() if spec[0] == "array"}
BOOL_KEYS = {key for key, spec in KEYS.items() if spec[0] == "bool"}
ENUMS = {key: set(spec[2]) for key, spec in KEYS.items() if spec[0] == "enum"}
ROUTING_ROLES = ("coding", "review", "research", "qc")
ROUTING_KEYS = {role + suffix for role in ROUTING_ROLES for suffix in ("", "_high", "_S", "_M", "_L")}
SECTION = re.compile(r"^\[([A-Za-z0-9_-]+)\]$")
ASSIGN = re.compile(r"^([A-Za-z0-9_-]+)\s*=\s*(.*?)\s*$")
CHECK_NAME = re.compile(r"^(?!\.{1,2}$)[A-Za-z0-9._-]+$")


class ConfigError(Exception):
    pass


def git_toplevel(cwd: str) -> str | None:
    try:
        value = subprocess.check_output(
            ["git", "-C", cwd, "rev-parse", "--show-toplevel"],
            text=True,
            stderr=subprocess.DEVNULL,
        ).strip()
        return os.path.realpath(value)
    except (OSError, subprocess.CalledProcessError):
        return None


def workspace_header_info(path: str) -> tuple[bool, list[str] | None, bool]:
    """Return (has_workspace_section, parsed_repos_or_none, repos_parse_error) for a regular config file."""
    try:
        descriptor = open_regular_path(path, ".agent-kit.toml")
    except FileNotFoundError:
        return False, None, False
    has_workspace = False
    in_workspace = False
    repos: list[str] | None = None
    repos_error = False
    with os.fdopen(descriptor, encoding="utf-8") as handle:
        for original in handle:
            try:
                line = strip_comment(original)
            except ConfigError:
                continue
            if not line:
                continue
            match = SECTION.match(line)
            if match:
                in_workspace = match.group(1) == "workspace"
                if in_workspace:
                    has_workspace = True
                continue
            if in_workspace:
                assign = ASSIGN.match(line)
                if assign and assign.group(1) == "repos":
                    raw_value = assign.group(2)
                    if raw_value.startswith("[") and raw_value.endswith("]"):
                        try:
                            repos = split_array(raw_value)
                        except ConfigError:
                            repos_error = True
                    else:
                        repos_error = True
    return has_workspace, repos, repos_error


def workspace_header(path: str) -> bool:
    """Return whether a regular config file declares [workspace]."""
    return workspace_header_info(path)[0]


def workspace_claims(root: str, git: str, values: dict) -> bool:
    for pattern in values["workspace.repos"]:
        if os.path.isabs(pattern) or os.path.normpath(pattern).startswith(".."):
            continue  # invalid globs never claim; workspace_repos reports them
        for candidate in glob.glob(os.path.join(root, pattern)):
            if os.path.realpath(candidate) == git:
                return True
    return False


def resolve_root(cwd: str | None = None) -> tuple[str, str]:
    current = os.path.realpath(cwd or os.getcwd())
    git = git_toplevel(current)
    candidate = current
    first_config = None
    while True:
        config = os.path.join(candidate, ".agent-kit.toml")
        if os.path.isfile(config):
            first_config = first_config or candidate
            try:
                is_workspace, repos, repos_error = workspace_header_info(config)
            except (ConfigError, OSError, UnicodeError):
                if git == candidate:
                    return candidate, "repo"
                is_workspace, repos, repos_error = False, None, False
            if git == candidate:
                return candidate, "workspace" if is_workspace else "repo"
            if is_workspace:
                if not git:
                    return candidate, "workspace"
                try:
                    values = load(candidate, "workspace")
                except (ConfigError, OSError, UnicodeError):
                    if repos_error or (repos is not None and workspace_claims(candidate, git, {"workspace.repos": repos})):
                        return candidate, "workspace"
                    return git, "repo"
                if not workspace_claims(candidate, git, values):
                    return git, "repo"
                return candidate, "workspace"
        parent = os.path.dirname(candidate)
        if parent == candidate:
            break
        candidate = parent
    if git:
        return git, "repo"
    if first_config: load(first_config, "repo")  # invalid config names itself, not the generic message
    raise ConfigError("not inside a git repository or workspace")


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


def validate_net_check(entry: str) -> None:
    """Validate name|command|paths[|timeout] without interpreting the command."""
    label = entry or "<empty>"
    if any(char in entry for char in "\r\n\t"):
        raise ConfigError(f"bad sandbox.net_checks entry {label!r}: control character")
    fields = entry.split("|")
    if len(fields) not in (3, 4):
        raise ConfigError(
            f"bad sandbox.net_checks entry {label!r}: expected name|command|pinned paths[|timeout]"
        )
    name, command, paths = fields[:3]
    timeout = fields[3] if len(fields) == 4 else ""
    if not CHECK_NAME.fullmatch(name):
        raise ConfigError(f"bad sandbox.net_checks entry {label!r}: invalid name")
    if not command.strip():
        raise ConfigError(f"bad sandbox.net_checks entry {label!r}: empty command")
    try:
        if not shlex.split(command):
            raise ValueError
    except ValueError:
        raise ConfigError(f"bad sandbox.net_checks entry {label!r}: invalid command quoting")
    seen_paths = set()
    for path in paths.split():
        if os.path.isabs(path) or os.path.normpath(path) != path or path in ("", "."):
            raise ConfigError(f"bad sandbox.net_checks entry {label!r}: invalid pinned path {path!r}")
        if path in seen_paths:
            raise ConfigError(f"bad sandbox.net_checks entry {label!r}: duplicate pinned path {path!r}")
        seen_paths.add(path)
    if not seen_paths:
        raise ConfigError(f"bad sandbox.net_checks entry {label!r}: at least one pinned path is required")
    if timeout:
        if not timeout.isdigit() or not 1 <= int(timeout) <= 3600:
            raise ConfigError(f"bad sandbox.net_checks entry {label!r}: timeout must be 1..3600")


WARNED: set[tuple[str, int, str, str]] = set()


def _unknown_file_line(path: str, number: int, kind: str, name: str, strict: bool) -> None:
    if strict:
        raise ConfigError(f"{path}:{number}: unknown {kind} {name}")
    token = (path, number, kind, name)
    if token in WARNED:
        return
    WARNED.add(token)
    print(f"config: {path}:{number}: unknown {kind} {name} (ignored; newer agent-kit?)", file=sys.stderr)


def _parse_key(spec: tuple, raw: str):
    kind = spec[0]
    if kind == "int":
        if not re.fullmatch(r"-?[0-9]+", raw):
            raise ConfigError(spec[4])
        return int(raw)
    return parse_value(raw)


def _validate_key(key: str, spec: tuple, value: object, raw: str, where: str) -> None:
    kind = spec[0]
    if kind == "int":
        low, high, message = spec[2], spec[3], spec[4]
        if type(value) is not int or value < low or (high is not None and value > high):
            raise ConfigError(f"{where}: {key}: {message} (got {raw})")
    elif kind == "bool":
        if not isinstance(value, bool):
            raise ConfigError(f"{where}: {key}: expected a boolean (got {raw})")
    elif kind == "array":
        if not isinstance(value, list):
            raise ConfigError(f"{where}: {key}: expected an array of strings (got {raw})")
    elif kind == "str":
        if not isinstance(value, str):
            raise ConfigError(f"{where}: {key}: expected a string (got {raw})")
    elif kind == "enum":
        choices = spec[2]
        if not isinstance(value, str) or value not in choices:
            rendered = ", ".join(choice or '""' for choice in sorted(choices))
            raise ConfigError(f"{where}: {key}: expected one of {rendered} (got {raw})")
    if key == "sandbox.mise_dir" and isinstance(value, str):
        if os.path.isabs(value) or ".." in value.split(os.sep):
            raise ConfigError(f"{where}: sandbox.mise_dir: expected a relative path inside ROOT (got {raw})")
    if not isinstance(value, list):
        return
    entries = cast("list[str]", value)
    if key == "agy.allow" and any(not item.strip() or any(c in item for c in "\n\r\t") for item in entries):
        raise ConfigError(f"{where}: agy.allow: expected non-empty rules without control characters (got {entries!r})")
    if key in ("sandbox.jail_rw", "sandbox.jail_hide"):
        if any(not (os.path.isabs(item) or item.startswith("~/")) or ".." in item.split("/") or any(c in item for c in "\n\r\t") or not os.path.exists(os.path.expanduser(item)) for item in entries):
            raise ConfigError(f"{where}: {key}: expected existing absolute or ~/ paths without .. components (got {raw})")
    if key == "sandbox.loopback_modes":
        unknown = [item for item in entries if item not in CACHE_MODES]
        if unknown:
            raise ConfigError(f"{where}: sandbox.loopback_modes: unknown mode {unknown[0]!r}; expected any of {', '.join(CACHE_MODES)} (got {raw})")
    if key == "sandbox.net_checks":
        names = set()
        for entry in entries:
            try:
                validate_net_check(entry)
            except ConfigError as exc:
                raise ConfigError(f"{where}: {exc}") from exc
            name = entry.split("|", 1)[0]
            if name in names:
                raise ConfigError(f"{where}: bad sandbox.net_checks entry {entry!r}: duplicate name {name}")
            names.add(name)


def load_full(root: str, mode: str, strict: bool = False) -> tuple[dict, dict[str, list[str]], dict[str, int], str]:
    """Load values, routing overrides and line numbers from .agent-kit.toml."""
    values = {key: value[:] if isinstance(value, list) else value for key, value in DEFAULTS.items()}
    routing: dict[str, list[str]] = {}
    routing_lines: dict[str, int] = {}
    path = os.path.join(root, ".agent-kit.toml")
    try:
        descriptor = open_regular_path(path, ".agent-kit.toml")
    except FileNotFoundError:
        return effective_paths(values, root), routing, routing_lines, path
    section: str | None = ""
    seen = set()
    allowed_sections = {key.split(".", 1)[0] for key in KEYS} | {"routing"}
    with os.fdopen(descriptor, encoding="utf-8") as handle:
        for number, original in enumerate(handle, 1):
            try:
                line = strip_comment(original)
            except ConfigError as exc:
                raise ConfigError(f"{path}:{number}: {section + '.' if section else ''}{original.split('=')[0].strip()}: {exc} (got {original.strip()}); expected key = \"value\"") from exc
            if not line:
                continue
            match = SECTION.match(line)
            if match:
                header = match.group(1)
                section = header
                if header not in allowed_sections:
                    _unknown_file_line(path, number, "section", header, strict)
                    section = None
                elif header == "routing":
                    routing_lines.setdefault("__section__", number)
                continue
            if section is None:
                continue
            match = ASSIGN.match(line)
            if not match or not section:
                raise ConfigError(f"{path}:{number}: invalid syntax")
            raw_key = match.group(1)
            key = f"{section}.{raw_key}"
            raw_value = match.group(2)
            if section == "routing":
                if raw_key not in ROUTING_KEYS:
                    _unknown_file_line(path, number, "key", key, strict)
                    continue
                if key in seen:
                    raise ConfigError(f"{path}:{number}: duplicate key {key}")
                if not (raw_value.startswith("[") and raw_value.endswith("]")):
                    raise ConfigError(f"{path}:{number}: {key}: expected an array of strings (got {raw_value})")
                try:
                    value = split_array(raw_value)
                except ConfigError as exc:
                    raise ConfigError(f"{path}:{number}: {key}: {exc} (got {raw_value})") from exc
                routing[raw_key] = value
                routing_lines[raw_key] = number
                seen.add(key)
                continue
            if key not in KEYS:
                _unknown_file_line(path, number, "key", key, strict)
                continue
            if key in seen:
                raise ConfigError(f"{path}:{number}: duplicate key {key}")
            spec = KEYS[key]
            try:
                value = _parse_key(spec, raw_value)
            except ConfigError as exc:
                raise ConfigError(f"{path}:{number}: {key}: {exc} (got {raw_value})") from exc
            if mode == "repo" and key.startswith("workspace."):
                raise ConfigError(f"{path}:{number}: {key}: not allowed in repo mode")
            _validate_key(key, spec, value, raw_value, f"{path}:{number}")
            values[key] = value
            seen.add(key)
    if values['review.cap_minutes'] and values['review.target_minutes'] >= values['review.cap_minutes']:
        raise ConfigError(f"{path}: review.target_minutes must be below review.cap_minutes (got target {values['review.target_minutes']}, cap {values['review.cap_minutes']})")
    return effective_paths(values, root), routing, routing_lines, path


def load(root: str, mode: str, strict: bool = False) -> dict:
    """Return the effective config values for root and mode."""
    return load_full(root, mode, strict)[0]


def workspace_repos(root: str, values: dict) -> list[str]:
    matches = set()
    for pattern in values["workspace.repos"]:
        if os.path.isabs(pattern) or os.path.normpath(pattern).startswith(".."):
            raise ConfigError(f"workspace.repos: invalid relative glob {pattern!r}")
        for candidate in glob.glob(os.path.join(root, pattern)):
            if not os.path.isdir(candidate):
                continue
            real = os.path.realpath(candidate)
            try:
                if os.path.commonpath((root, real)) != root:
                    continue
            except ValueError:
                continue
            if git_toplevel(real) == real:
                matches.add(os.path.relpath(real, root))
    return sorted(matches)


def effective_paths(values: dict, root: str) -> dict:
    """Resolve the PM paths to absolute ones, after the user's repos.toml entry.

    Args:
        values: config values, updated in place.
        root: repository or workspace root.
    """
    if os.path.lexists(os.environ.get("AGENT_KIT_REPOS") or os.path.expanduser("~/.config/agent-kit/repos.toml")):
        sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
        from agentkit.shared import user_config
        user_config.apply(values, root, ConfigError)
    pm_dir = values["pm.pm_dir"] = os.path.normpath(os.path.join(root, values["pm.pm_dir"]))
    values["pm.briefs_dir"] = os.path.normpath(os.path.join(root, values["pm.briefs_dir"] or os.path.join(pm_dir, "tasks")))
    return values


def emit(value) -> None:
    if isinstance(value, list):
        for item in value:
            print(item)
    elif isinstance(value, bool):
        print(str(value).lower())
    else:
        print(value)


def check_parts(entry: str) -> tuple[str, str, list[str], int]:
    fields = entry.split("|")
    return fields[0], fields[1], fields[2].split(), int(fields[3] or "300") if len(fields) == 4 else 300


def open_regular_path(path: str, label: str) -> int:
    """Open one file without following its final component and validate the descriptor."""
    flags = os.O_RDONLY | getattr(os, "O_NONBLOCK", 0) | getattr(os, "O_NOFOLLOW", 0)
    try:
        descriptor = os.open(path, flags)
    except OSError as exc:
        if isinstance(exc, FileNotFoundError):
            raise
        raise ConfigError(f"{label}: refused unsafe file: {exc.strerror or exc}") from exc
    metadata = os.fstat(descriptor)
    if not stat.S_ISREG(metadata.st_mode):
        os.close(descriptor)
        raise ConfigError(f"{label}: refused non-regular file")
    if metadata.st_nlink != 1:
        os.close(descriptor)
        raise ConfigError(f"{label}: refused hardlinked file (link count {metadata.st_nlink})")
    return descriptor


def authority_dir(root: str) -> str:
    runs = os.environ.get("AGENT_RUNS_DIR", os.path.expanduser("~/.agent-runs"))
    real_root = os.path.realpath(root)
    real_runs = os.path.realpath(runs)
    if os.path.commonpath([real_root, real_runs]) == real_root:
        raise ConfigError("AGENT_RUNS_DIR must be outside the repository for network approvals")
    key = hashlib.sha256(os.path.realpath(root).encode()).hexdigest()[:16]
    return os.path.join(runs, "net-approvals", key)


def authority_path(root: str) -> str:
    return os.path.join(authority_dir(root), "approvals.json")


def read_json(path: str) -> dict:
    try:
        with open(path, encoding="utf-8") as handle:
            value = json.load(handle)
        return value if isinstance(value, dict) else {}
    except (OSError, ValueError):
        return {}


def write_json(path: str, value: dict) -> None:
    os.makedirs(os.path.dirname(path), exist_ok=True)
    temporary = f"{path}.tmp.{os.getpid()}"
    with open(temporary, "w", encoding="utf-8") as handle:
        json.dump(value, handle, indent=2, sort_keys=True)
        handle.write("\n")
    os.chmod(temporary, 0o600)
    os.replace(temporary, path)


DIR_HASH = hashlib.sha256(b"agent-kit snapshot directory\0").hexdigest()


def snapshot_manifest(
    root: str, paths: list[str], tree: str | None = None
) -> tuple[dict, int, int, list[str]]:
    """Scan pins through directory descriptors; optionally copy from the same file descriptors."""
    manifest: dict[str, str] = {}
    files = 0
    total_bytes = 0
    copied_directories: list[tuple[str, int]] = []
    absolute_paths: list[str] = []
    root_bytes = os.fsencode(os.path.abspath(root))
    directory_flags = os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) | getattr(os, "O_NOFOLLOW", 0)

    def refusal(relative: str, reason: str) -> ConfigError:
        return ConfigError(f"pinned path refused: {relative}: {reason}")

    def open_directory(parent_fd: int, name: str, relative: str) -> int:
        try:
            descriptor = os.open(name, directory_flags, dir_fd=parent_fd)
        except OSError as exc:
            raise refusal(relative, f"unsafe directory ({exc.strerror or exc})") from exc
        metadata = os.fstat(descriptor)
        if not stat.S_ISDIR(metadata.st_mode):
            os.close(descriptor)
            raise refusal(relative, "not a directory")
        return descriptor

    def open_regular(parent_fd: int, name: str, relative: str) -> tuple[int, os.stat_result]:
        flags = os.O_RDONLY | getattr(os, "O_NONBLOCK", 0) | getattr(os, "O_NOFOLLOW", 0)
        try:
            descriptor = os.open(name, flags, dir_fd=parent_fd)
        except OSError as exc:
            raise refusal(relative, f"unsafe file ({exc.strerror or exc})") from exc
        metadata = os.fstat(descriptor)
        if not stat.S_ISREG(metadata.st_mode):
            os.close(descriptor)
            raise refusal(relative, "special file is not allowed")
        if metadata.st_nlink != 1:
            os.close(descriptor)
            raise refusal(relative, f"hardlinked file has link count {metadata.st_nlink}")
        return descriptor, metadata

    def visit(parent_fd: int, name: str, relative: str) -> None:
        nonlocal files, total_bytes
        try:
            entry_metadata = os.stat(name, dir_fd=parent_fd, follow_symlinks=False)
        except FileNotFoundError as exc:
            raise ConfigError(f"pinned path does not exist: {relative}") from exc
        if stat.S_ISLNK(entry_metadata.st_mode):
            raise refusal(relative, "symlink is not allowed")
        if stat.S_ISDIR(entry_metadata.st_mode):
            directory_fd = open_directory(parent_fd, name, relative)
            key = relative.rstrip("/") + "/"
            manifest[key] = DIR_HASH
            destination = os.path.join(tree, relative) if tree else ""
            if tree:
                os.makedirs(destination, exist_ok=True)
                copied_directories.append((destination, stat.S_IMODE(os.fstat(directory_fd).st_mode)))
            try:
                with os.scandir(directory_fd) as entries:
                    names = sorted(entry.name for entry in entries)
                for child in names:
                    visit(directory_fd, child, os.path.join(relative, child))
            finally:
                os.close(directory_fd)
            return
        descriptor, metadata = open_regular(parent_fd, name, relative)
        digest = hashlib.sha256()
        destination_handle = None
        contains_root = False
        overlap = b""
        try:
            if tree:
                destination = os.path.join(tree, relative)
                os.makedirs(os.path.dirname(destination), exist_ok=True)
                destination_handle = open(destination, "wb")
            while True:
                chunk = os.read(descriptor, 1024 * 1024)
                if not chunk:
                    break
                digest.update(chunk)
                if root_bytes and root_bytes in overlap + chunk:
                    contains_root = True
                if root_bytes:
                    overlap = (overlap + chunk)[-(len(root_bytes) - 1):]
                if destination_handle:
                    destination_handle.write(chunk)
        finally:
            os.close(descriptor)
            if destination_handle:
                destination_handle.close()
        manifest[relative] = digest.hexdigest()
        files += 1
        total_bytes += metadata.st_size
        if contains_root:
            absolute_paths.append(relative)
        if tree:
            os.chmod(destination, stat.S_IMODE(metadata.st_mode))

    root_flags = directory_flags
    try:
        root_fd = os.open(root, root_flags)
    except OSError as exc:
        raise ConfigError(f"repository root refused: {exc.strerror or exc}") from exc
    try:
        for relative in paths:
            parts = relative.split(os.sep)
            parent_fd = os.dup(root_fd)
            try:
                traversed: list[str] = []
                for component in parts[:-1]:
                    traversed.append(component)
                    next_fd = open_directory(parent_fd, component, os.path.join(*traversed))
                    os.close(parent_fd)
                    parent_fd = next_fd
                visit(parent_fd, parts[-1], relative)
            finally:
                os.close(parent_fd)
    finally:
        os.close(root_fd)
    for destination, mode in sorted(copied_directories, key=lambda item: item[0].count(os.sep), reverse=True):
        os.chmod(destination, mode)
    return dict(sorted(manifest.items())), files, total_bytes, sorted(set(absolute_paths))


def remove_tree(path: str) -> None:
    def make_writable(function, target, _error):
        os.chmod(target, 0o700)
        function(target)
    shutil.rmtree(path, onerror=make_writable)


def approve_check(root: str, mode: str, name: str) -> None:
    values = load(root, mode)
    entries = [entry for entry in values["sandbox.net_checks"] if entry.split("|", 1)[0] == name]
    matches = [check_parts(entry) for entry in entries]
    if not matches:
        raise ConfigError(f"unknown net check {name}")
    _, command, paths, timeout = matches[0]
    base = authority_dir(root)
    os.makedirs(base, mode=0o700, exist_ok=True)
    os.chmod(base, 0o700)
    temporary = tempfile.mkdtemp(prefix=f".{name}.", dir=base)
    tree = os.path.join(temporary, "tree")
    os.makedirs(tree)
    try:
        manifest, files, total_bytes, absolute_paths = snapshot_manifest(root, paths, tree)
    except (ConfigError, OSError) as exc:
        remove_tree(temporary)
        if isinstance(exc, ConfigError):
            raise
        raise ConfigError(f"net check {name}: could not snapshot pinned paths: {exc}") from exc
    authority = authority_path(root)
    approvals = read_json(authority)
    if approvals.get("version") != 2 or not isinstance(approvals.get("checks"), dict):
        approvals = {"version": 2, "checks": {}}
    approvals["checks"][name] = {
        "entry": entries[0],
        "entry_sha256": hashlib.sha256(entries[0].encode()).hexdigest(),
        "command": command,
        "paths": paths,
        "timeout": timeout,
        "manifest": manifest,
    }
    target = os.path.join(base, name)
    backup = os.path.join(base, f".{name}.old.{os.getpid()}")
    try:
        if os.path.lexists(target):
            os.replace(target, backup)
        os.replace(temporary, target)
        write_json(authority, approvals)
    except Exception:
        if os.path.isdir(target):
            remove_tree(target)
        elif os.path.lexists(target):
            os.unlink(target)
        if os.path.lexists(backup):
            os.replace(backup, target)
        if os.path.isdir(temporary):
            remove_tree(temporary)
        raise
    finally:
        if os.path.lexists(backup):
            remove_tree(backup)
    if os.path.abspath(root) in command:
        print(f"warning: check command contains repository absolute path {os.path.abspath(root)}", file=sys.stderr)
    for relative in absolute_paths:
        print(f"warning: pinned file {relative} contains repository absolute path {os.path.abspath(root)}", file=sys.stderr)
    print(f"approved {name}: {files} files, {total_bytes} bytes")


def net_snapshot(root: str, mode: str) -> None:
    """Emit a startup-only, pipe-separated snapshot for agent-run."""
    values = load(root, mode)
    authority = read_json(authority_path(root))
    approvals = authority.get("checks", {})
    if not isinstance(approvals, dict):
        approvals = {}
    for entry in values["sandbox.net_checks"]:
        name, command, paths, timeout = check_parts(entry)
        approval = approvals.get(name, {})
        approved = (
            isinstance(approval, dict)
            and approval.get("entry") == entry
            and approval.get("entry_sha256") == hashlib.sha256(entry.encode()).hexdigest()
            and approval.get("command") == command
            and approval.get("paths") == paths
            and approval.get("timeout") == timeout
            and isinstance(approval.get("manifest"), dict)
        )
        tree = os.path.join(authority_dir(root), name, "tree")
        if approved:
            try:
                tree_manifest, _, _, _ = snapshot_manifest(tree, paths)
                if tree_manifest != approval["manifest"]:
                    approved = False
            except (ConfigError, OSError):
                approved = False
        state = "1" if approved else ("2" if isinstance(approval, dict) and approval else "0")
        print("|".join([name, command, " ".join(paths), str(timeout), state, tree, authority_path(root)]))


def verify_approval(snapshot: str, name: str, root: str) -> int:
    approvals = read_json(snapshot).get("checks", {})
    approval = approvals.get(name, {}) if isinstance(approvals, dict) else {}
    paths = approval.get("paths", []) if isinstance(approval, dict) else []
    expected = approval.get("manifest", {}) if isinstance(approval, dict) else {}
    if not isinstance(paths, list) or not isinstance(expected, dict):
        print(paths[0] if paths else name)
        return 1
    try:
        actual, _, _, _ = snapshot_manifest(root, paths)
    except (ConfigError, OSError):
        print(paths[0] if paths else name)
        return 1
    if actual == expected:
        return 0
    differing = sorted(set(actual) | set(expected))
    differing = [path for path in differing if actual.get(path) != expected.get(path)]
    changed = differing[0].rstrip("/") if differing else ""
    for pinned in paths:
        if changed == pinned or changed.startswith(pinned.rstrip("/") + "/"):
            print(pinned)
            return 1
    print(paths[0] if paths else name)
    return 1


def main() -> int:
    if len(sys.argv) == 5 and sys.argv[1] == "--verify-approval":
        return verify_approval(sys.argv[2], sys.argv[3], sys.argv[4])
    if len(sys.argv) not in (2, 3):
        print("usage: config.py <section.key> | --dump | --check | --approve-check NAME | --net-snapshot", file=sys.stderr)
        return 2
    requested = sys.argv[1]
    try:
        root, mode = resolve_root()
        if requested == "--root":
            load(root, mode)
            if len(sys.argv) == 3:
                if sys.argv[2] not in ("--mode", "--both"):
                    raise ConfigError("invalid arguments")
                if sys.argv[2] == "--both":
                    print(root)
                    print(mode)
                else:
                    print(mode)
            else:
                print(root)
            return 0
        if requested == "--workspace-repos":
            if len(sys.argv) != 2:
                raise ConfigError("invalid arguments")
            if mode != "workspace":
                raise ConfigError("workspace repos requires workspace mode")
            for repo in workspace_repos(root, load(root, mode)):
                print(repo)
            return 0
        if requested == "--approve-check" and len(sys.argv) == 3:
            approve_check(root, mode, sys.argv[2])
            return 0
        if len(sys.argv) != 2:
            raise ConfigError("invalid arguments")
        if requested == "--check":
            load(root, mode, strict=True)
            return 0
        if requested == "--net-snapshot":
            net_snapshot(root, mode)
            return 0
        values = load(root, mode)
        if requested == "--review-settings":
            print(values['review.target_minutes'], values['review.cap_minutes'])
        elif requested == "--dump":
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
        prefix = "agent-kit" if requested == "--root" else "agent-kit config"
        print(f"{prefix}: {exc}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
