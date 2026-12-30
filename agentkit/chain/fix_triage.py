"""Fix-round finding triage: in-scope SHOULD/NOTE selection, diff hunks, and PM override."""

from __future__ import annotations

import json
import os
import re
import shlex
import stat
import subprocess
import sys
from dataclasses import dataclass
from typing import Any, cast

from agentkit.chain.diffbase import resolve_diff_base
from agentkit.shared.paths import covers

DEFAULT_HUNK_MARGIN = 20
FINDING_RE = re.compile(
    r"^(.*?):([0-9]+) — (?:\*\*|`)?(?:LEVEL:\s*)?(?:\*\*|`)?"
    r"(BLOCK|SHOULD|NOTE)(?:(?:\*\*|`)?(?::|[ \t]+(?:—|-)(?:[ \t]+|$))(?:\*\*|`)?)\s*(.*)$"
)
OLD_FINDING_RE = re.compile(r"^(.+):([0-9]+) — (.+)$")
HUNK_RE = re.compile(r"^@@ -[0-9]+(?:,[0-9]+)? \+([0-9]+)(?:,([0-9]+))? @@")
_NOFOLLOW = getattr(os, "O_NOFOLLOW", 0)
_DIRECTORY = getattr(os, "O_DIRECTORY", 0)


@dataclass(frozen=True)
class Finding:
    """One normalized review or quality finding."""

    path: str
    line: int
    level: str
    message: str
    keep_block_prefix: bool = False

    @property
    def canonical(self) -> str:
        """Canonical ``path:N — LEVEL: text`` line used for override matching."""
        return f"{self.path}:{self.line} — {self.level}: {self.message}"

    @property
    def prompt_line(self) -> str:
        """Line written to ``chain-findings.txt`` for the fix prompt."""
        if self.level == "BLOCK" and not self.keep_block_prefix:
            return f"{self.path}:{self.line} — {self.message}"
        return self.canonical


@dataclass(frozen=True)
class TriageScope:
    """Scope parameters governing automatic SHOULD/NOTE inclusion."""

    fix_scope: str = "in-scope"
    owns: tuple[str, ...] = ()
    diff_hunks: dict[str, list[tuple[int, int]]] | None = None
    margin: int = DEFAULT_HUNK_MARGIN
    repo_prefixes: tuple[tuple[str, str], ...] = ()


@dataclass(frozen=True)
class TriageResult:
    """Outcome of selecting findings for a fix round."""

    picked: list[Finding]
    followups: list[Finding]
    unmatched_overrides: list[str]
    used_override: bool


def _normalize_path(path: str) -> str:
    cleaned = path.replace("\\", "/").strip()
    return re.sub(r"^(?:\./)+", "", cleaned)


def _normalize_owns(owns: list[str] | tuple[str, ...]) -> list[str]:
    return [re.sub(r"^(?:\./)+", "", entry).rstrip("/") for entry in owns if entry]


def _normalize_finding_line(raw: str) -> str:
    normalized = re.sub(r"^(?:[-*] |[0-9]+\. )", "", raw.rstrip("\r\n"))
    ticked = re.match(r"^`([^`]+)`(.*)$", normalized)
    return ticked.group(1) + ticked.group(2) if ticked else normalized


def parse_findings_text(text: str, *, keep_block_prefix: bool = False) -> list[Finding]:
    """Parse levelled or unlevelled finding lines from review or quality text.

    Args:
        text: Raw reviewer or quality output text.
        keep_block_prefix: Whether BLOCK prompt lines retain the ``BLOCK: `` prefix.

    Returns:
        Ordered list of parsed findings.
    """
    findings: list[Finding] = []
    for raw in text.splitlines():
        normalized = _normalize_finding_line(raw)
        match = FINDING_RE.match(normalized)
        if match:
            path, line_text, level, message = match.groups()
            findings.append(
                Finding(
                    path=path,
                    line=int(line_text),
                    level=level,
                    message=message,
                    keep_block_prefix=keep_block_prefix,
                )
            )
            continue
        old_match = OLD_FINDING_RE.match(normalized)
        if old_match:
            path, line_text, message = old_match.groups()
            findings.append(
                Finding(
                    path=path,
                    line=int(line_text),
                    level="BLOCK",
                    message=message,
                    keep_block_prefix=keep_block_prefix,
                )
            )
    return findings


def _read_text(path: str) -> str:
    try:
        with open(path, encoding="utf-8", errors="replace") as handle:
            return handle.read()
    except OSError:
        return ""


def _append_unique(target: list[Finding], seen: set[str], items: list[Finding]) -> None:
    for item in items:
        if item.canonical not in seen:
            seen.add(item.canonical)
            target.append(item)


def _read_block_file(path: str) -> list[Finding]:
    items: list[Finding] = []
    for raw in _read_text(path).splitlines():
        match = OLD_FINDING_RE.match(raw.strip())
        if match:
            items.append(Finding(path=match.group(1), line=int(match.group(2)), level="BLOCK", message=match.group(3)))
    return items


def load_classified_findings(
    rldir: str,
    *,
    include_review: bool = True,
    quality_files: list[str] | None = None,
) -> list[Finding]:
    """Load findings from ``rl.block``/``rl.other`` and optional quality files.

    Args:
        rldir: Review-level state directory containing ``rl.block`` and ``rl.other``.
        include_review: Whether to include review findings from ``rldir``.
        quality_files: Optional quality finding file paths to include.

    Returns:
        Deduplicated list of candidate findings in source order.
    """
    candidates: list[Finding] = []
    seen: set[str] = set()
    if include_review and rldir:
        _append_unique(candidates, seen, _read_block_file(os.path.join(rldir, "rl.block")))
        _append_unique(candidates, seen, parse_findings_text(_read_text(os.path.join(rldir, "rl.other"))))
    for file_path in quality_files or []:
        if file_path:
            _append_unique(candidates, seen, parse_findings_text(_read_text(file_path), keep_block_prefix=True))
    return candidates


def parse_diff_hunks(diff_text: str, *, prefix: str = "") -> dict[str, list[tuple[int, int]]]:
    """Parse ``git diff -U0`` output into per-file ``(start, end)`` hunk line ranges.

    Args:
        diff_text: Unified diff text generated with zero context lines (``-U0``).
        prefix: Optional workspace-relative directory prefix for multi-repo diffs.

    Returns:
        Mapping from normalized file path to list of inclusive ``(start, end)`` line pairs.
    """
    hunks: dict[str, list[tuple[int, int]]] = {}
    current_path = ""
    clean_prefix = _normalize_path(prefix).rstrip("/") if prefix else ""
    for raw in diff_text.splitlines():
        if raw.startswith("+++ "):
            target = raw[4:].strip()
            if target == "/dev/null":
                current_path = ""
            else:
                rel_path = _normalize_path(target[2:] if target.startswith("b/") else target)
                current_path = f"{clean_prefix}/{rel_path}" if clean_prefix else rel_path
            continue
        if raw.startswith("--- ") or not current_path:
            continue
        match = HUNK_RE.match(raw)
        if not match:
            continue
        start = int(match.group(1))
        count = int(match.group(2)) if match.group(2) is not None else 1
        end = start if count == 0 else start + count - 1
        hunks.setdefault(current_path, []).append((start, end))
    return hunks


def _git(worktree: str, *args: str) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["git", "-c", "core.quotepath=false", "-C", worktree, *args],
        capture_output=True,
        text=True,
        check=False,
    )


def _worktree_hunks(worktree: str, base_branch: str, *, prefix: str = "") -> dict[str, list[tuple[int, int]]]:
    """Collect diff hunks and untracked file ranges for one git worktree."""
    try:
        base_ref, _note = resolve_diff_base(worktree, base_branch, allow_local=True)
    except ValueError:
        base_ref = "HEAD"
    diff_proc = _git(worktree, "diff", "--no-color", "--no-ext-diff", "--no-textconv", "-U0", "--no-renames", base_ref)
    hunks = parse_diff_hunks(diff_proc.stdout, prefix=prefix) if diff_proc.returncode == 0 else {}
    clean_prefix = _normalize_path(prefix).rstrip("/") if prefix else ""
    untracked = _git(worktree, "ls-files", "--others", "--exclude-standard")
    if untracked.returncode == 0:
        for raw_path in untracked.stdout.splitlines():
            rel_path = _normalize_path(raw_path)
            if not rel_path or rel_path.startswith("build/logs/"):
                continue
            full_path = os.path.join(worktree, rel_path)
            try:
                with open(full_path, encoding="utf-8", errors="replace") as handle:
                    line_count = max(1, sum(1 for _ in handle))
            except OSError:
                line_count = 1
            key = f"{clean_prefix}/{rel_path}" if clean_prefix else rel_path
            hunks.setdefault(key, []).append((1, line_count))
    return hunks


def _load_repo_entries(repos_json: str) -> list[tuple[str, str]]:
    """Parse ``(worktree, repo_name)`` rows from a workspace ``repos.json`` file."""
    if not repos_json:
        return []
    try:
        loaded: Any = json.loads(_read_text(repos_json) or "[]")
    except ValueError:
        return []
    if not isinstance(loaded, list):
        return []
    rows: list[tuple[str, str]] = []
    for raw_item in cast(list[Any], loaded):
        if isinstance(raw_item, dict):
            entry = cast(dict[str, Any], raw_item)
            tree_path = entry.get("worktree")
            if isinstance(tree_path, str) and tree_path:
                repo_name = entry.get("repo")
                rows.append((tree_path, repo_name if isinstance(repo_name, str) else ""))
    return rows


def collect_diff_hunks(
    root: str,
    repos_json: str,
    worktree: str,
    base_branch: str,
) -> tuple[dict[str, list[tuple[int, int]]], tuple[tuple[str, str], ...]]:
    """Collect diff hunks across a single worktree or workspace repo list.

    Args:
        root: Repository or workspace root path.
        repos_json: Path to ``repos.json`` describing workspace worktrees (may be empty).
        worktree: Primary worktree path.
        base_branch: Base branch name for the task diff.

    Returns:
        Tuple of ``(hunks_by_path, repo_prefixes)`` where ``repo_prefixes`` holds
        ``(workspace_rel_prefix, repo_name)`` pairs for workspace Owns matching.
    """
    entries = _load_repo_entries(repos_json)
    if not entries:
        return _worktree_hunks(worktree, base_branch), ()
    merged: dict[str, list[tuple[int, int]]] = {}
    prefixes: list[tuple[str, str]] = []
    real_root = os.path.realpath(root)
    for tree_path, repo_name in entries:
        rel_prefix = _normalize_path(os.path.relpath(os.path.realpath(tree_path), real_root))
        prefix = "" if rel_prefix in ("", ".") or rel_prefix.startswith("..") else rel_prefix
        if prefix:
            prefixes.append((prefix, repo_name))
        for path, ranges in _worktree_hunks(tree_path, base_branch, prefix=prefix).items():
            merged.setdefault(path, []).extend(ranges)
    return merged, tuple(prefixes)


def line_in_hunks(
    hunks: dict[str, list[tuple[int, int]]],
    path: str,
    line: int,
    margin: int = DEFAULT_HUNK_MARGIN,
) -> bool:
    """Return True when ``line`` lies within ``± margin`` lines of any diff hunk for ``path``.

    Args:
        hunks: Mapping from normalized path to inclusive ``(start, end)`` line pairs.
        path: Finding file path.
        line: 1-based line number of the finding.
        margin: Line margin around each hunk (default 20).

    Returns:
        True when the finding line is within the margin of any hunk for ``path``.
    """
    ranges = hunks.get(_normalize_path(path), [])
    return any(start - margin <= line <= end + margin for start, end in ranges)


def _path_in_owns(owns: list[str], path: str, repo_prefixes: tuple[tuple[str, str], ...] = ()) -> bool:
    """Return True when ``path`` (or its workspace-stripped form) matches ``owns``."""
    if not owns:
        return False
    normalized = _normalize_path(path)
    if covers(owns, normalized):
        return True
    for prefix, repo_name in repo_prefixes:
        head = prefix + "/"
        if normalized.startswith(head):
            inner = normalized[len(head) :]
            if covers(owns, inner) or (repo_name and covers(owns, f"{repo_name}/{inner}")):
                return True
    return False


def _read_log_file_lines(root: str, name: str) -> list[str] | None:
    """Safely read a regular non-symlink file under ``<root>/build/logs/<name>``."""
    if os.path.basename(name) != name:
        raise ValueError(f"invalid log filename: {name}")
    parent = os.open(os.path.abspath(root), os.O_RDONLY | _DIRECTORY | _NOFOLLOW)
    try:
        for component in ("build", "logs"):
            try:
                metadata = os.stat(component, dir_fd=parent, follow_symlinks=False)
            except FileNotFoundError:
                return None
            if stat.S_ISLNK(metadata.st_mode) or not stat.S_ISDIR(metadata.st_mode):
                raise ValueError(f"unsafe build/logs component: {component}")
            child = os.open(component, os.O_RDONLY | _DIRECTORY | _NOFOLLOW, dir_fd=parent)
            os.close(parent)
            parent = child
        try:
            descriptor = os.open(name, os.O_RDONLY | _NOFOLLOW, dir_fd=parent)
        except FileNotFoundError:
            return None
        except OSError as exc:
            raise ValueError(f"cannot read build/logs/{name}: {exc}") from exc
        try:
            metadata = os.fstat(descriptor)
            if not stat.S_ISREG(metadata.st_mode) or metadata.st_nlink != 1:
                raise ValueError(f"refusing build/logs/{name}: not a regular unlinked file")
            with os.fdopen(descriptor, encoding="utf-8", errors="replace") as handle:
                descriptor = -1
                return handle.read().splitlines()
        finally:
            if descriptor >= 0:
                os.close(descriptor)
    finally:
        os.close(parent)


def read_override_lines(root: str, ident: str) -> list[str] | None:
    """Safely read ``build/logs/<ident>.fix-pick.txt`` when present.

    Args:
        root: Repository or workspace root directory.
        ident: Task identifier.

    Returns:
        List of raw lines when the override file exists, or ``None`` when absent.

    Raises:
        ValueError: When the file or a parent component under ``build/logs`` is unsafe.
    """
    return _read_log_file_lines(root, f"{ident}.fix-pick.txt")


def _triage_with_override(findings: list[Finding], override_lines: list[str]) -> TriageResult:
    """Apply an explicit PM override list, ignoring and recording unmatched lines."""
    by_canonical: dict[str, Finding] = {}
    for item in findings:
        by_canonical.setdefault(item.canonical, item)
    picked: list[Finding] = []
    picked_keys: set[str] = set()
    unmatched: list[str] = []
    for raw in override_lines:
        candidate = raw.rstrip("\r\n")
        if not candidate.strip():
            continue
        matched = by_canonical.get(candidate)
        if matched is None:
            unmatched.append(candidate)
            continue
        if candidate not in picked_keys:
            picked.append(matched)
            picked_keys.add(candidate)
    followups = [item for item in findings if item.level != "BLOCK" and item.canonical not in picked_keys]
    return TriageResult(picked=picked, followups=followups, unmatched_overrides=unmatched, used_override=True)


def triage_findings(
    findings: list[Finding],
    *,
    scope: TriageScope | None = None,
    override_lines: list[str] | None = None,
) -> TriageResult:
    """Select which findings enter a fix round and which remain follow-ups.

    Args:
        findings: Candidate findings from the review (and optional quality) stage.
        scope: Scope settings (``fix_scope``, ``owns``, ``diff_hunks``, ``margin``, ``repo_prefixes``).
        override_lines: Lines from ``build/logs/<ID>.fix-pick.txt`` when present, else ``None``.

    Returns:
        ``TriageResult`` containing picked findings, deferred follow-ups, and unmatched overrides.

    Raises:
        ValueError: When ``scope.fix_scope`` is not ``"block"`` or ``"in-scope"``.
    """
    active_scope = scope or TriageScope()
    if active_scope.fix_scope not in ("block", "in-scope"):
        raise ValueError(f"invalid fix_scope: {active_scope.fix_scope}")
    if override_lines is not None:
        return _triage_with_override(findings, override_lines)
    if active_scope.fix_scope == "block":
        return TriageResult(
            picked=[item for item in findings if item.level == "BLOCK"],
            followups=[item for item in findings if item.level != "BLOCK"],
            unmatched_overrides=[],
            used_override=False,
        )
    owns_list = _normalize_owns(active_scope.owns)
    hunks_map = active_scope.diff_hunks or {}
    picked: list[Finding] = []
    followups: list[Finding] = []
    for item in findings:
        in_scope = _path_in_owns(owns_list, item.path, active_scope.repo_prefixes) and line_in_hunks(
            hunks_map, item.path, item.line, active_scope.margin
        )
        if item.level == "BLOCK" or in_scope:
            picked.append(item)
        else:
            followups.append(item)
    return TriageResult(picked=picked, followups=followups, unmatched_overrides=[], used_override=False)


def _parse_pick_options(extra_args: list[str]) -> tuple[bool, list[str], tuple[str, ...]]:
    """Parse optional flags for the ``pick`` CLI subcommand."""
    include_review = True
    quality_files: list[str] = []
    owns_entries: list[str] = []
    position = 0
    while position < len(extra_args):
        flag = extra_args[position]
        if flag == "--include-review" and position + 1 < len(extra_args):
            include_review = extra_args[position + 1] != "0"
            position += 2
        elif flag in ("--quality-block", "--quality-findings") and position + 1 < len(extra_args):
            quality_files.append(extra_args[position + 1])
            position += 2
        elif flag == "--owns-json" and position + 1 < len(extra_args):
            parsed: Any = json.loads(extra_args[position + 1] or "[]")
            if isinstance(parsed, list):
                owns_entries = [entry for entry in cast(list[Any], parsed) if isinstance(entry, str)]
            position += 2
        else:
            raise ValueError(f"unknown option {flag}")
    return include_review, quality_files, tuple(owns_entries)


def _cmd_pick(args: list[str]) -> int:
    """Execute the ``pick`` subcommand and write selected findings to ``out_path``."""
    if len(args) < 8:
        print(
            "usage: fix_triage pick <root> <id> <rldir> <repos_json> <wt> <base> <scope> <out> ...",
            file=sys.stderr,
        )
        return 2
    root, ident, rldir, repos_json, worktree, base_branch, fix_scope, out_path = args[:8]
    include_review, quality_files, owns = _parse_pick_options(args[8:])
    candidates = load_classified_findings(rldir, include_review=include_review, quality_files=quality_files)
    override_lines = read_override_lines(root, ident)
    diff_hunks: dict[str, list[tuple[int, int]]] = {}
    repo_prefixes: tuple[tuple[str, str], ...] = ()
    if override_lines is None and fix_scope == "in-scope" and owns:
        diff_hunks, repo_prefixes = collect_diff_hunks(root, repos_json, worktree, base_branch)
    result = triage_findings(
        candidates,
        scope=TriageScope(
            fix_scope=fix_scope,
            owns=owns,
            diff_hunks=diff_hunks,
            repo_prefixes=repo_prefixes,
        ),
        override_lines=override_lines,
    )
    for unmatched in result.unmatched_overrides:
        print(f"fix-pick: unmatched override line (ignored): {unmatched}", file=sys.stderr)
    with open(out_path, "w", encoding="utf-8") as handle:
        for item in result.picked:
            handle.write(item.prompt_line + "\n")
    block_count = sum(1 for item in candidates if item.level == "BLOCK")
    print(f"{len(result.picked)} {block_count}")
    return 0


def _cmd_escalation_vars(args: list[str]) -> int:
    """Emit shell-safe variable assignments for an escalated coder pick JSON."""
    if len(args) != 1:
        return 2
    details = json.loads(args[0])
    mapping = (
        ("ESC_TOOL", details.get("tool") or ""),
        ("ESC_MODEL", details.get("id") or ""),
        ("ESC_NAME", details.get("name") or ""),
        ("ESC_ACCOUNT", details.get("account") or ""),
        ("ESC_FAMILY", details.get("family") or ""),
        ("ESC_NOTE", details.get("note") or ""),
    )
    for variable, value in mapping:
        print(f"{variable}={shlex.quote(str(value))}")
    print("ESC_ASK=" + ("1" if details.get("ask") else "0"))
    return 0


def _deepseek_session(root: str, ident: str) -> str:
    """Return the latest recorded session id from ``build/logs/<ident>.log``, or ``last``."""
    try:
        log_lines = _read_log_file_lines(root, f"{ident}.log") or []
    except ValueError:
        log_lines = []
    session = "last"
    for line in log_lines:
        if line.startswith("session: "):
            candidate = line[len("session: ") :].strip()
            if candidate:
                session = candidate
    return session


def _resume_argv(original_argv: list[str], root: str, ident: str, prompt: str) -> list[str]:
    """Build a ``--resume`` command preserving original coder wrapper flags."""
    if len(original_argv) < 2:
        raise ValueError("invalid coder command")
    wrapper, run_id = original_argv[0], original_argv[1]
    result = [wrapper, run_id]
    value_flags = {
        "--model",
        "--provider",
        "--providers",
        "--role",
        "--effort",
        "--minutes",
        "--account",
        "--preset",
        "--sandbox",
        "--flags",
        "--brief",
    }
    bool_flags = {"--allow-claude", "--jail", "--append"}
    position = 2
    while position < len(original_argv):
        token = original_argv[position]
        if token == "--resume":
            position += 2
            continue
        if token in value_flags and position + 1 < len(original_argv):
            result.extend([token, original_argv[position + 1]])
            position += 2
            continue
        if token in bool_flags or token.startswith("--"):
            result.append(token)
            position += 1
            continue
        break
    resume_target = _deepseek_session(root, ident) if wrapper == "agent-deepseek" else "last"
    result.extend(["--resume", resume_target, prompt])
    return result


def _cmd_build_fix_command(args: list[str]) -> int:
    """Write a fix-round command JSON file from an escalation pick, saved argv, or resume."""
    if len(args) < 3:
        return 2
    source_value, prompt_path, out_path = args[:3]
    from_argv_file = False
    resume_root = ""
    resume_ident = ""
    save_base_path = ""
    position = 3
    while position < len(args):
        if args[position] == "--from-argv":
            from_argv_file = True
            position += 1
        elif args[position] == "--resume" and position + 2 < len(args):
            resume_root = args[position + 1]
            resume_ident = args[position + 2]
            position += 3
        elif args[position] == "--save-base" and position + 1 < len(args):
            save_base_path = args[position + 1]
            position += 2
        else:
            return 2
    prompt_text = _read_text(prompt_path)
    if resume_root:
        original_argv = list(json.loads(_read_text(source_value)))
        command = _resume_argv(original_argv, resume_root, resume_ident, prompt_text)
    else:
        base_argv = list(json.loads(_read_text(source_value)) if from_argv_file else json.loads(source_value)["argv"])
        if save_base_path:
            with open(save_base_path, "w", encoding="utf-8") as handle:
                json.dump(base_argv, handle)
        command = base_argv + [prompt_text]
    with open(out_path, "w", encoding="utf-8") as handle:
        json.dump(command, handle)
    return 0


def main(argv: list[str]) -> int:
    """CLI entry point for ``agentkit.chain.fix_triage``.

    Args:
        argv: Command-line arguments excluding the interpreter.

    Returns:
        Exit status code (0 on success, non-zero on error).
    """
    command = argv[1] if len(argv) > 1 else ""
    try:
        if command == "pick":
            return _cmd_pick(argv[2:])
        if command == "escalation-vars":
            return _cmd_escalation_vars(argv[2:])
        if command == "build-fix-command":
            return _cmd_build_fix_command(argv[2:])
    except (OSError, ValueError, KeyError, TypeError) as exc:
        print(f"fix_triage: {exc}", file=sys.stderr)
        return 2
    print("usage: fix_triage pick|escalation-vars|build-fix-command ...", file=sys.stderr)
    return 2


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
