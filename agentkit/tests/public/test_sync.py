"""End-to-end pytest coverage for public-sync build, scan, planted leaks, and refusals."""

from __future__ import annotations

import json
import os
import subprocess
from pathlib import Path

import pytest

from agentkit.public._git import HEAD_REF, REMOTE, REV_PARSE, branch_ref
from agentkit.public.builder import BuildError, build_public_repo
from agentkit.public.cli import BUILD_COMMAND, CONFIG_FLAG, SCAN_COMMAND
from agentkit.public.cli import main as cli_main
from agentkit.public.config import (
    BUILD_DIR_NAME,
    CONFIG_DIR_NAME,
    DEFAULT_BRANCH,
    DROPPED_PATHS_FILENAME,
    EMAIL_FIELD,
    IDENTITY_FILENAME,
    MAILMAP_FILENAME,
    NAME_FIELD,
    PRIVATE_DIR_NAME,
    PUBLIC_SYNC_DIR_NAME,
    REPLACEMENTS_FILENAME,
    TEXT_ENCODING,
    ConfigError,
    SyncConfig,
    load_config,
    load_patterns_only,
)
from agentkit.public.scanner import (
    GITLEAKS_SHA256,
    ScanError,
    ScanOptions,
    find_and_verify_gitleaks,
    scan_public_repo,
)

REPO_ROOT = Path(__file__).resolve().parents[3]
PUBLIC_NAME = "public.handle"
NOREPLY_DOMAIN = "users.noreply." + "github.com"
PUBLIC_EMAIL = f"99999+publogin@{NOREPLY_DOMAIN}"
PRIVATE_REAL_NAME = "Secret Person"
PRIVATE_EMAIL = "secret.person@" + "acmecorp.internal"
GITHUB_NOREPLY = "noreply@" + "github.com"
PRIVATE_COMPANY = "acmecorp"
PRIVATE_LOGIN = "publogin"
PRIVATE_HOME_USER = "secretosuser"
ALLOWED_TEST_SECRET = "".join(["sk", "-live-", "synthetic", "999"])
OK_TEXT = "ok\n"
CLEAN_FILE = "clean.txt"


def _git(repo_dir: Path, arguments: list[str], extra_env: dict[str, str] | None = None) -> str:
    env = os.environ.copy()
    env.update(
        {
            "GIT_AUTHOR_NAME": PRIVATE_REAL_NAME,
            "GIT_AUTHOR_EMAIL": PRIVATE_EMAIL,
            "GIT_COMMITTER_NAME": PRIVATE_REAL_NAME,
            "GIT_COMMITTER_EMAIL": PRIVATE_EMAIL,
            "GIT_AUTHOR_DATE": "2026-05-01T12:34:56 +0700",
            "GIT_COMMITTER_DATE": "2026-05-01T12:34:56 +0700",
        }
    )
    if extra_env:
        env.update(extra_env)
    result = subprocess.run(
        ["git", *arguments],
        cwd=repo_dir,
        env=env,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        check=True,
    )
    return result.stdout


def _stage(repo_dir: Path, *paths: str) -> None:
    """Stage ``paths`` in ``repo_dir``."""
    _git(repo_dir, ["add", *paths])


def _commit_as_public(repo_dir: Path, message: str) -> None:
    _git(
        repo_dir,
        ["-c", "commit.gpgsign=false", "commit", "-qm", message],
        extra_env={
            "GIT_AUTHOR_NAME": PUBLIC_NAME,
            "GIT_AUTHOR_EMAIL": PUBLIC_EMAIL,
            "GIT_COMMITTER_NAME": PUBLIC_NAME,
            "GIT_COMMITTER_EMAIL": PUBLIC_EMAIL,
        },
    )


def _write_test_config(config_dir: Path) -> SyncConfig:
    config_dir.mkdir(parents=True, exist_ok=True)
    (config_dir / IDENTITY_FILENAME).write_text(
        json.dumps(
            {
                NAME_FIELD: PUBLIC_NAME,
                EMAIL_FIELD: PUBLIC_EMAIL,
                "allowed_identities": [],
                "non_private_mailmap_emails": [GITHUB_NOREPLY],
                "allowed_home_names": ["user", "alice"],
                "allowed_email_domains": ["example.com", "anthropic.com"],
                "allowed_gitleaks_secrets": [ALLOWED_TEST_SECRET],
            }
        ),
        encoding=TEXT_ENCODING,
    )
    (config_dir / MAILMAP_FILENAME).write_text(
        f"{PUBLIC_NAME} <{PUBLIC_EMAIL}> {PRIVATE_REAL_NAME} <{PRIVATE_EMAIL}>\n"
        f"{PUBLIC_NAME} <{PUBLIC_EMAIL}> GitHub <{GITHUB_NOREPLY}>\n",
        encoding=TEXT_ENCODING,
    )
    (config_dir / REPLACEMENTS_FILENAME).write_text(
        f"regex:(?i){PRIVATE_COMPANY}==>client-a\n"
        f"regex:/home/{PRIVATE_HOME_USER}(?![A-Za-z0-9._-])==>~\n"
        f"regex:{PRIVATE_LOGIN}==>example\n"
        f"regex:(?i){PRIVATE_REAL_NAME}==>{PUBLIC_NAME}\n",
        encoding=TEXT_ENCODING,
    )
    (config_dir / DROPPED_PATHS_FILENAME).write_text("private/\ndocs/secret-audit.md\n", encoding=TEXT_ENCODING)
    (config_dir / "extra-patterns.txt").write_text("regex:(?i)topsecretword\n", encoding=TEXT_ENCODING)
    return load_config(config_dir)


def _make_source_repo(base_dir: Path) -> Path:
    repo = base_dir / "source"
    repo.mkdir()
    _git(repo, ["init", "-q", "-b", DEFAULT_BRANCH])
    (repo / "README.md").write_text(
        f"Copyright {PUBLIC_NAME}\nIntegration: meegle feishu larksuite\n"
        f"Client: {PRIVATE_COMPANY}\nHome: /home/{PRIVATE_HOME_USER}/work\n"
        f"PR: https://github.com/{PRIVATE_LOGIN}/demo/pull/1\n"
        f'Synthetic: api_key = "{ALLOWED_TEST_SECRET}"\n',
        encoding=TEXT_ENCODING,
    )
    (repo / "docs").mkdir()
    (repo / "docs" / "secret-audit.md").write_text(
        f"Raw list: {PRIVATE_COMPANY} topsecretword\n", encoding=TEXT_ENCODING
    )
    (repo / PRIVATE_DIR_NAME / PUBLIC_SYNC_DIR_NAME).mkdir(parents=True)
    (repo / PRIVATE_DIR_NAME / PUBLIC_SYNC_DIR_NAME / MAILMAP_FILENAME).write_text(
        "private data\n", encoding=TEXT_ENCODING
    )
    _stage(repo, "-A")
    _git(
        repo,
        [
            "-c",
            "commit.gpgsign=false",
            "commit",
            "-qm",
            f"Initial {PRIVATE_COMPANY} commit\n\nCo-Authored-By: Claude <noreply@anthropic.com>\n",
        ],
    )
    # Plant a second branch, tag, stash, and cline ref that must stay out of <out-dir>.
    _git(repo, ["checkout", "-q", "-b", "task/open-feature"])
    (repo / "branch_only.txt").write_text("topsecretword only on task branch\n", encoding=TEXT_ENCODING)
    _stage(repo, "branch_only.txt")
    _git(repo, ["-c", "commit.gpgsign=false", "commit", "-qm", "open branch work"])
    task_head = _git(repo, [REV_PARSE, HEAD_REF]).strip()
    _git(repo, ["update-ref", "refs/cline/session-1", task_head])
    _git(repo, ["tag", "v0.1-private", task_head])
    (repo / "stash_only.txt").write_text("topsecretword stashed leak\n", encoding=TEXT_ENCODING)
    _stage(repo, "stash_only.txt")
    _git(repo, ["stash", "push", "-m", "planted private stash"])
    _git(repo, ["checkout", "-q", DEFAULT_BRANCH])
    return repo


def _gitleaks_bin() -> Path:
    if (
        not os.environ.get("AGENT_KIT_GITLEAKS")
        and not (REPO_ROOT / BUILD_DIR_NAME / PUBLIC_SYNC_DIR_NAME / "gitleaks").is_file()
    ):
        pytest.skip("gitleaks v8.24.3 unavailable (set AGENT_KIT_GITLEAKS or place it at build/public-sync/gitleaks)")
    return find_and_verify_gitleaks(repo_root=REPO_ROOT)


def _scan_opts(allow_clone_refs: bool = False) -> ScanOptions:
    return ScanOptions(gitleaks_path=_gitleaks_bin(), allow_clone_refs=allow_clone_refs)


def _make_clean_public_repo(base_dir: Path) -> tuple[Path, SyncConfig]:
    config = _write_test_config(base_dir / CONFIG_DIR_NAME)
    source_repo = _make_source_repo(base_dir)
    output_dir = base_dir / "public"
    build_public_repo(source_repo, output_dir, config)
    return output_dir, config


def test_build_rewrites_history_and_scan_passes(work_dir: Path) -> None:
    config = _write_test_config(work_dir / CONFIG_DIR_NAME)
    source_repo = _make_source_repo(work_dir)
    before_source_head = _git(source_repo, [REV_PARSE, DEFAULT_BRANCH]).strip()
    stash_commit = _git(source_repo, [REV_PARSE, "refs/stash"]).strip()
    output_dir = work_dir / "out"

    build_result = build_public_repo(source_repo, output_dir, config)
    assert build_result.source_commit == before_source_head
    assert build_result.commits_before == 1
    assert build_result.commits_after == 1
    assert [name for name, _ in build_result.left_behind_branches] == ["task/open-feature"]
    # Source repository must remain completely untouched.
    assert _git(source_repo, [REV_PARSE, DEFAULT_BRANCH]).strip() == before_source_head
    assert (source_repo / PRIVATE_DIR_NAME / PUBLIC_SYNC_DIR_NAME / MAILMAP_FILENAME).is_file()

    # Rewritten repository contents, timestamps, and dropped paths.
    readme = (output_dir / "README.md").read_text(encoding=TEXT_ENCODING)
    assert PUBLIC_NAME in readme
    assert "meegle feishu larksuite" in readme
    assert "client-a" in readme
    assert PRIVATE_COMPANY not in readme
    assert not (output_dir / PRIVATE_DIR_NAME).exists()
    assert not (output_dir / "docs" / "secret-audit.md").exists()
    commit_date = _git(output_dir, ["log", "-1", "--format=%ai"]).strip()
    assert "+0700" in commit_date
    refs = _git(output_dir, ["show-ref"]).strip().splitlines()
    assert len(refs) == 1 and refs[0].endswith(f" {branch_ref(DEFAULT_BRANCH)}")
    assert _git(output_dir, [REMOTE]).strip() == ""

    scan_result = scan_public_repo(output_dir, config, options=_scan_opts())
    assert scan_result.ok, scan_result.findings
    with pytest.raises(subprocess.CalledProcessError):
        _git(output_dir, ["cat-file", "-e", stash_commit])
    source_scan = scan_public_repo(source_repo, config, options=_scan_opts())
    assert any(finding.kind == "extra-ref" and finding.path == "refs/stash" for finding in source_scan.findings)

    # Rehearsable: building a second time into another fresh empty dir also succeeds.
    second_output = work_dir / "out-2"
    second_output.mkdir()
    second_build = build_public_repo(source_repo, second_output, config)
    assert second_build.commits_after == 1


def test_build_refusals(work_dir: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    config = _write_test_config(work_dir / CONFIG_DIR_NAME)
    source_repo = _make_source_repo(work_dir)

    non_empty = work_dir / "occupied"
    non_empty.mkdir()
    (non_empty / "existing.txt").write_text("keep\n", encoding=TEXT_ENCODING)
    with pytest.raises(BuildError, match="not empty"):
        build_public_repo(source_repo, non_empty, config)

    # Plant origin/main ahead of main.
    ahead_commit = _git(source_repo, [REV_PARSE, "task/open-feature"]).strip()
    _git(source_repo, ["update-ref", "refs/remotes/origin/main", ahead_commit])
    with pytest.raises(BuildError, match="behind origin/main"):
        build_public_repo(source_repo, work_dir / "fresh", config)

    # Missing git-filter-repo fails closed.
    _git(source_repo, ["update-ref", "-d", "refs/remotes/origin/main"])
    monkeypatch.setenv("AGENT_KIT_FILTER_REPO", str(work_dir / "no-such-binary"))
    with pytest.raises(BuildError, match="not executable"):
        build_public_repo(source_repo, work_dir / "fresh-2", config)


def test_scan_catches_content_leak(work_dir: Path) -> None:
    repo, config = _make_clean_public_repo(work_dir)
    (repo / "notes.txt").write_text(f"Mixed case leak: {PRIVATE_COMPANY.upper()}\n", encoding=TEXT_ENCODING)
    _stage(repo, "notes.txt")
    _commit_as_public(repo, "add notes")
    result = scan_public_repo(repo, config, options=_scan_opts())
    assert not result.ok
    assert any(finding.kind == "private-pattern" and finding.path == "notes.txt" for finding in result.findings)


def test_scan_catches_binary_blob_leak(work_dir: Path) -> None:
    repo, config = _make_clean_public_repo(work_dir)
    (repo / "asset.bin").write_bytes(b"\x89PNG\r\n\x1a\n\x00\x00embedded-" + PRIVATE_COMPANY.encode("ascii") + b"\x00")
    _stage(repo, "asset.bin")
    _commit_as_public(repo, "add binary asset")
    result = scan_public_repo(repo, config, options=_scan_opts())
    assert not result.ok
    assert any(finding.path == "asset.bin" for finding in result.findings)


def test_scan_catches_path_and_dropped_path_leaks(work_dir: Path) -> None:
    repo, config = _make_clean_public_repo(work_dir)
    (repo / f"{PRIVATE_COMPANY}-notes.txt").write_text("empty\n", encoding=TEXT_ENCODING)
    (repo / PRIVATE_DIR_NAME).mkdir(exist_ok=True)
    (repo / PRIVATE_DIR_NAME / "keep.txt").write_text("benign\n", encoding=TEXT_ENCODING)
    _stage(repo, "-A")
    _commit_as_public(repo, "add bad paths")
    result = scan_public_repo(repo, config, options=_scan_opts())
    assert not result.ok
    kinds = {finding.kind for finding in result.findings}
    assert "dropped-path" in kinds
    assert "path-pattern" in kinds


def test_scan_catches_generic_email_home_and_noreply_in_paths(work_dir: Path) -> None:
    repo, config = _make_clean_public_repo(work_dir)
    bad_email_name = "contact-" + "person@" + "unknown-corp.org" + ".txt"
    bad_home_dir = repo / "Users" / "anotherperson"
    bad_home_dir.mkdir(parents=True)
    (bad_home_dir / "note.txt").write_text(OK_TEXT, encoding=TEXT_ENCODING)
    (repo / bad_email_name).write_text(OK_TEXT, encoding=TEXT_ENCODING)
    (repo / f"copy-{PUBLIC_EMAIL}.txt").write_text(OK_TEXT, encoding=TEXT_ENCODING)
    _stage(repo, "-A")
    _commit_as_public(repo, "add generic path leaks")
    result = scan_public_repo(repo, config, options=_scan_opts())
    assert not result.ok
    kinds = {finding.kind for finding in result.findings}
    assert "generic-home-path" in kinds
    assert "generic-email" in kinds
    assert "noreply-email-leak" in kinds


def test_scan_catches_commit_message_leak(work_dir: Path) -> None:
    repo, config = _make_clean_public_repo(work_dir)
    (repo / CLEAN_FILE).write_text(OK_TEXT, encoding=TEXT_ENCODING)
    _stage(repo, CLEAN_FILE)
    _commit_as_public(repo, f"fix issue for {PRIVATE_COMPANY}")
    result = scan_public_repo(repo, config, options=_scan_opts())
    assert not result.ok
    assert any(finding.path == "<commit message>" for finding in result.findings)


def test_scan_catches_trailer_leak(work_dir: Path) -> None:
    repo, config = _make_clean_public_repo(work_dir)
    (repo / CLEAN_FILE).write_text(OK_TEXT, encoding=TEXT_ENCODING)
    _stage(repo, CLEAN_FILE)
    _commit_as_public(repo, f"clean subject\n\nSigned-off-by: {PRIVATE_REAL_NAME} <{PRIVATE_EMAIL}>\n")
    result = scan_public_repo(repo, config, options=_scan_opts())
    assert not result.ok
    assert any(finding.path == "<commit message>" for finding in result.findings)


def test_scan_catches_identity_leak(work_dir: Path) -> None:
    repo, config = _make_clean_public_repo(work_dir)
    (repo / CLEAN_FILE).write_text(OK_TEXT, encoding=TEXT_ENCODING)
    _stage(repo, CLEAN_FILE)
    _git(
        repo,
        ["-c", "commit.gpgsign=false", "commit", "-qm", "wrong author"],
        extra_env={
            "GIT_AUTHOR_NAME": "Unexpected Author",
            "GIT_AUTHOR_EMAIL": "unexpected@example.com",
            "GIT_COMMITTER_NAME": PUBLIC_NAME,
            "GIT_COMMITTER_EMAIL": PUBLIC_EMAIL,
        },
    )
    result = scan_public_repo(repo, config, options=_scan_opts())
    assert not result.ok
    assert any(finding.kind == "identity" for finding in result.findings)


def test_scan_catches_extra_ref_and_detached_head(work_dir: Path) -> None:
    repo, config = _make_clean_public_repo(work_dir)
    head_hash = _git(repo, [REV_PARSE, DEFAULT_BRANCH]).strip()
    _git(repo, ["update-ref", "refs/cline/extra", head_hash])
    result = scan_public_repo(repo, config, options=_scan_opts())
    assert not result.ok
    assert any(finding.kind == "extra-ref" and finding.path == "refs/cline/extra" for finding in result.findings)

    _git(repo, ["update-ref", "-d", "refs/cline/extra"])
    _git(repo, ["checkout", "-q", "--detach", head_hash])
    detached = scan_public_repo(repo, config, options=_scan_opts())
    assert not detached.ok
    assert any(finding.kind == "ref" and finding.path == HEAD_REF for finding in detached.findings)


def test_scan_does_not_mask_private_suffix_attached_to_public_name(work_dir: Path) -> None:
    repo, _ = _make_clean_public_repo(work_dir)
    # A private login overlapping the tail of PUBLIC_NAME (e.g., "handlekhtn" inside "public.handlekhtn")
    # must remain detectable rather than being partially masked away by PUBLIC_NAME.
    extra_path = work_dir / CONFIG_DIR_NAME / "extra-patterns.txt"
    extra_path.write_text("regex:(?i)topsecretword\nregex:(?i)handlekhtn\n", encoding=TEXT_ENCODING)
    config = load_config(work_dir / CONFIG_DIR_NAME)
    extended_token = f"{PUBLIC_NAME}khtn"
    (repo / "prefix_collision.txt").write_text(f"owner={PUBLIC_NAME}\nleak={extended_token}\n", encoding=TEXT_ENCODING)
    _stage(repo, "prefix_collision.txt")
    _commit_as_public(repo, "plant prefix collision")
    result = scan_public_repo(repo, config, options=_scan_opts())
    assert not result.ok
    assert any(
        finding.kind == "private-pattern" and finding.path == "prefix_collision.txt" for finding in result.findings
    )


def test_scan_does_not_mask_private_dot_suffix_attached_to_public_name(work_dir: Path) -> None:
    repo, _ = _make_clean_public_repo(work_dir)
    extra_path = work_dir / CONFIG_DIR_NAME / "extra-patterns.txt"
    extra_path.write_text("regex:(?i)topsecretword\nregex:(?i)handle\\.khtn\n", encoding=TEXT_ENCODING)
    config = load_config(work_dir / CONFIG_DIR_NAME)
    dot_token = f"{PUBLIC_NAME}.khtn"
    (repo / "dot_collision.txt").write_text(f"owner={PUBLIC_NAME}\nleak={dot_token}\n", encoding=TEXT_ENCODING)
    _stage(repo, "dot_collision.txt")
    _commit_as_public(repo, "plant dot suffix collision")
    result = scan_public_repo(repo, config, options=_scan_opts())
    assert not result.ok
    assert any(finding.kind == "private-pattern" and finding.path == "dot_collision.txt" for finding in result.findings)


@pytest.mark.parametrize(
    "home_uri",
    [
        "/".join(["file://", "home", "secretperson", "repo"]),
        "/".join(["https://host.example/workspace", "home", "secretperson", "repo"]),
    ],
)
def test_scan_catches_home_path_in_file_uri_and_url(work_dir: Path, home_uri: str) -> None:
    repo, config = _make_clean_public_repo(work_dir)
    (repo / "links.txt").write_text(f"{home_uri}\n", encoding=TEXT_ENCODING)
    _stage(repo, "links.txt")
    _commit_as_public(repo, "add home uri")
    result = scan_public_repo(repo, config, options=_scan_opts())
    assert not result.ok
    assert any(finding.kind == "generic-home-path" for finding in result.findings)


def test_scan_clone_mode_allows_origin_tracking_refs_and_rejects_extra_refs(work_dir: Path) -> None:
    repo, config = _make_clean_public_repo(work_dir)
    clone_dir = work_dir / "fresh-clone"
    _git(work_dir, ["clone", "-q", str(repo), str(clone_dir)])

    # Default strict scan rejects clone's origin remote, remote tracking refs, and reflog.
    strict_result = scan_public_repo(clone_dir, config, options=_scan_opts(allow_clone_refs=False))
    assert not strict_result.ok
    strict_kinds = {finding.kind for finding in strict_result.findings}
    assert {"extra-ref", REMOTE, "reflog"}.issubset(strict_kinds)

    # Clone mode passes on a clean fresh clone.
    clone_result = scan_public_repo(clone_dir, config, options=_scan_opts(allow_clone_refs=True))
    assert clone_result.ok, clone_result.findings

    # Clone mode still rejects stray tags, extra branches, and non-origin remotes.
    head_hash = _git(clone_dir, [REV_PARSE, DEFAULT_BRANCH]).strip()
    _git(clone_dir, ["tag", "v0.1-stray", head_hash])
    _git(clone_dir, [REMOTE, "add", "backup", str(repo)])
    dirty_clone = scan_public_repo(clone_dir, config, options=_scan_opts(allow_clone_refs=True))
    assert not dirty_clone.ok
    dirty_kinds = {finding.kind for finding in dirty_clone.findings}
    assert "extra-ref" in dirty_kinds
    assert REMOTE in dirty_kinds


def test_scan_catches_unreachable_object_leak(work_dir: Path) -> None:
    repo, config = _make_clean_public_repo(work_dir)
    dangling_input = work_dir / "dangling.txt"
    dangling_input.write_text(f"dangling {PRIVATE_COMPANY} object\n", encoding=TEXT_ENCODING)
    _git(repo, ["hash-object", "-w", str(dangling_input)])
    result = scan_public_repo(repo, config, options=_scan_opts())
    assert not result.ok
    kinds = {finding.kind for finding in result.findings}
    assert "unreachable-object" in kinds
    assert "private-pattern" in kinds


def test_scan_catches_generic_home_email_noreply_and_gitleaks(work_dir: Path) -> None:
    repo, config = _make_clean_public_repo(work_dir)
    fake_api_secret = "".join(["sk", "-live-", "9f8e", "7d6c", "5b4a", "3210"])
    bad_home = "/" + "Users" + "/anotherperson/repo"
    bad_domain = "unknown-corp.org"
    bad_email = "someone@" + bad_domain
    (repo / "new_leak.py").write_text(
        f'path = "{bad_home}"\nemail = "{bad_email}"\nnoreply = "{PUBLIC_EMAIL}"\napi_key = "{fake_api_secret}"\n',
        encoding=TEXT_ENCODING,
    )
    _stage(repo, "new_leak.py")
    _commit_as_public(repo, "post-audit additions")
    result = scan_public_repo(repo, config, options=_scan_opts())
    assert not result.ok
    kinds = {finding.kind for finding in result.findings}
    assert "generic-home-path" in kinds
    assert "generic-email" in kinds
    assert "noreply-email-leak" in kinds
    assert any(kind.startswith("gitleaks:") for kind in kinds)
    # Ensure no raw secret or raw email appears in finding.masked.
    for finding in result.findings:
        assert fake_api_secret not in finding.masked
        assert bad_domain not in finding.masked


def test_scan_fails_closed_on_missing_or_bad_gitleaks_and_empty_patterns(work_dir: Path) -> None:
    repo, _ = _make_clean_public_repo(work_dir)
    patterns_file = work_dir / "standalone-patterns.txt"
    patterns_file.write_text(f"regex:(?i){PRIVATE_COMPANY}\n", encoding=TEXT_ENCODING)
    standalone_config = load_patterns_only(patterns_file)

    # Wrong gitleaks sha256 fails closed.
    bad_gitleaks = work_dir / "bad-gitleaks"
    bad_gitleaks.write_text("#!/bin/sh\nexit 0\n", encoding=TEXT_ENCODING)
    bad_gitleaks.chmod(0o755)
    with pytest.raises(ScanError, match="sha256 mismatch"):
        scan_public_repo(repo, standalone_config, options=ScanOptions(gitleaks_path=bad_gitleaks))

    # Missing gitleaks fails closed and names the prerequisite env var and build path.
    with pytest.raises(ScanError, match="AGENT_KIT_GITLEAKS.*build/public-sync/gitleaks"):
        scan_public_repo(repo, standalone_config, options=ScanOptions(gitleaks_path=work_dir / "missing-gitleaks"))

    # Empty pattern list fails closed before invoking gitleaks.
    empty_patterns = work_dir / "empty.txt"
    empty_patterns.write_text("\n", encoding=TEXT_ENCODING)
    with pytest.raises(ConfigError, match="empty"):
        scan_public_repo(repo, load_patterns_only(empty_patterns), options=ScanOptions(gitleaks_path=bad_gitleaks))

    assert len(GITLEAKS_SHA256) == 64


def test_scan_standalone_patterns_autoloads_siblings_and_supports_explicit_identity(work_dir: Path) -> None:
    repo, _ = _make_clean_public_repo(work_dir)
    config_dir = work_dir / CONFIG_DIR_NAME

    # Pointing --patterns at replacements.txt inside the saved private dir auto-loads companion identity/mailmap.
    autoloaded = load_patterns_only(config_dir / REPLACEMENTS_FILENAME)
    assert autoloaded.identity is not None
    autoload_result = scan_public_repo(repo, autoloaded, options=_scan_opts())
    assert autoload_result.ok, autoload_result.findings

    # Separate standalone file with explicit --identity also passes on the rewritten repo.
    patterns_file = work_dir / "standalone-patterns.txt"
    patterns_file.write_text(f"regex:(?i){PRIVATE_COMPANY}\nregex:{PRIVATE_LOGIN}\n", encoding=TEXT_ENCODING)
    with_identity = load_patterns_only(patterns_file, identity_path=config_dir / IDENTITY_FILENAME)
    explicit_result = scan_public_repo(repo, with_identity, options=_scan_opts())
    assert explicit_result.ok, explicit_result.findings


def test_cli_build_and_scan_exit_codes(work_dir: Path) -> None:
    assert cli_main([]) == 2
    assert cli_main(["--help"]) == 0
    config_dir = work_dir / CONFIG_DIR_NAME
    _write_test_config(config_dir)
    source_repo = _make_source_repo(work_dir)
    output_dir = work_dir / "cli-out"
    assert cli_main(["build", str(output_dir), "--source", str(source_repo), CONFIG_FLAG, str(config_dir)]) == 0
    gitleaks = str(_gitleaks_bin())
    assert cli_main(["scan", str(output_dir), CONFIG_FLAG, str(config_dir), "--gitleaks", gitleaks]) == 0
    clone_dir = work_dir / "cli-clone"
    _git(work_dir, ["clone", "-q", str(output_dir), str(clone_dir)])
    assert cli_main(["scan", str(clone_dir), "--clone", CONFIG_FLAG, str(config_dir), "--gitleaks", gitleaks]) == 0


def test_cli_branch_and_pattern_file_flags(work_dir: Path) -> None:
    config_dir = work_dir / CONFIG_DIR_NAME
    _write_test_config(config_dir)
    source_repo = _make_source_repo(work_dir)
    branch = "release"
    _git(source_repo, ["branch", branch, DEFAULT_BRANCH])
    output_dir = work_dir / "cli-flags-out"
    build_args = [
        BUILD_COMMAND,
        str(output_dir),
        "--source",
        str(source_repo),
        CONFIG_FLAG,
        str(config_dir),
        "--branch",
        branch,
    ]
    assert cli_main(build_args) == 0
    assert _git(output_dir, ["symbolic-ref", "--short", HEAD_REF]).strip() == branch
    patterns_file = work_dir / "saved-patterns.txt"
    patterns_file.write_text("regex:(?i)topsecretword\n", encoding=TEXT_ENCODING)
    gitleaks = str(_gitleaks_bin())
    scan_args = [
        SCAN_COMMAND,
        str(output_dir),
        "--patterns",
        str(patterns_file),
        "--identity",
        str(config_dir / IDENTITY_FILENAME),
        "--mailmap",
        str(config_dir / MAILMAP_FILENAME),
        "--dropped-paths",
        str(config_dir / DROPPED_PATHS_FILENAME),
        "--branch",
        branch,
        "--gitleaks",
        gitleaks,
    ]
    assert cli_main(scan_args) == 0
    (output_dir / "post_cutover.txt").write_text("topsecretword\n", encoding=TEXT_ENCODING)
    _stage(output_dir, "post_cutover.txt")
    _commit_as_public(output_dir, "post cutover leak")
    assert cli_main(scan_args) == 1
