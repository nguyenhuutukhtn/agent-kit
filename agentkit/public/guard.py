"""Private-data guard checks for staged commits, push ranges, and outward forge text."""

from __future__ import annotations

import os
import subprocess
import tempfile
from dataclasses import dataclass
from datetime import UTC, datetime
from pathlib import Path
from typing import IO

from agentkit.public._git import REV_PARSE, run_git
from agentkit.public.config import TEXT_ENCODING, ConfigError, load_config
from agentkit.public.scanner import (
    DECODE_ERRORS,
    GITLEAKS_SHA256,
    Finding,
    ScanContext,
    ScanError,
    build_scan_context,
    parse_gitleaks_report,
    scan_commit_object,
    scan_single_path,
    scan_text_lines,
    verify_gitleaks_binary,
)

GUARD_DIR_ENV = "AGENT_KIT_PUBLIC_GUARD_DIR"
ALLOW_PRIVATE_ENV = "AGENT_KIT_ALLOW_PRIVATE"
GITLEAKS_ENV = "AGENT_KIT_GITLEAKS"
OVERRIDES_LOG_NAME = "overrides.log"
PRE_PUSH_SURFACE = "pre-push"
PRIVATE_PATH_PLACEHOLDER = "<private-path>"
_PATH_FINDING_KINDS = frozenset({"path-pattern", "dropped-path", "tree-path"})
_PATH_TEXT_KINDS = frozenset({"generic-home-path", "generic-email", "noreply-email-leak"})
ZERO_SHA = "0" * 40
_GIT_BIN = "git"
_GITLEAKS_NAME = "gitleaks"
_GITLINK_MODE = "160000"


@dataclass(frozen=True)
class GuardResult:
    """Outcome of one public-guard check across a surface."""

    surface: str
    findings: tuple[Finding, ...]
    overridden: bool = False
    override_reason: str = ""

    @property
    def ok(self) -> bool:
        """Return True when zero findings remain un-overridden."""
        return not self.findings or self.overridden


def resolve_guard_dir(explicit_dir: Path | None = None) -> Path:
    """Resolve the external private-guard config directory without cwd or repo fallbacks.

    Lookup order: ``explicit_dir``, ``AGENT_KIT_PUBLIC_GUARD_DIR``,
    ``~/.config/agent-kit/public-guard``.

    Args:
        explicit_dir: Optional CLI-supplied config directory path.

    Returns:
        Expanded path to the guard configuration directory.
    """
    if explicit_dir is not None:
        return explicit_dir.expanduser()
    env_override = os.environ.get(GUARD_DIR_ENV, "").strip()
    if env_override:
        return Path(env_override).expanduser()
    return Path.home() / ".config" / "agent-kit" / "public-guard"


def load_guard_context(guard_dir: Path) -> ScanContext:
    """Load and validate the strict private-guard scanner context.

    Guard mode requires an existing config directory with ``identity.json`` providing a
    non-empty ``allowed_identities`` list and a non-empty compiled pattern list.

    Args:
        guard_dir: Explicit private-guard config directory path.

    Returns:
        Compiled ``ScanContext`` configured for guard mode.

    Raises:
        ConfigError: If the directory, ``identity.json``, ``allowed_identities``, or patterns are missing.
    """
    if not guard_dir.is_dir():
        raise ConfigError(f"public-guard config directory missing: {guard_dir}")
    config = load_config(guard_dir)
    if config.identity is None or not config.identity.allowed_identities:
        raise ConfigError(f"public-guard requires identity.json with non-empty allowed_identities in {guard_dir}")
    return build_scan_context(config, allow_identity_emails_in_text=True)


def find_guard_gitleaks(guard_dir: Path) -> Path:
    """Locate and strictly verify the pinned gitleaks binary for guard mode.

    Lookup order: ``AGENT_KIT_GITLEAKS``, else ``<guard_dir>/gitleaks`` (no ``build/`` or cwd
    fallback).

    Args:
        guard_dir: Resolved private-guard config directory.

    Returns:
        Verified path to the executable gitleaks binary.

    Raises:
        ScanError: If the binary is absent, not executable, or fails SHA-256 verification.
    """
    env_binary = os.environ.get(GITLEAKS_ENV, "").strip()
    candidate = Path(env_binary).expanduser() if env_binary else guard_dir / _GITLEAKS_NAME
    hint = f"(install gitleaks v8.24.3 at {guard_dir / _GITLEAKS_NAME} or set {GITLEAKS_ENV})"
    return verify_gitleaks_binary(candidate, expected_sha256=GITLEAKS_SHA256, missing_hint=hint)


def _require_git_repo(repo_dir: Path) -> Path:
    resolved = repo_dir.resolve()
    probe = run_git(resolved, [REV_PARSE, "--git-dir"], ScanError, check=False)
    if probe.returncode != 0:
        raise ScanError(f"not a git repository: {resolved}")
    return resolved


def _parse_raw_z_entries(raw_output: bytes) -> list[tuple[str, str]]:
    """Parse ``git diff --raw -z --no-renames`` output into ``(blob_sha, path)`` pairs."""
    tokens = raw_output.split(b"\x00")
    entries: list[tuple[str, str]] = []
    position = 0
    total = len(tokens)
    while position + 1 < total:
        header = tokens[position]
        if not header:
            position += 1
            continue
        if not header.startswith(b":"):
            position += 1
            continue
        path_bytes = tokens[position + 1]
        position += 2
        fields = header[1:].decode("ascii", errors=DECODE_ERRORS).split()
        if len(fields) < 5:
            continue
        new_mode, new_sha, status = fields[1], fields[3], fields[4]
        if status.startswith("D") or new_sha == ZERO_SHA or new_mode == _GITLINK_MODE:
            continue
        path = path_bytes.decode(TEXT_ENCODING, errors=DECODE_ERRORS)
        if path:
            entries.append((new_sha, path))
    return entries


def _read_cat_file_entry(stdout: IO[bytes], requested_hash: str) -> bytes | None:
    """Read one header + payload response from ``git cat-file --batch`` stdout."""
    header_line = stdout.readline().decode("ascii", errors=DECODE_ERRORS).strip()
    if not header_line:
        return None
    parts = header_line.split()
    if len(parts) < 3 or parts[1] == "missing":
        raise ScanError(f"missing git object: {requested_hash}")
    size = int(parts[2])
    payload = stdout.read(size)
    stdout.read(1)  # trailing LF delimiter after payload
    if len(payload) != size:
        raise ScanError(f"truncated git object: {requested_hash}")
    return payload


def _stream_cat_file_batch(
    stdin: IO[bytes],
    stdout: IO[bytes],
    unique_hashes: list[str],
) -> dict[str, bytes]:
    """Interleave one hash write and response read per object to avoid pipe buffer deadlocks."""
    objects: dict[str, bytes] = {}
    for requested_hash in unique_hashes:
        try:
            stdin.write(f"{requested_hash}\n".encode("ascii"))
            stdin.flush()
        except BrokenPipeError:
            break
        payload = _read_cat_file_entry(stdout, requested_hash)
        if payload is None:
            break
        objects[requested_hash] = payload
    return objects


def _batch_read_objects(repo_dir: Path, object_hashes: list[str]) -> dict[str, bytes]:
    """Read multiple git object payloads in a single ``git cat-file --batch`` invocation."""
    unique_hashes = list(dict.fromkeys(object_hashes))
    if not unique_hashes:
        return {}
    process = subprocess.Popen(
        [_GIT_BIN, "cat-file", "--batch"],
        cwd=repo_dir,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    if process.stdin is None or process.stdout is None or process.stderr is None:
        raise ScanError("failed to open pipe for git cat-file --batch")
    try:
        objects = _stream_cat_file_batch(process.stdin, process.stdout, unique_hashes)
        process.stdin.close()
        stderr_text = process.stderr.read().decode(TEXT_ENCODING, errors=DECODE_ERRORS).strip()
        returncode = process.wait()
    finally:
        for pipe in (process.stdin, process.stdout, process.stderr):
            if not pipe.closed:
                pipe.close()
        if process.poll() is None:
            process.wait()
    if returncode != 0:
        raise ScanError(f"git cat-file --batch failed: {stderr_text}")
    if len(objects) != len(unique_hashes):
        raise ScanError("git cat-file --batch ended before returning all requested objects")
    return objects


def _is_private_path(path: str, context: ScanContext) -> bool:
    """Return True when ``path`` matches dropped-path, private-pattern, or generic path checks."""
    probe: list[Finding] = []
    scan_single_path("path", path, context, probe)
    return bool(probe)


def _redact_gitleaks_findings(raw_findings: list[Finding], context: ScanContext) -> list[Finding]:
    """Route gitleaks ``File`` values through private/dropped-path redaction."""
    sanitized: list[Finding] = []
    for item in raw_findings:
        file_path, sep, line_part = item.path.rpartition(":")
        if sep and line_part.isdigit():
            safe_file = PRIVATE_PATH_PLACEHOLDER if _is_private_path(file_path, context) else file_path
            safe_path = f"{safe_file}:{line_part}"
        else:
            safe_path = PRIVATE_PATH_PLACEHOLDER if _is_private_path(item.path, context) else item.path
        sanitized.append(Finding(kind=item.kind, location=item.location, path=safe_path, masked=item.masked))
    return sanitized


def _run_gitleaks_command(
    command: list[str],
    allowed_secrets: frozenset[str],
    findings: list[Finding],
    stdin_bytes: bytes | None = None,
) -> None:
    """Execute one gitleaks invocation and append disallowed findings from its JSON report."""
    with tempfile.TemporaryDirectory(prefix="agent-public-guard-gitleaks-") as work_dir:
        report_path = Path(work_dir) / "report.json"
        full_command = [
            *command,
            "--report-format",
            "json",
            "--report-path",
            str(report_path),
            "--exit-code",
            "0",
            "--no-banner",
        ]
        result = subprocess.run(
            full_command,
            input=stdin_bytes,
            capture_output=True,
            check=False,
        )
        if result.returncode != 0:
            detail = (result.stderr or result.stdout).decode(TEXT_ENCODING, errors=DECODE_ERRORS).strip()
            raise ScanError(f"gitleaks failed (exit {result.returncode}): {detail}")
        parse_gitleaks_report(report_path, allowed_secrets, findings)


def scan_staged(repo_dir: Path, guard_dir: Path) -> GuardResult:
    """Scan all staged paths, staged blob contents, and staged gitleaks findings.

    Args:
        repo_dir: Git repository (or worktree) directory.
        guard_dir: Explicit private-guard config directory.

    Returns:
        ``GuardResult`` with all staged findings.

    Raises:
        ConfigError: If guard configuration is missing or invalid.
        ScanError: If ``repo_dir`` is not a git repo, gitleaks fails, or git fails.
    """
    resolved_repo = _require_git_repo(repo_dir)
    context = load_guard_context(guard_dir)
    gitleaks_bin = find_guard_gitleaks(guard_dir)

    raw_result = subprocess.run(
        [_GIT_BIN, "-c", "core.quotePath=false", "diff", "--cached", "--raw", "--no-abbrev", "--no-renames", "-z"],
        cwd=resolved_repo,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        check=False,
    )
    if raw_result.returncode != 0:
        detail = raw_result.stderr.decode(TEXT_ENCODING, errors=DECODE_ERRORS).strip()
        raise ScanError(f"git diff --cached failed: {detail}")

    entries = _parse_raw_z_entries(raw_result.stdout)
    findings: list[Finding] = []
    blobs = _batch_read_objects(resolved_repo, [blob_sha for blob_sha, _ in entries])
    for blob_sha, path in entries:
        path_findings: list[Finding] = []
        scan_single_path("staged", path, context, path_findings)
        display_path = PRIVATE_PATH_PLACEHOLDER if path_findings else path
        for item in path_findings:
            findings.append(
                Finding(kind=item.kind, location=item.location, path=PRIVATE_PATH_PLACEHOLDER, masked=item.masked)
            )
        text = blobs[blob_sha].decode(TEXT_ENCODING, errors=DECODE_ERRORS)
        scan_text_lines(text, "staged", display_path, context, findings)

    raw_gitleaks: list[Finding] = []
    _run_gitleaks_command(
        [str(gitleaks_bin), _GIT_BIN, "--staged", str(resolved_repo)],
        context.allowed_gitleaks,
        raw_gitleaks,
    )
    findings.extend(_redact_gitleaks_findings(raw_gitleaks, context))
    return GuardResult(surface="staged", findings=tuple(findings))


def _collect_range_commits(
    repo_dir: Path,
    rev_specs: list[tuple[list[str], str]],
) -> tuple[list[str], list[str]]:
    """Expand revision specs into deduplicated commit SHAs and active gitleaks ``--log-opts``."""
    commits: list[str] = []
    seen_commits: set[str] = set()
    active_log_opts: list[str] = []
    for rev_args, log_opts in rev_specs:
        rev_list = run_git(repo_dir, ["rev-list", *rev_args], ScanError).stdout.splitlines()
        range_commits = [sha.strip() for sha in rev_list if sha.strip()]
        if not range_commits:
            continue
        active_log_opts.append(log_opts)
        for commit_sha in range_commits:
            if commit_sha not in seen_commits:
                seen_commits.add(commit_sha)
                commits.append(commit_sha)
    return commits, active_log_opts


def _collect_commit_blobs(repo_dir: Path, commits: list[str]) -> list[tuple[str, str, str]]:
    """Collect deduplicated ``(commit_sha, blob_sha, path)`` entries changed across ``commits``."""
    blob_entries: list[tuple[str, str, str]] = []
    seen_blob_entries: set[tuple[str, str, str]] = set()
    for commit_sha in commits:
        diff_proc = subprocess.run(
            [
                _GIT_BIN,
                "-c",
                "core.quotePath=false",
                "diff-tree",
                "--root",
                "-m",
                "--no-commit-id",
                "-r",
                "--raw",
                "--no-abbrev",
                "--no-renames",
                "-z",
                commit_sha,
            ],
            cwd=repo_dir,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            check=False,
        )
        if diff_proc.returncode != 0:
            detail = diff_proc.stderr.decode(TEXT_ENCODING, errors=DECODE_ERRORS).strip()
            raise ScanError(f"git diff-tree failed for {commit_sha[:12]}: {detail}")
        for blob_sha, path in _parse_raw_z_entries(diff_proc.stdout):
            triple = (commit_sha, blob_sha, path)
            if triple not in seen_blob_entries:
                seen_blob_entries.add(triple)
                blob_entries.append(triple)
    return blob_entries


def _scan_commits_in_specs(
    repo_dir: Path,
    context: ScanContext,
    gitleaks_bin: Path,
    rev_specs: list[tuple[list[str], str]],
) -> list[Finding]:
    """Scan every commit (identity, message, paths, blobs, and gitleaks) across ``rev_specs``."""
    commits, active_log_opts = _collect_range_commits(repo_dir, rev_specs)
    if not commits:
        return []

    findings: list[Finding] = []
    commit_objects = _batch_read_objects(repo_dir, commits)
    for commit_sha in commits:
        scan_commit_object(commit_sha, commit_objects[commit_sha], context, findings, line_numbered=True)

    blob_entries = _collect_commit_blobs(repo_dir, commits)
    blobs = _batch_read_objects(repo_dir, [blob_sha for _, blob_sha, _ in blob_entries])
    for commit_sha, blob_sha, path in blob_entries:
        short_hash = commit_sha[:12]
        path_findings: list[Finding] = []
        scan_single_path(short_hash, path, context, path_findings)
        display_path = PRIVATE_PATH_PLACEHOLDER if path_findings else path
        for item in path_findings:
            findings.append(
                Finding(kind=item.kind, location=item.location, path=PRIVATE_PATH_PLACEHOLDER, masked=item.masked)
            )
        text = blobs[blob_sha].decode(TEXT_ENCODING, errors=DECODE_ERRORS)
        scan_text_lines(text, short_hash, display_path, context, findings)

    for log_opts in active_log_opts:
        raw_gitleaks: list[Finding] = []
        _run_gitleaks_command(
            [str(gitleaks_bin), _GIT_BIN, str(repo_dir), f"--log-opts={log_opts}"],
            context.allowed_gitleaks,
            raw_gitleaks,
        )
        findings.extend(_redact_gitleaks_findings(raw_gitleaks, context))
    return findings


def _normalize_range_spec(range_spec: str) -> tuple[list[str], str]:
    """Normalize a ``--range`` argument into ``(rev_list_args, gitleaks_log_opts)``."""
    cleaned = range_spec.strip()
    if not cleaned:
        raise ScanError("commit range cannot be empty")
    if ".." in cleaned:
        left, right = cleaned.split("..", 1)
        if left == ZERO_SHA and right:
            return [right], right
    return [cleaned], cleaned


def scan_commit_range(repo_dir: Path, guard_dir: Path, range_spec: str) -> GuardResult:
    """Scan every commit in ``range_spec`` (identities, messages, paths, blobs, gitleaks).

    Args:
        repo_dir: Git repository (or worktree) directory.
        guard_dir: Explicit private-guard config directory.
        range_spec: Git revision range such as ``<a>..<b>`` or a single tip ref.

    Returns:
        ``GuardResult`` with all range findings.

    Raises:
        ConfigError: If guard configuration is missing or invalid.
        ScanError: If ``repo_dir`` is not a git repo, gitleaks fails, or git fails.
    """
    resolved_repo = _require_git_repo(repo_dir)
    context = load_guard_context(guard_dir)
    gitleaks_bin = find_guard_gitleaks(guard_dir)
    rev_spec = _normalize_range_spec(range_spec)
    findings = _scan_commits_in_specs(resolved_repo, context, gitleaks_bin, [rev_spec])
    return GuardResult(surface=f"range:{range_spec}", findings=tuple(findings))


def _pre_push_specs(repo_dir: Path, stdin_text: str) -> list[tuple[list[str], str]]:
    """Convert git ``pre-push`` stdin lines into commit range specs."""
    specs: list[tuple[list[str], str]] = []
    for raw_line in stdin_text.splitlines():
        parts = raw_line.split()
        if len(parts) < 4:
            continue
        local_sha, remote_sha = parts[1], parts[3]
        if local_sha == ZERO_SHA:
            continue  # remote ref deletion: nothing pushed
        # Exclude commits already reachable from any remote tracking ref when pushing a new branch
        # (zero remote SHA) or when the advertised remote SHA is absent locally; reuse the identical
        # revision spec for gitleaks --log-opts so object and secret scans cover the same commits.
        if remote_sha == ZERO_SHA:
            specs.append(([local_sha, "--not", "--remotes"], f"{local_sha} --not --remotes"))
            continue
        if local_sha == remote_sha:
            continue
        has_remote = run_git(repo_dir, ["cat-file", "-e", f"{remote_sha}^{{commit}}"], ScanError, check=False)
        if has_remote.returncode == 0:
            range_text = f"{remote_sha}..{local_sha}"
            specs.append(([range_text], range_text))
        else:
            specs.append(([local_sha, "--not", "--remotes"], f"{local_sha} --not --remotes"))
    return specs


def scan_pre_push(repo_dir: Path, guard_dir: Path, stdin_text: str) -> GuardResult:
    """Scan all commits pushed according to git's ``pre-push`` stdin contract.

    Args:
        repo_dir: Git repository (or worktree) directory.
        guard_dir: Explicit private-guard config directory.
        stdin_text: Raw stdin supplied by git to the ``pre-push`` hook.

    Returns:
        ``GuardResult`` aggregating findings across all pushed refs.

    Raises:
        ConfigError: If guard configuration is missing or invalid.
        ScanError: If ``repo_dir`` is not a git repo, gitleaks fails, or git fails.
    """
    resolved_repo = _require_git_repo(repo_dir)
    context = load_guard_context(guard_dir)
    gitleaks_bin = find_guard_gitleaks(guard_dir)
    specs = _pre_push_specs(resolved_repo, stdin_text)
    if not specs:
        return GuardResult(surface=PRE_PUSH_SURFACE, findings=())
    findings = _scan_commits_in_specs(resolved_repo, context, gitleaks_bin, specs)
    return GuardResult(surface=PRE_PUSH_SURFACE, findings=tuple(findings))


def scan_text_surfaces(
    surfaces: list[tuple[str, str]],
    guard_dir: Path,
    surface_label: str = "text",
) -> GuardResult:
    """Scan one or more outward text blobs (PR body/title, review, comment, issue).

    Args:
        surfaces: Ordered list of ``(surface_name, text_content)`` pairs to scan together.
        guard_dir: Explicit private-guard config directory.
        surface_label: Aggregate surface name recorded in the result and any override log.

    Returns:
        ``GuardResult`` combining findings across every supplied text surface.

    Raises:
        ConfigError: If guard configuration is missing or invalid.
        ScanError: If gitleaks is missing, fails verification, or errors on stdin.
    """
    context = load_guard_context(guard_dir)
    gitleaks_bin = find_guard_gitleaks(guard_dir)
    findings: list[Finding] = []
    for name, text in surfaces:
        scan_text_lines(text, name, name, context, findings)
        raw_gitleaks: list[Finding] = []
        _run_gitleaks_command(
            [str(gitleaks_bin), "stdin"],
            context.allowed_gitleaks,
            raw_gitleaks,
            stdin_bytes=text.encode(TEXT_ENCODING),
        )
        for item in raw_gitleaks:
            line_part = item.path.rsplit(":", 1)[-1] if ":" in item.path else "0"
            display_path = f"{name}:{line_part}" if line_part.isdigit() and int(line_part) > 0 else name
            findings.append(Finding(kind=item.kind, location=name, path=display_path, masked=item.masked))
    return GuardResult(surface=surface_label, findings=tuple(findings))


def _append_override_log(guard_dir: Path, surface: str, reason: str, finding_count: int) -> None:
    """Append one override entry to ``<guard_dir>/overrides.log`` without following symlinks."""
    log_path = guard_dir / OVERRIDES_LOG_NAME
    timestamp = datetime.now(UTC).strftime("%Y-%m-%dT%H:%M:%SZ")
    clean_surface = " ".join(surface.split())
    clean_reason = " ".join(reason.split())
    entry = f"{timestamp}\t{clean_surface}\t{clean_reason}\tfindings={finding_count}\n"
    flags = os.O_WRONLY | os.O_CREAT | os.O_APPEND | getattr(os, "O_NOFOLLOW", 0)
    try:
        descriptor = os.open(log_path, flags, 0o600)
        with os.fdopen(descriptor, "a", encoding=TEXT_ENCODING) as handle:
            handle.write(entry)
    except OSError as exc:
        raise ScanError(f"cannot write override log {log_path}: {exc}") from exc


def apply_override(result: GuardResult, guard_dir: Path) -> GuardResult:
    """Honor a one-shot ``AGENT_KIT_ALLOW_PRIVATE`` override and record it to ``overrides.log``.

    Args:
        result: Completed ``GuardResult`` from a guard scan.
        guard_dir: Guard config directory where ``overrides.log`` lives.

    Returns:
        Updated ``GuardResult`` marked overridden when findings exist and a reason is set.

    Raises:
        ScanError: If writing to ``overrides.log`` fails.
    """
    if not result.findings:
        return result
    reason = os.environ.get(ALLOW_PRIVATE_ENV, "").strip()
    if not reason:
        return result
    _append_override_log(guard_dir, result.surface, reason, len(result.findings))
    return GuardResult(
        surface=result.surface,
        findings=result.findings,
        overridden=True,
        override_reason=reason,
    )


def _safe_finding_path(finding: Finding) -> str:
    """Replace path-level findings with a placeholder so private filenames are never printed."""
    if finding.kind in _PATH_FINDING_KINDS:
        return PRIVATE_PATH_PLACEHOLDER
    if finding.kind in _PATH_TEXT_KINDS and ":" not in finding.path:
        return PRIVATE_PATH_PLACEHOLDER
    return finding.path


def format_guard_findings(result: GuardResult) -> list[str]:
    """Format guard findings using only file:line or surface and pattern label (never values).

    Args:
        result: ``GuardResult`` whose findings should be rendered for stderr.

    Returns:
        List of sanitized output lines containing no matched text or masked value prefixes.
    """
    lines: list[str] = []
    include_commit = result.surface == PRE_PUSH_SURFACE or result.surface.startswith("range:")
    for finding in result.findings:
        safe_path = _safe_finding_path(finding)
        if include_commit:
            lines.append(f"{finding.location} {safe_path} {finding.kind}")
        else:
            lines.append(f"{safe_path} {finding.kind}")
    return lines
