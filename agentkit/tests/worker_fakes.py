"""Fake ports for the worker-flow unit tests: no real processes, files under a temp dir only, a fixed clock."""
import io
import os
import shutil
import tempfile

from agentkit.adapters.workers import registry
from agentkit.adapters.workers.base import Context
from agentkit.ports.worker import ProcessResult
from agentkit.shared.run_record import RunRecord

ROOT = "/repo"


def key(argv):
    """('provider.py', 'status') for python helpers, ('agent-kit', 'root'), ('agent-run',), ('notify',)..."""
    first = os.path.basename(argv[0])
    if first.startswith("python") and len(argv) > 1:
        return (os.path.basename(argv[1]),) + tuple(argv[2:3])
    if first == "agent-kit":
        return ("agent-kit",) + tuple(argv[1:3] if argv[1:2] == ["config"] else argv[1:2])
    return (first,)


class FakeRunner:
    def __init__(self):
        self.calls, self.spawned, self.execs = [], [], []
        self.rules = {
            ("agent-kit", "root"): ProcessResult(0, (ROOT + "\n").encode()),
            ("agent-kit", "config", "agents.allowed"): ProcessResult(0, b"deepseek\nglm\nqwen\n"),
            ("agent-kit", "config", "pm.pm_dir"): ProcessResult(0, b"docs\n"),
        }
        self.hooks = {}

    def on(self, k, code=0, out=b"", err=b"", hook=None):
        """Answer calls with key k; a hook(argv, env) runs first (e.g. to fake what agent-run writes)."""
        self.rules[k] = ProcessResult(code, out if isinstance(out, bytes) else out.encode(),
                                      err if isinstance(err, bytes) else err.encode())
        if hook:
            self.hooks[k] = hook
        return self

    def run(self, argv, *, env, stdin=None, stdout="inherit", stderr="inherit"):
        k = key(argv)
        self.calls.append((list(argv), dict(env), stdin))
        rule = self.rules.get(k) or self.rules.get(k[:1]) or ProcessResult(0)
        hook = self.hooks.get(k) or self.hooks.get(k[:1])
        if hook:
            replaced = hook(list(argv), env)
            if isinstance(replaced, ProcessResult):
                return replaced
        return rule

    def spawn(self, argv, *, env):
        self.spawned.append(list(argv))

    def exec(self, argv, *, env):
        self.execs.append((list(argv), dict(env)))
        return 0

    def called(self, k):
        return [c for c in self.calls if key(c[0])[:len(k)] == tuple(k)]


class FakeClock:
    def __init__(self, now=1000.0):
        self.t = now

    def now(self):
        return self.t

    def stamp(self):
        return "2026-12-26T10:00:00+0000"


class FakeLogs:
    def __init__(self):
        self.files, self.fail = {}, set()

    def read(self, name, *, quiet=False):
        return None if name in self.fail or name not in self.files else self.files[name]

    def append(self, name, data):
        if name in self.fail:
            return False
        self.files[name] = self.files.get(name, b"") + data
        return True

    def write(self, name, data):
        if name in self.fail:
            return False
        self.files[name] = data
        return True

    def text(self, name):
        return self.files.get(name, b"").decode()


class FakeStore:
    base: str

    def __init__(self) -> None:
        self.records: dict[str, dict[str, object]] = {}
        self.base = "/runs"

    def run_path(self, run_id: str) -> str:
        return os.path.join(self.base, run_id + ".run.json")

    def load_run(self, run_id: str) -> RunRecord:
        return RunRecord(dict(self.records.get(run_id, {})))


class Harness:
    """One launcher invocation against fakes. lib_files: helper scripts that 'exist' under <script_root>/lib."""

    def __init__(self, lib_files: tuple[str, ...] = ("safefile.py", "usage.py", "ledger.py", "provider.py",
                                                      "models.py", "tokencap.py", "quota.py"),
                 env: dict[str, str] | None = None):
        self.tmp = tempfile.mkdtemp(prefix="ak-worker-test.")
        self.home = os.path.join(self.tmp, "home")
        os.makedirs(os.path.join(self.tmp, "lib"))
        os.makedirs(self.home)
        source_lib = os.path.join(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))), "lib")
        for name in lib_files:
            source = os.path.join(source_lib, name)
            target = os.path.join(self.tmp, "lib", name)
            if os.path.isfile(source):
                shutil.copyfile(source, target)
            else:
                open(target, "w").close()
        self.runner, self.clock, self.logs, self.store = FakeRunner(), FakeClock(), FakeLogs(), FakeStore()
        self.out, self.err = io.StringIO(), io.StringIO()
        self.env = {"HOME": self.home, "PATH": "/nonexistent", "AGENT_KIT_NO_ADDENDUM": "1"}
        self.env.update(env or {})
        self.dirs = []

    def cleanup(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def context(self):
        return Context(runner=self.runner, clock=self.clock, env=self.env, script_root=self.tmp,
                       self_path=os.path.join(self.tmp, "bin", "agent-x"), store_factory=lambda runs: self.store,
                       logs_factory=lambda root, safefile: self.logs, out=self.out, err=self.err,
                       chdir=self.dirs.append, pid=4242)

    def launch(self, name, *args):
        self.provider = registry.create(name, self.context())
        return self.provider.main(list(args))

    def agent_run(self):
        """argv of the (single) agent-run call or exec."""
        calls = [c[0] for c in self.runner.called(("agent-run",))] + [e[0] for e in self.runner.execs]
        assert len(calls) == 1, calls
        return calls[0]

    def agent_run_env(self):
        return self.runner.called(("agent-run",))[0][1]

    def session_file(self, name, content, mtime=2000.0, legacy=False):
        """A deepcode session file of ROOT (hashed dir name, or the legacy dashed one)."""
        import hashlib
        dirname = ROOT.replace("/", "-") if legacy else "repo-" + hashlib.sha256(ROOT.encode()).hexdigest()[:16]
        directory = os.path.join(self.home, ".deepcode", "projects", dirname)
        os.makedirs(directory, exist_ok=True)
        path = os.path.join(directory, name + ".jsonl")
        with open(path, "w") as handle:
            handle.write(content)
        os.utime(path, (mtime, mtime))
        return path
