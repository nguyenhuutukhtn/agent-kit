"""Antigravity CLI adapter: accounts, quota gate, stream-json verdicts, auto-resume and ask MCP.

What only agy has: pre-ID commands (--quota, --models, --account-add), extra account directories and rotation,
model/quota caches, the jail probe and per-account jail home, Claude pool gates, the headless stream-json parser
with denial redaction and auto-resume/switch, the ask MCP edit-only mode, and the agy usage line/ledger. The shared
worker base supplies the typed ports and helpers.
"""

from __future__ import annotations

import contextlib
import os
import re
import shutil
import signal
import sys
import tempfile
from collections.abc import Callable
from typing import Any, cast

from agentkit.adapters.workers import agy_args, agy_mcp, agy_prompt, agy_quota, agy_record, agy_state, base
from agentkit.adapters.workers.agy_accounts import AccountConfig, Accounts, ProcRunner
from agentkit.adapters.workers.agy_args import USAGE, AgyArgs
from agentkit.adapters.workers.agy_commands import CommandConfig, Commands
from agentkit.adapters.workers.base import Context, Exit, Row
from agentkit.adapters.workers.typed import TypedWorker
from agentkit.ports.worker import CAPTURE, DEVNULL, INHERIT, ProcessResult

LABEL = "agent-agy"
DEFAULT_ACCOUNT = "default"
QUOTA_CACHE_SECONDS = 600
ACCOUNT_RE = agy_args.ACCOUNT_RE
UUID_RE = agy_args.UUID_RE


def _text(data: bytes) -> str:
    return data.decode("utf-8", "surrogateescape")


class _SignalExit(BaseException):
    def __init__(self, code: int) -> None:
        super().__init__(code)
        self.code = code


class AgyProvider(TypedWorker):
    label = LABEL

    def __init__(self, ctx: Context, row: Row) -> None:
        super().__init__(ctx, row)
        self.ctx = self._context
        self.out = self._out
        self.err_stream = self._err
        self._proc = cast("ProcRunner", self._runner)
        self._say_fn = cast("Callable[[str], None]", base.WorkerProvider.__dict__["say"].__get__(self))
        self._err_fn = cast("Callable[[str], None]", base.WorkerProvider.__dict__["err"].__get__(self))
        self._lib_fn = cast("Callable[[str], str]", base.WorkerProvider.__dict__["lib"].__get__(self))
        self.real_home = self.env.get("HOME", "")
        self.kit_lib = self._kit_lib()
        self.accounts = Accounts(
            AccountConfig(
                runner=self._proc,
                env=self.env,
                real_home=self.real_home,
                kit_lib=self.kit_lib,
                clock=self._context.clock,
                err=self.err,
            )
        )
        self.commands = Commands(
            CommandConfig(
                runner=self._proc,
                env=self.env,
                accounts=self.accounts,
                say=self.say,
                err=self.err,
            )
        )
        self.account = DEFAULT_ACCOUNT
        self.account_mode = ""
        self.account_min = 30
        self.account_auto = False
        self.pool = "gemini"
        self.jail_available = False
        self.jail_active = False
        self.jail_allow_noted = False
        self.jail_default_noted = False
        self.settings = ""
        self.settings_ready = False
        self.task_brief = False
        self.cfg_allow = ""
        self.run_id = ""
        self.cleanup_armed = False
        self.write_ledger = False
        self.usage_line = ""
        self.markers = agy_state.Markers()
        self.private_dir = ""
        self.minutes_initial = 20
        self.resumes_used = 0
        self.start_time = 0
        self._old_term: object = None
        self._old_int: object = None

    def say(self, text: str) -> None:
        self._say_fn(text)

    def err(self, text: str) -> None:
        self._err_fn(text)

    def lib(self, name: str) -> str:
        return self._lib_fn(name)

    def runs_dir(self) -> str:
        return self.env.get("AGENT_RUNS_DIR") or os.path.join(self.env.get("HOME", ""), ".agent-runs")

    def _kit_lib(self) -> str:
        candidate = os.path.join(self._context.script_root, "lib")
        if os.path.isfile(os.path.join(candidate, "models.py")):
            return candidate
        return self.env.get("AGENT_KIT_LIB") or os.path.join(self.real_home, ".local/share/agent-kit/lib")

    def _run(
        self,
        argv: list[str],
        *,
        env: dict[str, str] | None = None,
        stdin: bytes | None = None,
        stdout: str = INHERIT,
        stderr: str = INHERIT,
    ) -> ProcessResult:
        return self._proc.run(argv, env=self.env if env is None else env, stdin=stdin, stdout=stdout, stderr=stderr)

    def _py(
        self, name: str, *args: str, env: dict[str, str] | None = None, stdout: str = INHERIT, stderr: str = INHERIT
    ) -> ProcessResult:
        return self._run([sys.executable, self.lib(name), *args], env=env, stdout=stdout, stderr=stderr)

    def _now(self) -> int:
        return int(self._context.clock.now())

    def _stamp(self) -> str:
        return self._context.clock.stamp()

    # ---- entry point and pre-ID commands ----
    def main(self, args: list[str]) -> int:
        try:
            return self._main(list(args))
        except Exit as stop:
            return stop.code

    def _main(self, args: list[str]) -> int:
        if any(arg in ("-h", "--help") for arg in args):
            self.say(USAGE)
            return 0
        if not args:
            self.err(USAGE)
            return 1
        if args[0] == "--models":
            return self.commands.models(args[1:])
        if args[0] == "--quota":
            return self.commands.quota(args[1:])
        if args[0] == "--account-add":
            return self.commands.account_add(args[1:])
        return self._run_worker(args)

    # ---- normal worker flow ----
    def parse_worker_args(self, args: list[str]) -> AgyArgs:
        return agy_args.parse_args(args, self.err)

    def _run_worker(self, args: list[str]) -> int:
        o = self.parse_worker_args(args)
        agy_args.validate_pre_root(o, self.err)
        self.run_id = o.id
        self.minutes_initial = o.minutes
        self._resolve_root_gate()
        self._apply_policies(o)
        self.jail_available = self.commands.jail_probe(o.edit_only, o.role)
        self._select_account(o)
        self.commands.check_model(self.account, o.model, self.account_auto)
        self.commands.check_claude(self.account, o.model, o.min_quota)
        self._prepare_private(o)
        self.cleanup_armed = True
        self._install_signals()
        final = 1
        try:
            try:
                final = self._run_loop(o)
                return final
            except Exit as stop:
                final = cast(int, stop.code)
                raise
            except _SignalExit as stop:
                final = stop.code
                return final
        finally:
            try:
                self._cleanup(final)
            finally:
                self._restore_signals()

    def _resolve_root_gate(self) -> None:
        result = self._run(["agent-kit", "root"], stdout=CAPTURE)
        if result.code != 0:
            raise Exit(result.code)
        self.root = _text(result.stdout).rstrip("\n")
        self.logs = self._context.logs_factory(self.root, self.lib("safefile.py"))
        self.store = self._context.store_factory(self.runs_dir())
        allowed = self._run(["agent-kit", "config", "agents.allowed"], stdout=CAPTURE)
        if allowed.code != 0:
            raise Exit(2)
        if "agy" not in _text(allowed.stdout).split("\n"):
            self.err(f"agent-agy: not in agents.allowed for {self.root}")
            raise Exit(3)

    def _apply_policies(self, o: AgyArgs) -> None:
        self._resume_allow(o)
        if o.preset and o.preset != "worktree":
            self.err(f"agent-agy: invalid preset: {o.preset}")
            raise Exit(2)
        if o.preset == "worktree":
            o.extra_allow.extend(agy_prompt.PRESET_ALLOW)
        if o.pnpm:
            o.extra_allow.extend(agy_prompt.PNPM_ALLOW)
        briefs = self._config_value("pm.briefs_dir")
        self.task_brief = os.path.isfile(briefs + "/" + o.id + ".md")
        if self.task_brief:
            o.extra_allow.append(f"agent-brief verify {o.id}")
        self.cfg_allow = self._config_value("agy.allow")
        for rule in self.cfg_allow.splitlines():
            if rule:
                o.extra_allow.append(rule)
        if o.resume:
            self._resume_record(o)

    def _config_value(self, key: str) -> str:
        result = self._run(["agent-kit", "config", key], stdout=CAPTURE)
        if result.code != 0:
            raise Exit(2)
        return _text(result.stdout).rstrip("\n")

    def _record_dict(self, run_id: str) -> tuple[dict[str, Any], bool]:
        return agy_record.load_record(self.store, self._run_path(run_id), run_id)

    def _resume_allow(self, o: AgyArgs) -> None:
        if not o.resume:
            return
        record, present = self._record_dict(o.id)
        cwd = record.get("cwd")
        valid = present and (
            not cwd or (isinstance(cwd, str) and os.path.realpath(cwd) == os.path.realpath(self.root or ""))
        )
        if not valid:
            return
        if not o.pnpm_set:
            o.pnpm = record.get("pnpm") is True
        if not o.preset_set:
            preset = record.get("preset")
            o.preset = preset if isinstance(preset, str) and preset == "worktree" else ""

    def _resume_record(self, o: AgyArgs) -> None:
        record, present = self._record_dict(o.id)
        recorded = "default"
        if present:
            cwd = record.get("cwd")
            valid = not cwd or (isinstance(cwd, str) and os.path.realpath(cwd) == os.path.realpath(self.root or ""))
            if valid:
                account = record.get("account")
                if isinstance(account, str) and account:
                    recorded = account
        if o.account_mode and o.account_mode != "auto" and o.account_mode != recorded:
            self.err(f"agent-agy: account {o.account_mode} differs from recorded run account {recorded}")
            raise Exit(2)
        if present:
            cwd = record.get("cwd")
            valid = not cwd or (isinstance(cwd, str) and os.path.realpath(cwd) == os.path.realpath(self.root or ""))
            if valid and record.get("edit_only") is True:
                o.edit_only = True
        self.account = recorded
        if not self.accounts.ready(recorded):
            self.err(f"agent-agy: account {recorded} not logged in (run agent-agy --account-add {recorded})")
            raise Exit(2)
        if o.resume == "last":
            self._resolve_last(o, record, present)
        self._carry(o)

    def _resolve_last(self, o: AgyArgs, record: dict[str, Any], present: bool) -> None:
        if present and isinstance(record.get("status"), str):
            status = cast(str, record["status"])
            if status.startswith("asked, no answer:"):
                self.err("agent-agy: previous run asked, no answer: " + status[len("asked, no answer:") :].strip())
            elif status.startswith("blocked:"):
                self.err("agent-agy: previous run denied: " + status[len("blocked:") :].strip())
        data = self.logs.read(o.id + ".log", quiet=True) if self.logs is not None else None
        o.resume = agy_state.last_conversation_id(data.decode("utf-8", "replace") if data is not None else "")
        if o.resume:
            return
        reason = "no run record"
        if present:
            status_value = record.get("status", "unknown")
            sub_status = record.get("sub_status")
            if status_value == "running" and sub_status:
                status_value, sub_status = sub_status, None
            reason = "run status: " + str(status_value)
            if sub_status:
                reason += "; " + str(sub_status)
            reason += "; agy did not report a conversation id; start a fresh run"
        self.err(f"agent-agy: no conversation recorded for {o.id} ({reason})")
        raise Exit(2)

    def _carry(self, o: AgyArgs) -> None:
        record, _present = self._record_dict(o.id)
        cwd = record.get("cwd")
        if isinstance(cwd, str) and cwd and os.path.realpath(cwd) != os.path.realpath(self.root or ""):
            self.err(f"agent-agy: ignoring registry of {o.id} from another repo ({cwd})")
            record = {}
        carried_model = agy_record.record_text(record, "model")
        carried_effort = agy_record.record_text(record, "effort")
        carried_cap = agy_record.record_text(record, "capMinutes")
        if not o.model_set and carried_model:
            if carried_model.startswith("claude-"):
                if agy_args.CLAUDE_RE.fullmatch(carried_model):
                    if not o.allow_claude:
                        self.err(
                            f"agent-agy: previous run used {carried_model}; pass --allow-claude "
                            "(or --model) to resume it"
                        )
                        raise Exit(2)
                    o.model = carried_model
            elif agy_args.MODEL_RE.fullmatch(carried_model):
                o.model = carried_model
        if not o.effort_set and carried_effort and f" {carried_effort} " in agy_args.CARRY_EFFORTS:
            o.effort = carried_effort
        if not o.minutes_set and agy_args.MINUTES_RE.fullmatch(carried_cap) and int(carried_cap) > 0:
            o.minutes = int(carried_cap)

    def _select_account(self, o: AgyArgs) -> None:
        if not o.account_mode:
            o.account_mode = "default" if self.accounts.names() == [DEFAULT_ACCOUNT] else "auto"
        if not agy_args.ACCOUNT_MIN_RE.fullmatch(o.account_min_raw) or int(o.account_min_raw) > 100:
            self.err(f"agent-agy: invalid account-min: {o.account_min_raw}")
            raise Exit(2)
        o.account_min = int(o.account_min_raw)
        self.account_min = o.account_min
        mode = o.account_mode
        if mode not in ("auto", "default"):
            if not ACCOUNT_RE.fullmatch(mode) or not os.path.isdir(self.accounts.dir(mode)):
                self.err(f"agent-agy: no such account: {mode}")
                raise Exit(2)
            self.account = mode
            if not self.accounts.ready(self.account):
                self.err(
                    f"agent-agy: account {self.account} not logged in (run agent-agy --account-add {self.account})"
                )
                raise Exit(2)
        elif mode == "auto" and not o.resume:
            self.account_auto = True
            self.pool = agy_quota.model_pool(o.model)
            try:
                os.makedirs(os.path.join(self.accounts.runs_dir, "agy-quota"), exist_ok=True)
            except OSError:
                raise Exit(1) from None
            code, chosen = self.accounts.pick_account(o.model, self.pool, o.account_min, self.jail_available, "")
            if code != 0:
                raise Exit(2 if code == 2 else 4)
            self.account = chosen
            self.err(f"agent-agy: account {chosen}")

    def _prepare_private(self, o: AgyArgs) -> None:
        tmp = os.path.join(self.accounts.runs_dir, "tmp")
        try:
            os.makedirs(tmp, exist_ok=True)
            self.private_dir = tempfile.mkdtemp(prefix=f"agent-agy.{o.id}.", dir=tmp)
            os.chmod(self.private_dir, 0o700)
        except OSError:
            raise Exit(1) from None
        if o.resume:
            self._py("safefile.py", "--root", self.root or "", "remove", o.id + ".ask", stderr=DEVNULL)
        if o.edit_only:
            self._edit_only_precheck(o)

    def _edit_only_precheck(self, o: AgyArgs) -> None:
        self.settings = agy_prompt.EDIT_SETTINGS
        for value in o.user_allow:
            if agy_prompt.unsafe(value):
                self.err("agent-agy: unsafe --allow value")
                raise Exit(2)
        if o.user_allow_set or o.pnpm or self.cfg_allow:
            self.err("agent-agy: edit-only ignores --allow, agy.allow, and --pnpm")

    def _install_signals(self) -> None:
        def on_term(_signum: int, _frame: object) -> None:
            raise _SignalExit(143)

        def on_int(_signum: int, _frame: object) -> None:
            raise _SignalExit(130)

        self._old_term = signal.signal(signal.SIGTERM, on_term)
        self._old_int = signal.signal(signal.SIGINT, on_int)

    def _restore_signals(self) -> None:
        if self._old_term is not None:
            signal.signal(signal.SIGTERM, cast("Any", self._old_term))
            self._old_term = None
        if self._old_int is not None:
            signal.signal(signal.SIGINT, cast("Any", self._old_int))
            self._old_int = None

    def _run_loop(self, o: AgyArgs) -> int:
        self.start_time = self._now()
        ls = agy_state.LoopState(
            current_prompt=o.prompt, current_conversation=o.resume, current_min=o.minutes, is_resume=bool(o.resume)
        )
        while True:
            status = self._launch_once(o, ls)
            if status == 75:
                if ls.resumes_used == 0:
                    raise Exit(75)
                ls.status = ls.run_status
                break
            ls.status = status
            ls.run_status = status
            if ls.resumes_used > 0:
                self.markers = agy_state.Markers()
            result = self._parse_publish(o, ls)
            ls.has_result = result.found_result
            if self._auto_resume(o, ls):
                continue
            if self._maybe_switch(o, ls):
                continue
            break
        return self._finalize(o, ls)

    def _launch_once(self, o: AgyArgs, ls: agy_state.LoopState) -> int:
        self._activate_jail(o)
        self._ensure_settings(o)
        agy_list = self._build_agy_args(o, ls)
        run_args = self._build_agent_run_args(o, ls, agy_list)
        status = self._run(["agent-run", *run_args], env=self._agent_run_env(o)).code
        self._update_record_extras(o)
        with contextlib.suppress(OSError):
            os.unlink(os.path.join(self.accounts.runs_dir, "agy-quota", self.account + ".json"))
        return status

    def _ensure_settings(self, o: AgyArgs) -> None:
        if not o.edit_only and not self.jail_active and not self.settings_ready:
            self._make_settings(o)
            self.settings_ready = True

    def _build_agy_args(self, o: AgyArgs, ls: agy_state.LoopState) -> list[str]:
        prompt = ls.current_prompt
        if not ls.current_conversation:
            addendum = self._registry_addendum(o)
            if addendum:
                prompt += "\n\n" + addendum
        footer_text = "" if o.edit_only else agy_prompt.footer(o.id, self.task_brief)
        preamble = agy_prompt.PREAMBLE_EDIT if o.edit_only else agy_prompt.PREAMBLE_NORMAL
        args = ["-p", preamble + "\n\n" + prompt + footer_text, "--model", o.model]
        if o.edit_only:
            self._setup_mcp(o)
            args.extend(["--agent", "agent-kit-edit-only"])
        if o.effort:
            args.extend(["--effort", o.effort])
        args.extend(
            [
                "--mode",
                "accept-edits",
                "--output-format",
                "stream-json",
                "--print-timeout",
                f"{ls.current_min}m",
            ]
        )
        if self.jail_active:
            args.append("--dangerously-skip-permissions")
        else:
            args.extend(["--settings", self.settings])
        if ls.current_conversation:
            args.extend(["--conversation", ls.current_conversation])
        return args

    def _build_agent_run_args(self, o: AgyArgs, ls: agy_state.LoopState, agy_list: list[str]) -> list[str]:
        args = [o.id]
        if ls.is_resume:
            args.append("--append")
        if o.role:
            args.extend(["--role", o.role])
        args.extend(["--minutes", str(ls.current_min), "--model", o.model, "--launcher", LABEL])
        if o.effort:
            args.extend(["--effort", o.effort])
        if self.jail_active:
            args.append("--jail")
        args.extend(["--", *self.accounts.worker_command(self.account, o.edit_only, o.id), *agy_list])
        return args

    def _agent_run_env(self, o: AgyArgs) -> dict[str, str]:
        """Build the agent-run environment with holder, verdict and record extras."""
        extra = base.record_extra(
            self.env,
            {"account": self.account, "edit_only": o.edit_only, "pnpm": o.pnpm, "preset": o.preset},
        )
        env = dict(self.env)
        env.update(
            {
                "AGENT_RUN_RECORD_EXTRA": extra,
                "AGENT_RUN_HOLDER": str(self._context.pid),
                "AGENT_RUN_WRAPPER_VERDICT": "1",
                "AGENT_RUN_AGENT": "agy",
            }
        )
        env.pop("AGENT_KIT_JAIL_AGY_HOME", None)
        if self.jail_active:
            env["AGENT_KIT_JAIL"] = "require"
            env["AGENT_KIT_JAIL_AGY_HOME"] = self.accounts.dir(self.account)
        return env

    def _activate_jail(self, o: AgyArgs) -> None:
        self.jail_active = False
        if not self.jail_available:
            return
        if self.account == DEFAULT_ACCOUNT:
            if not self.jail_default_noted:
                self.err("agent-agy: account default uses the OS keyring")
                self.jail_default_noted = True
            return
        self.jail_active = True
        if o.user_allow_set and not self.jail_allow_noted:
            self.err("agent-agy: --allow ignored inside the jail")
            self.jail_allow_noted = True

    def _make_settings(self, o: AgyArgs) -> None:
        for warning in agy_prompt.combined_warnings(o.user_allow):
            self.err(warning)
        for value in o.extra_allow:
            if agy_prompt.unsafe(value):
                self.err("agent-agy: unsafe --allow value")
                raise Exit(2)
        self.settings = agy_prompt.settings_json(o.extra_allow)

    def _setup_mcp(self, o: AgyArgs) -> None:
        home = self.real_home if self.account == DEFAULT_ACCOUNT else self.accounts.dir(self.account)
        code = agy_mcp.setup(self._proc, self.env, self.lib("agy_ask_mcp.py"), home)
        if code != 0:
            raise Exit(2)

    def _registry_addendum(self, o: AgyArgs) -> str:
        if self.env.get("AGENT_KIT_NO_ADDENDUM") == "1":
            return ""
        model_env = dict(self.env)
        model_env["HOME"] = self.real_home
        result = self._run(
            [
                sys.executable,
                os.path.join(self.kit_lib, "models.py"),
                "addendum",
                "--tool",
                "agy",
                "--model",
                o.model,
                "--role",
                o.role,
            ],
            env=model_env,
            stdout=CAPTURE,
            stderr=CAPTURE,
        )
        err_text = _text(result.stderr)
        first_line = err_text.split("\n", 1)[0] if err_text else "registry helper failed"
        if result.code != 0:
            self.err(f"agent-agy: registry addendum skipped: {first_line}")
            return ""
        out_text = _text(result.stdout)
        if out_text.endswith("\n"):
            out_text = out_text[:-1]
        if not out_text:
            return ""
        name = err_text.split("\n", 1)[0] if err_text else ""
        display = name[len("addendum: ") :] if name.startswith("addendum: ") else name
        self.err(f"agent-agy: addendum {display} ({len(out_text)} chars)")
        return out_text

    def _parse_publish(self, o: AgyArgs, ls: agy_state.LoopState) -> agy_state.ParseResult:
        question = self._fresh_question(o.id)
        raw = self.logs.read(o.id + ".log", quiet=True) if self.logs is not None else None
        redact_dir = os.path.dirname(self.lib("redact.py"))
        result = agy_state.parse_log(
            agy_state.ParseInput(raw or b"", o.model, o.id, redact_dir, question, list(ls.totals))
        )
        ls.totals = result.totals
        last_line = result.out.rstrip("\n").split("\n")[-1] if result.out else ""
        if last_line.startswith("usage:"):
            self.usage_line = last_line
        if self.logs is None or not self.logs.write(o.id + ".out", result.out.encode("utf-8")):
            self.err(f"agent-agy: refusing to publish {o.id}.out")
            raise Exit(3)
        self.markers = agy_state.Markers(
            blocked=result.blocked,
            detail=result.detail,
            asked=result.asked,
            cid=result.cid,
            interrupted=result.interrupted,
        )
        return result

    def _fresh_question(self, run_id: str) -> str:
        mtime = self._py(
            "safefile.py", "--root", self.root or "", "mtime", run_id + ".ask", stdout=CAPTURE, stderr=DEVNULL
        )
        if mtime.code != 0:
            return ""
        text = _text(mtime.stdout).strip()
        if not re.fullmatch(r"[0-9]+", text) or int(text) // 1_000_000_000 < self.start_time:
            return ""
        ask = self.logs.read(run_id + ".ask", quiet=True) if self.logs is not None else None
        if ask is None:
            return ""
        return ask.decode("utf-8", "replace").strip()

    def _auto_resume(self, o: AgyArgs, ls: agy_state.LoopState) -> bool:
        if self.markers.asked is not None or ls.run_status in (124, 75):
            return False
        if ls.resumes_used >= o.auto_resume:
            return False
        reason = self._resume_reason(ls)
        if reason is None:
            return False
        kind, detail, rem_min = reason
        ls.resumes_used += 1
        self.resumes_used = ls.resumes_used
        if kind == "blocked":
            ls.prev_detail = detail
            self._append_pm(f"worker blocked: {detail} (auto-resume {ls.resumes_used}/{o.auto_resume})")
            ls.current_conversation = self.markers.cid or ""
            if o.edit_only:
                ls.current_prompt = (
                    f"Your last action was denied by policy: {detail}. Continue with file tools; "
                    "ask the PM with ask_pm if needed."
                )
            else:
                ls.current_prompt = (
                    f"Your last action was denied by policy: {detail}. Do not run it again or rephrase it. Use file "
                    "tools (read_file, grep, edit) to continue the task from where you stopped; if you need an "
                    "answer, run "
                    f'agent-ask {o.id} --no-wait "<question>", then end the run.'
                )
        else:
            self._append_pm(f"worker stream interrupted (auto-resume {ls.resumes_used}/{o.auto_resume})")
            ls.current_conversation = self.markers.cid or ""
            ls.current_prompt = (
                "The stream was interrupted. Continue the task from where you stopped; do not redo finished steps."
            )
        ls.current_min = rem_min
        ls.is_resume = True
        return True

    def _resume_reason(self, ls: agy_state.LoopState) -> tuple[str, str, int] | None:
        if self.markers.blocked is not None and self.markers.cid is not None:
            detail = self.markers.detail if self.markers.detail is not None else "denied action (command unknown)"
            if ls.prev_detail and detail == ls.prev_detail:
                return None
            rem_min = self._remaining_minutes(ls)
            if rem_min < 2:
                self.err("agent-agy: auto-resume skipped: under 2 min left")
                return None
            return "blocked", detail, rem_min
        if self.markers.interrupted is not None and self.markers.cid is not None:
            rem_min = self._remaining_minutes(ls)
            if rem_min < 2:
                self.err("agent-agy: auto-resume skipped: under 2 min left")
                return None
            return "interrupted", "", rem_min
        return None

    def _remaining_minutes(self, ls: agy_state.LoopState) -> int:
        rem_sec = self.minutes_initial * 60 - (self._now() - self.start_time)
        return int(rem_sec / 60)

    def _maybe_switch(self, o: AgyArgs, ls: agy_state.LoopState) -> bool:
        if not self.account_auto or ls.has_result or ls.run_status == 124 or self.markers.asked is not None:
            return False
        stop_account = ""
        if f" {self.account} " not in f" {ls.tried_accounts} ":
            stop_account = self.account
        if not stop_account:
            return False
        low = self._stopped_low(o, stop_account)
        if low != 1:
            return False
        ls.tried_accounts += " " + stop_account
        code, switched = self.accounts.pick_account(
            o.model, self.pool, o.account_min, self.jail_available, ls.tried_accounts
        )
        if code != 0 or not switched:
            return False
        self.account = switched
        self.err(f"agent-agy: account {switched}")
        self._append_pm(f"worker hit quota on account {stop_account}, switching to {switched}")
        self.markers = agy_state.Markers()
        ls.has_result = False
        ls.current_conversation = ""
        ls.is_resume = False
        ls.current_min = o.minutes
        self.start_time = self._now()
        ls.resumes_used = 0
        self.resumes_used = 0
        ls.prev_detail = ""
        ls.current_prompt = (
            o.prompt + "\n\nPrevious attempt stopped on quota. Continue from the current working tree; do not redo "
            "finished steps."
        )
        return True

    def _stopped_low(self, o: AgyArgs, account: str) -> int:
        fresh_raw = ""
        if self.accounts.ready(account):
            code, text = self.accounts.read_raw(account)
            if code == 0:
                fresh_raw = text.rstrip("\n")
        if not fresh_raw:
            return 0
        eval_out = agy_quota.quota_eval(fresh_raw, self.pool, o.account_min)
        if not eval_out:
            return 0
        _eligible, _reset, _five, _weekly, low, _display = eval_out.split("|", 5)
        agy_quota.write_quota_cache(
            os.path.join(self.accounts.runs_dir, "agy-quota", account + ".json"),
            self._now(),
            fresh_raw,
            low == "1",
        )
        return int(low)

    def _append_pm(self, text: str) -> None:
        if self.logs is not None:
            self.logs.append(self.run_id + ".pm", (f"{self._stamp()} {text}\n").encode())

    def _finalize(self, o: AgyArgs, ls: agy_state.LoopState) -> int:
        if ls.run_status == 124:
            status = 124
        elif self.markers.blocked is not None:
            status = 5
        elif self.markers.interrupted is not None:
            status = 7
        else:
            status = ls.status
        if not ls.has_result and status == 0:
            status = 1
        self.write_ledger = True
        if ls.run_status != 124:
            self._notify_result(o, ls, status)
        return status

    def _notify_result(self, o: AgyArgs, ls: agy_state.LoopState, status: int) -> None:
        verdict, title, level = agy_prompt.result_notice(o.id, status, self.markers.blocked)
        self._append_pm(verdict)
        notifier = os.path.join(self._context.script_root, "bin", "agent-notify")
        if not os.access(notifier, os.X_OK):
            notifier = shutil.which("agent-notify", path=self.env.get("PATH", "")) or ""
        if notifier:
            self._proc.spawn([notifier, title, f"agent-agy/{o.model}", "--level", level], env=self.env)

    # ---- run.json helpers and cleanup ----
    def _run_path(self, run_id: str) -> str:
        if self.store is not None:
            return self.store.run_path(run_id)
        return os.path.join(self.accounts.runs_dir, run_id + ".run.json")

    def _update_record_extras(self, o: AgyArgs) -> None:
        agy_record.update_extras(self._run_path(o.id), self.account, bool(o.edit_only), bool(o.pnpm), o.preset)

    def _cleanup(self, final_code: int) -> None:
        if not self.cleanup_armed:
            return
        with contextlib.suppress(OSError, ValueError, TypeError):
            agy_record.set_verdict(
                self._run_path(self.run_id),
                agy_record.Verdict(
                    self._context.pid,
                    final_code,
                    self.markers.blocked,
                    self.markers.interrupted,
                    self.resumes_used,
                    self.minutes_initial,
                ),
            )
        if self.write_ledger and os.path.isfile(self.lib("ledger.py")):
            line = self.usage_line or "usage: unavailable (no usage line)"
            with contextlib.suppress(OSError):
                self._py(
                    "ledger.py",
                    "append",
                    os.path.join(self.root or "", "build/logs"),
                    self.run_id,
                    line,
                    self._run_path(self.run_id),
                )
        if self.private_dir:
            shutil.rmtree(self.private_dir, ignore_errors=True)
