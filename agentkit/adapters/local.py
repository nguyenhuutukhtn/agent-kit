"""Real port implementations: subprocesses, the system clock, safe build/logs files, file run records."""
from __future__ import annotations

import os
import subprocess
import sys
import time
from collections.abc import Sequence

from agentkit.ports.worker import CAPTURE, DEVNULL, INHERIT, STDOUT, ProcessHandle, ProcessResult
from agentkit.shared import procs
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

    def start(self, argv: Sequence[str], *, env: dict[str, str], new_session: bool = False) -> ProcessHandle:
        """Start a supervised child on /dev/null streams and return its handle."""
        sys.stdout.flush()
        sys.stderr.flush()
        process = subprocess.Popen(list(argv), env=env, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                   stderr=subprocess.DEVNULL, start_new_session=new_session)
        return LocalProcessHandle(process, new_session)

    def exec(self, argv, *, env):
        sys.stdout.flush()
        sys.stderr.flush()
        try:
            os.execvpe(argv[0], list(argv), env)
        except OSError:
            return self._missing(argv).code
        return 127  # not reached


def _shell_code(code: int | None) -> int | None:
    if code is None:
        return None
    return code if code >= 0 else 128 - code


class LocalProcessHandle:
    """ProcessHandle around a subprocess.Popen started by SubprocessRunner.start."""

    def __init__(self, process: subprocess.Popen[bytes], new_session: bool) -> None:
        """Wrap process and remember whether a new session was requested."""
        self._process = process
        self._new_session = new_session

    @property
    def pid(self) -> int:
        """The process id."""
        return self._process.pid

    @property
    def new_session(self) -> bool:
        """Whether the process runs in its own session."""
        return self._new_session

    def poll(self) -> int | None:
        """Exit code in shell form, or None while running."""
        return _shell_code(self._process.poll())

    def wait(self, timeout: float | None = None) -> int | None:
        """Wait up to timeout seconds; None when the wait times out."""
        try:
            return _shell_code(self._process.wait(timeout=timeout))
        except subprocess.TimeoutExpired:
            return None

    def terminate_tree(self, grace: float = 5.0) -> None:
        """Terminate the process tree and reap this child."""
        procs.terminate_tree(self._process.pid, grace=grace)
        try:
            self._process.wait(timeout=grace + 2)
        except subprocess.TimeoutExpired:
            pass


class AttachedProcessHandle:
    """ProcessHandle for a pid that was started outside this process."""

    def __init__(self, pid: int) -> None:
        """Attach to pid and remember its create time identity."""
        self._pid = pid
        self._identity = procs.identity(pid)

    @property
    def pid(self) -> int:
        """The attached process id."""
        return self._pid

    @property
    def new_session(self) -> bool:
        """Attached processes were not started with a new session here."""
        return False

    def poll(self) -> int | None:
        """Return 0 once the process is gone, or None while it is alive."""
        if self._identity is None:
            return 0
        return None if procs.is_alive(self._pid, self._identity[1]) else 0

    def wait(self, timeout: float | None = None) -> int | None:
        """Wait up to timeout seconds for the process to disappear."""
        deadline = None if timeout is None else time.monotonic() + timeout
        while self.poll() is None:
            if deadline is not None:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    return None
                time.sleep(min(0.05, remaining))
            else:
                time.sleep(0.05)
        return self.poll()

    def terminate_tree(self, grace: float = 5.0) -> None:
        """Terminate the process tree when the attached process is still alive."""
        if self._identity is not None and procs.is_alive(self._pid, self._identity[1]):
            procs.terminate_tree(self._pid, grace=grace)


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
