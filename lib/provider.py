#!/usr/bin/env python3
"""Provider profiles for the codex and deepseek launchers.

A profile is a private JSON file named after the provider:

    ${AGENT_KIT_PROVIDERS:-$HOME/.config/agent-kit/providers}/<name>.json
    {"base_url": "...", "codex_base_url": "...", "api_key": "...", "model": "..."}

Only "api_key" is always required, plus "base_url" for deepseek and
"codex_base_url" for codex. "model" is the default model of the profile.

The profile must be a regular file owned by the current user and must not be
readable or writable by group or other (mode & 0o077 == 0). Anything else is
refused with exit 2 and "<label>: provider <name>: <reason>".

"fields" prints shell-safe assignments for the non-secret fields only.
"key" prints the secret alone, so a wrapper can export it without the secret
ever appearing in an argv, a log, the registry or an output file.
"""
import argparse
import errno
import json
import os
import re
import shlex
import stat
import sys

NAME_PATTERN = re.compile(r"^[a-z0-9][a-z0-9_-]*$")
BASE_KEY = {"deepseek": "base_url", "codex": "codex_base_url"}


def refuse(label, name, reason):
    print("%s: provider %s: %s" % (label, name, reason), file=sys.stderr)
    raise SystemExit(2)


def profile_path(name):
    directory = os.environ.get("AGENT_KIT_PROVIDERS") or os.path.join(
        os.path.expanduser("~"), ".config", "agent-kit", "providers")
    return os.path.join(directory, name + ".json")


def read_profile(name, label):
    """Return the profile dict, or refuse with a short reason."""
    if not name or not NAME_PATTERN.match(name):
        refuse(label, name, "invalid name")
    path = profile_path(name)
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
    return profile


def required(profile, key, name, label):
    value = profile.get(key)
    if not isinstance(value, str) or not value:
        refuse(label, name, "missing %s" % key)
    return value


def main():
    parser = argparse.ArgumentParser(prog="provider.py")
    parser.add_argument("command", choices=("fields", "key"))
    parser.add_argument("--name", required=True)
    parser.add_argument("--kind", choices=("deepseek", "codex"), default="deepseek")
    parser.add_argument("--label", default="agent-kit")
    args = parser.parse_args()
    profile = read_profile(args.name, args.label)
    if args.command == "key":
        print(required(profile, "api_key", args.name, args.label))
        return 0
    required(profile, "api_key", args.name, args.label)
    base = required(profile, BASE_KEY[args.kind], args.name, args.label)
    print("AGENT_KIT_PROVIDER_BASE_URL=%s" % shlex.quote(base))
    model = profile.get("model")
    if isinstance(model, str) and model:
        print("AGENT_KIT_PROVIDER_MODEL=%s" % shlex.quote(model))
    return 0


if __name__ == "__main__":
    sys.exit(main())
