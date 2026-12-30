"""Brief header, bug, consumer, Owns, Tester, Read-only and suite-map lint checks."""

from __future__ import annotations

import fnmatch
import os
import posixpath
import re
from typing import Any, Protocol

from agentkit.brief.git_ref import Ref
from agentkit.brief.markdown import (
    header_segment,
    header_text,
    parse_stages,
    section_text,
    unfenced,
    unwrap_backticks,
)
from agentkit.brief.owns import counted_owns, owns_backtick_paths, owns_paths_with_new
from agentkit.brief.shell import parse_read_only_token
from agentkit.shared.paths import covers, overlap

TESTER_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*$")
TESTER_DISALLOWED = {"yes", "no", "true", "false"}
TESTER_DIRS = ("test", "tests")
TESTER_EXTS = (".sh", ".py", ".mjs", ".js", ".ts")
BUG_REQUIRED_SECTIONS = ("Repro", "Cause", "Fix", "Verify", "Retest")
TODO_RE = re.compile(r"\bTODO\b")


class LintHost(Protocol):
    """Linter state and path-query methods used by check functions."""

    args: Any
    repo_rel: list[str]
    worktrees: dict[str, str]
    refs: list[Ref]
    owns: list[str]
    split_acceptance: str | None

    def error(self, field: str, text: str) -> None:
        """Record a lint error.

        Args:
            field: brief header or section name.
            text: diagnostic message.
        """
        ...

    def warn(self, field: str, text: str) -> None:
        """Record a lint warning.

        Args:
            field: brief header or section name.
            text: diagnostic message.
        """
        ...

    def verify_suites(self, text: str) -> set[str] | None:
        """Return suite basenames invoked in Verify.

        Args:
            text: full markdown brief text.
        """
        ...

    def refs_for_repo(self, index: int) -> list[Ref]:
        """Return valid refs for repository ``index``.

        Args:
            index: 0-based repository index.
        """
        ...

    def stripped_forms(self, path: str) -> list[tuple[int, str]]:
        """Return candidate ``(repo_index, path)`` pairs.

        Args:
            path: brief-relative or workspace-prefixed path.
        """
        ...

    def worktree_in(self, wt: str, path: str) -> str | None:
        """Resolve ``path`` inside ``wt``.

        Args:
            wt: worktree directory path.
            path: repo-relative path.
        """
        ...

    def worktree_has(self, path: str) -> bool:
        """Return True if ``path`` exists in a worktree.

        Args:
            path: brief path to probe.
        """
        ...

    def workspace_root_path(self, path: str) -> bool:
        """Return True if ``path`` exists inside workspace root.

        Args:
            path: path relative to workspace root.
        """
        ...

    def owns_names_file(self, path: str) -> bool:
        """Return True if ``path`` names a single file.

        Args:
            path: repo-relative Owns path.
        """
        ...

    def path_state(self, path: str) -> str:
        """Return ``'ok'``, ``'parent'``, or ``''`` for ``path``.

        Args:
            path: repo-relative path to inspect.
        """
        ...

    def has_existing_ancestor_dir(self, path: str, allow_root: bool = False) -> bool:
        """Return True if an ancestor directory of ``path`` exists on a ref.

        Args:
            path: repo-relative path to inspect.
            allow_root: whether repo root counts as an existing ancestor.
        """
        ...

    def task_refs(self) -> list[Ref]:
        """Return resolved task branch refs for all repositories."""
        ...


def check_lane_and_split(host: LintHost, text: str, size: str) -> None:
    """Validate Lane and Split headers and record any accepted split reason.

    Args:
        host: linter instance.
        text: full markdown brief text.
        size: normalised Size header value.
    """
    lane = header_segment(text, "Lane")
    if lane is not None and lane not in ("chain", "quick"):
        host.error("Lane", "must be chain or quick")
    if lane == "quick" and size == "L":
        host.error("Lane", "quick lane requires Size S or M")
    split = header_segment(text, "Split")
    if split and not re.match(r"^accepted(?:\s|$)", split):
        host.error("Split", "must be accepted — <reason> or empty")
    elif split:
        match = re.fullmatch(r"accepted\s+(?:—|-)\s+(.+?)\s*", split)
        if lane != "quick" or not match or not match.group(1).strip():
            host.error("Split", "Split acceptance requires Lane: quick and a reason")
        else:
            host.split_acceptance = match.group(1).strip()


def check_output_report(host: LintHost, text: str) -> None:
    """Reject Output items that ask to write the brief's own report.

    Args:
        host: linter instance.
        text: full markdown brief text.
    """
    output = section_text(unfenced(text), "Output")
    if not output:
        return
    task_id = host.args.id or os.path.splitext(os.path.basename(host.args.brief))[0]
    own = re.compile(r"(?<![\w./-])(?:docs|build)/reports/" + re.escape(task_id) + r"\.md(?![\w-])")
    for item in re.split(r"^(?=\d+[.)]\s)", output, flags=re.M):
        match = re.match(r"(\d+)[.)]\s+(.*)", item, re.S)
        if match and (re.match(r"Report\b", match.group(2)) or own.search(match.group(2))):
            host.error(
                "Output",
                f"item {match.group(1)} is about writing the report, so the acceptance gate "
                "cannot check it: put the report requirement under ## Verify",
            )


def _collect_rule_suites(root: str, fields: list[str], self_suite: re.Match[str] | None, suites: list[str]) -> None:
    for suite in fields[1:]:
        if suite == "@self" and self_suite:
            suite = self_suite.group(1)
        if (
            suite not in ("all", "none", "@self", "all-selftest")
            and suite not in suites
            and os.path.isfile(os.path.join(root, "test", suite + ".sh"))
        ):
            suites.append(suite)


def _suite_map_lines(root: str) -> list[str] | None:
    """Return ``test/suite-map.txt`` lines under ``root``, or ``None`` when absent."""
    try:
        with open(os.path.join(root, "test", "suite-map.txt"), encoding="utf-8") as handle:
            return handle.read().splitlines()
    except (OSError, UnicodeError):
        return None


def mapped_suites(root: str, path: str) -> list[str]:
    """Return named suites that ``test/suite-map.txt`` under ``root`` maps to ``path``.

    Args:
        root: repository root directory.
        path: repo-relative Owns path or glob pattern.

    Returns:
        Ordered list of existing suite basenames.
    """
    suites: list[str] = []
    lines = _suite_map_lines(root)
    if lines is None:
        return suites
    explicit = not any(char in path for char in "*?[") and "." in path.rsplit("/", 1)[-1]
    self_suite = re.fullmatch(r"test/([\w.-]+)\.sh", path) if explicit else None
    for line in lines:
        fields = line.split("#", 1)[0].split()
        if len(fields) < 2:
            continue
        matched = covers([fields[0]], path, legacy=True) if explicit else overlap(path, fields[0])
        if not matched:
            continue
        _collect_rule_suites(root, fields, self_suite, suites)
        if explicit:
            break
    return suites


def check_mapped_suites(host: LintHost, text: str) -> None:
    """Warn when Owns paths map to named suites that no Verify command executes.

    Args:
        host: linter instance.
        text: full markdown brief text.
    """
    if not host.owns or header_segment(text, "Verify-full") is not None:
        return
    run = host.verify_suites(text)
    if run is None:
        return
    missing: list[str] = []
    paths: list[str] = []
    for path in host.owns:
        gaps = [suite for suite in mapped_suites(host.args.root, path) if suite not in run]
        if gaps:
            paths.append(path)
            missing += [suite for suite in gaps if suite not in missing]
    if missing:
        lines = [f"bash test/{suite}.sh" for suite in missing[:5]]
        more = f" (+{len(missing) - 5} more)" if len(missing) > 5 else ""
        host.warn(
            "Verify",
            f"Owns {', '.join(paths)} maps to suites no Verify command runs; add: " + "; ".join(lines) + more,
        )


def check_stages(host: LintHost, text: str) -> None:
    """Validate the optional ``Stages:`` header.

    Args:
        host: linter instance.
        text: full markdown brief text.
    """
    _, errors = parse_stages(text)
    for line_no, message in errors:
        host.error(f"{host.args.brief}:{line_no}: Stages", message)


def has_contract_risk(text: str) -> bool:
    """Return True when the brief declares high risk or a contract change.

    Args:
        text: full markdown brief text.

    Returns:
        True if a consumer list is expected.
    """
    risk = header_segment(text, "Risk")
    if risk and risk.lower().startswith("high"):
        return True
    contract = header_segment(text, "Contract")
    if contract and contract.strip().lower() in ("yes", "true", "1", "contract"):
        return True
    return bool(re.search(r"\bcontract\s+change\b", header_text(text), re.I))


def has_consumer_list(text: str) -> bool:
    """Return True when the brief provides a non-TODO Consumers header or section.

    Args:
        text: full markdown brief text.

    Returns:
        True if consumers are documented.
    """
    header = header_segment(text, "Consumers")
    if header and header.strip() and not TODO_RE.search(header):
        return True
    body = unfenced(text)
    for name in ("Consumers", "Impact"):
        match = re.search(r"^(#{2,6})[ \t]+" + name + r"[ \t]*$", body, re.M | re.I)
        if not match:
            continue
        rest = re.split(r"^#{1,2}[ \t]+", body[match.end() :], maxsplit=1, flags=re.M)[0]
        if rest.strip() and not TODO_RE.search(rest):
            return True
    return False


def check_consumers(host: LintHost, text: str) -> None:
    """Warn when a high-risk or contract-change brief omits a consumer list.

    Args:
        host: linter instance.
        text: full markdown brief text.
    """
    if not has_contract_risk(text) or has_consumer_list(text):
        return
    reason = "Risk: high" if (header_segment(text, "Risk") or "").lower().startswith("high") else "contract change"
    host.warn(
        "Consumers",
        f"{reason} brief has no consumer list (add a Consumers: header or ## Consumers/## Impact section)",
    )


def check_bug(host: LintHost, text: str) -> None:
    """Validate required bug-brief headers and sections when ``Bug:`` is present.

    Args:
        host: linter instance.
        text: full markdown brief text.
    """
    bug = header_segment(text, "Bug")
    if bug is None:
        return
    if not bug.strip():
        host.error("bug brief", "Bug header is empty")
    header_lines = [line for line in header_text(text).splitlines() if not line.lstrip().startswith("<!--")]
    if TODO_RE.search("\n".join(header_lines)):
        host.error("bug brief", "header still TODO")
    for name in BUG_REQUIRED_SECTIONS:
        body = section_text(text, name)
        if body is None or not body.strip():
            host.error("bug brief", f"missing or empty {name} section")
        elif TODO_RE.search(body):
            host.error("bug brief", f"{name} still TODO")


def check_owns_size(host: LintHost, text: str, size: str) -> None:
    """Warn when S/M briefs own more non-excluded paths than their size budget.

    Args:
        host: linter instance.
        text: full markdown brief text.
        size: normalised Size header string.
    """
    limit = {"S": 4, "M": 10}.get(size)
    if limit is None:
        return
    counted, excluded = counted_owns(header_segment(unfenced(text), "Owns") or "")
    count = len(counted)
    if count > limit:
        hint = "split the task" if size == "M" or count > 10 else "size M or split the task"
        message = f"Size {size} owns {count} files (docs, tests and locale not counted; more than {limit}): use {hint}"
        if count > 10:
            message += f"; {count} Owns paths ({len(excluded)} test/locale excluded)"
            if host.split_acceptance:
                message += f" ({host.split_acceptance})"
        host.warn("Size", message)


def size_warning(text: str, size: str = "") -> str:
    """Return a split-before-launch warning summary when Do items or Owns exceed caps.

    Args:
        text: full markdown brief text.
        size: normalised Size header string.

    Returns:
        Comma-separated warning reason, or empty string when within limits.
    """
    body = unfenced(text)
    do_section = section_text(body, "Do") or ""
    do_count = len(re.findall(r"^\d+[.)]\s", do_section, re.M))
    counted, excluded = counted_owns(header_segment(body, "Owns") or "")
    count = len(counted)
    reasons: list[str] = []
    if do_count > 8:
        reasons.append(f"{do_count} numbered Do items")
    if count > 10 and size not in ("S", "M"):  # S/M get one merged line from check_owns_size
        reason = f"{count} Owns paths"
        if excluded:
            reason += f" ({len(excluded)} docs/test/locale excluded)"
        reasons.append(reason)
    return ", ".join(reasons)


def tester_script_exists(host: LintHost, candidates: list[str]) -> bool:
    """Return True if any acceptance script candidate exists in worktrees or refs.

    Args:
        host: linter instance.
        candidates: candidate repo-relative script paths.

    Returns:
        True when at least one candidate blob/file exists.
    """
    task_refs = host.task_refs()
    for path in candidates:
        for index, candidate in host.stripped_forms(path):
            worktree = host.worktrees.get(host.repo_rel[index], "")
            if worktree:
                full = host.worktree_in(worktree, candidate)
                if full is not None and os.path.isfile(full):
                    return True
            elif any(ref.kind(candidate) == "blob" for ref in host.refs_for_repo(index) + [task_refs[index]]):
                return True
    return False


def check_tester(host: LintHost, text: str) -> None:
    """Validate the optional ``Tester:`` header and verify its acceptance script exists.

    Args:
        host: linter instance.
        text: full markdown brief text.
    """
    raw = header_segment(text, "Tester")
    if raw is None:
        return
    value = unwrap_backticks(raw).strip()
    if not value:
        host.error("Tester", "Tester header is empty (expected test/<ID>-acceptance.sh); write none or a tester ID")
        return
    if value.lower() == "none":
        return
    if value.lower() in TESTER_DISALLOWED or not TESTER_ID_RE.match(value):
        host.error(
            "Tester",
            f"invalid tester ID {value!r} (expected test/<ID>-acceptance.sh); write none or a tester ID",
        )
        return
    if not any(ref.valid for ref in host.refs):
        return
    slugs = [value[4:], value] if len(value) > 4 and value[:4].upper() == "TST-" else [value]
    candidates = [
        f"{directory}/{slug}-acceptance{ext}" for slug in slugs for directory in TESTER_DIRS for ext in TESTER_EXTS
    ]
    if tester_script_exists(host, candidates):
        return
    expected = [f"{directory}/{slug}-acceptance.sh" for slug in slugs for directory in TESTER_DIRS]
    expected_label = expected[0] if len(expected) == 1 else ", ".join(expected[:-1]) + " or " + expected[-1]
    host.error("Tester", f"no acceptance script for {value} (expected {expected_label}); write none or a tester ID")


def check_owns(host: LintHost, text: str) -> None:
    """Validate ``Owns:`` header paths against base/parent refs and worktrees.

    Args:
        host: linter instance.
        text: full markdown brief text.
    """
    if not any(ref.valid for ref in host.refs):
        return  # no base ref to judge against: the Base error already says why
    segment = header_segment(text, "Owns")
    if segment is None:
        return
    owns = owns_paths_with_new(segment)
    host.owns = [path for path, _ in owns]
    parsed = set(host.owns)
    for path in owns_backtick_paths(segment):
        if path not in parsed:
            host.error("Owns", f"{path} is missing from the parsed Owns paths")
    if not host.owns:
        host.warn("Owns", "Owns not checked (no backticked paths)")
        return
    if all(not re.search(r"[*?\[{]", path) and host.owns_names_file(path) for path in host.owns):
        host.warn(
            "Owns",
            "Owns lists only single files: write Owns at area level (a directory or glob); "
            "it is a planning hint, not a limit",
        )
    for path, is_new in owns:
        if path.startswith("/") or ".." in path.split("/"):
            host.error("Owns", f"{path} is not a repo-relative path")
        elif (
            not host.path_state(path)
            and not host.worktree_has(path)
            and not (is_new and host.has_existing_ancestor_dir(path, allow_root=True))
        ):
            host.warn("Owns", f"{path} will be created")


def check_owns_map_rows(host: LintHost) -> None:
    """Warn when an Owns path has no matching ``test/suite-map.txt`` row.

    Args:
        host: linter instance with ``owns`` already populated.
    """
    for path in host.owns:
        explicit = not any(char in path for char in "*?[") and "." in path.rsplit("/", 1)[-1]
        has_map = False
        matched = False
        for index, candidate in host.stripped_forms(path):
            repo = host.repo_rel[index]
            root = os.path.join(host.args.root, repo) if repo else host.args.root
            lines = _suite_map_lines(root)
            if lines is None:
                continue
            has_map = True
            for line in lines:
                fields = line.split("#", 1)[0].split()
                if len(fields) < 2:
                    continue
                rule = fields[0]
                if fnmatch.fnmatchcase(candidate, rule) or (not explicit and overlap(candidate, rule)):
                    matched = True
                    break
            if matched:
                break
        if has_map and not matched:
            host.warn("Owns", f"{path} has no test/suite-map.txt row; the check will run every suite")


def _read_disk_file(full: str, replace_errors: bool) -> str | None:
    try:
        errors = "replace" if replace_errors else "strict"
        with open(full, encoding="utf-8", errors=errors) as handle:
            return handle.read()
    except (OSError, UnicodeError):
        return None


def _read_repo_candidate(host: LintHost, index: int, candidate: str, task_ref: Ref) -> str | None:
    """Read ``candidate`` from repo ``index``'s worktree if present, else parent/base/task refs."""
    worktree = host.worktrees.get(host.repo_rel[index], "")
    if worktree:  # a known task worktree is authoritative for this repository
        full = host.worktree_in(worktree, candidate)
        if full is None:
            return None
        if os.path.isfile(full):
            return _read_disk_file(full, replace_errors=True)
        return "\n"  # a directory in the worktree: exists, no line count to check
    for ref in host.refs_for_repo(index) + [task_ref]:
        content = ref.show(candidate)
        if content is not None:
            return content
    return None


def _read_candidate_content(host: LintHost, path: str, task_refs: list[Ref]) -> str | None:
    """Read file contents for a Read-only path across worktrees, refs, and workspace root."""
    for index, candidate in host.stripped_forms(path):
        content = _read_repo_candidate(host, index, candidate, task_refs[index])
        if content is not None:
            return content
    in_known_wt = any(
        host.worktrees.get(repo) and (path == repo or path.startswith(repo + "/")) for repo in host.repo_rel
    )
    if not in_known_wt and host.workspace_root_path(path):
        return _read_disk_file(os.path.join(host.args.root, path), replace_errors=False)
    return None


def check_read_only(host: LintHost, text: str) -> None:
    """Verify files and line ranges referenced in ``## Read only`` exist.

    Args:
        host: linter instance.
        text: full markdown brief text.
    """
    if not any(ref.valid for ref in host.refs):
        return
    section = section_text(text, "Read only")
    if section is None:
        return
    task_refs = host.task_refs()
    for match in re.finditer(r"`([^`\n]+)`", section):
        token = match.group(1).strip()
        tail = section[match.end() :].split("`", 1)[0].split("\n", 1)[0]
        path, start, end = parse_read_only_token(token, tail)
        if path is None:
            continue
        content = _read_candidate_content(host, path, task_refs)
        if content is None:
            host.error("Read only", f"{path} does not exist")
            continue
        if start is None:
            continue
        total = len(content.split("\n"))  # git blobs end with a newline; that is a line too
        if start > total or (end is not None and end > total):
            highest = end if end is not None else start
            label = f"{start}-{end}" if end is not None else str(start)
            host.error("Read only", f"{path} has {total} lines, line {highest} is past the end (asked for {label})")


def owns_covers(owns: list[str], path: str) -> bool:
    """Return True when ``path`` matches or shares a directory prefix with an Owns entry.

    Args:
        owns: expanded Owns path entries.
        path: repo-relative path to check.

    Returns:
        True when covered by ``owns``.
    """
    if not owns:
        return False
    parent = posixpath.dirname(path) or "."
    return any(
        path in (entry, parent) or path.startswith(entry + "/") or entry.startswith(path + "/") for entry in owns
    )
