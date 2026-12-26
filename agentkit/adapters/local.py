"""Real port implementations: subprocesses, the system clock, safe build/logs files, file run records."""
import os
import subprocess
import sys
import time

from agentkit.ports.worker import CAPTURE, DEVNULL, INHERIT, STDOUT, ProcessResult
from agentkit.shared.run_record import RunRecord

_STREAMS = {INHERIT: None, CAPTURE: subprocess.PIPE, DEVNULL: subprocess.DEVNULL, STDOUT: subprocess.STDOUT}


class SubprocessRunner:
    def __init__(self, label):
        self.label = label  # prefix of the "command not found" message, like bash's script name

    def _missing(self, argv):
        sys.stderr.write("%s: %s: command not found\n" % (self.label, argv[0]))
        sys.stderr.flush()
        return ProcessResult(127)

    def run(self, argv, *, env, stdin=None, stdout=INHERIT, stderr=INHERIT):
        sys.stdout.flush()
        sys.stderr.flush()
        try:
            proc = subprocess.run(list(argv), env=env, input=stdin, stdout=_STREAMS[stdout], stderr=_STREAMS[stderr])
        except OSError:
            return self._missing(argv)
        return ProcessResult(proc.returncode if proc.returncode >= 0 else 128 - proc.returncode,
                             proc.stdout or b"", proc.stderr or b"")

    def spawn(self, argv, *, env):
        try:
            subprocess.Popen(list(argv), env=env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                             stderr=subprocess.DEVNULL)
        except OSError:
            pass

    def exec(self, argv, *, env):
        sys.stdout.flush()
        sys.stderr.flush()
        try:
            os.execvpe(argv[0], list(argv), env)
        except OSError:
            return self._missing(argv).code
        return 127  # not reached


class SystemClock:
    def now(self):
        return time.time()

    def stamp(self):
        return time.strftime("%Y-%m-%dT%H:%M:%S%z")


class SafeFileLogs:
    """build/logs access through lib/safefile.py (no symlink follow, atomic replace)."""

    def __init__(self, runner, env, safefile, root):
        self.runner, self.env, self.safefile, self.root = runner, env, safefile, root

    def _call(self, op, name, data=None, quiet=False):
        return self.runner.run([sys.executable, self.safefile, "--root", self.root, op, name], env=self.env,
                               stdin=data, stdout=CAPTURE if op == "read" else INHERIT,
                               stderr=DEVNULL if quiet else INHERIT)

    def read(self, name, *, quiet=False):
        result = self._call("read", name, quiet=quiet)
        return result.stdout if result.code == 0 else None

    def append(self, name, data):
        return self._call("append", name, data).code == 0

    def write(self, name, data):
        return self._call("write", name, data).code == 0


class FileRunStore:
    """~/.agent-runs (or $AGENT_RUNS_DIR) run.json records."""

    def __init__(self, runs_dir):
        self.runs_dir = runs_dir

    def run_path(self, run_id):
        return os.path.join(self.runs_dir, run_id + ".run.json")

    def load_run(self, run_id):
        try:
            with open(self.run_path(run_id), encoding="utf-8") as handle:
                return RunRecord.parse(handle.read())
        except (OSError, ValueError):
            return RunRecord()
