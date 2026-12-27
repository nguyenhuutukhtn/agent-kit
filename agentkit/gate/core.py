"""Queue state, keys and records for the idle full gate."""

from __future__ import annotations

import contextlib
import datetime
import fcntl
import fnmatch
import hashlib
import json
import os
import re
import subprocess
import sys
import tempfile
import time
from collections.abc import Callable, Generator
from dataclasses import dataclass
from typing import Any, cast

from agentkit.chain.state import check_content_key
from agentkit.gate import report
from agentkit.shared import procs
from agentkit.shared.lock import locked

Record = dict[str, Any]

GATE_EXIT = {"pass": 0, "fail": 8, "starved": 10, "died": 9}
ACTIVE_STATES = ("queued", "running")
FAILED_STATES = ("fail", "starved", "died")
ID_RE = re.compile(r"^[A-Za-z0-9._-]+$")
DATE_RE = re.compile(r"^[0-9]{4}-[0-9]{2}-[0-9]{2}$")


@dataclass
class GateSpec:
    root: str
    common: str
    check_cmd: str
    full_cmd: str
    patterns: list[str]
    base_branch: str
    base_sha: str
    key: str
    check_key: str
    sha: str
    log: str
    tree: str = ""
    forge: str = "github"


def package_root() -> str:
    return os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))


def lib_dir() -> str:
    return os.environ.get("AGENT_KIT_LIB") or os.path.join(package_root(), "lib")


def runs_dir() -> str:
    return os.path.expanduser(os.environ.get("AGENT_RUNS_DIR") or "~/.agent-runs")


def queue_dir() -> str:
    return os.path.join(runs_dir(), "test-gate")


def locks_dir() -> str:
    return os.path.realpath(os.path.join(runs_dir(), "locks"))


def now_iso() -> str:
    return datetime.datetime.now(datetime.UTC).isoformat()


def alive(pid: Any) -> bool:
    try:
        number = int(pid)
    except (TypeError, ValueError):
        return False
    return procs.is_alive(number)


def short(key: str) -> str:
    return key[:8]


def config_value(root: str, key: str) -> str:
    script = os.path.join(lib_dir(), "config.py")
    result = subprocess.run([sys.executable, script, key], cwd=root, capture_output=True, text=True, errors="replace")
    return result.stdout if result.returncode == 0 else ""


def git_output(root: str, *args: str) -> str:
    result = subprocess.run(["git", "-C", root, *args], capture_output=True, text=True, errors="replace")
    return result.stdout.strip() if result.returncode == 0 else ""


def common_dir(root: str) -> str:
    out = git_output(root, "rev-parse", "--path-format=absolute", "--git-common-dir")
    return os.path.realpath(out) if out else os.path.realpath(root)


def status_paths(raw: bytes) -> list[str]:
    parts = raw.split(b"\0")
    paths: list[str] = []
    index = 0
    while index < len(parts):
        entry = parts[index]
        index += 1
        if not entry:
            continue
        xy = entry[:2].decode("utf-8", "surrogateescape")
        path = entry[3:].decode("utf-8", "surrogateescape")
        if path:
            paths.append(path)
        if ("R" in xy or "C" in xy) and index < len(parts):
            original = parts[index].decode("utf-8", "surrogateescape")
            index += 1
            if original:
                paths.append(original)
    return paths


def is_dirty(root: str, patterns: list[str]) -> bool:
    result = subprocess.run(
        ["git", "-C", root, "status", "--porcelain", "-z", "--untracked-files=all"],
        capture_output=True,
    )
    if result.returncode != 0:
        return True
    return any(not any(fnmatch.fnmatchcase(path, pat) for pat in patterns) for path in status_paths(result.stdout))


def base_sha(root: str, branch: str) -> str:
    return git_output(root, "merge-base", "HEAD", f"origin/{branch}") or "none"


def full_command(check_cmd: str) -> str:
    return f"AGENT_TEST_ALL=1 {check_cmd}"


def reuse_path(common: str, key: str) -> str:
    return os.path.join(common, "agent-kit-check", key)


def has_reuse(common: str, key: str) -> bool:
    try:
        with open(reuse_path(common, key), encoding="utf-8") as handle:
            lines = handle.read().splitlines()
    except (OSError, UnicodeDecodeError):
        return False
    if not lines:
        return False
    words = lines[0].split()
    return len(words) == 2 and words[0] == "pass" and bool(DATE_RE.fullmatch(words[1]))


def write_reuse(common: str, key: str) -> None:
    path = reuse_path(common, key)
    tmp = ""
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix=".reuse-")
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(f"pass {datetime.datetime.now().strftime('%Y-%m-%d')}\n")
        os.replace(tmp, path)
    except OSError:
        if tmp:
            with contextlib.suppress(OSError):
                os.unlink(tmp)


def remove_reuse(common: str, key: str) -> None:
    with contextlib.suppress(OSError):
        os.unlink(reuse_path(common, key))


def record_path(key: str) -> str:
    return os.path.join(queue_dir(), key + ".json")


def _read_raw(key: str) -> Record | None:
    try:
        with open(record_path(key), encoding="utf-8") as handle:
            data: Any = json.load(handle)
    except (OSError, ValueError):
        return None
    if not isinstance(data, dict):
        return None
    rec = cast(Record, data)
    rec.setdefault("key", key)
    return rec


def task_id(rec: Record) -> str:
    """Return the task id stored in a record."""
    return str(rec.get("id") or rec.get("ID") or "")


def _lock_token(name: str) -> str:
    if ID_RE.fullmatch(name):
        return name
    return hashlib.sha256(name.encode("utf-8", "surrogateescape")).hexdigest()[:32]


@contextlib.contextmanager
def record_lock(key: str) -> Generator[None]:
    directory = queue_dir()
    os.makedirs(directory, exist_ok=True)
    with locked(os.path.join(directory, f".{key}.lock")):
        yield


@contextlib.contextmanager
def task_lock(ident: str) -> Generator[None]:
    """Serialize work on records for one task id."""
    directory = queue_dir()
    os.makedirs(directory, exist_ok=True)
    with locked(os.path.join(directory, f".task.{_lock_token(ident)}.lock")):
        yield


@contextlib.contextmanager
def report_lock(scope: str) -> Generator[None]:
    """Serialize report updates for one scope."""
    directory = queue_dir()
    os.makedirs(directory, exist_ok=True)
    with locked(os.path.join(directory, f".report.{_lock_token(scope)}.lock")):
        yield


def _write_record_unlocked(key: str, rec: Record) -> None:
    directory = queue_dir()
    os.makedirs(directory, exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=directory, prefix=".tmp-")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(rec, handle)
        os.replace(tmp, record_path(key))
    finally:
        if os.path.exists(tmp):
            os.unlink(tmp)


def write_record(key: str, rec: Record) -> None:
    with record_lock(key):
        _write_record_unlocked(key, rec)


def update_record(key: str, updater: Callable[[Record | None], Record | None]) -> Record | None:
    with record_lock(key):
        current = _read_raw(key)
        updated = updater(current)
        if updated is not None:
            _write_record_unlocked(key, updated)
        return updated


def _elapsed(rec: Record) -> float:
    started = rec.get("started")
    ended = rec.get("ended")
    try:
        begin = datetime.datetime.fromisoformat(str(started))
        finish = datetime.datetime.fromisoformat(str(ended))
    except (TypeError, ValueError):
        return 0.0
    return round(max(0.0, (finish - begin).total_seconds()), 3)


def _drop_keys(rec: Record) -> None:
    common = rec.get("repo")
    if not isinstance(common, str) or not common:
        return
    for field in ("key", "check_key"):
        key = rec.get(field)
        if isinstance(key, str) and key:
            remove_reuse(common, key)


def _record_matches(current: Record, rec: Record) -> bool:
    return (
        current.get("state") == rec.get("state")
        and current.get("enqueued_ns") == rec.get("enqueued_ns")
        and current.get("yields") == rec.get("yields")
    )


def _save_report_fields(key: str, rec: Record, snapshot: Record) -> None:
    rec["pr"] = snapshot.get("pr")
    rec["report_error"] = snapshot.get("report_error")
    with record_lock(key):
        current = _read_raw(key)
        if current is None or not _record_matches(current, rec):
            return
        current["pr"] = snapshot.get("pr")
        current["report_error"] = snapshot.get("report_error")
        _write_record_unlocked(key, current)


def _task_records(ident: str) -> list[Record]:
    if not ident:
        return []
    try:
        names = os.listdir(queue_dir())
    except OSError:
        return []
    records: list[Record] = []
    for name in names:
        if not name.endswith(".json") or name.startswith("."):
            continue
        rec = _read_raw(name[:-5])
        if rec is not None and task_id(rec) == ident:
            records.append(rec)
    return records


def _max_task_enqueued_ns(ident: str) -> int:
    return max((_enqueued_ns(rec) for rec in _task_records(ident)), default=0)


def is_latest_for_task(rec: Record) -> bool:
    """Return whether rec is the newest record for its task."""
    ident = task_id(rec)
    if not ident:
        return True
    mine = order_key(rec)
    return not any(order_key(other) > mine for other in _task_records(ident))


def _should_report(key: str, rec: Record) -> bool:
    current = _read_raw(key)
    if current is not None and not _record_matches(current, rec):
        return False
    return is_latest_for_task(rec)


def report_record(key: str, rec: Record) -> None:
    ident = task_id(rec)
    with report_lock(ident or key):
        if not _should_report(key, rec):
            return
        snapshot = dict(rec)
        guard_lock = (lambda: task_lock(ident)) if ident else None
        with report.report_guard(is_current=lambda: _should_report(key, rec), pipeline_lock=guard_lock):
            report.report(snapshot)
        if not _should_report(key, rec):
            return
        _save_report_fields(key, rec, snapshot)


def _mark_died(key: str) -> Record | None:
    died: Record | None = None
    with record_lock(key):
        current = _read_raw(key)
        if current is None:
            return None
        if current.get("state") != "running" or alive(current.get("pid")):
            return current
        current.update(state="died", ended=now_iso(), duration=_elapsed(current))
        if not current.get("error"):
            current["error"] = "worker died"
        _drop_keys(current)
        _write_record_unlocked(key, current)
        died = current
    report_record(key, died)
    return died


def read_record(key: str) -> Record | None:
    rec = _read_raw(key)
    if rec is None:
        return None
    if rec.get("state") == "running" and not alive(rec.get("pid")):
        return _mark_died(key)
    return rec


def _enqueued_ns(rec: Record) -> int:
    raw = rec.get("enqueued_ns")
    if isinstance(raw, int) and not isinstance(raw, bool):
        return raw
    if isinstance(raw, float):
        return int(raw)
    try:
        stamp = datetime.datetime.fromisoformat(str(rec.get("enqueued") or ""))
        return int(stamp.timestamp() * 1_000_000_000)
    except ValueError:
        return 0


def order_key(rec: Record) -> tuple[int, str]:
    """Return the ordering key for a queued record."""
    return (_enqueued_ns(rec), str(rec.get("key") or ""))


def scan_queued_records(stamps: dict[str, tuple[int, int, int]]) -> list[Record]:
    try:
        entries = sorted(os.scandir(queue_dir()), key=lambda e: e.name)
    except OSError:
        return []
    records: list[Record] = []
    for entry in entries:
        name = entry.name
        if not name.endswith(".json") or name.startswith("."):
            continue
        try:
            st = entry.stat()
        except OSError:
            continue
        stamp = (st.st_ino, st.st_mtime_ns, st.st_size)
        if stamps.get(name) == stamp:
            continue
        rec = _read_raw(name[:-5])
        if rec is None:
            continue
        stamps[name] = stamp
        if rec.get("state") == "queued":
            records.append(rec)
    return sorted(records, key=order_key)


def all_records() -> list[Record]:
    try:
        names = sorted(os.listdir(queue_dir()))
    except OSError:
        return []
    records: list[Record] = []
    for name in names:
        if not name.endswith(".json") or name.startswith("."):
            continue
        key = name[:-5]
        rec = read_record(key)
        if rec is not None:
            rec.setdefault("key", key)
            records.append(rec)
    return sorted(records, key=order_key)


def describe_gate(rec: Record) -> str:
    raw = rec.get("duration")
    try:
        duration = float(raw) if raw is not None else 0.0
    except (TypeError, ValueError):
        duration = 0.0
    line = f"gate {rec.get('id')} {rec.get('state')} {duration:.1f}s {rec.get('log')}"
    report_error = rec.get("report_error")
    if isinstance(report_error, str) and "forge unsupported" in report_error:
        line += " (forge unsupported)"
    return line


def build_spec(root: str, ident: str) -> tuple[GateSpec | None, str]:
    check_cmd = config_value(root, "repo.check").strip()
    if not check_cmd:
        return None, "repo.check is empty"
    patterns = [line for line in config_value(root, "repo.check_ignore_paths").splitlines() if line]
    if is_dirty(root, patterns):
        return None, "dirty tree"
    branch = config_value(root, "repo.base_branch").strip() or "main"
    forge = config_value(root, "repo.forge").strip() or "github"
    sha = git_output(root, "rev-parse", "HEAD")
    if not sha:
        return None, "cannot resolve HEAD"
    tree = git_output(root, "rev-parse", f"{sha}^{{tree}}")
    if not tree:
        return None, "cannot resolve HEAD tree"
    common = common_dir(root)
    base = base_sha(root, branch)
    full_cmd = full_command(check_cmd)
    key = check_content_key(root, full_cmd, patterns, base)
    check_key = check_content_key(root, check_cmd, patterns, base)
    log = os.path.join(os.path.abspath(root), "build", "logs", f"{ident}.gate.txt")
    spec = GateSpec(
        root=os.path.abspath(root),
        common=common,
        check_cmd=check_cmd,
        full_cmd=full_cmd,
        patterns=patterns,
        base_branch=branch,
        base_sha=base,
        key=key,
        check_key=check_key,
        sha=sha,
        log=log,
        tree=tree,
        forge=forge,
    )
    return spec, ""


def _existing_outcome(existing: Record | None, spec: GateSpec, force: bool) -> tuple[int, str] | None:
    state = existing.get("state") if existing is not None else None
    if state in ACTIVE_STATES:
        return 0, f"gate attached {short(spec.key)}"
    if force:
        return None
    if state == "pass":
        return 0, f"gate reused {short(spec.key)}"
    if state in FAILED_STATES:
        return 0, f"gate {state} {short(spec.key)}"
    if existing is None and has_reuse(spec.common, spec.key):
        return 0, f"gate reused {short(spec.key)}"
    return None


def make_record(spec: GateSpec, ident: str, enqueued_ns: int | None = None) -> Record:
    """Build a queued record for a gate spec."""
    return {
        "state": "queued",
        "repo": spec.common,
        "worktree": spec.root,
        "id": ident,
        "ID": ident,
        "sha": spec.sha,
        "tree": spec.tree,
        "base": spec.base_sha,
        "base_branch": spec.base_branch,
        "key": spec.key,
        "tree_key": spec.key,
        "check_key": spec.check_key,
        "command": spec.full_cmd,
        "check_command": spec.check_cmd,
        "enqueued": now_iso(),
        "enqueued_ns": time.time_ns() if enqueued_ns is None else enqueued_ns,
        "started": None,
        "ended": None,
        "duration": None,
        "hostlock_wait": 0.0,
        "yields": 0,
        "exit_code": None,
        "log": spec.log,
        "failing": [],
        "pid": None,
        "job_pid": None,
        "pr": None,
        "report_error": None,
        "error": None,
    }


def worker_lock_available() -> bool:
    """Return whether the worker lock can be acquired."""
    os.makedirs(queue_dir(), exist_ok=True)
    path = os.path.join(queue_dir(), "worker.lock")
    with open(path, "a+", encoding="utf-8") as handle:
        try:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return False
        fcntl.flock(handle, fcntl.LOCK_UN)
        return True


def spawn_worker_if_needed() -> None:
    if not worker_lock_available():
        return
    root = package_root()
    path = os.pathsep.join(filter(None, [root, os.environ.get("PYTHONPATH", "")]))
    env = dict(os.environ, PYTHONPATH=path)
    with open(os.devnull, "r+b") as null:
        subprocess.Popen(
            [sys.executable, "-m", "agentkit.gate.cli", "worker"],
            stdin=null,
            stdout=null,
            stderr=null,
            start_new_session=True,
            env=env,
            close_fds=True,
        )


def _warn_unsupported_forge(common: str, forge: str) -> None:
    if forge == "github":
        return
    directory = queue_dir()
    os.makedirs(directory, exist_ok=True)
    marker = os.path.join(directory, f".unsupported-{_lock_token(common)}.seen")
    try:
        fd = os.open(marker, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    except FileExistsError:
        return
    except OSError:
        return
    os.close(fd)
    print("forge unsupported", file=sys.stderr)


def enqueue(ident: str, force: bool, root: str) -> tuple[int, str]:
    if not ID_RE.fullmatch(ident):
        return 2, "gate refused: bad ID"
    try:
        spec, reason = build_spec(root, ident)
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        return 2, f"gate refused: {exc}"
    if spec is None:
        return 2, f"gate refused: {reason}"
    _warn_unsupported_forge(spec.common, spec.forge)
    existing = read_record(spec.key)
    outcome = _existing_outcome(existing, spec, force)
    if outcome is not None:
        if existing is not None and existing.get("state") in ACTIVE_STATES:
            spawn_worker_if_needed()
        return outcome
    with task_lock(ident):
        remove_reuse(spec.common, spec.key)
        remove_reuse(spec.common, spec.check_key)
        if existing is not None:
            _drop_keys(existing)
        enqueued_ns = max(time.time_ns(), _max_task_enqueued_ns(ident) + 1)
        rec = make_record(spec, ident, enqueued_ns=enqueued_ns)
        if spec.forge != "github":
            rec["pr"] = "none"
            rec["report_error"] = "forge unsupported"
        write_record(spec.key, rec)
        snapshot = dict(rec)
        report.report_pipeline(snapshot)
        errors = [
            error
            for error in (snapshot.get("report_error"), "forge unsupported" if spec.forge != "github" else None)
            if error
        ]
        combined = "; ".join(str(error) for error in errors) if errors else None
        if combined != rec["report_error"]:
            rec["report_error"] = combined
            write_record(spec.key, rec)
    spawn_worker_if_needed()
    return 0, f"gate queued {short(spec.key)}"
