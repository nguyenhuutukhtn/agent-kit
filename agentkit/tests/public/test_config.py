"""Tests for public-sync config parsing, pattern compilation, and masking."""

from __future__ import annotations

import json
from pathlib import Path

import pytest

from agentkit.public.config import (
    CONFIG_DIR_NAME,
    DROPPED_PATHS_FILENAME,
    EMAIL_FIELD,
    IDENTITY_FILENAME,
    MAILMAP_FILENAME,
    NAME_FIELD,
    REPLACEMENTS_FILENAME,
    TEXT_ENCODING,
    ConfigError,
    compile_private_patterns,
    load_config,
    load_patterns_only,
    mask_value,
    parse_dropped_paths,
    parse_extra_patterns,
    parse_mailmap,
    parse_replacements,
)

PUBLIC_NOREPLY = "100+pub@" + "users.noreply.github.com"
GH_NOREPLY = "noreply@" + "github.com"


def test_parse_mailmap_and_invalid_line() -> None:
    entries = parse_mailmap(
        "# comment\n"
        f"public.handle <{PUBLIC_NOREPLY}> Real Person <person@example.test>\n"
        f"public.handle <{PUBLIC_NOREPLY}> Bot <{GH_NOREPLY}>\n"
    )
    assert len(entries) == 2
    assert entries[0].old_name == "Real Person"
    assert entries[0].old_email == "person@example.test"
    assert entries[1].old_name == "Bot"

    with pytest.raises(ConfigError, match="invalid mailmap line 1"):
        parse_mailmap("not a valid mailmap line\n")


def test_parse_replacements_and_errors() -> None:
    rules = parse_replacements(
        "# ignore\nregex:(?i)acmecorp==>client-a\nliteral:secret-project==>project-a\nplain-word==>public-word\n"
    )
    assert len(rules) == 3
    assert rules[0].is_regex is True
    assert rules[0].pattern == "(?i)acmecorp"
    assert rules[0].replacement == "client-a"
    assert rules[1].is_regex is False
    assert rules[2].is_regex is False

    with pytest.raises(ConfigError, match="missing '==>'"):
        parse_replacements("no-separator\n")
    with pytest.raises(ConfigError, match="invalid regex"):
        parse_replacements("regex:[unclosed==>x\n")


def test_parse_extra_patterns_and_dropped_paths() -> None:
    extra = parse_extra_patterns("# comment\nregex:(?i)hidden-code\nleft-side==>right-side\n")
    assert [rule.pattern for rule in extra] == ["(?i)hidden-code", "left-side"]
    dropped = parse_dropped_paths("# paths\n/private/\ndocs/internal.md\n")
    assert dropped == ("private/", "docs/internal.md")


def test_compile_patterns_skips_non_private_mailmap_emails(work_dir: Path) -> None:
    config_dir = work_dir / CONFIG_DIR_NAME
    config_dir.mkdir()
    (config_dir / IDENTITY_FILENAME).write_text(
        json.dumps(
            {
                NAME_FIELD: "public.handle",
                EMAIL_FIELD: PUBLIC_NOREPLY,
                "non_private_mailmap_emails": [GH_NOREPLY],
            }
        ),
        encoding=TEXT_ENCODING,
    )
    (config_dir / MAILMAP_FILENAME).write_text(
        f"public.handle <{PUBLIC_NOREPLY}> Real Person <real@example.test>\n"
        f"public.handle <{PUBLIC_NOREPLY}> GitHub <{GH_NOREPLY}>\n",
        encoding=TEXT_ENCODING,
    )
    (config_dir / REPLACEMENTS_FILENAME).write_text("regex:(?i)acmecorp==>client-a\n", encoding=TEXT_ENCODING)
    (config_dir / DROPPED_PATHS_FILENAME).write_text("private/\n", encoding=TEXT_ENCODING)

    loaded = load_config(config_dir)
    compiled = compile_private_patterns(loaded)
    assert any(pattern.regex.search("ACMECORP") for pattern in compiled)
    assert any(pattern.regex.search("real person") for pattern in compiled)
    assert any(pattern.regex.search("real@example.test") for pattern in compiled)
    assert not any(pattern.regex.search("GitHub") for pattern in compiled)

    # load_patterns_only auto-discovers sibling identity.json, mailmap, and dropped-paths.txt.
    autoloaded = load_patterns_only(config_dir / REPLACEMENTS_FILENAME)
    assert autoloaded.identity is not None
    assert autoloaded.identity.email == PUBLIC_NOREPLY
    assert autoloaded.dropped_paths == ("private/",)
    assert len(autoloaded.mailmap_entries) == 2


def test_empty_pattern_list_raises(work_dir: Path) -> None:
    empty_file = work_dir / "empty.txt"
    empty_file.write_text("# only comments\n\n", encoding=TEXT_ENCODING)
    loaded = load_patterns_only(empty_file)
    with pytest.raises(ConfigError, match="empty"):
        compile_private_patterns(loaded)


def test_mask_value_hides_raw_secrets_and_emails() -> None:
    assert mask_value("abc") == "***"
    assert mask_value("secret12") == "se…"
    assert mask_value("acmecorp-internal") == "acme…"
    masked_email = mask_value("person@" + "private-corp.example")
    assert "@" in masked_email
    assert "person" not in masked_email
    assert "private-corp" not in masked_email
