"""Vercel AI Gateway quota adapter: reads the credit balance with a 10 minute file cache."""

from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import math
import os
import socket
import time
import urllib.error
import urllib.parse
import urllib.request
from types import ModuleType

from .common import LIB_DIR, QuotaRow, cache_dir, na_row, write_json_atomic

CACHE_TTL_SECONDS = 600


class ProfileUnavailableError(Exception):
    """The vercel profile could not be read."""


def read_profile(provider: ModuleType) -> dict[str, str]:
    """Read the vercel quota profile with stderr silenced.

    Args:
        provider: loaded lib/provider.py module.

    Raises:
        ProfileUnavailableError: when the profile is missing or unreadable.
    """
    try:
        with contextlib.redirect_stderr(io.StringIO()):
            return provider.read_profile("vercel", "agent-quota", "quota")
    except (SystemExit, Exception) as exc:
        raise ProfileUnavailableError from exc


def load_provider() -> ModuleType:
    """Load lib/provider.py by path (it is a script-style module outside the package)."""
    spec = importlib.util.spec_from_file_location("agentkit_provider", LIB_DIR / "provider.py")
    if spec is None or spec.loader is None:
        raise ImportError("lib/provider.py is not loadable")
    provider = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(provider)
    return provider


def fetch_balance(api_key: str) -> float:
    """Fetch the credit balance in USD from the gateway.

    Args:
        api_key: gateway API key.

    Raises:
        RuntimeError: with a short reason when the request fails or the balance is invalid.
    """
    url = os.environ.get("AGENT_KIT_VERCEL_CREDITS_URL", "https://ai-gateway.vercel.sh/v1/credits")
    try:
        request = urllib.request.Request(url, headers={"Authorization": "Bearer " + api_key})
        if urllib.parse.urlsplit(url).hostname in ("127.0.0.1", "localhost"):
            opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
            response = opener.open(request, timeout=5)
        else:
            response = urllib.request.urlopen(request, timeout=5)
        with response:
            try:
                balance = float(json.load(response)["balance"])
                if not math.isfinite(balance):
                    raise ValueError("invalid balance")
            except (ValueError, TypeError, KeyError, OverflowError):
                raise RuntimeError("invalid balance") from None
    except urllib.error.HTTPError as exc:
        raise RuntimeError(f"http {exc.code}") from None
    except TimeoutError:
        raise RuntimeError("timed out") from None
    except urllib.error.URLError as exc:
        reason = "timed out" if isinstance(exc.reason, (socket.timeout, TimeoutError)) else "unreachable"
        raise RuntimeError(reason) from None
    except (OSError, ValueError):
        raise RuntimeError("unreachable") from None
    return balance


def cached_balance(path: os.PathLike[str]) -> float | None:
    """Read a fresh cached balance.

    Args:
        path: vercel-credits.json cache file.

    Returns:
        The balance when the cache is younger than 10 minutes, else None.
    """
    try:
        with open(path, encoding="utf-8") as handle:
            cached = json.load(handle)
        age = time.time() - float(cached["read"])
        value = float(cached["balance"])
    except (OSError, ValueError, TypeError, KeyError):
        return None
    return value if 0 <= age < CACHE_TTL_SECONDS and math.isfinite(value) else None


def vercel_rows() -> list[QuotaRow]:
    """Read the vercel credit balance row (n/a without a profile key).

    Raises:
        RuntimeError: when the gateway cannot be read.
    """
    provider = load_provider()
    provider.BASE_KEY["quota"] = "api_key"
    try:
        profile = read_profile(provider)
    except ProfileUnavailableError:
        return [na_row("vercel")]
    path = cache_dir() / "vercel-credits.json"
    balance = cached_balance(path)
    if balance is None:
        balance = fetch_balance(profile["api_key"])
        write_json_atomic(path, {"read": time.time(), "balance": balance})
    return [
        {
            "pool": "vercel",
            "account": "-",
            "window": "balance",
            "remaining": "balance",
            "balance_usd": balance,
            "reset": "-",
        }
    ]
