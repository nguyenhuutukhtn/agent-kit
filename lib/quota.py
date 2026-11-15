#!/usr/bin/env python3
"""Read quota snapshots for active model pools."""
from __future__ import annotations

import argparse
import datetime as dt
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys


def load_registry():
    here = Path(__file__).resolve().parent
    spec = importlib.util.spec_from_file_location("agentkit_models", here / "models.py")
    module = importlib.util.module_from_spec(spec)
    sys.path.insert(0, str(here))
    try:
        spec.loader.exec_module(module)
        return module.load_registry()
    finally:
        sys.path.pop(0)


def pool_order(data):
    names = []
    for models in data["routing"].values():
        names.extend(models)
    names.extend(k[6:] for k in data if k.startswith("model."))
    result = []
    seen_models = set()
    seen_pools = set()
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


def now_utc():
    text = os.environ.get("AGENT_KIT_NOW")
    value = dt.datetime.fromisoformat(text.replace("Z", "+00:00")) if text else dt.datetime.now(dt.timezone.utc)
    if value.utcoffset() is None:
        raise ValueError("AGENT_KIT_NOW must include a timezone")
    return value.astimezone(dt.timezone.utc)


def iso_reset(value):
    if isinstance(value, (int, float)):
        value = dt.datetime.fromtimestamp(value, dt.timezone.utc)
    return value.astimezone(dt.timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z")


def codex_rows():
    root = Path(os.environ.get("AGENT_QUOTA_CODEX_DIR", str(Path.home() / ".codex/sessions")))
    files = sorted(root.glob("**/rollout-*.jsonl"), key=lambda p: p.stat().st_mtime, reverse=True)[:400]
    for path in files:
        try:
            lines = path.read_text(errors="replace").splitlines()
            if not lines:
                continue
            meta = json.loads(lines[0])
            if not isinstance(meta, dict):
                continue
            payload = meta.get("payload") if isinstance(meta.get("payload"), dict) else {}
            # Real session_meta nests the provider in payload; relay (e.g. luna-relay) sessions are skipped.
            if payload.get("model_provider", meta.get("model_provider")) != "openai":
                continue
            content = "\n".join(lines)
            if "hit your usage limit" in content.lower():
                reset = "-"
                import re
                found = re.search(r"try again at\s+([^\s.,]+)", content, re.I)
                if found:
                    reset = found.group(1)
                return [{"pool":"codex", "account":"-", "window":w, "remaining":0, "reset":reset} for w in ("5h", "weekly")]
            snapshot = None
            for line in lines:
                try:
                    obj = json.loads(line)
                except Exception:
                    continue
                def find(value):
                    if isinstance(value, dict):
                        if isinstance(value.get("rate_limits"), dict):
                            return value["rate_limits"]
                        for v in value.values():
                            got = find(v)
                            if got is not None:
                                return got
                    elif isinstance(value, list):
                        for v in value:
                            got = find(v)
                            if got is not None:
                                return got
                    return None
                got = find(obj)
                if got is not None and any(isinstance(got.get(k), dict) and got[k].get("window_minutes") for k in ("primary", "secondary")):
                    snapshot = got
            if snapshot is None:
                continue
            rows = []
            for key in ("primary", "secondary"):
                win = snapshot.get(key)
                if not isinstance(win, dict) or not win.get("window_minutes"):
                    continue
                minutes = win["window_minutes"]
                label = "5h" if minutes == 300 else "weekly" if minutes == 10080 else f"{minutes}m"
                remaining = max(0, min(100, int(100 - float(win.get("used_percent") or 0))))
                reset_at = win.get("resets_at")
                reset = "-"
                if reset_at:
                    if float(reset_at) <= now_utc().timestamp():
                        remaining = 100
                    reset = iso_reset(dt.datetime.fromtimestamp(float(reset_at), dt.timezone.utc))
                rows.append({"pool":"codex", "account":"-", "window":label, "remaining":remaining, "reset":reset})
            if rows:
                return rows
        except (OSError, ValueError, TypeError):
            continue
    return []


def agy_rows():
    command = os.environ.get("AGENT_QUOTA_AGY", "agent-agy")
    result = subprocess.run([command, "--quota", "--account", "all"], text=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    # --account all exits 1 when one account is not logged in; its output is still complete.
    if result.returncode and "== " not in result.stdout:
        raise RuntimeError((result.stderr.strip() or f"agent-agy exited {result.returncode}")[:120])
    rows = []
    account = None
    mapping = {"Gemini Models":"agy-gemini", "Claude and GPT models":"agy-claude", "Gemini 4 Argon":"agy-gemini"}
    for line in result.stdout.splitlines():
        if line.startswith("== "):
            header = line[3:]
            account = header.split(":", 1)[0]
            if header.endswith(": not logged in"):
                for pool in ("agy-gemini", "agy-claude"):
                    rows.append({"pool":pool, "account":account, "window":"-", "remaining":"not-logged-in", "reset":"-"})
            continue
        fields = line.split("\t")
        if len(fields) < 4 or account is None:
            continue
        family, _, percent, reset = fields[:4]
        pool = mapping.get(family)
        if not pool:
            continue
        window = "argon-weekly" if family == "Gemini 4 Argon" else "weekly" if "Weekly" in fields[1] else "5h" if "Five Hour" in fields[1] else None
        if window:
            try:
                remaining = int(float(percent.rstrip("%")))
            except ValueError:
                continue
            rows.append({"pool":pool, "account":account, "window":window, "remaining":remaining, "reset":reset})
    return rows


N_A_POOLS = ("deepseek", "vercel", "glm", "luna-relay", "muse", "claude")
AGY_POOLS = ("agy-gemini", "agy-claude")


def collect_rows(pools):
    """Rows for pools, plus the pools whose source failed (one agy read at most)."""
    rows = []
    errors = []
    agy_snapshot = None
    agy_error = None
    for pool in pools:
        if pool in N_A_POOLS:
            rows.append({"pool":pool,"account":"-","window":"-","remaining":"n/a","reset":"-"})
        elif pool in AGY_POOLS:
            if agy_snapshot is None and agy_error is None:
                try:
                    agy_snapshot = agy_rows()
                except Exception as exc:
                    agy_error = str(exc)[:120].replace("\n", " ")
            if agy_error is not None:
                errors.append(pool)
                rows.append({"pool":pool,"account":"-","window":"-","remaining":"error","reset":agy_error})
            else:
                rows.extend(r for r in agy_snapshot if r["pool"] == pool)
        elif pool == "codex":
            got = codex_rows()
            rows.extend(got or [{"pool":pool,"account":"-","window":"-","remaining":"n/a","reset":"-"}])
    return rows, errors


def account_minima(rows, pool):
    """(account, lowest remaining) per account of pool, in rows order; numeric rows only."""
    result = []
    for row in rows:
        if row["pool"] != pool or not isinstance(row["remaining"], int):
            continue
        for index, (account, value) in enumerate(result):
            if account == row["account"]:
                result[index] = (account, min(value, row["remaining"]))
                break
        else:
            result.append((row["account"], row["remaining"]))
    return result


def gate(rows, pool, pct):
    """(status, passing account or None): 0 when the pool may run, 4 when every account is below pct."""
    selected = [r for r in rows if r["pool"] == pool]
    if selected and selected[0]["remaining"] == "n/a":
        return 0, None
    passing = next((account for account, value in account_minima(rows, pool) if value >= pct), None)
    return (0, passing) if passing is not None else (4, None)


def display(row):
    if row["remaining"] == "not-logged-in":
        return f"{row['pool']} {row['account']} - not-logged-in -"
    if row["remaining"] == "n/a":
        return f"{row['pool']} - - n/a -"
    if row["remaining"] == "error":
        return f"{row['pool']} - - error {row['reset']}"
    return f"{row['pool']} {row['account']} {row['window']} {row['remaining']}% {row['reset']}"


def main(argv=None):
    parser = argparse.ArgumentParser()
    parser.add_argument("--pool")
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--gate", nargs=2, metavar=("POOL", "PCT"))
    args = parser.parse_args(argv)
    try:
        data = load_registry()
        pools = pool_order(data)
    except Exception as exc:
        print(f"quota registry error: {str(exc)[:120]}", file=sys.stderr)
        return 3
    if args.gate:
        selected = args.gate[0]
        try:
            pct = int(args.gate[1])
            if not 0 <= pct <= 100: raise ValueError()
        except ValueError:
            return 2
    else:
        selected = args.pool
        pct = None
    if selected and selected not in pools:
        return 2
    chosen = [selected] if selected else pools
    rows, errors = collect_rows(chosen)
    if args.gate and not errors:
        status, passing = gate(rows, selected, pct)
        rows = [r for r in rows if r["pool"] == selected]
        if status == 0 and passing is not None:
            rows = [r for r in rows if r["account"] == passing]
        if args.json: print(json.dumps(rows))
        else:
            for row in rows: print(display(row))
        return status
    if args.json:
        print(json.dumps(rows))
    else:
        for row in rows: print(display(row))
    return 3 if errors and args.gate else 0

if __name__ == "__main__":
    sys.exit(main())
