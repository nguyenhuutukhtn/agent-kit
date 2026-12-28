#!/usr/bin/env python3
"""Compatibility entry point for quota readers and CLI."""

import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))

from agentkit.adapters.quota import AGY_POOLS, N_A_POOLS, collect_rows_uncached
from agentkit.adapters.quota.agy import agy_label, agy_rows
from agentkit.adapters.quota.claude import (
    claude_account_dirs,
    claude_account_newest_cache,
    claude_rows,
    refresh_claude_account,
    refresh_claude_accounts,
    write_claude_cache,
)
from agentkit.adapters.quota.codex import codex_rows
from agentkit.adapters.quota.common import (
    cache_dir,
    claude_cache_tag,
    fetch_json,
    iso_reset,
    na_row,
    now_utc,
    parse_limit_reset,
    resolve_claude_account,
    write_json_atomic,
)
from agentkit.adapters.quota.core import VERCEL_MIN_USD, account_minima, display, gate, load_registry, main, pool_order
from agentkit.adapters.quota.core import collect_rows as _collect_rows
from agentkit.adapters.quota.opencode_go import opencode_go_rows
from agentkit.adapters.quota.vercel import vercel_rows


__all__ = [
    "AGY_POOLS",
    "N_A_POOLS",
    "agy_label",
    "agy_rows",
    "claude_account_dirs",
    "claude_account_newest_cache",
    "claude_rows",
    "refresh_claude_account",
    "refresh_claude_accounts",
    "write_claude_cache",
    "codex_rows",
    "cache_dir",
    "claude_cache_tag",
    "fetch_json",
    "iso_reset",
    "na_row",
    "now_utc",
    "parse_limit_reset",
    "resolve_claude_account",
    "write_json_atomic",
    "VERCEL_MIN_USD",
    "account_minima",
    "display",
    "gate",
    "load_registry",
    "main",
    "pool_order",
    "opencode_go_rows",
    "vercel_rows",
    "collect_rows",
    "collect_rows_uncached",
]


def collect_rows(pools):
    """Collect quota rows using the patchable uncached reader.

    Args:
        pools: pool names to read.

    Returns:
        (rows, names of pools whose source failed).
    """
    return _collect_rows(pools, collect_rows_uncached)


if __name__ == "__main__":
    sys.exit(main())
