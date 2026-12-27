#!/usr/bin/env python3
"""Read quota snapshots for active model pools."""
from __future__ import annotations

import argparse
import concurrent.futures
import datetime as dt
import hashlib
import importlib.util
import json
import math
import re
import time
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


def agy_label(account):
    try:
        if account == "default":
            root = Path(os.environ.get("AGENT_AGY_LOG_DIR") or Path.home() / ".gemini/antigravity-cli/log")
            files = []
            for path in root.glob("*"):
                try:
                    files.append((path.stat().st_mtime, path))
                except OSError:
                    continue
            files.sort(key=lambda item: item[0], reverse=True)
            email = None
            for _, path in files[:20]:
                try:
                    with path.open("rb") as log:
                        log.seek(0, os.SEEK_END)
                        log.seek(max(0, log.tell() - 1024 * 1024))
                        tail = log.read(1024 * 1024).decode("utf-8", errors="replace")
                except OSError:
                    continue
                matches = re.findall(r"authenticated successfully as ([^\s]+@[^\s]+)", tail)
                if matches:
                    email = matches[-1]
                    break
        else:
            root = Path(os.environ.get("AGENT_AGY_ACCOUNTS_DIR") or Path.home() / ".config/agent-kit/agy-accounts")
            if account in (".", "..") or Path(account).name != account:
                return None
            email = json.loads((root / account / ".gemini/antigravity-cli/antigravity-oauth-token").read_text(encoding="utf-8")).get("id_token_email")
        if isinstance(email, str) and email.count("@") == 1:
            local, domain = email.split("@")
            if local and domain and not any(c.isspace() for c in email):
                return local
    except (OSError, ValueError, TypeError, AttributeError):
        pass
    return None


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
    labels = {}
    for row in rows:
        account = row["account"]
        if account not in labels:
            labels[account] = agy_label(account)
        if labels[account]:
            row["label"] = labels[account]
    return rows


N_A_POOLS = ("deploy", "opencode-free", "deepseek", "glm", "luna-relay", "muse")
VERCEL_MIN_USD = 0.20


def cache_dir():
    return Path(os.environ.get("AGENT_KIT_CACHE") or Path(os.environ.get("XDG_CACHE_HOME") or Path.home() / ".cache") / "agent-kit")


def write_json_atomic(path, data):
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        tmp = path.with_name(path.name + f".{os.getpid()}.tmp")
        tmp.write_text(json.dumps(data), encoding="utf-8")
        os.replace(tmp, path)
    except OSError: pass


def fetch_json(url, headers):
    request = urllib.request.Request(url, headers=headers)
    if urllib.parse.urlsplit(url).hostname in ("127.0.0.1", "localhost"):
        response = urllib.request.build_opener(urllib.request.ProxyHandler({})).open(request, timeout=5)
    else:
        response = urllib.request.urlopen(request, timeout=5)
    with response: return json.loads(response.read().decode("utf-8"))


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


def claude_account_dirs() -> list[str]:
    dirs = [os.path.expanduser("~/.claude")]
    accounts_path = os.environ.get("AGENT_KIT_CLAUDE_ACCOUNTS")
    if not accounts_path:
        accounts_path = os.path.expanduser("~/.config/claude-accounts/accounts.json")
    try:
        data = json.loads(Path(accounts_path).read_text(encoding="utf-8"))
        if isinstance(data, dict):
            for name, val in data.items():
                if isinstance(val, str) and val.strip():
                    dirs.append(os.path.expanduser(val))
    except (OSError, ValueError, TypeError):
        pass

    seen = set()
    result = []
    for d in dirs:
        rp = os.path.realpath(d)
        if rp not in seen:
            seen.add(rp)
            result.append(d)
    return result


def write_claude_cache(root: Path, tag: str, is_default: bool, snapshot: dict) -> None:
    write_json_atomic(root / f"claude-rate.{tag}.json", snapshot)
    if is_default:
        write_json_atomic(root / "claude-rate.json", snapshot)


def claude_account_newest_cache(cfg_dir: str, root: Path) -> float | None:
    account, tag, is_default = claude_cache_tag(cfg_dir)
    norm = os.path.realpath(os.path.expanduser(cfg_dir))
    candidates = [root / f"claude-rate.{tag}.json"]
    if is_default:
        candidates.extend([root / "claude-rate.json", root / "claude-rate.default.json"])
    newest = None
    for p in candidates:
        if p.is_file():
            try:
                data = json.loads(p.read_text(encoding="utf-8"))
                up = data.get("updated")
                if not isinstance(up, bool) and isinstance(up, (int, float)) and math.isfinite(up):
                    if newest is None or up > newest:
                        newest = float(up)
            except Exception:
                pass
    if root.is_dir():
        for p in root.glob("claude-rate.*.json"):
            if p in candidates or not p.is_file():
                continue
            try:
                data = json.loads(p.read_text(encoding="utf-8"))
                c = data.get("config_dir")
                if isinstance(c, str) and c:
                    matched = (os.path.realpath(os.path.expanduser(c)) == norm)
                else:
                    matched = (data.get("account") == account)
                if matched:
                    up = data.get("updated")
                    if not isinstance(up, bool) and isinstance(up, (int, float)) and math.isfinite(up):
                        if newest is None or up > newest:
                            newest = float(up)
            except Exception:
                pass
    return newest


def refresh_claude_account(cfg_dir: str, root: Path, now_ts: int) -> None:
    newest = claude_account_newest_cache(cfg_dir, root)
    if newest is not None and (now_ts - newest) < 600:
        return

    cred_path = Path(os.path.expanduser(cfg_dir)) / ".credentials.json"
    if not cred_path.is_file():
        return
    try:
        cred_data = json.loads(cred_path.read_text(encoding="utf-8"))
    except Exception:
        return
    if not isinstance(cred_data, dict):
        return
    oauth = cred_data.get("claudeAiOauth")
    if not isinstance(oauth, dict):
        return
    token = oauth.get("accessToken")
    if not isinstance(token, str) or not token:
        return
    expires_at = oauth.get("expiresAt")
    if isinstance(expires_at, bool) or not isinstance(expires_at, (int, float)) or not math.isfinite(expires_at):
        return
    if (expires_at / 1000.0) <= now_ts:
        return

    try:
        payload = fetch_json(
            os.environ.get("AGENT_KIT_CLAUDE_USAGE_URL", "https://api.anthropic.com/api/oauth/usage"),
            {"Authorization": f"Bearer {token}", "Accept": "application/json", "anthropic-beta": "oauth-2025-04-20"},
        )
    except Exception:
        return

    if not isinstance(payload, dict):
        return

    account, tag, is_default = claude_cache_tag(cfg_dir)
    snapshot = {
        "updated": now_ts,
        "account": account,
        "config_dir": cfg_dir,
        "source": "api",
    }
    windows_found = False
    for key in ("five_hour", "seven_day"):
        if key not in payload or not isinstance(payload[key], dict):
            continue
        win = payload[key]
        util = win.get("utilization")
        if isinstance(util, bool) or not isinstance(util, (int, float)) or not math.isfinite(util):
            continue
        reset_raw = win.get("resets_at")
        reset_epoch = None
        if isinstance(reset_raw, str):
            try:
                parsed = dt.datetime.fromisoformat(reset_raw.replace("Z", "+00:00"))
                if parsed.tzinfo is None:
                    parsed = parsed.replace(tzinfo=dt.timezone.utc)
                reset_epoch = int(parsed.timestamp())
            except Exception:
                continue
        elif isinstance(reset_raw, (int, float)) and not isinstance(reset_raw, bool) and math.isfinite(reset_raw):
            reset_epoch = int(reset_raw)
        elif reset_raw is not None:
            continue
        snapshot[key] = {"used_percentage": util, "resets_at": reset_epoch}
        windows_found = True

    if windows_found:
        write_claude_cache(root, tag, is_default, snapshot)


def refresh_claude_accounts(root: Path, now_ts: int) -> None:
    dirs = claude_account_dirs()
    if not dirs:
        return
    if len(dirs) == 1:
        refresh_claude_account(dirs[0], root, now_ts)
        return
    with concurrent.futures.ThreadPoolExecutor(max_workers=min(len(dirs), 8)) as executor:
        futures = [executor.submit(refresh_claude_account, d, root, now_ts) for d in dirs]
        concurrent.futures.wait(futures, timeout=6)


def claude_rows():
    root = cache_dir()
    now_ts = int(now_utc().timestamp())
    refresh_claude_accounts(root, now_ts)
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
                    if isinstance(used, bool) or not isinstance(used, (int, float)) or not math.isfinite(used):
                        continue
                    if reset is not None:
                        if isinstance(reset, bool) or not isinstance(reset, (int, float)) or not math.isfinite(reset):
                            continue
                    if reset is not None and reset <= now_utc().timestamp():
                        remaining = 100
                        reset_str = "-"
                    elif reset is None:
                        remaining = max(0, min(100, 100 - math.ceil(used)))
                        reset_str = "-"
                    else:
                        remaining = max(0, min(100, 100 - math.ceil(used)))
                        reset_str = iso_reset(reset)
                    account_rows.append({"pool": "claude", "account": account, "window": label, "remaining": remaining, "reset": reset_str, "age": age})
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
        write_json_atomic(path, {"read": time.time(), "balance": balance})
    return [{"pool": "vercel", "account": "-", "window": "balance", "remaining": "balance", "balance_usd": balance, "reset": "-"}]


def opencode_go_rows():
    try:
        key = (json.loads(Path(os.environ.get("AGENT_KIT_OPENCODE_AUTH") or Path.home() / ".local/share/opencode/auth.json").read_text(encoding="utf-8")).get("opencode-go") or {}).get("key")
    except (OSError, ValueError, TypeError, AttributeError):
        key = None
    if not isinstance(key, str) or not key: return [na_row("opencode-go")]
    path = cache_dir() / "opencode-go-usage.json"
    now_ts = int(now_utc().timestamp())
    snapshot = None
    try:
        cached = json.loads(path.read_text(encoding="utf-8"))
        updated = cached.get("updated") if isinstance(cached, dict) else None
        if not isinstance(updated, bool) and isinstance(updated, (int, float)) and math.isfinite(updated) and isinstance(cached.get("windows"), dict):
            snapshot = cached
    except (OSError, ValueError, TypeError, AttributeError): pass
    if snapshot is None or (now_ts - snapshot["updated"]) >= 600:
        try:
            url = os.environ.get("AGENT_KIT_OPENCODE_GO_USAGE_URL", "https://opencode.ai/inference/go/v1/usage")
            payload = fetch_json(url, {"Authorization": f"Bearer {key}", "Accept": "application/json", "User-Agent": "agent-kit"})
            usage = payload.get("usage") if isinstance(payload, dict) else None
            windows = {}
            for name, label in (("rolling", "5h"), ("weekly", "weekly"), ("monthly", "monthly")):
                win = usage.get(name) if isinstance(usage, dict) else None
                if not isinstance(win, dict): continue
                pct = win.get("percent")
                if isinstance(pct, bool) or not isinstance(pct, (int, float)) or not math.isfinite(pct):
                    continue
                reset_at = win.get("resetsAt")
                reset_epoch = None
                if isinstance(reset_at, str):
                    try:
                        parsed = dt.datetime.fromisoformat(reset_at.replace("Z", "+00:00"))
                        reset_epoch = int((parsed.replace(tzinfo=dt.timezone.utc) if parsed.tzinfo is None else parsed).timestamp())
                    except ValueError: pass
                windows[label] = {"remaining": max(0, min(100, 100 - math.ceil(pct))), "resets_at": reset_epoch}
            if windows:
                snapshot = {"updated": now_ts, "windows": windows}
                write_json_atomic(path, snapshot)
        except Exception: pass
    if snapshot is None: return [na_row("opencode-go")]
    age = max(0, now_ts - snapshot["updated"])
    rows = []
    for label in ("5h", "weekly", "monthly"):
        win = snapshot["windows"].get(label)
        if not isinstance(win, dict) or not isinstance(win.get("remaining"), int): continue
        remaining, reset_at = win["remaining"], win.get("resets_at")
        if isinstance(reset_at, bool) or not isinstance(reset_at, int): reset = "-"
        elif reset_at <= now_ts: remaining, reset = 100, "-"
        else: reset = iso_reset(reset_at)
        rows.append({"pool": "opencode-go", "account": "-", "window": label, "remaining": remaining, "reset": reset, "age": age})
    return rows or [na_row("opencode-go")]

AGY_POOLS = ("agy-gemini", "agy-claude")


def collect_rows(pools):
    """collect_rows_uncached, reusing per-pool results from AGENT_KIT_QUOTA_CACHE (one orient run)."""
    path = os.environ.get("AGENT_KIT_QUOTA_CACHE")
    if not path:
        return collect_rows_uncached(pools)
    if os.path.isdir(path):
        path = os.path.join(path, "quota.json")
    try:
        cache = json.loads(Path(path).read_text())
        if not isinstance(cache, dict):
            cache = {}
    except (OSError, ValueError):
        cache = {}
    missing = [p for p in pools if p not in cache]
    if missing:
        got_rows, got_errors = collect_rows_uncached(missing)
        for pool in missing:
            cache[pool] = {"rows": [r for r in got_rows if r["pool"] == pool], "error": pool in got_errors}
        try:
            tmp = f"{path}.{os.getpid()}.tmp"
            Path(tmp).write_text(json.dumps(cache))
            os.replace(tmp, path)
        except OSError:
            pass
    rows = [r for p in pools for r in cache[p]["rows"]]
    return rows, [p for p in pools if cache[p]["error"]]


def collect_rows_uncached(pools):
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
        elif pool == "opencode-go":
            rows.extend(opencode_go_rows())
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
    if row["pool"] in ("claude", "opencode-go") and isinstance(row.get("age"), (int, float)) and row["age"] >= 600:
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
