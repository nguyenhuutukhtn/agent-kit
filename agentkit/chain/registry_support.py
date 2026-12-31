"""Small registry helpers shared by the legacy registry module."""

from __future__ import annotations

import datetime
import json
import os
from collections.abc import Callable
from typing import Any, cast

from agentkit.shared import chain_state


def is_chain_record_file(name: str) -> bool:
    """Return True for a chain registry file name.

    Args:
        name: File basename in the chains directory.
    """
    return name.endswith(chain_state.JSON_SUFFIX) and not name.endswith(
        (chain_state.PIPELINE_SUFFIX, chain_state.CHECK_SUFFIX)
    )


def owned_run_ids(ident: str) -> tuple[str, str, str]:
    """Return the run IDs that agent-chain launches for one chain ID.

    Args:
        ident: Chain identifier.
    """
    return (ident, ident + "-review", ident + "-test")


def registry_now() -> datetime.datetime:
    """Return the current timezone-aware UTC datetime."""
    return datetime.datetime.now(datetime.UTC)


def registry_elapsed(start: object) -> int:
    """Return whole seconds since an ISO timestamp, or 0 when invalid.

    Args:
        start: Start timestamp value.
    """
    try:
        return max(0, int((registry_now() - datetime.datetime.fromisoformat(str(start))).total_seconds()))
    except (ValueError, TypeError):
        return 0


def reset_admitted_pipeline(ident: str, directory: str, update_top: Callable[..., object]) -> None:
    """Reset an existing pipeline record to running when admitting a relaunch.

    Args:
        ident: Chain identifier.
        directory: Directory holding chain records.
        update_top: Pipeline top-level update function.
    """
    if os.path.exists(chain_state.pipeline_path(ident, directory)):
        update_top(ident, state=chain_state.RUNNING, reason=None)


def entry_flags(ident: str, directory: str) -> tuple[bool, bool, bool]:
    """Return fix_ran, verify_passed and coder_failed flags from a chain entry file.

    Args:
        ident: Chain identifier.
        directory: Directory holding chain records.
    """
    try:
        with open(os.path.join(directory, ident + ".entry"), encoding=chain_state.TEXT_ENCODING) as handle:
            entry = json.load(handle)
            return (
                entry.get("fix_ran") is True,
                entry.get("verify_passed", True) is not False,
                entry.get("coder_failed") is True,
            )
    except (OSError, ValueError, AttributeError):
        return False, True, False


def record_account(record: dict[str, object], runstatus: Any) -> str:
    """Return the quota account recorded directly or by a live run record.

    Args:
        record: Chain registry record.
        runstatus: Legacy runstatus module.
    """
    account = record.get("account")
    if isinstance(account, str) and account:
        return account
    run: object = runstatus.read_record(record["id"])
    if isinstance(run, dict):
        row = cast(dict[str, Any], run)
        if runstatus.derive(row) == chain_state.RUNNING and isinstance(row.get("account"), str):
            return cast(str, row["account"])
    return ""
