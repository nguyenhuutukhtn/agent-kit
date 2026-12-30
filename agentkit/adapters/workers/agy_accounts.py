"""Account directories, per-account environment, quota/model selection for the agy adapter."""

from __future__ import annotations

import os
import re
import signal
from collections.abc import Callable, Sequence
from dataclasses import dataclass
from typing import Any, Protocol

from agentkit.adapters.workers import agy_args, agy_quota
from agentkit.adapters.workers.agy_args import AgyArgs
from agentkit.adapters.workers.base import Exit
from agentkit.adapters.workers.contract import Runner
from agentkit.ports.worker import CAPTURE, DEVNULL, INHERIT, ProcessResult

DEFAULT_ACCOUNT = "default"
QUOTA_CACHE_SECONDS = 600
ACCOUNT_RE = re.compile(r"[a-z0-9][a-z0-9-]{0,31}")
RESERVED = ("default", "auto", "all")


class ProcRunner(Runner, Protocol):
    def spawn(self, argv: Sequence[str], *, env: dict[str, str]) -> None: ...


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

    def env_pairs(self, account: str) -> list[str]:
        ssh = self.env.get("SSH_CONNECTION") or "127.0.0.1 0 127.0.0.1 22"
        return [
            "HOME=" + self.dir(account),
            "SSH_CONNECTION=" + ssh,
            "AGENT_RUNS_DIR=" + self.runs_dir,
            "AGENT_KIT_LIB=" + self.kit_lib,
            "GIT_CONFIG_GLOBAL=" + os.path.join(self.real_home, ".gitconfig"),
            "AGENT_REAL_HOME=" + self.real_home,
            "PATH=" + self.account_path(),
        ]

    def env_for(self, account: str) -> dict[str, str]:
        env = dict(self.env)
        if account == DEFAULT_ACCOUNT:
            for key in ("SSH_CONNECTION", "SSH_CLIENT", "SSH_TTY", "SSH_AUTH_SOCK"):
                env.pop(key, None)
            return env
        for pair in self.env_pairs(account):
            key, _, value = pair.partition("=")
            env[key] = value
        return env

    def worker_command(self, account: str, edit_only: bool, run_id: str) -> list[str]:
        ask = ["AGENT_KIT_ASK_ID=" + run_id] if edit_only else []
        if account == DEFAULT_ACCOUNT:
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
                *ask,
                "agy",
            ]
        return ["env", *self.env_pairs(account), *ask, "agy"]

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
