"""Tester harness prerequisite smoke check."""
from __future__ import annotations

import os
import re
import shutil
import subprocess

from agentkit.shared import deps
from agentkit.chain.command_parser import (
    _append_unique,
    _extract_acceptance_commands_and_stubs,
    _extract_acceptance_scripts,
    _extract_script_requirements,
)


def _expected_tester_acceptance_scripts(brief_text: str) -> tuple[str, list[str]]:
    """Return (tester_id, candidate_paths) when the brief declares a Tester: header."""
    tester_val = deps.brief.header_segment(brief_text, "Tester")
    if not tester_val:
        return "", []
    cleaned = deps.brief.unwrap_backticks(tester_val).strip()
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
    acc = deps.brief.section_text(brief_text, "Acceptance")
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


__all__ = [
    '_expected_tester_acceptance_scripts',
    '_extract_acceptance_refs',
    '_git_ref_exists',
    '_git_has_origin',
    'tester_smoke',
]
