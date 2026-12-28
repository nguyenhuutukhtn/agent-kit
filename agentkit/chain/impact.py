"""Deterministic impact list for the chain review stage (no model)."""

from __future__ import annotations

import importlib.util
import os
import re
import subprocess
import sys
from typing import Any, Protocol, cast

CAP = 200
MAX_SIMILAR = 5
EXPECTED_ERRORS = (
    OSError,
    ValueError,
    KeyError,
    TypeError,
    IndexError,
    AttributeError,
    ImportError,
    RuntimeError,
    subprocess.SubprocessError,
)


class _Quality(Protocol):
    def quality_values(self, root: str) -> dict[str, Any]: ...
    def git(self, wt: str, *args: str) -> subprocess.CompletedProcess[str]: ...
    def excluded(self, path: str, patterns: list[str]) -> bool: ...
    def require_base(self, wt: str, base_branch: str) -> str: ...
    def changed_paths(self, wt: str, base_branch: str, patterns: list[str]) -> list[str]: ...


def _q_functions(path: str, text: str) -> list[tuple[str, int, int]]:
    return cast(list[tuple[str, int, int]], cast(Any, _quality())._functions(path, text))


def _q_read_text(path: str) -> str | None:
    return cast(str | None, cast(Any, _quality())._read_text(path))


def _q_base_text(wt: str, base: str | None, path: str) -> str:
    return cast(str, cast(Any, _quality())._base_text(wt, base, path))


_EXT_LANG = {
    ".py": "python",
    ".js": "javascript",
    ".jsx": "javascript",
    ".mjs": "javascript",
    ".cjs": "javascript",
    ".ts": "javascript",
    ".tsx": "javascript",
    ".go": "go",
    ".sh": "shell",
    ".bash": "shell",
    ".java": "method",
    ".kt": "method",
    ".kts": "method",
    ".cs": "method",
    ".cpp": "method",
    ".cc": "method",
    ".cxx": "method",
    ".hpp": "method",
    ".h": "method",
}


def _load_quality() -> Any:
    here = os.path.dirname(os.path.abspath(__file__))
    root = os.path.dirname(os.path.dirname(here))
    candidates = [
        os.environ.get("AGENT_KIT_LIB", ""),
        os.path.join(root, "lib"),
        os.path.join(os.path.dirname(root), "lib"),
    ]
    for directory in candidates:
        if not directory:
            continue
        path = os.path.join(directory, "quality.py")
        if not os.path.isfile(path):
            continue
        if directory not in sys.path:
            sys.path.insert(0, directory)
        spec = importlib.util.spec_from_file_location("agentkit_impact_quality", path)
        if spec is None or spec.loader is None:
            raise ImportError("cannot load lib/quality.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module
    raise ImportError("cannot locate lib/quality.py")


_quality_module: _Quality | None = None


def _quality() -> _Quality:
    global _quality_module
    if _quality_module is None:
        _quality_module = cast(_Quality, _load_quality())
    return _quality_module


def _one_line(exc: BaseException) -> str:
    text = str(exc).strip().splitlines()
    reason = text[0].strip() if text else ""
    return reason or exc.__class__.__name__


def _language(wt: str, path: str) -> str | None:
    ext = os.path.splitext(path)[1].lower()
    if ext in _EXT_LANG:
        return _EXT_LANG[ext]
    if ext:
        return None
    try:
        with open(os.path.join(wt, path), "rb") as handle:
            first = handle.readline(160)
    except OSError:
        return None
    if first.startswith(b"#!"):
        low = first.lower()
        if b"bash" in low or b"/sh" in low or b"zsh" in low:
            return "shell"
    return None


def _patterns(root: str, wt: str) -> list[str]:
    target = wt if os.path.isfile(os.path.join(wt, ".agent-kit.toml")) else root
    values = _quality().quality_values(target)
    raw = values.get("exclude_paths")
    if not isinstance(raw, list):
        return []
    return [str(item) for item in cast(list[object], raw) if item]


def _search_files(wt: str, patterns: list[str]) -> list[str]:
    found: set[str] = set()
    for args in (("ls-files",), ("ls-files", "--others", "--exclude-standard")):
        proc = _quality().git(wt, *args)
        if proc.returncode != 0:
            raise ValueError(f"git {' '.join(args)} failed: {proc.stderr.strip() or 'exit ' + str(proc.returncode)}")
        for raw in proc.stdout.splitlines():
            path = raw.strip()
            if not path or path in found or _quality().excluded(path, patterns):
                continue
            if os.path.isfile(os.path.join(wt, path)):
                found.add(path)
    return sorted(found)


def _function_table(path: str, text: str) -> dict[tuple[str, int], dict[str, Any]]:
    lines = text.splitlines()
    table: dict[tuple[str, int], dict[str, Any]] = {}
    counts: dict[str, int] = {}
    for name, start, length in _q_functions(path, text):
        nth = counts.get(name, 0)
        counts[name] = nth + 1
        body = "\n".join(lines[start - 1 : start - 1 + length])
        head = lines[start - 1] if 0 <= start - 1 < len(lines) else ""
        table[(name, nth)] = {"name": name, "line": start, "body": body, "head": head}
    return table


def _signature(head: str, name: str) -> tuple[str, ...]:
    pos = head.find(name)
    if pos < 0:
        return ()
    pos += len(name)
    arrow = head.find("=>", pos)
    open_pos = head.find("(", pos)
    if open_pos != -1 and (arrow == -1 or open_pos < arrow):
        depth = 0
        end = -1
        for position in range(open_pos, len(head)):
            if head[position] == "(":
                depth += 1
            elif head[position] == ")":
                depth -= 1
                if depth == 0:
                    end = position
                    break
        params = head[open_pos + 1 : end] if end != -1 else head[open_pos + 1 :]
    elif arrow != -1:
        params = head[pos:arrow]
        if "=" in params:
            params = params.split("=", 1)[1]
    else:
        return ()
    return tuple(token.lower() for token in re.findall(r"[A-Za-z_$][\w$]*", params))


def _name_tokens(name: str) -> tuple[str, ...]:
    spaced = re.sub(r"([a-z0-9])([A-Z])", r"\1_\2", name)
    return tuple(token.lower() for token in re.split(r"[^A-Za-z0-9]+", spaced) if token)


def _is_def_line(line: str, name: str, lang: str) -> bool:
    esc = re.escape(name)
    if lang == "python":
        return re.match(r"^\s*(?:async\s+)?def\s+" + esc + r"\s*\(", line) is not None
    if lang == "javascript":
        return (
            re.match(r"^\s*(?:export\s+)?(?:default\s+)?(?:async\s+)?function\s+" + esc + r"\s*\(", line) is not None
            or re.match(r"^\s*(?:export\s+)?(?:const|let|var)\s+" + esc + r"\s*=", line) is not None
        )
    if lang == "go":
        return re.match(r"^\s*func\s+(?:\([^)]*\)\s*)?" + esc + r"\s*\(", line) is not None
    if lang == "shell":
        return re.match(r"^\s*(?:function\s+)?" + esc + r"\s*\(\s*\)\s*\{", line) is not None
    return re.search(r"\b" + esc + r"\s*\(", line) is not None and line.rstrip().endswith("{")


def _is_import_line(line: str, lang: str) -> bool:
    if lang == "python":
        return re.match(r"^\s*(?:from\s+\S+\s+import\b|import\b)", line) is not None
    if lang == "javascript":
        return re.match(r"^\s*(?:import\b|export\s+.*\bfrom\b)", line) is not None
    if lang == "go":
        return re.match(r'^(?:import\b|(?:[\w.]+\s+)?"\S*")', line.strip()) is not None
    return False


def _word_re(name: str, lang: str) -> re.Pattern[str]:
    if lang == "javascript":
        chars = r"A-Za-z0-9_$"
    elif lang == "shell":
        chars = r"A-Za-z0-9_-"
    else:
        chars = r"A-Za-z0-9_"
    return re.compile(r"(?<![" + chars + r"])" + re.escape(name) + r"(?![" + chars + r"])")


def _callers(corpus: list[tuple[str, str, list[str]]], name: str, def_path: str, def_line: int) -> list[dict[str, Any]]:
    found: set[tuple[str, int]] = set()
    patterns: dict[str, re.Pattern[str]] = {}
    for path, lang, lines in corpus:
        pattern = patterns.get(lang)
        if pattern is None:
            pattern = _word_re(name, lang)
            patterns[lang] = pattern
        for line_number, line in enumerate(lines, 1):
            if path == def_path and line_number == def_line:
                continue
            if not pattern.search(line):
                continue
            if _is_def_line(line, name, lang) or _is_import_line(line, lang):
                continue
            found.add((path, line_number))
    return [{"path": path, "line": line} for path, line in sorted(found)]


def _similar_reason(added: dict[str, Any], existing: dict[str, Any]) -> tuple[int, str]:
    shared = sorted(set(added["tokens"]) & set(existing["tokens"]))
    reasons: list[str] = []
    score = 0
    if shared:
        score += len(shared)
        reasons.append("similar name: " + ", ".join(shared))
    if added["sig"] and added["sig"] == existing["sig"]:
        score += 2
        reasons.append("similar signature: (" + ", ".join(added["sig"]) + ")")
    return score, "; ".join(reasons)


def _similar_functions(
    added: dict[str, Any],
    existing_list: list[dict[str, Any]],
) -> list[dict[str, Any]]:
    scored: list[tuple[int, str, int, dict[str, Any]]] = []
    for existing in existing_list:
        if (existing["path"], existing["line"]) == (added["path"], added["line"]):
            continue
        score, reason = _similar_reason(added, existing)
        if score:
            scored.append((-score, existing["path"], existing["line"], {**existing, "reason": reason}))
    scored.sort(key=lambda item: (item[0], item[1], item[2]))
    chosen = [item[3] for item in scored[:MAX_SIMILAR]]
    chosen.sort(key=lambda item: (item["path"], item["line"]))
    return [
        {"path": item["path"], "line": item["line"], "name": item["name"], "reason": item["reason"]} for item in chosen
    ]


def _diff_functions(
    path: str,
    base_table: dict[tuple[str, int], dict[str, Any]],
    cur_table: dict[tuple[str, int], dict[str, Any]],
    search_rows: list[tuple[str, str, list[str]]],
) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
    changed: list[dict[str, Any]] = []
    added: list[dict[str, Any]] = []
    for key, record in base_table.items():
        current = cur_table.get(key)
        if current is None:
            changed.append(
                {
                    "path": path,
                    "line": record["line"],
                    "name": record["name"],
                    "kind": "removed",
                    "callers": _callers(search_rows, record["name"], path, record["line"]),
                }
            )
        elif record["body"] != current["body"]:
            changed.append(
                {
                    "path": path,
                    "line": current["line"],
                    "name": record["name"],
                    "kind": "changed",
                    "callers": _callers(search_rows, record["name"], path, current["line"]),
                }
            )
    for key, record in cur_table.items():
        if key not in base_table:
            added.append(
                {
                    "path": path,
                    "line": record["line"],
                    "name": record["name"],
                    "kind": "added",
                    "similar": [],
                    "tokens": _name_tokens(record["name"]),
                    "sig": _signature(record["head"], record["name"]),
                }
            )
    return changed, added


def _changed_for_path(
    wt: str,
    path: str,
    base: str,
    search_rows: list[tuple[str, str, list[str]]],
) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
    base_text = _q_base_text(wt, base, path)
    cur_text = _q_read_text(os.path.join(wt, path)) or ""
    if not base_text and not cur_text:
        return [], []
    base_table = _function_table(path, base_text) if base_text else {}
    cur_table = _function_table(path, cur_text) if cur_text else {}
    return _diff_functions(path, base_table, cur_table, search_rows)


def _load_corpus(wt: str, files: list[str]) -> list[tuple[str, str, str, list[str]]]:
    corpus: list[tuple[str, str, str, list[str]]] = []
    for path in files:
        lang = _language(wt, path)
        if lang is None:
            continue
        text = _q_read_text(os.path.join(wt, path))
        if text is None:
            continue
        corpus.append((path, lang, text, text.splitlines()))
    return corpus


def _fill_similar(added: list[dict[str, Any]], corpus: list[tuple[str, str, str, list[str]]]) -> None:
    added_locations = {(entry["path"], entry["line"]) for entry in added}
    existing_list: list[dict[str, Any]] = []
    for path, _lang, text, _lines in corpus:
        for record in _function_table(path, text).values():
            if (path, record["line"]) in added_locations:
                continue
            existing_list.append(
                {
                    "path": path,
                    "line": record["line"],
                    "name": record["name"],
                    "tokens": _name_tokens(record["name"]),
                    "sig": _signature(record["head"], record["name"]),
                }
            )
    existing_list.sort(key=lambda item: (item["path"], item["line"]))
    for entry in added:
        entry["similar"] = _similar_functions(entry, existing_list)


def _compute_repo(root: str, wt: str, base_branch: str) -> dict[str, Any]:
    patterns = _patterns(root, wt)
    base = _quality().require_base(wt, base_branch)
    changed_files = _quality().changed_paths(wt, base_branch, patterns)
    corpus = _load_corpus(wt, _search_files(wt, patterns))
    search_rows = [(path, lang, lines) for path, lang, _text, lines in corpus]
    changed: list[dict[str, Any]] = []
    added: list[dict[str, Any]] = []
    unsupported: list[str] = []
    for path in changed_files:
        if _language(wt, path) is None:
            unsupported.append(path)
            continue
        path_changed, path_added = _changed_for_path(wt, path, base, search_rows)
        changed.extend(path_changed)
        added.extend(path_added)
    if added:
        _fill_similar(added, corpus)
    changed.sort(key=lambda item: (item["path"], item["line"], item["name"]))
    added.sort(key=lambda item: (item["path"], item["line"], item["name"]))
    unsupported.sort()
    return {"changed": changed, "added": added, "unsupported": unsupported, "more": 0}


def _prefixed(prefix: str, path: str) -> str:
    return f"{prefix}/{path}" if prefix else path


def _apply_prefix(result: dict[str, Any], prefix: str) -> dict[str, Any]:
    if not prefix:
        return result
    changed: list[dict[str, Any]] = []
    for entry in result["changed"]:
        changed.append(
            {
                **entry,
                "path": _prefixed(prefix, entry["path"]),
                "callers": [{**item, "path": _prefixed(prefix, item["path"])} for item in entry["callers"]],
            }
        )
    added: list[dict[str, Any]] = []
    for entry in result["added"]:
        added.append(
            {
                **entry,
                "path": _prefixed(prefix, entry["path"]),
                "similar": [{**item, "path": _prefixed(prefix, item["path"])} for item in entry["similar"]],
            }
        )
    return {
        "changed": changed,
        "added": added,
        "unsupported": [_prefixed(prefix, item) for item in result["unsupported"]],
        "more": 0,
    }


def _cap(result: dict[str, Any]) -> dict[str, Any]:
    changed = list(result["changed"])
    added = list(result["added"])
    unsupported = list(result["unsupported"])
    total = len(changed) + len(added) + len(unsupported)
    budget = CAP
    if len(changed) > budget:
        changed = changed[:budget]
        added = []
        unsupported = []
    else:
        budget -= len(changed)
        if len(added) > budget:
            added = added[:budget]
            unsupported = []
        else:
            budget -= len(added)
            unsupported = unsupported[:budget]
    kept = len(changed) + len(added) + len(unsupported)
    return {"changed": changed, "added": added, "unsupported": unsupported, "more": max(0, total - kept)}


def compute_impact(
    root: str,
    worktree: str,
    base_branch: str,
    repos: list[dict[str, Any]] | None = None,
) -> dict[str, Any]:
    """Return the deterministic changed/added impact list for one review base."""
    entries = list(repos or [])
    results: list[dict[str, Any]] = []
    if entries:
        for entry in entries:
            wt = entry.get("worktree")
            if not isinstance(wt, str) or not wt:
                raise ValueError("workspace repo entry has no worktree")
            repo = entry.get("repo")
            prefix = str(repo) if isinstance(repo, str) and repo else os.path.basename(wt.rstrip("/"))
            results.append(_apply_prefix(_compute_repo(root, wt, base_branch), prefix))
    else:
        results.append(_compute_repo(root, worktree, base_branch))

    merged_changed: list[dict[str, Any]] = []
    merged_added: list[dict[str, Any]] = []
    merged_unsupported: list[str] = []
    for result in results:
        merged_changed.extend(result["changed"])
        merged_added.extend(result["added"])
        merged_unsupported.extend(result["unsupported"])
    merged_changed.sort(key=lambda item: (item["path"], item["line"], item["name"]))
    merged_added.sort(key=lambda item: (item["path"], item["line"], item["name"]))
    return _cap(
        {
            "changed": merged_changed,
            "added": merged_added,
            "unsupported": sorted(set(merged_unsupported)),
            "more": 0,
        }
    )


def _changed_line(entry: dict[str, Any]) -> str:
    callers = ", ".join(f"`{item['path']}:{item['line']}`" for item in entry["callers"]) or "none"
    return f"- `{entry['path']}:{entry['line']}` `{entry['name']}` ({entry['kind']}) — call sites: {callers}"


def _added_line(entry: dict[str, Any]) -> str:
    similar = (
        "; ".join(f"`{item['path']}:{item['line']}` `{item['name']}` ({item['reason']})" for item in entry["similar"])
        or "none"
    )
    return f"- `{entry['path']}:{entry['line']}` `{entry['name']}` (added) — similar: {similar}"


def render_markdown(result: dict[str, Any]) -> str:
    """Render sections a and b (plus unsupported and cap lines) for the saved impact file."""
    lines = ["## a. Changed definitions and callers"]
    lines.extend(_changed_line(entry) for entry in result["changed"])
    if not result["changed"]:
        lines.append("none")
    lines.extend(["", "## b. Added functions and similar existing functions"])
    lines.extend(_added_line(entry) for entry in result["added"])
    if not result["added"]:
        lines.append("none")
    if result["unsupported"]:
        lines.extend(["", "## Unsupported"])
        lines.extend(f"unsupported: {path}" for path in result["unsupported"])
    if result["more"]:
        lines.append(f"... +{result['more']} more")
    return "\n".join(lines) + "\n"


def render_prompt(result: dict[str, Any]) -> str:
    """Render the impact block for the review prompt; an empty (a) is `Impact: none`."""
    if not result["changed"]:
        return "Impact: none"
    lines = ["Impact:"]
    lines.extend(_changed_line(entry) for entry in result["changed"])
    if result["more"]:
        lines.append(f"... +{result['more']} more")
    lines.append(
        "Check each listed call site against the changed definition; a caller the diff breaks "
        "(signature, return shape, behaviour the caller relies on) is BLOCK with the caller's path:line."
    )
    return "\n".join(lines)


def unavailable_message(exc: BaseException) -> str:
    """Format the one-line fail-open prompt text for an impact error."""
    return f"Impact: unavailable ({_one_line(exc)})"


def impact_for_review(
    root: str,
    worktree: str,
    base_branch: str,
    repos: list[dict[str, Any]] | None = None,
) -> tuple[str, str]:
    """Return (markdown, prompt), turning an expected impact error into unavailable text."""
    try:
        result = compute_impact(root, worktree, base_branch, repos)
        return render_markdown(result), render_prompt(result)
    except EXPECTED_ERRORS as exc:
        message = unavailable_message(exc)
        return message + "\n", message


__all__ = [
    "CAP",
    "EXPECTED_ERRORS",
    "compute_impact",
    "impact_for_review",
    "render_markdown",
    "render_prompt",
    "unavailable_message",
]
