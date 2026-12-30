"""Public-release history rewrite, privacy scanner, and pre-publication guard."""

from __future__ import annotations

from agentkit.public.builder import BuildError, BuildResult, build_public_repo
from agentkit.public.config import ConfigError, PublicIdentity, SyncConfig, load_config, load_patterns_only
from agentkit.public.guard import (
    GuardResult,
    apply_override,
    format_guard_findings,
    resolve_guard_dir,
    scan_commit_range,
    scan_pre_push,
    scan_staged,
    scan_text_surfaces,
)
from agentkit.public.hooks import HookInstallResult, install_guard_hooks, resolve_hooks_dir
from agentkit.public.scanner import Finding, ScanError, ScanOptions, ScanResult, scan_public_repo

__all__ = [
    "BuildError",
    "BuildResult",
    "ConfigError",
    "Finding",
    "GuardResult",
    "HookInstallResult",
    "PublicIdentity",
    "ScanError",
    "ScanOptions",
    "ScanResult",
    "SyncConfig",
    "apply_override",
    "build_public_repo",
    "format_guard_findings",
    "install_guard_hooks",
    "load_config",
    "load_patterns_only",
    "resolve_guard_dir",
    "resolve_hooks_dir",
    "scan_commit_range",
    "scan_pre_push",
    "scan_public_repo",
    "scan_staged",
    "scan_text_surfaces",
]
