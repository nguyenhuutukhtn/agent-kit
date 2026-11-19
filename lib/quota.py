#!/usr/bin/env python3
"""Read quota snapshots for active model pools."""
from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import importlib.util
import json
import math
import re
import time
import tempfile
import contextlib
import io
import urllib.request
import urllib.error
import urllib.parse
import socket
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
    elif isinstance(value, str):
        value = dt.datetime.fromisoformat(value.replace("Z", "+00:00"))
    if value.tzinfo is None:
        value = value.replace(tzinfo=dt.timezone.utc)
    return value.astimezone(dt.timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z")


def parse_limit_reset(message: str) -> tuple[dt.datetime | None, str]:
    match = re.search(r"try again at\s+(\S+)", message, re.I)
    if not match:
        return None, "-"
    raw = match.group(1).rstrip('\'".,;)')
    try:
        parsed = dt.datetime.fromisoformat(raw.replace("Z", "+00:00"))
        if parsed.tzinfo is None:
            parsed = parsed.replace(tzinfo=dt.timezone.utc)
        return parsed, iso_reset(parsed)
    except Exception:
        return None, "-"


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
            active_hit_reset = None
            has_active_hit = False
            snapshot = None
            for line in lines:
                try:
                    obj = json.loads(line)
                except Exception:
                    continue
                if not isinstance(obj, dict):
                    continue
                if obj.get("type") == "event_msg":
                    p = obj.get("payload")
                    if isinstance(p, dict) and p.get("type") == "error":
                        msg = p.get("message")
                        if isinstance(msg, str) and "hit your usage limit" in msg.lower():
                            reset_dt, reset_str = parse_limit_reset(msg)
                            if reset_dt is not None and reset_dt <= now_utc():
                                pass
                            else:
                                has_active_hit = True
                                active_hit_reset = reset_str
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
            if has_active_hit:
                return [{"pool":"codex", "account":"-", "window":w, "remaining":0, "reset":active_hit_reset} for w in ("5h", "weekly")]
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


N_A_POOLS = ("deepseek", "glm", "luna-relay", "muse")
VERCEL_MIN_USD = 0.20


def cache_dir():
    return Path(os.environ.get("AGENT_KIT_CACHE") or Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache") / "agent-kit")


def resolve_claude_account(cfg_dir):
    """Normalize Claude config directory to (account, hash_key, is_default)."""
    if not cfg_dir:
        return "-", "default", True
    norm = os.path.realpath(os.path.expanduser(cfg_dir))
    default_dir = os.path.realpath(os.path.expanduser("~/.claude"))
    if norm == default_dir:
        return "-", "default", True
    raw_base = os.path.basename(os.path.normpath(cfg_dir))
    stripped = raw_base.lstrip(".") if len(raw_base) > 1 and raw_base.startswith(".") else raw_base
    return stripped or norm, norm, False


def claude_cache_tag(cfg_dir):
    account, key, is_default = resolve_claude_account(cfg_dir)
    tag = hashlib.sha256(key.encode("utf-8")).hexdigest()[:16]
    return account, tag, is_default


def na_row(pool):
    return {"pool": pool, "account": "-", "window": "-", "remaining": "n/a", "reset": "-"}


def claude_rows():
    root = cache_dir()
    if not root.exists():
        return [na_row("claude")]
    candidates = []
    legacy = root / "claude-rate.json"
    if legacy.is_file():
        candidates.append(legacy)
    for p in sorted(root.glob("claude-rate.*.json")):
        if p.is_file():
            candidates.append(p)
    if not candidates:
        return [na_row("claude")]

    accounts = {}
    newest_updated = None

    for path in candidates:
        try:
            data = json.loads(path.read_text(encoding="utf-8"))
            if not isinstance(data, dict):
                continue
            updated = data.get("updated")
            if isinstance(updated, bool) or not isinstance(updated, (int, float)) or not math.isfinite(updated):
                continue
            if newest_updated is None or updated > newest_updated:
                newest_updated = updated
            age = max(0, int(now_utc().timestamp() - updated))
            cfg = data.get("config_dir")
            if isinstance(cfg, str) and cfg:
                account, _, _ = resolve_claude_account(cfg)
            else:
                account = data.get("account")
                if not account or not isinstance(account, str):
                    name = path.name
                    if name in ("claude-rate.json", "claude-rate.default.json"):
                        account = "-"
                    elif name.startswith("claude-rate.") and name.endswith(".json"):
                        part = name[len("claude-rate."):-len(".json")]
                        account = "-" if part == "default" else part
                    else:
                        account = "-"
                elif account != "-":
                    account, _, _ = resolve_claude_account(account)
            account_rows = []
            for key, label in (("five_hour", "5h"), ("seven_day", "weekly")):
                try:
                    window = data[key]
                    used, reset = window["used_percentage"], window["resets_at"]
                    if isinstance(used, bool) or isinstance(reset, bool) or not isinstance(used, (int, float)) or not isinstance(reset, (int, float)) or not math.isfinite(used) or not math.isfinite(reset):
                        continue
                    if reset <= now_utc().timestamp():
                        continue
                    account_rows.append({"pool": "claude", "account": account, "window": label, "remaining": max(0, min(100, 100 - math.ceil(used))), "reset": iso_reset(reset), "age": age})
                except (KeyError, TypeError, ValueError, OverflowError, OSError):
                    continue
            if account_rows:
                if account not in accounts or updated > accounts[account]["updated"]:
                    accounts[account] = {"updated": updated, "rows": account_rows}
        except (OSError, ValueError, TypeError, KeyError, OverflowError):
            continue

    if not accounts:
        if newest_updated is not None:
            age_sec = max(0, int(now_utc().timestamp() - newest_updated))
            if age_sec < 3600:
                age_str = f"{age_sec // 60}m"
            elif age_sec < 48 * 3600:
                age_str = f"{age_sec // 3600}h"
            else:
                age_str = f"{age_sec // 86400}d"
            return [{"pool": "claude", "account": "-", "window": "-", "remaining": f"n/a (last snapshot {age_str} ago)", "reset": "-"}]
        return [na_row("claude")]

    rows = []
    for acc in sorted(accounts.keys(), key=lambda a: (0 if a == "-" else 1, a)):
        rows.extend(accounts[acc]["rows"])
    return rows or [na_row("claude")]


def vercel_rows():
    spec = importlib.util.spec_from_file_location("agentkit_provider", Path(__file__).resolve().parent / "provider.py")
    provider = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(provider)
    provider.BASE_KEY["quota"] = "api_key"
    try:
        with contextlib.redirect_stderr(io.StringIO()):
            profile = provider.read_profile("vercel", "agent-quota", "quota")
    except (SystemExit, Exception):
        return [na_row("vercel")]
    path = cache_dir() / "vercel-credits.json"
    balance = None
    try:
        cached = json.loads(path.read_text())
        age = time.time() - float(cached["read"])
        value = float(cached["balance"])
        if 0 <= age < 600 and math.isfinite(value): balance = value
    except (OSError, ValueError, TypeError, KeyError):
        pass
    if balance is None:
        try:
            url = os.environ.get("AGENT_KIT_VERCEL_CREDITS_URL", "https://ai-gateway.vercel.sh/v1/credits")
            request = urllib.request.Request(url, headers={"Authorization": "Bearer " + profile["api_key"]})
            if urllib.parse.urlsplit(url).hostname in ("127.0.0.1", "localhost"):
                opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
                response = opener.open(request, timeout=5)
            else:
                response = urllib.request.urlopen(request, timeout=5)
            with response:
                try:
                    balance = float(json.load(response)["balance"])
                    if not math.isfinite(balance): raise ValueError("invalid balance")
                except (ValueError, TypeError, KeyError, OverflowError):
                    raise RuntimeError("invalid balance") from None
        except urllib.error.HTTPError as exc:
            raise RuntimeError("http %d" % exc.code) from None
        except (socket.timeout, TimeoutError):
            raise RuntimeError("timed out") from None
        except urllib.error.URLError as exc:
            reason = "timed out" if isinstance(exc.reason, (socket.timeout, TimeoutError)) else "unreachable"
            raise RuntimeError(reason) from None
        except (OSError, ValueError):
            raise RuntimeError("unreachable") from None
        try:
            path.parent.mkdir(parents=True, exist_ok=True)
            fd, temp = tempfile.mkstemp(prefix=".vercel-credits-", dir=str(path.parent))
            try:
                with os.fdopen(fd, "w") as f: json.dump({"read": time.time(), "balance": balance}, f)
                os.replace(temp, path)
            finally:
                if os.path.exists(temp): os.unlink(temp)
        except OSError:
            pass
    return [{"pool": "vercel", "account": "-", "window": "balance", "remaining": "balance", "balance_usd": balance, "reset": "-"}]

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
        elif pool == "claude":
            rows.extend(claude_rows())
        elif pool == "vercel":
            try:
                rows.extend(vercel_rows())
            except RuntimeError as exc:
                errors.append(pool)
                rows.append({"pool":pool,"account":"-","window":"-","remaining":"error","reset":str(exc)})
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
    if selected and str(selected[0]["remaining"]).startswith("n/a"):
        return 0, None
    if selected and selected[0]["remaining"] == "balance":
        return (0, "-") if selected[0]["balance_usd"] >= VERCEL_MIN_USD else (4, None)
    passing = next((account for account, value in account_minima(rows, pool) if value >= pct), None)
    return (0, passing) if passing is not None else (4, None)


def display(row):
    if row["remaining"] == "balance":
        return f"{row['pool']} {row['account']} balance ${row['balance_usd']:.2f} {row['reset']}"
    if row["remaining"] == "not-logged-in":
        return f"{row['pool']} {row['account']} - not-logged-in -"
    if str(row["remaining"]).startswith("n/a"):
        return f"{row['pool']} - - {row['remaining']} -"
    if row["remaining"] == "error":
        return f"{row['pool']} - - error {row['reset']}"
    age_suffix = ""
    if row["pool"] == "claude" and isinstance(row.get("age"), (int, float)) and row["age"] >= 600:
        age_sec = int(row["age"])
        if age_sec < 3600:
            age_str = f"{age_sec // 60}m"
        elif age_sec < 48 * 3600:
            age_str = f"{age_sec // 3600}h"
        else:
            age_str = f"{age_sec // 86400}d"
        age_suffix = f" ({age_str} ago)"
    return f"{row['pool']} {row['account']} {row['window']} {row['remaining']}%{age_suffix} {row['reset']}"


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
