"""DeepSeek (deepcode CLI) adapter; also the glm registry row (same flow, preset model).

Declares what only deepcode has: provider profiles and failover (lib/provider.py), the ~/.deepcode session scan,
KILLED/FAILED markers and provider strikes. The shared flow is agentkit.adapters.workers.base.
"""

from __future__ import annotations

import hashlib
import os
import re
import shlex

from agentkit.adapters.workers.base import Exit, WorkerProvider, current_run_text
from agentkit.adapters.workers.deepseek_failover import failover, failure_kind
from agentkit.ports.worker import CAPTURE, STDOUT

LABEL = "agent-deepseek"
PROVIDERS_RE = re.compile(r"[a-z0-9][a-z0-9_-]*(,[a-z0-9][a-z0-9_-]*)*")
PROVIDER_ERRORS = ("Execution failed: HTTP 5", "HTTP 429", "Request timed out",
                   "Execution failed before a session was created")
SCAN_BYTES = 256 * 1024


def find_session(home, root, started, marker):
    """Newest deepcode session file of root written since `started` that carries this run's footer marker."""
    projects = os.path.join(home, ".deepcode", "projects")
    names = [root.replace("/", "-"),
             os.path.basename(root) + "-" + hashlib.sha256(os.fsencode(root)).hexdigest()[:16]]
    best = None
    for name in names:
        directory = os.path.join(projects, name)
        try:
            entries = os.listdir(directory)
        except OSError:
            continue
        for entry in entries:
            if not entry.endswith(".jsonl"):
                continue
            path = os.path.join(directory, entry)
            try:
                mtime = os.stat(path).st_mtime
            except OSError:
                continue
            if mtime < started:
                continue
            try:
                with open(path, "rb") as handle:
                    content = handle.read(SCAN_BYTES)
            except OSError:
                content = b""
            # Only the session this run wrote carries the footer; another fresh file belongs to another run.
            if os.fsencode(marker) not in content:
                continue
            if best is None or mtime > best[0]:
                best = (mtime, entry[:-6])
    return best[1] if best else ""


def run_failed_text(run_text, elapsed, status):
    """FAILED marker text for a run that created a session and then failed."""
    failure_class = "provider error (retryable)" if any(p in run_text for p in PROVIDER_ERRORS) else "local failure"
    errors = [line.strip() for line in run_text.splitlines() if line.strip().startswith("Execution failed")]
    detail = errors[-1][:160] if errors else "no error line in log"
    return "deepcode run failed after %ss exit %s (%s): %s" % (elapsed, status, failure_class, detail)


def resume_start_failure(run_text):
    if "Execution failed before a session was created." in run_text:
        return "deepcode resume failed (no session created)"
    if "No saved session found" in run_text:
        return "deepcode resume failed (unknown session)"
    return ""


def parse_provider_env(text):
    """NAME=value pairs printed (shell-quoted) by `provider.py env`."""
    pairs = {}
    for token in shlex.split(text):
        name, sep, value = token.partition("=")
        if sep:
            pairs[name] = value
    return pairs


class DeepseekProvider(WorkerProvider):
    label = LABEL
    addendum_tool = "deepseek"   # glm keeps --tool deepseek (unchanged quirk)
    supports_resume = True
    usage_kind = "deepcode"
    tokencap = True

    def before_gate(self):
        self.agent = self.env.pop("AGENT_DEEPSEEK_AGENT", "") or self.agent

    def provider_helper(self, *args, **kw):
        return self.py("provider.py", *args, **kw)

    def prepare(self, o):
        try:
            self.ctx.chdir(self.root)  # deepcode keys its session dir on cwd
        except OSError as error:
            self.err("%s: cd: %s: %s" % (LABEL, self.root, error.strerror))
            raise Exit(2)
        self.started = int(self.ctx.clock.now())
        if o.providers and o.provider:
            self.err("%s: --provider and --providers are mutually exclusive" % LABEL)
            raise Exit(2)
        if o.providers and not PROVIDERS_RE.fullmatch(o.providers):
            self.err("%s: invalid providers list" % LABEL)
            raise Exit(2)
        if o.providers and not o.resume:
            return failover(self, o)
        return None

    def configure(self, o):
        if o.provider == "default":
            o.provider = ""
        name = o.provider or "default"
        if o.resume and o.providers:
            down = self.provider_helper("status", "--name", name).code
            if down == 3:
                message = "provider %s down; cannot resume on it" % name
                self.must(self.logs.append(o.id + ".out", (message + "\n").encode()))
                self.err(message)
                raise Exit(75)
            if down != 0:
                raise Exit(down)
        if self.provider_helper("allowed", "--name", name).code != 0:
            self.err("%s: provider %s: not allowed in this repo" % (LABEL, name))
            raise Exit(2)
        provider_model = ""
        if o.provider:
            # The key reaches the worker only through the environment: never argv, a log line or the registry.
            for key in ("AGENT_KIT_PROVIDER_BASE_URL", "AGENT_KIT_PROVIDER_MODEL", "AGENT_KIT_PROVIDER_KEY"):
                self.env.pop(key, None)
            result = self.provider_helper("env", "--name", o.provider, "--kind", "deepseek", "--label", LABEL,
                                          stdout=CAPTURE)
            if result.code != 0:
                raise Exit(2)
            values = parse_provider_env(result.text)
            self.env["DEEPCODE_BASE_URL"] = values.get("AGENT_KIT_PROVIDER_BASE_URL", "")
            self.env["DEEPCODE_API_KEY"] = values.get("AGENT_KIT_PROVIDER_KEY", "")
            provider_model = values.get("AGENT_KIT_PROVIDER_MODEL", "")
        # The first run's model belongs to the first run's provider; another provider brings its own model.
        carried_model = self.carried.get("model", "")
        if not o.model_set and carried_model and o.provider == self.carried.get("provider", ""):
            o.model, o.model_set = carried_model, True
        elif not o.model_set and provider_model:
            o.model, o.model_set = provider_model, True

    def worker_env(self, o):
        # deepcode reads only DEEPCODE_* (prefix stripped); bare names are cleared for clarity
        for key in ("REASONING_EFFORT", "MODEL", "DEEPCODE_REASONING_EFFORT", "DEEPCODE_MODEL"):
            self.env.pop(key, None)
        if o.effort:
            self.env["DEEPCODE_REASONING_EFFORT"] = o.effort
        if o.model:
            self.env["DEEPCODE_MODEL"] = o.model
        self.out_offset = 0
        if self.failover_append():
            self.out_offset = len(self.logs.read(o.id + ".out", quiet=True) or b"")
        elif o.resume_requested:
            self.out_offset = len(self.logs.read(o.id + ".log", quiet=True) or b"")

    def run_flags(self, o):
        flags = ["--launcher", LABEL]
        flags += (["--model", o.model] if o.model else []) + (["--effort", o.effort] if o.effort else [])
        flags += ["--provider", o.provider] if o.provider else []
        return flags + (["--append"] if o.resume_requested or self.failover_append() else [])

    def worker_argv(self, o, prompt):
        return ["deepcode", "-x"] + (["-r", o.resume] if o.resume else []) + ["-p", prompt]

    def current_run(self, o):
        data = self.logs.read(o.id + ".log")
        return current_run_text(data) if data is not None else ""

    def detect_session(self, o, status):
        start_failed = resume_start_failure(self.current_run(o)) if o.resume and status != 0 else ""
        session = "" if start_failed else o.resume
        if not session and not start_failed:
            home = self.env.get("HOME") or os.path.expanduser("~")
            session = find_session(home, self.root, self.started, "agent-ask %s --inbox" % o.id)
        failed = status not in (0, 124)  # a wall-clock kill gets its KILLED marker instead
        if not session and not start_failed and failed:
            start_failed = "deepcode start failed (no session created)"
        self.failed_marker = start_failed
        if failed and not start_failed and session:
            elapsed = max(0, int(self.ctx.clock.now()) - self.started)
            self.failed_marker = run_failed_text(self.current_run(o), elapsed, status)
        return session

    def after_publish(self, o, status):
        if status != 0:
            data = self.logs.read(o.id + ".out", quiet=True) or b""
            kind = failure_kind(data[self.out_offset:].decode("utf-8", "surrogateescape"))
            if kind:
                self.provider_helper("strike", "--name", o.provider or "default", "--reason", kind, "--label", LABEL)
        if status == 124:
            killed = self.logs.read(o.id + ".killed")
            if killed is not None:
                message = killed.decode("utf-8", "surrogateescape").rstrip("\n").split("\n")[0]
                self.must(self.logs.append(o.id + ".out", ("KILLED: %s\n" % message).encode("utf-8", "surrogateescape")))
        if self.failed_marker:
            self.must(self.logs.append(o.id + ".out", ("FAILED: %s\n" % self.failed_marker).encode("utf-8", "replace")))

    def probe(self, name):
        result = self.provider_helper("probe", "--kind", "deepseek", "--name", name, "--label", LABEL,
                                      stdout=CAPTURE, stderr=STDOUT)
        return result.code, result.text.rstrip("\n")

