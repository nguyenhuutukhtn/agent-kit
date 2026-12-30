"""Account directories, per-account environment, quota/model selection for the agy adapter."""

from __future__ import annotations

import os
import re
import shutil
import signal
from collections.abc import Callable, Mapping, Sequence
from dataclasses import dataclass
from typing import Any, Protocol

from agentkit.adapters.workers import agy_args, agy_quota
from agentkit.adapters.workers.agy_args import AgyArgs
from agentkit.adapters.workers.base import Exit
from agentkit.adapters.workers.contract import Runner
from agentkit.ports.worker import CAPTURE, DEVNULL, INHERIT, ProcessResult
from agentkit.shared import go_env

DEFAULT_ACCOUNT = "default"
QUOTA_CACHE_SECONDS = 600
ACCOUNT_RE = re.compile(r"[a-z0-9][a-z0-9-]{0,31}")
RESERVED = ("default", "auto", "all")


class ProcRunner(Runner, Protocol):
    def spawn(self, argv: Sequence[str], *, env: dict[str, str]) -> None: ...


@dataclass(frozen=True)
class WorkerLaunch:
    """Parameters for building the agy worker argv prefix and environment."""

    account: str
    root: str
    options: AgyArgs
    jailed: bool = False


def _prepend_path(directory: str, path_value: str) -> str:
    """Prepend directory to a colon-separated PATH unless already first."""
    if not directory:
        return path_value
    parts = [item for item in path_value.split(os.pathsep) if item]
    if parts and parts[0] == directory:
        return path_value
    return directory + os.pathsep + path_value if path_value else directory


def _go_unset_args(spec: go_env.GoEnvSpec | None) -> list[str]:
    """Return ``-u <VAR>`` pairs for variables that must be unset before invoking agy."""
    if spec is None:
        return []
    result: list[str] = []
    for name in spec.unset_vars:
        result.extend(["-u", name])
    return result


def _go_set_args(spec: go_env.GoEnvSpec | None) -> list[str]:
    """Return ``VAR=VALUE`` pairs for Go variables set on the agy worker command."""
    if spec is None:
        return []
    return [f"{name}={value}" for name, value in spec.set_vars.items()]


class _WatchTimeoutError(Exception):
    pass


@dataclass
class AccountConfig:
    runner: Runner
    env: dict[str, str]
    real_home: str
    kit_lib: str
    clock: Any
    err: Callable[[str], None]


def resolve_account_min(o: AgyArgs, error: Callable[[str], None]) -> int:
    """Apply the registry pool floor to unset thresholds and validate the account-min value.

    Args:
        o: parsed agy arguments; min_quota and account-min fields are updated when not set.
        error: error printer.

    Returns:
        The effective account-min percentage.
    """
    if not o.account_min_set or not o.min_quota_set:
        floor = agy_quota.pool_floor(o.model)
        if floor is not None:
            if not o.account_min_set:
                o.account_min_raw = str(floor)
            if not o.min_quota_set:
                o.min_quota_raw = str(floor)
                o.min_quota = floor
    if not agy_args.ACCOUNT_MIN_RE.fullmatch(o.account_min_raw) or int(o.account_min_raw) > 100:
        error(f"agent-agy: invalid account-min: {o.account_min_raw}")
        raise Exit(2)
    return int(o.account_min_raw)


class Accounts:
    def __init__(self, cfg: AccountConfig) -> None:
        self.cfg = cfg
        self.runner = cfg.runner
        self.env = cfg.env
        self.real_home = cfg.real_home
        self.kit_lib = cfg.kit_lib
        self.runs_dir = cfg.env.get("AGENT_RUNS_DIR") or os.path.join(cfg.real_home, ".agent-runs")
        self.accounts_dir = cfg.env.get("AGENT_AGY_ACCOUNTS_DIR") or os.path.join(
            cfg.real_home, ".config/agent-kit/agy-accounts"
        )
        self._path: str | None = None

    def now(self) -> int:
        return int(self.cfg.clock.now())

    def dir(self, account: str) -> str:
        return os.path.join(self.accounts_dir, account)

    def ready(self, account: str) -> bool:
        if account == DEFAULT_ACCOUNT:
            return True
        base = os.path.join(self.dir(account), ".gemini/antigravity-cli")
        for name in ("antigravity-oauth-token", "antigravity-oauth-token-unified"):
            try:
                if os.path.getsize(os.path.join(base, name)) > 0:
                    return True
            except OSError:
                continue
        return False

    def names(self) -> list[str]:
        result = [DEFAULT_ACCOUNT]
        try:
            entries = sorted(os.listdir(self.accounts_dir))
        except OSError:
            return result
        for name in entries:
            if name in RESERVED:
                continue
            if ACCOUNT_RE.fullmatch(name) and os.path.isdir(os.path.join(self.accounts_dir, name)):
                result.append(name)
        return result

    def account_path(self) -> str:
        if self._path is None:
            raw = self.env.get("PATH", "")
            items: list[str] = []
            for item in raw.split(os.pathsep):
                if item == "~":
                    item = self.real_home
                elif item.startswith("~/"):
                    item = self.real_home + item[1:]
                item = item.replace("${HOME}", self.real_home).replace("$HOME", self.real_home)
                items.append(item)
            self._path = os.pathsep.join(items)
        return self._path

    def env_pairs(self, account: str, *, include_git_config: bool = True, prepend_path: str = "") -> list[str]:
        """Return ``KEY=VALUE`` environment pairs for an extra agy account.

        Args:
            account: Extra agy account name.
            include_git_config: True to pass host ``GIT_CONFIG_GLOBAL`` (omitted inside the jail).
            prepend_path: Optional binary directory placed ahead of ``PATH``.

        Returns:
            Ordered list of ``KEY=VALUE`` strings for ``env``.
        """
        ssh = self.env.get("SSH_CONNECTION") or "127.0.0.1 0 127.0.0.1 22"
        pairs = [
            "HOME=" + self.dir(account),
            "SSH_CONNECTION=" + ssh,
            "AGENT_RUNS_DIR=" + self.runs_dir,
            "AGENT_KIT_LIB=" + self.kit_lib,
        ]
        if include_git_config:
            pairs.append("GIT_CONFIG_GLOBAL=" + os.path.join(self.real_home, ".gitconfig"))
        pairs.extend(
            [
                "AGENT_REAL_HOME=" + self.real_home,
                "PATH=" + _prepend_path(prepend_path, self.account_path()),
            ]
        )
        return pairs

    def env_for(self, account: str) -> dict[str, str]:
        """Return the process environment dictionary for invoking ``agy`` under an account.

        Args:
            account: Selected agy account name.

        Returns:
            Environment mapping suitable for host-side quota, model, and login calls.
        """
        env = dict(self.env)
        if account == DEFAULT_ACCOUNT:
            for key in ("SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY", "SSH_AUTH_SOCK"):
                env.pop(key, None)
            return env
        for pair in self.env_pairs(account):
            key, _, value = pair.partition("=")
            env[key] = value
        return env

    def _resolve_go_binary(self, root: str) -> str:
        """Resolve the host Go executable via mise in sandbox.mise_dir or PATH."""
        mise_result = self.runner.run(["agent-kit", "config", "sandbox.mise_dir"], env=self.env, stdout=CAPTURE)
        mise_dir = mise_result.text.rstrip("\n") if mise_result.code == 0 else "."
        target = os.path.join(root, mise_dir or ".")
        host_env = dict(self.env)
        host_env["HOME"] = self.real_home
        script = 'cd "$1" 2>/dev/null && mise which go </dev/null 2>/dev/null || true'
        found = self.runner.run(["bash", "-c", script, "bash", target], env=host_env, stdout=CAPTURE, stderr=DEVNULL)
        binary = found.text.rstrip("\n")
        if not binary:
            binary = shutil.which("go", path=self.account_path()) or ""
        if not binary:
            self.cfg.err(f"agent-agy: go not found (PATH or mise in {target})")
            raise Exit(2)
        return binary

    def _read_host_go(self, go_binary: str) -> go_env.HostGoConfig:
        """Read host Go cache and private patterns through the adapter's runner."""
        host_env = dict(self.env)
        host_env["HOME"] = self.real_home

        def _run_go(argv: Sequence[str], env: Mapping[str, str], cwd: str | None) -> go_env.CommandOutput:
            del cwd
            result = self.runner.run(list(argv), env=dict(env), stdout=CAPTURE, stderr=DEVNULL)
            return result.code, result.text, ""

        return go_env.read_host_go_config(go_binary, host_env, runner=_run_go)

    def resolve_go_env(self, root: str, jailed: bool) -> tuple[go_env.GoEnvSpec, str]:
        """Build the Go environment and toolchain bin directory for ``agent-agy --go``.

        Args:
            root: Repository or workspace root directory.
            jailed: True when the run executes inside the Linux worker jail.

        Returns:
            Tuple of ``(GoEnvSpec, go_bin_dir)`` for the worker launch command.
        """
        go_binary = self._resolve_go_binary(root)
        host_config = self._read_host_go(go_binary)
        if jailed:
            spec = go_env.build_go_env(
                go_env.JAIL_GO_MOD_CACHE,
                go_env.file_proxy_url(go_env.JAIL_GO_MOD_CACHE),
                go_env.GoEnvOptions(gonosumdb=host_config.private_patterns),
            )
        else:
            spec = go_env.build_go_env(
                host_config.modcache,
                "off",
                go_env.GoEnvOptions(gosumdb="off", gotoolchain="local"),
            )
        return spec, os.path.dirname(go_binary)

    def worker_command_for(self, launch: WorkerLaunch) -> list[str]:
        """Assemble the ``env ... agy`` command prefix for a worker launch.

        Args:
            launch: Selected account, root, parsed options, and jail state.

        Returns:
            Command prefix ending with ``"agy"``.
        """
        go_spec: go_env.GoEnvSpec | None = None
        go_bin_dir = ""
        if launch.options.go and not launch.options.edit_only:
            go_spec, go_bin_dir = self.resolve_go_env(launch.root, launch.jailed)
        unset_args = _go_unset_args(go_spec)
        set_args = _go_set_args(go_spec)
        ask = ["AGENT_KIT_ASK_ID=" + launch.options.id] if launch.options.edit_only else []
        if launch.account == DEFAULT_ACCOUNT:
            path_args = ["PATH=" + _prepend_path(go_bin_dir, self.account_path())] if go_bin_dir else []
            return [
                "env",
                "-u",
                "SSH_CONNECTION",
                "-u",
                "SSH_CLIENT",
                "-u",
                "SSH_TTY",
                "-u",
                "SSH_AUTH_SOCK",
                *unset_args,
                *path_args,
                *set_args,
                *ask,
                "agy",
            ]
        pairs = self.env_pairs(launch.account, include_git_config=not launch.jailed, prepend_path=go_bin_dir)
        return ["env", *unset_args, *pairs, *set_args, *ask, "agy"]

    def worker_command(self, account: str, edit_only: bool, run_id: str) -> list[str]:
        """Assemble the default (unjailed, non-Go) ``env ... agy`` command prefix.

        Args:
            account: Selected agy account name.
            edit_only: True when running in edit-only MCP mode.
            run_id: Worker task/run ID.

        Returns:
            Command prefix ending with ``"agy"``.
        """
        return self.worker_command_for(
            WorkerLaunch(account=account, root="", options=AgyArgs(id=run_id, edit_only=edit_only))
        )

    def call(self, account: str, args: list[str]) -> ProcessResult:
        return self.runner.run(["agy", *args], env=self.env_for(account))

    def watched(self, account: str, args: list[str]) -> tuple[int, str]:
        raw_seconds = self.env.get("AGENT_AGY_QUOTA_SECONDS") or "30"
        seconds = 30
        if re.fullmatch(r"[0-9]{1,4}", raw_seconds) and int(raw_seconds) >= 1:
            seconds = int(raw_seconds)
        old = signal.signal(signal.SIGALRM, _raise_timeout)
        signal.setitimer(signal.ITIMER_REAL, float(seconds))
        try:
            result = self.runner.run(["agy", *args], env=self.env_for(account), stdout=CAPTURE, stderr=DEVNULL)
            return result.code, result.text
        except _WatchTimeoutError:
            return 124, ""
        finally:
            signal.setitimer(signal.ITIMER_REAL, 0)
            signal.signal(signal.SIGALRM, old)

    def quota_call(self, account: str, args: list[str], quiet: bool = True) -> tuple[int, str]:
        if account == DEFAULT_ACCOUNT:
            result = self.runner.run(
                ["agy", *args],
                env=self.env_for(account),
                stdout=CAPTURE,
                stderr=DEVNULL if quiet else INHERIT,
            )
            return result.code, result.text
        return self.watched(account, args)

    def quota_parse(self, account: str) -> tuple[int, str]:
        code, text = self.quota_call(account, ["-p", "/usage"], quiet=True)
        if code != 0:
            return 1, "? ?"
        formatted, ok = agy_quota.parse_usage(text.rstrip("\n"))
        return (0 if ok else 1), formatted

    def read_raw(self, account: str) -> tuple[int, str]:
        return self.quota_call(account, ["-p", "/usage"], quiet=True)

    def model_list(self, account: str, refresh: bool) -> tuple[bool, list[str], bool]:
        ttl_raw = self.env.get("AGENT_AGY_MODELS_TTL") or "86400"
        ttl = agy_quota.models_ttl(ttl_raw)
        cache = os.path.join(self.runs_dir, "agy-models", account + ".txt")
        now = self.now()
        if not refresh and os.path.isfile(cache):
            cached = agy_quota.read_model_cache(cache, now, ttl)
            if cached:
                return True, cached, False
        code, raw = self.watched(account, ["models"])
        if code != 0:
            return False, [], False
        slugs = agy_quota.parse_model_slugs(raw.rstrip("\n"))
        if not slugs:
            return False, [], True
        if not agy_quota.write_model_cache(cache, now, slugs):
            return False, slugs, True
        return True, slugs, True

    def model_offered(self, account: str, model: str) -> tuple[int, list[str]]:
        ok, slugs, live = self.model_list(account, False)
        if not ok:
            return 2, slugs
        if model in slugs:
            return 0, slugs
        if live:
            return 1, slugs
        ok, refreshed, _ = self.model_list(account, True)
        if ok:
            return (0 if model in refreshed else 1), refreshed
        return 2, refreshed

    def pick_account(
        self, model: str, pool: str, account_min: int, jail_available: bool, excluded: str
    ) -> tuple[int, str]:
        no_model_check = self.env.get("AGENT_AGY_NO_MODEL_CHECK") == "1"
        now = self.now()
        state = _PickState()
        state.model = model
        state.pool = pool
        state.minimum = account_min
        state.jail_available = jail_available
        state.no_model_check = no_model_check
        state.now = now
        for name in self.names():
            if f" {name} " in f" {excluded} ":
                continue
            self._consider_account(state, name)
        if not state.chosen:
            return self._pick_failed(state, model)
        if not state.best_confirmed:
            self.cfg.err(f"agent-agy: model list unavailable (account {state.chosen}); skipping model check")
        return 0, state.chosen

    def _consider_account(self, state: _PickState, name: str) -> None:
        if not self.ready(name):
            state.diag.append(f"{name}: not logged in (run agent-agy --account-add {name})")
            return
        state.ready_n += 1
        confirmed = 1
        if not state.no_model_check:
            code, _slugs = self.model_offered(name, state.model)
            if code == 1:
                state.not_offered_n += 1
                state.diag.append(f"{name}: model {state.model} not offered")
                return
            if code == 2:
                confirmed = 0
        raw, exhausted = self._cached_raw(name, state.now)
        if raw is None:
            state.diag.append(f"{name}: quota unavailable")
            return
        eval_out = agy_quota.quota_eval(raw, state.pool, state.minimum)
        eligible, reset, five, weekly, _low, five_display = eval_out.split("|", 5)
        if eligible == "1" and not exhausted:
            self._rank(state, name, confirmed, (reset, five))
        else:
            state.diag.append(f"{name}: {state.pool} weekly {weekly}% five-hour {five_display}")

    def _cached_raw(self, name: str, now: int) -> tuple[str | None, bool]:
        cache = os.path.join(self.runs_dir, "agy-quota", name + ".json")
        raw = ""
        exhausted = False
        cached = agy_quota.read_quota_cache(cache)
        if cached is not None and now - cached[0] < QUOTA_CACHE_SECONDS:
            raw, exhausted = cached[1], cached[2]
        if not raw:
            code, text = self.read_raw(name)
            raw = text.rstrip("\n") if code == 0 else ""
            if raw:
                agy_quota.write_quota_cache(cache, now, raw, False)
        if not raw:
            return None, False
        return raw, exhausted

    def _rank(self, state: _PickState, name: str, confirmed: int, metrics: tuple[str, str]) -> None:
        reset, five = metrics
        tier = _tier(name, confirmed, state.jail_available)
        if state.chosen == "" or _better(tier, reset, five, name, state):
            state.chosen = name
            state.best_tier = tier
            state.best_reset = reset
            state.best_five = five
            state.best_confirmed = confirmed

    def _pick_failed(self, state: _PickState, model: str) -> tuple[int, str]:
        if state.ready_n > 0 and state.not_offered_n == state.ready_n:
            self.cfg.err(f"agent-agy: model {model} not offered by any logged-in account")
            return 2, ""
        if state.diag:
            self.cfg.err("\n".join(state.diag))
        return 1, ""


class _PickState:
    def __init__(self) -> None:
        self.model = ""
        self.pool = ""
        self.minimum = 0
        self.jail_available = False
        self.no_model_check = False
        self.now = 0
        self.chosen = ""
        self.best_tier = 9
        self.best_reset = ""
        self.best_five = ""
        self.best_confirmed = 1
        self.ready_n = 0
        self.not_offered_n = 0
        self.diag: list[str] = []


def _tier(name: str, confirmed: int, jail_available: bool) -> int:
    if jail_available:
        if confirmed:
            return 0 if name != DEFAULT_ACCOUNT else 1
        return 2 if name != DEFAULT_ACCOUNT else 3
    return 0 if confirmed else 1


def _better(tier: int, reset: str, five: str, name: str, state: _PickState) -> bool:
    if tier != state.best_tier:
        return tier < state.best_tier
    if reset != state.best_reset:
        return reset < state.best_reset
    try:
        five_num = int(five)
        best_num = int(state.best_five)
    except ValueError:
        five_num = best_num = 0
    if five_num != best_num:
        return five_num > best_num
    return name < state.chosen


def _raise_timeout(_signum: int, _frame: object) -> None:
    raise _WatchTimeoutError()
