#!/usr/bin/env python3
"""Tier 1 quality gate and shared quality-review helpers (config, diff size, checklist)."""
from __future__ import annotations

import fnmatch
import json
import os
import re
from pathlib import Path
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import config as kit_config

LEVELS = ("BLOCK", "SHOULD", "NOTE")
FINDING_RE = re.compile(
    r"^(.*?):([0-9]+) — (?:\*\*|`)?(?:LEVEL:\s*)?(?:\*\*|`)?"
    r"(BLOCK|SHOULD|NOTE)(?:(?:\*\*|`)?(?::|[ \t]+(?:—|-)(?:[ \t]+|$))(?:\*\*|`)?)\s*(.*)$"
)
VERDICT_RE = re.compile(r"^(?:\*\*|`)?VERDICT:\s*(?:\*\*|`)?(PASS|FAIL|FIX)(?:\*\*|`)?$")
PY_DEF_RE = re.compile(r"^(\s*)(?:async\s+)?def\s+[A-Za-z_]\w*\s*\(")
JS_DEF_RE = re.compile(
    r"^\s*(?:export\s+)?(?:default\s+)?(?:async\s+)?function\s+[A-Za-z_$][\w$]*\s*\("
    r"|^\s*(?:export\s+)?(?:const|let|var)\s+[A-Za-z_$][\w$]*\s*=\s*(?:async\s*)?(?:\([^)]*\)|[A-Za-z_$][\w$]*)\s*=>"
)
GO_DEF_RE = re.compile(r"^\s*func\s+(?:\([^)]*\)\s*)?[A-Za-z_]\w*\s*\(")
SH_DEF_RE = re.compile(
    r"^\s*(?:function\s+)?[A-Za-z_][\w-]*\s*\(\s*\)\s*\{"
    r"|^\s*function\s+[A-Za-z_][\w-]*\s*(?:\(\s*\))?\s*\{?"
)
CLASS_METHOD_RE = re.compile(
    r"^\s*(?:public|private|protected|static|final|abstract|override|async|\s)+[\w<>\[\], ?]*\s+[A-Za-z_]\w*\s*\([^;{}]*\)\s*(?:throws\s+[\w., ]+)?\{"
)
LITERAL_RE = re.compile(r'"((?:[^"\\\n]|\\.){3,})"|\'((?:[^\'\\\n]|\\.){3,})\'')


def _mode(root: str) -> str:
    cfg_path = os.path.join(root, ".agent-kit.toml")
    return "workspace" if kit_config.workspace_header(cfg_path) else "repo"


def quality_values(root: str) -> dict:
    values, _, _, _ = kit_config.load_full(root, _mode(root))
    return {key[len("quality."):]: val for key, val in values.items() if key.startswith("quality.")}


def shipped_file(relative: str) -> Path | None:
    found = kit_config.shipped_share_file(relative)
    return Path(found) if found else None


def checklist_text(root: str, values: dict | None = None) -> str:
    values = values or quality_values(root)
    configured = str(values.get("checklist") or "").strip()
    if configured:
        path = Path(configured)
        if not path.is_absolute():
            path = Path(root) / path
        try:
            return path.read_text(encoding="utf-8")
        except OSError as exc:
            raise ValueError(f"quality.checklist: cannot read {configured}: {exc}") from exc
    pm_dir = "docs"
    try:
        full = kit_config.load(root, _mode(root))
        pm_dir = str(full.get("pm.pm_dir") or "docs").strip() or "docs"
    except Exception:
        pass
    for candidate in (Path(root) / pm_dir / "prompts" / "quality-checklist.md",
                      Path(root) / "docs" / "prompts" / "quality-checklist.md"):
        if candidate.is_file():
            return candidate.read_text(encoding="utf-8")
    shipped = shipped_file("prompts/quality-checklist.md")
    if shipped is not None:
        return shipped.read_text(encoding="utf-8")
    return ""


def excluded(path: str, patterns: list[str]) -> bool:
    for pattern in patterns:
        if not pattern:
            continue
        pat = pattern[3:] if pattern.startswith("**/") else pattern
        if (fnmatch.fnmatchcase(path, pattern) or fnmatch.fnmatchcase(path, pat)
                or fnmatch.fnmatchcase(os.path.basename(path), pattern)
                or fnmatch.fnmatchcase(os.path.basename(path), pat)):
            return True
    return False


def git(wt: str, *args: str) -> subprocess.CompletedProcess:
    return subprocess.run(["git", "-C", wt, *args], capture_output=True, text=True)


def base_commit(wt: str, base_branch: str) -> str | None:
    for ref in ("origin/" + base_branch, "refs/remotes/origin/" + base_branch, base_branch, "refs/heads/" + base_branch):
        proc = git(wt, "merge-base", "HEAD", ref)
        if proc.returncode == 0 and proc.stdout.strip():
            return proc.stdout.strip()
    return None


def require_base(wt: str, base_branch: str) -> str:
    """The merge-base with the chain's base branch; an unresolvable base is an error, never an empty diff."""
    base = base_commit(wt, base_branch)
    if not base:
        raise ValueError(f"cannot resolve base branch {base_branch!r} in {wt}")
    return base


def _diff_output(wt: str, *args: str) -> str:
    proc = git(wt, "diff", *args)
    if proc.returncode != 0:
        raise ValueError(f"git diff failed: {proc.stderr.strip() or 'exit ' + str(proc.returncode)}")
    return proc.stdout


def changed_paths(wt: str, base_branch: str, patterns: list[str]) -> list[str]:
    base = require_base(wt, base_branch)
    paths: list[str] = []
    seen: set[str] = set()
    if base:
        for path in _diff_output(wt, "--name-only", "--no-renames", base).splitlines():
            if path and not excluded(path, patterns) and path not in seen:
                seen.add(path)
                paths.append(path)
    proc = git(wt, "ls-files", "--others", "--exclude-standard")
    if proc.returncode == 0:
        for path in proc.stdout.splitlines():
            if path and not excluded(path, patterns) and path not in seen:
                seen.add(path)
                paths.append(path)
    return sorted(paths)


def changed_line_count(wt: str, base_branch: str, patterns: list[str]) -> int:
    base = require_base(wt, base_branch)
    total = 0
    if base:
        for raw in _diff_output(wt, "--numstat", "--no-renames", base).splitlines():
            parts = raw.split("\t")
            if len(parts) < 3:
                continue
            added, deleted, path = parts[0], parts[1], parts[2]
            if excluded(path, patterns) or added == "-" or deleted == "-":
                continue
            try:
                total += int(added) + int(deleted)
            except ValueError:
                continue
    proc = git(wt, "ls-files", "--others", "--exclude-standard")
    if proc.returncode == 0:
        for path in proc.stdout.splitlines():
            if not path or excluded(path, patterns):
                continue
            try:
                with open(os.path.join(wt, path), "rb") as handle:
                    data = handle.read()
            except OSError:
                continue
            if b"\0" in data:
                continue
            total += len(data.splitlines())
    return total


def _added_lines_by_file(wt: str, base: str | None, patterns: list[str]) -> dict[str, list[tuple[int, str]]]:
    result: dict[str, list[tuple[int, str]]] = {}
    if base:
        out = _diff_output(wt, "--no-color", "--no-ext-diff", "--no-textconv", "-U0", "--no-renames", base)
        current = ""
        new_line = 0
        for raw in out.splitlines():
            if raw.startswith("+++ b/"):
                current = raw[6:]
                continue
            if raw.startswith("--- "):
                continue
            if raw.startswith("@@ "):
                match = re.search(r"\+([0-9]+)(?:,[0-9]+)?", raw)
                new_line = int(match.group(1)) if match else 0
                continue
            if raw.startswith("+") and not raw.startswith("+++") and current:
                if not excluded(current, patterns):
                    result.setdefault(current, []).append((new_line, raw[1:]))
                new_line += 1
            elif raw.startswith(" "):
                new_line += 1
    proc = git(wt, "ls-files", "--others", "--exclude-standard")
    if proc.returncode == 0:
        for path in proc.stdout.splitlines():
            if not path or excluded(path, patterns):
                continue
            try:
                with open(os.path.join(wt, path), encoding="utf-8", errors="replace") as handle:
                    for no, line in enumerate(handle, 1):
                        result.setdefault(path, []).append((no, line.rstrip("\r\n")))
            except OSError:
                continue
    return result


def _function_end(lines: list[str], start: int, path: str) -> int:
    line = lines[start]
    if PY_DEF_RE.match(line) or (path.endswith(".py")):
        indent = len(line) - len(line.lstrip())
        end = start
        for idx in range(start + 1, len(lines)):
            stripped = lines[idx].strip()
            if not stripped or stripped.startswith("#"):
                end = idx
                continue
            cur = len(lines[idx]) - len(lines[idx].lstrip())
            if cur <= indent:
                break
            end = idx
        return end
    depth = 0
    seen = False
    for idx in range(start, len(lines)):
        for ch in lines[idx]:
            if ch == "{":
                depth += 1
                seen = True
            elif ch == "}":
                depth -= 1
        if idx == start and "=>" in line and "{" not in line:
            return start
        if seen and depth <= 0:
            return idx
        if not seen and idx - start > 2:
            return start
    return len(lines) - 1


def _functions(path: str, text: str) -> list[tuple[str, int, int]]:
    lines = text.splitlines()
    result: list[tuple[str, int, int]] = []
    for idx, line in enumerate(lines):
        match = (PY_DEF_RE.match(line) or JS_DEF_RE.match(line) or GO_DEF_RE.match(line)
                 or SH_DEF_RE.match(line) or CLASS_METHOD_RE.match(line))
        if not match:
            continue
        name = re.search(r"([A-Za-z_$][\w$-]*)\s*(?:\(|=)", line)
        end = _function_end(lines, idx, path)
        result.append((name.group(1) if name else f"line {idx + 1}", idx + 1, end - idx + 1))
    return result


def _read_text(path: str) -> str | None:
    try:
        with open(path, "rb") as handle:
            data = handle.read()
    except OSError:
        return None
    if b"\0" in data:
        return None
    return data.decode("utf-8", "replace")


def _base_text(wt: str, base: str | None, path: str) -> str:
    if not base:
        return ""
    proc = git(wt, "show", f"{base}:{path}")
    return proc.stdout if proc.returncode == 0 and "\0" not in proc.stdout else ""


def _duplicate_findings(wt, texts, added_nos, patterns, dup_len, add) -> None:
    # Duplicate windows are reported only when they overlap added lines (the added side is where the finding lands).
    seen: dict[tuple[str, ...], tuple[str, int, bool]] = {}
    # Unchanged tracked files are only a source to copy from: seed their windows so an added block matching one is flagged.
    for path in git(wt, "ls-files").stdout.splitlines():
        if path in texts or excluded(path, patterns):
            continue
        full = os.path.join(wt, path)
        other = _read_text(full)
        if other is None:
            continue
        lines = [re.sub(r"\s+", " ", line.strip()) for line in other.splitlines()]
        for i in range(len(lines) - dup_len + 1):
            window = lines[i:i + dup_len]
            if any(not item for item in window) or len(set(window)) < 2:
                continue
            seen.setdefault(tuple(window), (path, i + 1, False))
    for path, text in texts.items():
        norm = [re.sub(r"\s+", " ", line.strip()) for line in text.splitlines()]
        touched = added_nos.get(path, set())
        i = 0
        while i + dup_len <= len(norm):
            window = norm[i:i + dup_len]
            if any(not item for item in window) or len(set(window)) < 2:
                i += 1
                continue
            key = tuple(window)
            is_added = any(no in touched for no in range(i + 1, i + dup_len + 1))
            if key in seen:
                old_path, old_line, old_added = seen[key]
                if not (old_path == path and abs(old_line - (i + 1)) < dup_len) and (is_added or old_added):
                    if is_added:
                        add("BLOCK", path, i + 1, f"duplicated block of {dup_len} lines (also {old_path}:{old_line})")
                    else:
                        add("BLOCK", old_path, old_line, f"duplicated block of {dup_len} lines (also {path}:{i + 1})")
                    i += dup_len
                    continue
            else:
                seen[key] = (path, i + 1, is_added)
            i += 1


def resolve_base_arg(root: str, explicit: str | None) -> str:
    return explicit or str(kit_config.load(root, _mode(root)).get("repo.base_branch") or "main")


def _growth_findings(path, text, base_text, touched, limits, add) -> None:
    max_file, max_fn, grow_lines, grow_pct = limits
    count = len(text.splitlines())
    base_count = len(base_text.splitlines())

    def over_allowance(base_size: int, size: int) -> bool:
        return size - base_size > max(grow_lines, base_size * grow_pct / 100)

    if count > max_file:
        if base_count <= max_file:
            add("BLOCK", path, max_file + 1, f"file has {count} lines (limit {max_file})")
        elif over_allowance(base_count, count):
            add("BLOCK", path, max_file + 1,
                f"file already over limit ({base_count} lines in base) grew to {count} lines, past the growth allowance "
                f"(max {grow_lines} lines or {grow_pct:g}%); split the file")
        elif count > base_count:
            add("SHOULD", path, max_file + 1,
                f"file already over limit ({base_count} lines in base) grew to {count} lines (limit {max_file})")
    # Same-named functions are matched by occurrence order, so duplicates do not collapse into one.
    base_fns: dict[tuple[str, int], int] = {}
    base_seen: dict[str, int] = {}
    for name, _, length in _functions(path, base_text):
        base_fns[(name, base_seen.get(name, 0))] = length
        base_seen[name] = base_seen.get(name, 0) + 1
    seen_now: dict[str, int] = {}
    for name, start, length in _functions(path, text):
        nth = seen_now.get(name, 0)
        seen_now[name] = nth + 1
        if length <= max_fn or not any(start <= no < start + length for no in touched):
            continue
        base_len = base_fns.get((name, nth), 0)
        if base_len <= max_fn:
            add("BLOCK", path, start, f"function {name} has {length} lines (limit {max_fn})")
        elif over_allowance(base_len, length):
            add("BLOCK", path, start,
                f"function {name} already over limit ({base_len} lines in base) grew to {length} lines, past the growth "
                f"allowance (max {grow_lines} lines or {grow_pct:g}%); split the function")
        elif length > base_len:
            add("SHOULD", path, start,
                f"function {name} already over limit ({base_len} lines in base) grew to {length} lines (limit {max_fn})")


def tier1_findings(wt: str, root: str, base_branch: str | None = None) -> dict:
    """Judge growth, not whole pre-existing files: a file/function already over its limit in base is only SHOULD when it grew."""
    values = quality_values(root)
    base_branch = resolve_base_arg(root, base_branch)
    patterns = list(values.get("exclude_paths") or [])
    max_file = int(values.get("max_file_lines") or kit_config.DEFAULTS["quality.max_file_lines"])
    max_fn = int(values.get("max_function_lines") or kit_config.DEFAULTS["quality.max_function_lines"])
    grow_lines = int(values.get("max_growth_lines") if values.get("max_growth_lines") is not None else kit_config.DEFAULTS["quality.max_growth_lines"])
    grow_pct = float(values.get("max_growth_percent") if values.get("max_growth_percent") is not None else kit_config.DEFAULTS["quality.max_growth_percent"])

    dup_len = int(values.get("duplicate_lines") or kit_config.DEFAULTS["quality.duplicate_lines"])
    lit_count = int(values.get("literal_count") or kit_config.DEFAULTS["quality.literal_count"])
    findings: list[dict] = []

    def add(level: str, path: str, line: int, message: str) -> None:
        findings.append({
            "level": level,
            "path": path,
            "line": int(line),
            "message": message,
            "text": f"{path}:{int(line)} — {level}: {message}",
        })

    base = require_base(wt, base_branch)
    added = _added_lines_by_file(wt, base, patterns)
    added_nos = {path: {no for no, _ in entries} for path, entries in added.items()}
    paths = changed_paths(wt, base_branch, patterns)
    texts: dict[str, str] = {}
    for path in paths:
        text = _read_text(os.path.join(wt, path))
        if text is None:
            continue
        texts[path] = text
        if not base:
            added_nos.setdefault(path, set(range(1, len(text.splitlines()) + 1)))
        base_text = _base_text(wt, base, path)
        _growth_findings(path, text, base_text, added_nos.get(path, set()), (max_file, max_fn, grow_lines, grow_pct), add)

    _duplicate_findings(wt, texts, added_nos, patterns, dup_len, add)

    literals: dict[str, list[tuple[str, int]]] = {}
    for path, entries in added.items():
        for line_no, line in entries:
            for match in LITERAL_RE.finditer(line):
                literal = match.group(1) if match.group(1) is not None else match.group(2)
                if len(literal) < 3:
                    continue
                literals.setdefault(literal, []).append((path, line_no))
    for literal, places in sorted(literals.items()):
        if len(places) > lit_count:
            path, line_no = places[0]
            add("SHOULD", path, line_no,
                f"literal {json.dumps(literal)} repeats {len(places)} times (limit {lit_count})")

    findings.sort(key=lambda item: (item["path"], item["line"], item["level"], item["message"]))
    return {"changed_lines": changed_line_count(wt, base_branch, patterns), "findings": findings}


def normalize_line(raw: str) -> str:
    """One output line without bullet or backticks around the path."""
    norm = re.sub(r"^(?:[-*] |[0-9]+\. )", "", raw.rstrip("\r\n"))
    ticked = re.match(r"^`([^`]+)`(.*)$", norm)
    return ticked.group(1) + ticked.group(2) if ticked else norm


def finding_lines(text: str, level: str | None = None) -> list[str]:
    """Normalized `path:N — LEVEL: msg` lines (bullets, backticks and `LEVEL:` prefixes stripped); the one finding-line parser."""
    out: list[str] = []
    for raw in text.splitlines():
        match = FINDING_RE.match(normalize_line(raw))
        if match and (level is None or match.group(3) == level):
            out.append(f"{match.group(1)}:{match.group(2)} — {match.group(3)}: {match.group(4)}")
    return out


def extract_verdict(text: str, allowed: tuple[str, ...] = ("PASS", "FIX", "FAIL"), require_last: bool = False) -> str | None:
    """Last `VERDICT: X` line (plain, bold or backticked), skipping blank and trailing `usage: model=` lines.

    With require_last, only the last non-blank, non-usage line counts, so trailing prose yields None.
    """
    for raw in reversed(text.splitlines()):
        line = raw.strip()
        if not line or line.startswith("usage: model="):
            continue
        match = VERDICT_RE.fullmatch(line)
        if match and match.group(1) in allowed:
            return match.group(1)
        if require_last:
            return None
    return None


def parse_quality_output(text: str) -> dict:
    level_findings = {level: finding_lines(text, level) for level in LEVELS}
    impact = bool(re.search(r"^(?:[-*] |[0-9]+\. )?(?:Impact:.*|##\s+Impact\b.*)$", text, re.M))
    final = extract_verdict(text, ("PASS", "FIX"), require_last=True)
    if not final or not impact:
        verdict = "MISSING"
    elif level_findings["BLOCK"]:
        verdict = "FIX"
    else:
        verdict = final
    return {"verdict": verdict, "impact": impact, **level_findings}


def main(argv: list[str]) -> int:
    if not argv:
        return 2
    cmd = argv[0]
    try:
        if cmd == "enabled":
            print("1" if quality_values(argv[1]).get("enabled") else "0")
            return 0
        if cmd == "config":
            print(json.dumps(quality_values(argv[1]), sort_keys=True))
            return 0
        if cmd == "threshold":
            print(int(quality_values(argv[1]).get("diff_lines") or kit_config.DEFAULTS["quality.diff_lines"]))
            return 0
        if cmd == "checklist":
            sys.stdout.write(checklist_text(argv[1]))
            return 0
        if cmd == "diff-lines":
            root, wt = argv[1], argv[2]
            values = quality_values(root)
            base_branch = resolve_base_arg(root, argv[3] if len(argv) > 3 else None)
            print(changed_line_count(wt, base_branch, list(values.get("exclude_paths") or [])))
            return 0
        if cmd == "findings":  # findings [LEVEL] < text -> normalized finding lines
            sys.stdout.writelines(line + "\n" for line in finding_lines(sys.stdin.read(), argv[1] if len(argv) > 1 else None))
            return 0
        if cmd == "tier1":
            print(json.dumps(tier1_findings(argv[2], argv[1], argv[3] if len(argv) > 3 else None)))
            return 0
        if cmd == "parse":
            with open(argv[1], encoding="utf-8", errors="replace") as handle:
                print(json.dumps(parse_quality_output(handle.read())))
            return 0
        if cmd == "verdict":  # verdict ALLOWED [TEXTFILE] -> last verdict line or empty
            if len(argv) < 2:
                return 2
            allowed = tuple(part.strip().upper() for part in argv[1].split(",") if part.strip())
            try:
                if len(argv) > 2:
                    with open(argv[2], encoding="utf-8", errors="replace") as handle:
                        text = handle.read()
                else:
                    text = sys.stdin.read()
            except OSError:
                text = ""
            print(extract_verdict(text, allowed) or "")
            return 0
    except (OSError, ValueError, kit_config.ConfigError) as exc:
        print(f"agent-chain quality: {exc}", file=sys.stderr)
        return 2
    return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
