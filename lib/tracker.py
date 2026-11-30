#!/usr/bin/env python3
"""Sync completed bug tasks back to the configured issue tracker (Meegle)."""

from __future__ import annotations

import os
import re
import stat
import subprocess
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import config  # noqa: E402
from bugbrief import (  # noqa: E402
    BugBriefError,
    mask_error_line,
    mask_text,
    resolve_work_item,
    run_meegle,
)

USAGE = (
    "usage: tracker.py done --id ID --root ROOT [--brief PATH | --brief-stdin] [--base BRANCH]"
)
TASK_ID_RE = re.compile(r"^[A-Za-z0-9._-]+$")
CHAIN_FOOTER_HEADERS = {"Findings:", "Reviewer output:", "Fix round diff stat:"}


class UsageError(Exception):
    pass


class TrackerError(Exception):
    pass


def parse_header(text: str) -> dict[str, str]:
    """Parse Key: value segments from the brief header (before the first ## heading)."""
    found: dict[str, str] = {}
    for line in text.splitlines():
        if line.startswith("## "):
            break
        if line.startswith("<!--"):
            continue
        for segment in line.rstrip("\r\n").split(" · "):
            if ": " not in segment:
                continue
            key, value = segment.split(": ", 1)
            key = key.strip()
            if key not in found:
                value = value.strip()
                if len(value) >= 2 and value.startswith("`") and value.endswith("`"):
                    value = value[1:-1]
                found[key] = value
    return found


def normalize_base(raw: str) -> str:
    base = re.sub(r"(?<!/)@[^@/]+$", "", raw.strip())
    if base.startswith("origin/"):
        base = base[len("origin/") :]
    return base


def extract_section(text: str, heading: str) -> str:
    """Return the trimmed body of a top-level `## <heading>` section."""
    target = re.compile(rf"^## {re.escape(heading)}[ \t\r]*$")
    in_fence = False
    collecting = False
    lines: list[str] = []
    for line in text.splitlines():
        if line.startswith("```"):
            in_fence = not in_fence
            if collecting:
                lines.append(line)
            continue
        if not in_fence:
            if collecting:
                if line.startswith("## "):
                    break
                lines.append(line)
                continue
            if target.match(line):
                collecting = True
                continue
        elif collecting:
            lines.append(line)
    return "\n".join(lines).strip()


def open_regular_readonly(path: str) -> int | None:
    """Open a regular file without following symlinks; return None if absent."""
    flags = os.O_RDONLY | getattr(os, "O_NONBLOCK", 0) | getattr(os, "O_NOFOLLOW", 0)
    try:
        fd = os.open(path, flags)
    except FileNotFoundError:
        return None
    except OSError as exc:
        raise TrackerError(f"cannot read {path}: {exc.strerror or exc}") from exc
    meta = os.fstat(fd)
    if not stat.S_ISREG(meta.st_mode):
        os.close(fd)
        raise TrackerError(f"refused non-regular file: {path}")
    return fd


def _check_logs_dir(root: str) -> str:
    build_dir = os.path.join(root, "build")
    logs_dir = os.path.join(build_dir, "logs")
    for candidate in (build_dir, logs_dir):
        if os.path.islink(candidate):
            raise TrackerError(f"refused symlinked log directory: {candidate}")
    return logs_dir


def read_last_verify_passes(root: str, task_id: str) -> list[str]:
    """Return passing Verify commands (PASS and FLAKY) from the last Verify block."""
    try:
        logs_dir = _check_logs_dir(root)
    except TrackerError:
        return []
    chain_path = os.path.join(logs_dir, f"{task_id}.chain.md")
    try:
        fd = open_regular_readonly(chain_path)
    except TrackerError:
        return []
    if fd is None:
        return []
    try:
        with os.fdopen(fd, encoding="utf-8", errors="replace") as handle:
            content = handle.read()
    except OSError:
        return []

    blocks: list[list[tuple[str, str]]] = []
    current: list[tuple[str, str]] = []
    seen_cmds: set[str] = set()
    in_flaky_tail = False
    flaky_tail_lines = 0

    def close_block() -> None:
        nonlocal current, seen_cmds, in_flaky_tail, flaky_tail_lines
        if current:
            blocks.append(current)
            current = []
            seen_cmds = set()
        in_flaky_tail = False
        flaky_tail_lines = 0

    # agent-chain writes the footer (Findings, Reviewer output, fix diff stat) after every
    # Verify block, including after reviewer replacements, so the first footer header ends the log.
    for raw_line in content.splitlines():
        line = raw_line.rstrip("\r\n")
        if line in CHAIN_FOOTER_HEADERS:
            break
        if line.startswith("Verify PASS:"):
            cmd = line[len("Verify PASS:") :].strip()
            if in_flaky_tail and cmd and cmd in seen_cmds:
                close_block()
            current.append(("PASS", cmd))
            if cmd:
                seen_cmds.add(cmd)
            in_flaky_tail = False
            flaky_tail_lines = 0
        elif line.startswith("Verify FLAKY:"):
            cmd = line[len("Verify FLAKY:") :].strip()
            if in_flaky_tail and cmd and cmd in seen_cmds:
                close_block()
            current.append(("FLAKY", cmd))
            if cmd:
                seen_cmds.add(cmd)
            in_flaky_tail = True
            flaky_tail_lines = 0
        elif line.startswith("Verify FAIL:"):
            cmd = line[len("Verify FAIL:") :].strip()
            if in_flaky_tail and cmd and cmd in seen_cmds:
                close_block()
            current.append(("FAIL", cmd))
            close_block()
        elif in_flaky_tail:
            # agent-chain writes at most 20 failure-tail lines after Verify FLAKY;
            # an explicit Replacement: line or >20 lines marks a round boundary.
            flaky_tail_lines += 1
            if line.startswith("Replacement:") or flaky_tail_lines > 20:
                close_block()
        else:
            close_block()
    close_block()
    if not blocks:
        return []
    return [cmd for kind, cmd in blocks[-1] if kind in ("PASS", "FLAKY") and cmd]


def read_posted_actions(root: str, task_id: str) -> set[str]:
    logs_dir = _check_logs_dir(root)
    state_path = os.path.join(logs_dir, f"{task_id}.tracker")
    fd = open_regular_readonly(state_path)
    if fd is None:
        return set()
    with os.fdopen(fd, encoding="utf-8", errors="replace") as handle:
        return {line.strip() for line in handle if line.strip()}


def record_posted_action(root: str, task_id: str, action: str) -> None:
    logs_dir = _check_logs_dir(root)
    os.makedirs(logs_dir, exist_ok=True)
    state_path = os.path.join(logs_dir, f"{task_id}.tracker")
    flags = os.O_WRONLY | os.O_CREAT | os.O_APPEND | getattr(os, "O_NOFOLLOW", 0)
    try:
        fd = os.open(state_path, flags, 0o644)
    except OSError as exc:
        raise TrackerError(f"cannot write {state_path}: {exc.strerror or exc}") from exc
    meta = os.fstat(fd)
    if not stat.S_ISREG(meta.st_mode):
        os.close(fd)
        raise TrackerError(f"refused non-regular file: {state_path}")
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        handle.write(f"{action}\n")


def _labeled_section(label: str, body: str) -> str:
    if not body:
        return f"**{label}:** (not specified)"
    if "\n" in body and body.lstrip().startswith(("- ", "* ", "+ ", "1.", "```")):
        return f"**{label}:**\n{body}"
    return f"**{label}:** {body}"


def build_comment(
    brief_text: str,
    base_branch: str,
    deploy_env: str,
    verify_passes: list[str],
) -> str:
    """Render the QC-facing Markdown comment with all text masked."""
    env_clean = mask_text(deploy_env.strip())
    base_clean = mask_text(base_branch.strip() or "main")
    if env_clean:
        header = f"**Fixed on {env_clean}**"
    else:
        header = f"**Fixed on {base_clean} (not deployed yet)**"

    cause_body = mask_text(extract_section(brief_text, "Cause")).strip()
    fix_body = mask_text(extract_section(brief_text, "Fix")).strip()
    evidence_body = mask_text(extract_section(brief_text, "Evidence")).strip()
    retest_body = mask_text(extract_section(brief_text, "Retest")).strip()

    evidence_lines = ["**Evidence:**"]
    if evidence_body:
        evidence_lines.append(evidence_body)
    if verify_passes:
        for cmd in verify_passes:
            evidence_lines.append(f"- passed: {mask_text(cmd)}")
    else:
        evidence_lines.append("- automated checks: not recorded")

    retest_block = (
        f"**Please retest:**\n{retest_body}"
        if retest_body
        else "**Please retest:**\n(not specified)"
    )

    return "\n\n".join(
        [
            header,
            _labeled_section("Root cause", cause_body),
            _labeled_section("Solution", fix_body),
            "\n".join(evidence_lines),
            retest_block,
        ]
    )


def load_config(root: str) -> dict:
    config_path = os.path.join(root, ".agent-kit.toml")
    mode = (
        "workspace"
        if os.path.isfile(config_path) and config.workspace_header(config_path)
        else "repo"
    )
    return config.load(root, mode)


def run_deploy_check(cmd: str, root: str) -> int:
    proc = subprocess.run(
        ["bash", "-c", cmd],
        cwd=root,
        capture_output=True,
        text=True,
        errors="replace",
    )
    return proc.returncode


def run_done(task_id: str, root: str, brief_text: str, base_override: str = "") -> int:
    cfg = load_config(root)
    if cfg.get("tracker.kind") != "meegle":
        return 0

    header = parse_header(brief_text)
    bug_url = header.get("Bug", "").strip()
    if not bug_url:
        return 0

    deploy_check = str(cfg.get("tracker.deploy_check") or "").strip()
    if deploy_check:
        rc = run_deploy_check(deploy_check, root)
        if rc != 0:
            print(
                f"agent-task: tracker: deploy check failed (exit {rc}); not reporting fix; rerun: agent-task report {task_id}",
                file=sys.stderr,
            )
            return 0

    base_branch = (
        base_override.strip()
        or normalize_base(header.get("Base", ""))
        or str(cfg.get("repo.base_branch") or "main")
    )
    post = bool(cfg.get("tracker.post"))
    retest_transition = str(cfg.get("tracker.retest_transition") or "").strip()
    deploy_env = str(cfg.get("tracker.deploy_env") or "").strip()

    if not post:
        project_key, work_item_id = resolve_work_item(bug_url, root)
        verify_passes = read_last_verify_passes(root, task_id)
        comment = build_comment(brief_text, base_branch, deploy_env, verify_passes)
        print(f"tracker (dry-run): comment on {work_item_id}:")
        print(comment)
        if retest_transition:
            print(f"tracker (dry-run): transition-state {retest_transition}")
        else:
            print("agent-task: tracker: no retest_transition set; comment only")
        return 0

    recorded = read_posted_actions(root, task_id)
    comment_action = "done comment"
    transition_action = f"done transition {retest_transition}" if retest_transition else ""
    need_comment = comment_action not in recorded
    need_transition = bool(transition_action) and transition_action not in recorded

    if not need_comment and not need_transition:
        print(f"agent-task: tracker: already posted {comment_action}")
        if transition_action:
            print(f"agent-task: tracker: already posted {transition_action}")
        else:
            print("agent-task: tracker: no retest_transition set; comment only")
        return 0

    project_key, work_item_id = resolve_work_item(bug_url, root)

    if need_comment:
        verify_passes = read_last_verify_passes(root, task_id)
        comment = build_comment(brief_text, base_branch, deploy_env, verify_passes)
        run_meegle(
            [
                "comment",
                "add",
                "--project-key",
                project_key,
                "--work-item-id",
                work_item_id,
                "--content",
                comment,
            ],
            cwd=root,
        )
        record_posted_action(root, task_id, comment_action)
    else:
        print(f"agent-task: tracker: already posted {comment_action}")

    if not retest_transition:
        print("agent-task: tracker: no retest_transition set; comment only")
    elif need_transition:
        run_meegle(
            [
                "workflow",
                "transition-state",
                "--project-key",
                project_key,
                "--work-item-id",
                work_item_id,
                "--transition-id",
                retest_transition,
            ],
            cwd=root,
        )
        record_posted_action(root, task_id, transition_action)
    else:
        print(f"agent-task: tracker: already posted {transition_action}")

    return 0


def parse_args(argv: list[str]) -> dict:
    if not argv or argv[0] != "done":
        raise UsageError(USAGE)
    opts = {
        "id": "",
        "root": "",
        "brief": "",
        "brief_stdin": False,
        "base": "",
    }
    idx = 1
    while idx < len(argv):
        item = argv[idx]
        if item == "--brief-stdin":
            opts["brief_stdin"] = True
            idx += 1
            continue
        if item in ("--id", "--root", "--brief", "--base"):
            if idx + 1 >= len(argv):
                raise UsageError(USAGE)
            opts[item[2:]] = argv[idx + 1]
            idx += 2
            continue
        raise UsageError(USAGE)
    if not opts["id"] or not opts["root"]:
        raise UsageError(USAGE)
    if not TASK_ID_RE.fullmatch(opts["id"]):
        raise UsageError(f"bad ID: {opts['id']}")
    if bool(opts["brief"]) == opts["brief_stdin"]:
        raise UsageError(USAGE)
    return opts


def main(argv: list[str] | None = None) -> int:
    try:
        opts = parse_args(sys.argv[1:] if argv is None else argv)
    except UsageError as exc:
        print(str(exc), file=sys.stderr)
        return 2

    try:
        if opts["brief_stdin"]:
            brief_text = sys.stdin.buffer.read().decode("utf-8", errors="replace")
        else:
            fd = open_regular_readonly(opts["brief"])
            if fd is None:
                brief_text = ""
            else:
                with os.fdopen(fd, encoding="utf-8", errors="replace") as handle:
                    brief_text = handle.read()
        return run_done(
            task_id=opts["id"],
            root=opts["root"],
            brief_text=brief_text,
            base_override=opts["base"],
        )
    except Exception as exc:
        msg = str(exc)
        if msg.startswith("agent-task: "):
            msg = msg[len("agent-task: ") :]
        print(f"agent-task: tracker: {mask_error_line(msg) or 'error'}", file=sys.stderr)
        return 0


if __name__ == "__main__":
    raise SystemExit(main())
