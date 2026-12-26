"""Claude Code CLI adapter: stream-json prompts, model/effort flags, jail probe, resume from run.json.

What only claude has: its own arg parser (review|coding only, defaults sonnet/review/20), claude binary discovery,
the stream-json result parser (usage line, report text, session id, permission denials, rate-limit snapshots), the
coding sandbox settings and the jail probe. The shared flow is agentkit.adapters.workers.base.
"""

import contextlib
import importlib.util
import json
import math
import os
import re
import sys
import tempfile
from collections.abc import Callable, Sequence
from dataclasses import dataclass
from pathlib import Path
from types import ModuleType
from typing import Any, Protocol, TextIO, cast

from agentkit.adapters.workers import base
from agentkit.adapters.workers.base import Context, Exit, Options, Row, WorkerProvider
from agentkit.ports.worker import CAPTURE, DEVNULL, STDOUT, Clock, LogFiles, ProcessResult, StateStore

LABEL = "agent-claude"
ROLES = ("review", "coding")
REVIEW_TOOLS = "Read,Grep,Glob,Bash"
REVIEW_ALLOWED = "Read,Grep,Glob,Bash(git diff:*),Bash(git log:*),Bash(git show:*),Bash(git status:*),Bash(agent-ask:*)"
CODER_PREAMBLE = (
    "You are a coder. Treat Owns as a planning hint (edit outside it without asking and list those files on a report "
    "line 'Outside Owns: <files or none>'), run the brief's Verify, and leave changes uncommitted. Never edit "
    "STATUS.md or token_log.md. Write the report where the prompt or brief says."
)
REVIEW_RULES = (
    "You are a read-only reviewer. Run git in the current working directory, never with -C. Produce the final message "
    "in English, with findings one per line as path:line — BLOCK|SHOULD|NOTE: <fix> and a last VERDICT line.\n"
    "Check the PM inbox only by prefixing a command you already run: agent-ask {id} --inbox; <command>. Missing "
    'information? Run: agent-ask {id} "<question>" and use its answer. Filter large output.\n'
    "Do not read PM state files: STATUS.md, HISTORY.md, token_log.md, scorecard.jsonl."
)
_FOOTER = cast("Callable[[str], str]", base.__dict__["footer"])


class Runner(Protocol):
    def run(
        self,
        argv: Sequence[str],
        *,
        env: dict[str, str],
        stdin: bytes | None = None,
        stdout: str = "inherit",
        stderr: str = "inherit",
    ) -> ProcessResult: ...


class WorkContext(Protocol):
    runner: object
    clock: Clock
    env: dict[str, str]
    script_root: str
    self_path: str
    store_factory: Callable[[str], StateStore]
    logs_factory: Callable[[str, str], LogFiles]
    out: object
    err: object
    chdir: Callable[[str], None]
    pid: int


class UsageModule(Protocol):
    def int_of(self, value: object) -> int: ...

    def line_of(self, *values: object) -> str: ...

    def registry_usage(self, *values: object) -> dict[str, Any]: ...

    def merge_registry(self, path: str, usage: dict[str, Any]) -> None: ...


class RecordLike(Protocol):
    data: dict[str, Any]

    def belongs_to(self, root: str) -> bool: ...


class QuotaModule(Protocol):
    def claude_cache_tag(self, cfg_dir: str) -> tuple[str, str, bool]: ...

    def write_claude_cache(self, root: Path, tag: str, is_default: bool, snapshot: dict[str, object]) -> None: ...


@dataclass
class ParsedRun:
    session: str
    text: str
    usage_line: str
    usage: dict[str, Any] | None
    error: str
    denials: int
    rate_limit: dict[str, Any] | None


def text(data: bytes) -> str:
    return data.decode("utf-8", "surrogateescape")


def _which(name: str, path: str) -> str:
    for directory in path.split(os.pathsep):
        candidate = os.path.join(directory or ".", name)
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    return ""


def _obj(value: Any) -> dict[str, Any]:
    return cast("dict[str, Any]", value) if isinstance(value, dict) else {}


def carried_text(data: dict[str, Any], key: str) -> str:
    value = data.get(key)
    if isinstance(value, str):
        return value if "\n" not in value else ""
    if type(value) is int:
        return str(value)
    return ""


def _load_event(line: str) -> dict[str, Any] | None:
    try:
        raw: Any = json.loads(line)
    except ValueError:
        return None
    return cast("dict[str, Any]", raw) if isinstance(raw, dict) else None


def _usage_summary(result: dict[str, Any], model: str, usage: UsageModule) -> tuple[str, dict[str, Any]]:
    tokens = _obj(result.get("usage"))
    details = _obj(tokens.get("output_tokens_details"))
    models = result.get("modelUsage")
    table = _obj(models) if isinstance(models, dict) else {}
    actual = next(iter(table), model)
    prompt = sum(
        usage.int_of(tokens.get(key))
        for key in ("input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens")
    )
    values = (
        actual,
        "anthropic",
        usage.int_of(result.get("num_turns")),
        prompt,
        usage.int_of(tokens.get("cache_read_input_tokens")),
        usage.int_of(tokens.get("output_tokens")),
        usage.int_of(details.get("thinking_tokens")),
    )
    return usage.line_of(*values), usage.registry_usage(*values)


def _denials(result: dict[str, Any]) -> int:
    value = result.get("permission_denials")
    return len(cast("list[object]", value)) if isinstance(value, list) and value else 0


def _error_text(result: dict[str, Any]) -> str:
    if result.get("is_error") or result.get("subtype") != "success":
        return str(result.get("terminal_reason") or result.get("stop_reason") or result.get("subtype") or "error")
    return ""


def parse_run(log_text: str, model: str, status: int, usage: UsageModule) -> ParsedRun:
    result: dict[str, Any] | None = None
    texts: list[str] = []
    session = ""
    last_rate_limit: dict[str, Any] | None = None
    for line in log_text.splitlines():
        if line.lstrip().startswith("--- agent-run resume "):
            result = None
            texts = []
            session = ""
        event = _load_event(line)
        if event is None:
            continue
        kind = event.get("type")
        candidate = event.get("session_id")
        if kind == "system" and event.get("subtype") == "init" and isinstance(candidate, str) and candidate:
            session = candidate
        if kind == "result":
            result = event
            value = event.get("result", "")
            texts.append(value if isinstance(value, str) else str(value))
            if isinstance(candidate, str) and candidate:
                session = candidate
        if kind == "rate_limit_event":
            last_rate_limit = event
    if result is None:
        return ParsedRun(
            session,
            f"FAILED: claude produced no result (exit {status})",
            "usage: unavailable (no result)",
            None,
            "",
            0,
            last_rate_limit,
        )
    usage_line, usage_obj = _usage_summary(result, model, usage)
    return ParsedRun(
        session,
        "\n\n--- resumed turn ---\n".join(texts),
        usage_line,
        usage_obj,
        _error_text(result),
        _denials(result),
        last_rate_limit,
    )


def update_registry(path: str, usage_obj: dict[str, object] | None, session: str, usage: UsageModule) -> None:
    if usage_obj is not None:
        usage.merge_registry(path, usage_obj)
    if not session:
        return
    try:
        with open(path, encoding="utf-8") as handle:
            record: object = json.load(handle)
        if not isinstance(record, dict):
            return
        typed = cast("dict[str, Any]", record)
        typed["session_id"] = session
        directory = os.path.dirname(os.path.abspath(path))
        fd, temporary = tempfile.mkstemp(prefix=".claude-", dir=directory)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(typed, handle)
            handle.write("\n")
        os.replace(temporary, path)
    except (OSError, ValueError, TypeError):
        pass


def _rate_window(value: object) -> dict[str, object] | None:
    if not isinstance(value, dict):
        return None
    window = _obj(value)
    utilization = window.get("utilization")
    resets = window.get("resetsAt")
    if isinstance(utilization, bool) or not isinstance(utilization, int | float):
        return None
    if not math.isfinite(utilization) or not 0 <= utilization <= 1:
        return None
    if isinstance(resets, bool) or not isinstance(resets, int | float) or not math.isfinite(resets):
        return None
    return {"used_percentage": round(utilization * 100, 6), "resets_at": resets}


def apply_rate_limit(env: dict[str, str], last: dict[str, Any] | None, now: float, quota: QuotaModule) -> None:
    if last is None:
        return
    with contextlib.suppress(OSError, ValueError, TypeError):
        info = last.get("rate_limit_info")
        if not isinstance(info, dict):
            return
        windows_value = _obj(info).get("unifiedWindows")
        if not isinstance(windows_value, dict):
            return
        windows = _obj(windows_value)
        cfg_dir = env.get("CLAUDE_CONFIG_DIR") or ""
        account, tag, is_default = quota.claude_cache_tag(cfg_dir)
        snapshot: dict[str, object] = {"updated": int(now), "account": account, "config_dir": cfg_dir}
        windows_found = False
        for win_key in ("five_hour", "seven_day"):
            parsed = _rate_window(windows.get(win_key))
            if parsed is None:
                continue
            snapshot[win_key] = parsed
            windows_found = True
        if windows_found:
            cache = env.get("AGENT_KIT_CACHE") or os.path.join(
                env.get("XDG_CACHE_HOME") or os.path.join(env.get("HOME") or os.path.expanduser("~"), ".cache"),
                "agent-kit",
            )
            quota.write_claude_cache(Path(cache), tag, is_default, snapshot)


class ClaudeProvider(WorkerProvider):
    label = LABEL
    flags = ("--role", "--resume", "--effort", "--model", "--minutes")
    supports_resume = True
    usage_kind = None
    tokencap = False

    def __init__(self, ctx: Context, row: Row) -> None:
        context = cast(WorkContext, ctx)
        self.row: Row = row
        self.agent: str = row.agent
        self.env: dict[str, str] = context.env
        self._context = context
        self._runner = cast(Runner, context.runner)
        self._out: TextIO = cast("TextIO", context.out) if context.out is not None else sys.stdout
        self._err: TextIO = cast("TextIO", context.err) if context.err is not None else sys.stderr
        self.root: str | None = None
        self.logs: LogFiles | None = None
        self.store: StateStore | None = None
        self.before_json = ""
        self.gated = False
        self.runs = self.runs_dir()
        self.run_id = ""
        self.role_set = False
        self.role = "review"
        self.claude = ""
        self.addendum_text = ""
        self.rules = ""
        self.root_real = ""
        self.sandbox = "read-only"
        self.jail_active = False
        self.jail_require = False
        self.settings_args: list[str] = []
        self.allowed = ""
        self._chdir_done = False

    def say(self, text: str) -> None:
        self._out.write(text + "\n")
        self._out.flush()

    def err(self, text: str) -> None:
        self._err.write(text + "\n")
        self._err.flush()

    def lib(self, name: str) -> str:
        path = os.path.join(self._context.script_root, "lib", name)
        if os.path.isfile(path):
            return path
        home = self.env.get("HOME", "")
        return os.path.join(self.env.get("AGENT_KIT_LIB") or os.path.join(home, ".local/share/agent-kit/lib"), name)

    def runs_dir(self) -> str:
        return self.env.get("AGENT_RUNS_DIR") or os.path.join(self.env.get("HOME", ""), ".agent-runs")

    def run(self, argv: Sequence[str], **kw: Any) -> ProcessResult:
        if argv and argv[0] == "agent-run":
            if "--jail-probe" not in argv:
                kw.setdefault("stdin", b"")
            if self.jail_require and "--jail-probe" not in argv:
                return self._run_required(argv, kw)
        return self._runner.run(argv, env=self.env, **kw)

    def _run_required(self, argv: Sequence[str], kw: dict[str, Any]) -> ProcessResult:
        had = "AGENT_KIT_JAIL" in self.env
        previous = self.env.get("AGENT_KIT_JAIL")
        self.env["AGENT_KIT_JAIL"] = "require"
        try:
            return self._runner.run(argv, env=self.env, **kw)
        finally:
            if had and previous is not None:
                self.env["AGENT_KIT_JAIL"] = previous
            else:
                self.env.pop("AGENT_KIT_JAIL", None)

    def py(self, name: str, *args: str, **kw: Any) -> ProcessResult:
        return self.run([sys.executable, self.lib(name), *args], **kw)

    def resolve_root(self) -> None:
        result = self.run(["agent-kit", "root"], stdout=CAPTURE)
        if result.code != 0:
            raise Exit(result.code)
        self.root = text(result.stdout).rstrip("\n")
        self.logs = self._context.logs_factory(self.root, self.lib("safefile.py"))
        self.store = self._context.store_factory(self.runs_dir())

    def allow_gate(self) -> None:
        result = self.run(["agent-kit", "config", "agents.allowed"], stdout=CAPTURE)
        if result.code != 0 or self.agent not in text(result.stdout).split("\n"):
            self.err(f"agent-{self.agent}: not in agents.allowed for {self.root}")
            raise Exit(3)
        self.gated = True

    def snapshot_usage(self, o: Options) -> None:
        pass

    def parse_args(self, args: list[str]) -> Options:
        run_id = args[0]
        if not re.fullmatch(r"[A-Za-z0-9._-]+", run_id):
            self.err(f"bad ID: {run_id}")
            raise Exit(2)
        o = Options(id=run_id, original=list(args), role="review", model="sonnet", minutes="20")
        self.role_set = False
        rest = args[1:]
        while rest and rest[0].startswith("--"):
            flag = rest[0]
            if len(rest) < 2 or not rest[1]:
                self.err(f"missing value for {flag}")
                raise Exit(2)
            value = rest[1]
            if flag not in self.flags:
                self.err(f"unknown flag {flag}")
                raise Exit(2)
            if flag == "--role":
                if value not in ROLES:
                    self.err(f"invalid role: {value} (review|coding)")
                    raise Exit(2)
                self.role_set = True
            setattr(o, flag[2:], value)
            if flag in ("--model", "--effort", "--minutes"):
                setattr(o, flag[2:] + "_set", True)
            elif flag == "--resume":
                o.resume_requested = value
            rest = rest[2:]
        if len(rest) != 1:
            self.err("agent-claude: expected one prompt")
            raise Exit(2)
        o.prompt = rest[0]
        self.run_id = run_id
        return o

    def resume(self, o: Options) -> None:
        store = self.store
        assert store is not None
        record = cast(RecordLike, store.load_run(o.id))
        values: dict[str, str] = {}
        if record.belongs_to(self.root or ""):
            data = record.data
            values = {key: carried_text(data, key) for key in ("session_id", "model", "effort", "capMinutes", "role")}
        if o.resume == "last":
            o.resume = values.get("session_id", "")
            if not o.resume:
                self.err(f"agent-claude: no session recorded for {o.id}")
                raise Exit(2)
        model = values.get("model", "")
        if not o.model_set and model:
            o.model = model
        effort = values.get("effort", "")
        if not o.effort_set and effort:
            o.effort = effort
        minutes = values.get("capMinutes", "")
        if not o.minutes_set and re.fullmatch(r"[1-9][0-9]*", minutes):
            o.minutes = minutes
        role = values.get("role", "")
        if not self.role_set and role in ROLES:
            o.role = role
        self.role = o.role

    def find_claude(self) -> str:
        candidates = (
            self.env.get("CLAUDE_BIN", ""),
            _which("claude", self.env.get("PATH", "")),
            os.path.join(self.env.get("HOME", ""), ".claude", "local", "claude"),
        )
        for candidate in candidates:
            if not candidate or not os.path.isfile(candidate) or not os.access(candidate, os.X_OK):
                continue
            result = self.run(
                ["perl", "-e", "alarm shift; exec @ARGV or exit 127", "5", candidate, "--version"],
                stdin=b"",
                stdout=DEVNULL,
                stderr=DEVNULL,
            )
            if result.code == 0:
                return candidate
        return ""

    def load_lib(self, name: str) -> ModuleType:
        spec = importlib.util.spec_from_file_location(f"agentkit_worker_{name}", self.lib(name + ".py"))
        if spec is None or spec.loader is None:
            raise Exit(2)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module

    def addendum(self, o: Options) -> str:
        if self.env.get("AGENT_KIT_NO_ADDENDUM") == "1":
            return ""
        result = self.py(
            "models.py",
            "addendum",
            "--tool",
            "claude",
            "--model",
            o.model,
            "--role",
            o.role,
            stdout=CAPTURE,
            stderr=CAPTURE,
        )
        if result.stderr:
            self._err.write(text(result.stderr))
            self._err.flush()
        if result.code != 0:
            self.err("agent-claude: registry addendum skipped")
            return ""
        return text(result.stdout).rstrip("\n")

    def configure(self, o: Options) -> None:
        self.claude = self.find_claude()
        if not self.claude:
            self.err("agent-claude: claude binary not found")
            raise Exit(127)
        self.role = o.role
        addendum = self.addendum(o)
        if o.role == "coding":
            rules = CODER_PREAMBLE + "\n" + _FOOTER(o.id).lstrip("\n")
        else:
            rules = REVIEW_RULES.format(id=o.id)
        self.rules = rules + (f"\n\n{addendum}" if addendum else "")

    def ensure_chdir(self) -> None:
        if self._chdir_done:
            return
        try:
            self._context.chdir(self.root or "")
        except OSError:
            raise Exit(2) from None
        self._chdir_done = True

    def setup_coding(self, o: Options) -> str:
        self.root_real = os.path.realpath(self.root or "")
        if "," in self.root_real or " " in self.root_real:
            self.err("agent-claude: repository path cannot contain a comma or space")
            raise Exit(2)
        self.runs = os.path.realpath(self.runs_dir())
        self.env["AGENT_RUNS_DIR"] = self.runs
        if self.env.get("AGENT_KIT_JAIL") == "off":
            jail_status, jail_reason = 1, "disabled by configuration"
        else:
            self.ensure_chdir()
            result = self.run(["agent-run", "--jail-probe"], stdout=CAPTURE, stderr=STDOUT)
            jail_status = result.code
            jail_reason = text(result.stdout).rstrip("\n").replace("\n", " ")
        if jail_status == 2:
            self.err(f"agent-claude: {jail_reason}")
            raise Exit(2)
        self.jail_active = False
        self.settings_args = []
        if jail_status == 0:
            self.jail_active = True
            self.sandbox = "danger-full-access"
        else:
            if self.env.get("AGENT_KIT_JAIL") != "off":
                self.err(f"agent-claude: jail unavailable ({jail_reason}); using the Claude sandbox")
            self.sandbox = "workspace-write"
            settings = json.dumps(
                {
                    "sandbox": {
                        "enabled": True,
                        "autoAllowBashIfSandboxed": True,
                        "allowUnsandboxedCommands": False,
                        "failIfUnavailable": True,
                        "filesystem": {"allowWrite": [self.root_real, self.runs]},
                    }
                }
            )
            self.settings_args = ["--settings", settings]
        root_no_slash = self.root_real[1:] if self.root_real.startswith("/") else self.root_real
        self.allowed = f"Read,Grep,Glob,Bash,Edit(//{root_no_slash}/**),Write(//{root_no_slash}/**)"
        self.jail_require = self.jail_active
        return self.sandbox

    def worker_env(self, o: Options) -> None:
        self.role = o.role
        if o.role == "coding":
            self.setup_coding(o)
        else:
            self.sandbox = "read-only"
            self.jail_active = False
            self.jail_require = False
        self.ensure_chdir()

    def claude_args(self, o: Options) -> list[str]:
        args = ["-p", "--model", o.model, "--output-format", "stream-json", "--verbose"]
        if o.role == "coding":
            args += [
                "--tools",
                "Read,Edit,Write,Grep,Glob,Bash",
                "--allowedTools",
                self.allowed,
                "--permission-mode",
                "acceptEdits",
                *self.settings_args,
            ]
        else:
            args += ["--tools", REVIEW_TOOLS, "--allowedTools", REVIEW_ALLOWED]
        args += [
            "--permission-prompts",
            "none",
            "--strict-mcp-config",
            "--setting-sources",
            "",
            "--append-system-prompt",
            self.rules,
            "--name",
            f"agent-kit {o.id}",
        ]
        if o.effort:
            args += ["--effort", o.effort]
        if o.resume:
            args += ["--resume", o.resume]
        args.append(o.prompt)
        return args

    def agent_run_args(self, o: Options) -> list[str]:
        args = [o.id]
        if o.resume:
            args.append("--append")
        args += [
            "--role",
            o.role,
            "--minutes",
            o.minutes,
            "--model",
            o.model,
            "--sandbox",
            self.sandbox,
            "--launcher",
            LABEL,
        ]
        if o.effort:
            args += ["--effort", o.effort]
        if o.role == "coding" and self.jail_active:
            args.append("--jail")
        return [*args, "--", self.claude, *self.claude_args(o)]

    def cleanup_jail(self) -> None:
        if not (self.jail_active and self.role == "coding"):
            return
        with contextlib.suppress(OSError):
            os.remove(os.path.join(self.runs, "tmp", f"jail-{self.run_id}", "claude.json"))

    def drop_before(self) -> None:
        self.cleanup_jail()

    def publish_output(self, o: Options, status: int, body: str) -> None:
        logs = self.logs
        assert logs is not None
        output = (body.rstrip("\n") + "\n").encode("utf-8", "replace")
        if o.role == "coding":
            previous = logs.read(o.id + ".out", quiet=True)
            if previous:
                trimmed = previous.rstrip(b"\n")
                if trimmed:
                    output = trimmed + b"\n\n--- resumed turn ---\n" + output
        if not logs.write(o.id + ".out", output):
            raise Exit(3)
        if status == 124:
            killed = logs.read(o.id + ".killed")
            if killed is not None:
                first = killed.decode("utf-8", "surrogateescape").rstrip("\n").split("\n", 1)[0]
                if first:
                    line = f"KILLED: {first}\n".encode("utf-8", "surrogateescape")
                    if not logs.append(o.id + ".out", line):
                        raise Exit(3)

    def finish(self, o: Options, status: int) -> int:
        self.cleanup_jail()
        logs = self.logs
        store = self.store
        assert logs is not None and store is not None
        data = logs.read(o.id + ".log") or b""
        usage = cast(UsageModule, self.load_lib("usage"))
        quota = cast(QuotaModule, self.load_lib("quota"))
        parsed = parse_run(data.decode("utf-8", "replace"), o.model, status, usage)
        if parsed.denials:
            self.err(f"permission denials: {parsed.denials}")
        registry = store.run_path(o.id)
        update_registry(registry, parsed.usage, parsed.session, usage)
        apply_rate_limit(self.env, parsed.rate_limit, self._context.clock.now(), quota)
        self.publish_output(o, status, parsed.text)
        logs.append(o.id + ".out", (parsed.usage_line + "\n").encode("utf-8"))
        self.say(parsed.usage_line)
        if os.path.isfile(self.lib("ledger.py")):
            self.py(
                "ledger.py", "append", os.path.join(self.root or "", "build/logs"), o.id, parsed.usage_line, registry
            )
        if parsed.error:
            self.err(f"agent-claude: {parsed.error.split(chr(10), 1)[0]}")
            if status == 0:
                status = 1
        return status
