"""Unit and integration tests for ``agentkit.public`` private-data guard and hooks."""

from __future__ import annotations

import hashlib
import json
import os
import subprocess
from pathlib import Path

import pytest

from agentkit.gate import report as gate_report
from agentkit.public import config as public_config
from agentkit.public import guard as public_guard
from agentkit.public.guard_cli import CHECK_COMMAND
from agentkit.public.guard_cli import main as guard_cli_main
from agentkit.public.hooks import CHAINED_SUFFIX, HOOK_MARKER, install_guard_hooks, resolve_hooks_dir
from agentkit.public.scanner import ScanError

REPO_ROOT = Path(__file__).resolve().parents[3]
PR_BODY_SURFACE = "pr-body"
TEXT_FLAG = "--text"
SURFACE_FLAG = "--surface"
PUBLIC_NAME = "public.handle"
PUBLIC_EMAIL = "12345+pubhandle@" + "users.noreply.github.com"
EXTRA_PUBLIC_NAME = "Public Bot"
EXTRA_PUBLIC_EMAIL = "bot@" + "public-project.dev"
PRIVATE_NAME = "Private Person"
PRIVATE_EMAIL = "person@" + "acme-corp.internal"
PRIVATE_WORD = "ac" + "me-corp"
PRIVATE_PREFIX = PRIVATE_WORD[:4]
ALLOWED_SECRET = "FAKE_ALLOWED_TOKEN_0001"
BLOCKED_SECRET = "FAKE_BLOCKED_TOKEN_9999"


def _make_fake_gitleaks(directory: Path) -> tuple[Path, str]:
    script = directory / "fake-gitleaks"
    script.write_text(
        "#!/usr/bin/env python3\n"
        "import json, pathlib, subprocess, sys\n"
        "args = sys.argv[1:]\n"
        "report_path = None\n"
        "for i, token in enumerate(args):\n"
        "    if token == '--report-path' and i + 1 < len(args):\n"
        "        report_path = pathlib.Path(args[i + 1])\n"
        "findings = []\n"
        "def scan_blob(text, file_label, commit_label='staged'):\n"
        "    for line_no, line in enumerate(text.splitlines(), start=1):\n"
        f"        for marker in ({ALLOWED_SECRET!r}, {BLOCKED_SECRET!r}):\n"
        "            if marker in line:\n"
        "                findings.append({'RuleID': 'generic-api-key', 'File': file_label, "
        "'StartLine': line_no, 'Commit': commit_label, 'Secret': marker})\n"
        "def scan_diff(diff_text, default_file, commit_label='staged'):\n"
        "    current_file = default_file\n"
        "    line_no = 0\n"
        "    for raw_line in diff_text.splitlines():\n"
        "        if raw_line.startswith('+++ b/'):\n"
        "            current_file = raw_line[6:]\n"
        "            line_no = 0\n"
        "            continue\n"
        "        if raw_line.startswith('+') and not raw_line.startswith('+++'):\n"
        "            line_no += 1\n"
        f"            for marker in ({ALLOWED_SECRET!r}, {BLOCKED_SECRET!r}):\n"
        "                if marker in raw_line:\n"
        "                    findings.append({'RuleID': 'generic-api-key', 'File': current_file, "
        "'StartLine': line_no, 'Commit': commit_label, 'Secret': marker})\n"
        "if args and args[0] == 'stdin':\n"
        "    scan_blob(sys.stdin.read(), 'stdin', 'stdin')\n"
        "elif len(args) >= 3 and args[0] == 'git' and args[1] == '--staged':\n"
        "    repo = args[2]\n"
        "    diff = subprocess.check_output(['git', '-C', repo, 'diff', '--cached', '-U0'], text=True)\n"
        "    scan_diff(diff, 'staged-file.txt', 'staged')\n"
        "elif len(args) >= 2 and args[0] == 'git':\n"
        "    repo = args[1]\n"
        "    log_opts = [a.split('=', 1)[1] for a in args if a.startswith('--log-opts=')]\n"
        "    rev_args = log_opts[0].split() if log_opts else ['--all']\n"
        "    log_text = subprocess.check_output(['git', '-C', repo, 'log', '-p', *rev_args], text=True)\n"
        "    scan_diff(log_text, 'range-file.txt', 'deadbeef1234')\n"
        "if report_path is not None:\n"
        "    report_path.write_text(json.dumps(findings), encoding='utf-8')\n",
        encoding=public_config.TEXT_ENCODING,
    )
    script.chmod(0o755)
    digest = hashlib.sha256(script.read_bytes()).hexdigest()
    return script, digest


def _configure_fake_gitleaks(work_dir: Path, monkeypatch: pytest.MonkeyPatch) -> tuple[Path, str]:
    binary, digest = _make_fake_gitleaks(work_dir)
    monkeypatch.setenv(public_guard.GITLEAKS_ENV, str(binary))
    monkeypatch.setattr(public_guard, "GITLEAKS_SHA256", digest)
    return binary, digest


def _real_gitleaks_bin() -> Path:
    candidates: list[Path] = []
    env_bin = os.environ.get(public_guard.GITLEAKS_ENV, "").strip()
    if env_bin:
        candidates.append(Path(env_bin).expanduser())
    candidates.append(REPO_ROOT / public_config.BUILD_DIR_NAME / public_config.PUBLIC_SYNC_DIR_NAME / "gitleaks")
    candidates.append(Path.home() / ".config" / "agent-kit" / "public-guard" / "gitleaks")
    common_dir = subprocess.run(
        ["git", "rev-parse", "--git-common-dir"],
        cwd=REPO_ROOT,
        capture_output=True,
        text=True,
        check=False,
    ).stdout.strip()
    if common_dir:
        common_path = Path(common_dir)
        if not common_path.is_absolute():
            common_path = (REPO_ROOT / common_path).resolve()
        candidates.append(
            common_path.parent / public_config.BUILD_DIR_NAME / public_config.PUBLIC_SYNC_DIR_NAME / "gitleaks"
        )
    for candidate in candidates:
        if candidate.is_file() and os.access(candidate, os.X_OK):
            return candidate
    pytest.skip("gitleaks v8.24.3 unavailable (set AGENT_KIT_GITLEAKS or place it at build/public-sync/gitleaks)")


def _write_guard_config(
    config_dir: Path,
    extra_identities: bool = True,
    allowed_identities: list[dict[str, str]] | None = None,
) -> Path:
    config_dir.mkdir(parents=True, exist_ok=True)
    if allowed_identities is not None:
        allowed_list = allowed_identities
    else:
        allowed_list = [{public_config.NAME_FIELD: PUBLIC_NAME, public_config.EMAIL_FIELD: PUBLIC_EMAIL}]
        if extra_identities:
            allowed_list.append(
                {public_config.NAME_FIELD: EXTRA_PUBLIC_NAME, public_config.EMAIL_FIELD: EXTRA_PUBLIC_EMAIL}
            )
    identity_payload = {
        public_config.NAME_FIELD: PUBLIC_NAME,
        public_config.EMAIL_FIELD: PUBLIC_EMAIL,
        "allowed_identities": allowed_list,
        "non_private_mailmap_emails": [],
        "allowed_home_names": ["user"],
        "allowed_email_domains": ["example.com", "anthropic.com"],
        "allowed_gitleaks_secrets": [ALLOWED_SECRET],
    }
    (config_dir / public_config.IDENTITY_FILENAME).write_text(
        json.dumps(identity_payload), encoding=public_config.TEXT_ENCODING
    )
    (config_dir / public_config.MAILMAP_FILENAME).write_text(
        f"{PUBLIC_NAME} <{PUBLIC_EMAIL}> {PRIVATE_NAME} <{PRIVATE_EMAIL}>\n",
        encoding=public_config.TEXT_ENCODING,
    )
    (config_dir / public_config.REPLACEMENTS_FILENAME).write_text(
        f"regex:(?i){PRIVATE_WORD}==>client-a\n",
        encoding=public_config.TEXT_ENCODING,
    )
    (config_dir / public_config.DROPPED_PATHS_FILENAME).write_text("private/\n", encoding=public_config.TEXT_ENCODING)
    return config_dir


def _run_git(repo_dir: Path, *arguments: str, author: tuple[str, str] | None = None) -> str:
    name, email = author or (PUBLIC_NAME, PUBLIC_EMAIL)
    env = {
        **os.environ,
        "GIT_AUTHOR_NAME": name,
        "GIT_AUTHOR_EMAIL": email,
        "GIT_COMMITTER_NAME": name,
        "GIT_COMMITTER_EMAIL": email,
    }
    return subprocess.check_output(["git", *arguments], cwd=repo_dir, env=env, stdin=subprocess.DEVNULL, text=True)


def _stage_paths(repo_dir: Path, *paths: str) -> None:
    _run_git(repo_dir, "add", *paths)


def _commit_files(repo_dir: Path, paths: tuple[str, ...], message: str, author: tuple[str, str] | None = None) -> str:
    _stage_paths(repo_dir, *paths)
    _run_git(repo_dir, "-c", "commit.gpgsign=false", "commit", "-qm", message, author=author)
    return _run_git(repo_dir, "rev-parse", "HEAD").strip()


def _make_repo(work_dir: Path, name: str = "repo") -> Path:
    repo = work_dir / name
    repo.mkdir(parents=True, exist_ok=True)
    _run_git(repo, "init", "-q", "-b", public_config.DEFAULT_BRANCH)
    (repo / "README.md").write_text("clean start\n", encoding=public_config.TEXT_ENCODING)
    _commit_files(repo, ("README.md",), "initial")
    return repo


def test_resolve_guard_dir_and_strict_config_loading(work_dir: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.delenv(public_guard.GUARD_DIR_ENV, raising=False)
    monkeypatch.setenv("HOME", str(work_dir))
    assert public_guard.resolve_guard_dir() == work_dir / ".config" / "agent-kit" / "public-guard"

    override_dir = work_dir / "custom-guard"
    monkeypatch.setenv(public_guard.GUARD_DIR_ENV, str(override_dir))
    assert public_guard.resolve_guard_dir() == override_dir
    assert public_guard.resolve_guard_dir(work_dir / "explicit") == work_dir / "explicit"

    with pytest.raises(public_config.ConfigError, match="config directory missing"):
        public_guard.load_guard_context(override_dir)

    # Empty allowed_identities must fail closed (no fallback to commit_identities).
    empty_allowed_dir = _write_guard_config(work_dir / "empty-allowed-config", allowed_identities=[])
    with pytest.raises(public_config.ConfigError, match="allowed_identities"):
        public_guard.load_guard_context(empty_allowed_dir)
    clean_file = work_dir / "clean.txt"
    clean_file.write_text("clean\n", encoding=public_config.TEXT_ENCODING)
    assert guard_cli_main([CHECK_COMMAND, TEXT_FLAG, str(clean_file), "--config", str(empty_allowed_dir)]) == 1

    # Valid identity.json with non-empty allowed_identities succeeds.
    guard_dir = _write_guard_config(work_dir / public_config.CONFIG_DIR_NAME, extra_identities=False)
    context = public_guard.load_guard_context(guard_dir)
    assert (PUBLIC_NAME, PUBLIC_EMAIL) in context.allowed_identities
    assert PUBLIC_EMAIL.lower() in context.allowed_text_emails

    # Missing identity.json is a strict guard failure (no fallback).
    (guard_dir / public_config.IDENTITY_FILENAME).unlink()
    with pytest.raises(public_config.ConfigError, match="cannot read identity file"):
        public_guard.load_guard_context(guard_dir)


def test_find_guard_gitleaks_strict_pin_and_no_build_fallback(work_dir: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    guard_dir = _write_guard_config(work_dir / public_config.CONFIG_DIR_NAME)
    assert not hasattr(public_guard, "GITLEAKS_SHA256_ENV")
    # A binary in cwd/build/public-sync/gitleaks must never be picked up by guard mode.
    fake_bin, fake_sha = _make_fake_gitleaks(work_dir)
    build_copy = work_dir / "build" / "public-sync" / "gitleaks"
    build_copy.parent.mkdir(parents=True)
    build_copy.write_bytes(fake_bin.read_bytes())
    build_copy.chmod(0o755)
    monkeypatch.chdir(work_dir)
    monkeypatch.delenv(public_guard.GITLEAKS_ENV, raising=False)
    with pytest.raises(ScanError, match="gitleaks"):
        public_guard.find_guard_gitleaks(guard_dir)

    # Setting AGENT_KIT_GITLEAKS to an unpinned binary fails closed even if AGENT_KIT_GITLEAKS_SHA256 is set.
    monkeypatch.setenv(public_guard.GITLEAKS_ENV, str(fake_bin))
    monkeypatch.setenv("AGENT_KIT_GITLEAKS_SHA256", fake_sha)
    with pytest.raises(ScanError, match="sha256 mismatch"):
        public_guard.find_guard_gitleaks(guard_dir)

    # Matching pinned SHA-256 succeeds.
    monkeypatch.setattr(public_guard, "GITLEAKS_SHA256", fake_sha)
    assert public_guard.find_guard_gitleaks(guard_dir) == fake_bin


def test_scan_staged_blocks_patterns_home_paths_secrets_and_redacts_private_filenames(
    work_dir: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _configure_fake_gitleaks(work_dir, monkeypatch)
    guard_dir = _write_guard_config(work_dir / public_config.CONFIG_DIR_NAME)
    repo = _make_repo(work_dir)

    # Allowed identity emails (both primary and extra) and allowlisted gitleaks token pass.
    (repo / "clean.md").write_text(
        f"Author: {PUBLIC_EMAIL}\nBot: {EXTRA_PUBLIC_EMAIL}\nToken: {ALLOWED_SECRET}\n",
        encoding=public_config.TEXT_ENCODING,
    )
    _stage_paths(repo, "clean.md")
    clean_result = public_guard.scan_staged(repo, guard_dir)
    assert clean_result.ok, clean_result.findings

    # Plant private pattern on line 2, home path on line 3, disallowed secret on line 4, dropped + private paths.
    bad_home = "/home" + "/secretosuser/work"
    (repo / "notes.txt").write_text(
        f"line one\nclient is {PRIVATE_WORD}\npath {bad_home}\nsecret {BLOCKED_SECRET}\n",
        encoding=public_config.TEXT_ENCODING,
    )
    private_filename = f"{PRIVATE_WORD}-secret.txt"
    (repo / private_filename).write_text(
        f"body {PRIVATE_WORD}\nsecret {BLOCKED_SECRET}\n", encoding=public_config.TEXT_ENCODING
    )
    (repo / "private").mkdir()
    (repo / "private" / "internal.txt").write_text(f"benign\n{BLOCKED_SECRET}\n", encoding=public_config.TEXT_ENCODING)
    _stage_paths(repo, "notes.txt", private_filename, "private/internal.txt")
    blocked = public_guard.scan_staged(repo, guard_dir)
    assert not blocked.ok
    formatted = "\n".join(public_guard.format_guard_findings(blocked))
    assert "notes.txt:2 private-pattern" in formatted
    assert "notes.txt:3 generic-home-path" in formatted
    assert "notes.txt:4 gitleaks:generic-api-key" in formatted
    assert "<private-path>:2 gitleaks:generic-api-key" in formatted
    assert "<private-path> dropped-path" in formatted
    assert "<private-path> path-pattern" in formatted
    assert "<private-path>:1 private-pattern" in formatted
    assert "private/internal.txt" not in formatted
    assert PRIVATE_WORD not in formatted
    assert PRIVATE_PREFIX not in formatted
    assert "secretosuser" not in formatted
    assert BLOCKED_SECRET not in formatted


def test_batch_read_objects_handles_over_2000_objects(work_dir: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    _configure_fake_gitleaks(work_dir, monkeypatch)
    guard_dir = _write_guard_config(work_dir / public_config.CONFIG_DIR_NAME)
    repo = work_dir / "many-objects-repo"
    repo.mkdir()
    _run_git(repo, "init", "-q", "-b", public_config.DEFAULT_BRANCH)
    count = 2100
    stream_lines = [
        f"commit refs/heads/{public_config.DEFAULT_BRANCH}",
        f"committer {PUBLIC_NAME} <{PUBLIC_EMAIL}> 1700000000 +0000",
        "data 4",
        "bulk",
    ]
    for index in range(count):
        payload = f"leak {PRIVATE_WORD}\n" if index == count - 1 else f"obj-{index:04d}\n"
        stream_lines.extend([f"M 100644 inline f{index:04d}.txt", f"data {len(payload)}", payload.rstrip("\n")])
    stream_lines.append("done")
    subprocess.run(
        ["git", "fast-import", "--quiet"],
        cwd=repo,
        input=("\n".join(stream_lines) + "\n").encode(public_config.TEXT_ENCODING),
        check=True,
    )
    ls_out = _run_git(repo, "ls-tree", "-r", public_config.DEFAULT_BRANCH)
    assert len([line for line in ls_out.splitlines() if line.strip()]) == count

    result = public_guard.scan_commit_range(repo, guard_dir, "HEAD")
    assert not result.ok
    formatted = "\n".join(public_guard.format_guard_findings(result))
    assert f"f{count - 1:04d}.txt:1 private-pattern" in formatted
    assert PRIVATE_WORD not in formatted


def test_scan_commit_range_and_pre_push_block_earlier_commit_new_branch_and_bad_author(
    work_dir: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    _configure_fake_gitleaks(work_dir, monkeypatch)
    guard_dir = _write_guard_config(work_dir / public_config.CONFIG_DIR_NAME)
    repo = _make_repo(work_dir)
    base_sha = _run_git(repo, "rev-parse", "HEAD").strip()

    # Commit 1 introduces private word; commit 2 removes it so tip is clean.
    (repo / "doc.txt").write_text(f"clean\nleak: {PRIVATE_WORD}\n", encoding=public_config.TEXT_ENCODING)
    _commit_files(repo, ("doc.txt",), "plant leak")
    (repo / "doc.txt").write_text("clean\n", encoding=public_config.TEXT_ENCODING)
    tip_sha = _commit_files(repo, ("doc.txt",), "remove leak")

    range_result = public_guard.scan_commit_range(repo, guard_dir, f"{base_sha}..{tip_sha}")
    assert not range_result.ok
    formatted = "\n".join(public_guard.format_guard_findings(range_result))
    assert "doc.txt:2 private-pattern" in formatted
    assert PRIVATE_WORD not in formatted
    assert PRIVATE_PREFIX not in formatted

    # Pre-push delete line (zero local sha) skips cleanly.
    delete_stdin = f"(delete) {public_guard.ZERO_SHA} refs/heads/old {tip_sha}\n"
    assert public_guard.scan_pre_push(repo, guard_dir, delete_stdin).ok

    # Pre-push update detects the earlier commit in the pushed range.
    update_stdin = f"refs/heads/main {tip_sha} refs/heads/main {base_sha}\n"
    assert not public_guard.scan_pre_push(repo, guard_dir, update_stdin).ok

    # Pre-push new branch (zero remote sha) checks every commit not on any remote ref and catches leaks.
    new_branch_repo = _make_repo(work_dir, name="new-branch-repo")
    bare_remote = work_dir / "new-branch-origin.git"
    bare_remote.mkdir()
    _run_git(bare_remote, "init", "-q", "--bare")
    _run_git(new_branch_repo, "remote", "add", "origin", str(bare_remote))
    _run_git(new_branch_repo, "push", "-q", "-u", "origin", public_config.DEFAULT_BRANCH)
    _run_git(new_branch_repo, "checkout", "-q", "-b", "feature/leaking")
    (new_branch_repo / "branch.txt").write_text(f"leak {PRIVATE_WORD}\n", encoding=public_config.TEXT_ENCODING)
    branch_tip = _commit_files(new_branch_repo, ("branch.txt",), "new branch leak")
    new_branch_stdin = f"refs/heads/feature/leaking {branch_tip} refs/heads/feature/leaking {public_guard.ZERO_SHA}\n"
    new_branch_result = public_guard.scan_pre_push(new_branch_repo, guard_dir, new_branch_stdin)
    assert not new_branch_result.ok
    assert any(finding.path == "branch.txt:1" for finding in new_branch_result.findings)

    # Range check covers private-filename gitleaks redaction and --range HEAD covers the root commit.
    root_leak_repo = work_dir / "root-leak-repo"
    root_leak_repo.mkdir()
    _run_git(root_leak_repo, "init", "-q", "-b", public_config.DEFAULT_BRANCH)
    private_secret_file = f"{PRIVATE_WORD}-secret.txt"
    (root_leak_repo / private_secret_file).write_text(f"token={BLOCKED_SECRET}\n", encoding=public_config.TEXT_ENCODING)
    root_sha = _commit_files(root_leak_repo, (private_secret_file,), "root commit with leak")
    (root_leak_repo / "ok.txt").write_text("clean\n", encoding=public_config.TEXT_ENCODING)
    _commit_files(root_leak_repo, ("ok.txt",), "clean follow-up")
    # ROOT..HEAD excludes root_sha, while HEAD includes the root commit and redacts the gitleaks file path.
    assert public_guard.scan_commit_range(root_leak_repo, guard_dir, f"{root_sha}..HEAD").ok
    full_range = public_guard.scan_commit_range(root_leak_repo, guard_dir, "HEAD")
    assert not full_range.ok
    full_formatted = "\n".join(public_guard.format_guard_findings(full_range))
    assert "<private-path>:1 gitleaks:generic-api-key" in full_formatted
    assert PRIVATE_WORD not in full_formatted
    assert PRIVATE_PREFIX not in full_formatted

    # Non-public author is blocked even when file contents are clean.
    bad_repo = _make_repo(work_dir, name="bad-author-repo")
    bad_base = _run_git(bad_repo, "rev-parse", "HEAD").strip()
    (bad_repo / "ok.txt").write_text("safe text\n", encoding=public_config.TEXT_ENCODING)
    bad_tip = _commit_files(bad_repo, ("ok.txt",), "wrong identity", author=("Other Person", "other@example.com"))
    identity_result = public_guard.scan_commit_range(bad_repo, guard_dir, f"{bad_base}..{bad_tip}")
    assert not identity_result.ok
    assert any(finding.kind == "identity" for finding in identity_result.findings)


def test_text_surfaces_gitleaks_override_log_and_cli(
    work_dir: Path, monkeypatch: pytest.MonkeyPatch, capsys: pytest.CaptureFixture[str]
) -> None:
    _configure_fake_gitleaks(work_dir, monkeypatch)
    guard_dir = _write_guard_config(work_dir / public_config.CONFIG_DIR_NAME)
    monkeypatch.setenv(public_guard.GUARD_DIR_ENV, str(guard_dir))
    monkeypatch.delenv(public_guard.ALLOW_PRIVATE_ENV, raising=False)

    # Gitleaks stdin findings map to <surface>:<line> without leaking the secret; allowlisted token passes.
    gitleaks_result = public_guard.scan_text_surfaces(
        [(PR_BODY_SURFACE, f"line one\ntoken={BLOCKED_SECRET}\n")], guard_dir, surface_label=PR_BODY_SURFACE
    )
    assert not gitleaks_result.ok
    gitleaks_lines = public_guard.format_guard_findings(gitleaks_result)
    assert "pr-body:2 gitleaks:generic-api-key" in gitleaks_lines
    assert BLOCKED_SECRET not in "\n".join(gitleaks_lines)
    allowed_result = public_guard.scan_text_surfaces(
        [(PR_BODY_SURFACE, f"safe {ALLOWED_SECRET}\n")], guard_dir, surface_label=PR_BODY_SURFACE
    )
    assert allowed_result.ok

    body_file = work_dir / "pr-body.md"
    body_file.write_text(f"Summary\nMentions {PRIVATE_WORD} here\n", encoding=public_config.TEXT_ENCODING)

    assert guard_cli_main([CHECK_COMMAND, TEXT_FLAG, str(body_file), SURFACE_FLAG, PR_BODY_SURFACE]) == 1
    stderr_out = capsys.readouterr().err
    assert "pr-body:2 private-pattern" in stderr_out
    assert PRIVATE_WORD not in stderr_out
    assert PRIVATE_PREFIX not in stderr_out
    assert not (guard_dir / public_guard.OVERRIDES_LOG_NAME).exists()

    # Override succeeds and appends exactly one record to overrides.log.
    monkeypatch.setenv(public_guard.ALLOW_PRIVATE_ENV, "approved exception")
    assert guard_cli_main([CHECK_COMMAND, TEXT_FLAG, str(body_file), SURFACE_FLAG, PR_BODY_SURFACE]) == 0
    log_lines = (
        (guard_dir / public_guard.OVERRIDES_LOG_NAME).read_text(encoding=public_config.TEXT_ENCODING).splitlines()
    )
    assert len(log_lines) == 1
    assert "\tpr-body\tapproved exception\tfindings=1" in log_lines[0]

    # Direct title check blocks private word in title.
    monkeypatch.delenv(public_guard.ALLOW_PRIVATE_ENV, raising=False)
    clean_body = work_dir / "clean-body.md"
    clean_body.write_text(f"Clean body mentioning {PUBLIC_EMAIL}\n", encoding=public_config.TEXT_ENCODING)
    title_block_args = [CHECK_COMMAND, TEXT_FLAG, str(clean_body), SURFACE_FLAG, PR_BODY_SURFACE, "--title"]
    assert guard_cli_main([*title_block_args, PRIVATE_WORD]) == 1
    assert guard_cli_main([*title_block_args, "Clean title"]) == 0

    # Refuses a symlink planted at overrides.log.
    text_result = public_guard.scan_text_surfaces([("issue", PRIVATE_WORD)], guard_dir, surface_label="issue")
    (guard_dir / public_guard.OVERRIDES_LOG_NAME).unlink()
    (guard_dir / public_guard.OVERRIDES_LOG_NAME).symlink_to(work_dir / "symlink-target")
    monkeypatch.setenv(public_guard.ALLOW_PRIVATE_ENV, "reason")
    with pytest.raises(ScanError, match="cannot write override log"):
        public_guard.apply_override(text_result, guard_dir)


def test_gate_report_edit_pr_body_blocked_by_public_guard(work_dir: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    monkeypatch.setenv(public_guard.GITLEAKS_ENV, str(_real_gitleaks_bin()))
    guard_dir = _write_guard_config(work_dir / public_config.CONFIG_DIR_NAME)
    monkeypatch.setenv(public_guard.GUARD_DIR_ENV, str(guard_dir))
    monkeypatch.delenv(public_guard.ALLOW_PRIVATE_ENV, raising=False)

    repo = _make_repo(work_dir, name="gate-repo")
    (repo / ".agent-kit.toml").write_text("[public]\nguard = true\n", encoding=public_config.TEXT_ENCODING)
    _commit_files(repo, (".agent-kit.toml",), "enable guard")

    stub_bin = work_dir / "gate-stub-bin"
    stub_bin.mkdir()
    edit_log = work_dir / "gate-gh-edit.log"
    gh_stub = stub_bin / "gh"
    existing_body = json.dumps({"body": f"Existing PR body mentioning {PRIVATE_WORD}\n"})
    gh_stub.write_text(
        "#!/usr/bin/env bash\n"
        'if [[ "$1" == pr && "$2" == view ]]; then\n'
        '  if [[ "$*" == *"--json body"* ]]; then printf "%s\\n" ' + repr(existing_body) + "; exit 0; fi\n"
        '  if [[ "$*" == *"--json url"* ]]; then echo "https://example.test/pr/1"; exit 0; fi\n'
        '  echo "Clean PR title"; exit 0\n'
        "fi\n"
        f'printf "%s\\n" "$*" >> "{edit_log}"\n'
        "exit 99\n",
        encoding=public_config.TEXT_ENCODING,
    )
    gh_stub.chmod(0o755)
    monkeypatch.setenv("PATH", f"{stub_bin}:{REPO_ROOT / 'bin'}:{os.environ.get('PATH', '')}")
    monkeypatch.setenv("AGENT_RUNS_DIR", str(work_dir / "gate-runs"))

    outcome = gate_report.report(
        {"id": "G1", "repo": str(repo), "state": "pass", "log": "build/logs/G1.gate.log", "key": "k1"}
    )
    assert outcome["report_error"] and "private-pattern" in str(outcome["report_error"])
    assert not edit_log.exists()


def test_install_guard_hooks_idempotent_chains_existing_subdir_and_worktree(work_dir: Path) -> None:
    repo = _make_repo(work_dir)
    hooks_dir = resolve_hooks_dir(repo)
    hooks_dir.mkdir(parents=True, exist_ok=True)
    user_hook = hooks_dir / "pre-commit"
    user_hook.write_text("#!/usr/bin/env bash\necho user-hook\n", encoding=public_config.TEXT_ENCODING)
    user_hook.chmod(0o755)

    first = install_guard_hooks(repo)
    assert first.hooks_dir == hooks_dir
    assert first.installed == ("pre-commit", "pre-push")
    assert first.chained == ("pre-commit",)
    assert HOOK_MARKER in user_hook.read_text(encoding=public_config.TEXT_ENCODING)
    assert (hooks_dir / f"pre-commit{CHAINED_SUFFIX}").is_file()

    # Second install is idempotent and keeps the chained user hook intact.
    second = install_guard_hooks(repo)
    assert second.chained == ("pre-commit",)
    assert "echo user-hook" in (hooks_dir / f"pre-commit{CHAINED_SUFFIX}").read_text(
        encoding=public_config.TEXT_ENCODING
    )

    # Installing from a git worktree targets the same shared common hooks directory.
    worktree = work_dir / "wt-branch"
    _run_git(repo, "worktree", "add", "-q", "-b", "feature", str(worktree))
    from_worktree = install_guard_hooks(worktree)
    assert from_worktree.hooks_dir == hooks_dir

    # Relative core.hooksPath resolves against the worktree root even when called from a nested subdir.
    subdir = repo / "nested" / "sub"
    subdir.mkdir(parents=True)
    _run_git(repo, "config", "core.hooksPath", ".githooks")
    assert resolve_hooks_dir(subdir) == (repo / ".githooks").resolve()
