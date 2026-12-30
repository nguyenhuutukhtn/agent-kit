"""Full-history privacy and hygiene scanner for rewritten public repositories."""

from __future__ import annotations

import hashlib
import json
import os
import re
import subprocess
import tempfile
from dataclasses import dataclass
from pathlib import Path
from typing import Any, cast

from agentkit.public._git import HEAD_REF, REMOTE, REV_PARSE, branch_ref, run_git
from agentkit.public.config import (
    BUILD_DIR_NAME,
    DEFAULT_BRANCH,
    PUBLIC_SYNC_DIR_NAME,
    TEXT_ENCODING,
    CompiledPattern,
    SyncConfig,
    compile_private_patterns,
    mask_value,
)

DECODE_ERRORS = "replace"

GITLEAKS_SHA256 = "e18325d568268b6efb6cd0cc721f8bea5667f4cd1c8d03618ab61987f41269ad"
_PUBLIC_NAME_PLACEHOLDER = "<PUBLIC_OWNER>"
_HOME_PATH_REGEX = re.compile(
    r"(?<![A-Za-z0-9._$}-])/(?:home|Users)/([A-Za-z0-9._-]+)"
    r"|[A-Za-z][A-Za-z0-9+.-]*://[^\s\"']*/(?:home|Users)/([A-Za-z0-9._-]+)"
)
_EMAIL_REGEX = re.compile(
    r"(?<![A-Za-z0-9._%+-])([A-Za-z0-9._%+-]{2,}@([A-Za-z0-9.-]+\.[A-Za-z]{2,}))(?![A-Za-z0-9._%+-])"
)
_IDENTITY_HEADER_REGEX = re.compile(r"^(author|committer) (.+) <([^>]+)> \d+ [+-]\d{4}$")


class ScanError(RuntimeError):
    """Raised when the scanner cannot complete due to missing tools or internal errors."""


@dataclass(frozen=True)
class Finding:
    """One privacy, secret, identity, path, or git-hygiene violation."""

    kind: str
    location: str
    path: str
    masked: str


@dataclass(frozen=True)
class ScanResult:
    """Aggregated result of scanning a rewritten repository."""

    repo_dir: Path
    objects_scanned: int
    commits_scanned: int
    blobs_scanned: int
    paths_scanned: int
    findings: tuple[Finding, ...]

    @property
    def ok(self) -> bool:
        """Return True when zero findings were reported."""
        return not self.findings


@dataclass(frozen=True)
class ScanOptions:
    """Optional parameters controlling repository scanning."""

    branch: str = DEFAULT_BRANCH
    gitleaks_path: Path | None = None
    source_root: Path | None = None
    allow_clone_refs: bool = False


@dataclass(frozen=True)
class ScanContext:
    """Compiled rules and allowlists shared across public-sync and guard checks."""

    config: SyncConfig
    patterns: tuple[CompiledPattern, ...]
    allowed_home_names: frozenset[str]
    allowed_email_domains: frozenset[str]
    allowed_gitleaks: frozenset[str]
    public_name: str
    public_name_regex: re.Pattern[str] | None
    public_email: str
    allowed_identities: frozenset[tuple[str, str]]
    allowed_text_emails: frozenset[str] = frozenset()


def build_scan_context(config: SyncConfig, allow_identity_emails_in_text: bool = False) -> ScanContext:
    """Compile patterns and allowlists into a shared ``ScanContext``.

    Args:
        config: Loaded ``SyncConfig``.
        allow_identity_emails_in_text: When True (guard mode), emails belonging to
            ``config.identity.commit_identities()`` are permitted in text surfaces.

    Returns:
        Compiled ``ScanContext`` for whole-repo or guard scanning.

    Raises:
        ConfigError: If the compiled private pattern list is empty.
    """
    patterns = compile_private_patterns(config)
    public_name = config.identity.name if config.identity else ""
    allowed_identities: frozenset[tuple[str, str]] = (
        frozenset(config.identity.commit_identities()) if config.identity else frozenset()
    )
    allowed_text_emails: frozenset[str] = (
        frozenset(email.lower() for _, email in allowed_identities) if allow_identity_emails_in_text else frozenset()
    )
    return ScanContext(
        config=config,
        patterns=patterns,
        allowed_home_names=frozenset(name.lower() for name in config.allowed_home_names),
        allowed_email_domains=frozenset(domain.lower() for domain in config.allowed_email_domains),
        allowed_gitleaks=frozenset(config.allowed_gitleaks_secrets),
        public_name=public_name,
        public_name_regex=_compile_public_name_regex(public_name),
        public_email=config.identity.email if config.identity else "",
        allowed_identities=allowed_identities,
        allowed_text_emails=allowed_text_emails,
    )


def _run_git_text(repo_dir: Path, arguments: list[str], check: bool = True) -> subprocess.CompletedProcess[str]:
    """Run a read-only git command inside ``repo_dir`` and raise ``ScanError`` on failure."""
    return run_git(repo_dir, arguments, ScanError, check=check)


def _sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        while True:
            chunk = handle.read(65536)
            if not chunk:
                break
            digest.update(chunk)
    return digest.hexdigest()


def verify_gitleaks_binary(
    candidate: Path,
    expected_sha256: str = GITLEAKS_SHA256,
    missing_hint: str = "(set AGENT_KIT_GITLEAKS or place it at build/public-sync/gitleaks)",
) -> Path:
    """Verify that ``candidate`` is an executable gitleaks binary matching ``expected_sha256``.

    Args:
        candidate: Filesystem path to the gitleaks binary.
        expected_sha256: Expected lowercase 64-character hex SHA-256 digest.
        missing_hint: Guidance appended when the binary is absent or not executable.

    Returns:
        The verified ``candidate`` path.

    Raises:
        ScanError: If ``candidate`` is missing, not executable, or fails the SHA-256 check.
    """
    if not candidate.is_file() or not os.access(candidate, os.X_OK):
        raise ScanError(f"gitleaks v8.24.3 binary missing or not executable: {candidate} {missing_hint}")
    actual_hash = _sha256_file(candidate)
    if actual_hash != expected_sha256.lower():
        raise ScanError(f"gitleaks sha256 mismatch for {candidate}: got {actual_hash}, expected {expected_sha256}")
    return candidate


def find_and_verify_gitleaks(explicit_path: Path | None = None, repo_root: Path | None = None) -> Path:
    """Find ``gitleaks v8.24.3`` and verify its pinned SHA-256 checksum.

    Lookup order: explicit path, ``AGENT_KIT_GITLEAKS``, ``<repo_root>/build/public-sync/gitleaks``,
    ``<cwd>/build/public-sync/gitleaks``, ``<package_root>/build/public-sync/gitleaks``.

    Args:
        explicit_path: Optional CLI override path to the gitleaks binary.
        repo_root: Optional repository root to check for ``build/public-sync/gitleaks``.

    Returns:
        Verified path to the gitleaks binary.

    Raises:
        ScanError: If gitleaks is missing, not executable, or has a mismatched SHA-256.
    """
    candidate = _resolve_gitleaks_candidate(explicit_path, repo_root)
    return verify_gitleaks_binary(candidate)


def _resolve_gitleaks_candidate(explicit_path: Path | None, repo_root: Path | None) -> Path:
    """Resolve the candidate gitleaks binary path in explicit, env, and build-dir lookup order."""
    if explicit_path is not None:
        return explicit_path
    override = os.environ.get("AGENT_KIT_GITLEAKS")
    if override:
        return Path(override)
    search_roots: list[Path] = []
    if repo_root is not None:
        search_roots.append(repo_root)
    search_roots.append(Path.cwd())
    search_roots.append(Path(__file__).resolve().parents[2])
    for root in search_roots:
        candidate = root / BUILD_DIR_NAME / PUBLIC_SYNC_DIR_NAME / "gitleaks"
        if candidate.is_file():
            return candidate
    return Path(BUILD_DIR_NAME) / PUBLIC_SYNC_DIR_NAME / "gitleaks"


def _compile_public_name_regex(public_name: str) -> re.Pattern[str] | None:
    if not public_name:
        return None
    # Require non-identifier boundaries so a longer private token sharing the public name prefix stays detectable.
    return re.compile(rf"(?<![A-Za-z0-9._-]){re.escape(public_name)}(?![A-Za-z0-9._-])")


def _mask_public_name(text: str, public_name_regex: re.Pattern[str] | None) -> str:
    if public_name_regex is None:
        return text
    return public_name_regex.sub(_PUBLIC_NAME_PLACEHOLDER, text)


def _check_head_ref(repo_dir: Path, expected_ref: str, findings: list[Finding]) -> None:
    head_ref = _run_git_text(repo_dir, ["symbolic-ref", "-q", HEAD_REF], check=False)
    if head_ref.returncode != 0 or head_ref.stdout.strip() != expected_ref:
        actual = head_ref.stdout.strip() or "detached-HEAD"
        findings.append(Finding(kind="ref", location=HEAD_REF, path=HEAD_REF, masked=mask_value(actual)))


def _check_refs_and_hygiene(
    repo_dir: Path,
    branch: str,
    findings: list[Finding],
    allow_clone_refs: bool = False,
) -> None:
    """Verify ref, remote, and reflog hygiene (allowing origin tracking refs in clone mode)."""
    expected_ref = branch_ref(branch)
    allowed_refs = {expected_ref}
    if allow_clone_refs:
        allowed_refs.update({f"refs/remotes/origin/{branch}", "refs/remotes/origin/HEAD"})
    refs_output = _run_git_text(repo_dir, ["show-ref"], check=False)
    refs = [line.split(" ", 1)[1] for line in refs_output.stdout.splitlines() if " " in line]
    if expected_ref not in refs:
        findings.append(Finding(kind="ref", location="refs", path=expected_ref, masked="missing-main-ref"))
    _check_head_ref(repo_dir, expected_ref, findings)
    for ref_name in refs:
        if ref_name not in allowed_refs:
            findings.append(Finding(kind="extra-ref", location=ref_name, path=ref_name, masked=mask_value(ref_name)))
    remotes = [line.strip() for line in _run_git_text(repo_dir, [REMOTE]).stdout.splitlines() if line.strip()]
    allowed_remotes: set[str] = {"origin"} if allow_clone_refs else set()
    for remote_name in remotes:
        if remote_name not in allowed_remotes:
            findings.append(
                Finding(kind=REMOTE, location="git-remote", path=remote_name, masked=mask_value(remote_name))
            )
    if not allow_clone_refs:
        logs_dir = repo_dir / ".git" / "logs"
        if logs_dir.exists() and any(logs_dir.rglob("*")):
            findings.append(Finding(kind="reflog", location=".git/logs", path=".git/logs", masked="reflog-present"))


def _record_path(
    all_paths: list[tuple[str, str]],
    seen_paths: set[tuple[str, str]],
    pair: tuple[str, str],
) -> None:
    if pair not in seen_paths:
        seen_paths.add(pair)
        all_paths.append(pair)


def _collect_log_paths(
    repo_dir: Path,
    blob_locations: dict[str, tuple[str, str]],
    all_paths: list[tuple[str, str]],
    seen_paths: set[tuple[str, str]],
) -> None:
    """Walk full commit log with --root to map blob hashes to commits and historical paths."""
    raw_log = _run_git_text(
        repo_dir,
        [
            "-c",
            "core.quotePath=false",
            "log",
            "--all",
            "--root",
            "-m",
            "--raw",
            "--no-abbrev",
            "--no-renames",
            "--format=COMMIT %H",
        ],
        check=False,
    ).stdout
    current_commit = "?"
    for line in raw_log.splitlines():
        if line.startswith("COMMIT "):
            current_commit = line[7:].strip()[:12]
            continue
        if not line.startswith(":"):
            continue
        meta, _, path = line.partition("\t")
        if not path:
            continue
        _record_path(all_paths, seen_paths, (current_commit, path))
        fields = meta.split()
        if len(fields) >= 4 and len(fields[3]) == 40 and set(fields[3]) != {"0"}:
            blob_locations[fields[3]] = (current_commit, path)


def _collect_reachable_and_paths(
    repo_dir: Path,
    branch: str,
) -> tuple[set[str], dict[str, tuple[str, str]], list[tuple[str, str]]]:
    """Collect reachable object hashes, blob locations, and historical file paths."""
    reachable: set[str] = set()
    blob_locations: dict[str, tuple[str, str]] = {}
    all_paths: list[tuple[str, str]] = []
    seen_paths: set[tuple[str, str]] = set()
    expected_ref = branch_ref(branch)
    rev_check = _run_git_text(repo_dir, [REV_PARSE, "--verify", f"{expected_ref}^{{commit}}"], check=False)
    if rev_check.returncode == 0:
        rev_list = _run_git_text(
            repo_dir,
            ["-c", "core.quotePath=false", "rev-list", "--objects", expected_ref],
        ).stdout.splitlines()
        for line in rev_list:
            parts = line.split(" ", 1)
            reachable.add(parts[0])
            if len(parts) == 2 and parts[1]:
                blob_locations.setdefault(parts[0], (expected_ref, parts[1]))
                _record_path(all_paths, seen_paths, (expected_ref, parts[1]))
    _collect_log_paths(repo_dir, blob_locations, all_paths, seen_paths)
    return reachable, blob_locations, all_paths


def _matches_dropped_path(path: str, dropped_paths: tuple[str, ...]) -> bool:
    normalized = path.lstrip("/")
    for entry in dropped_paths:
        clean = entry.rstrip("/")
        if normalized == clean or normalized.startswith(clean + "/"):
            return True
    return False


def _scan_noreply_and_generic(
    text: str,
    location: str,
    path: str,
    context: ScanContext,
    findings: list[Finding],
) -> None:
    """Check text or path against disallowed noreply email and generic home/email patterns."""
    if (
        context.public_email
        and context.public_email.lower() not in context.allowed_text_emails
        and context.public_email.lower() in text.lower()
    ):
        findings.append(
            Finding(kind="noreply-email-leak", location=location, path=path, masked=mask_value(context.public_email))
        )
    _scan_generic_patterns(text, location, path, context, findings)


def _scan_text_patterns(
    text: str,
    location: str,
    path: str,
    context: ScanContext,
    findings: list[Finding],
) -> None:
    """Scan text against private patterns, disallowed noreply email, and generic patterns."""
    sanitized = _mask_public_name(text, context.public_name_regex)
    for compiled in context.patterns:
        match = compiled.regex.search(sanitized)
        if match:
            findings.append(
                Finding(kind=compiled.label, location=location, path=path, masked=mask_value(match.group(0)))
            )
    _scan_noreply_and_generic(text, location, path, context, findings)


def scan_text_lines(
    text: str,
    location: str,
    path: str,
    context: ScanContext,
    findings: list[Finding],
) -> None:
    """Scan text line by line using the shared matcher, recording ``path:line`` per finding.

    Args:
        text: Text content to scan.
        location: Surface or commit short hash label.
        path: File path or surface name prefixed before ``:<line>``.
        context: Shared ``ScanContext`` with compiled patterns and allowlists.
        findings: Mutable list where findings are appended.
    """
    for line_number, line in enumerate(text.splitlines(), start=1):
        _scan_text_patterns(line, location, f"{path}:{line_number}", context, findings)


def _scan_generic_patterns(
    text: str,
    location: str,
    path: str,
    context: ScanContext,
    findings: list[Finding],
) -> None:
    """Flag unallowlisted ``/home/<name>``, ``/Users/<name>``, and email addresses."""
    for match in _HOME_PATH_REGEX.finditer(text):
        username = match.group(1) or match.group(2) or ""
        if username.startswith(".") or username.lower() in context.allowed_home_names:
            continue
        findings.append(
            Finding(kind="generic-home-path", location=location, path=path, masked=mask_value(match.group(0)))
        )
        break
    for match in _EMAIL_REGEX.finditer(text):
        full_email = match.group(1)
        if full_email.lower() in context.allowed_text_emails:
            continue
        domain = match.group(2).lower()
        if domain in context.allowed_email_domains:
            continue
        findings.append(Finding(kind="generic-email", location=location, path=path, masked=mask_value(full_email)))
        break


def scan_commit_object(
    commit_hash: str,
    payload: bytes,
    context: ScanContext,
    findings: list[Finding],
    line_numbered: bool = False,
) -> None:
    """Validate commit author/committer headers and scan message body including trailers.

    Args:
        commit_hash: Full 40-character commit SHA.
        payload: Raw commit object bytes from ``git cat-file``.
        context: Shared ``ScanContext`` with compiled patterns and allowlists.
        findings: Mutable list where findings are appended.
        line_numbered: When True, emit ``<commit message>:<line>`` per matching line.
    """
    decoded = payload.decode(TEXT_ENCODING, errors=DECODE_ERRORS)
    header_block, _, body = decoded.partition("\n\n")
    short_hash = commit_hash[:12]
    for line in header_block.splitlines():
        header_match = _IDENTITY_HEADER_REGEX.match(line)
        if not header_match:
            continue
        role, person_name, person_email = header_match.group(1), header_match.group(2), header_match.group(3)
        _check_commit_identity((short_hash, role), (person_name, person_email), context, findings)
    if line_numbered:
        scan_text_lines(body, short_hash, "<commit message>", context, findings)
    else:
        _scan_text_patterns(body, short_hash, "<commit message>", context, findings)


def _check_commit_identity(
    target: tuple[str, str],
    person: tuple[str, str],
    context: ScanContext,
    findings: list[Finding],
) -> None:
    """Check one commit author or committer identity against allowlists or patterns."""
    short_hash, role = target
    person_name, person_email = person
    masked = f"{mask_value(person_name)} <{mask_value(person_email)}>"
    if context.allowed_identities:
        if person not in context.allowed_identities:
            findings.append(Finding(kind="identity", location=short_hash, path=f"<{role}>", masked=masked))
        return
    # Standalone --patterns mode without identity.json: reject private patterns or disallowed non-noreply emails.
    for compiled in context.patterns:
        if compiled.regex.search(person_name) or compiled.regex.search(person_email):
            findings.append(Finding(kind="identity", location=short_hash, path=f"<{role}>", masked=masked))
            return
    domain = person_email.rsplit("@", 1)[-1].lower() if "@" in person_email else ""
    if domain not in context.allowed_email_domains and domain != "users.noreply.github.com":
        findings.append(Finding(kind="identity", location=short_hash, path=f"<{role}>", masked=masked))


def _scan_tree_entries(
    tree_hash: str,
    payload: bytes,
    context: ScanContext,
    findings: list[Finding],
) -> None:
    """Parse raw git tree entries so even unreachable tree objects cannot hide leaked filenames."""
    position = 0
    total_bytes = len(payload)
    while position < total_bytes:
        space_pos = payload.find(b" ", position)
        null_pos = payload.find(b"\x00", position)
        if space_pos == -1 or null_pos == -1 or null_pos <= space_pos:
            break
        entry_name = payload[space_pos + 1 : null_pos].decode(TEXT_ENCODING, errors=DECODE_ERRORS)
        position = null_pos + 21  # 1 null byte + 20-byte raw SHA-1
        sanitized = _mask_public_name(entry_name, context.public_name_regex)
        for compiled in context.patterns:
            match = compiled.regex.search(sanitized)
            if match:
                findings.append(
                    Finding(
                        kind="tree-path", location=tree_hash[:12], path=entry_name, masked=mask_value(match.group(0))
                    )
                )
                break
        _scan_noreply_and_generic(f"/{entry_name.lstrip('/')}", tree_hash[:12], entry_name, context, findings)


def _scan_single_object(
    header: tuple[str, str],
    payload: bytes,
    blob_locations: dict[str, tuple[str, str]],
    context: ScanContext,
    findings: list[Finding],
) -> tuple[int, int]:
    """Dispatch one git object to its type-specific scanner; returns (commits, blobs) delta."""
    object_hash, object_type = header
    if object_type == "blob":
        location, path = blob_locations.get(object_hash, (object_hash[:12], "<unreachable-blob>"))
        _scan_text_patterns(payload.decode(TEXT_ENCODING, errors=DECODE_ERRORS), location, path, context, findings)
        return 0, 1
    if object_type == "commit":
        scan_commit_object(object_hash, payload, context, findings)
        return 1, 0
    if object_type == "tree":
        _scan_tree_entries(object_hash, payload, context, findings)
    elif object_type == "tag":
        _scan_text_patterns(
            payload.decode(TEXT_ENCODING, errors=DECODE_ERRORS), object_hash[:12], "<tag>", context, findings
        )
    return 0, 0


def _scan_all_objects(
    repo_dir: Path,
    reachable: set[str],
    blob_locations: dict[str, tuple[str, str]],
    context: ScanContext,
    findings: list[Finding],
) -> tuple[int, int, int]:
    """Stream every object in the git object store, including unreachable and binary objects."""
    process = subprocess.Popen(
        ["git", "cat-file", "--batch-all-objects", "--batch"],
        cwd=repo_dir,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    if process.stdout is None or process.stderr is None:
        raise ScanError("failed to open pipe for git cat-file")
    objects_scanned = 0
    commits_scanned = 0
    blobs_scanned = 0
    try:
        while True:
            header_bytes = process.stdout.readline()
            if not header_bytes:
                break
            parts = header_bytes.decode("ascii", errors=DECODE_ERRORS).split()
            if len(parts) < 3:
                continue
            object_hash, object_type, size = parts[0], parts[1], int(parts[2])
            payload = process.stdout.read(size)
            process.stdout.read(1)  # trailing LF delimiter after payload
            objects_scanned += 1
            if object_hash not in reachable:
                findings.append(
                    Finding(
                        kind="unreachable-object",
                        location=object_hash[:12],
                        path="<unreachable>",
                        masked=f"{object_type} ({size}B)",
                    )
                )
            commit_delta, blob_delta = _scan_single_object(
                (object_hash, object_type),
                payload,
                blob_locations,
                context,
                findings,
            )
            commits_scanned += commit_delta
            blobs_scanned += blob_delta
        stderr_text = process.stderr.read().decode(TEXT_ENCODING, errors=DECODE_ERRORS).strip()
        returncode = process.wait()
    finally:
        process.stdout.close()
        process.stderr.close()
    if returncode != 0:
        raise ScanError(f"git cat-file --batch-all-objects failed: {stderr_text}")
    return objects_scanned, commits_scanned, blobs_scanned


def scan_single_path(commit_location: str, path: str, context: ScanContext, findings: list[Finding]) -> None:
    """Check one repository path against dropped paths, private patterns, and generic checks.

    Args:
        commit_location: Surface or commit short hash label.
        path: Repo-relative file path to inspect.
        context: Shared ``ScanContext`` with compiled patterns and allowlists.
        findings: Mutable list where findings are appended.
    """
    if _matches_dropped_path(path, context.config.dropped_paths):
        findings.append(Finding(kind="dropped-path", location=commit_location, path=path, masked=mask_value(path)))
    sanitized = _mask_public_name(path, context.public_name_regex)
    for compiled in context.patterns:
        match = compiled.regex.search(sanitized)
        if match:
            findings.append(
                Finding(kind="path-pattern", location=commit_location, path=path, masked=mask_value(match.group(0)))
            )
            break
    _scan_noreply_and_generic(f"/{path.lstrip('/')}", commit_location, path, context, findings)


def _scan_paths(all_paths: list[tuple[str, str]], context: ScanContext, findings: list[Finding]) -> None:
    """Verify no historical path matches a dropped path, private pattern, noreply email, or generic pattern."""
    for commit_location, path in all_paths:
        scan_single_path(commit_location, path, context, findings)


def parse_gitleaks_report(
    report_path: Path,
    allowed_secrets: frozenset[str],
    findings: list[Finding],
) -> None:
    """Parse gitleaks JSON output and append any finding outside the exact secret allowlist.

    Args:
        report_path: Path to the JSON report emitted by gitleaks.
        allowed_secrets: Exact secret strings allowed to pass without a finding.
        findings: Mutable list where findings are appended.

    Raises:
        ScanError: If ``report_path`` contains invalid JSON.
    """
    if not report_path.is_file():
        return
    raw_text = report_path.read_text(encoding=TEXT_ENCODING).strip()
    if not raw_text:
        return
    try:
        entries: Any = json.loads(raw_text)
    except json.JSONDecodeError as exc:
        raise ScanError(f"invalid gitleaks JSON report: {exc}") from exc
    if not isinstance(entries, list):
        return
    for raw_entry in cast(list[Any], entries):
        if not isinstance(raw_entry, dict):
            continue
        entry = cast(dict[str, Any], raw_entry)
        secret = str(entry.get("Secret", ""))
        if secret in allowed_secrets:
            continue
        commit_hash = str(entry.get("Commit", "?"))[:12]
        file_path = str(entry.get("File", "?"))
        start_line = entry.get("StartLine", 0)
        rule_id = str(entry.get("RuleID", "gitleaks"))
        findings.append(
            Finding(
                kind=f"gitleaks:{rule_id}",
                location=commit_hash,
                path=f"{file_path}:{start_line}",
                masked=mask_value(secret),
            )
        )


def _run_gitleaks(
    repo_dir: Path,
    gitleaks_bin: Path,
    allowed_secrets: frozenset[str],
    findings: list[Finding],
) -> None:
    """Run verified gitleaks over git history and collect disallowed findings."""
    with tempfile.TemporaryDirectory(prefix="agent-public-gitleaks-") as work_dir:
        report_path = Path(work_dir) / "report.json"
        result = subprocess.run(
            [
                str(gitleaks_bin),
                "git",
                str(repo_dir),
                "--log-opts=--all",
                "--report-format",
                "json",
                "--report-path",
                str(report_path),
                "--exit-code",
                "0",
                "--no-banner",
            ],
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            check=False,
        )
        if result.returncode != 0:
            detail = (result.stderr or result.stdout).strip()
            raise ScanError(f"gitleaks failed (exit {result.returncode}): {detail}")
        parse_gitleaks_report(report_path, allowed_secrets, findings)


def scan_public_repo(
    repo_dir: Path,
    config: SyncConfig,
    options: ScanOptions | None = None,
) -> ScanResult:
    """Scan every object, path, commit message, ref, and secret in ``repo_dir``.

    Args:
        repo_dir: Target git repository directory to scan.
        config: Loaded ``SyncConfig`` (full config dir or standalone pattern file).
        options: Optional ``ScanOptions`` overriding branch, gitleaks path, source root,
            or clone-mode ref/remote/reflog handling.

    Returns:
        ``ScanResult`` containing scan counts and all masked findings.

    Raises:
        ScanError: If ``repo_dir`` is not a git repo, gitleaks fails verification, or git fails.
        ConfigError: If the private pattern list is empty.
    """
    opts = options or ScanOptions()
    resolved_repo = repo_dir.resolve()
    if not (resolved_repo / ".git").exists():
        raise ScanError(f"not a git repository: {resolved_repo}")
    context = build_scan_context(config)
    gitleaks_bin = find_and_verify_gitleaks(explicit_path=opts.gitleaks_path, repo_root=opts.source_root)

    findings: list[Finding] = []
    _check_refs_and_hygiene(resolved_repo, opts.branch, findings, allow_clone_refs=opts.allow_clone_refs)
    reachable, blob_locations, all_paths = _collect_reachable_and_paths(resolved_repo, opts.branch)
    _scan_paths(all_paths, context, findings)
    objects_scanned, commits_scanned, blobs_scanned = _scan_all_objects(
        resolved_repo,
        reachable,
        blob_locations,
        context,
        findings,
    )
    _run_gitleaks(resolved_repo, gitleaks_bin, context.allowed_gitleaks, findings)
    return ScanResult(
        repo_dir=resolved_repo,
        objects_scanned=objects_scanned,
        commits_scanned=commits_scanned,
        blobs_scanned=blobs_scanned,
        paths_scanned=len(all_paths),
        findings=tuple(findings),
    )
