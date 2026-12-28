"""Brief, report, screenshot, PR/MR link, title cache and chain summary readers."""

from __future__ import annotations

import base64
import contextlib
import json
import os
import re
import subprocess
import tempfile
import time
from typing import Any, cast

import agentkit.snapshot.io as snapshot_io
from agentkit.snapshot.compat import redact

IMAGE_EXT = {
    ".png": "image/png",
    ".jpg": "image/jpeg",
    ".jpeg": "image/jpeg",
    ".webp": "image/webp",
    ".gif": "image/gif",
}
FINDING = re.compile(r"^(?P<where>\S+:\d+(?:-\d+)?)\s+[\u2014\u2013-]+\s+(?P<text>.+)$")


def _record_root(record: dict[str, Any]) -> str | None:
    root = record.get("logs_root") or record.get("repo") or record.get("root")
    return root if isinstance(root, str) else None


def _git_deleted_file(root: str, rel: str) -> str | None:
    """Return the last pre-deletion contents of ``rel`` from git history, or ``None``."""
    try:
        commit = subprocess.run(
            ["git", "-C", root, "log", "--all", "-1", "--format=%H", "--diff-filter=D", "--", rel],
            capture_output=True,
            text=True,
            timeout=5,
        ).stdout.strip()
        if not commit:
            return None
        return subprocess.run(
            ["git", "-C", root, "show", f"{commit}^:{rel}"],
            capture_output=True,
            text=True,
            errors="replace",
            timeout=5,
        ).stdout
    except (OSError, subprocess.SubprocessError):
        return None


def brief_file(record: dict[str, Any]) -> str | None:
    """Read and redact the chain's brief from disk, archive, or git deletion history.

    Args:
        record: chain record dictionary.

    Returns:
        Redacted markdown text (up to 64 KiB), or ``None`` if unavailable.
    """
    ident = str(record.get("id") or "")
    root = _record_root(record)
    paths = [record["brief"]] if isinstance(record.get("brief"), str) else []
    if root and snapshot_io.ID.fullmatch(ident):
        paths.append(os.path.join(root, "docs", "archive", "tasks", ident + ".md"))
    for path in paths:
        if path.endswith(".md") and snapshot_io.inside(root, path) and os.path.isfile(path):
            try:
                with open(path, encoding="utf-8", errors="replace") as handle:
                    return redact.redact(handle.read(65536), limit=None)
            except OSError:
                return None
    brief = record.get("brief")
    if root and isinstance(brief, str) and brief.endswith(".md") and snapshot_io.inside(root, brief):
        rel = os.path.relpath(brief, root)
        if not rel.startswith(".."):
            text = _git_deleted_file(root, rel)
            return redact.redact(text[:65536], limit=None) or None if text is not None else None
    return None


def shots_dir(record: dict[str, Any]) -> str | None:
    """Return the validated ``build/scratch/<id>`` directory for screenshots, or ``None``.

    Args:
        record: chain record dictionary.

    Returns:
        Directory path inside ``root/build/scratch``, or ``None`` if absent or unsafe.
    """
    ident = str(record.get("id") or "")
    root = _record_root(record)
    if not root or not snapshot_io.ID.fullmatch(ident) or ident in (".", ".."):
        return None
    scratch = os.path.join(root, "build", "scratch")
    path = os.path.join(scratch, ident)
    if snapshot_io.inside(root, scratch) and snapshot_io.inside(scratch, path) and os.path.isdir(path):
        return path
    return None


def list_shots(record: dict[str, Any]) -> list[str]:
    """List up to 24 safe, <= 8 MiB image files under ``build/scratch/<id>``.

    Args:
        record: chain record dictionary.

    Returns:
        Sorted list of relative image paths.
    """
    base = shots_dir(record)
    found: list[str] = []
    if not base:
        return found
    for dirpath, dirnames, filenames in os.walk(base):
        dirnames[:] = sorted(d for d in dirnames if d not in ("node_modules", ".git") and not d.startswith("."))
        if dirpath[len(base) :].count(os.sep) > 3:
            dirnames[:] = []
        for name in sorted(filenames):
            if _is_valid_shot(os.path.join(dirpath, name), name):
                found.append(os.path.relpath(os.path.join(dirpath, name), base))
                if len(found) >= 24:
                    return found
    return found


def _is_valid_shot(full: str, name: str) -> bool:
    try:
        return (
            os.path.splitext(name)[1].lower() in IMAGE_EXT
            and not os.path.islink(full)
            and os.path.getsize(full) <= 8 << 20
        )
    except OSError:
        return False


def read_shot(record: dict[str, Any], name: str) -> str | None:
    """Read one screenshot under ``build/scratch/<id>`` as a base64 ``data:`` URL.

    Args:
        record: chain record dictionary.
        name: relative image filename inside the scratch directory.

    Returns:
        Base64 data URL string, or ``None`` if missing, unsafe, or over 8 MiB.
    """
    base = shots_dir(record)
    ext = os.path.splitext(name)[1].lower()
    if not base or ext not in IMAGE_EXT:
        return None
    full = os.path.realpath(os.path.join(base, name))
    real_base = os.path.realpath(base)
    if (
        os.path.commonpath((real_base, full)) != real_base
        or not os.path.isfile(full)
        or os.path.getsize(full) > 8 << 20
    ):
        return None
    with open(full, "rb") as handle:
        return f"data:{IMAGE_EXT[ext]};base64," + base64.b64encode(handle.read()).decode()


def repo_dirs(record: dict[str, Any]) -> list[str]:
    """Return deduplicated real repository root paths referenced by ``record``.

    Args:
        record: chain record dictionary.

    Returns:
        List of existing repository directory paths.
    """
    dirs: list[str] = []
    raw_roots = record.get("roots")
    roots: list[object] = cast("list[object]", raw_roots) if isinstance(raw_roots, list) else [record.get("root")]
    for root in roots:
        if not isinstance(root, str):
            continue
        candidate: str | None = root
        if "/wt/" in candidate:
            base, rest = candidate.split("/wt/", 1)
            candidate = os.path.join(base, rest.split("@", 1)[0])
        if not os.path.isdir(candidate):
            fallback = record.get("repo")
            candidate = fallback if isinstance(fallback, str) else None
        if candidate and os.path.isdir(candidate):
            real = os.path.realpath(candidate)
            if real not in dirs:
                dirs.append(real)
    return dirs


def _query_repo_links(path: str, branch: str, deadline: float) -> list[tuple[object, object, object]]:
    """Query GitHub (``gh``) or GitLab (``glab``) for PRs/MRs on ``branch`` before ``deadline``."""
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        return []
    check = subprocess.run(
        ["git", "-C", path, "rev-parse", "--is-inside-work-tree"],
        capture_output=True,
        text=True,
        timeout=min(5, remaining),
    )
    if check.returncode or check.stdout.strip() != "true":
        return []
    remaining = deadline - time.monotonic()
    if remaining <= 0:
        return []
    remote = subprocess.run(
        ["git", "-C", path, "remote", "get-url", "origin"],
        capture_output=True,
        text=True,
        timeout=min(5, remaining),
    ).stdout.strip()
    if not remote or deadline - time.monotonic() <= 0:
        return []
    return _run_forge_list(path, remote, branch, min(25, deadline - time.monotonic()))


def _run_forge_list(path: str, remote: str, branch: str, timeout: float) -> list[tuple[object, object, object]]:
    """Run ``gh pr list`` or ``glab mr list`` and extract ``(url, state, title)`` tuples."""
    if "github.com" in remote:
        out = subprocess.run(
            ["gh", "pr", "list", "--head", branch, "--state", "all", "--json", "url,state,title"],
            cwd=path,
            capture_output=True,
            text=True,
            timeout=timeout,
        ).stdout
        items = cast("list[dict[str, object]]", json.loads(out or "[]"))
        return [(item.get("url"), item.get("state"), item.get("title")) for item in items]
    out = subprocess.run(
        ["glab", "mr", "list", "--source-branch", branch, "--all", "-F", "json"],
        cwd=path,
        capture_output=True,
        text=True,
        timeout=timeout,
    ).stdout
    items = cast("list[dict[str, object]]", json.loads(out or "[]"))
    return [(item.get("web_url"), item.get("state"), item.get("title")) for item in items]


def find_links(record: dict[str, Any]) -> list[dict[str, str]]:
    """Discover GitHub PR or GitLab MR links for ``task/<id>`` across ``record`` repos.

    Args:
        record: chain record dictionary.

    Returns:
        List of ``{repo, url, state, title}`` dictionaries.
    """
    ident = record.get("id")
    links: list[dict[str, str]] = []
    branch = f"task/{ident}"
    deadline = time.monotonic() + 45
    for path in repo_dirs(record):
        if deadline - time.monotonic() <= 0:
            break
        try:
            items = _query_repo_links(path, branch, deadline)
        except (OSError, ValueError, subprocess.SubprocessError, AttributeError):
            continue
        for url, state, title in items:
            if isinstance(url, str) and url.startswith("https://"):
                links.append(
                    {
                        "repo": os.path.basename(path),
                        "url": url,
                        "state": str(state or "").lower(),
                        "title": redact.redact(str(title or ""), limit=120),
                    }
                )
    return links


def report_file(record: dict[str, Any]) -> str | None:
    """Read and redact the chain's report from ``docs/reports`` or ``docs/archive/reports``.

    Args:
        record: chain record dictionary.

    Returns:
        Redacted markdown text (up to 64 KiB), or ``None`` if absent.
    """
    ident = str(record.get("id") or "")
    root = _record_root(record)
    if not root or not snapshot_io.ID.fullmatch(ident):
        return None
    for rel in (
        os.path.join("docs", "reports", ident + ".md"),
        os.path.join("docs", "archive", "reports", ident + ".md"),
    ):
        path = os.path.join(root, rel)
        if snapshot_io.inside(root, path) and os.path.isfile(path):
            try:
                with open(path, encoding="utf-8", errors="replace") as handle:
                    return redact.redact(handle.read(65536), limit=None)
            except OSError:
                return None
    return None


def _parse_review_lines(full: str) -> tuple[str | None, str | None, list[str], list[str]]:
    """Extract ``(verdict, reviewer, verify_checks, reviewer_lines)`` from ``.chain.md``."""
    checks: list[str] = []
    verdict: str | None = None
    reviewer: str | None = None
    out: list[str] = []
    grab = False
    for line in full.splitlines():
        if line.startswith(("Verify PASS:", "Verify FAIL:", "Verify FLAKY:")):
            icon = "\u2705 " if "PASS" in line[:12] else "\u274c "
            checks.append("- " + icon + line.split(":", 1)[1].strip()[:160])
        elif line.startswith("Verdict:") and verdict is None:
            verdict = line[8:].strip()
        elif line.startswith("Reviewer:") and reviewer is None:
            reviewer = line[9:].strip().strip("`").split(" ")[0]
        elif line.strip() in ("Reviewer output:", "Fix round diff stat:"):
            grab = line.strip() == "Reviewer output:"
        elif grab:
            out.append(line)
    return verdict, reviewer, checks, out


def review_text(full: str | None) -> str | None:
    """Format a compact markdown review summary from a ``.chain.md`` document.

    Args:
        full: full redacted contents of ``<id>.chain.md``, or ``None``.

    Returns:
        Formatted markdown summary string, or ``None`` when ``full`` is empty.
    """
    if not full:
        return None
    verdict, reviewer, checks, out = _parse_review_lines(full)
    parts = [f"**Verdict:** {verdict or 'none'} \u00b7 **Reviewer:** {reviewer or 'none'}"]
    if checks:
        parts.append("**Automatic checks (Verify)**\n" + "\n".join(dict.fromkeys(checks)))
    if any(line.strip() for line in out):
        parts.append("**Reviewer report**\n\n" + "\n".join(out).strip())
    return redact.redact("\n\n".join(parts)[:65536], limit=None)


def _strip_title_prefix(line: str, ident: str) -> str:
    heading = line.strip().lstrip("#").strip()
    return re.sub(r"^" + re.escape(ident) + r"\s*[\u2014\u2013:-]+\s*", "", heading)


def _title_from_briefs(briefs: list[str], root: str | None, ident: str) -> str | None:
    for brief in briefs:
        if not brief.endswith(".md") or not snapshot_io.inside(root, brief) or not os.path.isfile(brief):
            continue
        with open(brief, encoding="utf-8", errors="replace") as handle:
            line = _strip_title_prefix(handle.readline(), ident)
        if line:
            return redact.redact(line, limit=110)
    return None


def _title_from_report(root: str, ident: str) -> str | None:
    report = os.path.join(root, "docs", "reports", ident + ".md")
    if snapshot_io.inside(root, report) and os.path.isfile(report):
        with open(report, encoding="utf-8", errors="replace") as handle:
            for line in handle:
                if line.startswith("Changed:"):
                    return redact.redact(line[8:].strip(), limit=110) or None
    return None


def chain_title(record: dict[str, Any]) -> str | None:
    """Resolve a human-readable title for ``record`` from brief, archive, report, or git history.

    Args:
        record: chain record dictionary.

    Returns:
        Redacted title string (up to 110 chars), or ``None`` if unavailable.
    """
    ident = str(record.get("id") or "")
    brief = record.get("brief")
    root = _record_root(record)
    briefs = [brief] if isinstance(brief, str) else []
    if root:
        briefs.append(os.path.join(root, "docs", "archive", "tasks", ident + ".md"))
    try:
        found = _title_from_briefs(briefs, root, ident)
        if found:
            return found
        if root:
            found = _title_from_report(root, ident)
            if found:
                return found
        if root and isinstance(brief, str) and brief.endswith(".md") and snapshot_io.inside(root, brief):
            rel = os.path.relpath(brief, root)
            if not rel.startswith(".."):
                return git_title(root, rel, ident)
    except (OSError, ValueError, TypeError, subprocess.SubprocessError):
        return None
    return None


def _write_title_cache(cache: dict[str, Any]) -> None:
    """Atomically persist the deleted-brief title cache to ``TITLES``."""
    temp_path: str | None = None
    with contextlib.suppress(OSError):
        try:
            with tempfile.NamedTemporaryFile(
                mode="w",
                encoding="utf-8",
                dir=os.path.dirname(snapshot_io.TITLES),
                delete=False,
            ) as handle:
                temp_path = handle.name
                json.dump(cache, handle)
            os.replace(temp_path, snapshot_io.TITLES)
        finally:
            if temp_path and os.path.exists(temp_path):
                os.unlink(temp_path)


def git_title(root: str, rel: str, ident: str) -> str | None:
    """Look up a deleted brief's title in git history, caching results in ``TITLES``.

    Args:
        root: repository root directory.
        rel: repo-relative path to the deleted brief.
        ident: task identifier key in the title cache.

    Returns:
        Cached or freshly extracted title string, or ``None``.
    """
    try:
        with open(snapshot_io.TITLES, encoding="utf-8") as handle:
            raw_cache: object = json.load(handle)
    except (OSError, ValueError):
        raw_cache = {}
    cache: dict[str, Any] = cast("dict[str, Any]", raw_cache) if isinstance(raw_cache, dict) else {}
    if ident in cache:
        cached = cache[ident]
        return cached if isinstance(cached, str) and cached else None
    text = _git_deleted_file(root, rel)
    if text is None:
        return None
    line = _strip_title_prefix((text.splitlines() or [""])[0], ident)
    title = redact.redact(line, limit=110) if line else ""
    cache[ident] = title
    _write_title_cache(cache)
    return title or None


def _next_summary_section(raw: str, current: str | None) -> tuple[str | None, bool]:
    """Track Findings and Reviewer output section transitions inside ``.chain.md``."""
    stripped = raw.strip()
    if stripped == "Findings:":
        return "findings", True
    if stripped == "Reviewer output:":
        return "reviewer", True
    if stripped in (
        "Follow-ups (not blocking):",
        "Fix rounds:",
        "Open BLOCK findings:",
        "Fix round diff stat:",
    ) or raw.startswith("Review levels:"):
        return None, True
    return current, False


def _parse_finding_line(raw: str, section: str) -> dict[str, Any] | None:
    """Parse one finding or ``DESIGN:`` line and redact its message text."""
    line = raw.strip()
    if line.startswith(("- ", "* ")):
        line = line[2:].strip()
    if not line:
        return None
    if line.startswith("DESIGN:"):
        item: dict[str, Any] = {"where": None, "text": line[7:].strip(), "design": True}
    elif section == "reviewer":
        return None
    else:
        match = FINDING.match(line)
        if match:
            item = {"where": match.group("where"), "text": match.group("text"), "design": False}
        else:
            item = {"where": None, "text": line, "design": False}
    item["text"] = redact.redact(str(item["text"]), limit=None)
    return item


def parse_summary(full: str | None) -> tuple[str | None, list[dict[str, Any]]]:
    """Extract ``(verdict, findings)`` from a ``.chain.md`` body.

    ``Findings:`` lines come from the Findings block; ``DESIGN:`` lines also come from
    ``Reviewer output:``. Findings are deduplicated and capped at 50 entries.

    Args:
        full: full redacted text of ``<id>.chain.md``, or ``None``.

    Returns:
        Tuple of ``(verdict_or_None, findings_list)``.
    """
    verdict: str | None = None
    findings: list[dict[str, Any]] = []
    seen: set[tuple[bool, str]] = set()
    section: str | None = None
    for raw in (full or "").splitlines():
        section, switched = _next_summary_section(raw, section)
        if switched:
            continue
        if section is None:
            if verdict is None and raw.startswith("Verdict:"):
                verdict = raw[8:].strip() or None
            continue
        if len(findings) >= 50:
            continue
        item = _parse_finding_line(raw, section)
        if item is None:
            continue
        key = (bool(item["design"]), str(item["text"]))
        if key not in seen:
            seen.add(key)
            findings.append(item)
    return verdict, findings
