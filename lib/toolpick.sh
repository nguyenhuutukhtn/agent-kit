#!/usr/bin/env bash
# Repository-pinned Node and pnpm selection for cache-aware commands.
# Sourcing this file has no side effects.
. "$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)/python.sh"

toolpick_node() {
    local toolpick_dir=$1 toolpick_root
    toolpick_root=${MISE_DATA_DIR:-$HOME/.local/share/mise}/installs
    "$AGENT_KIT_PYTHON" - "$toolpick_dir" "$toolpick_root" <<'PY'
import json
import os
import re
import sys

repo, installs = sys.argv[1:]
wanted = ""
for name in (".nvmrc", ".node-version"):
    path = os.path.join(repo, name)
    if os.path.isfile(path):
        try:
            with open(path, encoding="utf-8") as handle:
                wanted = handle.read().strip()
        except OSError:
            pass
        wanted = wanted.lstrip("v").strip()
        break
if not wanted:
    try:
        with open(os.path.join(repo, "package.json"), encoding="utf-8") as handle:
            package = json.load(handle)
        engine = package.get("engines", {}).get("node", "")
        match = re.search(r">=\s*v?([0-9]+)", engine) if isinstance(engine, str) else None
        wanted = match.group(1) if match else ""
    except (OSError, ValueError, TypeError, AttributeError):
        pass

def numbers(value):
    match = re.match(r"^[0-9]+(?:\.[0-9]+)*", value)
    return tuple(int(part) for part in match.group(0).split(".")) if match else ()

target = numbers(wanted)
best = None
try:
    entries = os.listdir(os.path.join(installs, "node"))
except OSError:
    entries = []
for version in entries:
    if not target or not (version == wanted or version.startswith(wanted + ".")):
        continue
    candidate = numbers(version)
    if not candidate or candidate[:len(target)] != target:
        continue
    path = os.path.join(installs, "node", version, "bin", "node")
    if not os.path.isfile(path):
        continue
    if best is None or candidate > best[0]:
        best = (candidate, path)
if best:
    print(os.path.abspath(best[1]))
else:
    raise SystemExit(1)
PY
}

toolpick_pnpm() {
    local toolpick_dir=$1 toolpick_root
    toolpick_root=${MISE_DATA_DIR:-$HOME/.local/share/mise}/installs
    "$AGENT_KIT_PYTHON" - "$toolpick_dir" "$toolpick_root" <<'PY'
import json
import os
import re
import sys

repo, installs = sys.argv[1:]
package = {}
try:
    with open(os.path.join(repo, "package.json"), encoding="utf-8") as handle:
        package = json.load(handle)
except (OSError, ValueError, TypeError):
    pass

exact = ""
manager = package.get("packageManager", "")
if isinstance(manager, str):
    match = re.match(r"^pnpm@([0-9]+\.[0-9]+\.[0-9]+)$", manager.strip())
    exact = match.group(1) if match else ""

def numbers(value):
    match = re.match(r"^[0-9]+(?:\.[0-9]+)*", value)
    return tuple(int(part) for part in match.group(0).split(".")) if match else ()

versions = []
try:
    entries = os.listdir(os.path.join(installs, "pnpm"))
except OSError:
    entries = []
for version in entries:
    path = os.path.join(installs, "pnpm", version, "pnpm")
    if os.path.isfile(path):
        versions.append((version, numbers(version), path))

chosen = None
if exact:
    for version, candidate, path in versions:
        if version == exact:
            chosen = path
            break
else:
    engine = package.get("engines", {}).get("pnpm", "")
    match = re.search(r">=\s*v?([0-9]+)", engine) if isinstance(engine, str) else None
    if match:
        major = int(match.group(1))
        matches = [(candidate, path) for version, candidate, path in versions
                   if candidate and candidate[0] == major]
        if matches:
            chosen = max(matches)[1]
if chosen:
    print(os.path.abspath(chosen))
else:
    raise SystemExit(1)
PY
}
