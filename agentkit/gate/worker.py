"""Worker loop, idle predicate, job execution and yield handling for the full gate."""

from __future__ import annotations

import contextlib
import fcntl
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
from dataclasses import dataclass

from agentkit.gate import core

Record = core.Record

TICKET_RE = re.compile(r"^(\d+)-(\d+)-(selftest|other)$")
ANSI_RE = re.compile(r"\x1b\[[0-9;]*m")
FAIL_RES = (
    re.compile(r"^\s*FAIL\s+(\S+)"),
    re.compile(r"^\s*FAILED\s+(\S+)"),
    re.compile(r"^\s*--- FAIL:\s+(\S+)"),
    re.compile(r"^\s*not ok \d+ - (.+?)\s*$"),
    re.compile(r"^\s*✖\s+(.+?)\s*$"),
)


@dataclass
class Attempt:
    yielded: bool
    returncode: int
    hostlock_wait: float


def env_float(name: str, default: float) -> float:
    try:
        return float(os.environ.get(name) or default)
    except ValueError:
        return default


def env_int(name: str, default: int) -> int:
    try:
        return int(os.environ.get(name) or default)
    except ValueError:
        return default


def sample_interval() -> float:
    return max(0.0, env_float("AGENT_GATE_SAMPLE_SECONDS", 10.0))


def poll_interval() -> float:
    value = env_float("AGENT_GATE_POLL_SECONDS", 5.0)
    return min(5.0, max(0.001, value))


def kill_grace() -> float:
    return max(0.0, env_float("AGENT_GATE_KILL_GRACE_SECONDS", 10.0))


def heavy_lock_free() -> bool:
    path = os.path.join(core.locks_dir(), "heavy.lock")
    if not os.path.exists(path):
        return True
    try:
        with open(path, "a+", encoding="utf-8") as handle:
            try:
                fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                return False
            fcntl.flock(handle, fcntl.LOCK_UN)
            return True
    except OSError:
        return False


def live_other_tickets() -> list[str]:
    queue = os.path.join(core.locks_dir(), "heavy.queue")
    try:
        entries = os.listdir(queue)
    except OSError:
        return []
    found: list[str] = []
    for entry in entries:
        match = TICKET_RE.fullmatch(entry)
        if match is None or match.group(3) == "selftest":
            continue
        if core.alive(int(match.group(2))):
            found.append(entry)
    return found


def other_ticket_present() -> bool:
    return bool(live_other_tickets())


def load_ok() -> bool:
    raw = os.environ.get("AGENT_GATE_LOADAVG")
    try:
        load = float(raw) if raw else os.getloadavg()[0]
    except (ValueError, OSError):
        load = 0.0
    cpus = env_int("AGENT_GATE_CPUS", os.cpu_count() or 1)
    return load <= 0.5 * max(1, cpus)


def is_idle_now() -> bool:
    return heavy_lock_free() and not other_ticket_present() and load_ok()


def wait_for_idle() -> None:
    interval = sample_interval()
    consecutive = 0
    while consecutive < 2:
        if is_idle_now():
            consecutive += 1
        else:
            consecutive = 0
        if consecutive < 2:
            time.sleep(max(interval, 0.001))


def build_job_command(full_cmd: str, use_ionice: bool | None = None) -> list[str]:
    if use_ionice is None:
        use_ionice = shutil.which("ionice") is not None
    command = ["nice", "-n", "10"]
    if use_ionice:
        command += ["ionice", "-c3"]
    return [*command, "bash", "-c", full_cmd]


def hostlock_command(full_cmd: str) -> list[str]:
    script = os.path.join(core.lib_dir(), "hostlock.py")
    return [sys.executable, script, "run", "heavy", "--", *build_job_command(full_cmd)]


def acquire_worker_lock() -> int | None:
    os.makedirs(core.queue_dir(), exist_ok=True)
    path = os.path.join(core.queue_dir(), "worker.lock")
    fd = os.open(path, os.O_RDWR | os.O_CREAT | os.O_APPEND, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        os.close(fd)
        return None
    return fd


def add_worktree(worktree: str, sha: str) -> tuple[str, str]:
    parent = tempfile.mkdtemp(prefix="agent-gate-")
    path = os.path.join(parent, "wt")
    result = subprocess.run(
        ["git", "-C", worktree, "worktree", "add", "--detach", path, sha],
        capture_output=True,
        text=True,
        errors="replace",
    )
    if result.returncode != 0:
        shutil.rmtree(parent, ignore_errors=True)
        raise RuntimeError(result.stderr.strip() or "git worktree add failed")
    return parent, path


def remove_worktree(worktree: str, parent: str, path: str) -> None:
    with contextlib.suppress(OSError):
        subprocess.run(
            ["git", "-C", worktree, "worktree", "remove", "--force", path],
            capture_output=True,
            text=True,
        )
    shutil.rmtree(parent, ignore_errors=True)


def job_env(rec: Record, status_path: str) -> dict[str, str]:
    env = dict(os.environ)
    for key in ("AGENT_HOSTLOCK_STATUS", "AGENT_HOSTLOCK_MAX_WAIT", "AGENT_HOSTLOCK_PARENT", "AGENT_HOSTLOCK_HELD"):
        env.pop(key, None)
    env.update(
        AGENT_HOSTLOCK_CLASS="selftest",
        AGENT_HOSTLOCK_LABEL=f"gate:{rec.get('id')}",
        AGENT_HOSTLOCK_STATUS=status_path,
        AGENT_NOTIFY="0",
    )
    base = rec.get("base")
    if isinstance(base, str) and base and base != "none":
        env["AGENT_TASK_BASE"] = base
    return env


def hostlock_wait(path: str) -> float:
    try:
        with open(path, encoding="utf-8") as handle:
            words = handle.read().split()
        return float(words[0])
    except (OSError, ValueError, IndexError):
        return 0.0


def monitor_job(proc: subprocess.Popen[bytes]) -> bool:
    poll = poll_interval()
    while proc.poll() is None:
        if other_ticket_present():
            return True
        with contextlib.suppress(subprocess.TimeoutExpired):
            proc.wait(timeout=poll)
    return False


def terminate_group(proc: subprocess.Popen[bytes], grace: float) -> None:
    with contextlib.suppress(ProcessLookupError):
        os.killpg(proc.pid, signal.SIGTERM)
    deadline = time.monotonic() + grace
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            try:
                os.killpg(proc.pid, 0)
            except ProcessLookupError:
                break
        time.sleep(0.02)
    with contextlib.suppress(ProcessLookupError):
        os.killpg(proc.pid, signal.SIGKILL)
    with contextlib.suppress(subprocess.TimeoutExpired):
        proc.wait(timeout=1)


def code_of(returncode: int | None) -> int:
    if returncode is None:
        return 1
    return 128 - returncode if returncode < 0 else returncode


def execute(rec: Record) -> Attempt:
    key = str(rec["key"])
    worktree = str(rec.get("worktree") or "")
    log = str(rec.get("log") or "")
    parent, temp = add_worktree(worktree, str(rec.get("sha") or ""))
    status_path = os.path.join(parent, "hostlock.status")
    command = hostlock_command(str(rec.get("command") or ""))
    try:
        os.makedirs(os.path.dirname(log), exist_ok=True)
        with open(log, "wb") as out:
            proc = subprocess.Popen(
                command,
                cwd=temp,
                stdin=subprocess.DEVNULL,
                stdout=out,
                stderr=subprocess.STDOUT,
                env=job_env(rec, status_path),
                start_new_session=True,
            )
            rec["job_pid"] = proc.pid

            def _set_job_pid(current: Record | None) -> Record | None:
                if current is None or current.get("state") != "running":
                    return None
                current["job_pid"] = proc.pid
                return current

            core.update_record(key, _set_job_pid)
            yielded = monitor_job(proc)
            if yielded:
                terminate_group(proc, kill_grace())
            else:
                proc.wait()
        return Attempt(yielded, code_of(proc.returncode), hostlock_wait(status_path))
    finally:
        remove_worktree(worktree, parent, temp)


def parse_failing(text: str) -> list[str]:
    found: list[str] = []
    for line in ANSI_RE.sub("", text).splitlines():
        for pattern in FAIL_RES:
            match = pattern.match(line)
            if match is None:
                continue
            name = match.group(1).strip()
            if name and name not in found:
                found.append(name)
            break
    return found


def log_failing(path: str) -> list[str]:
    try:
        with open(path, encoding="utf-8", errors="replace") as handle:
            return parse_failing(handle.read(4_000_000))
    except OSError:
        return []


def drop_reuse(common: str, key: str, check_key: str) -> None:
    if not common:
        return
    core.remove_reuse(common, key)
    core.remove_reuse(common, check_key)


def next_queued() -> Record | None:
    for rec in core.all_records():
        if rec.get("state") == "queued":
            return rec
    return None


def pending_poll_interval() -> float:
    return min(0.2, poll_interval())


def _claim_pending_token(
    token: tuple[str, object],
    events: dict[tuple[str, object], threading.Event],
    lock: threading.Lock,
) -> tuple[threading.Event, bool]:
    with lock:
        existing = events.get(token)
        if existing is not None:
            return existing, False
        event = threading.Event()
        events[token] = event
        return event, True


def report_pending(
    rec: Record,
    events: dict[tuple[str, object], threading.Event],
    lock: threading.Lock,
    wait: bool = False,
) -> None:
    key = str(rec.get("key") or "")
    if not key:
        return
    event, owned = _claim_pending_token((key, rec.get("enqueued_ns")), events, lock)
    if not owned:
        if wait:
            event.wait()
        return
    try:
        fresh = core.read_record(key)
        if fresh is None or fresh.get("state") != "queued":
            return
        if fresh.get("yields") or fresh.get("pr") is not None:
            return
        core.report_record(key, fresh)
    finally:
        event.set()


def report_all_pending(
    events: dict[tuple[str, object], threading.Event],
    lock: threading.Lock,
    stamps: dict[str, tuple[int, int, int]],
    stop: threading.Event | None = None,
) -> None:
    for rec in core.scan_queued_records(stamps):
        if stop is not None and stop.is_set():
            return
        report_pending(rec, events, lock)


def _pending_loop(
    stop: threading.Event,
    events: dict[tuple[str, object], threading.Event],
    lock: threading.Lock,
) -> None:
    interval = pending_poll_interval()
    stamps: dict[str, tuple[int, int, int]] = {}
    while not stop.is_set():
        with contextlib.suppress(OSError):
            report_all_pending(events, lock, stamps, stop)
        stop.wait(interval)


def claim(rec: Record) -> Record | None:
    key = str(rec.get("key") or "")
    if not key:
        return None

    def _claim(current: Record | None) -> Record | None:
        if current is None or current.get("state") != "queued":
            return None
        current.update(
            state="running",
            pid=os.getpid(),
            worker_pid=os.getpid(),
            started=core.now_iso(),
            ended=None,
            duration=None,
            exit_code=None,
            failing=[],
            job_pid=None,
            error=None,
        )
        return current

    fresh = core.update_record(key, _claim)
    if fresh is None:
        return None
    core.report_record(key, fresh)
    return fresh


def finish_error(rec: Record, message: str, elapsed: float) -> None:
    key = str(rec["key"])
    latest = core.read_record(key) or rec
    log = str(latest.get("log") or "")
    try:
        os.makedirs(os.path.dirname(log), exist_ok=True)
        with open(log, "a", encoding="utf-8") as handle:
            handle.write(message + "\n")
    except OSError:
        pass
    common = str(latest.get("repo") or "")
    check_key = str(latest.get("check_key") or key)
    drop_reuse(common, key, check_key)

    def _fail(current: Record | None) -> Record | None:
        target = current if current is not None else dict(latest)
        target.update(
            state="fail",
            ended=core.now_iso(),
            duration=round(elapsed, 3),
            exit_code=1,
            hostlock_wait=0.0,
            failing=[],
            job_pid=None,
            error=message,
        )
        return target

    saved = core.update_record(key, _fail)
    if saved is not None:
        core.report_record(key, saved)


def _apply_finish(target: Record, attempt: Attempt, duration: float) -> Record:
    if attempt.yielded:
        yields = int(target.get("yields") or 0) + 1
        if yields >= 3:
            target.update(
                state="starved",
                yields=yields,
                ended=core.now_iso(),
                duration=duration,
                exit_code=attempt.returncode,
                hostlock_wait=attempt.hostlock_wait,
                failing=log_failing(str(target.get("log") or "")),
                job_pid=None,
                error=None,
            )
        else:
            target.update(
                state="queued",
                yields=yields,
                started=None,
                ended=None,
                duration=None,
                exit_code=None,
                hostlock_wait=attempt.hostlock_wait,
                failing=[],
                pid=None,
                job_pid=None,
                error=None,
            )
        return target
    state = "pass" if attempt.returncode == 0 else "fail"
    failing = [] if state == "pass" else log_failing(str(target.get("log") or ""))
    target.update(
        state=state,
        ended=core.now_iso(),
        duration=duration,
        exit_code=attempt.returncode,
        hostlock_wait=attempt.hostlock_wait,
        failing=failing,
        pid=os.getpid(),
        job_pid=None,
        error=None,
    )
    return target


def finish(rec: Record, attempt: Attempt, elapsed: float) -> None:
    key = str(rec["key"])
    latest = core.read_record(key) or rec
    common = str(latest.get("repo") or "")
    check_key = str(latest.get("check_key") or key)
    duration = round(elapsed, 3)

    def _finish(current: Record | None) -> Record | None:
        target = current if current is not None else dict(latest)
        return _apply_finish(target, attempt, duration)

    saved = core.update_record(key, _finish)
    if saved is None:
        return
    if saved.get("state") == "pass":
        core.write_reuse(common, key)
        core.write_reuse(common, check_key)
    elif saved.get("state") in ("fail", "starved"):
        drop_reuse(common, key, check_key)
    core.report_record(key, saved)


def _start_reporter(
    pending_events: dict[tuple[str, object], threading.Event],
    pending_lock: threading.Lock,
) -> tuple[threading.Event, threading.Thread]:
    stop = threading.Event()
    reporter = threading.Thread(
        target=_pending_loop,
        args=(stop, pending_events, pending_lock),
        name="gate-pending-reporter",
        daemon=True,
    )
    reporter.start()
    return stop, reporter


def release_worker_lock(lock_fd: int) -> None:
    """Close the worker lock file descriptor."""
    os.close(lock_fd)


def _run_queued_job(
    queued: Record,
    pending_events: dict[tuple[str, object], threading.Event],
    pending_lock: threading.Lock,
) -> None:
    report_pending(queued, pending_events, pending_lock, wait=True)
    wait_for_idle()
    if not is_idle_now():
        return
    rec = claim(queued)
    if rec is None:
        return
    begin = time.monotonic()
    try:
        attempt = execute(rec)
    except (OSError, RuntimeError, subprocess.SubprocessError) as exc:
        finish_error(rec, str(exc), time.monotonic() - begin)
        return
    finish(rec, attempt, time.monotonic() - begin)


def worker_main() -> int:
    """Run the worker loop until the queue stays empty while unlocked."""
    lock = acquire_worker_lock()
    if lock is None:
        return 0
    pending_events: dict[tuple[str, object], threading.Event] = {}
    pending_lock = threading.Lock()
    stop_pending, reporter = _start_reporter(pending_events, pending_lock)
    try:
        while True:
            queued = next_queued()
            if queued is not None:
                _run_queued_job(queued, pending_events, pending_lock)
                continue
            stop_pending.set()
            reporter.join(timeout=35.0)
            if next_queued() is not None:
                stop_pending, reporter = _start_reporter(pending_events, pending_lock)
                continue
            release_worker_lock(lock)
            lock = None
            if next_queued() is None:
                return 0
            lock = acquire_worker_lock()
            if lock is None:
                return 0
            stop_pending, reporter = _start_reporter(pending_events, pending_lock)
    finally:
        stop_pending.set()
        if reporter.is_alive():
            reporter.join(timeout=35.0)
        if lock is not None:
            release_worker_lock(lock)
