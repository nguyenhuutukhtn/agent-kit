"""WorkerProvider: the shared launcher flow (template method) behind bin/agent-<worker>.

main() runs the steps in a fixed order; an adapter overrides only the hooks that differ (see docs/ARCHITECTURE.md,
"Worker core"). Every external effect goes through the ports in Context, so unit tests drive the whole flow with fakes.

Exit codes: 2 usage / bad flag, 3 not in agents.allowed or a build/logs write failed, 75 run refused by agent-run
(nothing written), 124 wall-clock kill and any other worker status pass through unchanged.
"""

from __future__ import annotations

import json
import os
import re
import sys
from collections.abc import Mapping
from dataclasses import dataclass, field
from typing import Any, Callable, Optional, cast

from agentkit.ports.worker import CAPTURE, DEVNULL
from agentkit.shared.run_record import RunRecord

ID_RE = re.compile(r"[A-Za-z0-9._-]+")
PROVIDER_RE = re.compile(r"[a-z0-9][a-z0-9_-]*")
SESSION_RE = re.compile(r"^[A-Za-z0-9._-]+$")
ROLES = ("coding", "review", "qc", "research")
EFFORTS = ("low", "high", "max")
RESUME_MARKER = "--- agent-run resume "

_FOOTER = (
    "\n\nCheck the PM inbox only by prefixing a command you already run: agent-ask {id} --inbox; <command> — at the start,"
    " before Verify, and before the report; never as a call on its own (new notes = instructions).\nMissing information?"
    " Run: agent-ask {id} \"<question>\" and use its answer instead of guessing."
    "\nLarge output (JSON, logs, long lists): filter it with a short python3 or jq command that prints only what you need;"
    " never read it raw."
    "\nDo not read PM state files: STATUS.md, HISTORY.md, token_log.md, scorecard.jsonl."
    "\nReading code: locate with grep -n (or rg -n) first, then read at most about 150 lines per sed -n range; never cat a"
    " file over 16 KB."
    "\nBefore writing new code, reuse what the repo, the standard library or the platform already provides; write the"
    " minimum the brief needs, never cutting validation, error handling or tests."
)


def footer(run_id):
    """Callback-channel text appended to every worker prompt."""
    return _FOOTER.format(id=run_id)


def record_extra(env: Mapping[str, str], extra: Mapping[str, object] | None = None) -> str:
    """AGENT_RUN_RECORD_EXTRA JSON with the attached flag merged into adapter fields.

    Args:
        env: worker environment mapping; AGENT_RUN_ATTACHED=1 marks attached mode.
        extra: adapter-specific mapping to merge over any existing record extra.

    Returns:
        JSON object text for AGENT_RUN_RECORD_EXTRA.
    """
    mapping: dict[str, Any] = {}
    raw = env.get("AGENT_RUN_RECORD_EXTRA")
    if raw:
        try:
            existing: object = json.loads(raw)
        except ValueError:
            existing = None
        if isinstance(existing, dict):
            mapping.update(cast("dict[str, Any]", existing))
    if extra:
        mapping.update(extra)
    mapping["attached"] = env.get("AGENT_RUN_ATTACHED") == "1"
    return json.dumps(mapping, ensure_ascii=True, separators=(",", ":"))


def last_session(log_text):
    """Last valid `session: <id>` line of a run log, or ''."""
    last = ""
    for line in log_text.replace("\r\n", "\n").replace("\r", "\n").split("\n"):
        if line.startswith("session: "):
            candidate = line[len("session: "):].strip()
            if candidate and SESSION_RE.match(candidate):
                last = candidate
    return last


def current_run_text(log_bytes):
    """Only what the latest run printed: the log after the last agent-run resume marker."""
    lines = log_bytes.decode("utf-8", "replace").splitlines()
    start = 0
    for index, line in enumerate(lines):
        if line.startswith(RESUME_MARKER):
            start = index + 1
    return "".join(line + "\n" for line in lines[start:])


def _text(data):
    return data.decode("utf-8", "surrogateescape")


def _bytes(text):
    return text.encode("utf-8", "surrogateescape")


class Exit(Exception):
    def __init__(self, code):
        super().__init__(code)
        self.code = code


@dataclass
class Options:
    id: str
    original: list
    prompt: str = ""
    role: str = ""
    resume: str = ""
    resume_requested: str = ""
    effort: str = ""
    model: str = ""
    minutes: str = "20"
    provider: str = ""
    providers: str = ""
    base: str = ""
    effort_set: bool = False
    model_set: bool = False
    minutes_set: bool = False


@dataclass
class Context:
    runner: object            # ports.worker.ProcessRunner
    clock: object             # ports.worker.Clock
    env: dict                 # environment for every child; adapters export into it
    script_root: str          # checkout (or install) root: <script_root>/lib, <script_root>/bin
    self_path: str            # absolute path of the wrapper that started this flow
    store_factory: Callable   # runs_dir -> ports.worker.StateStore
    logs_factory: Callable    # (root, safefile_path) -> ports.worker.LogFiles
    out: object = None
    err: object = None
    chdir: Callable = os.chdir
    pid: int = field(default_factory=os.getpid)


@dataclass(frozen=True)
class Row:
    """One registry row: an adapter class plus the values that make it this worker."""
    adapter: type
    agent: str
    env: tuple[tuple[str, str], ...] = ()  # (name, value) exported before anything runs
    preset: tuple[str, ...] = ()            # args inserted after <ID>
    gate_first: bool = False  # root + agents.allowed before parsing the flags
    relaunch: Optional[str] = None  # command a failover attempt re-runs (default: the wrapper itself)


class WorkerProvider:
    label = ""               # message prefix and agent-run --launcher value
    flags = ("--role", "--resume", "--effort", "--model", "--minutes", "--provider", "--providers")
    addendum_tool = None     # models.py addendum --tool value; None: no registry addendum
    supports_resume = False  # resume step: `last` lookup + carry-over from the RunRecord
    post_run = True          # False: exec agent-run and stop (no session, usage or markers)
    usage_kind = None        # usage.py subcommand for the per-run usage line
    tokencap = False         # token-cap check + notify after a run with a session

    def __init__(self, ctx, row):
        self.ctx, self.row, self.env = ctx, row, ctx.env
        self.agent = row.agent
        self.out = ctx.out or sys.stdout
        self.err_stream = ctx.err or sys.stderr
        self.root = None
        self.logs = None
        self.store = None
        self.carried = {}
        self.before_json = ""
        self.gated = False

    # ---- small helpers ----
    def say(self, text):
        self.out.write(text + "\n")
        self.out.flush()

    def err(self, text):
        self.err_stream.write(text + "\n")
        self.err_stream.flush()

    def run(self, argv, **kw):
        return self.ctx.runner.run(argv, env=self.env, **kw)

    def lib(self, name):
        path = os.path.join(self.ctx.script_root, "lib", name)
        if os.path.isfile(path):
            return path
        home = self.env.get("HOME", "")
        return os.path.join(self.env.get("AGENT_KIT_LIB") or os.path.join(home, ".local/share/agent-kit/lib"), name)

    def py(self, name, *args, **kw):
        return self.run([sys.executable, self.lib(name)] + list(args), **kw)

    def runs_dir(self):
        return self.env.get("AGENT_RUNS_DIR") or os.path.join(self.env.get("HOME", ""), ".agent-runs")

    def must(self, ok):
        if not ok:
            raise Exit(3)

    # ---- template method ----
    def main(self, args):
        try:
            return self._main(list(args))
        except Exit as stop:
            return stop.code
        finally:
            self.finished()

    def _main(self, args):
        """Run the fixed worker flow after attaching the record-extra environment.

        Args:
            args: launcher arguments after the executable name.
        """
        env = cast("dict[str, str]", self.env)
        row = cast(Row, self.row)
        env.update(dict(row.env))
        env["AGENT_RUN_RECORD_EXTRA"] = record_extra(cast("Mapping[str, str]", env))
        if self.row.gate_first:
            self.resolve_root()
            self.allow_gate()
        o = self.parse_args(args[:1] + list(self.row.preset) + args[1:])
        if self.root is None:
            self.resolve_root()
        self.before_gate()
        if not self.gated:
            self.allow_gate()
        code = self.prepare(o)
        if code is not None:
            return code
        if o.resume and self.supports_resume:
            self.resume(o)
        self.configure(o)
        self.snapshot_usage(o)
        self.worker_env(o)
        argv = ["agent-run"] + self.agent_run_args(o)
        if not self.post_run:
            return self.ctx.runner.exec(argv, env=self.env)
        status = self.run(argv).code
        if self.run_refused(o, cast(int, status)):  # agent-run refused: nothing written yet, .log/.out untouched
            self.drop_before()
            return 75
        return self.finish(o, status)

    # ---- steps (shared) ----
    def parse_args(self, args):
        """Strict parser: every flag takes a non-empty value; the first non-flag is the prompt."""
        run_id = args[0]
        if not ID_RE.fullmatch(run_id):
            self.err("bad ID: %s" % run_id)
            raise Exit(2)
        o = Options(id=run_id, original=list(args))
        rest = args[1:]
        while rest and rest[0].startswith("--"):
            flag = rest[0]
            if len(rest) < 2 or not rest[1]:
                self.err("missing value for %s" % flag)
                raise Exit(2)
            if flag not in self.flags:
                self.err("unknown flag %s" % flag)
                raise Exit(2)
            self.set_flag(o, flag, rest[1])
            rest = rest[2:]
        if not rest:
            self.say("no prompt")
            raise Exit(2)
        o.prompt = rest[0]
        return o

    def set_flag(self, o, flag, value):
        key = flag[2:]
        if key == "role" and value not in ROLES:
            self.err("invalid role: %s" % value)
            raise Exit(2)
        if key == "effort" and value not in EFFORTS:
            self.err("invalid effort: %s" % value)
            raise Exit(2)
        setattr(o, key, value)
        if key == "resume":
            o.resume_requested = value
        if key in ("effort", "model", "minutes"):
            setattr(o, key + "_set", True)

    def resolve_root(self):
        result = self.run(["agent-kit", "root"], stdout=CAPTURE)
        if result.code != 0:
            raise Exit(result.code)
        self.root = _text(result.stdout).rstrip("\n")
        self.logs = self.ctx.logs_factory(self.root, self.lib("safefile.py"))
        self.store = self.ctx.store_factory(self.runs_dir())

    def allow_gate(self):
        result = self.run(["agent-kit", "config", "agents.allowed"], stdout=CAPTURE)
        if result.code != 0 or self.agent not in _text(result.stdout).split("\n"):
            self.err("agent-%s: not in agents.allowed for %s" % (self.agent, self.root))
            raise Exit(3)
        self.gated = True

    def resume(self, o):
        """Resolve `--resume last` and carry model/effort/cap/provider of the first run when not given again."""
        if o.resume == "last":
            data = self.logs.read(o.id + ".log")
            o.resume = last_session(_text(data)) if data is not None else ""
            if not o.resume:
                self.err("%s: no session recorded for %s" % (self.label, o.id))
                raise Exit(2)
        record = self.store.load_run(o.id)
        if not record.belongs_to(self.root):
            self.err("%s: ignoring registry of %s from another repo (%s)" % (self.label, o.id, record.cwd))
            record = RunRecord()
        self.carried = record.carried()
        effort, cap, provider = self.carried["effort"], self.carried["capMinutes"], self.carried["provider"]
        if not o.effort_set and effort in EFFORTS:
            o.effort = effort
        if not o.minutes_set and re.fullmatch(r"[0-9]+", cap) and int(cap) > 0:
            o.minutes = str(int(cap))
        if not o.provider and provider:
            if not PROVIDER_RE.fullmatch(provider):
                self.err("%s: provider %s: invalid name" % (self.label, provider))
                raise Exit(2)
            o.provider = provider

    def snapshot_usage(self, o):
        """Cumulative session usage before a resume, so the after-run line reports only this run's delta."""
        usage = self.lib("usage.py")
        if not (o.resume and self.usage_kind and os.path.isfile(usage)):
            return
        tmp = os.path.join(self.runs_dir(), "tmp")
        try:
            os.makedirs(tmp, exist_ok=True)
        except OSError:
            pass
        path = os.path.join(tmp, "usage.%s.before.%d" % (o.id, self.ctx.pid))
        if self.py("usage.py", "snapshot", "--root", self.root, "--session", o.resume, "--out", path,
                   stderr=DEVNULL).code == 0:
            self.before_json = path
        else:
            self._remove(path)

    def drop_before(self):
        if self.before_json:
            self._remove(self.before_json)

    @staticmethod
    def _remove(path):
        try:
            os.remove(path)
        except OSError:
            pass

    def addendum(self, o):
        """Registry prompt addendum from models.py ('' when disabled or the helper fails)."""
        if self.env.get("AGENT_KIT_NO_ADDENDUM") == "1":
            return ""
        result = self.py("models.py", "addendum", "--tool", self.addendum_tool, "--model", o.model, "--provider",
                         o.provider, "--role", o.role, stdout=CAPTURE, stderr=CAPTURE)
        output = _text(result.stdout)
        output = output[:-1] if output.endswith("\n") else output
        first = _text(result.stderr).rstrip("\n").split("\n")[0]
        if result.code != 0:
            self.err("%s: registry addendum skipped: %s" % (self.label, first))
            return ""
        if not output:
            return ""
        name = first[len("addendum: "):] if first.startswith("addendum: ") else first
        self.err("%s: addendum %s (%d chars)" % (self.label, name, len(output)))
        return output.rstrip("\n")

    def compose_prompt(self, o):
        prompt = o.prompt
        if self.addendum_tool and not o.resume:
            extra = self.addendum(o)
            if extra:
                prompt += "\n\n" + extra
        return prompt + footer(o.id)

    def agent_run_args(self, o):
        args = [o.id] + (["--role", o.role] if o.role else []) + ["--minutes", o.minutes]
        return args + self.run_flags(o) + ["--jail", "--"] + self.worker_argv(o, self.compose_prompt(o))

    def failover_append(self):
        return (self.env.get("AGENT_KIT_FAILOVER_APPEND") or "0") == "1"

    def finish(self, o, status):
        session = self.detect_session(o, status)
        if session:
            self.must(self.logs.append(o.id + ".log", _bytes("session: %s\n" % session)))
        self.publish_out(o)
        self.after_publish(o, status)
        self.record_usage(o, session)
        if self.tokencap and session:
            self.check_tokencap(o)
        return status

    def publish_out(self, o):
        """<ID>.out = the whole log; a failover attempt appends only its own run to the earlier attempts."""
        data = self.logs.read(o.id + ".log")
        if self.failover_append():
            text = current_run_text(data) if data is not None else ""
            ok = self.logs.append(o.id + ".out", text.encode("utf-8"))
        else:
            ok = self.logs.write(o.id + ".out", data or b"")
        self.must(ok and data is not None)

    def record_usage(self, o, session):
        """One usage line per run in <ID>.out plus the per-run ledger; never changes the exit status."""
        if not os.path.isfile(self.lib("usage.py")):
            return
        line = ""
        registry = self.store.run_path(o.id)
        if session:
            args = ["--root", self.root, "--session", session, "--registry", registry]
            args += (["--before", self.before_json] if self.before_json else [])
            args += (["--provider", o.provider] if o.provider else [])
            result = self.py("usage.py", self.usage_kind, *args, stdout=CAPTURE, stderr=DEVNULL)
            line = _text(result.stdout).rstrip("\n") if result.code == 0 else ""
        self.drop_before()
        line = line or "usage: unavailable (no session)"
        self.logs.append(o.id + ".out", _bytes(line + "\n"))
        if os.path.isfile(self.lib("ledger.py")):
            self.py("ledger.py", "append", os.path.join(self.root, "build/logs"), o.id, line, registry)

    def check_tokencap(self, o):
        result = self.run(["agent-kit", "config", "pm.pm_dir"], stdout=CAPTURE, stderr=DEVNULL)
        pm_dir = _text(result.stdout).rstrip("\n") if result.code == 0 else "docs"
        if not pm_dir.startswith("/"):
            pm_dir = self.root + "/" + pm_dir
        result = self.py("tokencap.py", "check", "--registry", self.store.run_path(o.id), "--scorecard",
                         pm_dir + "/scorecard.jsonl", stdout=CAPTURE, stderr=DEVNULL)
        note = _text(result.stdout).rstrip("\n")
        if not note:
            return
        self.err(note)
        self.logs.append(o.id + ".pm", _bytes("%s %s\n" % (self.ctx.clock.stamp(), note)))
        notifier = os.path.join(self.ctx.script_root, "bin", "agent-notify")
        if not os.access(notifier, os.X_OK):
            notifier = _which("agent-notify", self.env.get("PATH", ""))
        if notifier:
            self.ctx.runner.spawn([notifier, o.id, note, "--level", "warn"], env=self.env)

    # ---- hooks (adapters override what differs) ----
    def run_refused(self, o: Options, status: int) -> bool:
        """True when a refused run (75) ends here without publishing anything."""
        return status == 75

    def finished(self) -> None:
        """Cleanup after every exit of main (adapter temporary state)."""

    def before_gate(self):
        """Runs after the root is known, before the agents.allowed gate."""

    def prepare(self, o):
        """First adapter step; return an exit code to stop the flow there."""
        return None

    def configure(self, o):
        """After the resume step: provider profile, model choice."""

    def worker_env(self, o):
        """Export what the worker CLI reads from the environment."""

    def run_flags(self, o):
        """agent-run flags after --minutes (launcher, registry model/effort/provider, --append)."""
        return ["--launcher", self.label]

    def worker_argv(self, o, prompt):
        raise NotImplementedError

    def detect_session(self, o, status):
        """Session id of this run ('' = none)."""
        return ""

    def after_publish(self, o, status):
        """Markers and provider bookkeeping after <ID>.out is published."""


def _which(name, path):
    for directory in path.split(os.pathsep):
        candidate = os.path.join(directory or ".", name)
        if os.path.isfile(candidate) and os.access(candidate, os.X_OK):
            return candidate
    return ""
