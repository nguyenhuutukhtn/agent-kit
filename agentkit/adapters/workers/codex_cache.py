"""Codex offline cache flags: Gradle wrapper seed and Go/pnpm/Flutter/npm sandbox environment settings."""

from __future__ import annotations

import os
import re
import shutil
from typing import Any, Protocol

from agentkit.adapters.workers.base import Exit
from agentkit.adapters.workers.codex_state import (
    SafetyError,
    dir_empty,
    ensure_build_dirs,
    seed_gradle,
)
from agentkit.ports.worker import CAPTURE, DEVNULL, ProcessResult
from agentkit.shared import go_env


class CacheHost(Protocol):
    @property
    def root(self) -> str | None: ...

    env: dict[str, str]

    def run(self, argv: list[str], **kw: Any) -> ProcessResult: ...
    def err(self, text: str) -> None: ...
    def lib(self, name: str) -> str: ...


def _escape(value: str) -> str:
    return value.replace("\\", "\\\\").replace('"', '\\"')


def _setting(name: str, value: str) -> list[str]:
    return ["-c", f'shell_environment_policy.set.{name}="{_escape(value)}"']


def shell_env_policy_args() -> list[str]:
    """Return Codex -c arguments excluding credential-shaped variables from the worker shell.

    Returns:
        Two-element Codex config override list for ``shell_environment_policy.exclude``.
    """
    return go_env.codex_shell_env_exclude()


def gradle_args(host: CacheHost, sandbox: str) -> list[str]:
    if sandbox != "workspace-write":
        host.err("agent-codex: --gradle requires --sandbox workspace-write")
        raise Exit(2)
    try:
        seed_gradle(host.root or "", host.env.get("HOME", ""))
    except SafetyError as exc:
        host.err(str(exc))
        raise Exit(2) from None
    except OSError as exc:
        host.err(f"agent-codex: refusing Gradle cache: {exc}")
        raise Exit(2) from None
    user_home = os.path.join(host.root or "", "build", "gradle-home")
    ro_cache = os.path.join(host.env.get("HOME", ""), ".gradle", "caches")
    return _setting("GRADLE_USER_HOME", user_home) + _setting("GRADLE_RO_DEP_CACHE", ro_cache)


def resolve_tool(host: CacheHost, tool: str, toolpick: str, target: str, tool_dirs: list[str]) -> str:
    path = ""
    if tool in ("node", "pnpm"):
        function = "toolpick_node" if tool == "node" else "toolpick_pnpm"
        script = f'source "$1"; {function} "$2" 2>/dev/null || true'
        result = host.run(["bash", "-c", script, "bash", toolpick, target], stdout=CAPTURE, stderr=DEVNULL)
        path = result.text.rstrip("\n")
    if not path:
        script = 'cd "$1" 2>/dev/null && mise which "$2" 2>/dev/null || true'
        result = host.run(["bash", "-c", script, "bash", target, tool], stdout=CAPTURE, stderr=DEVNULL)
        path = result.text.rstrip("\n")
    if not path:
        path = shutil.which(tool, path=host.env.get("PATH", "")) or ""
    if not path:
        host.err(f"agent-codex: {tool} not found (PATH or mise in {target})")
        raise Exit(2)
    tool_dirs.append(os.path.dirname(path))
    return path


def resolve_tools(
    host: CacheHost, toolpick: str, target: str, flags: dict[str, bool], tool_dirs: list[str]
) -> dict[str, str]:
    tools: list[str] = []
    if flags["go"]:
        tools.append("go")
    if flags["pnpm"]:
        tools += ["pnpm", "node"]
    if flags["flutter"]:
        tools.append("flutter")
    if flags["npm"]:
        tools += ["npm", "node"]
    resolved: dict[str, str] = {}
    for tool in tools:
        if tool == "node" and "node" in resolved:
            continue
        resolved[tool] = resolve_tool(host, tool, toolpick, target, tool_dirs)
    if flags["pnpm"]:
        host.err(f"agent-codex: using node {resolved['node']}, pnpm {resolved['pnpm']}")
    return resolved


def pnpm_major(host: CacheHost, pnpm_bin: str) -> str:
    result = host.run([pnpm_bin, "--version"], stdout=CAPTURE, stderr=DEVNULL)
    for line in result.text.splitlines():
        match = re.match(r"^([0-9]+)\.", line)
        if match:
            return match.group(1)
    return ""


def build_cache_dirs(host: CacheHost, flags: dict[str, bool], pnpm_major_version: str) -> None:
    root = host.root or ""
    names: list[str] = []
    if flags["go"]:
        names.append("go-cache")
    if flags["pnpm"]:
        names.append("pnpm-cache")
    if flags["pnpm"] and int(pnpm_major_version or 0) >= 11:
        names.append("pnpm-store")
    if flags["flutter"]:
        names += ["pub-cache", "flutter-home"]
    if flags["npm"]:
        names.append("npm-cache")
    try:
        ensure_build_dirs(root, names)
    except SafetyError as exc:
        host.err(str(exc))
        raise Exit(2) from None
    except OSError as exc:
        host.err(f"agent-codex: refusing cache directory: {exc}")
        raise Exit(2) from None


def prepare_flutter(host: CacheHost, flutter_bin: str) -> str:
    helper = host.lib("flutter-sdk.sh")
    if not os.path.isfile(helper):
        host.err("agent-codex: flutter-sdk.sh not found")
        raise Exit(2)
    script = 'source "$1"; flutter_sdk_prepare "$2" "$3" "agent-codex" || exit $?; printf "%s" "$FLUTTER_SDK_COPY"'
    result = host.run(["bash", "-c", script, "bash", helper, host.root or "", flutter_bin], stdout=CAPTURE)
    if result.code != 0:
        raise Exit(result.code)
    return result.text


def _go_modcache(host: CacheHost, go_bin: str) -> str:
    result = host.run([go_bin, "env", "GOMODCACHE"], stdout=CAPTURE, stderr=DEVNULL)
    return result.text.rstrip("\n") or os.path.join(host.env.get("HOME", ""), "go", "pkg", "mod")


def _pnpm_store(host: CacheHost, pnpm_bin: str, major: str) -> str:
    if int(major or 0) >= 11:
        return os.path.join(host.root or "", "build", "pnpm-store")
    result = host.run([pnpm_bin, "store", "path"], stdout=CAPTURE, stderr=DEVNULL)
    return result.text.rstrip("\n") or os.path.join(host.env.get("HOME", ""), ".local", "share", "pnpm", "store", "v10")


def _tool_args(host: CacheHost, flags: dict[str, bool], modcache: str, store: str, path_value: str) -> list[str]:
    """Build Codex shell_environment_policy.set overrides for active cache flags."""
    root = host.root or ""
    args = _setting("PATH", path_value)
    if flags["go"]:
        go_spec = go_env.build_go_env(
            modcache,
            "off",
            go_env.GoEnvOptions(
                gocache=os.path.join(root, "build", "go-cache"),
                gosumdb="off",
                gotoolchain="local",
            ),
        )
        for key, value in go_spec.set_vars.items():
            args += _setting(key, value)
    if flags["pnpm"]:
        args += _setting("npm_config_store_dir", store)
        args += ["-c", 'shell_environment_policy.set.npm_config_offline="true"']
        args += ["-c", 'shell_environment_policy.set.npm_config_package_import_method="copy"']
        args += ["-c", 'shell_environment_policy.set.npm_config_engine_strict="false"']
        args += _setting("npm_config_cache", os.path.join(root, "build", "pnpm-cache"))
        args += ["-c", 'shell_environment_policy.set.npm_config_verify_deps_before_run="false"']
    if flags["flutter"]:
        args += _setting("PUB_CACHE", os.path.join(root, "build", "pub-cache"))
        args += ["-c", 'shell_environment_policy.set.FLUTTER_SUPPRESS_ANALYTICS="true"']
        args += _setting("XDG_CONFIG_HOME", os.path.join(root, "build", "flutter-home"))
    if flags["npm"]:
        args += _setting("npm_config_cache", os.path.join(root, "build", "npm-cache"))
        args += ["-c", 'shell_environment_policy.set.npm_config_offline="true"']
        args += ["-c", 'shell_environment_policy.set.npm_config_audit="false"']
        args += ["-c", 'shell_environment_policy.set.npm_config_fund="false"']
        args += ["-c", 'shell_environment_policy.set.npm_config_update_notifier="false"']
        args += ["-c", 'shell_environment_policy.set.npm_config_engine_strict="false"']
    return args


def _warn_empty(host: CacheHost, flags: dict[str, bool], modcache: str, store: str, major: str) -> None:
    root = host.root or ""
    if flags["go"] and not os.path.isdir(modcache):
        host.err("agent-codex: Go cache missing; PM can run agent-kit warm go <dir>")
    if flags["pnpm"] and int(major or 0) >= 11 and dir_empty(store):
        host.err("agent-codex: pnpm store empty; PM can run agent-kit warm pnpm <dir>")
    if flags["pnpm"] and int(major or 0) < 11 and not os.path.isdir(store):
        host.err("agent-codex: pnpm cache missing; PM can run agent-kit warm pnpm <dir>")
    if flags["flutter"] and dir_empty(os.path.join(root, "build", "pub-cache")):
        host.err("agent-codex: Flutter pub cache empty; PM can run agent-kit warm flutter <dir>")
    if flags["npm"] and dir_empty(os.path.join(root, "build", "npm-cache")):
        host.err("agent-codex: npm cache empty; PM can run agent-kit warm npm <dir>")


def cache_args(host: CacheHost, sandbox: str, flags: dict[str, bool]) -> list[str]:
    if sandbox != "workspace-write":
        host.err("agent-codex: cache flags require --sandbox workspace-write")
        raise Exit(2)
    mise_result = host.run(["agent-kit", "config", "sandbox.mise_dir"], stdout=CAPTURE)
    if mise_result.code != 0:
        raise Exit(mise_result.code)
    mise_dir = mise_result.text.rstrip("\n")
    toolpick = host.lib("toolpick.sh")
    if not os.path.isfile(toolpick):
        host.err("agent-codex: toolpick.sh not found")
        raise Exit(2)
    target = os.path.join(host.root or "", mise_dir)
    tool_dirs: list[str] = []
    resolved = resolve_tools(host, toolpick, target, flags, tool_dirs)
    major = pnpm_major(host, resolved["pnpm"]) if flags["pnpm"] else ""
    build_cache_dirs(host, flags, major)
    flutter_copy = prepare_flutter(host, resolved["flutter"]) if flags["flutter"] else ""
    path_value = host.env.get("PATH", "")
    seen: list[str] = []
    for directory in tool_dirs:
        if directory not in seen:
            seen.append(directory)
            path_value = directory + os.pathsep + path_value
    if flags["flutter"]:
        path_value = os.path.join(flutter_copy, "bin") + os.pathsep + path_value
    modcache = _go_modcache(host, resolved["go"]) if flags["go"] else ""
    store = _pnpm_store(host, resolved["pnpm"], major) if flags["pnpm"] else ""
    _warn_empty(host, flags, modcache, store, major)
    return _tool_args(host, flags, modcache, store, path_value)
