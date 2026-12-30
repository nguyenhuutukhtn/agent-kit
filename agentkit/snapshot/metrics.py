"""Timing, cost, bug tracker, routing, weekly stats, activity and event feed calculations."""

from __future__ import annotations

import datetime
import os
import re
from typing import Any
from urllib.parse import urlsplit

import agentkit.snapshot.io as snapshot_io
from agentkit.snapshot.compat import redact

VENDOR = {
    "codex": "OpenAI",
    "agy": "Google",
    "deepcode": "DeepSeek",
    "deepseek": "DeepSeek",
    "opencode": "DeepSeek",
    "claude": "Anthropic",
    "qwen": "Alibaba",
}
_TRACKER_DOMAINS = ("meegle.com", "feishu.cn", "larksuite.com", "feishu.com")


def minutes(start: object, end: object) -> float | None:
    """Return elapsed minutes between ISO timestamps ``start`` and ``end``, or ``None``.

    Args:
        start: starting ISO timestamp string.
        end: ending ISO timestamp string.

    Returns:
        Elapsed minutes rounded to 1 decimal place, or ``None`` if invalid or negative.
    """
    first, second = snapshot_io.timestamp(start), snapshot_io.timestamp(end)
    if first.year < 2000 or second.year < 2000 or second < first:
        return None
    return round((second - first).total_seconds() / 60, 1)


def chain_timing(record: dict[str, Any]) -> dict[str, Any] | None:
    """Compute per-phase duration breakdown for ``record``, or ``None`` when incomplete.

    Args:
        record: chain record dictionary.

    Returns:
        ``{"steps": [...], "total": float}`` or ``None`` if durations are unreliable.
    """
    ident = str(record.get("id") or "")
    coder = snapshot_io.run_record(ident)
    review = snapshot_io.run_record(ident + "-review")
    fix = snapshot_io.run_record(ident + "-fix")
    raw_steps: list[tuple[str, float | None]] = []
    if coder:
        raw_steps.append(("Code", minutes(coder.get("started"), coder.get("ended"))))
    if coder and review:
        raw_steps.append(("Verify", minutes(coder.get("ended"), review.get("started"))))
    if review:
        raw_steps.append(("Review", minutes(review.get("started"), review.get("ended"))))
    if fix:
        raw_steps.append(("Fix", minutes(fix.get("started"), fix.get("ended"))))
    end = snapshot_io.chain_end(record) if record.get("state") != "running" else snapshot_io.NOW.isoformat()
    total = minutes(record.get("started"), end)
    steps: list[dict[str, Any]] = [
        {"name": name, "minutes": elapsed} for name, elapsed in raw_steps if elapsed is not None
    ]
    spent = sum(float(step["minutes"]) for step in steps)
    if not steps or not total or steps[0]["name"] != "Code" or steps[0]["minutes"] < 1:
        return None
    if spent > total * 1.05 or spent < total * 0.5:
        return None
    if not any(step["name"] == "Verify" for step in steps) and total - spent >= 0.5:
        steps.insert(1, {"name": "Verify", "minutes": round(total - spent, 1)})
    return {"steps": steps, "total": total}


def chain_cost(record: dict[str, Any]) -> str | None:
    """Extract the latest redacted cost cell for ``record`` from ``<pm_dir>/token_log.md``.

    Args:
        record: chain record dictionary.

    Returns:
        Redacted cost summary string (up to 140 chars), or ``None`` if absent.
    """
    ident = str(record.get("id") or "")
    root = record.get("logs_root") or record.get("repo") or record.get("root")
    if not isinstance(root, str):
        return None
    pm_dir, bases = snapshot_io.pm_paths(root)
    path = os.path.join(pm_dir, "token_log.md")
    if not snapshot_io.contained(bases, path):
        return None
    try:
        with open(path, encoding="utf-8", errors="replace") as handle:
            rows = [line for line in handle if line.startswith("|") and f"| {ident} |" in line]
    except OSError:
        return None
    if not rows:
        return None
    cells = [cell.strip() for cell in rows[-1].strip().strip("|").split("|")]
    if len(cells) < 4:
        return None
    text = re.sub(r"\s*\([^)]*\)", "", cells[3])
    return redact.redact(text, limit=140) or None


def _extract_tracker_url(text: str) -> str | None:
    for match in re.finditer(r"https://[^\s<>]+", text):
        candidate = match.group(0).rstrip(">).,")
        try:
            host = (urlsplit(candidate).hostname or "").lower()
        except ValueError:
            continue
        if any(host == domain or host.endswith("." + domain) for domain in _TRACKER_DOMAINS):
            return candidate
    return None


def chain_bug(record: dict[str, Any], brief: str | None) -> dict[str, Any] | None:
    """Extract Meegle/Feishu bug ticket metadata and QC-posted status for ``record``.

    Args:
        record: chain record dictionary.
        brief: brief markdown contents, or ``None``.

    Returns:
        ``{"id", "url", "qc_posted"}`` dictionary, or ``None`` if no tracker link/ID found.
    """
    ident = str(record.get("id") or "")
    text = brief or ""
    url = _extract_tracker_url(text)
    ticket_match = re.search(r"(?:Meegle|meegle)[ #:]*([0-9]{6,})", text) or (
        re.search(r"/([0-9]{6,})", url) if url else None
    )
    if not ticket_match and not url:
        return None
    root = record.get("logs_root") or record.get("repo") or record.get("root")
    posted = False
    path = os.path.join(root, "build", "logs", ident + ".tracker") if isinstance(root, str) else None
    if path and snapshot_io.inside(root, path):
        try:
            with open(path, encoding="utf-8") as handle:
                posted = any("done comment" in line for line in handle)
        except OSError:
            posted = False
    return {
        "id": ticket_match.group(1) if ticket_match else None,
        "url": url.rstrip(">).,") if url else None,
        "qc_posted": posted,
    }


def week_stats(chains: list[dict[str, Any]]) -> dict[str, Any]:
    """Compute shipped count, first-pass percentage and average duration across ``chains``.

    Args:
        chains: list of recent chain record dictionaries.

    Returns:
        Dictionary with ``shipped``, ``first_pass``, and ``avg_minutes``.
    """
    done = [
        chain for chain in chains if isinstance(chain.get("state"), str) and str(chain["state"]).startswith("READY")
    ]
    first = [chain for chain in done if "fix round" not in str(chain["state"])]
    totals = [
        elapsed
        for elapsed in (minutes(chain.get("started"), snapshot_io.chain_end(chain)) for chain in done)
        if elapsed
    ]
    return {
        "shipped": len(done),
        "first_pass": round(100 * len(first) / len(done)) if done else None,
        "avg_minutes": round(sum(totals) / len(totals)) if totals else None,
    }


def vendor(agent: str | None, model: object) -> str:
    """Return display vendor name for ``(agent, model)``.

    Args:
        agent: agent launcher name (e.g. ``"codex"``, ``"agy"``).
        model: optional model identifier string.

    Returns:
        Vendor display string (e.g. ``"OpenAI"``, ``"Anthropic"``).
    """
    if isinstance(model, str) and model.startswith("claude"):
        return "Anthropic"
    return VENDOR.get(agent or "", agent or "")


def chain_route(record: dict[str, Any], brief: str | None, full: str | None) -> dict[str, Any] | None:
    """Parse coder/reviewer routing metadata from brief headers and ``.chain.md`` log.

    Args:
        record: chain record dictionary (retained for API compatibility).
        brief: brief markdown contents, or ``None``.
        full: ``.chain.md`` contents, or ``None``.

    Returns:
        Route metadata dictionary, or ``None`` if no coder line was found.
    """
    _ = record
    head: dict[str, str] = {}
    for line in (brief or "").splitlines()[:12]:
        for part in line.split("\u00b7"):
            if ":" in part:
                key, value = part.split(":", 1)
                head[key.strip().lower()] = value.strip()

    def _who(label: str) -> tuple[str | None, str | None]:
        match = re.search(r"^" + label + r": `agent-(\w+) \S+(?:.*?--model (\S+))?", full or "", re.M)
        return (match.group(1), match.group(2)) if match else (None, None)

    coder_agent, coder_model = _who("Coder")
    reviewer_agent, reviewer_model = _who("Reviewer")
    if not coder_agent:
        return None
    return {
        "size": head.get("size"),
        "lane": head.get("lane"),
        "coder": coder_model or coder_agent,
        "coder_vendor": vendor(coder_agent, coder_model),
        "reviewer": (reviewer_model or reviewer_agent) if reviewer_agent else None,
        "reviewer_vendor": vendor(reviewer_agent, reviewer_model) if reviewer_agent else None,
    }


def _run_feed_events(runs: list[dict[str, Any]]) -> list[tuple[object, str, str, str, str | None]]:
    """Build start/finish feed tuples from worker run records."""
    events: list[tuple[object, str, str, str, str | None]] = []
    for run in runs:
        ident = run.get("id") or ""
        if (
            snapshot_io.is_subagent(run)
            or not isinstance(ident, str)
            or run.get("agent") not in VENDOR
            or "smoke" in ident
        ):
            continue
        role = "review" if ident.endswith("-review") else "fix" if ident.endswith("-fix") else "code"
        base = re.sub(r"-(review|fix)$", "", ident)
        who = vendor(str(run.get("agent")), run.get("model"))
        name = {"code": "Developer", "review": "Reviewer", "fix": "Developer"}[role]
        verb = {"code": "started coding", "review": "started reviewing", "fix": "started a fix round on"}[role]
        repo = snapshot_io.repo_name(run.get("cwd"))
        events.append((run.get("started"), role, f"{name} ({who}) {verb} {base}", base, repo))
        status = str(run.get("status") or "")
        if run.get("ended"):
            ok = status in ("exit 0", "done")
            summary = f"{name} finished {base}" if ok else f"{name} stopped on {base} ({status[:40]})"
            events.append((run.get("ended"), "ok" if ok else "warn", summary, base, repo))
    return events


def feed(runs: list[dict[str, Any]], chains: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """Build the 20 most recent redacted activity feed events across ``runs`` and ``chains``.

    Args:
        runs: list of recent run records.
        chains: list of recent chain records.

    Returns:
        Reverse-chronological list of up to 20 event dictionaries.
    """
    events = _run_feed_events(runs)
    for chain in chains:
        state = str(chain.get("state") or "")
        ident = str(chain.get("id") or "")
        repo = snapshot_io.repo_name(chain.get("root"))
        if state.startswith("READY"):
            events.append(
                (
                    snapshot_io.chain_end(chain),
                    "ready",
                    f"{ident} passed all checks \u2192 ready for human merge",
                    ident,
                    repo,
                )
            )
        elif state.startswith("NEEDS-PM"):
            events.append(
                (
                    snapshot_io.chain_end(chain),
                    "pm",
                    f"{ident} needs a PM decision: {state[9:].strip()[:50]}",
                    ident,
                    repo,
                )
            )
    filtered = [event for event in events if snapshot_io.timestamp(event[0]).year > 2000]
    filtered.sort(key=lambda event: snapshot_io.timestamp(event[0]), reverse=True)
    return [
        {
            "at": snapshot_io.timestamp(when).isoformat(),
            "kind": kind,
            "text": redact.redact(text, limit=140),
            "id": ident,
            "repo": repo,
        }
        for when, kind, text, ident, repo in filtered[:20]
    ]


def activity(runs: list[dict[str, Any]]) -> list[int]:
    """Count runs started in the last 30 days grouped by local hour-of-day (0-23).

    Args:
        runs: list of run records.

    Returns:
        24-element list of integer run counts per local hour.
    """
    hours = [0] * 24
    cutoff = snapshot_io.NOW - datetime.timedelta(days=30)
    for run in runs:
        stamp = snapshot_io.timestamp(run.get("started"))
        if stamp >= cutoff:
            hours[stamp.astimezone().hour] += 1
    return hours
