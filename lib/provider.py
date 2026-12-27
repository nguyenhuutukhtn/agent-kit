#!/usr/bin/env python3
"""Provider profiles for the codex and deepseek launchers.

A profile is a private JSON file named after the provider:

    ${AGENT_KIT_PROVIDERS:-$HOME/.config/agent-kit/providers}/<name>.json
    {"base_url": "...", "codex_base_url": "...", "api_key": "...", "model": "..."}

Only "api_key" is always required, plus "base_url" for deepseek and
"codex_base_url" for codex. "model" is the default model of the profile.

The profile must be a regular file owned by the current user and must not be
readable or writable by group or other (mode & 0o077 == 0). Its directory must
be owned by the current user and must not be group/other-writable. Anything
else is refused with exit 2 and "<label>: provider <name>: <reason>".

"env" loads and checks the profile once and prints shell-quoted assignments
for AGENT_KIT_PROVIDER_BASE_URL, AGENT_KIT_PROVIDER_MODEL (only when the
profile sets one) and AGENT_KIT_PROVIDER_KEY, so a wrapper can eval them and
export the key without it ever appearing in an argv, a log, the registry or an
output file.
"""
import argparse
import errno
import json
import os
import re
import shlex
import stat
import sys
import datetime as dt
import tempfile
import urllib.request
import urllib.error
import socket
import config

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

NAME_PATTERN = re.compile(r"[a-z0-9][a-z0-9_-]*")
RESERVED_NAMES = ("openai", "ollama", "lmstudio")
BASE_KEY = {"deepseek": "base_url", "codex": "codex_base_url"}
PRINTABLE = frozenset(chr(code) for code in range(0x20, 0x7F))
# base_url, codex_base_url and model end up inside a TOML string: no quotes, no backslashes.
QUOTED = frozenset(PRINTABLE - set('"\\'))


def refuse(label, name, reason):
    print("%s: provider %s: %s" % (label, name, reason), file=sys.stderr)
    raise SystemExit(2)


def profile_path(name):
    directory = os.environ.get("AGENT_KIT_PROVIDERS") or os.path.join(
        os.path.expanduser("~"), ".config", "agent-kit", "providers")
    return os.path.join(directory, name + ".json")


def check_directory(directory, name, label):
    """The profile directory must belong to the user and not be group/other-writable."""
    try:
        metadata = os.stat(directory)
    except OSError as exc:
        if exc.errno == errno.ENOENT:
            refuse(label, name, "not found")
        refuse(label, name, "unsafe directory")
    if metadata.st_uid != os.getuid():
        refuse(label, name, "unsafe directory")
    if stat.S_IMODE(metadata.st_mode) & 0o022:
        refuse(label, name, "unsafe directory")


def check_value(profile, key, name, label, allowed=PRINTABLE):
    """Reject a value that leaves the printable ASCII range (or carries TOML quotes)."""
    value = profile.get(key)
    if value is None:
        return None
    if not isinstance(value, str):
        refuse(label, name, "invalid %s" % key)
    for character in value:
        if character not in allowed:
            refuse(label, name, "invalid %s" % key)
    return value


def read_profile(name, label, kind, probe_only=False):
    """Return the profile dict, or refuse with a short reason."""
    if not name or not NAME_PATTERN.fullmatch(name):
        refuse(label, name, "invalid name")
    if name in RESERVED_NAMES:
        refuse(label, name, "reserved name")
    path = profile_path(name)
    check_directory(os.path.dirname(path), name, label)
    try:
        metadata = os.lstat(path)
    except FileNotFoundError:
        refuse(label, name, "not found")
    except OSError as exc:
        refuse(label, name, exc.strerror or str(exc))
    if stat.S_ISLNK(metadata.st_mode):
        refuse(label, name, "symlink")
    if not stat.S_ISREG(metadata.st_mode):
        refuse(label, name, "not a regular file")
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
    try:
        descriptor = os.open(path, flags)
    except OSError as exc:
        if exc.errno == errno.ELOOP:
            refuse(label, name, "symlink")
        if exc.errno == errno.ENOENT:
            refuse(label, name, "not found")
        refuse(label, name, exc.strerror or str(exc))
    with os.fdopen(descriptor, "r", encoding="utf-8") as handle:
        metadata = os.fstat(handle.fileno())
        if not stat.S_ISREG(metadata.st_mode):
            refuse(label, name, "not a regular file")
        if metadata.st_uid != os.getuid():
            refuse(label, name, "not owned by this user")
        mode = stat.S_IMODE(metadata.st_mode)
        if mode & 0o077:
            refuse(label, name, "not private (mode %04o)" % mode)
        try:
            profile = json.load(handle)
        except ValueError:
            refuse(label, name, "not valid JSON")
    if not isinstance(profile, dict):
        refuse(label, name, "not a JSON object")
    check_value(profile, "api_key", name, label)
    check_value(profile, "base_url", name, label, QUOTED)
    check_value(profile, "codex_base_url", name, label, QUOTED)
    check_value(profile, "model", name, label, QUOTED)
    if "models" in profile:
        models = profile["models"]
        if not isinstance(models, dict):
            refuse(label, name, "invalid models entry")
        for model, limits in models.items():
            if (not model or any(c not in QUOTED for c in model)
                    or not isinstance(limits, dict)
                    or any(k not in ("max_output_tokens", "context_window") for k in limits)
                    or any(type(v) is not int or not 1 <= v <= 10000000
                           for v in limits.values())):
                refuse(label, name, "invalid models entry")
    if not probe_only or profile.get("api_key", "") is not None:
        required(profile, "api_key", name, label)
    if not probe_only:
        required(profile, BASE_KEY[kind], name, label)
    return profile


def required(profile, key, name, label):
    value = profile.get(key)
    if not isinstance(value, str) or not value:
        refuse(label, name, "missing %s" % key)
    return value


def settings():
    try:
        root, mode = config.resolve_root()
    except config.ConfigError:  # outside a repo: no repo config, so defaults (every provider allowed)
        return {key: value[:] if isinstance(value, list) else value for key, value in config.DEFAULTS.items()}
    return config.load(root, mode)


def now_epoch():
    value = os.environ.get("AGENT_KIT_NOW")
    stamp = dt.datetime.fromisoformat(value.replace("Z", "+00:00")) if value else dt.datetime.now(dt.timezone.utc)
    if stamp.utcoffset() is None:
        raise ValueError("AGENT_KIT_NOW requires timezone")
    return stamp.timestamp()


def health_cache(update=None, strike=None, strike_reason="http 5xx"):
    directory = os.environ.get("AGENT_KIT_CACHE") or os.path.join(os.environ.get("XDG_CACHE_HOME") or os.path.expanduser("~/.cache"), "agent-kit")
    os.makedirs(directory, mode=0o700, exist_ok=True)
    path = os.path.join(directory, "provider-health.json")
    from agentkit.shared.lock import locked
    with locked(path + ".lock"):
        try:
            with open(path, encoding="utf-8") as handle:
                data = json.load(handle)
            if not isinstance(data, dict):
                data = {}
        except (OSError, ValueError, UnicodeError):
            data = {}
        if update:
            name, reason = update
            now = now_epoch()
            data[name] = {"down_until": now + settings()["providers.down_minutes"] * 60, "reason": reason, "at": now}
        if strike:
            now = now_epoch()
            entry = data.get(strike)
            if not isinstance(entry, dict):
                entry = {}
            previous = entry.get("strike_at")
            repeated = (type(previous) in (int, float) and 0 <= now - previous <= settings()["providers.down_minutes"] * 60)
            previous_reason = entry.get("strike_reason", "http 5xx")
            entry["strike_at"] = now
            entry["strike_reason"] = strike_reason
            if repeated:
                reason = strike_reason if previous_reason == strike_reason else "provider failure"
                entry.update(down_until=now + settings()["providers.down_minutes"] * 60, reason=reason + " repeated", at=now)
            data[strike] = entry
        # Always rewrite, including after corruption.
        fd, tmp = tempfile.mkstemp(prefix=".provider-health-", dir=directory)
        try:
            with os.fdopen(fd, "w", encoding="utf-8") as handle:
                json.dump(data, handle)
            os.replace(tmp, path)
        finally:
            if os.path.exists(tmp):
                os.unlink(tmp)
        return (data, repeated) if strike else data


def live_entry(data, name):
    entry = data.get(name)
    if (isinstance(entry, dict) and type(entry.get("down_until")) in (int, float)
            and isinstance(entry.get("reason"), str) and entry["down_until"] > now_epoch()):
        return entry
    return None


def probe(args):
    if os.environ.get("AGENT_KIT_PROVIDER_PROBE") == "0" or (args.name == "default" and args.kind == "codex"):
        return 0
    if args.name == "default":
        try:
            with open(os.path.expanduser("~/.deepcode/settings.json"), encoding="utf-8") as handle:
                profile = json.load(handle)
            # deepcode settings normally stores environment keys in env.
            profile = profile.get("env", profile)
            base, key, model = ((profile.get(k) or "") for k in ("BASE_URL", "API_KEY", "MODEL"))
        except (OSError, ValueError, AttributeError):
            return 0
    else:
        profile = read_profile(args.name, args.label, args.kind, probe_only=True)
        base, key, model = ((profile.get(k) or "") for k in ("base_url", "api_key", "model"))
    if not base:
        return 0
    payload = json.dumps({"model": model, "max_tokens": 1, "messages": [{"role": "user", "content": "ping"}]}).encode()
    request = urllib.request.Request(base.rstrip("/") + "/chat/completions", data=payload, headers={"Authorization": "Bearer " + key, "Content-Type": "application/json"}, method="POST")
    reason = ""
    class NoRedirect(urllib.request.HTTPRedirectHandler):
        def redirect_request(self, req, fp, code, msg, headers, newurl):
            return None
    try:
        with urllib.request.build_opener(NoRedirect).open(request, timeout=10):
            pass
    except urllib.error.HTTPError as exc:
        if exc.code in (401, 403, 429) or 500 <= exc.code <= 599:
            reason = "http %d" % exc.code
    except (urllib.error.URLError, OSError, ValueError) as exc:
        cause = getattr(exc, "reason", exc)
        reason = "timeout" if isinstance(cause, (socket.timeout, TimeoutError)) else "connect"
    if reason:
        health_cache((args.name, reason))
        print("%s: provider %s: down (%s)" % (args.label, args.name, reason), file=sys.stderr)
        return 3
    return 0


def main():
    parser = argparse.ArgumentParser(prog="provider.py")
    parser.add_argument("command", choices=("env", "limits", "plan", "probe", "mark-down", "health", "allowed", "strike", "status"))
    parser.add_argument("--name", default="")
    parser.add_argument("--providers", default="")
    parser.add_argument("--reason", default="")
    parser.add_argument("--kind", choices=("deepseek", "codex"), default="deepseek")
    parser.add_argument("--label", default="agent-kit")
    parser.add_argument("--model", default="")
    args = parser.parse_args()
    if args.command in ("allowed", "plan"):
        allowed = settings()["providers.allowed"]
        if args.command == "allowed":
            return 0 if not allowed or args.name in allowed else 2
        names = args.providers.split(",")
        if not names or any(not NAME_PATTERN.fullmatch(name) for name in names):
            print("%s: invalid providers list" % args.label, file=sys.stderr)
            return 2
        data = health_cache()
        kept = []
        for name in names:
            entry = live_entry(data, name)
            reason = ("not allowed" if allowed and name not in allowed else
                      "no profile" if name != "default" and not os.path.exists(profile_path(name)) else
                      "down until %s: %s" % (dt.datetime.fromtimestamp(entry["down_until"]).strftime("%H:%M"), entry["reason"]) if entry else "")
            if reason:
                print("%s: provider %s: skipped (%s)" % (args.label, name, reason), file=sys.stderr)
            else:
                kept.append(name)
        print("\n".join(kept), end="\n" if kept else "")
        return 0 if kept else 3
    if args.command == "health":
        for name, entry in health_cache().items():
            entry = live_entry({name: entry}, name)
            if entry:
                print("%s down until %s %s" % (name, dt.datetime.fromtimestamp(entry["down_until"], dt.timezone.utc).isoformat(), entry["reason"]))
        return 0
    if args.command in ("strike", "status"):
        if not NAME_PATTERN.fullmatch(args.name):
            refuse(args.label, args.name, "invalid name")
        if args.command == "status":
            return 3 if live_entry(health_cache(), args.name) else 0
        if not re.fullmatch(r"[a-z0-9][a-z0-9 ._-]{0,79}", args.reason):
            refuse(args.label, args.name, "invalid reason")
        data, repeated = health_cache(strike=args.name, strike_reason=args.reason)
        if repeated:
            print("%s: provider %s: down (%s)" % (args.label, args.name, data[args.name]["reason"]), file=sys.stderr)
            return 3
        return 0
    if args.command in ("probe", "mark-down"):
        if not NAME_PATTERN.fullmatch(args.name):
            refuse(args.label, args.name, "invalid name")
        if args.command == "probe":
            return probe(args)
        if not re.fullmatch(r"[a-z0-9][a-z0-9 ._-]{0,79}", args.reason):
            refuse(args.label, args.name, "invalid reason")
        health_cache((args.name, args.reason))
        return 0
    profile = read_profile(args.name, args.label, args.kind)
    if args.command == "limits":
        limits = profile.get("models", {}).get(args.model, {})
        print("%s\n%s" % (limits.get("max_output_tokens", ""), limits.get("context_window", "")))
        return 0
    if args.command == "env":
        base = profile[BASE_KEY[args.kind]]
        key = profile["api_key"]
        print("AGENT_KIT_PROVIDER_BASE_URL=%s" % shlex.quote(base))
        model = profile.get("model")
        if isinstance(model, str) and model:
            print("AGENT_KIT_PROVIDER_MODEL=%s" % shlex.quote(model))
        print("AGENT_KIT_PROVIDER_KEY=%s" % shlex.quote(key))
        return 0
    return 0


if __name__ == "__main__":
    sys.exit(main())
