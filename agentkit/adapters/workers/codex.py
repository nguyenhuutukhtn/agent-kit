"""Codex CLI adapter: sandbox/jail escalation, provider proxy, cache flags, resume, addendum and usage ledger.

What only codex has: its argument set (default gpt-6-luna, effort low, 20 minutes, workspace-write sandbox, optional
cache flags, --sandbox, --providers), the jail probe escalation to danger-full-access, provider limits and the local
codex_proxy, loopback network opt-in, Gradle/Go/pnpm/Flutter/npm offline environment, thread.started resume parsing,
the sandbox/flags carry-over, and the usage.py codex line. The shared flow is agentkit.adapters.workers.base.
"""

from __future__ import annotations

import contextlib
import os
import re
import shlex
import shutil
import tempfile
from collections.abc import Callable
from typing import Any, Protocol, cast

from agentkit.adapters.workers import base, codex_cache
from agentkit.adapters.workers.base import Context, Exit, Options, Row
from agentkit.adapters.workers.codex_state import last_thread_id
from agentkit.adapters.workers.typed import TypedWorker
from agentkit.ports.worker import CAPTURE, DEVNULL, STDOUT, LogFiles, ProcessResult, StateStore
from agentkit.shared import go_env

LABEL = "agent-codex"
ID_RE = re.compile(r"[A-Za-z0-9._-]+")
PROVIDERS_RE = re.compile(r"[a-z0-9][a-z0-9_-]*(,[a-z0-9][a-z0-9_-]*)*")
PROVIDER_RE = re.compile(r"[a-z0-9][a-z0-9_-]*")
DEFAULT_MODEL = "gpt-6-luna"
DEFAULT_EFFORT = "low"
DEFAULT_MINUTES = "20"
DEFAULT_SANDBOX = "workspace-write"
ROLES = ("coding", "review", "qc", "research")
CODEX_EFFORTS = ("minimal", "low", "medium", "high", "xhigh")
SANDBOXES = ("read-only", "workspace-write", "danger-full-access")
CACHE_FLAGS = {
    "--gradle": "gradle",
    "--go": "go",
    "--pnpm": "pnpm",
    "--flutter": "flutter",
    "--npm": "npm",
}
VALUE_FLAGS = ("--resume", "--model", "--effort", "--minutes", "--sandbox", "--provider", "--providers")
PROXY_START = (
    "helper=$1; base=$2; limit=$3; portfile=$4\n"
    'python3 "$helper" "$base" --max-output-tokens "$limit" </dev/null >"$portfile" 2>/dev/null &\n'
    "pid=$!\n"
    "attempt=0\n"
    'while [ "$attempt" -lt 50 ]; do\n'
    '  if [ -s "$portfile" ]; then break; fi\n'
    '  if ! kill -0 "$pid" 2>/dev/null; then break; fi\n'
    "  sleep 0.1\n"
    "  attempt=$((attempt + 1))\n"
    "done\n"
    "printf '%s\\n' \"$pid\"\n"
    'if [ ! -s "$portfile" ] || ! kill -0 "$pid" 2>/dev/null; then\n'
    '  kill "$pid" 2>/dev/null || true\n'
    "  exit 1\n"
    "fi\n"
    "exit 0\n"
)
PROXY_STOP = (
    "pid=$1\n"
    'kill "$pid" 2>/dev/null || true\n'
    "attempt=0\n"
    'while kill -0 "$pid" 2>/dev/null && [ "$attempt" -lt 50 ]; do\n'
    "  sleep 0.1\n"
    "  attempt=$((attempt + 1))\n"
    "done\n"
    'kill -KILL "$pid" 2>/dev/null || true\n'
)
FOOTER = cast("Callable[[str], str]", base.__dict__["footer"])
ADDENDUM = cast("Callable[[Any, Options], str]", base.WorkerProvider.addendum)


class RecordLike(Protocol):
    data: dict[str, Any]


def _text(data: bytes) -> str:
    return data.decode("utf-8", "surrogateescape")


def _bytes(text: str) -> bytes:
    return text.encode("utf-8", "surrogateescape")


def _parse_provider_env(output: str) -> dict[str, str]:
    pairs: dict[str, str] = {}
    for token in shlex.split(output):
        name, sep, value = token.partition("=")
        if sep:
            pairs[name] = value
    return pairs


def _carried(data: dict[str, Any], key: str) -> str:
    value = data.get(key)
    if isinstance(value, str):
        return value
    if isinstance(value, int) and not isinstance(value, bool):
        return str(value)
    return ""


def _drop_providers(args: list[str]) -> list[str]:
    kept = [args[0]]
    index = 1
    while index < len(args):
        if args[index] == "--providers":
            index += 2
            continue
        kept.append(args[index])
        index += 1
    return kept


def _probe_reason(probe_error: str) -> str:
    reason = probe_error.rsplit("down (", 1)[-1]
    return reason[:-1] if reason.endswith(")") else reason


def last_usage_line(text: str) -> str:
    line = ""
    for candidate in text.split("\n"):
        if candidate.startswith("usage: "):
            line = candidate
    return line


class CodexProvider(TypedWorker):
    label = LABEL
    addendum_tool = "codex"
    supports_resume = True
    usage_kind = None
    tokencap = False

    def __init__(self, ctx: Context, row: Row) -> None:
        super().__init__(ctx, row)
        self.mode = ""
        self.gradle = False
        self.go = False
        self.pnpm = False
        self.flutter = False
        self.npm = False
        self.cache_set = False
        self.sandbox = DEFAULT_SANDBOX
        self.sandbox_set = False
        self.jail_request = False
        self.private_dir = ""
        self.proxy_pid = ""
        self.loopback_modes = ""
        self.codex_args: list[str] = []
        self.carried_model = ""
        self.carried_provider = ""
        # The untyped base helpers use these attribute names; typed aliases below keep strict checks green.
        self.ctx = self._context
        self.out = self._out
        self.err_stream = self._err
        self.say_fn = cast("Callable[[str], None]", base.WorkerProvider.__dict__["say"].__get__(self))
        self.err_fn = cast("Callable[[str], None]", base.WorkerProvider.__dict__["err"].__get__(self))
        self.lib_fn = cast("Callable[[str], str]", base.WorkerProvider.__dict__["lib"].__get__(self))
        self.runs_dir_fn = cast("Callable[[], str]", base.WorkerProvider.__dict__["runs_dir"].__get__(self))
        self.py_fn = cast("Callable[..., ProcessResult]", base.WorkerProvider.__dict__["py"].__get__(self))

    def run(self, argv: list[str], **kw: Any) -> ProcessResult:
        if argv and argv[0] == "agent-run" and self.proxy_pid:
            saved = {key: self.env.get(key) for key in ("no_proxy", "NO_PROXY")}
            for key in ("no_proxy", "NO_PROXY"):
                existing = self.env.get(key, "")
                self.env[key] = (existing + "," if existing else "") + "127.0.0.1,localhost"
            try:
                return self._runner.run(argv, env=self.env, **kw)
            finally:
                for key, value in saved.items():
                    if value is None:
                        self.env.pop(key, None)
                    else:
                        self.env[key] = value
        return self._runner.run(argv, env=self.env, **kw)

    def logs_required(self) -> LogFiles:
        logs = self.logs
        assert logs is not None
        return logs

    def store_required(self) -> StateStore:
        store = self.store
        assert store is not None
        return store

    def snapshot_usage(self, o: Options) -> None:
        pass

    def drop_before(self) -> None:
        pass

    def failover_append(self) -> bool:
        return (self.env.get("AGENT_KIT_FAILOVER_APPEND") or "0") == "1"

    # ---- root and gate ----
    def resolve_root(self) -> None:
        result = self.run(["agent-kit", "root", "--both"], stdout=CAPTURE)
        if result.code != 0:
            raise Exit(result.code)
        info = _text(result.stdout).rstrip("\n")
        if "\n" in info:
            root, mode = info.rsplit("\n", 1)
        else:
            root = mode = info
        self.root = root
        self.mode = mode
        self.logs = self._context.logs_factory(self.root, self.lib_fn("safefile.py"))
        self.store = self._context.store_factory(self.runs_dir_fn())

    def allow_gate(self) -> None:
        result = self.run(["agent-kit", "config", "agents.allowed"], stdout=CAPTURE)
        if result.code != 0 or self.agent not in _text(result.stdout).split("\n"):
            self.err_fn(f"agent-{self.agent}: not in agents.allowed for {self.root}")
            raise Exit(3)
        self.gated = True

    # ---- argument parsing ----
    def parse_args(self, args: list[str]) -> Options:
        if not args:
            raise Exit(1)
        o = Options(
            id=args[0], original=list(args), model=DEFAULT_MODEL, effort=DEFAULT_EFFORT, minutes=DEFAULT_MINUTES
        )
        rest = list(args[1:])
        while rest and rest[0].startswith("--"):
            flag = rest[0]
            if flag in CACHE_FLAGS:
                setattr(self, CACHE_FLAGS[flag], True)
                self.cache_set = True
                rest = rest[1:]
            elif flag == "--role":
                rest = self.parse_role(o, rest)
            else:
                rest = self.parse_value_flag(o, flag, rest)
        if not rest:
            self.say_fn("no prompt")
            raise Exit(2)
        o.prompt = rest[0]
        return o

    def parse_role(self, o: Options, rest: list[str]) -> list[str]:
        if len(rest) < 2:
            self.err_fn("missing value for --role")
            raise Exit(2)
        value = rest[1]
        if value not in ROLES:
            self.err_fn(f"invalid role: {value}")
            raise Exit(2)
        o.role = value
        return rest[2:]

    def parse_value_flag(self, o: Options, flag: str, rest: list[str]) -> list[str]:
        if flag not in VALUE_FLAGS:
            self.say_fn(f"unknown flag {flag}")
            raise Exit(2)
        if len(rest) < 2 or not rest[1]:
            self.err_fn(f"missing value for {flag}")
            raise Exit(2)
        value = rest[1]
        if flag == "--resume":
            o.resume = o.resume_requested = value
        elif flag == "--model":
            o.model, o.model_set = value, True
        elif flag == "--effort":
            o.effort, o.effort_set = value, True
        elif flag == "--minutes":
            o.minutes, o.minutes_set = value, True
        elif flag == "--sandbox":
            self.sandbox, self.sandbox_set = value, True
        elif flag == "--provider":
            o.provider = value
        else:
            o.providers = value
        return rest[2:]

    # ---- prepare: --providers validation and failover ----
    def prepare(self, o: Options) -> None:
        if o.providers and o.provider:
            self.err_fn("agent-codex: --provider and --providers are mutually exclusive")
            raise Exit(2)
        if o.providers and not PROVIDERS_RE.fullmatch(o.providers):
            self.err_fn("agent-codex: invalid providers list")
            raise Exit(2)
        if o.providers and not o.resume:
            code = self.failover(o)
            if code is not None:
                raise Exit(code)

    def probe(self, name: str) -> tuple[int, str]:
        result = self.py_fn(
            "provider.py", "probe", "--kind", "codex", "--name", name, "--label", LABEL, stdout=CAPTURE, stderr=STDOUT
        )
        return result.code, _text(result.stdout).rstrip("\n")

    def failover(self, o: Options) -> int | None:
        filtered = _drop_providers(cast("list[str]", o.original))
        plan = self.py_fn(
            "provider.py", "plan", "--kind", "codex", "--providers", o.providers, "--label", LABEL, stdout=CAPTURE
        )
        if plan.code == 2:
            return 2
        state = {"attempted": False, "pending": ""}
        for name in _text(plan.stdout).rstrip("\n").split("\n"):
            if name:
                code = self.failover_name(o, filtered, name, state)
                if code is not None:
                    return code
        message = f"agent-codex: no usable provider ({o.providers})"
        self.err_fn(message)
        logs = self.logs_required()
        if state["pending"]:
            logs.append(o.id + ".out", _bytes(f"provider {state['pending']}\n"))
        logs.append(o.id + ".out", _bytes(message + "\n"))
        return 75

    def failover_name(self, o: Options, filtered: list[str], name: str, state: dict[str, Any]) -> int | None:
        logs = self.logs_required()
        code, probe_error = self.probe(name)
        if code != 0:
            if probe_error:
                self.err_fn(probe_error)
            return None if code == 3 else code
        if state["pending"]:
            if not logs.append(o.id + ".out", _bytes(f"provider {state['pending']}; retrying on {name}\n")):
                return 3
            state["pending"] = ""
        launch = filtered[:1] + (["--provider", name] if name != "default" else []) + filtered[1:]
        env = dict(self.env)
        env["AGENT_KIT_FAILOVER_APPEND"] = "1" if state["attempted"] else "0"
        status = self._runner.run([self._context.self_path] + launch, env=env).code
        if status == 75:
            return 75
        state["attempted"] = True
        return self.failover_after(o, name, status, state)

    def failover_after(self, o: Options, name: str, status: int, state: dict[str, Any]) -> int | None:
        output = self.logs_required().read(o.id + ".out", quiet=True) or b""
        usage_line = last_usage_line(_text(output))
        zero = re.search(r"(^|\s)output=0(\s|$)", usage_line) is not None
        if status == 0 or not (zero or usage_line.startswith("usage: unavailable")):
            return status
        code, probe_error = self.probe(name)
        if code == 3:
            if probe_error:
                self.err_fn(probe_error)
            state["pending"] = f"{name} down ({_probe_reason(probe_error)})"
            return None
        return status

    # ---- resume ----
    def resume(self, o: Options) -> None:
        if o.resume == "last":
            data = self.logs_required().read(o.id + ".log")
            session = last_thread_id(_text(data)) if data is not None else ""
            if not session:
                self.err_fn(f"agent-codex: no session recorded for {o.id}")
                raise Exit(2)
            o.resume = session
        record = cast(RecordLike, self.store_required().load_run(o.id))
        data = record.data
        recorded_cwd = data.get("cwd")
        if (
            isinstance(recorded_cwd, str)
            and recorded_cwd
            and os.path.realpath(recorded_cwd) != os.path.realpath(self.root or "")
        ):
            self.err_fn(f"agent-codex: ignoring registry of {o.id} from another repo ({recorded_cwd})")
            data = {}
        self.carry(o, data)
        if o.resume and o.providers:
            self.check_resume_provider(o)

    def carry(self, o: Options, data: dict[str, Any]) -> None:
        self.carried_model = _carried(data, "model")
        self.carried_provider = _carried(data, "provider")
        effort = _carried(data, "effort")
        if not o.effort_set and effort in CODEX_EFFORTS:
            o.effort = effort
        cap = _carried(data, "capMinutes")
        if not o.minutes_set and re.fullmatch(r"[0-9]+", cap) and int(cap) > 0:
            o.minutes = str(int(cap))
        sandbox = _carried(data, "sandbox")
        if not self.sandbox_set and sandbox in SANDBOXES:
            self.sandbox = sandbox
        flags = _carried(data, "flags")
        if not self.cache_set and flags:
            for flag in flags.split(","):
                if flag in CACHE_FLAGS.values():
                    setattr(self, flag, True)
        provider = self.carried_provider
        if not o.provider and provider:
            if not PROVIDER_RE.fullmatch(provider):
                self.err_fn(f"agent-codex: provider {provider}: invalid name")
                raise Exit(2)
            o.provider = provider

    def check_resume_provider(self, o: Options) -> None:
        name = o.provider or "default"
        code = self.py_fn("provider.py", "status", "--name", name).code
        if code == 3:
            message = f"provider {name} down; cannot resume on it"
            if not self.logs_required().append(o.id + ".out", _bytes(message + "\n")):
                raise Exit(3)
            self.err_fn(message)
            raise Exit(75)
        if code != 0:
            raise Exit(code)

    # ---- configure: jail probe, private dir, provider, proxy ----
    def configure(self, o: Options) -> None:
        try:
            self._context.chdir(self.root or "")
        except OSError:
            raise Exit(2) from None
        self.jail_probe()
        self.prepare_private_dir(o)
        self.configure_provider(o)

    def jail_probe(self) -> None:
        cache_any = self.gradle or self.go or self.pnpm or self.flutter or self.npm
        self.jail_request = self.sandbox in ("workspace-write", "danger-full-access") and not cache_any
        if not self.jail_request:
            return
        if self.env.get("AGENT_KIT_JAIL") == "off":
            reason, status = "disabled by configuration", 1
        else:
            result = self.run(["agent-run", "--jail-probe"], stdout=CAPTURE, stderr=STDOUT)
            status = result.code
            reason = _text(result.stdout).rstrip("\n").replace("\n", " ")
        if status == 2:
            self.err_fn("agent-codex: " + reason)
            raise Exit(2)
        if status == 0:
            self.sandbox = "danger-full-access"
        elif self.sandbox_set and self.sandbox == "danger-full-access":
            self.err_fn("agent-codex: danger-full-access needs the jail: " + reason)
            raise Exit(2)
        else:
            self.sandbox = "workspace-write"
            if reason != "disabled by configuration":
                self.err_fn(f"agent-codex: jail unavailable ({reason}); using workspace-write")

    def prepare_private_dir(self, o: Options) -> None:
        tmp = os.path.join(self.runs_dir_fn(), "tmp")
        try:
            os.makedirs(tmp, exist_ok=True)
        except OSError:
            raise Exit(1) from None
        if self.jail_request:
            if not ID_RE.fullmatch(o.id) or o.id in (".", ".."):
                self.err_fn("agent-codex: invalid run ID")
                raise Exit(2)
            base_dir = os.path.join(tmp, "jail-" + o.id)
            try:
                os.makedirs(base_dir, mode=0o700, exist_ok=True)
            except OSError:
                raise Exit(1) from None
            prefix = "agent-codex."
        else:
            base_dir = tmp
            prefix = "agent-codex." + o.id + "."
        try:
            private = tempfile.mkdtemp(prefix=prefix, dir=base_dir)
        except OSError:
            raise Exit(1) from None
        with contextlib.suppress(OSError):
            os.chmod(private, 0o700)
        self.private_dir = private

    def configure_provider(self, o: Options) -> None:
        """Configure the Codex provider profile, proxy limits, and base CLI flags.

        Args:
            o: Parsed Codex worker options.
        """
        if o.provider == "default":
            o.provider = ""
        name = o.provider or "default"
        if self.py_fn("provider.py", "allowed", "--name", name).code != 0:
            self.err_fn(f"agent-codex: provider {name}: not allowed in this repo")
            raise Exit(2)
        provider_base, provider_model = self.load_provider_env(o)
        if not o.model_set and self.carried_model and o.provider == self.carried_provider:
            o.model, o.model_set = self.carried_model, True
        elif not o.model_set and provider_model:
            o.model, o.model_set = provider_model, True
        provider_base, context_limit = self.proxy_with_limits(o, provider_base)
        self.codex_args = [
            "exec",
            "--json",
            "-m",
            o.model,
            "-c",
            f"model_reasoning_effort={o.effort}",
            "-c",
            "model_reasoning_summary=concise",
            "-s",
            self.sandbox,
            "-o",
            os.path.join(self.private_dir, "result.out"),
            *codex_cache.shell_env_policy_args(),
        ]
        if o.provider:
            self.append_provider_args(o.provider, provider_base, context_limit)

    def load_provider_env(self, o: Options) -> tuple[str, str]:
        if not o.provider:
            return "", ""
        for key in ("AGENT_KIT_PROVIDER_BASE_URL", "AGENT_KIT_PROVIDER_MODEL", "AGENT_KIT_PROVIDER_KEY"):
            self.env.pop(key, None)
        result = self.py_fn(
            "provider.py", "env", "--name", o.provider, "--kind", "codex", "--label", LABEL, stdout=CAPTURE
        )
        if result.code != 0:
            raise Exit(2)
        values = _parse_provider_env(_text(result.stdout))
        self.env["AGENT_KIT_PROVIDER_KEY"] = values.get("AGENT_KIT_PROVIDER_KEY", "")
        for key in ("AGENT_KIT_PROVIDER_BASE_URL", "AGENT_KIT_PROVIDER_MODEL"):
            self.env.pop(key, None)
        return values.get("AGENT_KIT_PROVIDER_BASE_URL", ""), values.get("AGENT_KIT_PROVIDER_MODEL", "")

    def proxy_with_limits(self, o: Options, provider_base: str) -> tuple[str, str]:
        if not o.provider:
            return provider_base, ""
        limits = self.py_fn(
            "provider.py",
            "limits",
            "--name",
            o.provider,
            "--kind",
            "codex",
            "--model",
            o.model,
            "--label",
            LABEL,
            stdout=CAPTURE,
        )
        if limits.code != 0:
            raise Exit(2)
        lines = _text(limits.stdout).splitlines()
        output_limit = lines[0] if lines else ""
        context_limit = lines[1] if len(lines) > 1 else ""
        if output_limit:
            port = self.start_proxy(o.provider, provider_base, output_limit)
            provider_base = "http://127.0.0.1:" + port
        return provider_base, context_limit

    def append_provider_args(self, provider: str, provider_base: str, context_limit: str) -> None:
        if context_limit:
            self.codex_args += ["-c", f"model_context_window={context_limit}"]
        self.codex_args += [
            "-c",
            f"model_provider={provider}",
            "-c",
            f'model_providers.{provider}.name="{provider}"',
            "-c",
            f'model_providers.{provider}.base_url="{provider_base}"',
            "-c",
            f'model_providers.{provider}.env_key="AGENT_KIT_PROVIDER_KEY"',
            "-c",
            f'model_providers.{provider}.wire_api="responses"',
        ]

    def start_proxy(self, provider: str, upstream: str, limit: str) -> str:
        helper = self.lib_fn("codex_proxy.py")
        portfile = os.path.join(self.private_dir, "proxy.port")
        result = self.run(
            ["sh", "-c", PROXY_START, "sh", helper, upstream, limit, portfile], stdout=CAPTURE, stderr=DEVNULL
        )
        pid_text = _text(result.stdout).strip()
        if pid_text:
            self.proxy_pid = pid_text.splitlines()[0].strip()
        port = ""
        with contextlib.suppress(OSError), open(portfile, encoding="utf-8") as handle:
            port = handle.readline().strip()
        if result.code != 0 or not re.fullmatch(r"[0-9]+", port):
            self.err_fn(f"agent-codex: provider {provider}: proxy failed to start")
            raise Exit(2)
        return port

    def cleanup_proxy(self) -> None:
        if not self.proxy_pid:
            return
        pid = self.proxy_pid
        self.proxy_pid = ""
        self.run(["sh", "-c", PROXY_STOP, "sh", pid], stdout=DEVNULL, stderr=DEVNULL)

    # ---- worker env / args ----
    def worker_env(self, o: Options) -> None:
        self.loopback_modes = ""
        if self.sandbox == "workspace-write":
            result = self.run(["agent-kit", "config", "sandbox.loopback_modes"], stdout=CAPTURE)
            if result.code != 0:
                raise Exit(result.code)
            self.loopback_modes = _text(result.stdout).rstrip("\n")
            self.apply_loopback()
        if self.mode == "workspace":
            self.codex_args.append("--skip-git-repo-check")
        if self.gradle:
            self.codex_args += codex_cache.gradle_args(self, self.sandbox)
        flags = {"go": self.go, "pnpm": self.pnpm, "flutter": self.flutter, "npm": self.npm}
        if any(flags.values()):
            self.codex_args += codex_cache.cache_args(self, self.sandbox, flags)

    def apply_loopback(self) -> None:
        modes = self.loopback_modes.splitlines()
        for name in ("go", "pnpm", "npm", "flutter", "gradle"):
            if getattr(self, name) and name in modes:
                self.codex_args += ["-c", "sandbox_workspace_write.network_access=true"]
                return

    # ---- prompts and argv ----
    def opted_in(self, mode: str) -> bool:
        return mode in self.loopback_modes.splitlines()

    def codex_footer(self, run_id: str) -> str:
        """Compose the Codex prompt footer with offline cache instructions.

        Args:
            run_id: Worker task/run ID for callback and warm instructions.

        Returns:
            Prompt footer text appended after the task prompt.
        """
        text = FOOTER(run_id)
        notes: list[str] = []
        if self.gradle:
            if self.opted_in("gradle"):
                notes.append(
                    "This Gradle session has full network access (opt-in); still run Gradle with --offline and use "
                    "agent-netcheck for any PM-approved cache-warming check."
                )
            else:
                notes.append(
                    "This is a no-network Gradle session: run Gradle with --offline and use agent-netcheck for any "
                    "PM-approved cache-warming check."
                )
        if self.go:
            notes.append(go_env.go_prompt_note(run_id, full_network=self.opted_in("go")))
        if self.pnpm:
            notes.append(
                f"For pnpm, work offline: run pnpm install --offline. If a dependency is missing from the cache, run "
                f'agent-ask {run_id} "warm pnpm <dir relative to ROOT>" and wait for the answer — never try the '
                "network."
            )
        if self.flutter:
            notes.append(
                "For Flutter, work offline: run flutter pub get --offline. If a package is missing, run agent-ask "
                f'{run_id} "warm flutter <dir relative to ROOT>" and wait — never try the network.'
            )
        if self.npm:
            notes.append(
                "For npm, work offline: run npm ci --offline. If a dependency is missing from the cache, run "
                f'agent-ask {run_id} "warm npm <dir relative to ROOT>" and wait for the answer — never try the network.'
            )
        if not notes:
            return text
        marker = "\nLarge output (JSON"
        index = text.find(marker)
        extra = "".join("\n" + note for note in notes)
        return text + extra if index < 0 else text[:index] + extra + text[index:]

    def compose_prompt(self, o: Options) -> str:
        prompt = o.prompt
        if self.addendum_tool and not o.resume:
            extra = ADDENDUM(self, o)
            if extra:
                prompt += "\n\n" + extra
        return prompt + self.codex_footer(o.id)

    def cache_flags(self) -> str:
        return ",".join(name for name in ("gradle", "go", "pnpm", "flutter", "npm") if getattr(self, name))

    def agent_run_args(self, o: Options) -> list[str]:
        args = [o.id]
        if o.resume or self.failover_append():
            args.append("--append")
        if o.role:
            args += ["--role", o.role]
        args += [
            "--minutes",
            o.minutes,
            "--model",
            o.model,
            "--effort",
            o.effort,
            "--sandbox",
            self.sandbox,
            "--launcher",
            LABEL,
        ]
        if self.jail_request:
            args.append("--jail")
        if o.provider:
            args += ["--provider", o.provider]
        flags = self.cache_flags()
        if flags:
            args += ["--flags", flags]
        return args + ["--", "codex", *self.worker_argv(o, self.compose_prompt(o))]

    def worker_argv(self, o: Options, prompt: str) -> list[str]:
        args = list(self.codex_args)
        if o.resume:
            args += ["resume", o.resume]
        args.append(prompt)
        return args

    # ---- post-run ----
    def finish(self, o: Options, status: int) -> int:
        self.cleanup_proxy()
        result_path = os.path.join(self.private_dir, "result.out")
        self.normalize_result(result_path)
        try:
            with open(result_path, "rb") as handle:
                data = handle.read()
        except OSError:
            data = b""
        logs = self.logs_required()
        if self.failover_append():
            if not logs.append(o.id + ".out", data):
                raise Exit(3)
        elif not logs.write(o.id + ".out", data):
            self.err_fn(f"agent-codex: refusing to publish {o.id}.out")
            raise Exit(3)
        if status == 124:
            self.append_killed(o)
        self.append_usage(o)
        return status

    def normalize_result(self, path: str) -> None:
        try:
            if not os.path.isfile(path):
                with open(path, "wb"):
                    pass
                return
            with open(path, "rb") as handle:
                handle.seek(0, os.SEEK_END)
                if handle.tell() == 0:
                    return
                handle.seek(-1, os.SEEK_END)
                last = handle.read(1)
            if last != b"\n":
                with open(path, "ab") as handle:
                    handle.write(b"\n")
        except OSError:
            pass

    def append_killed(self, o: Options) -> None:
        killed = self.logs_required().read(o.id + ".killed")
        if killed is None:
            return
        first = _text(killed).split("\n", 1)[0]
        if first and not self.logs_required().append(o.id + ".out", _bytes(f"KILLED: {first}\n")):
            raise Exit(3)

    def append_usage(self, o: Options) -> None:
        if not os.path.isfile(self.lib_fn("usage.py")):
            return
        logs = self.logs_required()
        registry = self.store_required().run_path(o.id)
        log_data = logs.read(o.id + ".log")
        line = ""
        if log_data is not None:
            args = ["codex", "--log", "-", "--model", o.model, "--registry", registry]
            if o.provider:
                args += ["--provider", o.provider]
            result = self.py_fn("usage.py", *args, stdin=log_data, stdout=CAPTURE, stderr=DEVNULL)
            line = _text(result.stdout).rstrip("\n") if result.code == 0 else ""
        line = line or "usage: unavailable (no log)"
        logs.append(o.id + ".out", _bytes(line + "\n"))
        if os.path.isfile(self.lib_fn("ledger.py")):
            self.py_fn("ledger.py", "append", os.path.join(self.root or "", "build", "logs"), o.id, line, registry)

    def finished(self) -> None:
        self.cleanup_proxy()
        if self.private_dir:
            shutil.rmtree(self.private_dir, ignore_errors=True)
            self.private_dir = ""
