"""Report full-gate state changes to the PR body block and the Paseo pipeline."""

from __future__ import annotations

import contextlib
import contextvars
import datetime
import hashlib
import os
import re
import subprocess
import sys
import tempfile
from collections.abc import Callable, Generator
from dataclasses import dataclass
from typing import Any, cast

from agentkit.chain import state
from agentkit.shared.lock import locked

Record = dict[str, Any]
_ID_RE = re.compile(r"^[A-Za-z0-9._-]+$")

BLOCK_START = "<!-- agent-kit:full-gate -->"
BLOCK_END = "<!-- /agent-kit:full-gate -->"
STATE_LABELS: dict[str, str] = {
    "queued": "PENDING",
    "running": "RUNNING",
    "pass": "GREEN",
    "fail": "RED",
    "starved": "STARVED",
    "died": "DIED",
}
STAGE_STATUS: dict[str, str] = {
    "queued": "pending",
    "running": "running",
    "pass": "pass",
    "fail": "fail",
    "starved": "fail",
    "died": "fail",
}


@dataclass
class _Guard:
    is_current: Callable[[], bool] | None = None
    pipeline_lock: Callable[[], contextlib.AbstractContextManager[None]] | None = None


_GUARD: contextvars.ContextVar[_Guard | None] = contextvars.ContextVar("gate_report_guard", default=None)


@contextlib.contextmanager
def report_guard(
    *,
    is_current: Callable[[], bool] | None = None,
    pipeline_lock: Callable[[], contextlib.AbstractContextManager[None]] | None = None,
) -> Generator[None]:
    """Install the current report guard for the wrapped block."""
    token = _GUARD.set(_Guard(is_current=is_current, pipeline_lock=pipeline_lock))
    try:
        yield
    finally:
        _GUARD.reset(token)


def _is_current() -> bool:
    guard = _GUARD.get()
    if guard is None or guard.is_current is None:
        return True
    return bool(guard.is_current())


class ReportError(RuntimeError):
    pass


def _now_iso() -> str:
    return datetime.datetime.now(datetime.UTC).isoformat()


def _duration_text(raw: Any) -> str:
    if raw is None:
        return "-"
    try:
        return f"{float(raw):.1f}s"
    except (TypeError, ValueError):
        return "-"


def render_block(rec: Record) -> str:
    state_name = str(rec.get("state") or "queued")
    label = STATE_LABELS.get(state_name, state_name.upper())
    sha = str(rec.get("sha") or "")[:8]
    tree = str(rec.get("tree") or rec.get("tree_key") or rec.get("key") or "")[:8]
    stamp = str(rec.get("ended") or rec.get("started") or rec.get("enqueued") or _now_iso())
    log = str(rec.get("log") or "-")
    lines = [f"Full gate: {label} {sha} {tree} {stamp} {_duration_text(rec.get('duration'))} {log}"]
    if state_name in ("fail", "died"):
        raw_failing = rec.get("failing")
        failing: list[str] = []
        if isinstance(raw_failing, list):
            failing = [str(name) for name in cast(list[object], raw_failing) if str(name)]
        if failing:
            lines.extend(failing[:10])
            if len(failing) > 10:
                lines.append(f"... +{len(failing) - 10} more")
        else:
            reason = str(rec.get("error") or rec.get("reason") or state_name)
            lines.append(f"(no failing names: {reason})")
    return "\n".join([BLOCK_START, *lines, BLOCK_END])


def apply_block(body: str, block: str) -> str:
    start = body.find(BLOCK_START)
    if start >= 0:
        end = body.find(BLOCK_END, start + len(BLOCK_START))
        if end >= 0:
            end += len(BLOCK_END)
            return body[:start] + block + body[end:]
    if not body:
        return block + "\n"
    prefix = body if body.endswith("\n") else body + "\n"
    return prefix + "\n" + block + "\n"


def _lib_dir() -> str:
    root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    return os.environ.get("AGENT_KIT_LIB") or os.path.join(root, "lib")


def _run_adapter(cwd: str, script: str, *args: str, timeout: float = 30.0) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["bash", "-c", script, "bash", _lib_dir(), *args],
        cwd=cwd,
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
        timeout=timeout,
    )


def _run_adapter_bytes(cwd: str, script: str, *args: str, timeout: float = 30.0) -> subprocess.CompletedProcess[bytes]:
    return subprocess.run(
        ["bash", "-c", script, "bash", _lib_dir(), *args],
        cwd=cwd,
        capture_output=True,
        timeout=timeout,
    )


def _usable_checkout(path: str) -> bool:
    if not path or not os.path.isdir(path):
        return False
    try:
        result = subprocess.run(
            ["git", "-C", path, "rev-parse", "--is-inside-work-tree"],
            capture_output=True,
            text=True,
            errors="replace",
            timeout=10.0,
        )
    except (OSError, subprocess.SubprocessError):
        return False
    return result.returncode == 0 and result.stdout.strip() == "true"


def _cwd_for(rec: Record) -> str:
    worktree = str(rec.get("worktree") or "")
    if worktree and os.path.isdir(worktree):
        return worktree
    repo = str(rec.get("repo") or "")
    if repo:
        norm = os.path.normpath(repo)
        candidates = [os.path.dirname(norm)] if os.path.basename(norm) == ".git" else []
        candidates.append(norm)
        for candidate in candidates:
            if _usable_checkout(candidate):
                return candidate
    raise ReportError("no repo directory for PR report")


def _repo_config(cwd: str) -> dict[str, str]:
    values: dict[str, str] = {}
    result = subprocess.run(
        [sys.executable, os.path.join(_lib_dir(), "config.py"), "--dump"],
        cwd=cwd,
        capture_output=True,
        text=True,
        errors="replace",
        timeout=30.0,
    )
    if result.returncode == 0:
        for line in result.stdout.splitlines():
            if " = " in line:
                key, value = line.split(" = ", 1)
                values[key.strip()] = value.strip()
    return values


def _resolve_tree(cwd: str, sha: str) -> str:
    if not sha:
        return ""
    try:
        result = subprocess.run(
            ["git", "-C", cwd, "rev-parse", f"{sha}^{{tree}}"],
            capture_output=True,
            text=True,
            errors="replace",
            timeout=10.0,
        )
    except (OSError, subprocess.SubprocessError):
        return ""
    return result.stdout.strip() if result.returncode == 0 else ""


def read_pr_body(cwd: str, branch: str) -> str | None:
    """Return the PR body for branch, or None when no PR exists."""
    read = _run_adapter_bytes(cwd, 'source "$1/forge-github.sh"; forge_pr_body "$2"', branch)
    if read.returncode != 0:
        stderr = read.stderr.decode("utf-8", "replace")
        if "no pull requests found" in stderr.lower():
            return None
        raise ReportError(f"forge_pr_body failed: {stderr.strip() or read.returncode}")
    return read.stdout.decode("utf-8", "surrogateescape")


def _edit_pr_body(cwd: str, branch: str, new_body: str) -> None:
    fd, path = tempfile.mkstemp(prefix=".gate-body-", suffix=".md")
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(new_body.encode("utf-8", "surrogateescape"))
        edit = _run_adapter(
            cwd,
            'source "$1/forge-github.sh"; title=$(gh pr view "$2" --json title --jq .title) || exit $?; '
            'forge_pr_edit "$2" "$title" "$3" || exit $?',
            branch,
            path,
        )
        if edit.returncode != 0:
            raise ReportError(f"forge_pr_edit failed: {(edit.stderr or '').strip() or edit.returncode}")
    finally:
        if os.path.exists(path):
            os.unlink(path)


def _pr_report_lock(cwd: str, branch: str) -> contextlib.AbstractContextManager[int]:
    directory = os.path.realpath(
        os.path.join(os.path.expanduser(os.environ.get("AGENT_RUNS_DIR") or "~/.agent-runs"), "locks")
    )
    os.makedirs(directory, exist_ok=True)
    repo = ""
    try:
        result = subprocess.run(
            ["git", "-C", cwd, "rev-parse", "--path-format=absolute", "--git-common-dir"],
            capture_output=True,
            text=True,
            errors="replace",
            timeout=10.0,
        )
        if result.returncode == 0:
            repo = os.path.realpath(result.stdout.strip())
    except (OSError, subprocess.SubprocessError):
        repo = ""
    scope = f"{repo or os.path.realpath(cwd)}\0{branch}"
    token = hashlib.sha256(scope.encode("utf-8", "surrogateescape")).hexdigest()
    return locked(os.path.join(directory, f".pr-report.{token}.lock"))


def _report_pr(rec: Record) -> None:
    if not _is_current():
        return
    ident = str(rec.get("id") or rec.get("ID") or "")
    if not ident:
        return
    cwd = _cwd_for(rec)
    config = _repo_config(cwd)
    forge = config.get("repo.forge") or "github"
    if forge != "github":
        rec["pr"] = "none"
        raise ReportError("forge unsupported")
    if not rec.get("tree") and rec.get("sha"):
        rec["tree"] = _resolve_tree(cwd, str(rec["sha"])) or rec.get("tree")
    prefix = config.get("repo.branch_prefix") or "task/"
    branch = f"{prefix}{ident}"
    with _pr_report_lock(cwd, branch):
        body = read_pr_body(cwd, branch)
        if body is None:
            rec["pr"] = "none"
            return
        url = _run_adapter(cwd, 'source "$1/forge-github.sh"; forge_pr_url "$2"', branch)
        pr_value = url.stdout.strip() if url.returncode == 0 and url.stdout.strip() else branch
        new_body = apply_block(body, render_block(rec))
        if not _is_current():
            return
        rec["pr"] = pr_value
        _edit_pr_body(cwd, branch, new_body)


def _report_pipeline(rec: Record) -> None:
    ident = str(rec.get("id") or rec.get("ID") or "")
    if not ident or not _ID_RE.fullmatch(ident):
        return
    state_name = str(rec.get("state") or "")
    if state_name not in STAGE_STATUS:
        return
    fields: dict[str, Any] = {
        "status": STAGE_STATUS[state_name],
        "log": str(rec.get("log") or ""),
        "key": str(rec.get("key") or ""),
        "reason": state_name if state_name in ("fail", "starved", "died") else None,
    }
    if state_name == "queued":
        fields.update(started=None, ended=None)
    elif state_name == "running":
        fields.update(started=str(rec.get("started") or "now"), ended=None)
    else:
        fields.update(ended=str(rec.get("ended") or "now"))
    state.update_full_gate(ident, **fields)


def report_pipeline(rec: Record) -> Record:
    rec["report_error"] = None
    try:
        _report_pipeline(rec)
    except (OSError, ValueError, RuntimeError) as exc:
        rec["report_error"] = str(exc) or exc.__class__.__name__
    return rec


def _guarded_pipeline(rec: Record) -> None:
    guard = _GUARD.get()
    lock_factory = guard.pipeline_lock if guard is not None else None
    cm = lock_factory() if lock_factory is not None else contextlib.nullcontext()
    with cm:
        if not _is_current():
            return
        _report_pipeline(rec)


def report(rec: Record) -> Record:
    errors: list[str] = []
    rec["report_error"] = None
    for step in (_guarded_pipeline, _report_pr):
        try:
            step(rec)
        except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as exc:
            errors.append(str(exc) or exc.__class__.__name__)
    if errors:
        rec["report_error"] = "; ".join(errors)
    return rec
