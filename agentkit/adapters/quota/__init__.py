"""Quota readers and their shared row interface."""

from collections.abc import Callable
from typing import NamedTuple

from . import agy, claude, codex, opencode_go, vercel
from .common import QuotaRow, na_row


class QuotaSource(NamedTuple):
    """One provider: the pools it serves, its reader, and how reader errors surface.

    error_mode: "none" re-raises, "runtime" turns RuntimeError into an error row, "all" turns any exception into one.
    """

    pools: tuple[str, ...]
    read: Callable[[], list[QuotaRow]]
    error_mode: str = "none"


SOURCES = (
    QuotaSource(("codex",), codex.codex_rows),
    QuotaSource(("claude",), claude.claude_rows),
    QuotaSource(("opencode-go",), opencode_go.opencode_go_rows),
    QuotaSource(("vercel",), vercel.vercel_rows, "runtime"),
    QuotaSource(("agy-gemini", "agy-claude"), agy.agy_rows, "all"),
)
N_A_POOLS = ("deploy", "opencode-free", "deepseek", "glm", "luna-relay", "muse")
AGY_POOLS = ("agy-gemini", "agy-claude")


Snapshot = tuple[list[QuotaRow], str | None]


def error_row(pool: str, message: str) -> QuotaRow:
    """Build the error row of a pool.

    Args:
        pool: quota pool name.
        message: error text shown in the reset column.
    """
    return {"pool": pool, "account": "-", "window": "-", "remaining": "error", "reset": message}


def read_source(source: QuotaSource) -> Snapshot:
    """Run one reader.

    Args:
        source: provider to read.

    Returns:
        (rows, None) on success, or ([], message) when the source's error_mode absorbs the failure.
    """
    try:
        return source.read(), None
    except Exception as exc:
        if source.error_mode == "none" or (source.error_mode == "runtime" and not isinstance(exc, RuntimeError)):
            raise
        return [], (str(exc)[:120].replace("\n", " ") if source.error_mode == "all" else str(exc))


def pool_rows(pool: str, source: QuotaSource, snapshot: Snapshot) -> list[QuotaRow]:
    """Select the rows of one pool from its source snapshot.

    Args:
        pool: quota pool name.
        source: provider serving the pool.
        snapshot: result of read_source.
    """
    found, error = snapshot
    if error is not None:
        return [error_row(pool, error)]
    if len(source.pools) > 1:
        return [row for row in found if row["pool"] == pool]
    if pool == "codex" and not found:
        return [na_row(pool)]
    return found


def collect_rows_uncached(pools: list[str]) -> tuple[list[QuotaRow], list[str]]:
    """Collect rows and source errors, reading shared sources once per call.

    Args:
        pools: pool names to read, in output order.

    Returns:
        (rows, names of pools whose source failed).
    """
    rows: list[QuotaRow] = []
    errors: list[str] = []
    snapshots: dict[QuotaSource, Snapshot] = {}
    for pool in pools:
        if pool in N_A_POOLS:
            rows.append(na_row(pool))
            continue
        source = next((candidate for candidate in SOURCES if pool in candidate.pools), None)
        if source is None:
            continue
        if source not in snapshots:
            snapshots[source] = read_source(source)
        if snapshots[source][1] is not None:
            errors.append(pool)
        rows.extend(pool_rows(pool, source, snapshots[source]))
    return rows, errors
