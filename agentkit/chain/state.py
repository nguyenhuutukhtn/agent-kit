"""Pipeline state store, check cache, question state and rerun validation."""
from __future__ import annotations

import contextlib
import datetime
import hashlib
import json
import os
import shlex
import stat
import subprocess
import tempfile
from typing import Any, cast

from agentkit.chain import timings
from agentkit.shared import deps
from agentkit.shared.lock import locked


STAGES = ("code", "verify", "test", "review", "join", "check", "pr")


STAGES_WITH_QUALITY = ("code", "verify", "test", "review", "quality", "join", "check", "pr")

FULL_GATE_STAGE = "full-gate"
OPTIONAL_STAGES = (FULL_GATE_STAGE,)


STATUSES = ("pending", "running", "pass", "pm-fixed", "fail", "held", "skipped")


_UNSET = object()


def chains_dir() -> str:
    return os.path.join(
        os.environ.get("AGENT_RUNS_DIR") or os.path.expanduser("~/.agent-runs"),
        "chains",
    )


def pipeline_path(ident: str, directory: str | None = None) -> str:
    return os.path.join(directory or chains_dir(), ident + ".pipeline.json")


def check_cache_path(ident: str, directory: str | None = None) -> str:
    return os.path.join(directory or chains_dir(), ident + ".check.json")


@contextlib.contextmanager
def record_lock(ident: str, directory: str | None = None):
    target_dir = directory or chains_dir()
    os.makedirs(target_dir, exist_ok=True)
    with locked(os.path.join(target_dir, "." + ident + ".pipeline.lock")):
        yield


def now_iso() -> str:
    return datetime.datetime.now(datetime.timezone.utc).isoformat()


def atomic_write_json(path: str, payload: dict, prefix: str = ".pipeline-") -> None:
    directory = os.path.dirname(path)
    os.makedirs(directory, exist_ok=True)
    fd, temp = tempfile.mkstemp(dir=directory, prefix=prefix)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(payload, handle, indent=2)
            handle.write("\n")
        os.replace(temp, path)
    finally:
        if os.path.exists(temp):
            os.unlink(temp)


def empty_stage(name: str) -> dict:
    stage = {
        "name": name,
        "status": "pending",
        "agent": None,
        "model": None,
        "account": None,
        "started": None,
        "ended": None,
        "attempt": 0,
        "edge": None,
        "question": None,
        "reason": None,
    }
    if name == "pr":
        stage["url"] = None
    if name == FULL_GATE_STAGE:
        stage["log"] = None
        stage["key"] = None
    return stage


def stage_names(record: dict | None = None) -> tuple[str, ...]:
    if record and cast(dict[str, Any], record).get("quality_enabled"):
        return STAGES_WITH_QUALITY
    return STAGES


def make_record(ident: str, state: str = "running", fix_rounds: int = 0, tree: str | None = None,
                quality_enabled: bool = False) -> dict:
    record = {
        "id": ident,
        "state": state,
        "stages": [empty_stage(name) for name in (STAGES_WITH_QUALITY if quality_enabled else STAGES)],
        "fix_rounds": int(fix_rounds),
        "tree": tree,
    }
    if quality_enabled:
        record["quality_enabled"] = True
    return record


def read_pipeline(ident: str, directory: str | None = None) -> dict[str, Any] | None:
    """Read the pipeline record, or None when missing or malformed.

    Args:
        ident: Task identifier.
        directory: Optional directory holding the pipeline record.
    """
    try:
        with open(pipeline_path(ident, directory=directory), encoding="utf-8") as handle:
            data = json.load(handle)
        return data if isinstance(data, dict) and isinstance(data.get("stages"), list) else None
    except (OSError, ValueError, TypeError):
        return None


def _ensure_stages(record: dict) -> dict:
    existing = {s["name"]: s for s in record.get("stages", []) if isinstance(s, dict) and "name" in s}
    if "quality" in existing:
        record["quality_enabled"] = True
    stages = []
    for name in stage_names(record):
        stage = empty_stage(name)
        if name in existing:
            stage.update(existing[name])
        stages.append(stage)
    for name in OPTIONAL_STAGES:
        if name in existing:
            optional_stage = cast(dict[str, Any], empty_stage(name))
            optional_stage.update(cast(dict[str, Any], existing[name]))
            cast(list[dict[str, Any]], stages).append(optional_stage)
    record["stages"] = stages
    return record


def init_pipeline(ident: str, state: str = "running", fix_rounds: int = 0, tree: str | None = None,
                  quality_enabled: bool = False) -> dict[str, Any]:
    """Create or reset the pipeline record, preserving recorded optional stages.

    Args:
        ident: Task identifier.
        state: Initial pipeline state.
        fix_rounds: Number of fix rounds already used.
        tree: Optional current tree hash.
        quality_enabled: Whether the quality stage is enabled.
    """
    with record_lock(ident):
        existing = read_pipeline(ident) or {}
        record = cast(dict[str, Any], make_record(ident, state=state, fix_rounds=fix_rounds, tree=tree, quality_enabled=quality_enabled))
        stages = cast(list[dict[str, Any]], record["stages"])
        for item in cast(list[Any], existing.get("stages") or []):
            if isinstance(item, dict):
                stage = cast(dict[str, Any], item)
                if stage.get("name") in OPTIONAL_STAGES:
                    stages.append(stage)
        atomic_write_json(pipeline_path(ident), record)
        return record


def _resolve_ts(value):
    if value == "now":
        return now_iso()
    return value


def update_stage(
    ident: str,
    stage_name: str,
    *,
    status=_UNSET,
    agent=_UNSET,
    model=_UNSET,
    account=_UNSET,
    started=_UNSET,
    ended=_UNSET,
    attempt=_UNSET,
    inc_attempt: bool = False,
    edge=_UNSET,
    question=_UNSET,
    state=_UNSET,
    fix_rounds=_UNSET,
    tree=_UNSET,
    diff_lines=_UNSET,
    url=_UNSET,
    reason=_UNSET,
) -> dict[str, Any]:
    if stage_name not in STAGES and stage_name not in OPTIONAL_STAGES and stage_name != "quality":
        raise ValueError(f"unknown stage: {stage_name}")
    if status is not _UNSET and status not in STATUSES:
        raise ValueError(f"invalid status: {status}")
    with record_lock(ident):
        record = read_pipeline(ident) or make_record(ident)
        _ensure_stages(record)
        stages = cast(list[dict[str, Any]], record["stages"])
        if not any(stage["name"] == stage_name for stage in stages):
            stages.append(cast(dict[str, Any], empty_stage(stage_name)))
        stage = next(stage for stage in stages if stage["name"] == stage_name)
        if status is not _UNSET:
            stage["status"] = status
        if agent is not _UNSET:
            stage["agent"] = agent or None
        if model is not _UNSET:
            stage["model"] = model or None
        if account is not _UNSET:
            stage["account"] = account or None
        if started is not _UNSET:
            stage["started"] = _resolve_ts(started)
        if ended is not _UNSET:
            stage["ended"] = _resolve_ts(ended)
        if inc_attempt:
            stage["attempt"] = int(stage.get("attempt") or 0) + 1
        elif attempt is not _UNSET:
            stage["attempt"] = int(attempt)
        if edge is not _UNSET:
            stage["edge"] = edge or None
        if question is not _UNSET:
            stage["question"] = question
        if url is not _UNSET:
            stage["url"] = url or None
        if reason is not _UNSET:
            stage["reason"] = reason or None
        if state is not _UNSET:
            record["state"] = state
        if fix_rounds is not _UNSET:
            record["fix_rounds"] = int(fix_rounds)
        if tree is not _UNSET:
            record["tree"] = tree or None
        if diff_lines is not _UNSET:
            stage["diff_lines"] = int(diff_lines)
            record["diff_lines"] = int(diff_lines)
        atomic_write_json(pipeline_path(ident), record)
        return record


def update_full_gate(
    ident: str,
    *,
    status: str,
    log: str,
    key: str,
    started: object = _UNSET,
    ended: object = _UNSET,
    reason: object = _UNSET,
) -> dict[str, Any]:
    if status not in STATUSES:
        raise ValueError(f"invalid status: {status}")
    with record_lock(ident):
        record = cast(dict[str, Any], read_pipeline(ident) or make_record(ident))
        _ensure_stages(record)
        stages = cast(list[dict[str, Any]], record["stages"])
        if not any(stage["name"] == FULL_GATE_STAGE for stage in stages):
            stages.append(cast(dict[str, Any], empty_stage(FULL_GATE_STAGE)))
        stage = next(stage for stage in stages if stage["name"] == FULL_GATE_STAGE)
        stage["status"] = status
        stage["log"] = log or None
        stage["key"] = key or None
        if started is not _UNSET:
            stage["started"] = _resolve_ts(started)
        if ended is not _UNSET:
            stage["ended"] = _resolve_ts(ended)
        if reason is not _UNSET:
            stage["reason"] = reason or None
        atomic_write_json(pipeline_path(ident), record)
        return record


def _halted_stage(record: dict) -> dict | None:
    raw = cast(list[Any], cast(dict[str, Any], record).get("stages") or [])
    stages = [cast(dict[str, Any], s) for s in raw if isinstance(s, dict)]
    for wanted in (("fail",), ("running", "held")):
        for stage in stages:
            if stage.get("name") != FULL_GATE_STAGE and stage.get("status") in wanted:
                return stage
    return None


def update_top(ident: str, *, state=_UNSET, fix_rounds=_UNSET, tree=_UNSET, head=_UNSET, reason=_UNSET) -> dict:
    with record_lock(ident):
        record = read_pipeline(ident) or make_record(ident)
        _ensure_stages(record)
        if state is not _UNSET:
            record["state"] = state
        if fix_rounds is not _UNSET:
            record["fix_rounds"] = int(fix_rounds)
        if tree is not _UNSET:
            record["tree"] = tree or None
        if head is not _UNSET:
            record["head"] = head or None
        if reason is not _UNSET:
            # The one-line State: text of a NEEDS-PM / failed end goes on the top level and the halted stage; READY clears it.
            record["reason"] = reason or None
            for stage in record["stages"]:
                if stage.get("name") not in ("pr", FULL_GATE_STAGE):
                    stage["reason"] = None
            halted = _halted_stage(record) if reason else None
            if halted is not None:
                halted["reason"] = reason
        atomic_write_json(pipeline_path(ident), record)
        return record


def start_pr(ident: str) -> dict[str, Any] | None:
    """Mark the pr stage running with its start time; no-op without a pipeline record.

    Args:
        ident: Task identifier.
    """
    record = read_pipeline(ident)
    if record is None:
        return None
    return update_stage(ident, "pr", status="running", started="now", ended=None, edge="start")


def record_pr(ident: str, status: str, text: str = "") -> dict[str, Any] | None:
    """`agent-task pr` outcome on the pr stage: pass + url, or fail + reason. No-op without a pipeline record.

    Args:
        ident: Task identifier.
        status: Stage outcome, pass or fail.
        text: PR url on pass or failure reason on fail.
    """
    record = read_pipeline(ident)
    if record is None:
        return None
    now = now_iso()
    stages = cast(list[dict[str, Any]], record["stages"])
    prior = next((s for s in stages if s.get("name") == "pr"), cast(dict[str, Any], {}))
    started = str(prior.get("started") or now)
    updated = update_stage(
        ident, "pr", status=status, started=started, ended=now,
        url=text if status == "pass" else None, reason=text if status == "fail" else None,
    )
    row = timings.make_row("pr", start=started, end=now, note=status)
    timings.append_timing(ident, row, directory=chains_dir())
    timings.refresh_chain_report(ident, directory=chains_dir())
    return updated


def set_pool_wait(ident: str, stage_name: str, agent: str | None = None, model: str | None = None, account: str | None = None) -> dict:
    return update_stage(
        ident,
        stage_name,
        status="pending",
        agent=agent if agent is not None else _UNSET,
        model=model if model is not None else _UNSET,
        account=account if account is not None else _UNSET,
        edge="pool-wait",
        question=None,
    )


def reset_from(ident: str, from_stage: str, *, also_reset: tuple[str, ...] | list[str] = (), tree=_UNSET) -> dict:
    if from_stage == "gate":
        from_stage = "verify"
    with record_lock(ident):
        record = read_pipeline(ident) or make_record(ident)
        _ensure_stages(record)
        names = stage_names(record)
        if from_stage not in names:
            raise ValueError(f"unknown stage: {from_stage}")
        idx = names.index(from_stage)
        to_reset = set(names[idx:]) | set(also_reset)
        for stage in record["stages"]:
            if stage["name"] in to_reset:
                stage["status"] = "pending"
                stage["started"] = None
                stage["ended"] = None
                stage["edge"] = None
                stage["question"] = None
                stage["reason"] = None
                if "url" in stage:
                    stage["url"] = None
        record["state"] = "running"
        record["reason"] = None
        if tree is not _UNSET:
            record["tree"] = tree or None
        atomic_write_json(pipeline_path(ident), record)
        return record


def running_stage(ident: str, directory: str | None = None) -> str | None:
    record = read_pipeline(ident, directory=directory)
    if not record:
        return None
    active = [s["name"] for s in record.get("stages", []) if isinstance(s, dict) and s.get("status") in ("running", "held")]
    active = [name for name in cast(list[str], active) if name != FULL_GATE_STAGE]
    return ", ".join(active) if active else None


def held_question(ident: str, directory: str | None = None) -> str | None:
    record = read_pipeline(ident, directory=directory)
    if not record:
        return None
    target_dir = directory or chains_dir()
    for stage in record.get("stages", []):
        if isinstance(stage, dict) and stage.get("status") == "held":
            if stage.get("edge") in ("question", "ask-route"):
                try:
                    with open(os.path.join(target_dir, ident + ".json"), encoding="utf-8") as handle:
                        chain_rec = json.load(handle)
                except (OSError, ValueError):
                    chain_rec = None
                logs_root = (
                    (chain_rec.get("logs_root") or chain_rec.get("root"))
                    if isinstance(chain_rec, dict)
                    else None
                )
                if isinstance(logs_root, str) and logs_root:
                    if not question_state(logs_root, ident).get("unanswered"):
                        continue
            q = stage.get("question")
            return q if isinstance(q, str) and q.strip() else "(held)"
    return None


def mark_dead(
    ident: str, state_message: str | None = None, directory: str | None = None, create: bool = False
) -> str | None:
    """Mark a pipeline record dead or stopped, optionally creating a minimal record.

    Args:
        ident: Task identifier.
        state_message: Explicit state text; computed from active stages when omitted.
        directory: Optional directory holding the pipeline record.
        create: Whether to create a minimal record when the pipeline file is missing.

    Returns:
        Recorded state text, or None when no record exists and create is false.
    """
    path = pipeline_path(ident, directory=directory)
    if not os.path.exists(path) and not create:
        return None
    with record_lock(ident, directory=directory):
        record = read_pipeline(ident, directory=directory)
        if not record:
            if not create:
                return None
            record = cast(dict[str, Any], make_record(ident))
        _ensure_stages(record)
        active = [s for s in record["stages"] if s.get("status") in ("running", "held")]
        active = [s for s in cast(list[dict[str, Any]], active) if s.get("name") != FULL_GATE_STAGE]
        names = [s["name"] for s in active]
        if state_message is None:
            state_message = f"NEEDS-PM: chain died in {', '.join(names)}" if names else "NEEDS-PM: chain died"
        ts = now_iso()
        for stage in active:
            stage["status"] = "fail"
            stage["ended"] = ts
            stage["edge"] = "chain-died"
            stage["question"] = None
        record["state"] = state_message
        record["reason"] = state_message
        for stage in record["stages"]:
            if stage.get("name") not in ("pr", FULL_GATE_STAGE):
                stage["reason"] = None
        for stage in active:
            stage["reason"] = state_message
        atomic_write_json(path, record)
        return state_message


def tree_hash(snapshot: dict) -> str:
    files = snapshot.get("files", {}) if isinstance(snapshot, dict) else {}
    outside = snapshot.get("outside_files") if isinstance(snapshot, dict) else None
    # Outside-Owns content counts toward the hash (check reuse, rerun Verify) but not toward check_tree's
    # "Changed during review" gate; an empty map keeps the old hash for snapshots without outside edits.
    payload = {"files": files, "outside_files": outside} if outside else files
    encoded = json.dumps(payload, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(encoded).hexdigest()


def validate_rerun(ident: str, from_stage: str, current_hash: str, entry: dict) -> tuple[bool, list[str], str]:
    """Check skipped upstream stages passed; a changed tree is handled by rerunning Verify."""
    record = read_pipeline(ident)
    names = stage_names(record)
    if from_stage not in names and from_stage != "gate":
        return False, [], f"unknown stage: {from_stage} (expected one of {', '.join(names)}, gate)"
    stage_map = {}
    if record:
        stage_map = {s["name"]: s for s in record.get("stages", []) if isinstance(s, dict) and "name" in s}
    stage_trees = entry.get("stage_trees") if isinstance(entry.get("stage_trees"), dict) else {}
    fallback_hash = entry.get("tree_hash") or (record.get("tree") if record else None)
    if not fallback_hash and isinstance(entry.get("tree"), dict):
        fallback_hash = tree_hash(entry["tree"])

    if from_stage == "gate":
        if record is not None:
            code = stage_map.get("code")
            status = code.get("status") if isinstance(code, dict) else None
            edge = code.get("edge") if isinstance(code, dict) else None
            if entry.get("pm_commits") is True and status == "fail":
                return True, [], ""
            if status not in ("pass", "pm-fixed") and not (status == "fail" and edge == "acceptance-gate"):
                return False, [], f"cannot rerun from gate: upstream stage code has not passed (status: {status or 'unknown'})"
        return True, [], ""

    idx = names.index(from_stage)
    upstream = list(names[:idx])
    also_reset: list[str] = []
    need_verify = False
    gate_first = False
    verify_recorded = stage_trees.get("verify") or fallback_hash

    for stage_name in upstream:
        stage_info = stage_map.get(stage_name)
        status = stage_info.get("status") if isinstance(stage_info, dict) else None
        edge = stage_info.get("edge") if isinstance(stage_info, dict) else None

        # An acceptance-gate failure leaves code failed before Verify; --from verify reruns the gate first.
        if stage_name == "code" and status == "fail" and edge == "acceptance-gate":
            gate_first = True
            continue

        # Parallel fork special case: if rerunning from review and test had not passed/skipped
        # (e.g., chain killed mid-fork), test will be rerun alongside review rather than skipped.
        if from_stage == "review" and stage_name == "test" and status not in ("pass", "skipped"):
            also_reset.append("test")
            continue

        if status == "skipped":
            continue

        # Verify never ran after a code/rebase failure the PM fixed: it runs first (need_verify), then the stage rerun.
        if stage_name == "verify" and need_verify and status in ("pending", None):
            continue

        # The PM committed on the branch after code/rebase failed: the stage counts as pm-fixed; Verify judges the new tree.
        if stage_name == "code" and status == "fail" and entry.get("pm_commits") is True:
            need_verify = True
            continue

        # A coder that ended on its cap (124) after editing is judged by Verify; an untouched tree still refuses.
        if (stage_name == "code" and status == "fail" and entry.get("coder_failed") is True and str(entry.get("coder_exit")) == "124"
                and (entry.get("coder_changed_tree") is True or current_hash != (entry.get("tree_hash") or tree_hash(entry.get("tree") or {})))):
            need_verify = True
            continue

        if record is not None and status not in ("pass", "pm-fixed"):
            return False, [], f"cannot rerun from {from_stage}: upstream stage {stage_name} has not passed (status: {status or 'unknown'})"

        recorded = stage_trees.get(stage_name) or fallback_hash
        if not recorded:
            return False, [], f"cannot rerun from {from_stage}: no recorded tree hash for upstream stage {stage_name}"
        if recorded != current_hash:
            # A Verify that already ran on the current tree covers an older code tree.
            if not (stage_name == "code" and verify_recorded == current_hash):
                need_verify = True

    if need_verify:
        if "verify" not in also_reset:
            also_reset.append("verify")
        if from_stage == "review" and "test" not in also_reset:
            also_reset.append("test")
        if from_stage in ("join", "check"):
            for name in ("test", "review"):
                if name not in also_reset:
                    also_reset.append(name)
    if gate_first:
        also_reset.append("gate")

    return True, also_reset, ""


def read_check_cache(ident: str, repo: str, current_hash: str, head: str = "") -> dict | None:
    """Return the cached chain check only when it passed on this repo, tree hash and HEAD."""
    try:
        with open(check_cache_path(ident), encoding="utf-8") as handle:
            data = json.load(handle)
        if (
            isinstance(data, dict)
            and data.get("tree") == current_hash
            and data.get("repo") == repo
            and data.get("head", "") == head
            and data.get("exit_code") == 0
        ):
            return data
    except (OSError, ValueError, TypeError):
        pass
    return None


def write_check_cache(ident: str, repo: str, current_hash: str, exit_code: int, head: str = "") -> None:
    with record_lock(ident):
        atomic_write_json(
            check_cache_path(ident),
            {
                "id": ident,
                "repo": repo,
                "tree": current_hash,
                "head": head,
                "exit_code": int(exit_code),
                "checked_at": now_iso(),
            },
            prefix=".check-",
        )


def check_content_key(
    cwd: str, check_cmd: str, ignore_patterns: list[str], base_sha: str = "", commit: str = ""
) -> str:
    """Key of a `repo.check` run: the check command, the base merge-base SHA, and every non-ignored file the
    worktree would commit (tracked edits, deletions and untracked files, as `git add -A`
    stages them into a throwaway index). A clean tree has the key of its HEAD tree, so a
    pass recorded on the uncommitted chain tree is reused once exactly that tree is committed.
    A non-empty `commit` keys that committed tree alone instead of HEAD plus the worktree."""
    import fnmatch

    with tempfile.TemporaryDirectory(prefix="agent-check-key.") as tmp:
        env = dict(os.environ, GIT_INDEX_FILE=os.path.join(tmp, "index"))
        read_tree = ["read-tree", commit] if commit else ["read-tree", "HEAD"]
        steps = [read_tree] if commit else [read_tree, ["add", "-A"]]
        for args in steps:
            subprocess.run(["git", *args], cwd=cwd, env=env, check=True,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        listing = subprocess.run(["git", "ls-files", "-s", "-z"], cwd=cwd, env=env, check=True,
                                 stdout=subprocess.PIPE, stderr=subprocess.DEVNULL).stdout
    digest = hashlib.sha256(b"cmd\0" + check_cmd.encode("utf-8") + b"\0base\0" + base_sha.encode("utf-8") + b"\0")
    for item in sorted(listing.split(b"\0")):
        if not item:
            continue
        path = item.split(b"\t", 1)[-1].decode("utf-8", "surrogateescape")
        if any(fnmatch.fnmatchcase(path, pat) for pat in ignore_patterns):
            continue
        digest.update(item + b"\0")
    return digest.hexdigest()


def _safe_mtime(root: str, name: str) -> int | None:
    try:
        directory = deps.safefile.logs_fd(os.path.abspath(root))
        try:
            fd = deps.safefile.open_file(directory, name, os.O_RDONLY)
            try:
                return os.fstat(fd).st_mtime_ns
            finally:
                os.close(fd)
        finally:
            os.close(directory)
    except (OSError, SystemExit):
        return None


def _safe_read_text(root: str, name: str, limit: int = 65536) -> str | None:
    try:
        directory = deps.safefile.logs_fd(os.path.abspath(root))
        try:
            fd = deps.safefile.open_file(directory, name, os.O_RDONLY)
            with os.fdopen(fd, "rb") as handle:
                return handle.read(limit).decode("utf-8", "replace")
        finally:
            os.close(directory)
    except (OSError, SystemExit):
        return None


def _safe_read_repo_file(root: str, path: str, limit: int = 262144) -> str | None:
    root_real = os.path.realpath(root)
    full = path if os.path.isabs(path) else os.path.join(root, path)
    full = os.path.realpath(full)
    try:
        if os.path.commonpath([root_real, full]) != root_real:
            return None
    except ValueError:
        return None
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
    try:
        fd = os.open(full, flags)
    except OSError:
        return None
    try:
        metadata = os.fstat(fd)
        if not stat.S_ISREG(metadata.st_mode):
            os.close(fd)
            return None
        with os.fdopen(fd, "rb") as handle:
            return handle.read(limit).decode("utf-8", "replace")
    except OSError:
        try:
            os.close(fd)
        except OSError:
            pass
        return None


def question_state(root: str, ident: str) -> dict:
    ask_name = ident + ".ask"
    ans_name = ident + ".answer"
    inbox_name = ident + ".inbox"
    ask_mtime = _safe_mtime(root, ask_name)
    ans_mtime = _safe_mtime(root, ans_name)
    ask_text = _safe_read_text(root, ask_name, 4096) if ask_mtime is not None else None
    cleaned_q = None
    if ask_text is not None:
        cleaned = "".join(" " if c == "\n" else c for c in ask_text if c in "\n\t" or ord(c) >= 32).strip()
        if cleaned:
            cleaned_q = cleaned[:400]
    unanswered = bool(
        ask_mtime is not None
        and cleaned_q is not None
        and (ans_mtime is None or ask_mtime > ans_mtime)
    )
    inbox_text = _safe_read_text(root, inbox_name, 262144) or ""
    inbox_lines = len(inbox_text.splitlines())
    return {
        "unanswered": unanswered,
        "question": cleaned_q if unanswered else None,
        "ask_mtime": ask_mtime,
        "answer_mtime": ans_mtime,
        "inbox_lines": inbox_lines,
    }


def read_answer_text(root: str, ident: str, prev_inbox_lines: int = 0) -> str:
    ans = _safe_read_text(root, ident + ".answer", 8192)
    if ans and ans.strip():
        return ans.strip()
    inbox = _safe_read_text(root, ident + ".inbox", 262144) or ""
    lines = inbox.splitlines()
    if len(lines) > prev_inbox_lines:
        return "\n".join(lines[prev_inbox_lines:]).strip()
    return ""


def question_state_shell(data: dict[str, Any]) -> str:
    lines = [
        "QS_UNANSWERED=" + ("1" if data.get("unanswered") else "0"),
        "QS_QUESTION=" + shlex.quote(data.get("question") or ""),
        "QS_ASK_MTIME=" + str(data.get("ask_mtime") or 0),
        "QS_ANSWER_MTIME=" + str(data.get("answer_mtime") or 0),
        "QS_INBOX_LINES=" + str(data.get("inbox_lines") or 0),
    ]
    return "\n".join(lines) + "\n"


__all__ = [
    'STAGES',
    'STAGES_WITH_QUALITY',
    'FULL_GATE_STAGE',
    'OPTIONAL_STAGES',
    'STATUSES',
    '_UNSET',
    'chains_dir',
    'pipeline_path',
    'record_pr',
    'start_pr',
    'check_cache_path',
    'record_lock',
    'now_iso',
    'atomic_write_json',
    'empty_stage',
    'stage_names',
    'make_record',
    'read_pipeline',
    '_ensure_stages',
    'init_pipeline',
    '_resolve_ts',
    'update_stage',
    'update_full_gate',
    'update_top',
    'set_pool_wait',
    'reset_from',
    'running_stage',
    'held_question',
    'mark_dead',
    'tree_hash',
    'validate_rerun',
    'read_check_cache',
    'write_check_cache',
    'check_content_key',
    '_safe_mtime',
    '_safe_read_text',
    '_safe_read_repo_file',
    'question_state',
    'question_state_shell',
    'read_answer_text',
]
