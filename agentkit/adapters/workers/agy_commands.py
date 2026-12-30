"""Pre-ID agy commands: --quota, --models and --account-add."""

from __future__ import annotations

import os
import shutil
from collections.abc import Callable
from contextlib import suppress
from dataclasses import dataclass

from agentkit.adapters.quota.core import quota_eligible
from agentkit.adapters.workers import agy_args
from agentkit.adapters.workers.agy_accounts import Accounts
from agentkit.adapters.workers.agy_args import USAGE
from agentkit.adapters.workers.base import Exit
from agentkit.adapters.workers.contract import Runner
from agentkit.ports.worker import CAPTURE, DEVNULL, INHERIT, STDOUT, ProcessResult

DEFAULT_ACCOUNT = "default"
ACCOUNT_RE = agy_args.ACCOUNT_RE


@dataclass
class CommandConfig:
    runner: Runner
    env: dict[str, str]
    accounts: Accounts
    say: Callable[[str], None]
    err: Callable[[str], None]


class Commands:
    def __init__(self, cfg: CommandConfig) -> None:
        self.cfg = cfg
        self.accounts = cfg.accounts

    def _run(self, argv: list[str], *, stdout: str = INHERIT, stderr: str = INHERIT) -> ProcessResult:
        return self.cfg.runner.run(argv, env=self.cfg.env, stdout=stdout, stderr=stderr)

    def check_repo_allowed(self) -> None:
        root_result = self._run(["agent-kit", "root"], stdout=CAPTURE, stderr=DEVNULL)
        if root_result.code != 0:
            return
        root = root_result.text.rstrip("\n")
        allowed = self._run(["agent-kit", "config", "agents.allowed"], stdout=CAPTURE)
        if allowed.code != 0 or "agy" not in allowed.text.split("\n"):
            self.cfg.err(f"agent-agy: not in agents.allowed for {root}")
            raise Exit(3)

    def models(self, rest: list[str]) -> int:
        account = DEFAULT_ACCOUNT
        if len(rest) == 2 and rest[0] == "--account" and rest[1]:
            account = rest[1]
        elif len(rest) != 0:
            self.cfg.err(USAGE)
            return 2
        self.check_repo_allowed()
        error = self._account_error(account, "no such account", need_dir=True)
        if error is not None:
            return error
        ok, slugs, _live = self.accounts.model_list(account, True)
        if ok:
            self.cfg.say("\n".join(slugs))
            return 0
        self.cfg.err(f"agent-agy: model list unavailable (account {account})")
        return 3

    def quota(self, rest: list[str]) -> int:
        account = DEFAULT_ACCOUNT
        if len(rest) == 2 and rest[0] == "--account" and rest[1]:
            account = rest[1]
        elif len(rest) != 0:
            self.cfg.err(USAGE)
            return 2
        self.check_repo_allowed()
        if account == "all":
            return self._quota_all()
        if account != DEFAULT_ACCOUNT and (
            not ACCOUNT_RE.fullmatch(account) or not os.path.isdir(self.accounts.dir(account))
        ):
            return 2
        error = self._account_error(account, "", need_dir=False)
        if error is not None:
            return error
        code, table = self.accounts.quota_call(account, ["-p", "/usage"], quiet=account != DEFAULT_ACCOUNT)
        if table:
            self.cfg.say(table.rstrip("\n"))
        if code != 0:
            self.cfg.err("agent-agy: could not read quota")
            return code
        return 0

    def _quota_all(self) -> int:
        status = 0
        for name in self.accounts.names():
            if not self.accounts.ready(name):
                self.cfg.say(f"== {name}: not logged in")
                status = 1
                continue
            code, table = self.accounts.quota_call(name, ["-p", "/usage"], quiet=True)
            if code == 0:
                self.cfg.say(f"== {name}\n{table.rstrip(chr(10))}")
            else:
                self.cfg.say(f"== {name}: quota unavailable")
                status = 1
        return status

    def account_add(self, rest: list[str]) -> int:
        name = rest[0] if len(rest) == 1 else ""
        if len(rest) != 1 or not ACCOUNT_RE.fullmatch(name):
            self.cfg.err("agent-agy: bad or missing account name")
            return 2
        if name in ("default", "auto", "all"):
            self.cfg.err(f"agent-agy: reserved account name: {name}")
            return 2
        with suppress(OSError):
            os.makedirs(self.accounts.accounts_dir, exist_ok=True)
        directory = self.accounts.dir(name)
        if os.path.islink(directory):
            self.cfg.err(f"agent-agy: account {name} is a symlink, refusing: {directory}")
            return 2
        if os.path.exists(directory):
            if self.accounts.ready(name):
                self.cfg.err(f"agent-agy: account {name} already logged in: {directory}")
                return 2
            self.cfg.err(f"agent-agy: account {name} has no token, logging in again")
        else:
            try:
                os.mkdir(directory, 0o700)
            except OSError:
                return 1
        status = self.accounts.call(name, []).code
        if not self.accounts.ready(name):
            if self._remove_dir(directory):
                self.cfg.err(f"agent-agy: login for {name} did not finish; removed {directory}")
            else:
                self.cfg.err(f"agent-agy: login for {name} did not finish; could not remove {directory}")
            return status if status != 0 else 1
        self.cfg.say(directory)
        return status

    def jail_probe(self, edit_only: bool, role: str) -> bool:
        if edit_only or (role and role != "coding"):
            return False
        if self.cfg.env.get("AGENT_KIT_JAIL") == "off":
            reason, status = "disabled by configuration", 1
        else:
            result = self._run(["agent-run", "--jail-probe"], stdout=CAPTURE, stderr=STDOUT)
            status = result.code
            reason = result.text.rstrip("\n").replace("\n", " ")
        if status == 2:
            self.cfg.err(f"agent-agy: {reason}")
            raise Exit(2)
        if status == 0:
            return True
        if reason != "disabled by configuration":
            self.cfg.err(f"agent-agy: jail unavailable ({reason})")
        return False

    def check_model(self, account: str, model: str, account_auto: bool) -> None:
        if account_auto or self.cfg.env.get("AGENT_AGY_NO_MODEL_CHECK") == "1":
            return
        code, slugs = self.accounts.model_offered(account, model)
        if code == 2:
            self.cfg.err(f"agent-agy: model list unavailable (account {account}); skipping model check")
        elif code == 1:
            self.cfg.err(
                f"agent-agy: model {model} not offered by agy (account {account}); accepted: {' '.join(slugs)}"
            )
            raise Exit(2)

    def check_claude(self, account: str, model: str, min_quota: int) -> None:
        """Refuse a Claude model when either Claude quota window is unusable.

        Args:
            account: selected agy account.
            model: model id requested.
            min_quota: minimum percentage from the pool floor or explicit flag.

        Raises:
            Exit: code 4 when the Claude pool is low or unreadable.
        """
        if not model.startswith("claude-"):
            return
        if self.accounts.ready(account):
            _code, quota_res = self.accounts.quota_parse(account)
        else:
            quota_res = "? ?"
        parts = quota_res.split()
        weekly = parts[0] if len(parts) > 0 and parts[0] else "?"
        five = parts[1] if len(parts) > 1 and parts[1] else "?"
        display = parts[2] if len(parts) > 2 and parts[2] else "n/a"
        low = weekly == "?" or five == "?"
        if not low:
            low = not quota_eligible([int(weekly), int(five)], min_quota)
        if low:
            self.cfg.err(
                f"agent-agy: Claude pool low (weekly={weekly}% five-hour={display}, min={min_quota}%): use real Claude"
            )
            raise Exit(4)
        self.cfg.err(f"agent-agy: Claude pool ok (weekly={weekly}% five-hour={display})")

    def _account_error(self, account: str, label: str, *, need_dir: bool) -> int | None:
        if account == DEFAULT_ACCOUNT:
            return None
        if need_dir and not ACCOUNT_RE.fullmatch(account):
            self.cfg.err(f"agent-agy: {label}: {account}")
            return 2
        if need_dir and not os.path.isdir(self.accounts.dir(account)):
            self.cfg.err(f"agent-agy: {label}: {account}")
            return 2
        if not self.accounts.ready(account):
            self.cfg.err(f"agent-agy: account {account} not logged in (run agent-agy --account-add {account})")
            return 2
        return None

    @staticmethod
    def _remove_dir(directory: str) -> bool:
        try:
            if os.path.islink(directory):
                os.unlink(directory)
            else:
                shutil.rmtree(directory)
            return True
        except FileNotFoundError:
            return True
        except OSError:
            return False
