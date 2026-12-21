#!/usr/bin/env python3
"""Fixed pipeline state machine persistence, acceptance gate, check cache, and escalation."""
from __future__ import annotations

import contextlib
import datetime
import fcntl
import hashlib
import json
import math
import os
import re
import shlex
import stat
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from brief_lint import header_segment, header_text, section_text, unfenced
import models
import safefile

STAGES = ("code", "verify", "test", "review", "join", "check")
STATUSES = ("pending", "running", "pass", "fail", "held", "skipped")
_UNSET = object()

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


def make_record(ident: str, state: str = "running", fix_rounds: int = 0, tree: str | None = None) -> dict:
    return {
        "id": ident,
        "state": state,
        "stages": [empty_stage(name) for name in STAGES],
        "fix_rounds": int(fix_rounds),
        "tree": tree,
    }


def read_pipeline(ident: str, directory: str | None = None) -> dict | None:
    try:
        with open(pipeline_path(ident, directory=directory), encoding="utf-8") as handle:
            data = json.load(handle)
        return data if isinstance(data, dict) and isinstance(data.get("stages"), list) else None
    except (OSError, ValueError, TypeError):
        return None


def _ensure_stages(record: dict) -> dict:
    existing = {s["name"]: s for s in record.get("stages", []) if isinstance(s, dict) and "name" in s}
    stages = []
    for name in STAGES:
        stage = empty_stage(name)
        if name in existing:
            stage.update(existing[name])
        stages.append(stage)
    record["stages"] = stages
    return record


def init_pipeline(ident: str, state: str = "running", fix_rounds: int = 0, tree: str | None = None) -> dict:
    with record_lock(ident):
        record = make_record(ident, state=state, fix_rounds=fix_rounds, tree=tree)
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
) -> dict:
    if stage_name not in STAGES:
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
    if from_stage not in STAGES:
        raise ValueError(f"unknown stage: {from_stage}")
    idx = STAGES.index(from_stage)
    to_reset = set(STAGES[idx:]) | set(also_reset)
    with record_lock(ident):
        record = read_pipeline(ident) or make_record(ident)
        _ensure_stages(record)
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
    for stage in record.get("stages", []):
        if isinstance(stage, dict) and stage.get("status") == "held":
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
    encoded = json.dumps(files, sort_keys=True, separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(encoded).hexdigest()


def validate_rerun(ident: str, from_stage: str, current_hash: str, entry: dict) -> tuple[bool, list[str], str]:
    """Validate that upstream stages that would be skipped passed on the matching tree."""
    if from_stage not in STAGES:
        return False, [], f"unknown stage: {from_stage} (expected one of {', '.join(STAGES)})"
    record = read_pipeline(ident)
    stage_map = {}
    if record:
        stage_map = {s["name"]: s for s in record.get("stages", []) if isinstance(s, dict) and "name" in s}
    stage_trees = entry.get("stage_trees") if isinstance(entry.get("stage_trees"), dict) else {}
    fallback_hash = entry.get("tree_hash") or (record.get("tree") if record else None)
    if not fallback_hash and isinstance(entry.get("tree"), dict):
        fallback_hash = tree_hash(entry["tree"])

    idx = STAGES.index(from_stage)
    upstream = list(STAGES[:idx])
    also_reset: list[str] = []

    for stage_name in upstream:
        stage_info = stage_map.get(stage_name)
        status = stage_info.get("status") if isinstance(stage_info, dict) else None

        # Parallel fork special case: if rerunning from review and test had not passed/skipped
        # (e.g., chain killed mid-fork), test will be rerun alongside review rather than skipped.
        if from_stage == "review" and stage_name == "test" and status not in ("pass", "skipped"):
            also_reset.append("test")
            continue

        if status == "skipped":
            continue

        if record is not None and status != "pass":
            return False, [], f"cannot rerun from {from_stage}: upstream stage {stage_name} has not passed (status: {status or 'unknown'})"

        recorded = stage_trees.get(stage_name) or fallback_hash
        if not recorded:
            return False, [], f"cannot rerun from {from_stage}: no recorded tree hash for upstream stage {stage_name}"
        if recorded != current_hash:
            return (
                False,
                [],
                f"cannot rerun from {from_stage}: tree changed since upstream stage {stage_name} "
                f"(recorded {recorded}, current {current_hash})",
            )

    return True, also_reset, ""


def read_check_cache(ident: str, repo: str, current_hash: str) -> dict | None:
    try:
        with open(check_cache_path(ident), encoding="utf-8") as handle:
            data = json.load(handle)
        if (
            isinstance(data, dict)
            and data.get("tree") == current_hash
            and data.get("repo") == repo
            and isinstance(data.get("exit_code"), int)
        ):
            return data
    except (OSError, ValueError, TypeError):
        pass
    return None


def write_check_cache(ident: str, repo: str, current_hash: str, exit_code: int) -> None:
    with record_lock(ident):
        atomic_write_json(
            check_cache_path(ident),
            {
                "id": ident,
                "repo": repo,
                "tree": current_hash,
                "exit_code": int(exit_code),
                "checked_at": now_iso(),
            },
            prefix=".check-",
        )


def should_run_test(brief_text: str, no_review: bool = False) -> bool:
    if no_review:
        return False
    size = header_segment(brief_text, "Size")
    if size:
        first = size.split()[0].strip().rstrip(".,;").upper()
        if first in ("M", "L"):
            return True
    risk = header_segment(brief_text, "Risk")
    if risk and risk.lower().startswith("high"):
        return True
    head = header_text(brief_text)
    if re.search(r"(?:^|[·.\s])Risk:\s*high\b", head, re.I | re.M):
        return True
    return False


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
        m = re.match(r"^[-*]\s+(.*)$", line)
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
    if len(stripped) < 2:
        return False
    if PLACEHOLDER_RE.match(stripped):
        return False
    return bool(re.search(r"[A-Za-z0-9]", stripped))


def _parse_report_entries(report_text: str) -> list[dict]:
    cleaned = unfenced(report_text)
    entries: list[dict] = []
    lines = cleaned.splitlines()
    i = 0
    while i < len(lines):
        raw = lines[i]
        stripped = raw.strip()
        if not stripped:
            i += 1
            continue
        # Markdown table row: | col1 | col2 | ...
        if stripped.startswith("|") and stripped.endswith("|") and stripped.count("|") >= 3:
            cells = [c.strip() for c in stripped.strip("|").split("|")]
            i += 1
            if all(re.fullmatch(r":?-+:?", c) for c in cells if c):
                continue
            if len(cells) >= 2 and cells[0].lower() in ("output", "bullet", "item", "requirement", "criterion", "#"):
                continue
            label = cells[0]
            evidence = " | ".join(c for c in cells[1:] if c)
            entries.append({
                "full": f"{label} {evidence}".strip(),
                "label": label,
                "evidence": evidence,
                "explicit_indices": _extract_explicit_indices(label),
                "has_explicit_sep": True,
                "has_continuation": False,
            })
            continue
        # Bullet, numbered, or explicit Output/Bullet line
        m = re.match(r"^(?:[-*]\s+(?:\[[xX ]\]\s+)?|(\d+)[.)]\s+|(?:Output|Bullet)\s+#?(\d+)\s*[:—>-]\s*)(.*)$", stripped, re.I)
        if m:
            num_idx = int(m.group(1)) if m.group(1) else None
            explicit_idx = int(m.group(2)) if m.group(2) else None
            head_body = m.group(3).strip()
            cont_lines: list[str] = []
            i += 1
            while i < len(lines):
                nxt = lines[i]
                if not nxt.strip():
                    break
                if re.match(r"^(?:[-*]\s+|\d+[.)]\s+|#{1,6}\s|\|)", nxt.strip()):
                    break
                if re.match(r"^[ \t]+\S", nxt) or re.match(r"^(?:Evidence|Proof|Verified)\s*:", nxt.strip(), re.I):
                    cont_lines.append(nxt.strip())
                    i += 1
                else:
                    break
            full = " ".join([head_body] + cont_lines).strip()
            evidence = ""
            has_explicit_sep = False
            if cont_lines:
                evidence = " ".join(cont_lines)
                has_explicit_sep = True
            else:
                # Prefer strong explicit separators first
                for sep in (" — ", " -- ", " -> ", " => ", " | "):
                    if sep in head_body:
                        _, rhs = head_body.rsplit(sep, 1)
                        evidence = rhs.strip()
                        has_explicit_sep = True
                        break
                if not has_explicit_sep:
                    ev_m = re.search(r"\b(?:evidence|proof|verified|tested)\s*[:=]\s*(.+)$", head_body, re.I)
                    if ev_m:
                        evidence = ev_m.group(1).strip()
                        has_explicit_sep = True
                    elif ": " in head_body:
                        _, rhs = head_body.rsplit(": ", 1)
                        evidence = rhs.strip()
            indices = _extract_explicit_indices(head_body)
            if explicit_idx is not None:
                indices.add(explicit_idx)
            entries.append({
                "full": full,
                "label": head_body,
                "evidence": evidence,
                "explicit_indices": indices,
                "numbered_index": num_idx,
                "has_explicit_sep": has_explicit_sep,
                "has_continuation": bool(cont_lines),
            })
            continue
        i += 1
    return entries


def _extract_explicit_indices(text: str) -> set[int]:
    indices: set[int] = set()
    for m in re.finditer(r"\b(?:output|bullet)\s*#?(\d+)(?:\s*[-–]\s*#?(\d+))?", text, re.I):
        a = int(m.group(1))
        b = int(m.group(2)) if m.group(2) else a
        if a <= b <= a + 20:
            indices.update(range(a, b + 1))
    return indices


def _entry_has_evidence_for_bullet(entry: dict, bullet: str, bullet_tokens: set[str]) -> bool:
    evidence = entry.get("evidence", "")
    if entry.get("has_explicit_sep"):
        if not _meaningful_evidence(evidence):
            return False
        # Reject if evidence is literally just the tail of the bullet itself with no extra tokens
        ev_tokens = _significant_tokens(evidence)
        if ev_tokens and ev_tokens.issubset(bullet_tokens) and evidence.lower() in bullet.lower():
            return False
        return True
    # No strong separator; require meaningful extra tokens beyond the bullet itself
    if not _meaningful_evidence(evidence):
        # Maybe parenthetical evidence at the end: "... (lib/foo.py:12, test ok)"
        paren = re.search(r"\(([^()]{3,})\)\s*$", entry["full"])
        if paren and _meaningful_evidence(paren.group(1)):
            evidence = paren.group(1)
        else:
            return False
    ev_tokens = _significant_tokens(evidence)
    extra = ev_tokens - bullet_tokens
    if not extra:
        return False
    if evidence.lower() in bullet.lower():
        return False
    return True


def check_acceptance_gate(brief_text: str, report_text: str) -> tuple[bool, list[str]]:
    """Verify the coder report maps every ## Output bullet of the brief to evidence."""
    bullets = extract_output_bullets(brief_text)
    if not bullets:
        return True, []
    if not report_text or not report_text.strip():
        return False, [f"bullet {i}: {b[:80]}" for i, b in enumerate(bullets, 1)]

    entries = _parse_report_entries(report_text)
    if not entries:
        return False, [f"bullet {i}: {b[:80]}" for i, b in enumerate(bullets, 1)]

    bullet_tokens_list = [_significant_tokens(b) for b in bullets]
    entry_tokens_list = [_significant_tokens(e["full"]) for e in entries]

    # Score candidate (bullet_idx, entry_idx) pairs
    candidates: list[tuple[float, int, int]] = []
    for b_idx, (bullet, b_tokens) in enumerate(zip(bullets, bullet_tokens_list), 1):
        for e_idx, (entry, e_tokens) in enumerate(zip(entries, entry_tokens_list)):
            if not _entry_has_evidence_for_bullet(entry, bullet, b_tokens):
                continue
            explicit = b_idx in entry["explicit_indices"]
            numbered = entry.get("numbered_index") == b_idx
            overlap = len(b_tokens & e_tokens)
            if not b_tokens:
                matched = bullet.lower() in entry["full"].lower() or explicit
                score = 2.0 if explicit else (1.0 if matched else 0.0)
            else:
                needed = min(len(b_tokens), max(2, math.ceil(len(b_tokens) * 0.4)))
                ratio = overlap / len(b_tokens)
                if explicit:
                    score = 3.0 + ratio
                elif numbered and overlap >= 1:
                    score = 2.0 + ratio
                elif overlap >= needed:
                    score = 1.0 + ratio
                else:
                    score = 0.0
            if score > 0.0:
                candidates.append((score, b_idx, e_idx))

    candidates.sort(key=lambda item: (-item[0], item[1], item[2]))
    matched_bullets: set[int] = set()
    used_entries: set[int] = set()
    for score, b_idx, e_idx in candidates:
        if b_idx in matched_bullets:
            continue
        # An entry can satisfy multiple bullets only if it explicitly names multiple indices.
        if e_idx in used_entries and len(entries[e_idx]["explicit_indices"]) <= 1:
            continue
        matched_bullets.add(b_idx)
        used_entries.add(e_idx)

    missing = [
        f"bullet {i}: {b[:80]}"
        for i, b in enumerate(bullets, 1)
        if i not in matched_bullets
    ]
    return len(missing) == 0, missing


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
        tree = argv[2] if len(argv) > 2 and argv[2] else None
        init_pipeline(ident, tree=tree)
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
            elif flag in ("--agent", "--model", "--account", "--started", "--ended", "--edge", "--question", "--state", "--fix-rounds", "--tree"):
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
        no_review = len(argv) > 2 and argv[2] == "1"
        with open(brief_path, encoding="utf-8") as handle:
            text = handle.read()
        return 0 if should_run_test(text, no_review=no_review) else 1
    if cmd == "acceptance-text":
        with open(argv[1], encoding="utf-8") as handle:
            print(extract_acceptance(handle.read()))
        return 0
    if cmd == "acceptance-gate":
        brief_path, root, ident = argv[1], argv[2], argv[3]
        with open(brief_path, encoding="utf-8") as handle:
            brief_text = handle.read()
        report_text = _safe_read_text(root, ident + ".out", 262144) or ""
        passed, missing = check_acceptance_gate(brief_text, report_text)
        if passed:
            return 0
        print("; ".join(missing[:5]))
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
        cached = read_check_cache(ident, repo, cur_hash)
        if cached is None:
            return 1
        print(cached["exit_code"])
        return 0
    if cmd == "check-cache-set":
        ident, repo, cur_hash, rc = argv[1], argv[2], argv[3], int(argv[4])
        write_check_cache(ident, repo, cur_hash, rc)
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
