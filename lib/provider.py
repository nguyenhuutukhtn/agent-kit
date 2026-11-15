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


def read_profile(name, label, kind):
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
    required(profile, "api_key", name, label)
    required(profile, BASE_KEY[kind], name, label)
    return profile


def required(profile, key, name, label):
    value = profile.get(key)
    if not isinstance(value, str) or not value:
        refuse(label, name, "missing %s" % key)
    return value


def main():
    parser = argparse.ArgumentParser(prog="provider.py")
    parser.add_argument("command", choices=("env", "limits"))
    parser.add_argument("--name", required=True)
    parser.add_argument("--kind", choices=("deepseek", "codex"), default="deepseek")
    parser.add_argument("--label", default="agent-kit")
    parser.add_argument("--model", default="")
    args = parser.parse_args()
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
