"""Shared Go offline/jail environment builder, credential env rules, and host Go cache warming."""

from __future__ import annotations

import fnmatch
import json
import os
import subprocess
import sys
from collections.abc import Callable, Mapping, Sequence
from dataclasses import dataclass
from typing import cast

JAIL_GO_MOD_CACHE = "/tmp/agent-kit-cache/go-mod"
PUBLIC_GO_PROXY = "https://proxy.golang.org"

CREDENTIAL_ENV_PATTERNS: tuple[str, ...] = (
    "*TOKEN*",
    "*SECRET*",
    "*PASSWORD*",
    "*_KEY",
    "SSH_AUTH_SOCK",
    "SSH_ASKPASS",
    "GIT_ASKPASS",
    "GH_*",
    "GITLAB_*",
)

# Exact environment variable names allowed to cross into the Linux worker jail (lib/jail.py).
# Any name matching CREDENTIAL_ENV_PATTERNS is still blocked even if listed here.
JAIL_ENV_ALLOWLIST: tuple[str, ...] = (
    "PATH",
    "HOME",
    "USER",
    "LOGNAME",
    "SHELL",
    "TERM",
    "COLORTERM",
    "LANG",
    "LC_ALL",
    "LC_CTYPE",
    "TZ",
    "NO_COLOR",
    "FORCE_COLOR",
    "XDG_CACHE_HOME",
    "XDG_CONFIG_HOME",
    "XDG_DATA_HOME",
    "XDG_STATE_HOME",
    "SSL_CERT_FILE",
    "SSL_CERT_DIR",
    "NODE_EXTRA_CA_CERTS",
    "HTTP_PROXY",
    "HTTPS_PROXY",
    "NO_PROXY",
    "http_proxy",
    "https_proxy",
    "no_proxy",
    "AGENT_RUNS_DIR",
    "AGENT_KIT_LIB",
    "AGENT_KIT_HOME",
    "AGENT_KIT_SHARE",
    "AGENT_KIT_PYTHON",
    "AGENT_KIT_NO_ADDENDUM",
    "AGENT_KIT_RELEASE",
    "AGENT_REAL_HOME",
    "AGENT_TASK_BASE",
    "AGENT_TASK_ID",
    "AGENT_TASK_REPO",
    "AGENT_TYPECHECK_REUSED",
    "AGENT_NOTIFY",
    "MISE_DATA_DIR",
    "MISE_STATE_DIR",
    "MISE_CACHE_DIR",
    "CODEX_HOME",
    "CLAUDE_CONFIG_DIR",
    "DEEPCODE_BASE_URL",
    "DEEPCODE_MODEL",
    "DEEPCODE_REASONING_EFFORT",
    "OPENCODE_DISABLE_MODELS_FETCH",
)


@dataclass(frozen=True)
class HostGoConfig:
    """Host Go module cache directory and private-module patterns from go env."""

    modcache: str
    private_patterns: str


@dataclass(frozen=True)
class GoEnvOptions:
    """Optional Go environment settings layered onto the shared Go environment."""

    gonosumdb: str | None = None
    gocache: str | None = None
    gosumdb: str | None = None
    gotoolchain: str | None = None


@dataclass(frozen=True)
class GoEnvSpec:
    """Go environment variables to set and unset for a worker or warm invocation."""

    set_vars: dict[str, str]
    unset_vars: tuple[str, ...] = ("GOPRIVATE",)


CommandOutput = tuple[int, str, str]
CommandRunner = Callable[[Sequence[str], Mapping[str, str], str | None], CommandOutput]


def is_credential_env(name: str) -> bool:
    """Return True when an environment variable name matches the credential denylist.

    Args:
        name: Environment variable name to inspect.

    Returns:
        True if the uppercased name matches any pattern in CREDENTIAL_ENV_PATTERNS.
    """
    upper = name.upper()
    return any(fnmatch.fnmatchcase(upper, pattern) for pattern in CREDENTIAL_ENV_PATTERNS)


def codex_shell_env_exclude() -> list[str]:
    """Build the Codex CLI -c flag that excludes credential-shaped env vars from its shell.

    Returns:
        Two-element argv list ``["-c", "shell_environment_policy.exclude=[...]"]``.
    """
    quoted = ",".join(f'"{pattern}"' for pattern in CREDENTIAL_ENV_PATTERNS)
    return ["-c", f"shell_environment_policy.exclude=[{quoted}]"]


def jail_go_mod_cache(env: Mapping[str, str] | None = None) -> str:
    """Return the host-side jail Go module cache directory matching lib/jail.py.

    Args:
        env: Process environment mapping; defaults to os.environ when omitted.

    Returns:
        Realpath to ``${XDG_CACHE_HOME:-~/.cache}/agent-kit-jail/go-mod``.
    """
    source = os.environ if env is None else env
    home = source.get("HOME") or os.path.expanduser("~")
    xdg_cache = source.get("XDG_CACHE_HOME") or os.path.join(home, ".cache")
    if xdg_cache == "~":
        xdg_cache = home
    elif xdg_cache.startswith("~/"):
        xdg_cache = os.path.join(home, xdg_cache[2:])
    return os.path.realpath(os.path.join(xdg_cache, "agent-kit-jail", "go-mod"))


def file_proxy_url(modcache_dir: str) -> str:
    """Return the Go file:// module proxy URL for a GOMODCACHE directory.

    Args:
        modcache_dir: Absolute path to a Go module cache directory.

    Returns:
        ``file://<modcache_dir>/cache/download`` URL string.
    """
    return "file://" + os.path.join(modcache_dir, "cache", "download")


def merge_private_patterns(*values: str) -> str:
    """Merge comma-separated Go module path patterns without duplicates.

    Args:
        *values: Raw GOPRIVATE or GONOSUMDB strings.

    Returns:
        Comma-separated deduplicated patterns in first-seen order.
    """
    seen: list[str] = []
    for raw in values:
        for item in raw.split(","):
            cleaned = item.strip()
            if cleaned and cleaned not in seen:
                seen.append(cleaned)
    return ",".join(seen)


def build_go_env(modcache: str, proxy: str, options: GoEnvOptions | None = None) -> GoEnvSpec:
    """Build the shared Go environment for Codex, agy, and host cache warming.

    Args:
        modcache: Target GOMODCACHE path.
        proxy: GOPROXY value (for example ``off``, ``file://...``, or ``file://...,https://...``).
        options: Optional GONOSUMDB, GOCACHE, GOSUMDB, and GOTOOLCHAIN settings.

    Returns:
        GoEnvSpec listing variables to set and variables to unset (always unsets GOPRIVATE).
    """
    chosen = options or GoEnvOptions()
    values: dict[str, str] = {
        "GOMODCACHE": modcache,
        "GOPROXY": proxy,
        "GONOPROXY": "",
        "GOFLAGS": "-mod=mod",
    }
    if chosen.gonosumdb is not None:
        values["GONOSUMDB"] = chosen.gonosumdb
    if chosen.gosumdb is not None:
        values["GOSUMDB"] = chosen.gosumdb
    if chosen.gotoolchain is not None:
        values["GOTOOLCHAIN"] = chosen.gotoolchain
    if chosen.gocache is not None:
        values["GOCACHE"] = chosen.gocache
    return GoEnvSpec(set_vars=values, unset_vars=("GOPRIVATE",))


def go_prompt_note(run_id: str, *, full_network: bool = False) -> str:
    """Return the shared offline Go instruction appended to worker prompts.

    Args:
        run_id: Worker task/run ID used in the agent-ask warm instruction.
        full_network: True when the worker's sandbox opted into full network access for Go.

    Returns:
        Single-line prompt instruction directing the worker to build offline and ask to warm.
    """
    note = "For Go, work offline: build as-is; tests may open local sockets (127.0.0.1) when the sandbox allows it"
    if full_network:
        note += " (this mode has full network access, still do not use it for dependencies)"
    return (
        note
        + f'. If a dependency is missing from the cache, run agent-ask {run_id} "warm go <dir relative to ROOT>" '
        + "and wait for the answer — never try the network."
    )


def _default_runner(argv: Sequence[str], env: Mapping[str, str], cwd: str | None) -> CommandOutput:
    """Execute a subprocess capturing UTF-8 stdout and stderr."""
    completed = subprocess.run(
        list(argv),
        cwd=cwd,
        env=dict(env),
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
    )
    return completed.returncode, completed.stdout, completed.stderr


def read_host_go_config(
    go_binary: str,
    env: Mapping[str, str],
    runner: CommandRunner | None = None,
) -> HostGoConfig:
    """Read host GOMODCACHE and private module patterns from ``go env``.

    Args:
        go_binary: Path to the host ``go`` executable.
        env: Host environment mapping (with real HOME).
        runner: Optional subprocess runner hook for unit tests.

    Returns:
        HostGoConfig with the resolved host module cache path and private patterns.
    """
    execute = runner or _default_runner
    home = env.get("HOME") or os.path.expanduser("~")
    modcache_code, modcache_out, _ = execute([go_binary, "env", "GOMODCACHE"], env, None)
    modcache = modcache_out.strip() if modcache_code == 0 else ""
    if not modcache:
        modcache = os.path.join(home, "go", "pkg", "mod")
    priv_code, priv_out, _ = execute([go_binary, "env", "GOPRIVATE"], env, None)
    sum_code, sum_out, _ = execute([go_binary, "env", "GONOSUMDB"], env, None)
    private_from_go = priv_out.strip() if priv_code == 0 else ""
    nosum_from_go = sum_out.strip() if sum_code == 0 else ""
    # Fall back to the host env when a stub go binary ignores GOPRIVATE/GONOSUMDB queries.
    if not private_from_go and not nosum_from_go:
        private_from_go = env.get("GOPRIVATE", "")
        nosum_from_go = env.get("GONOSUMDB", "")
    patterns = merge_private_patterns(private_from_go, nosum_from_go)
    return HostGoConfig(modcache=modcache, private_patterns=patterns)


def _ensure_jail_cache_dir(cache_dir: str) -> None:
    """Create the jail Go cache directory with 0o700 permissions, refusing symlinks."""
    parent = os.path.dirname(cache_dir)
    for directory in (parent, cache_dir):
        if os.path.islink(directory):
            raise OSError(f"refusing symlinked jail cache directory: {directory}")
        if os.path.exists(directory) and not os.path.isdir(directory):
            raise OSError(f"refusing non-directory jail cache path: {directory}")
    os.makedirs(cache_dir, mode=0o700, exist_ok=True)
    os.chmod(parent, 0o700)
    os.chmod(cache_dir, 0o700)


def _parse_download_errors(stdout_text: str) -> list[tuple[str, str]]:
    """Extract (module@version, error) pairs from concatenated ``go mod download -json`` output."""
    decoder = json.JSONDecoder()
    position = 0
    total = len(stdout_text)
    failures: list[tuple[str, str]] = []
    while position < total:
        while position < total and stdout_text[position].isspace():
            position += 1
        if position >= total:
            break
        try:
            entry, next_position = decoder.raw_decode(stdout_text, position)
        except json.JSONDecodeError:
            break
        position = next_position
        if not isinstance(entry, dict):
            continue
        typed_entry = cast("dict[str, object]", entry)
        error_text = typed_entry.get("Error")
        if isinstance(error_text, str) and error_text:
            raw_path = typed_entry.get("Path")
            raw_version = typed_entry.get("Version")
            module_path = raw_path if isinstance(raw_path, str) else ""
            version = raw_version if isinstance(raw_version, str) else ""
            label = f"{module_path}@{version}" if module_path and version else (module_path or "unknown")
            failures.append((label, error_text))
    return failures


def warm_go(
    target_dir: str,
    go_binary: str,
    env: Mapping[str, str] | None = None,
    runner: CommandRunner | None = None,
) -> tuple[int, str]:
    """Warm the jail Go module cache from the host module cache and public proxy.

    Args:
        target_dir: Go module directory containing ``go.mod``.
        go_binary: Host ``go`` executable path.
        env: Host environment mapping; defaults to os.environ.
        runner: Optional subprocess runner hook for unit tests.

    Returns:
        Tuple of ``(exit_code, diagnostic_text)`` where diagnostic_text is empty on success.
    """
    base_env = dict(os.environ if env is None else env)
    execute = runner or _default_runner
    jail_cache = jail_go_mod_cache(base_env)
    try:
        _ensure_jail_cache_dir(jail_cache)
    except OSError as error:
        return 2, f"agent-kit warm go: {error}"
    host_config = read_host_go_config(go_binary, base_env, execute)
    public_proxy = base_env.get("AGENT_KIT_GO_WARM_PUBLIC_PROXY") or PUBLIC_GO_PROXY
    proxy_chain = f"{file_proxy_url(host_config.modcache)},{public_proxy}"
    spec = build_go_env(
        modcache=jail_cache,
        proxy=proxy_chain,
        options=GoEnvOptions(gonosumdb=host_config.private_patterns),
    )
    warm_env = dict(base_env)
    for key in spec.unset_vars:
        warm_env.pop(key, None)
    warm_env.update(spec.set_vars)
    code, stdout_text, stderr_text = execute([go_binary, "mod", "download", "-json"], warm_env, target_dir)
    json_errors = _parse_download_errors(stdout_text)
    if code == 0 and not json_errors:
        return 0, ""
    lines: list[str] = []
    for module_ref, error_text in json_errors:
        lines.append(f"agent-kit warm go: missing {module_ref} from host cache ({host_config.modcache}): {error_text}")
    if not lines:
        cleaned = stderr_text.strip()
        if cleaned:
            lines.append(f"agent-kit warm go: {cleaned}")
        else:
            lines.append(f"agent-kit warm go: go mod download failed (exit {code})")
    return (code if code != 0 else 1), "\n".join(lines)


def main(argv: Sequence[str] | None = None) -> int:
    """CLI entry point for ``agent-kit warm go``.

    Args:
        argv: Arguments following the module name (expected: ``["warm", target_dir, go_binary]``).

    Returns:
        Process exit status (0 on success, non-zero on failure).
    """
    args = list(sys.argv[1:] if argv is None else argv)
    if len(args) != 3 or args[0] != "warm":
        sys.stderr.write("usage: python -m agentkit.shared.go_env warm <dir> <go-bin>\n")
        return 2
    target_dir, go_binary = args[1], args[2]
    sys.stdout.write(f"running in {target_dir}: {go_binary} mod download -json\n")
    code, diagnostic = warm_go(target_dir, go_binary)
    if diagnostic:
        sys.stderr.write(diagnostic + "\n")
    return code


if __name__ == "__main__":
    raise SystemExit(main())
