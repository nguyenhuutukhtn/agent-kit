"""Quota orchestration: pool order, per-run cache, minima, gate, display and the CLI."""

from __future__ import annotations

import argparse
import importlib.util
import json
import os
import sys
from collections.abc import Callable, Sequence
from pathlib import Path

from . import collect_rows_uncached
from .claude import age_text
from .common import LIB_DIR, JsonDict, QuotaRow, as_dict

VERCEL_MIN_USD = 0.20


class RegistryLoadError(Exception):
    """The model registry could not be loaded."""


CollectRows = Callable[[list[str]], tuple[list[QuotaRow], list[str]]]


def load_registry() -> JsonDict:
    """Load the model registry through lib/models.py (loaded by path, stdlib only)."""
    spec = importlib.util.spec_from_file_location("agentkit_models", LIB_DIR / "models.py")
    if spec is None or spec.loader is None:
        raise ImportError("lib/models.py is not loadable")
    module = importlib.util.module_from_spec(spec)
    sys.path.insert(0, str(LIB_DIR))
    try:
        spec.loader.exec_module(module)
        return module.load_registry()
    except Exception as exc:
        raise RegistryLoadError(str(exc)) from exc
    finally:
        sys.path.pop(0)


def pool_order(data: JsonDict) -> list[str]:
    """List the quota pools of active models in routing order.

    Args:
        data: model registry.
    """
    names: list[str] = []
    for models in data["routing"].values():
        names.extend(models)
    names.extend(key[6:] for key in data if key.startswith("model."))
    result: list[str] = []
    seen_models: set[str] = set()
    seen_pools: set[str] = set()
    for name in names:
        if name in seen_models or "model." + name not in data:
            continue
        seen_models.add(name)
        model = data["model." + name]
        pool = model["quota_pool"]
        if model["effective_status"] == "active" and pool not in seen_pools:
            result.append(pool)
            seen_pools.add(pool)
    return result


def load_run_cache(path: str) -> JsonDict:
    """Load the per-run quota cache (empty when missing or invalid).

    Args:
        path: cache file or directory holding quota.json.
    """
    try:
        return as_dict(json.loads(Path(path).read_text())) or {}
    except (OSError, ValueError):
        return {}


def collect_rows(pools: list[str], collect_uncached: CollectRows | None = None) -> tuple[list[QuotaRow], list[str]]:
    """Run collect_rows_uncached, reusing per-pool results from AGENT_KIT_QUOTA_CACHE (one orient run).

    Args:
        pools: pool names to read.
        collect_uncached: reader override; defaults to collect_rows_uncached.

    Returns:
        (rows, names of pools whose source failed).
    """
    collect_uncached = collect_uncached or collect_rows_uncached
    path = os.environ.get("AGENT_KIT_QUOTA_CACHE")
    if not path:
        return collect_uncached(pools)
    if os.path.isdir(path):
        path = os.path.join(path, "quota.json")
    cache = load_run_cache(path)
    missing = [pool for pool in pools if pool not in cache]
    if missing:
        got_rows, got_errors = collect_uncached(missing)
        for pool in missing:
            cache[pool] = {"rows": [row for row in got_rows if row["pool"] == pool], "error": pool in got_errors}
        try:
            temp_path = f"{path}.{os.getpid()}.tmp"
            Path(temp_path).write_text(json.dumps(cache))
            os.replace(temp_path, path)
        except OSError:
            pass
    rows = [row for pool in pools for row in cache[pool]["rows"]]
    return rows, [pool for pool in pools if cache[pool]["error"]]


def account_minima(rows: list[QuotaRow], pool: str) -> list[tuple[str, int]]:
    """Find the lowest remaining percentage per account of a pool.

    Args:
        rows: quota rows.
        pool: pool name.

    Returns:
        (account, lowest remaining) in row order; numeric rows only.
    """
    result: list[tuple[str, int]] = []
    for row in rows:
        remaining = row["remaining"]
        if row["pool"] != pool or not isinstance(remaining, int):
            continue
        for index, (account, value) in enumerate(result):
            if account == row["account"]:
                result[index] = (account, min(value, remaining))
                break
        else:
            result.append((row["account"], remaining))
    return result


def quota_eligible(windows: Sequence[int], floor: int) -> bool:
    """Report whether an account's quota windows meet the pool floor.

    Args:
        windows: remaining percentages of the account's quota windows.
        floor: configured minimum percentage.

    Returns:
        True when every window is above zero and at least floor.
    """
    return bool(windows) and all(value > 0 and value >= floor for value in windows)


def gate(rows: list[QuotaRow], pool: str, minimum_percent: int) -> tuple[int, str | None]:
    """Decide whether a pool may run.

    Args:
        rows: quota rows.
        pool: pool name.
        minimum_percent: lowest acceptable remaining percentage per account.

    Returns:
        (0, passing account or None) when the pool may run, (4, None) when every account is below the minimum.
    """
    selected = [row for row in rows if row["pool"] == pool]
    if selected and str(selected[0]["remaining"]).startswith("n/a"):
        return 0, None
    if selected and selected[0]["remaining"] == "balance":
        return (0, "-") if selected[0].get("balance_usd", 0.0) >= VERCEL_MIN_USD else (4, None)
    by_account: dict[str, list[int]] = {}
    for row in selected:
        remaining = row["remaining"]
        if isinstance(remaining, int):
            by_account.setdefault(row["account"], []).append(remaining)
    for account, windows in by_account.items():
        if quota_eligible(windows, minimum_percent):
            return 0, account
    return 4, None


def display(row: QuotaRow) -> str:
    """Format one row as a text line.

    Args:
        row: quota row.
    """
    remaining = row["remaining"]
    if remaining == "balance":
        return f"{row['pool']} {row['account']} balance ${row.get('balance_usd', 0.0):.2f} {row['reset']}"
    if remaining == "not-logged-in":
        return f"{row['pool']} {row['account']} - not-logged-in -"
    if str(remaining).startswith("n/a"):
        return f"{row['pool']} - - {remaining} -"
    if remaining == "error":
        return f"{row['pool']} - - error {row['reset']}"
    age_suffix = ""
    age = row.get("age")
    if row["pool"] in ("claude", "opencode-go") and age is not None and age >= 600:
        age_suffix = f" ({age_text(int(age))} ago)"
    return f"{row['pool']} {row['account']} {row['window']} {remaining}%{age_suffix} {row['reset']}"


def print_rows(rows: list[QuotaRow], as_json: bool) -> None:
    """Print rows as JSON or text lines.

    Args:
        rows: quota rows.
        as_json: print one JSON array instead of text lines.
    """
    if as_json:
        print(json.dumps(rows))
        return
    for row in rows:
        print(display(row))


def parse_gate_percent(text: str) -> int | None:
    """Parse a gate percentage.

    Args:
        text: command-line value.

    Returns:
        The integer in 0..100, or None when invalid.
    """
    try:
        percent = int(text)
    except ValueError:
        return None
    return percent if 0 <= percent <= 100 else None


def run_gate(rows: list[QuotaRow], pool: str, percent: int, as_json: bool) -> int:
    """Print the rows of a gated pool and return its gate status.

    Args:
        rows: quota rows of the checked pools.
        pool: gated pool.
        percent: minimum remaining percentage.
        as_json: print JSON instead of text.
    """
    status, passing = gate(rows, pool, percent)
    rows = [row for row in rows if row["pool"] == pool]
    if status == 0 and passing is not None:
        rows = [row for row in rows if row["account"] == passing]
    print_rows(rows, as_json)
    return status


def main(argv: list[str] | None = None) -> int:
    """Run the agent-quota CLI.

    Args:
        argv: arguments without the program name; None reads sys.argv.

    Returns:
        Exit code: 0 ok, 2 usage, 3 registry or source error, 4 gate below minimum.
    """
    parser = argparse.ArgumentParser()
    parser.add_argument("--pool")
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--gate", nargs=2, metavar=("POOL", "PCT"))
    args = parser.parse_args(argv)
    try:
        pools = pool_order(load_registry())
    except RegistryLoadError as exc:
        print(f"quota registry error: {str(exc)[:120]}", file=sys.stderr)
        return 3
    selected: str | None = args.gate[0] if args.gate else args.pool
    percent = None
    if args.gate:
        percent = parse_gate_percent(args.gate[1])
        if percent is None:
            return 2
    if selected and selected not in pools:
        return 2
    rows, errors = collect_rows([selected] if selected else pools)
    if selected and percent is not None and not errors:
        return run_gate(rows, selected, percent, args.json)
    print_rows(rows, args.json)
    return 3 if errors and args.gate else 0
