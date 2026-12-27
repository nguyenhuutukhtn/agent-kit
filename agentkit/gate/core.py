"""Queue state, keys and records for the idle full gate."""

from __future__ import annotations

import contextlib
import datetime
import fcntl
import fnmatch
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
    try:
        os.kill(number, 0)
    except ProcessLookupError:
        return False
    except OSError:
        return True
    try:
        with open(f"/proc/{number}/stat", encoding="utf-8") as handle:
            return handle.read().rsplit(")", 1)[1].split()[0] != "Z"
    except (OSError, IndexError):
        return True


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


@contextlib.contextmanager
def record_lock(key: str) -> Generator[None]:
    directory = queue_dir()
    os.makedirs(directory, exist_ok=True)
    with locked(os.path.join(directory, f".{key}.lock")):
        yield


@contextlib.contextmanager
def report_lock(key: str) -> Generator[None]:
    directory = queue_dir()
    os.makedirs(directory, exist_ok=True)
    with locked(os.path.join(directory, f".{key}.report.lock")):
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


def report_record(key: str, rec: Record) -> None:
    with report_lock(key):
        current = _read_raw(key)
        if current is not None and not _record_matches(current, rec):
            return
        snapshot = dict(rec)
        report.report(snapshot)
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


def order_key(rec: Record) -> tuple[float, str]:
    raw = rec.get("enqueued_ns")
    if isinstance(raw, int | float):
        return (float(raw), str(rec.get("key") or ""))
    try:
        stamp = datetime.datetime.fromisoformat(str(rec.get("enqueued") or ""))
        return (stamp.timestamp(), str(rec.get("key") or ""))
    except ValueError:
        return (0.0, str(rec.get("key") or ""))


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
    return f"gate {rec.get('id')} {rec.get('state')} {duration:.1f}s {rec.get('log')}"


def build_spec(root: str, ident: str) -> tuple[GateSpec | None, str]:
    check_cmd = config_value(root, "repo.check").strip()
    if not check_cmd:
        return None, "repo.check is empty"
    patterns = [line for line in config_value(root, "repo.check_ignore_paths").splitlines() if line]
    if is_dirty(root, patterns):
        return None, "dirty tree"
    branch = config_value(root, "repo.base_branch").strip() or "main"
    sha = git_output(root, "rev-parse", "HEAD")
    if not sha:
        return None, "cannot resolve HEAD"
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


def make_record(spec: GateSpec, ident: str) -> Record:
    return {
        "state": "queued",
        "repo": spec.common,
        "worktree": spec.root,
        "id": ident,
        "ID": ident,
        "sha": spec.sha,
        "base": spec.base_sha,
        "base_branch": spec.base_branch,
        "key": spec.key,
        "tree_key": spec.key,
        "check_key": spec.check_key,
        "command": spec.full_cmd,
        "check_command": spec.check_cmd,
        "enqueued": now_iso(),
        "enqueued_ns": time.time_ns(),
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


def _worker_lock_available() -> bool:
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
    if not _worker_lock_available():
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


def enqueue(ident: str, force: bool, root: str) -> tuple[int, str]:
    if not ID_RE.fullmatch(ident):
        return 2, "gate refused: bad ID"
    try:
        spec, reason = build_spec(root, ident)
    except (OSError, ValueError, subprocess.CalledProcessError) as exc:
        return 2, f"gate refused: {exc}"
    if spec is None:
        return 2, f"gate refused: {reason}"
    existing = read_record(spec.key)
    outcome = _existing_outcome(existing, spec, force)
    if outcome is not None:
        if existing is not None and existing.get("state") in ACTIVE_STATES:
            spawn_worker_if_needed()
        return outcome
    remove_reuse(spec.common, spec.key)
    remove_reuse(spec.common, spec.check_key)
    if existing is not None:
        _drop_keys(existing)
    rec = make_record(spec, ident)
    snapshot = dict(rec)
    report.report_pipeline(snapshot)
    rec["report_error"] = snapshot.get("report_error")
    write_record(spec.key, rec)
    spawn_worker_if_needed()
    return 0, f"gate queued {short(spec.key)}"
