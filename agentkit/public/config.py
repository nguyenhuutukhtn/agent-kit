"""Configuration parsing and pattern compilation for public-release sync."""

from __future__ import annotations

import json
import re
from dataclasses import dataclass
from pathlib import Path
from typing import Any, cast

TEXT_ENCODING = "utf-8"
CONFIG_DIR_NAME = "config"
MAILMAP_FILENAME = "mailmap"
REPLACEMENTS_FILENAME = "replacements.txt"
PRIVATE_DIR_NAME = "private"
PUBLIC_SYNC_DIR_NAME = "public-sync"
BUILD_DIR_NAME = "build"
DEFAULT_BRANCH = "main"
NAME_FIELD = "name"
EMAIL_FIELD = "email"
IDENTITY_FILENAME = "identity.json"
DROPPED_PATHS_FILENAME = "dropped-paths.txt"

DEFAULT_ALLOWED_HOME_NAMES: tuple[str, ...] = (
    "user",
    "me",
    "u",
    "alice",
    "bob",
    "dev",
    "example",
    "test",
    "owner",
)
DEFAULT_ALLOWED_EMAIL_DOMAINS: tuple[str, ...] = (
    "example.com",
    "example.org",
    "example.net",
    "example.test",
    "example.invalid",
    "test.invalid",
    "e.com",
    "b.c",
    "anthropic.com",
    "izs.me",
)

_MAILMAP_LINE = re.compile(
    r"^(?:(?P<new_name>[^<]+?)\s+)?<(?P<new_email>[^>]+)>\s+"
    r"(?:(?P<old_name>[^<]+?)\s+)?<(?P<old_email>[^>]+)>$"
)


class ConfigError(ValueError):
    """Raised when public-sync configuration files are missing or invalid."""


@dataclass(frozen=True)
class PublicIdentity:
    """Allowed public author/committer identities and scan allowlists."""

    name: str
    email: str
    allowed_identities: tuple[tuple[str, str], ...] = ()
    non_private_mailmap_emails: tuple[str, ...] = ()
    allowed_home_names: tuple[str, ...] = DEFAULT_ALLOWED_HOME_NAMES
    allowed_email_domains: tuple[str, ...] = DEFAULT_ALLOWED_EMAIL_DOMAINS
    allowed_gitleaks_secrets: tuple[str, ...] = ()

    def commit_identities(self) -> set[tuple[str, str]]:
        """Return all allowed (name, email) pairs for commit headers.

        Returns:
            Set of allowed (name, email) tuples.
        """
        allowed: set[tuple[str, str]] = {(self.name, self.email)}
        allowed.update(self.allowed_identities)
        return allowed


@dataclass(frozen=True)
class MailmapEntry:
    """One parsed git mailmap rewrite rule."""

    new_name: str
    new_email: str
    old_name: str
    old_email: str


@dataclass(frozen=True)
class ReplacementRule:
    """One git-filter-repo text/message replacement rule."""

    pattern: str
    replacement: str
    is_regex: bool


@dataclass(frozen=True)
class CompiledPattern:
    """One compiled case-insensitive private pattern with its label."""

    label: str
    regex: re.Pattern[str]


@dataclass(frozen=True)
class SyncConfig:
    """Complete public-sync configuration for building and scanning."""

    identity: PublicIdentity | None
    mailmap_entries: tuple[MailmapEntry, ...]
    mailmap_raw: str
    replacements: tuple[ReplacementRule, ...]
    dropped_paths: tuple[str, ...]
    extra_patterns: tuple[ReplacementRule, ...]
    allowed_home_names: tuple[str, ...] = DEFAULT_ALLOWED_HOME_NAMES
    allowed_email_domains: tuple[str, ...] = DEFAULT_ALLOWED_EMAIL_DOMAINS
    allowed_gitleaks_secrets: tuple[str, ...] = ()


def _mask_segment(segment: str) -> str:
    if len(segment) <= 4:
        return "***"
    if len(segment) <= 8:
        return segment[:2] + "…"
    return segment[:4] + "…"


def mask_value(raw: str) -> str:
    """Mask a matched sensitive string so reports never emit raw values.

    Args:
        raw: Matched text to mask.

    Returns:
        Short masked representation without full emails or secrets.
    """
    cleaned = raw.strip()
    if not cleaned:
        return "***"
    if "@" in cleaned:
        local_part, domain = cleaned.split("@", 1)
        return f"{_mask_segment(local_part)}@{_mask_segment(domain)}"
    return _mask_segment(cleaned)


def _iter_active_lines(text: str) -> list[tuple[int, str]]:
    active: list[tuple[int, str]] = []
    for line_number, raw_line in enumerate(text.splitlines(), start=1):
        stripped = raw_line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        active.append((line_number, stripped))
    return active


def parse_mailmap(text: str) -> tuple[MailmapEntry, ...]:
    """Parse git mailmap lines into structured entries.

    Args:
        text: Contents of a git mailmap file.

    Returns:
        Tuple of parsed mailmap entries.

    Raises:
        ConfigError: If any non-comment line is malformed.
    """
    entries: list[MailmapEntry] = []
    for line_number, line in _iter_active_lines(text):
        match = _MAILMAP_LINE.match(line)
        if not match:
            raise ConfigError(f"invalid mailmap line {line_number}")
        entries.append(
            MailmapEntry(
                new_name=(match.group("new_name") or "").strip(),
                new_email=match.group("new_email").strip(),
                old_name=(match.group("old_name") or "").strip(),
                old_email=match.group("old_email").strip(),
            )
        )
    return tuple(entries)


def _parse_pattern_side(raw_pattern: str, line_number: int) -> tuple[str, bool]:
    """Split a pattern prefix (regex:/literal:) and validate regex syntax."""
    if raw_pattern.startswith("regex:"):
        pattern = raw_pattern[6:]
        is_regex = True
    elif raw_pattern.startswith("literal:"):
        pattern = raw_pattern[8:]
        is_regex = False
    else:
        pattern = raw_pattern
        is_regex = False
    if not pattern:
        raise ConfigError(f"empty pattern at line {line_number}")
    if is_regex:
        try:
            re.compile(pattern, re.IGNORECASE)
        except re.error as exc:
            raise ConfigError(f"invalid regex at line {line_number}: {exc}") from exc
    return pattern, is_regex


def parse_replacements(text: str) -> tuple[ReplacementRule, ...]:
    """Parse git-filter-repo replacement rules (``left==>right``).

    Args:
        text: Contents of a replacements file.

    Returns:
        Tuple of parsed replacement rules in file order.

    Raises:
        ConfigError: If a line lacks ``==>`` or has an invalid regex.
    """
    rules: list[ReplacementRule] = []
    for line_number, line in _iter_active_lines(text):
        if "==>" not in line:
            raise ConfigError(f"replacement line {line_number} missing '==>'")
        left, right = line.split("==>", 1)
        pattern, is_regex = _parse_pattern_side(left, line_number)
        rules.append(ReplacementRule(pattern=pattern, replacement=right, is_regex=is_regex))
    return tuple(rules)


def parse_extra_patterns(text: str) -> tuple[ReplacementRule, ...]:
    """Parse extra scan-only patterns (one pattern or ``left==>right`` per line).

    Args:
        text: Contents of a pattern file.

    Returns:
        Tuple of parsed pattern rules.

    Raises:
        ConfigError: If a pattern is empty or has an invalid regex.
    """
    rules: list[ReplacementRule] = []
    for line_number, line in _iter_active_lines(text):
        left = line.split("==>", 1)[0] if "==>" in line else line
        pattern, is_regex = _parse_pattern_side(left, line_number)
        rules.append(ReplacementRule(pattern=pattern, replacement="", is_regex=is_regex))
    return tuple(rules)


def parse_dropped_paths(text: str) -> tuple[str, ...]:
    """Parse paths dropped from history (one repo-relative path per line).

    Args:
        text: Contents of a dropped-paths file.

    Returns:
        Normalized repo-relative paths.
    """
    paths: list[str] = []
    for _, line in _iter_active_lines(text):
        normalized = line.lstrip("/")
        if normalized:
            paths.append(normalized)
    return tuple(paths)


def _string_list(payload: dict[str, Any], key: str, default: tuple[str, ...]) -> tuple[str, ...]:
    raw_value: Any = payload.get(key)
    if raw_value is None:
        return default
    if not isinstance(raw_value, list):
        raise ConfigError(f"identity.json field {key!r} must be a list of strings")
    items = cast(list[Any], raw_value)
    if not all(isinstance(item, str) for item in items):
        raise ConfigError(f"identity.json field {key!r} must be a list of strings")
    return tuple(cast(list[str], items))


def _identity_pairs(payload: dict[str, Any]) -> tuple[tuple[str, str], ...]:
    """Extract optional extra allowed (name, email) commit identities from JSON."""
    raw_value: Any = payload.get("allowed_identities", [])
    if not isinstance(raw_value, list):
        raise ConfigError("identity.json field 'allowed_identities' must be a list")
    pairs: list[tuple[str, str]] = []
    for raw_item in cast(list[Any], raw_value):
        if not isinstance(raw_item, dict):
            raise ConfigError("allowed_identities entries must be objects with name and email")
        entry = cast(dict[str, Any], raw_item)
        entry_name = entry.get(NAME_FIELD)
        entry_email = entry.get(EMAIL_FIELD)
        if not isinstance(entry_name, str) or not isinstance(entry_email, str) or not entry_name or not entry_email:
            raise ConfigError("allowed_identities entries require non-empty string name and email")
        pairs.append((entry_name, entry_email))
    return tuple(pairs)


def load_identity(path: Path) -> PublicIdentity:
    """Load and validate ``identity.json``.

    Args:
        path: Path to the JSON identity configuration file.

    Returns:
        Parsed ``PublicIdentity``.

    Raises:
        ConfigError: If the file cannot be read or contains invalid fields.
    """
    try:
        raw_payload: Any = json.loads(path.read_text(encoding=TEXT_ENCODING))
    except (OSError, json.JSONDecodeError) as exc:
        raise ConfigError(f"cannot read identity file {path}: {exc}") from exc
    if not isinstance(raw_payload, dict):
        raise ConfigError(f"identity file {path} must contain a JSON object")
    payload = cast(dict[str, Any], raw_payload)
    name = payload.get(NAME_FIELD)
    email = payload.get(EMAIL_FIELD)
    if not isinstance(name, str) or not name.strip():
        raise ConfigError("identity.json requires a non-empty 'name'")
    if not isinstance(email, str) or "@" not in email:
        raise ConfigError("identity.json requires a valid 'email'")
    return PublicIdentity(
        name=name.strip(),
        email=email.strip(),
        allowed_identities=_identity_pairs(payload),
        non_private_mailmap_emails=_string_list(payload, "non_private_mailmap_emails", ()),
        allowed_home_names=_string_list(payload, "allowed_home_names", DEFAULT_ALLOWED_HOME_NAMES),
        allowed_email_domains=_string_list(payload, "allowed_email_domains", DEFAULT_ALLOWED_EMAIL_DOMAINS),
        allowed_gitleaks_secrets=_string_list(payload, "allowed_gitleaks_secrets", ()),
    )


def _read_required_file(path: Path, label: str) -> str:
    if not path.is_file():
        raise ConfigError(f"missing required {label} file: {path}")
    try:
        return path.read_text(encoding=TEXT_ENCODING)
    except OSError as exc:
        raise ConfigError(f"cannot read {label} file {path}: {exc}") from exc


def load_config(config_dir: Path) -> SyncConfig:
    """Load a full public-sync configuration directory.

    Args:
        config_dir: Directory containing identity.json, mailmap, replacements.txt,
            dropped-paths.txt, and optional extra-patterns.txt.

    Returns:
        Validated ``SyncConfig``.

    Raises:
        ConfigError: If any required file is missing or invalid.
    """
    if not config_dir.is_dir():
        raise ConfigError(f"config directory does not exist: {config_dir}")
    identity = load_identity(config_dir / IDENTITY_FILENAME)
    mailmap_raw = _read_required_file(config_dir / MAILMAP_FILENAME, MAILMAP_FILENAME)
    replacements_raw = _read_required_file(config_dir / REPLACEMENTS_FILENAME, "replacements")
    dropped_raw = _read_required_file(config_dir / DROPPED_PATHS_FILENAME, "dropped-paths")
    extra_path = config_dir / "extra-patterns.txt"
    extra_raw = extra_path.read_text(encoding=TEXT_ENCODING) if extra_path.is_file() else ""
    return SyncConfig(
        identity=identity,
        mailmap_entries=parse_mailmap(mailmap_raw),
        mailmap_raw=mailmap_raw,
        replacements=parse_replacements(replacements_raw),
        dropped_paths=parse_dropped_paths(dropped_raw),
        extra_patterns=parse_extra_patterns(extra_raw),
        allowed_home_names=identity.allowed_home_names,
        allowed_email_domains=identity.allowed_email_domains,
        allowed_gitleaks_secrets=identity.allowed_gitleaks_secrets,
    )


def _resolve_companion(explicit: Path | None, sibling_dir: Path, filename: str) -> Path | None:
    if explicit is not None:
        return explicit
    candidate = sibling_dir / filename
    return candidate if candidate.is_file() else None


def load_patterns_only(
    patterns_path: Path,
    identity_path: Path | None = None,
    mailmap_path: Path | None = None,
    dropped_paths_file: Path | None = None,
) -> SyncConfig:
    """Load a standalone pattern file (plus explicit or sibling companion files) for scanning.

    When ``identity_path``, ``mailmap_path``, or ``dropped_paths_file`` is omitted, any sibling
    ``identity.json``, ``mailmap``, or ``dropped-paths.txt`` in ``patterns_path.parent`` is
    loaded automatically so standalone scans of a saved private config directory stay self-contained.

    Args:
        patterns_path: Path to a pattern or replacements file.
        identity_path: Optional path to ``identity.json``.
        mailmap_path: Optional path to a git mailmap file.
        dropped_paths_file: Optional path to a dropped-paths list.

    Returns:
        ``SyncConfig`` suitable for ``scan_public_repo``.

    Raises:
        ConfigError: If the pattern file is missing, invalid, or empty.
    """
    patterns_raw = _read_required_file(patterns_path, "patterns")
    extra_patterns = parse_extra_patterns(patterns_raw)
    sibling_dir = patterns_path.parent
    resolved_identity = _resolve_companion(identity_path, sibling_dir, IDENTITY_FILENAME)
    resolved_mailmap = _resolve_companion(mailmap_path, sibling_dir, MAILMAP_FILENAME)
    resolved_dropped = _resolve_companion(dropped_paths_file, sibling_dir, DROPPED_PATHS_FILENAME)
    identity = load_identity(resolved_identity) if resolved_identity is not None else None
    mailmap_raw = _read_required_file(resolved_mailmap, MAILMAP_FILENAME) if resolved_mailmap is not None else ""
    mailmap_entries = parse_mailmap(mailmap_raw) if mailmap_raw else ()
    dropped_raw = _read_required_file(resolved_dropped, "dropped-paths") if resolved_dropped is not None else ""
    dropped_paths = parse_dropped_paths(dropped_raw) if dropped_raw else ()
    return SyncConfig(
        identity=identity,
        mailmap_entries=mailmap_entries,
        mailmap_raw=mailmap_raw,
        replacements=(),
        dropped_paths=dropped_paths,
        extra_patterns=extra_patterns,
        allowed_home_names=identity.allowed_home_names if identity else DEFAULT_ALLOWED_HOME_NAMES,
        allowed_email_domains=identity.allowed_email_domains if identity else DEFAULT_ALLOWED_EMAIL_DOMAINS,
        allowed_gitleaks_secrets=identity.allowed_gitleaks_secrets if identity else (),
    )


def _append_pattern(
    compiled: list[CompiledPattern],
    seen: set[tuple[bool, str]],
    rule: ReplacementRule,
    label: str,
) -> None:
    key = (rule.is_regex, rule.pattern.lower())
    if key in seen:
        return
    seen.add(key)
    expression = rule.pattern if rule.is_regex else re.escape(rule.pattern)
    compiled.append(CompiledPattern(label=label, regex=re.compile(expression, re.IGNORECASE)))


def compile_private_patterns(config: SyncConfig) -> tuple[CompiledPattern, ...]:
    """Compile all private patterns from replacements, mailmap, and extra patterns.

    Args:
        config: Loaded ``SyncConfig``.

    Returns:
        Deduplicated tuple of case-insensitive compiled patterns.

    Raises:
        ConfigError: If the resulting pattern list is empty.
    """
    compiled: list[CompiledPattern] = []
    seen: set[tuple[bool, str]] = set()
    non_private_emails = {
        email.lower() for email in (config.identity.non_private_mailmap_emails if config.identity else ())
    }
    for rule in (*config.replacements, *config.extra_patterns):
        _append_pattern(compiled, seen, rule, "private-pattern")
    for entry in config.mailmap_entries:
        if entry.old_email.lower() in non_private_emails:
            continue
        for token in (entry.old_name, entry.old_email):
            if token:
                _append_pattern(compiled, seen, ReplacementRule(token, "", False), "mailmap-identity")
    if not compiled:
        raise ConfigError("private pattern list is empty")
    return tuple(compiled)


def render_filter_repo_replacements(rules: tuple[ReplacementRule, ...]) -> str:
    """Render replacement rules into git-filter-repo input format.

    Args:
        rules: Replacement rules to format.

    Returns:
        Newline-terminated text suitable for ``--replace-text`` and ``--replace-message``.
    """
    lines: list[str] = []
    for rule in rules:
        prefix = "regex:" if rule.is_regex else "literal:"
        lines.append(f"{prefix}{rule.pattern}==>{rule.replacement}")
    return "\n".join(lines) + ("\n" if lines else "")
