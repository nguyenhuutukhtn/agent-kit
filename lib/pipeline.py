#!/usr/bin/env python3
"""Fixed pipeline state machine persistence, acceptance gate, check cache, and escalation."""
from __future__ import annotations

import contextlib
import datetime
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import stat
import subprocess
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from brief_lint import (
    ALLOWED_STAGES,
    header_segment,
    header_text,
    owns_covers_path,
    owns_paths,
    parse_stages,
    section_text,
    unfenced,
    unwrap_backticks,
)
import config as kit_config
import models
import safefile

STAGES = ("code", "verify", "test", "review", "join", "check")
STAGES_WITH_QUALITY = ("code", "verify", "test", "review", "quality", "join", "check")
STATUSES = ("pending", "running", "pass", "fail", "held", "skipped")
PROMPT_STAGES = ("code", "fix", "test", "review", "quality")
PROMPT_PLACEHOLDER_RE = re.compile(r"\{\{([^{}\r\n]+?)\}\}")
KNOWN_PLACEHOLDERS = {
    "outside_owns",
    "id",
    "brief",
    "base",
    "worktree",
    "result_file",
    "findings_file",
    "acceptance",
    "review_source",
    "review_target",
    "decisions",
    "fix_instructions",
    "verify_lines",
    "checklist",
}
_UNSET = object()


class PromptTemplateError(Exception):
    pass

STOPWORDS = {
    "the", "and", "for", "with", "that", "this", "from", "into", "when", "then",
    "are", "not", "has", "have", "all", "can", "will", "must", "should", "one",
    "its", "was", "were", "but", "out", "use", "using", "only", "also", "each",
    "any", "both", "than", "more", "less", "same", "after", "before", "while",
    "still", "new", "old", "per", "via", "does", "not", "without", "above",
}
PLACEHOLDER_RE = re.compile(
    r"^(?:todo|tbd|n/?a|none|pending|missing|unverified|wip|later|-+|\?+|\.+)$",
    re.I,
)
_BARE_CLAIM_RE = re.compile(r"^(?:verified|tested|pass(?:ed)?|done|ok|yes)$", re.I)
ACCEPTANCE_MAPPING_RULE = (
    "Map report items 1-to-1 to brief Output items by ID/number or in order (wording may differ) as a "
    "numbered list `N. <item> — <evidence with path>` or a 2-column table `| Output | Evidence |` "
    "(one row per item, in order), each with concrete evidence (file path, line reference, or code span) "
    "and none marked not done."
)
_NOT_DONE_RE = re.compile(
    r"(?:not\s+(?:done|implemented|completed|finished|yet|started)(?:\s+yet)?"
    r"|partially\s+(?:done|implemented)|unimplemented|incomplete|todo|tbd|wip)",
    re.I,
)
_EVIDENCE_REF_RE = re.compile(
    r"`[^`]{2,}`"
    r"|(?:^|[\s(\[])[A-Za-z0-9_.-]+/[A-Za-z0-9_./:-]+"
    r"|(?<![A-Za-z0-9_.])[A-Za-z0-9_-]+\.[A-Za-z][A-Za-z0-9]{0,4}(?::\d+)?(?![A-Za-z0-9_.])"
    r"|\blines?\s+\d+(?:\s*[-–]\s*\d+)?\b"
    r"|\bL\d+(?:-L?\d+)?\b",
    re.I,
)
_PATH_REF_RE = re.compile(
    r"(?:^|[\s(`])[A-Za-z0-9_.-]+/[A-Za-z0-9_./:-]+"
    r"|(?<![A-Za-z0-9_.])[A-Za-z0-9_-]+\.[A-Za-z][A-Za-z0-9]{0,4}(?::\d+)?(?![A-Za-z0-9_.])"
    r"|\blines?\s+\d+(?:\s*[-–]\s*\d+)?\b"
    r"|\bL\d+(?:-L?\d+)?\b",
    re.I,
)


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
    with open(os.path.join(target_dir, "." + ident + ".pipeline.lock"), "a") as handle:
        fcntl.flock(handle, fcntl.LOCK_EX)
        try:
            yield
        finally:
            fcntl.flock(handle, fcntl.LOCK_UN)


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
    return {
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
    }


def stage_names(record: dict | None = None) -> tuple[str, ...]:
    if record and record.get("quality_enabled"):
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


def read_pipeline(ident: str, directory: str | None = None) -> dict | None:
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
    record["stages"] = stages
    return record


def init_pipeline(ident: str, state: str = "running", fix_rounds: int = 0, tree: str | None = None,
                  quality_enabled: bool = False) -> dict:
    with record_lock(ident):
        record = make_record(ident, state=state, fix_rounds=fix_rounds, tree=tree, quality_enabled=quality_enabled)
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
) -> dict:
    if stage_name not in STAGES and stage_name != "quality":
        raise ValueError(f"unknown stage: {stage_name}")
    if status is not _UNSET and status not in STATUSES:
        raise ValueError(f"invalid status: {status}")
    with record_lock(ident):
        record = read_pipeline(ident) or make_record(ident)
        _ensure_stages(record)
        stage = next(s for s in record["stages"] if s["name"] == stage_name)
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


def update_top(ident: str, *, state=_UNSET, fix_rounds=_UNSET, tree=_UNSET) -> dict:
    with record_lock(ident):
        record = read_pipeline(ident) or make_record(ident)
        _ensure_stages(record)
        if state is not _UNSET:
            record["state"] = state
        if fix_rounds is not _UNSET:
            record["fix_rounds"] = int(fix_rounds)
        if tree is not _UNSET:
            record["tree"] = tree or None
        atomic_write_json(pipeline_path(ident), record)
        return record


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
        record["state"] = "running"
        if tree is not _UNSET:
            record["tree"] = tree or None
        atomic_write_json(pipeline_path(ident), record)
        return record


def running_stage(ident: str, directory: str | None = None) -> str | None:
    record = read_pipeline(ident, directory=directory)
    if not record:
        return None
    active = [s["name"] for s in record.get("stages", []) if isinstance(s, dict) and s.get("status") in ("running", "held")]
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


def mark_dead(ident: str, state_message: str | None = None, directory: str | None = None) -> str | None:
    path = pipeline_path(ident, directory=directory)
    if not os.path.exists(path):
        return None
    with record_lock(ident, directory=directory):
        record = read_pipeline(ident, directory=directory)
        if not record:
            return None
        _ensure_stages(record)
        active = [s for s in record["stages"] if s.get("status") in ("running", "held")]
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
            if status != "pass" and not (status == "fail" and edge == "acceptance-gate"):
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

        # A coder that ended on its cap (124) after editing is judged by Verify; an untouched tree still refuses.
        if (stage_name == "code" and status == "fail" and entry.get("coder_failed") is True and str(entry.get("coder_exit")) == "124"
                and (entry.get("coder_changed_tree") is True or current_hash != (entry.get("tree_hash") or tree_hash(entry.get("tree") or {})))):
            need_verify = True
            continue

        if record is not None and status != "pass":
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


def check_content_key(cwd: str, check_cmd: str, ignore_patterns: list[str], base_sha: str = "") -> str:
    """Key of a `repo.check` run: the check command, the base merge-base SHA, and every non-ignored file the
    worktree would commit (tracked edits, deletions and untracked files, as `git add -A`
    stages them into a throwaway index). A clean tree has the key of its HEAD tree, so a
    pass recorded on the uncommitted chain tree is reused once exactly that tree is committed."""
    import fnmatch

    with tempfile.TemporaryDirectory(prefix="agent-check-key.") as tmp:
        env = dict(os.environ, GIT_INDEX_FILE=os.path.join(tmp, "index"))
        for args in (["read-tree", "HEAD"], ["add", "-A"]):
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


def brief_size(brief_text: str) -> str:
    size = header_segment(brief_text, "Size")
    if size:
        first = size.split()[0].strip().rstrip(".,;").upper()
        if first in ("S", "M", "L"):
            return first
    return "S"


def brief_risk(brief_text: str) -> str:
    risk = header_segment(brief_text, "Risk")
    if risk and risk.lower().startswith("high"):
        return "high"
    head = header_text(brief_text)
    if re.search(r"(?:^|[·.\s])Risk:\s*high\b", head, re.I | re.M):
        return "high"
    return "low"


def brief_stages(brief_text: str, brief_path: str = "<brief>") -> list[str] | None:
    stages, errors = parse_stages(brief_text)
    if errors:
        line_no, message = errors[0]
        raise ValueError(f"{brief_path}:{line_no}: Stages: {message}")
    return stages


def _default_should_run_test(brief_text: str) -> bool:
    if brief_size(brief_text) in ("M", "L"):
        return True
    if brief_risk(brief_text) == "high":
        return True
    return False


def should_run_test(brief_text: str, no_review: bool = False, no_tester: bool = False, force_test: bool = False) -> bool:
    if no_review or no_tester:
        return False
    if force_test:
        return True
    stages = brief_stages(brief_text)
    if stages is not None:
        return "test" in stages
    return _default_should_run_test(brief_text)


def stage_plan(
    brief_text: str,
    brief_path: str = "<brief>",
    no_review: bool = False,
    no_tester: bool = False,
    force_test: bool = False,
) -> dict:
    stages = brief_stages(brief_text, brief_path=brief_path)
    size = brief_size(brief_text)
    risk = brief_risk(brief_text)
    if no_review:
        run_test = False
        test_skip_edge = "no-review"
        run_review = False
        review_skip_edge = "no-review"
    elif stages is not None:
        if "test" not in stages and not (force_test and not no_tester):
            run_test = False
            test_skip_edge = "not-in-stages"
        elif no_tester:
            run_test = False
            test_skip_edge = "no-tester"
        else:
            run_test = True
            test_skip_edge = "not-in-stages"
        run_review = "review" in stages
        review_skip_edge = "not-in-stages"
    else:
        if no_tester:
            run_test = False
            test_skip_edge = "no-tester"
        else:
            run_test = force_test or _default_should_run_test(brief_text)
            test_skip_edge = "size-S"
        run_review = True
        review_skip_edge = "not-in-stages"
    return {
        "size": size,
        "risk": risk,
        "stages": stages,
        "quality_forced": bool(stages is not None and "quality" in stages),
        "run_code": True if stages is None else ("code" in stages),
        "run_test": run_test,
        "test_skip_edge": test_skip_edge,
        "run_review": run_review,
        "review_skip_edge": review_skip_edge,
        "run_check": True if stages is None else ("check" in stages),
        "check_skip_edge": "not-in-stages",
    }


def resolve_pm_dir(root: str) -> str:
    try:
        cfg_path = os.path.join(root, ".agent-kit.toml")
        mode = "workspace" if kit_config.workspace_header(cfg_path) else "repo"
        values, _, _, _ = kit_config.load_full(root, mode)
        pm_dir = values.get("pm.pm_dir")
        if isinstance(pm_dir, str) and pm_dir.strip():
            return pm_dir.strip()
    except Exception:
        pass
    return "docs"


def find_prompt_template(stage: str, root: str) -> Path:
    if stage not in PROMPT_STAGES:
        raise PromptTemplateError(f"unknown prompt stage: {stage}")
    pm_dir = resolve_pm_dir(root)
    override = Path(root) / pm_dir / "prompts" / stage
    if override.is_file():
        return override
    shipped = kit_config.shipped_share_file(f"prompts/{stage}")
    if shipped:
        return Path(shipped)
    raise PromptTemplateError(f"prompt template not found: {stage}")


def render_prompt(stage: str, root: str, context: dict[str, str]) -> tuple[str, str]:
    template_path = find_prompt_template(stage, root)
    try:
        raw = template_path.read_text(encoding="utf-8")
    except OSError as exc:
        raise PromptTemplateError(f"{template_path}: {exc}") from exc
    for lineno, line in enumerate(raw.splitlines(), 1):
        for match in PROMPT_PLACEHOLDER_RE.finditer(line):
            name = match.group(1)
            if name not in KNOWN_PLACEHOLDERS:
                raise PromptTemplateError(f"{template_path}:{lineno}: unknown placeholder {{{{{name}}}}}")
    full_ctx = {key: "" for key in KNOWN_PLACEHOLDERS}
    full_ctx["result_file"] = "none"
    full_ctx["findings_file"] = "none"
    for key, val in context.items():
        if key in KNOWN_PLACEHOLDERS:
            full_ctx[key] = "" if val is None else str(val)
    rendered = PROMPT_PLACEHOLDER_RE.sub(lambda m: full_ctx[m.group(1)], raw)
    return rendered, str(template_path)


def _flag_value(argv: list[str], flag: str) -> str:
    for i in range(len(argv) - 1):
        if argv[i] == flag:
            return argv[i + 1]
    return ""


def _set_flag_value(argv: list[str], flag: str, value: str) -> list[str]:
    out = list(argv)
    for i in range(len(out) - 1):
        if out[i] == flag:
            out[i + 1] = value
            return out
    out.extend([flag, value])
    return out


def coder_family(tool: str, model: str = "", provider: str = "") -> str:
    try:
        data = models.load_registry()
        key = resolve_coder_model_key(data, tool, model, provider)
        if key and ("model." + key) in data:
            fam = data["model." + key].get("family")
            if isinstance(fam, str) and fam:
                return fam
        if model:
            for k, row in data.items():
                if k.startswith("model.") and isinstance(row, dict):
                    if row.get("id") == model or k[6:] == model:
                        fam = row.get("family")
                        if isinstance(fam, str) and fam:
                            return fam
    except Exception:
        pass
    if tool == "claude":
        return "claude"
    if tool == "deepseek":
        return "deepseek"
    if tool == "qwen":
        return "qwen"
    if tool == "glm":
        return "glm"
    if tool == "codex":
        return "minimax" if "minimax" in model.lower() else "gpt"
    if tool == "agy":
        return "claude" if model.startswith("claude-") else "gemini"
    return ""


def tester_role_for_tool(tool: str) -> str:
    """Return a --role value accepted by the launcher for the qc/tester stage."""
    if tool in ("opencode", "claude"):
        return "review"
    return "qc"


_COST_RANK = {
    "low": 0,
    "free-temp": 0,
    "pay-per-use": 1,
    "medium": 1,
    "subscription": 2,
    "high": 2,
    "scarce": 3,
}


def _model_tier(cost_class: str, ask: bool, in_high: bool) -> tuple[int, int, int]:
    return (_COST_RANK.get(cost_class.lower(), -1), 1 if ask else 0, 1 if in_high else 0)


def _normalize_candidate(cand: dict, role: str, run_id: str) -> dict | None:
    launch = str(cand.get("launch") or "").strip()
    if launch:
        launch = launch.replace("<ID>", run_id).replace("{ID}", run_id)
        try:
            argv = shlex.split(launch)
        except ValueError:
            argv = []
    else:
        argv = []
    tool = str(cand.get("tool") or "").strip()
    if not tool and argv and argv[0].startswith("agent-"):
        tool = argv[0][len("agent-"):]
    model_id = str(cand.get("id") or cand.get("model") or "").strip()
    if not model_id and argv:
        model_id = _flag_value(argv, "--model")
    name = str(cand.get("name") or model_id or tool).strip()
    if not argv and tool:
        argv = [f"agent-{tool}", run_id]
        if model_id:
            argv.extend(["--model", model_id])
    if not argv or not tool:
        return None
    if len(argv) >= 2 and argv[1] in ("<ID>", "{ID}"):
        argv[1] = run_id
    account = str(cand.get("account") or "").strip() or _flag_value(argv, "--account")
    if account and not _flag_value(argv, "--account") and tool == "agy":
        argv = _set_flag_value(argv, "--account", account)
    provider = str(cand.get("provider") or "").strip() or _flag_value(argv, "--provider")
    family = str(cand.get("family") or "").strip() or coder_family(tool, model_id, provider)
    effort = str(cand.get("effort") or "").strip()
    if effort == "-":
        effort = ""
    if not effort:
        effort = _flag_value(argv, "--effort")
    minutes_raw = cand.get("minutes")
    minutes = None
    if isinstance(minutes_raw, int) and minutes_raw > 0:
        minutes = minutes_raw
    elif isinstance(minutes_raw, str) and minutes_raw.isdigit():
        minutes = int(minutes_raw)
    else:
        m_flag = _flag_value(argv, "--minutes")
        if m_flag.isdigit():
            minutes = int(m_flag)
    if tool == "opencode" and (model_id.startswith("opencode/") or model_id.startswith("opencode-go/")) and "--model" not in argv:
        argv.extend(["--model", model_id])
    if role == "review":
        argv = _set_flag_value(argv, "--role", "review")
        if tool == "codex" and "--sandbox" not in argv:
            argv.extend(["--sandbox", "read-only"])
    elif role == "qc":
        argv = _set_flag_value(argv, "--role", tester_role_for_tool(tool))
    elif role == "coding":
        if tool in ("claude", "opencode") and "--role" not in argv:
            argv.extend(["--role", "coding"])
    if tool == "agy" and model_id.startswith("claude-") and "--allow-claude" not in argv:
        argv.append("--allow-claude")
    ask_val = cand.get("ask", "no")
    if isinstance(ask_val, bool):
        ask = ask_val
    else:
        ask = str(ask_val).strip().lower() in ("yes", "true", "1")
    if tool == "deepseek":
        spec = "deepseek"
    elif tool == "opencode":
        spec = f"opencode:{model_id}" if model_id else "opencode"
    elif tool == "codex" and (name == "minimax" or "minimax" in model_id.lower()):
        spec = "minimax"
    elif tool in ("codex", "agy", "claude") and model_id:
        spec = f"{tool}:{model_id}"
    else:
        spec = tool
    return {
        "name": name,
        "tool": tool,
        "id": model_id,
        "family": family,
        "cost_class": str(cand.get("cost_class") or "").strip(),
        "account": account,
        "provider": provider,
        "quota_pool": str(cand.get("quota_pool") or "").strip(),
        "effort": effort,
        "minutes": minutes,
        "ask": ask,
        "spec": spec,
        "launch": " ".join(shlex.quote(a) for a in argv),
        "argv": argv,
        "note": str(cand.get("note") or "").strip(),
    }


def parse_pick_output(stdout: str, role: str, run_id: str) -> list[dict]:
    text = stdout.strip()
    if not text:
        return []
    raw_candidates: list[dict] = []
    if text.startswith("{") or text.startswith("["):
        try:
            payload = json.loads(text)
            if isinstance(payload, dict):
                if isinstance(payload.get("candidates"), list):
                    raw_candidates = [c for c in payload["candidates"] if isinstance(c, dict)]
                elif "launch" in payload or "tool" in payload:
                    raw_candidates = [payload]
            elif isinstance(payload, list):
                raw_candidates = [c for c in payload if isinstance(c, dict)]
        except ValueError:
            raw_candidates = []
    else:
        lines = text.splitlines()
        i = 0
        while i < len(lines):
            line = lines[i]
            m = re.match(r"^\s*(\d+)\s+(\S+)\s+(\S+)\s+(\S+)\s+(.*)$", line)
            if m:
                name, family, cost_class, rest = m.group(2), m.group(3), m.group(4), m.group(5)
                kv = dict(re.findall(r"([a-z_]+)=(\S+)", rest))
                launch = ""
                if i + 1 < len(lines) and re.match(r"^\s+\S", lines[i + 1]):
                    launch = lines[i + 1].strip()
                    i += 1
                raw_candidates.append({
                    "name": name,
                    "family": family,
                    "cost_class": cost_class,
                    "quota": kv.get("quota", ""),
                    "effort": kv.get("effort", ""),
                    "minutes": kv.get("minutes", ""),
                    "ask": kv.get("ask", "no"),
                    "account": kv.get("account", ""),
                    "launch": launch,
                })
            i += 1
    normalized = []
    for item in raw_candidates:
        cand = _normalize_candidate(item, role=role, run_id=run_id)
        if cand is not None:
            normalized.append(cand)
    return normalized


def _select_escalation_candidate(
    candidates: list[dict],
    role: str,
    escalate_from_tool: str = "",
    escalate_from_model: str = "",
    escalate_from_name: str = "",
) -> dict | None:
    def _is_current(cand: dict) -> bool:
        if escalate_from_name and cand["name"] == escalate_from_name:
            return True
        if (
            escalate_from_tool
            and cand["tool"] == escalate_from_tool
            and (not escalate_from_model or cand["id"] == escalate_from_model)
        ):
            return True
        return False

    cur_idx = None
    cur_cand = None
    for idx, cand in enumerate(candidates):
        if _is_current(cand):
            cur_idx = idx
            cur_cand = cand
            break

    try:
        data = models.load_registry()
    except Exception:
        data = None

    routing = data.get("routing") if isinstance(data, dict) else None
    high_order = (
        (routing.get(f"{role}_high") or routing.get(role) or [])
        if isinstance(routing, dict)
        else []
    )

    cur_key = None
    if isinstance(data, dict):
        if escalate_from_name and ("model." + escalate_from_name) in data:
            cur_key = escalate_from_name
        if not cur_key and escalate_from_tool:
            cur_key = resolve_coder_model_key(data, escalate_from_tool, escalate_from_model, "")

    cur_row = data.get("model." + cur_key) if (isinstance(data, dict) and cur_key) else None
    cur_in_high = bool(cur_key and cur_key in high_order)
    cur_pos = high_order.index(cur_key) if cur_in_high else None

    if cur_row is not None or cur_cand is not None:
        cur_cost = str(
            (cur_row.get("cost_class") if cur_row else "")
            or (cur_cand.get("cost_class") if cur_cand else "")
            or ""
        )
        cur_ask = bool(
            (cur_row.get("ask_first") if cur_row else False)
            or (cur_cand.get("ask") if cur_cand else False)
        )
        cur_tier: tuple[int, int, int] | None = _model_tier(cur_cost, cur_ask, in_high=cur_in_high)
    else:
        cur_tier = None

    higher_in_order: list[tuple[int, dict]] = []
    higher_by_tier: list[tuple[tuple[int, int, int], int, int, dict]] = []

    for idx, cand in enumerate(candidates):
        if idx == cur_idx or _is_current(cand):
            continue
        c_key = None
        if isinstance(data, dict):
            if ("model." + cand["name"]) in data:
                c_key = cand["name"]
            else:
                c_key = resolve_coder_model_key(
                    data, cand["tool"], cand["id"], cand.get("provider") or ""
                )
        c_row = data.get("model." + c_key) if (isinstance(data, dict) and c_key) else None
        c_in_high = bool(c_key and c_key in high_order)
        c_pos = high_order.index(c_key) if c_in_high else None

        if cur_pos is not None and c_pos is not None:
            if c_pos < cur_pos:
                higher_in_order.append((c_pos, cand))
            continue

        if cur_tier is not None:
            c_cost = str(
                (c_row.get("cost_class") if c_row else "")
                or cand.get("cost_class")
                or ""
            )
            c_ask = bool(
                (c_row.get("ask_first") if c_row else False)
                or cand.get("ask")
            )
            c_tier = _model_tier(c_cost, c_ask, in_high=c_in_high)
            if c_tier > cur_tier:
                higher_by_tier.append((c_tier, -(c_pos if c_pos is not None else -1), -idx, cand))

    if higher_in_order:
        higher_in_order.sort(key=lambda item: item[0], reverse=True)
        return higher_in_order[0][1]
    if higher_by_tier:
        higher_by_tier.sort(key=lambda item: (item[0], item[1], item[2]))
        return higher_by_tier[0][3]
    if cur_idx is not None and cur_idx > 0 and cur_key is None and cur_tier is None:
        return candidates[cur_idx - 1]
    return None


def pick_stage_route(
    role: str,
    size: str,
    risk: str,
    run_id: str,
    not_family: str = "",
    escalate_from_tool: str = "",
    escalate_from_model: str = "",
    escalate_from_name: str = "",
) -> dict | None:
    base_cmd = [
        "agent-route",
        "pick",
        "--role",
        role,
        "--size",
        size,
        "--risk",
        risk,
        "--id",
        run_id,
        "--json",
    ]
    if not_family:
        base_cmd.extend(["--not-family", not_family])
    escalating = bool(escalate_from_tool or escalate_from_model or escalate_from_name)
    candidates: list[dict] = []
    try:
        if escalating:
            # Include ask-first candidates so a higher tier requiring approval can be held.
            proc = subprocess.run(base_cmd + ["--include-ask"], capture_output=True, text=True)
            if proc.returncode == 0:
                candidates = parse_pick_output(proc.stdout, role=role, run_id=run_id)
        else:
            proc = subprocess.run(base_cmd, capture_output=True, text=True)
            if proc.returncode == 0:
                candidates = parse_pick_output(proc.stdout, role=role, run_id=run_id)
            if not candidates:
                proc_ask = subprocess.run(base_cmd + ["--include-ask"], capture_output=True, text=True)
                if proc_ask.returncode == 0:
                    candidates = parse_pick_output(proc_ask.stdout, role=role, run_id=run_id)
    except OSError:
        return None
    if role == "qc":
        # The tester stage refuses agy (no headless shell); fall through to the next capable row.
        candidates = [c for c in candidates if c.get("tool") != "agy"]
    if not candidates:
        return None
    if escalating:
        return _select_escalation_candidate(
            candidates,
            role=role,
            escalate_from_tool=escalate_from_tool,
            escalate_from_model=escalate_from_model,
            escalate_from_name=escalate_from_name,
        )
    return candidates[0]


_SHELL_BUILTINS = {
    "if", "then", "else", "elif", "fi", "for", "in", "do", "done", "while", "until",
    "case", "esac", "function", "time", "!", "{", "}", "export", "unset", "local",
    "readonly", "declare", "typeset", "set", "shopt", "cd", "pwd", "echo", "printf",
    "test", "[", "[[", "true", "false", "return", "exit", "shift", "read", "trap",
    "wait", "eval", "exec", "source", ".", ":", "command", "type", "hash", "umask",
    "kill", "jobs", "fg", "bg", "ulimit", "times", "break", "continue", "getopts",
    "let", "builtin", "enable", "help", "logout", "mapfile", "readarray", "select",
    "coproc",
}


def _extract_acceptance_scripts(brief_text: str) -> tuple[list[str], set[str]]:
    scripts: list[str] = []
    direct_exec: set[str] = set()
    header_script = header_segment(brief_text, "Acceptance script")
    if header_script:
        cleaned = unwrap_backticks(header_script)
        if cleaned and cleaned not in scripts:
            scripts.append(cleaned)
    acc = section_text(brief_text, "Acceptance")
    if not acc:
        return scripts, direct_exec
    for line in acc.splitlines():
        # Interpreter invocations: bash|sh|python3|python|node <script>
        for m in re.finditer(r"\b(?:bash|sh|python3?|node)\s+([^\s`'\"|;&()]+)", line):
            token = m.group(1).strip(".,;:")
            if not token or token.startswith("-") or any(ch in token for ch in "$*?<>[]{}"):
                continue
            if token not in scripts:
                scripts.append(token)
        # Explicit ./path script invocations
        for m in re.finditer(r"(?<![A-Za-z0-9_./-])(\./[^\s`'\"|;&()]+)", line):
            token = m.group(1).strip(".,;:")
            if any(ch in token for ch in "$*?<>[]{}"):
                continue
            if token not in scripts:
                scripts.append(token)
            direct_exec.add(token)
        # Backticked .sh paths or test/scripts paths
        for m in re.finditer(r"`([^`\n]+)`", line):
            token = m.group(1).strip()
            if not token or " " in token or any(ch in token for ch in "$*?<>[]{}"):
                continue
            if token.endswith(".sh") or re.match(r"^(?:test|tests|scripts)/[A-Za-z0-9._/-]+\.(?:sh|py|js|mjs|ts)$", token):
                if token not in scripts:
                    scripts.append(token)
    return scripts, direct_exec


def _append_unique(items: list[str], value: str) -> None:
    if value and value not in items:
        items.append(value)


_SHELL_PREFIX_KEYWORDS = {
    "if", "elif", "then", "else", "do", "while", "until", "!", "time", "exec", "nohup", "{", "(",
}

_SHELL_ASSIGN_RE = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*(?:\[[^\]]*\])?\+?=.*$")
_SHELL_REDIR_RE = re.compile(r"^(?:[0-9]+)?(?:>>?|<<-?|<>|>&|<&|&>>?)")


def _strip_shell_comment(line: str) -> str:
    in_sq = False
    in_dq = False
    escaped = False
    for idx, ch in enumerate(line):
        if escaped:
            escaped = False
            continue
        if ch == "\\" and not in_sq:
            escaped = True
            continue
        if ch == "'" and not in_dq:
            in_sq = not in_sq
            continue
        if ch == '"' and not in_sq:
            in_dq = not in_dq
            continue
        if ch == "#" and not in_sq and not in_dq and (idx == 0 or line[idx - 1].isspace()):
            return line[:idx]
    return line


def _logical_shell_lines(block: str) -> list[str]:
    """Return non-heredoc logical shell lines with backslash continuations joined."""
    logical: list[str] = []
    heredoc_end: str | None = None
    heredoc_strip_tabs = False
    buf = ""
    in_sq = False
    in_dq = False

    def _update_quotes(text: str, sq: bool, dq: bool) -> tuple[bool, bool]:
        escaped = False
        for ch in text:
            if escaped:
                escaped = False
                continue
            if ch == "\\" and not sq:
                escaped = True
                continue
            if ch == "'" and not dq:
                sq = not sq
            elif ch == '"' and not sq:
                dq = not dq
        return sq, dq

    for raw_line in block.splitlines():
        if heredoc_end is not None:
            cmp_line = raw_line.lstrip("\t") if heredoc_strip_tabs else raw_line
            if cmp_line.rstrip("\r\n") == heredoc_end:
                heredoc_end = None
                heredoc_strip_tabs = False
            continue

        if in_sq or in_dq:
            in_sq, in_dq = _update_quotes(raw_line, in_sq, in_dq)
            buf += "\n" + raw_line
            if not in_sq and not in_dq and not raw_line.rstrip().endswith("\\"):
                logical.append(buf)
                buf = ""
            continue

        stripped = raw_line.strip()
        if not buf and (not stripped or stripped.startswith("#")):
            continue

        # Detect heredoc opener on the active line (outside quotes)
        no_comment = _strip_shell_comment(raw_line)
        hd = re.search(r"<<(-?)\s*['\"]?([A-Za-z_][A-Za-z0-9_]*)['\"]?", no_comment)
        if hd:
            heredoc_strip_tabs = bool(hd.group(1))
            heredoc_end = hd.group(2)

        if raw_line.rstrip().endswith("\\") and not raw_line.rstrip().endswith("\\\\"):
            buf += raw_line.rstrip()[:-1] + " "
            continue

        full = buf + raw_line
        buf = ""
        in_sq, in_dq = _update_quotes(no_comment, False, False)
        if not in_sq and not in_dq:
            logical.append(full)
        else:
            buf = full

    if buf.strip():
        logical.append(buf)
    return logical


def _extract_command_substitutions(text: str) -> list[str]:
    """Extract inner bodies of $(...) (excluding arithmetic $((...)))."""
    bodies: list[str] = []
    n = len(text)
    i = 0
    in_sq = False
    escaped = False
    while i < n:
        ch = text[i]
        if escaped:
            escaped = False
            i += 1
            continue
        if ch == "\\" and not in_sq:
            escaped = True
            i += 1
            continue
        if ch == "'":
            in_sq = not in_sq
            i += 1
            continue
        if not in_sq and ch == "$" and i + 1 < n and text[i + 1] == "(":
            if i + 2 < n and text[i + 2] == "(":
                i += 3
                continue
            depth = 1
            start = i + 2
            j = start
            sub_sq = False
            sub_dq = False
            sub_esc = False
            while j < n and depth > 0:
                c = text[j]
                if sub_esc:
                    sub_esc = False
                elif c == "\\" and not sub_sq:
                    sub_esc = True
                elif c == "'" and not sub_dq:
                    sub_sq = not sub_sq
                elif c == '"' and not sub_sq:
                    sub_dq = not sub_dq
                elif not sub_sq and not sub_dq:
                    if c == "(":
                        depth += 1
                    elif c == ")":
                        depth -= 1
                j += 1
            if depth == 0:
                bodies.append(text[start : j - 1])
                i = j
                continue
        i += 1
    return bodies


def _split_shell_segments_with_ops(line: str) -> list[tuple[str, str]]:
    """Split a shell line on unquoted &&, ||, ;, | returning (preceding_operator, segment)."""
    segments: list[tuple[str, str]] = []
    buf: list[str] = []
    pending_op = ""
    in_sq = False
    in_dq = False
    escaped = False
    paren_depth = 0
    i = 0
    n = len(line)

    while i < n:
        ch = line[i]
        if escaped:
            buf.append(ch)
            escaped = False
            i += 1
            continue
        if ch == "\\" and not in_sq:
            buf.append(ch)
            escaped = True
            i += 1
            continue
        if ch == "'" and not in_dq:
            in_sq = not in_sq
            buf.append(ch)
            i += 1
            continue
        if ch == '"' and not in_sq:
            in_dq = not in_dq
            buf.append(ch)
            i += 1
            continue
        if not in_sq and not in_dq:
            if ch == "#" and (i == 0 or line[i - 1].isspace()):
                break
            if ch == "$" and i + 1 < n and line[i + 1] == "(":
                paren_depth += 1
                buf.append("$(")
                i += 2
                continue
            if ch == "(" and paren_depth > 0:
                paren_depth += 1
            elif ch == ")" and paren_depth > 0:
                paren_depth -= 1
            if paren_depth == 0:
                if line[i : i + 2] in ("&&", "||", ";;"):
                    op = line[i : i + 2]
                    if op == ";;":
                        op = ";"
                    text = "".join(buf)
                    if text.strip():
                        segments.append((pending_op, text))
                    buf = []
                    pending_op = op
                    i += 2
                    continue
                if ch in (";", "|"):
                    text = "".join(buf)
                    if text.strip():
                        segments.append((pending_op, text))
                    buf = []
                    pending_op = ch
                    i += 1
                    continue
        buf.append(ch)
        i += 1
    text = "".join(buf)
    if text.strip():
        segments.append((pending_op, text))
    return segments


def _split_shell_segments(line: str) -> list[str]:
    """Split a shell line on unquoted &&, ||, ;, | (respecting quotes and parens)."""
    return [seg for _, seg in _split_shell_segments_with_ops(line)]


def _extract_shell_commands(block: str) -> tuple[list[str], list[str]]:
    """Extract required external command names and relative/absolute stub paths from a shell block."""
    commands: list[str] = []
    stub_paths: list[str] = []
    defined_funcs: set[str] = set()
    created_cmds: set[str] = set()
    created_paths: set[str] = set()

    logical_lines = _logical_shell_lines(block)

    def _record_created(target: str) -> None:
        cleaned = target.strip().strip("'\"")
        if not cleaned:
            return
        if not any(ch in cleaned for ch in "$*?<>[]{}()`"):
            created_paths.add(cleaned)
            created_paths.add(cleaned.lstrip("./"))
        if "/" in cleaned:
            base = cleaned.rsplit("/", 1)[-1]
            if base and not any(ch in base for ch in "$*?<>[]{}()`") and re.fullmatch(r"[A-Za-z][A-Za-z0-9._-]*", base):
                created_cmds.add(base)

    # First pass: discover script-defined functions and self-created stubs.
    for line in logical_lines:
        clean_line = _strip_shell_comment(line)
        for m_fn in re.finditer(r"(?:^|[;\s])(?:function\s+)?([A-Za-z_][A-Za-z0-9_-]*)\s*\(\s*\)", clean_line):
            defined_funcs.add(m_fn.group(1))
        for m_fn2 in re.finditer(r"(?:^|[;\s])function\s+([A-Za-z_][A-Za-z0-9_-]*)\b", clean_line):
            defined_funcs.add(m_fn2.group(1))
        for m_redir in re.finditer(r"(?<![0-9&])>>?\s*([^\s|;&()]+)", clean_line):
            _record_created(m_redir.group(1))
        for m_alias in re.finditer(r"\balias\s+([A-Za-z_][A-Za-z0-9._-]*)=", clean_line):
            defined_funcs.add(m_alias.group(1))

    def _process_segment(seg: str, in_case: bool) -> None:
        seg = seg.strip()
        if not seg or seg.startswith("#"):
            return
        for sub in _extract_command_substitutions(seg):
            sub_cmds, sub_stubs = _extract_shell_commands(sub)
            for c in sub_cmds:
                _append_unique(commands, c)
            for s in sub_stubs:
                _append_unique(stub_paths, s)
        # Strip leading function header `name() {`
        m_fhead = re.match(r"^(?:function\s+)?[A-Za-z_][A-Za-z0-9_-]*\s*\(\s*\)\s*\{?\s*(.*)$", seg)
        if m_fhead:
            seg = m_fhead.group(1).strip()
            if not seg:
                return
        elif re.match(r"^function\s+[A-Za-z_][A-Za-z0-9_-]*\s*\{?\s*", seg):
            seg = re.sub(r"^function\s+[A-Za-z_][A-Za-z0-9_-]*\s*\{?\s*", "", seg).strip()
            if not seg:
                return
        # Inside case blocks, strip `pattern)` prefix.
        if in_case:
            m_pat = re.match(r"^[^\"'()\s][^()]*\)\s*(.*)$", seg)
            if m_pat:
                seg = m_pat.group(1).strip()
                if not seg:
                    return
        # Strip leading `(` or `{` attached to first token
        while seg and seg[0] in "({":
            seg = seg[1:].strip()
        while seg and seg[-1] in ")}":
            seg = seg[:-1].strip()
        if not seg:
            return
        try:
            tokens = shlex.split(seg, comments=True)
        except ValueError:
            tokens = seg.split()
        idx = 0
        while idx < len(tokens):
            tok = tokens[idx]
            if tok in _SHELL_PREFIX_KEYWORDS:
                idx += 1
                continue
            if _SHELL_ASSIGN_RE.match(tok):
                idx += 1
                continue
            if _SHELL_REDIR_RE.match(tok):
                # Skip redirection operator and its target if separate token
                if re.fullmatch(r"(?:[0-9]+)?(?:>>?|<<-?|<>|>&|<&|&>>?)", tok):
                    if idx + 1 < len(tokens):
                        _record_created(tokens[idx + 1])
                    idx += 2
                else:
                    idx += 1
                continue
            break
        if idx >= len(tokens):
            return
        cmd = tokens[idx]
        if cmd == "env":
            idx += 1
            while idx < len(tokens) and (tokens[idx].startswith("-") or "=" in tokens[idx]):
                idx += 1
            if idx >= len(tokens):
                return
            cmd = tokens[idx]
        elif cmd == "command":
            idx += 1
            if idx < len(tokens) and tokens[idx].startswith("-"):
                return
            if idx >= len(tokens):
                return
            cmd = tokens[idx]
        elif cmd == "timeout":
            _append_unique(commands, "timeout")
            idx += 1
            while idx < len(tokens) and tokens[idx].startswith("-"):
                if tokens[idx] in ("-k", "-s", "--kill-after", "--signal"):
                    idx += 2
                else:
                    idx += 1
            # Skip duration token
            if idx < len(tokens):
                idx += 1
            if idx >= len(tokens):
                return
            cmd = tokens[idx]

        # Record files created by cp/ln/touch
        if cmd in ("cp", "ln", "touch") and len(tokens) > idx + 1:
            _record_created(tokens[-1])

        # Record sourced local files as stub paths if they contain no variables
        if cmd in ("source", ".") and idx + 1 < len(tokens):
            src_arg = tokens[idx + 1]
            if "/" in src_arg and not any(ch in src_arg for ch in "$*?<>[]{}()`"):
                _append_unique(stub_paths, src_arg)
            return

        # Record local script paths passed to interpreters (e.g. bash test/helper.sh)
        if cmd in ("bash", "sh", "zsh", "python", "python3", "node"):
            arg_idx = idx + 1
            skip_next = False
            while arg_idx < len(tokens):
                tok = tokens[arg_idx]
                if skip_next:
                    skip_next = False
                    arg_idx += 1
                    continue
                if tok in ("-c", "-e", "-m", "-o"):
                    skip_next = True
                    arg_idx += 1
                    continue
                if tok == "-" or tok == "--":
                    break
                if tok.startswith("-"):
                    arg_idx += 1
                    continue
                if "/" in tok and not any(ch in tok for ch in "$*?<>[]{}()`"):
                    _append_unique(stub_paths, tok)
                break

        if not cmd or cmd in _SHELL_BUILTINS or cmd.startswith("-") or cmd.endswith(")"):
            return
        if cmd in ("((", "[[", "]]", "))", "}", "{", "(", ")"):
            return
        if any(ch in cmd for ch in "$*?<>[]{}()`"):
            return
        if "/" in cmd:
            _append_unique(stub_paths, cmd)
        elif re.fullmatch(r"[A-Za-z][A-Za-z0-9._-]*", cmd):
            _append_unique(commands, cmd)

    def _segment_tokens(seg: str, in_case: bool) -> list[str]:
        s = seg.strip()
        while s and s[0] in "({":
            s = s[1:].lstrip()
        if in_case:
            m_pat = re.match(r"^[^\"'()\s][^()]*\)\s*(.*)$", s)
            if m_pat:
                s = m_pat.group(1).strip()
        if not s:
            return []
        try:
            return shlex.split(s, comments=True)
        except ValueError:
            return s.split()

    def _pop_cond(kind: str) -> None:
        for i in range(len(cond_stack) - 1, -1, -1):
            if cond_stack[i] == kind:
                del cond_stack[i]
                return

    cond_stack: list[str] = []
    for line in logical_lines:
        clean_line = _strip_shell_comment(line)
        for op, seg in _split_shell_segments_with_ops(clean_line):
            s = seg.strip()
            if not s:
                continue
            in_case = "case" in cond_stack
            tokens = _segment_tokens(s, in_case)
            idx = 0
            while idx < len(tokens):
                word = tokens[idx]
                while word and word[0] in "({":
                    word = word[1:]
                if word in ("then", "else", "do", "!", "time", "in"):
                    idx += 1
                    continue
                if word == "if":
                    cond_stack.append("if")
                    break
                if word == "elif":
                    break
                if word == "case":
                    cond_stack.append("case")
                    break
                if word in ("while", "until", "for", "select"):
                    cond_stack.append("loop")
                    break
                if word == "fi":
                    _pop_cond("if")
                    break
                if word == "esac":
                    _pop_cond("case")
                    break
                if word == "done":
                    _pop_cond("loop")
                    break
                break
            if cond_stack or op in ("&&", "||"):
                continue
            _process_segment(s, in_case=in_case)

    filtered_cmds = [c for c in commands if c not in defined_funcs and c not in created_cmds]
    filtered_stubs = [
        s for s in stub_paths
        if s not in created_paths and s.lstrip("./") not in created_paths
    ]
    return filtered_cmds, filtered_stubs


def _extract_acceptance_commands_and_stubs(brief_text: str) -> tuple[list[str], list[str]]:
    """Extract required commands (PATH) and harness stub files from brief headers and Acceptance."""
    commands: list[str] = []
    stub_paths: list[str] = []

    for key in ("Stubs", "Acceptance stubs", "Requires"):
        val = header_segment(brief_text, key)
        if not val:
            continue
        for raw_item in re.split(r"[,;]", val):
            item = unwrap_backticks(raw_item).strip()
            if not item or " " in item or any(ch in item for ch in "$*?<>[]{}"):
                continue
            if "/" in item:
                _append_unique(stub_paths, item)
            elif re.fullmatch(r"[A-Za-z][A-Za-z0-9._-]*", item):
                _append_unique(commands, item)

    acc = section_text(brief_text, "Acceptance")
    if not acc:
        return commands, stub_paths

    # 1. Fenced shell blocks inside ## Acceptance
    in_fence = False
    fence_lang = ""
    fence_lines: list[str] = []
    prose_lines: list[str] = []
    for line in acc.splitlines():
        m_open = re.match(r"^[ \t]*```([A-Za-z0-9_-]*)\s*$", line)
        if not in_fence and m_open:
            in_fence = True
            fence_lang = m_open.group(1).lower()
            fence_lines = []
            continue
        if in_fence and re.match(r"^[ \t]*```\s*$", line):
            in_fence = False
            if fence_lang in ("", "sh", "bash", "zsh", "shell"):
                c_list, s_list = _extract_shell_commands("\n".join(fence_lines))
                for c in c_list:
                    _append_unique(commands, c)
                for s in s_list:
                    _append_unique(stub_paths, s)
            fence_lines = []
            continue
        if in_fence:
            fence_lines.append(line)
        else:
            prose_lines.append(line)

    # 2. Prose lines inside ## Acceptance
    for line in prose_lines:
        # Interpreter invocations: bash|sh|python3|python|node|... <arg>
        for m in re.finditer(
            r"\b(bash|sh|python3?|node|ruby|perl|go|npm|pnpm|cargo|pytest|make)\s+([^\s`'\"|;&()]+)",
            line,
        ):
            _append_unique(commands, m.group(1))
        # Explicit stub references: stub `X`, `X` stub
        for m in re.finditer(r"(?:\bstubs?\s+`([^`\n]+)`|`([^`\n]+)`\s+stubs?\b)", line, re.I):
            token = (m.group(1) or m.group(2) or "").strip()
            if not token or " " in token or any(ch in token for ch in "$*?<>[]{}"):
                continue
            if "/" in token:
                _append_unique(stub_paths, token)
            elif re.fullmatch(r"[A-Za-z][A-Za-z0-9._-]*", token):
                _append_unique(commands, token)
        # Explicit "stub(s): a, b" declarations
        m_decl = re.search(r"\bstubs?\s*:\s*([^\n]+)", line, re.I)
        if m_decl:
            for raw_item in re.split(r"[,;]", m_decl.group(1)):
                item = unwrap_backticks(raw_item).strip().rstrip(".")
                if not item or " " in item or any(ch in item for ch in "$*?<>[]{}"):
                    continue
                if "/" in item:
                    _append_unique(stub_paths, item)
                elif re.fullmatch(r"[A-Za-z][A-Za-z0-9._-]*", item):
                    _append_unique(commands, item)
        # Backticked commands / stubs
        for m in re.finditer(r"`([^`\n]+)`", line):
            snippet = m.group(1).strip()
            if not snippet or any(ch in snippet for ch in "$*?<>[]{}"):
                continue
            if re.fullmatch(r"agent-[a-z0-9-]+", snippet):
                _append_unique(commands, snippet)
                continue
            if re.fullmatch(r"(?:\./|stubs/|tests?/stubs/)[A-Za-z0-9._/-]+", snippet):
                _append_unique(stub_paths, snippet)
                continue
            if " " in snippet:
                before = line[:m.start()].rstrip().lower()
                preceded_by_verb = bool(
                    re.search(r"\b(?:run|execute|invoke|call|check|verify|using|with)$", before)
                )
                try:
                    tokens = shlex.split(snippet)
                except ValueError:
                    tokens = snippet.split()
                idx = 0
                while idx < len(tokens) and re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*=.*", tokens[idx]):
                    idx += 1
                if idx < len(tokens):
                    cmd = tokens[idx]
                    rest = tokens[idx + 1:]
                    has_flag_or_path = any(
                        tok.startswith("-") or "/" in tok or tok.endswith((".sh", ".py", ".js", ".ts"))
                        for tok in rest
                    )
                    if cmd not in _SHELL_BUILTINS and not cmd.startswith("-"):
                        if "/" in cmd:
                            _append_unique(stub_paths, cmd)
                        elif re.fullmatch(r"[A-Za-z][A-Za-z0-9._-]*", cmd) and (
                            cmd.startswith("agent-") or has_flag_or_path or preceded_by_verb
                        ):
                            _append_unique(commands, cmd)
    return commands, stub_paths


def _extract_script_requirements(script_path: str) -> tuple[list[str], list[str], str]:
    """Inspect an acceptance script for its shebang interpreter, commands, and stub requirements.

    Returns (commands, stub_paths, interpreter_error).
    """
    commands: list[str] = []
    stub_paths: list[str] = []
    try:
        with open(script_path, encoding="utf-8", errors="replace") as handle:
            content = handle.read(1024 * 1024)
    except OSError:
        return commands, stub_paths, ""

    lines = content.splitlines()
    shebang_interp = ""
    if lines and lines[0].startswith("#!"):
        shebang = lines[0][2:].strip()
        try:
            parts = shlex.split(shebang)
        except ValueError:
            parts = shebang.split()
        if parts:
            if os.path.basename(parts[0]) == "env":
                interp_idx = 1
                while interp_idx < len(parts) and parts[interp_idx].startswith("-"):
                    interp_idx += 1
                if interp_idx < len(parts):
                    interp = parts[interp_idx]
                    shebang_interp = os.path.basename(interp)
                    if shutil.which(interp) is None:
                        return commands, stub_paths, f"harness: missing interpreter {interp} for {script_path}"
            else:
                interp = parts[0]
                shebang_interp = os.path.basename(interp)
                if not (os.path.isfile(interp) and os.access(interp, os.X_OK)):
                    return commands, stub_paths, f"harness: missing interpreter {interp} for {script_path}"

    ext = os.path.splitext(script_path)[1].lower()
    is_shell = shebang_interp in ("sh", "bash", "zsh", "dash", "ksh") or (not shebang_interp and ext == ".sh")
    is_python = shebang_interp.startswith("python") or (not shebang_interp and ext == ".py")

    created_stubs: set[str] = set()
    for line in lines:
        m = re.match(r"^\s*#\s*(?:requires|stubs)\s*:\s*(.+)$", line, re.I)
        if m:
            for raw_item in re.split(r"[,;\s]+", m.group(1).strip()):
                item = unwrap_backticks(raw_item).strip()
                if not item or any(ch in item for ch in "$*?<>[]{}"):
                    continue
                if "/" in item:
                    _append_unique(stub_paths, item)
                elif re.fullmatch(r"[A-Za-z][A-Za-z0-9._-]*", item):
                    _append_unique(commands, item)

    if is_shell:
        logical_lines = _logical_shell_lines(content)
        for line in logical_lines:
            clean_line = _strip_shell_comment(line)
            for m_redir in re.finditer(r"(?<![0-9&])>>?\s*['\"]?((?:\./)?(?:tests?/)?stubs/[A-Za-z0-9._/-]+)['\"]?", clean_line):
                created_stubs.add(m_redir.group(1))
                created_stubs.add(m_redir.group(1).lstrip("./"))
            for m_stub in re.finditer(r"(?<![A-Za-z0-9_./-])((?:\./)?(?:tests?/)?stubs/[A-Za-z0-9._/-]+)", clean_line):
                token = m_stub.group(1).strip(".,;:'\"")
                if not any(ch in token for ch in "$*?<>[]{}"):
                    _append_unique(stub_paths, token)
        sh_cmds, sh_stubs = _extract_shell_commands(content)
        for c in sh_cmds:
            _append_unique(commands, c)
        for s in sh_stubs:
            _append_unique(stub_paths, s)
    else:
        for line in lines:
            stripped = line.lstrip()
            if stripped.startswith("#") or stripped.startswith("//"):
                continue
            for m_stub in re.finditer(r"(?<![A-Za-z0-9_./-])((?:\./)?(?:tests?/)?stubs/[A-Za-z0-9._/-]+)", line):
                token = m_stub.group(1).strip(".,;:'\"")
                if not any(ch in token for ch in "$*?<>[]{}"):
                    _append_unique(stub_paths, token)
        if is_python:
            for m_sub in re.finditer(
                r"subprocess\.(?:run|Popen|check_call|check_output|call)\(\s*\[\s*['\"]([^'\"]+)['\"]",
                content,
            ):
                tok = m_sub.group(1).strip()
                if not tok or any(ch in tok for ch in "$*?<>[]{}"):
                    continue
                if "/" in tok:
                    _append_unique(stub_paths, tok)
                elif re.fullmatch(r"[A-Za-z][A-Za-z0-9._-]*", tok):
                    _append_unique(commands, tok)

    stub_paths = [
        s for s in stub_paths
        if s not in created_stubs and s.lstrip("./") not in created_stubs
    ]
    return commands, stub_paths, ""


def _expected_tester_acceptance_scripts(brief_text: str) -> tuple[str, list[str]]:
    """Return (tester_id, candidate_paths) when the brief declares a Tester: header."""
    tester_val = header_segment(brief_text, "Tester")
    if not tester_val:
        return "", []
    cleaned = unwrap_backticks(tester_val).strip()
    if not cleaned:
        return "", []
    tester_id = cleaned.split()[0].strip(".,;:")
    if not tester_id or tester_id.lower() in ("none", "n/a", "-", "no"):
        return "", []

    slugs: list[str] = []
    if re.match(r"^TST-", tester_id, re.I):
        _append_unique(slugs, tester_id[4:])
    _append_unique(slugs, tester_id)
    m_head = re.match(r"^#\s+([A-Za-z0-9._-]+)\b", brief_text.lstrip())
    if m_head:
        task_id = m_head.group(1)
        _append_unique(slugs, task_id)
        if "-" in task_id:
            prefix, rest = task_id.split("-", 1)
            if prefix.isupper() and rest:
                _append_unique(slugs, rest)

    candidates: list[str] = []
    for slug in slugs:
        for directory in ("test", "tests"):
            for ext in (".sh", ".py", ".mjs", ".js", ".ts"):
                _append_unique(candidates, f"{directory}/{slug}-acceptance{ext}")
    return tester_id, candidates


def _extract_acceptance_refs(brief_text: str) -> list[str]:
    acc = section_text(brief_text, "Acceptance")
    if not acc:
        return []
    refs: list[str] = []
    for m in re.finditer(r"\b(refs/(?:remotes|heads|tags)/[A-Za-z0-9._/-]+)", acc):
        ref = m.group(1).rstrip(".,;:)")
        if ref not in refs:
            refs.append(ref)
    return refs


def _git_ref_exists(repo: str, ref: str) -> bool:
    try:
        proc = subprocess.run(
            ["git", "-C", repo, "rev-parse", "--verify", "--quiet", ref],
            capture_output=True,
            text=True,
        )
        return proc.returncode == 0
    except OSError:
        return False


def _git_has_origin(repo: str) -> bool:
    try:
        proc = subprocess.run(
            ["git", "-C", repo, "remote"],
            capture_output=True,
            text=True,
        )
        return proc.returncode == 0 and "origin" in proc.stdout.split()
    except OSError:
        return False


def tester_smoke(
    brief_path: str,
    worktree: str,
    base_branch: str,
    root: str = "",
    repos: list[dict] | None = None,
) -> tuple[bool, str]:
    """Verify tester harness prerequisites before running the full tester."""
    try:
        with open(brief_path, encoding="utf-8") as handle:
            brief_text = handle.read()
    except OSError as exc:
        return False, f"harness: cannot read brief {brief_path}: {exc}"

    check_repos = repos if repos else [{"repo": "", "worktree": worktree}]
    worktrees = [entry.get("worktree") or worktree for entry in check_repos if entry.get("worktree") or worktree]
    if not worktrees:
        worktrees = [worktree]

    if base_branch:
        for entry in check_repos:
            wt = entry.get("worktree") or worktree
            label = entry.get("repo") or ""
            ref_name = (
                f"refs/remotes/origin/{base_branch}"
                if _git_has_origin(wt)
                else f"refs/heads/{base_branch}"
            )
            if not _git_ref_exists(wt, ref_name):
                suffix = f" in {label}" if label else ""
                return False, f"harness: missing ref {ref_name}{suffix}"

    for ref in _extract_acceptance_refs(brief_text):
        if not _git_ref_exists(worktree, ref):
            return False, f"harness: missing ref {ref}"

    scripts, direct_exec = _extract_acceptance_scripts(brief_text)
    commands, stub_paths = _extract_acceptance_commands_and_stubs(brief_text)

    if not scripts:
        tester_id, candidate_scripts = _expected_tester_acceptance_scripts(brief_text)
        if tester_id and candidate_scripts:
            matched_rel: str | None = None
            for rel in candidate_scripts:
                if any(os.path.isfile(os.path.join(wt, rel)) for wt in worktrees):
                    matched_rel = rel
                    break
            if matched_rel is None:
                return False, f"harness: missing acceptance script for {tester_id} (expected {candidate_scripts[0]})"
            scripts.append(matched_rel)

    # Check acceptance scripts strictly inside the tester's worktree(s) (never root fallback).
    for script in scripts:
        found_path: str | None = None
        if os.path.isabs(script):
            if os.path.isfile(script):
                found_path = script
        else:
            for wt in worktrees:
                candidate = os.path.join(wt, script)
                if os.path.isfile(candidate):
                    found_path = candidate
                    break
        if found_path is None:
            return False, f"harness: missing acceptance script {script}"
        if script in direct_exec and not os.access(found_path, os.X_OK):
            return False, f"harness: acceptance script not executable {script}"
        sc_cmds, sc_stubs, interp_err = _extract_script_requirements(found_path)
        if interp_err:
            return False, interp_err
        for c in sc_cmds:
            _append_unique(commands, c)
        for s in sc_stubs:
            _append_unique(stub_paths, s)

    for stub_path in stub_paths:
        if stub_path in scripts:
            continue
        if os.path.isabs(stub_path):
            found = os.path.isfile(stub_path)
        else:
            found = any(os.path.isfile(os.path.join(wt, stub_path)) for wt in worktrees)
        if not found:
            return False, f"harness: missing harness stub {stub_path}"

    for cmd in commands:
        if shutil.which(cmd) is None:
            return False, f"harness: missing stub/command {cmd}"

    return True, "ok"


def extract_acceptance(brief_text: str) -> str:
    """Extract Acceptance / Output criteria only (never diff instructions)."""
    parts = []
    for name in ("Acceptance", "Output"):
        body = section_text(brief_text, name)
        if body and body.strip():
            parts.append(f"## {name}\n{body.strip()}")
    if not parts:
        for name in ("Goal", "Input"):
            body = section_text(brief_text, name)
            if body and body.strip():
                parts.append(f"## {name}\n{body.strip()}")
                break
    return "\n\n".join(parts)


def extract_output_bullets(brief_text: str) -> list[str]:
    body = section_text(brief_text, "Output")
    if not body:
        return []
    cleaned = unfenced(body)
    bullets: list[str] = []
    current: list[str] = []
    for line in cleaned.splitlines():
        if re.match(r"^[ \t]*#{1,6}\s", line):
            if current:
                bullets.append(" ".join(current).strip())
                current = []
            continue
        m = re.match(r"^(?:[-*]|\d+[.)])\s+(?:\[[ xX]\]\s+)?(.*)$", line)
        if m:
            if current:
                bullets.append(" ".join(current).strip())
            current = [m.group(1).strip()]
            continue
        if current and re.match(r"^[ \t]+\S", line):
            current.append(line.strip())
        elif not line.strip():
            if current:
                bullets.append(" ".join(current).strip())
                current = []
    if current:
        bullets.append(" ".join(current).strip())
    return [b for b in bullets if b]


def _significant_tokens(text: str) -> set[str]:
    tokens: set[str] = set()
    for code in re.findall(r"`([^`]+)`", text):
        for piece in re.findall(r"[a-z0-9_./:-]{2,}", code.lower()):
            if piece not in STOPWORDS:
                tokens.add(piece)
    for word in re.findall(r"[a-z0-9_./-]{3,}", text.lower()):
        cleaned = word.strip(".,;:()[]{}\"'`")
        if len(cleaned) >= 3 and cleaned not in STOPWORDS:
            tokens.add(cleaned)
    return tokens


def _meaningful_evidence(text: str) -> bool:
    stripped = text.strip().strip("`*_ ")
    if len(stripped) < 2 or PLACEHOLDER_RE.match(stripped) or _BARE_CLAIM_RE.match(stripped):
        return False
    return bool(re.search(r"[A-Za-z0-9]", stripped))


def _has_concrete_ref(text: str, bullet_lower: str = "", bullet_tokens: set[str] | None = None) -> bool:
    for m in _EVIDENCE_REF_RE.finditer(text):
        tok = m.group(0).strip(" ([")
        inner = tok.strip("` ")
        if PLACEHOLDER_RE.match(inner) or _BARE_CLAIM_RE.match(inner):
            continue
        if "/" in inner and "." not in inner and ":" not in inner and inner.count("/") == 1:
            if all(PLACEHOLDER_RE.match(p) or _BARE_CLAIM_RE.match(p) for p in inner.split("/")):
                continue
        if bullet_lower and tok.lower() in bullet_lower:
            if bullet_tokens is None or _significant_tokens(tok).issubset(bullet_tokens):
                continue
        return True
    return False


def _report_heading(line: str) -> tuple[int, str] | None:
    m = re.match(r"^(#{1,6})\s+(.+?)\s*$", line.strip())
    if not m:
        return None
    text = re.sub(r"[*_`]+", "", m.group(2)).strip()
    return len(m.group(1)), text


_OTHER_SECTION_RE = re.compile(
    r"^(?:acceptance|verify|verification|tests?|files|changes?|summary|result|"
    r"deviations?|needs|biggest|notes?|evidence)\b",
    re.I,
)


def _mapping_table_bounds(lines: list[str]) -> tuple[int, int] | None:
    for i in range(len(lines) - 1):
        header = lines[i].strip()
        if not (header.startswith("|") and header.endswith("|") and header.count("|") >= 3):
            continue
        sep = lines[i + 1].strip()
        if not (sep.startswith("|") and sep.endswith("|") and sep.count("|") >= 3):
            continue
        cells = [c.strip() for c in sep.strip("|").split("|")]
        if not cells or not all(re.fullmatch(r":?-+:?", c) for c in cells):
            continue
        end = i + 2
        while end < len(lines):
            row = lines[end].strip()
            if row.startswith("|") and row.endswith("|") and row.count("|") >= 3:
                end += 1
                continue
            break
        return i, end
    return None


def _select_report_output_text(report_text: str) -> str:
    """Scope to the report's Output mapping section or mapping table."""
    cleaned = unfenced(report_text)
    lines = cleaned.splitlines()
    for i, line in enumerate(lines):
        head = _report_heading(line)
        if not head:
            continue
        level, text = head
        if _OTHER_SECTION_RE.match(text) or not re.search(r"\boutputs?\b", text, re.I):
            continue
        end = len(lines)
        for j in range(i + 1, len(lines)):
            nxt = _report_heading(lines[j])
            if not nxt:
                continue
            nlevel, ntext = nxt
            if nlevel <= level or _OTHER_SECTION_RE.match(ntext):
                end = j
                break
        return "\n".join(lines[i + 1 : end])
    bounds = _mapping_table_bounds(lines)
    if bounds:
        start, end = bounds
        return "\n".join(lines[start:end])
    return cleaned


def _extract_brief_item_id(text: str) -> str | None:
    s = text.strip().lstrip("*_`")
    m = re.match(r"^\[([A-Za-z][A-Za-z0-9_-]*\d+(?:\.\d+)*)\](?:\s|$|[:.)—-])", s)
    if not m:
        m = re.match(r"^([A-Za-z]{1,8}[-_]?\d+(?:\.\d+)*)\s*(?:[:)—]|--)", s)
    return m.group(1).upper() if m else None


def _parse_entry_id(text: str, allow_bare_number: bool = False) -> tuple[str | None, int | None, int | None, str]:
    """Return (explicit_id, explicit_num, plain_num, remainder)."""
    s = re.sub(r"^(?:\*\*|__|`)([^*_`]+?)(?:\*\*|__|`)(\s|$|[:.)—-])", r"\1\2", text.strip())
    m = re.match(r"^(?:(?:Output|Bullet|Item)\s*#?(\d+)|#(\d+)|\[#?(\d+)\])(?:\s*(?:[:.)—]|--|-)\s*|\s+|$)(.*)$", s, re.I)
    if m:
        num = int(m.group(1) or m.group(2) or m.group(3))
        return None, num, None, m.group(4).strip()
    m = re.match(r"^\[([A-Za-z][A-Za-z0-9_-]*\d+(?:\.\d+)*)\](?:\s*(?:[:.)—]|--|-)\s*|\s+|$)(.*)$", s)
    if not m:
        m = re.match(r"^([A-Za-z]{1,8}[-_]?\d+(?:\.\d+)*)(?:\s*(?:[:.)—]|--)\s*|\s+(?:—|--)\s*|$)(.*)$", s)
    if m:
        tok = m.group(1).upper()
        mo = re.fullmatch(r"[OB]-?(\d+)", tok)
        return tok, (int(mo.group(1)) if mo else None), None, m.group(2).strip()
    if allow_bare_number and re.fullmatch(r"\d+[.)]?", s):
        return None, int(s.rstrip(".)")), None, ""
    m = re.match(r"^(\d+)[.)]\s+(.*)$", s)
    if m:
        return None, None, int(m.group(1)), m.group(2).strip()
    return None, None, None, text.strip()


def _entry_is_not_done(entry: dict) -> bool:
    if entry.get("checkbox_unchecked"):
        return True
    if any(
        re.fullmatch(r"\[[ ~-]\]", c) or _NOT_DONE_RE.fullmatch(c.rstrip(".!")) or PLACEHOLDER_RE.match(c)
        for c in (re.sub(r"`[^`]*`", "", cell).strip("*_ ") for cell in (entry.get("cells") or [])[1:])
    ):
        return True
    if any(_NOT_DONE_RE.fullmatch((entry.get(k) or "").strip().strip("*_` .!")) for k in ("evidence", "body")):
        return True
    lines = [entry.get("body") or entry.get("full", "")]
    for cline in entry.get("cont_lines") or []:
        c = re.sub(r"^(?:[-*]|\d+[.)])\s+", "", cline.strip())
        if re.match(r"^\[[ ~-]\]", c) or _NOT_DONE_RE.fullmatch(c.strip("*_` .!")):
            return True
        lines.append(c)
    plain = "\n".join(re.sub(r"\*+", "", re.sub(r"`[^`]*`", "", ln)).strip() for ln in lines)
    pat = _NOT_DONE_RE.pattern
    return bool(re.search(
        rf"\bstatus\s*[:=]\s*{pat}\b|^(?:[\[(]\s*{pat}\s*[\])]|{pat}\s*:)|[\[(]\s*{pat}\s*[\])][.,!]?$",
        plain,
        re.I | re.M,
    ))


def _parse_report_entries(report_text: str) -> list[dict]:
    scoped = _select_report_output_text(report_text)
    entries: list[dict] = []
    lines = scoped.splitlines()
    bounds = _mapping_table_bounds(lines)
    if bounds:
        lines = lines[bounds[0] : bounds[1]]
    i = 0
    subsection = 0
    while i < len(lines):
        raw = lines[i]
        stripped = raw.strip()
        if not stripped:
            i += 1
            continue
        if re.match(r"^#{1,6}\s+", stripped):
            subsection += 1
            i += 1
            continue
        # Markdown table row: | col1 | col2 | ... |
        if stripped.startswith("|") and stripped.endswith("|") and stripped.count("|") >= 3:
            cells = [c.strip() for c in stripped.strip("|").split("|")]
            i += 1
            if all(re.fullmatch(r":?-+:?", c) for c in cells if c):
                continue
            head0 = re.sub(r"[*`]+", "", cells[0]).strip().lower()
            next_is_sep = False
            if i < len(lines):
                ns = lines[i].strip()
                if ns.startswith("|") and ns.endswith("|") and ns.count("|") >= 3:
                    ns_cells = [c.strip() for c in ns.strip("|").split("|")]
                    next_is_sep = bool(ns_cells) and all(re.fullmatch(r":?-+:?", c) for c in ns_cells if c)
            if next_is_sep or (len(cells) >= 2 and head0 in ("output", "bullet", "item", "requirement", "criterion", "criteria", "deliverable", "id", "#")):
                continue
            eid, enum, _pnum, rem = _parse_entry_id(cells[0], allow_bare_number=True)
            entries.append({
                "full": " ".join(c for c in cells if c).strip(),
                "body": " ".join(c for c in cells[1:] if c).strip() if (eid or enum is not None) else (rem or cells[0]),
                "evidence": " | ".join(c for c in cells[1:] if c),
                "cells": cells,
                "explicit_id": eid,
                "explicit_num": enum,
                "plain_num": None,
                "checkbox_unchecked": False,
                "has_explicit_sep": True,
                "cont_lines": [],
                "is_table": True,
                "subsection": subsection,
            })
            continue
        # Bullet, checkbox, numbered, or explicit ID/Output line
        indent = len(raw) - len(raw.lstrip(" \t"))
        m = re.match(r"^(?:([-*])\s+|(\d+)[.)]\s+)(?:\[([xX ~-])\]\s+)?(.*)$", stripped)
        if m:
            plain_num = int(m.group(2)) if m.group(2) else None
            box = m.group(3)
            head_body = m.group(4).strip()
        else:
            eid0, enum0, _, _ = _parse_entry_id(stripped)
            if not eid0 and enum0 is None:
                i += 1
                continue
            plain_num, box, head_body = None, None, stripped
        checkbox_unchecked = box is not None and box.lower() != "x"
        eid, enum, nested_num, body = _parse_entry_id(head_body)
        if plain_num is None:
            plain_num = nested_num
        if (eid or enum is not None) and not checkbox_unchecked:
            mb = re.match(r"^\[([xX ~-])\]\s+(.*)$", body)
            if mb:
                checkbox_unchecked = mb.group(1).lower() != "x"
                body = mb.group(2).strip()
        cont_lines: list[str] = []
        i += 1
        while i < len(lines):
            nxt = lines[i]
            nxt_s = nxt.strip()
            if not nxt_s or re.match(r"^(?:#{1,6}\s|\|)", nxt_s):
                break
            nxt_indent = len(nxt) - len(nxt.lstrip(" \t"))
            if nxt_indent > indent or re.match(r"^(?:Evidence|Proof|Verified|Tested|Status)\s*:", nxt_s, re.I):
                cont_lines.append(nxt_s)
                i += 1
                continue
            break
        full = " ".join([head_body] + cont_lines).strip()
        evidence = " ".join(cont_lines)
        has_explicit_sep = bool(cont_lines)
        if not has_explicit_sep:
            candidates: list[tuple[int, int, str]] = []
            for rank, sep in enumerate((" — ", " -- ", " -> ", " => ", " | ", ": ")):
                pos = body.find(sep)
                if pos >= 0:
                    candidates.append((pos, rank, body[pos + len(sep) :].strip()))
            ev_m = re.search(r"\b(?:evidence|proof|verified|tested)\s*[:=]\s*(.+)$", body, re.I)
            if ev_m:
                candidates.append((ev_m.start(), 0, ev_m.group(1).strip()))
            if candidates:
                candidates.sort(key=lambda c: (c[0], c[1]))
                evidence, has_explicit_sep = candidates[0][2], True
        entries.append({
            "full": full,
            "body": body,
            "evidence": evidence,
            "cells": [],
            "explicit_id": eid,
            "explicit_num": enum,
            "plain_num": plain_num,
            "checkbox_unchecked": checkbox_unchecked,
            "has_explicit_sep": has_explicit_sep,
            "cont_lines": cont_lines,
            "is_table": False,
            "subsection": subsection,
        })
    return entries


def _entry_has_evidence_for_bullet(entry: dict, bullet: str, bullet_tokens: set[str]) -> bool:
    if _entry_is_not_done(entry):
        return False
    bullet_lower = bullet.lower()
    evidence = entry.get("evidence", "")
    if entry.get("has_explicit_sep"):
        if not _meaningful_evidence(evidence):
            return False
        ev_tokens = _significant_tokens(evidence)
        if ev_tokens and ev_tokens.issubset(bullet_tokens) and evidence.lower() in bullet_lower:
            return False
        if entry.get("is_table") and not _PATH_REF_RE.search(evidence):
            return False
        return _has_concrete_ref(evidence) or bool(re.search(r"\bexit\s+0\b", evidence, re.I))
    body = (entry.get("body") or entry["full"]).strip()
    if body.lower() in bullet_lower:
        return False
    return _has_concrete_ref(body, bullet_lower, bullet_tokens)


def _plain_numbers_use_order(entries: list[dict], num_bullets: int) -> bool:
    plain = [e for e in entries if e["plain_num"] is not None]
    if not plain:
        return False
    nums = [e["plain_num"] for e in plain]
    if len(nums) > 1 and all(n == 1 for n in nums):
        return True
    if nums == list(range(len(nums))) and len(nums) == num_bullets:
        return True
    by_sub: dict[int, list[int]] = {}
    for e in plain:
        by_sub.setdefault(e["subsection"], []).append(e["plain_num"])
    return len(by_sub) > 1 and sum(1 for seq in by_sub.values() if seq[0] == 1) >= 2


def format_acceptance_refusal(missing: list[str]) -> str:
    shown = "; ".join(missing[:5])
    if len(missing) > 5:
        shown += f" (+{len(missing) - 5} more)"
    return f"missing mapping ({shown}). Rule: {ACCEPTANCE_MAPPING_RULE}"


def check_acceptance_gate(brief_text: str, report_text: str) -> tuple[bool, list[str]]:
    """Verify the coder report maps every ## Output item 1-to-1 by ID/number or order."""
    bullets = extract_output_bullets(brief_text)
    if not bullets:
        return True, []
    entries = _parse_report_entries(report_text) if report_text and report_text.strip() else []
    if not entries:
        return False, [f"bullet {i}: {b[:80]}" for i, b in enumerate(bullets, 1)]

    brief_ids = [_extract_brief_item_id(b) for b in bullets]
    brief_has_ids = any(brief_ids)
    bullet_tokens = [_significant_tokens(b) for b in bullets]
    plain_is_order = _plain_numbers_use_order(entries, len(bullets))
    use_id_mode = any(
        e["explicit_num"] is not None
        or (brief_has_ids and e["explicit_id"] is not None)
        or (not plain_is_order and e["plain_num"] is not None)
        for e in entries
    )

    matched: dict[int, int] = {}
    if use_id_mode:
        used: set[int] = set()
        for b_idx, b_id in enumerate(brief_ids, 1):
            if b_id is None:
                continue
            for e_idx, e in enumerate(entries):
                if e_idx not in used and e["explicit_id"] == b_id:
                    matched[b_idx] = e_idx
                    used.add(e_idx)
                    break
        for b_idx in range(1, len(bullets) + 1):
            if b_idx in matched:
                continue
            for e_idx, e in enumerate(entries):
                num = e["explicit_num"] if e["explicit_num"] is not None else (None if plain_is_order else e["plain_num"])
                if e_idx not in used and num == b_idx:
                    matched[b_idx] = e_idx
                    used.add(e_idx)
                    break
    else:
        for b_idx in range(1, min(len(bullets), len(entries)) + 1):
            matched[b_idx] = b_idx - 1

    missing: list[str] = []
    for b_idx, (bullet, b_tokens) in enumerate(zip(bullets, bullet_tokens), 1):
        if b_idx not in matched:
            missing.append(f"bullet {b_idx}: {bullet[:80]}")
            continue
        entry = entries[matched[b_idx]]
        if _entry_is_not_done(entry):
            missing.append(f"bullet {b_idx} (not done): {bullet[:80]}")
        elif not _entry_has_evidence_for_bullet(entry, bullet, b_tokens):
            if entry.get("is_table"):
                missing.append(f"bullet {b_idx} (row {b_idx}, missing evidence): {bullet[:80]}")
            else:
                missing.append(f"bullet {b_idx} (missing evidence): {bullet[:80]}")
    if not use_id_mode and len(entries) > len(bullets):
        missing.append(f"count mismatch: {len(entries)} unnumbered report items for {len(bullets)} brief Output items")
    return not missing, missing


def _safe_mtime(root: str, name: str) -> int | None:
    try:
        directory = safefile.logs_fd(os.path.abspath(root))
        try:
            fd = safefile.open_file(directory, name, os.O_RDONLY)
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
        directory = safefile.logs_fd(os.path.abspath(root))
        try:
            fd = safefile.open_file(directory, name, os.O_RDONLY)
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


def _named_report_paths(brief_text: str, ident: str, pm_dir: str) -> list[str]:
    found: list[str] = []
    patterns = (
        r"(?im)^\s*(?:[-*]\s*)?report(?:\s+(?:file|path))?\s*[:=]\s*`?([^`\s]+\.md)`?",
        r"(?i)\b(?:write|save|put)\s+(?:the\s+|your\s+)?report\s+(?:at|in|to)\s+`?([^`\s]+\.md)`?",
        r"(?i)\breport\s+(?:file\s+)?(?:at|is)\s+`?([^`\s]+\.md)`?",
        r"`([^`\n]*reports/[^`\n]*\.md)`",
    )
    header_values: list[str] = []
    for key in ("Report", "Report file", "Report path"):
        segment = header_segment(brief_text, key)
        if segment:
            header_values.append(segment)
    for pattern in patterns:
        for match in re.finditer(pattern, brief_text):
            header_values.append(match.group(1))
    for value in header_values:
        spans = re.findall(r"`([^`\n]+)`", value)
        tokens = spans or value.split()
        for token in tokens:
            raw = token.strip().strip("'\"").rstrip(".,;:)'\"")
            if not raw.endswith(".md"):
                continue
            raw = raw.replace("<ID>", ident).replace("{ID}", ident).replace("$ID", ident)
            raw = raw.replace("<pm_dir>", pm_dir).replace("{pm_dir}", pm_dir)
            if any(ch in raw for ch in "<>"):
                continue
            if raw not in found:
                found.append(raw)
    return found


def acceptance_report_files(brief_text: str, root: str, ident: str) -> list[tuple[str, str | None]]:
    """Return (display path, full path) candidates for the acceptance gate."""
    root_real = os.path.realpath(root)
    pm_dir = resolve_pm_dir(root)
    default_report = os.path.join(pm_dir, "reports", ident + ".md")
    candidates: list[tuple[str, str]] = []
    for raw in [default_report] + _named_report_paths(brief_text, ident, pm_dir):
        full = raw if os.path.isabs(raw) else os.path.join(root, raw)
        candidates.append((full, raw))

    def display(path: str) -> str:
        try:
            rel = os.path.relpath(os.path.realpath(path), root_real)
            if rel != ".." and not rel.startswith(".." + os.sep):
                return rel.replace(os.sep, "/")
        except ValueError:
            pass
        return path

    result = [("build/logs/" + ident + ".out", None)]
    seen = set()
    for full, _raw in candidates:
        key = os.path.realpath(full)
        if key in seen:
            continue
        seen.add(key)
        result.append((display(full), full))
    return result


def outside_owns_files(brief_text: str, worktree: str, ident: str, brief_path: str = "", root: str = "") -> list[str]:
    """Changed paths in the worktree (vs HEAD, plus untracked) that lie outside the brief's Owns."""
    owns = [re.sub(r"^(?:\./)+", "", p).rstrip("/") for p in owns_paths(header_segment(brief_text, "Owns") or "")]
    if not owns:
        return []
    try:
        out = subprocess.check_output(
            ["git", "status", "--porcelain=v1", "-z", "--untracked-files=all"], cwd=worktree, stderr=subprocess.DEVNULL
        ).split(b"\0")
    except (OSError, subprocess.CalledProcessError):
        return []
    paths: list[str] = []
    i = 0
    while i < len(out) and out[i]:
        item = out[i]
        i += 1
        paths.append(os.fsdecode(item[3:]))
        if item[:2].find(b"R") >= 0 or item[:2].find(b"C") >= 0:
            if i < len(out):
                paths.append(os.fsdecode(out[i]))
                i += 1
    skip = ("build/logs/", "docs/STATUS.md", "docs/token_log.md")
    report_rels = set()
    for _label, full in acceptance_report_files(brief_text, root or worktree, ident):
        if full:
            report_rels.add(os.path.relpath(os.path.realpath(full), os.path.realpath(worktree)))
    brief_rel = os.path.relpath(os.path.realpath(brief_path), os.path.realpath(worktree)) if brief_path else ""
    result = []
    for path in sorted(set(paths)):
        if path.startswith(skip) or path == brief_rel or path in report_rels:
            continue
        if not owns_covers_path(owns, path):
            result.append(path)
    return result


def outside_owns_report_line(report_text: str) -> str | None:
    match = re.search(r"^\W*Outside Owns:\s*(.*)$", report_text or "", re.M | re.I)
    return match.group(1).strip() if match else None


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


def parse_findings(text: str) -> tuple[list[str], bool, bool]:
    """Return (precise_findings, has_design, has_missing) from reviewer output."""
    findings: list[str] = []
    has_design = False
    has_missing = False
    for raw in text.splitlines():
        line = raw.rstrip("\r\n")
        if re.match(r"^MISSING:", line):
            has_missing = True
        if re.match(r"^([-*] )?DESIGN:", line):
            has_design = True
        norm = re.sub(r"^(?:[-*] |[0-9]+\. )", "", line)
        m = re.match(r"^`([^`]+)`(.*)$", norm)
        if m:
            norm = m.group(1) + m.group(2)
        if re.match(r"^(.+):([0-9]+) — (.+)$", norm):
            findings.append(norm)
    return findings, has_design, has_missing


def parse_tester_verdict(text: str) -> str:
    verdicts = re.findall(r"^VERDICT: (PASS|FAIL)$", text, re.M)
    return verdicts[-1] if verdicts else "none"


def resolve_coder_model_key(data: dict, tool: str, model: str = "", provider: str = "") -> str | None:
    rows = [
        (key[6:], row)
        for key, row in data.items()
        if key.startswith("model.") and isinstance(row, dict) and row.get("tool") == tool
    ]
    matched = [(name, row) for name, row in rows if models.provider_matches(row, provider)]
    if model:
        by_id = [
            (name, row)
            for name, row in matched
            if row.get("id") == model or name == model or name == f"{tool}-{model}"
        ]
        if by_id:
            return by_id[0][0]
        by_any = [
            (name, row)
            for name, row in rows
            if row.get("id") == model or name == model or name == f"{tool}-{model}"
        ]
        if by_any:
            return by_any[0][0]
        return None
    defaults = [(name, row) for name, row in matched if row.get("tool_default")]
    if defaults:
        return defaults[0][0]
    if len(matched) == 1:
        return matched[0][0]
    return None


def escalate_coder(
    tool: str,
    model: str,
    provider: str,
    fix_minutes: int,
    ident: str,
) -> dict | None:
    """Pick the next higher active non-ask-first coding model from routing.coding_high."""
    data = models.load_registry()
    current_key = resolve_coder_model_key(data, tool, model, provider)
    order = data["routing"].get("coding_high", [])
    allowed_tools = data.get("allowed_tools")
    allowed_set = set(allowed_tools) if allowed_tools is not None else None

    if current_key in order:
        start_idx = order.index(current_key) - 1
    else:
        start_idx = len(order) - 1

    for idx in range(start_idx, -1, -1):
        cand_name = order[idx]
        cand = data.get("model." + cand_name)
        if not isinstance(cand, dict):
            continue
        if "coding" not in cand.get("roles", []):
            continue
        if models.skip_reason(cand, excluded=set(), include_ask=False, allowed_tools=allowed_set) is not None:
            continue
        launch = cand["launch"]
        flags = models.provider_flags(cand)
        if flags:
            launch += " " + flags
        effort = cand.get("effort", "")
        if "{effort}" in launch and not effort:
            continue
        rendered = (
            launch.replace("{ID}", ident)
            .replace("{effort}", effort)
            .replace("{minutes}", str(fix_minutes))
            .replace("{model}", cand["id"])
        )
        argv = shlex.split(rendered)
        if cand["tool"] in ("claude", "opencode") and "--role" not in argv:
            argv.extend(["--role", "coding"])
        if cand["tool"] == "agy" and cand["id"].startswith("claude-") and "--allow-claude" not in argv:
            argv.append("--allow-claude")
        return {
            "name": cand_name,
            "tool": cand["tool"],
            "id": cand["id"],
            "quota_pool": cand["quota_pool"],
            "argv": argv,
        }
    return None


def build_resume_cmd(coder_argv: list[str], root: str, ident: str, prompt: str) -> list[str]:
    """Construct a --resume command preserving original coder wrapper flags."""
    if len(coder_argv) < 2:
        raise ValueError("invalid coder command")
    wrapper = coder_argv[0]
    run_id = coder_argv[1]
    result = [wrapper, run_id]
    value_flags = {
        "--model", "--provider", "--providers", "--role", "--effort",
        "--minutes", "--account", "--preset", "--sandbox", "--flags", "--brief",
    }
    bool_flags = {"--allow-claude", "--jail", "--append"}
    i = 2
    while i < len(coder_argv):
        arg = coder_argv[i]
        if arg == "--resume":
            i += 2
            continue
        if arg in value_flags and i + 1 < len(coder_argv):
            result.extend([arg, coder_argv[i + 1]])
            i += 2
            continue
        if arg in bool_flags:
            result.append(arg)
            i += 1
            continue
        if arg.startswith("--"):
            result.append(arg)
            i += 1
            continue
        # Positional prompt: drop old prompt and stop.
        break
    resume_target = "last"
    if wrapper == "agent-deepseek":
        log_text = _safe_read_text(root, ident + ".log", 1048576) or ""
        found = ""
        for line in log_text.splitlines():
            if line.startswith("session: "):
                candidate = line[len("session: "):].strip()
                if candidate:
                    found = candidate
        if found:
            resume_target = found
    result.extend(["--resume", resume_target, prompt])
    return result


def main(argv: list[str]) -> int:
    if not argv:
        return 2
    cmd = argv[0]
    if cmd == "init":
        ident = argv[1]
        init_args = [arg for arg in argv[2:] if arg != "--quality"]
        tree = init_args[0] if init_args and init_args[0] else None
        quality_enabled = "--quality" in argv[2:]
        init_pipeline(ident, tree=tree, quality_enabled=quality_enabled)
        return 0
    if cmd == "stage":
        # stage ID STAGE STATUS [--agent A] [--model M] [--account ACC] [--started now|null|V]
        #   [--ended now|null|V] [--inc-attempt] [--edge E] [--question Q] [--state S]
        #   [--fix-rounds N] [--tree T]
        ident, stage_name, status = argv[1], argv[2], argv[3]
        kwargs: dict = {"status": status}
        i = 4
        while i < len(argv):
            flag = argv[i]
            if flag == "--inc-attempt":
                kwargs["inc_attempt"] = True
                i += 1
            elif flag in ("--agent", "--model", "--account", "--started", "--ended", "--edge", "--question", "--state", "--fix-rounds", "--tree", "--diff-lines"):
                val = argv[i + 1]
                key = flag[2:].replace("-", "_")
                kwargs[key] = None if val == "__NULL__" else val
                i += 2
            else:
                return 2
        update_stage(ident, stage_name, **kwargs)
        return 0
    if cmd == "top":
        ident = argv[1]
        kwargs = {}
        i = 2
        while i < len(argv):
            flag = argv[i]
            val = argv[i + 1]
            key = flag[2:].replace("-", "_")
            kwargs[key] = None if val == "__NULL__" else val
            i += 2
        update_top(ident, **kwargs)
        return 0
    if cmd == "pool-wait":
        ident, stage_name = argv[1], argv[2]
        agent = argv[3] if len(argv) > 3 and argv[3] else None
        model = argv[4] if len(argv) > 4 and argv[4] else None
        account = argv[5] if len(argv) > 5 and argv[5] else None
        set_pool_wait(ident, stage_name, agent=agent, model=model, account=account)
        return 0
    if cmd == "reset-from":
        ident, from_stage = argv[1], argv[2]
        also = argv[3].split(",") if len(argv) > 3 and argv[3] else []
        reset_from(ident, from_stage, also_reset=also)
        return 0
    if cmd == "tree-hash":
        with open(argv[1], encoding="utf-8") as handle:
            snap = json.load(handle)
        print(tree_hash(snap))
        return 0
    if cmd == "should-test":
        brief_path = argv[1]
        no_review = len(argv) > 2 and argv[2] in ("1", "--no-review")
        no_tester = "--no-tester" in argv[2:] or (len(argv) > 3 and argv[3] == "1")
        with open(brief_path, encoding="utf-8") as handle:
            text = handle.read()
        try:
            return 0 if should_run_test(text, no_review=no_review, no_tester=no_tester) else 1
        except ValueError as exc:
            print(str(exc), file=sys.stderr)
            return 2
    if cmd == "stage-plan":
        brief_path = argv[1]
        rest = argv[2:]
        positional = [arg for arg in rest if arg in ("0", "1")]
        no_review = (positional[0] == "1") if positional else "--no-review" in rest
        no_tester = (positional[1] == "1") if len(positional) > 1 else "--no-tester" in rest
        as_sh = "--sh" in rest
        with open(brief_path, encoding="utf-8") as handle:
            text = handle.read()
        try:
            plan = stage_plan(text, brief_path=brief_path, no_review=no_review, no_tester=no_tester,
                              force_test="--force-test" in rest)
        except ValueError as exc:
            print(str(exc), file=sys.stderr)
            return 2
        if as_sh:
            print("BRIEF_SIZE=" + shlex.quote(plan["size"]))
            print("BRIEF_RISK=" + shlex.quote(plan["risk"]))
            print("PLAN_RUN_CODE=" + ("1" if plan["run_code"] else "0"))
            print("PLAN_RUN_TEST=" + ("1" if plan["run_test"] else "0"))
            print("PLAN_TEST_SKIP_EDGE=" + shlex.quote(plan["test_skip_edge"]))
            print("PLAN_RUN_REVIEW=" + ("1" if plan["run_review"] else "0"))
            print("PLAN_REVIEW_SKIP_EDGE=" + shlex.quote(plan["review_skip_edge"]))
            print("PLAN_QUALITY_FORCE=" + ("1" if plan["quality_forced"] else "0"))
            print("PLAN_RUN_CHECK=" + ("1" if plan["run_check"] else "0"))
            print("PLAN_CHECK_SKIP_EDGE=" + shlex.quote(plan["check_skip_edge"]))
        else:
            print(json.dumps(plan))
        return 0
    if cmd == "render-prompt":
        stage, root, out_file, ctx_file = argv[1], argv[2], argv[3], argv[4]
        try:
            with open(ctx_file, encoding="utf-8") as handle:
                ctx = json.load(handle)
            rendered, _tpl_path = render_prompt(stage, root, ctx)
            with open(out_file, "w", encoding="utf-8") as handle:
                handle.write(rendered)
        except (OSError, ValueError, PromptTemplateError) as exc:
            print(str(exc), file=sys.stderr)
            return 2
        return 0
    if cmd == "pick-route":
        role, size, risk, run_id = argv[1], argv[2], argv[3], argv[4]
        not_family = ""
        esc_tool = ""
        esc_model = ""
        esc_name = ""
        i = 5
        while i < len(argv):
            flag = argv[i]
            if flag == "--not-family" and i + 1 < len(argv):
                not_family = argv[i + 1]
                i += 2
            elif flag == "--escalate-tool" and i + 1 < len(argv):
                esc_tool = argv[i + 1]
                i += 2
            elif flag == "--escalate-model" and i + 1 < len(argv):
                esc_model = argv[i + 1]
                i += 2
            elif flag == "--escalate-name" and i + 1 < len(argv):
                esc_name = argv[i + 1]
                i += 2
            else:
                return 2
        choice = pick_stage_route(
            role=role,
            size=size,
            risk=risk,
            run_id=run_id,
            not_family=not_family,
            escalate_from_tool=esc_tool,
            escalate_from_model=esc_model,
            escalate_from_name=esc_name,
        )
        if choice is None:
            return 1
        print(json.dumps(choice))
        return 0
    if cmd == "coder-family":
        tool = argv[1] if len(argv) > 1 else ""
        model = argv[2] if len(argv) > 2 else ""
        provider = argv[3] if len(argv) > 3 else ""
        print(coder_family(tool, model, provider))
        return 0
    if cmd == "tester-smoke":
        brief_path, worktree, base_branch = argv[1], argv[2], argv[3]
        root = argv[4] if len(argv) > 4 else ""
        repos = None
        if len(argv) > 5 and argv[5] and os.path.isfile(argv[5]):
            try:
                with open(argv[5], encoding="utf-8") as handle:
                    loaded = json.load(handle)
                if isinstance(loaded, list) and loaded:
                    repos = loaded
            except (OSError, ValueError):
                repos = None
        ok_smoke, reason = tester_smoke(brief_path, worktree, base_branch, root=root, repos=repos)
        if ok_smoke:
            print(reason)
            return 0
        print(reason)
        return 1
    if cmd == "acceptance-text":
        with open(argv[1], encoding="utf-8") as handle:
            print(extract_acceptance(handle.read()))
        return 0
    if cmd == "outside-owns":
        with open(argv[1], encoding="utf-8") as handle:
            print("\n".join(outside_owns_files(handle.read(), argv[2], argv[3], argv[1], argv[2])))
        return 0
    if cmd == "acceptance-gate":
        brief_path, root, ident = argv[1], argv[2], argv[3]
        with open(brief_path, encoding="utf-8") as handle:
            brief_text = handle.read()
        outside = outside_owns_files(brief_text, argv[4], ident, brief_path, root) if len(argv) > 4 and argv[4] else []
        files = acceptance_report_files(brief_text, root, ident)
        read_names: list[str] = []
        best_missing: list[str] | None = None
        outside_reason = ""
        report_files = [(label, full) for label, full in files[1:] if full is not None]
        if report_files and extract_output_bullets(brief_text) and not any(os.path.exists(full) for _label, full in report_files):
            print("Report file missing: " + " or ".join(label for label, _full in report_files) + ". Files read: " + ", ".join(label for label, _full in files))
            return 1
        for label, full in files:
            read_names.append(label)
            if full is None:
                text = _safe_read_text(root, ident + ".out", 262144) or ""
            else:
                text = _safe_read_repo_file(root, full, 262144) or ""
            passed, missing = check_acceptance_gate(brief_text, text)
            if passed and outside and outside_owns_report_line(text) is None:
                passed, missing = False, []
                outside_reason = "report has no `Outside Owns:` line but the diff touches paths outside Owns: " + ", ".join(outside[:10])
            if passed:
                return 0
            if best_missing is None or len(missing) < len(best_missing):
                best_missing = missing
        if outside_reason:
            print("acceptance gate: " + outside_reason + ". Add the line `Outside Owns: <files or none>` to the report. Files read: " + ", ".join(read_names))
            return 1
        print(format_acceptance_refusal(best_missing or []) + " Files read: " + ", ".join(read_names))
        return 1
    if cmd == "question-state":
        root, ident = argv[1], argv[2]
        print(json.dumps(question_state(root, ident)))
        return 0
    if cmd == "read-answer":
        root, ident = argv[1], argv[2]
        prev = int(argv[3]) if len(argv) > 3 else 0
        print(read_answer_text(root, ident, prev))
        return 0
    if cmd == "check-cache-get":
        ident, repo, cur_hash = argv[1], argv[2], argv[3]
        cached = read_check_cache(ident, repo, cur_hash, argv[4] if len(argv) > 4 else "")
        if cached is None:
            return 1
        print(str(cached.get("checked_at") or "")[:10] or "unknown")
        return 0
    if cmd == "check-cache-set":
        ident, repo, cur_hash, rc = argv[1], argv[2], argv[3], int(argv[4])
        write_check_cache(ident, repo, cur_hash, rc, argv[5] if len(argv) > 5 else "")
        return 0
    if cmd == "check-cache-clear":
        with record_lock(argv[1]):
            try:
                os.unlink(check_cache_path(argv[1]))
            except FileNotFoundError:
                pass
        return 0
    if cmd in ("verify-record", "verify-reused"):
        # A passing Verify line equal to repo.typecheck is recorded per repo + tree; check reuses it.
        cwd, line = argv[1], argv[2]
        def cfg(key):
            r = subprocess.run([sys.executable, os.path.join(os.path.dirname(os.path.abspath(__file__)), "config.py"), key],
                               cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
            return r.stdout.strip() if r.returncode == 0 else ""
        typecheck = cfg("repo.typecheck")
        if not typecheck or line.strip() != typecheck:
            return 1
        try:
            patterns = [x for x in cfg("repo.check_ignore_paths").splitlines() if x]
            key = check_content_key(cwd, typecheck, patterns, "typecheck")
            common = subprocess.run(["git", "rev-parse", "--path-format=absolute", "--git-common-dir"], cwd=cwd, check=True,
                                    stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True).stdout.strip()
        except (OSError, subprocess.CalledProcessError):
            return 1
        rec = os.path.join(common, "agent-kit-check", "tc-" + key)
        if cmd == "verify-reused":
            return 0 if os.path.isfile(rec) else 1
        os.makedirs(os.path.dirname(rec), exist_ok=True)
        with open(rec, "w", encoding="utf-8") as handle:
            handle.write("pass\n")
        return 0
    if cmd == "known-reds":
        # known-reds <list> <log> <exit>: exit 0 only when the test step is the only failing step and every
        # failure it reports is a `FAIL <path>` on the list. Steps announce themselves as `STEP <name> ok|FAIL`.
        # Fail closed: no STEP lines, any other failing step, a killed/timed-out run, or no FAIL line -> not green.
        import re
        try:
            listed = open(argv[1], encoding="utf-8", errors="replace").read()
            code = int(argv[3]) if len(argv) > 3 else 1
        except (OSError, ValueError):
            return 1
        known = {t[2:] if t.startswith("./") else t for t in re.findall(r"[\w@./-]+\.\w+", listed.replace("`", " "))}
        text = re.sub(r"\x1b\[[0-9;]*m", "", open(argv[2], encoding="utf-8", errors="replace").read())
        steps, failing = {}, []
        for line in text.splitlines():
            m = re.match(r"\s*STEP\s+(\S+)\s+(ok|FAIL)\s*$", line)
            if m:
                steps[m.group(1)] = steps.get(m.group(1)) != "FAIL" and m.group(2) or "FAIL"
            m = re.match(r"\s*FAIL\s+(\S+)", line)
            if m and m.group(1) not in failing:
                failing.append(m.group(1))
        unknown = [f for f in failing if f not in known]
        for f in unknown:
            print("UNKNOWN-RED " + f)
        failed_steps = sorted(n for n, v in steps.items() if v == "FAIL")
        if code in (124, 137, 143) or code < 0 or code > 128:
            print("UNKNOWN-RED (check killed or timed out, exit %d)" % code)
            return 1
        if failed_steps != ["test"]:
            print("UNKNOWN-RED (failing steps: %s)" % (", ".join(failed_steps) or "none reported"))
            return 1
        if not failing:
            print("UNKNOWN-RED (test step failed with no FAIL <path> line)")
            return 1
        if unknown:
            return 1
        for f in failing:
            print("KNOWN-RED " + f)
        return 0
    if cmd == "check-key":
        cwd, check_cmd = argv[1], argv[2]
        patterns = [line for line in (argv[3] if len(argv) > 3 else "").splitlines() if line]
        try:
            print(check_content_key(cwd, check_cmd, patterns, argv[4] if len(argv) > 4 else ""))
        except (OSError, subprocess.CalledProcessError):
            return 1
        return 0
    if cmd == "validate-rerun":
        ident, from_stage, cur_hash, entry_path = argv[1], argv[2], argv[3], argv[4]
        with open(entry_path, encoding="utf-8") as handle:
            entry = json.load(handle)
        ok, also_reset, err = validate_rerun(ident, from_stage, cur_hash, entry)
        if not ok:
            print("agent-chain: " + err, file=sys.stderr)
            return 2
        print(",".join(also_reset))
        return 0
    if cmd == "escalate":
        tool, model, provider, fix_min, ident = argv[1], argv[2], argv[3], int(argv[4]), argv[5]
        try:
            choice = escalate_coder(tool, model, provider, fix_min, ident)
        except models.RegistryError as exc:
            print(str(exc), file=sys.stderr)
            return 2
        if choice is None:
            return 1
        print(json.dumps(choice))
        return 0
    if cmd == "resume-cmd":
        root, ident, prompt = argv[1], argv[2], argv[3]
        coder_argv = argv[4:]
        print(json.dumps(build_resume_cmd(coder_argv, root, ident, prompt)))
        return 0
    if cmd == "coder-model-info":
        tool, model, provider = argv[1], argv[2], argv[3]
        try:
            data = models.load_registry()
            key = resolve_coder_model_key(data, tool, model, provider)
            if key and ("model." + key) in data:
                print(data["model." + key]["id"])
            else:
                print(model)
        except models.RegistryError:
            print(model)
        return 0
    return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
