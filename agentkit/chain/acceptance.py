"""Acceptance text extraction and coder-report acceptance gate."""
from __future__ import annotations

import os
import re
import subprocess
from typing import Any

from agentkit.shared import deps
from agentkit.shared.paths import covers
from agentkit.chain.stage_plan import report_rel, resolve_pm_dir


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


def extract_acceptance(brief_text: str) -> str:
    """Extract Acceptance / Output criteria only (never diff instructions)."""
    parts = []
    for name in ("Acceptance", "Output"):
        body = deps.brief.section_text(brief_text, name)
        if body and body.strip():
            parts.append(f"## {name}\n{body.strip()}")
    if not parts:
        for name in ("Goal", "Input"):
            body = deps.brief.section_text(brief_text, name)
            if body and body.strip():
                parts.append(f"## {name}\n{body.strip()}")
                break
    return "\n\n".join(parts)


def latest_run_text(text: str) -> str:
    """Only the latest run's section of <ID>.out: text after the last run/turn separator."""
    lines = text.replace("\r\n", "\n").replace("\r", "\n").splitlines(keepends=True)
    start = 0
    for index, line in enumerate(lines):
        if line.startswith("--- agent-run resume ") or line.strip() == "--- resumed turn ---":
            start = index + 1
    return "".join(lines[start:])


def extract_output_bullets(brief_text: str) -> list[str]:
    body = deps.brief.section_text(brief_text, "Output")
    if not body:
        return []
    cleaned = deps.brief.unfenced(body)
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


def _heading_end(lines: list[str], start: int, level: int) -> int:
    for j in range(start + 1, len(lines)):
        nxt = _report_heading(lines[j])
        if not nxt:
            continue
        nlevel, ntext = nxt
        if nlevel <= level or _OTHER_SECTION_RE.match(ntext):
            return j
    return len(lines)


def _section_has_mapping(lines: list[str]) -> bool:
    if _mapping_table_bounds(lines):
        return True
    for raw in lines:
        s = raw.strip()
        m = re.match(r"^(?:[-*]\s+|\d+[.)]\s+)(?:\[[xX ~-]\]\s+)?(.*)$", s)
        if m:
            body = m.group(1).strip()
        else:
            eid, enum, _, _ = _parse_entry_id(s)
            if not eid and enum is None:
                continue
            body = s
        if re.search(r"(?:—|--|->|=>|\|)", body) and _has_concrete_ref(body):
            return True
    return False


def _select_report_output_text(report_text: str) -> str:
    """Scope to the report's Output mapping section or mapping table."""
    brief: Any = deps.brief
    cleaned = str(brief.unfenced(report_text))
    lines = cleaned.splitlines()
    first: list[str] | None = None
    for i, line in enumerate(lines):
        head = _report_heading(line)
        if not head:
            continue
        level, text = head
        if _OTHER_SECTION_RE.match(text) or not re.search(r"\boutputs?\b", text, re.I):
            continue
        body = lines[i + 1 : _heading_end(lines, i, level)]
        if first is None:
            first = body
        if _section_has_mapping(body):
            return "\n".join(body)
    if first is not None:
        return "\n".join(first)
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
        segment = deps.brief.header_segment(brief_text, key)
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


def acceptance_report_files(brief_text: str, root: str, ident: str, report_root: str = "") -> list[tuple[str, str | None]]:
    """Return (display path, full path) candidates for the acceptance gate.

    Args:
        brief_text: full brief.
        root: root whose config names ``pm.pm_dir``.
        ident: task identifier.
        report_root: task tree holding the report; defaults to ``root``.
    """
    base = report_root or root
    root_real = os.path.realpath(base)
    candidates: list[tuple[str, str]] = []
    for raw in [report_rel(root, ident)] + _named_report_paths(brief_text, ident, resolve_pm_dir(root)):
        full = raw if os.path.isabs(raw) else os.path.join(base, raw)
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
    """Changed paths in the worktree (vs HEAD, plus untracked) that lie outside the brief's Owns.

    Args:
        brief_text: full brief.
        worktree: task tree whose diff is checked.
        ident: task identifier.
        brief_path: brief file, never listed.
        root: root whose config names ``pm.pm_dir``; defaults to ``worktree``.
    """
    owns = [re.sub(r"^(?:\./)+", "", p).rstrip("/") for p in deps.brief.owns_paths(deps.brief.header_segment(brief_text, "Owns") or "")]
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
    skip = ("build/logs/", "build/reports/", "docs/STATUS.md", "docs/token_log.md")
    report_rels = set()
    for _label, full in acceptance_report_files(brief_text, root or worktree, ident, worktree):
        if full:
            report_rels.add(os.path.relpath(os.path.realpath(full), os.path.realpath(worktree)))
    brief_rel = os.path.relpath(os.path.realpath(brief_path), os.path.realpath(worktree)) if brief_path else ""
    result = []
    for path in sorted(set(paths)):
        if path.startswith(skip) or path == brief_rel or path in report_rels:
            continue
        if not covers(owns, path):
            result.append(path)
    return result


def outside_owns_report_line(report_text: str) -> str | None:
    match = re.search(r"^\W*Outside Owns:\s*(.*)$", report_text or "", re.M | re.I)
    return match.group(1).strip() if match else None


def _allowed_header(brief_text: str, key: str) -> bool:
    brief: Any = deps.brief
    value = str(brief.header_segment(brief_text, key) or "")
    return bool(re.match(r"^allowed\s+(?:—|-)\s+\S", value.strip()))


def mass_edit_limit(root: str) -> int:
    """Max files outside Owns before the gate stops (`chain.mass_edit_limit`, default 5)."""
    config: Any = deps.config
    try:
        mode = "workspace" if config.workspace_header(os.path.join(root, ".agent-kit.toml")) else "repo"
        return int(config.load_full(root, mode)[0].get("chain.mass_edit_limit", 5))
    except (OSError, ValueError, TypeError, KeyError, config.ConfigError):
        return 5


def mass_edit_refusal(brief_text: str, outside: list[str], limit: int) -> str | None:
    """Stop text when more than `limit` files lie outside Owns and the brief has no `Mass-edit: allowed — <reason>`."""
    if len(outside) <= limit or _allowed_header(brief_text, "Mass-edit"):
        return None
    return (f"mass edit: {len(outside)} files outside Owns (limit {limit}): " + ", ".join(outside[:10])
            + ". Record legacy debt in tool config (ruff per-file-ignores, format exclude, baseline) and revert the edits,"
            " or add the brief header `Mass-edit: allowed — <reason>`")


__all__ = [
    'mass_edit_limit',
    'mass_edit_refusal',
    'STOPWORDS',
    'PLACEHOLDER_RE',
    '_BARE_CLAIM_RE',
    'ACCEPTANCE_MAPPING_RULE',
    '_NOT_DONE_RE',
    '_EVIDENCE_REF_RE',
    '_PATH_REF_RE',
    'extract_acceptance',
    'extract_output_bullets',
    'latest_run_text',
    '_significant_tokens',
    '_meaningful_evidence',
    '_has_concrete_ref',
    '_report_heading',
    '_OTHER_SECTION_RE',
    '_mapping_table_bounds',
    '_select_report_output_text',
    '_extract_brief_item_id',
    '_parse_entry_id',
    '_entry_is_not_done',
    '_parse_report_entries',
    '_entry_has_evidence_for_bullet',
    '_plain_numbers_use_order',
    'format_acceptance_refusal',
    'check_acceptance_gate',
    '_named_report_paths',
    'acceptance_report_files',
    'outside_owns_files',
    'outside_owns_report_line',
]
