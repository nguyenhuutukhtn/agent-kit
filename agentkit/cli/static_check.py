#!/usr/bin/env python3
"""agent-kit static: run static-analysis tools on changed files only (shellcheck, ruff, pyright, tsc, eslint)."""
from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import sys
import time

# config.py is a legacy lib/ module; lib/ sits beside agentkit/ in the repo and in the installed layout.
_ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
for _dir in (os.environ.get("AGENT_KIT_LIB", ""), os.path.join(_ROOT, "lib")):
    if _dir and os.path.isfile(os.path.join(_dir, "config.py")):
        sys.path.insert(0, _dir)
        break
import config as cfg  # noqa: E402

USAGE = "usage: agent-kit static [--base <ref>] [--files <path>...] [--full] [--json]"
TYPES = ("shell", "python", "ts")
TOOLS = {"shell": ("shellcheck",), "python": ("ruff", "pyright"), "ts": ("tsc", "eslint")}
TS_EXT = (".ts", ".tsx", ".js", ".jsx")
CAP_LINES = 40
SHEBANG = re.compile(rb"^#!\s*(?:/usr/bin/env\s+(?:-S\s+)?)?\S*\b(?:ba)?sh\b")
ESLINT_CONFIGS = ("eslint.config.js", "eslint.config.mjs", "eslint.config.cjs", "eslint.config.ts", ".eslintrc", ".eslintrc.js", ".eslintrc.cjs", ".eslintrc.json", ".eslintrc.yml", ".eslintrc.yaml")


def git(root: str, *args: str) -> list[str]:
    out = subprocess.run(["git", "-C", root, *args], capture_output=True, text=True)
    return [line for line in out.stdout.split("\n") if line] if out.returncode == 0 else []


def changed_files(root: str, base: str, full: bool) -> list[str] | None:
    """Changed file names, or None when base cannot be resolved to a merge-base."""
    if full:
        names = git(root, "ls-files") + git(root, "ls-files", "--others", "--exclude-standard")
    else:
        mb = git(root, "merge-base", base, "HEAD") or git(root, "merge-base", "origin/" + base, "HEAD")
        if not mb:
            return None
        names = git(root, "diff", "--name-only", "--diff-filter=d", mb[0]) + git(root, "ls-files", "--others", "--exclude-standard")
    return sorted({n for n in names if os.path.isfile(os.path.join(root, n))})


def file_type(root: str, name: str) -> str | None:
    ext = os.path.splitext(name)[1]
    if ext == ".sh":
        return "shell"
    if ext == ".py":
        return "python"
    if ext in TS_EXT:
        return "ts"
    if not ext:
        try:
            with open(os.path.join(root, name), "rb") as handle:
                return "shell" if SHEBANG.match(handle.readline(256)) else None
        except OSError:
            return None
    return None


def has_any(root: str, names: tuple[str, ...]) -> bool:
    return any(os.path.exists(os.path.join(root, n)) for n in names)


def plan(root: str, spec: str) -> dict[str, list[str]]:
    if not spec.strip():
        out = {"shell": ["shellcheck"], "python": ["ruff", "pyright"], "ts": []}
        if has_any(root, ("tsconfig.json",)):
            out["ts"].append("tsc")
        if has_any(root, ESLINT_CONFIGS):
            out["ts"].append("eslint")
        return out
    out = {t: [] for t in TYPES}
    for entry in spec.split():
        kind, sep, tools = entry.partition("=")
        if not sep or kind not in TYPES:
            raise ValueError(f"repo.static: bad entry '{entry}' (want type=tool[,tool], types: {', '.join(TYPES)})")
        for tool in filter(None, tools.split(",")):
            if tool not in TOOLS[kind]:
                raise ValueError(f"repo.static: unknown {kind} tool '{tool}'")
            out[kind].append(tool)
    return out


def find_tool(root: str, tool: str) -> str | None:
    local = os.path.join(root, "node_modules", ".bin", tool)
    return shutil.which(tool) or (local if tool in ("tsc", "eslint") and os.access(local, os.X_OK) else None)


def default_file(name: str) -> str | None:
    return cfg.shipped_share_file("static/" + name)


def has_toml_table(root: str, table: str) -> bool:
    try:
        with open(os.path.join(root, "pyproject.toml"), encoding="utf-8") as handle:
            return any(line.strip().startswith(f"[{table}") for line in handle)
    except OSError:
        return False


def command(root: str, tool: str, exe: str, files: list[str]) -> list[str]:
    extra: list[str] = []
    if tool == "shellcheck" and not os.path.exists(os.path.join(root, ".shellcheckrc")) and default_file("shellcheckrc"):
        extra = ["--rcfile", default_file("shellcheckrc") or ""]
        return [exe, *extra, *files]
    if tool == "ruff":
        if not (has_any(root, ("ruff.toml", ".ruff.toml")) or has_toml_table(root, "tool.ruff")) and default_file("ruff.toml"):
            extra = ["--config", default_file("ruff.toml") or ""]
        return [exe, "check", *extra, *files]
    if tool == "pyright":
        if not (has_any(root, ("pyrightconfig.json",)) or has_toml_table(root, "tool.pyright")) and default_file("pyrightconfig.json"):
            extra = ["-p", default_file("pyrightconfig.json") or ""]
        return [exe, *extra, *files]
    if tool == "tsc":
        return [exe, "--noEmit"]
    return [exe, *files]


def run_tool(root: str, tool: str, exe: str, files: list[str], logdir: str) -> dict:
    start = time.time()
    try:
        proc = subprocess.run(command(root, tool, exe, files), cwd=root, capture_output=True, text=True, errors="replace")
        status, output = ("PASS" if proc.returncode == 0 else "FAIL"), proc.stdout + proc.stderr
    except OSError as exc:
        status, output = "FAIL", f"cannot run {tool}: {exc}\n"
    seconds = round(time.time() - start, 1)
    path = None
    if status == "FAIL":
        os.makedirs(logdir, exist_ok=True)
        path = os.path.join(logdir, f"static-{tool}-{int(time.time())}-{os.getpid()}.log")
        with open(path, "w", encoding="utf-8") as handle:
            handle.write(output)
    return {"tool": tool, "status": status, "files": len(files), "seconds": seconds, "findings_path": path, "output": output}


def parse_args(argv: list[str]) -> dict:
    opts = {"base": None, "files": None, "full": False, "json": False}
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg == "--base" and i + 1 < len(argv):
            opts["base"] = argv[i + 1]
            i += 2
        elif arg == "--files":
            i += 1
            opts["files"] = []
            while i < len(argv) and not argv[i].startswith("--"):
                opts["files"].append(argv[i])
                i += 1
            if not opts["files"]:
                raise ValueError("--files needs at least one path")
        elif arg in ("--full", "--json"):
            opts[arg[2:]] = True
            i += 1
        else:
            raise ValueError(f"unknown argument {arg}")
    if opts["full"] and opts["files"] is not None:
        raise ValueError("--full and --files are mutually exclusive")
    return opts


def main(argv: list[str]) -> int:
    try:
        opts = parse_args(argv)
    except ValueError as exc:
        print(f"static: {exc}\n{USAGE}", file=sys.stderr)
        return 2
    try:
        root, mode = cfg.resolve_root()
        values = cfg.load(root, mode)
    except cfg.ConfigError as exc:
        print(f"static: {exc}", file=sys.stderr)
        return 2
    if mode == "workspace":
        print("static: run inside a repository (workspace mode not supported yet)", file=sys.stderr)
        return 2
    spec = values["repo.static"].strip()
    if spec == "none":
        print("static: disabled")
        return 0
    try:
        tools = plan(root, spec)
    except ValueError as exc:
        print(f"static: {exc}", file=sys.stderr)
        return 2
    if opts["files"] is not None:
        names = sorted({os.path.relpath(os.path.abspath(f), root) for f in opts["files"] if os.path.isfile(f)})
    else:
        base = opts["base"] or values["repo.base_branch"]
        found = changed_files(root, base, opts["full"])
        if found is None:
            print(f"static: cannot resolve base {base}", file=sys.stderr)
            return 2
        names = found
    groups: dict[str, list[str]] = {t: [] for t in TYPES}
    for name in names:
        kind = file_type(root, name)
        if kind:
            groups[kind].append(name)
    results, missing = [], []
    for kind in TYPES:
        if not groups[kind]:
            continue
        for tool in tools[kind]:
            exe = find_tool(root, tool)
            if exe is None:
                missing.append(tool)
                results.append({"tool": tool, "status": "SKIPPED", "files": len(groups[kind]), "seconds": 0, "findings_path": None, "output": ""})
                continue
            results.append(run_tool(root, tool, exe, groups[kind], os.path.join(root, "build", "logs")))
    if opts["json"]:
        print(json.dumps([{k: r[k] for k in ("tool", "status", "files", "seconds", "findings_path")} for r in results]))
    else:
        for r in results:
            if r["status"] == "SKIPPED":
                print(f"static: {r['tool']} skipped (not installed)")
                continue
            print(f"static: {r['tool']} {r['status']} ({r['files']} files, {r['seconds']}s)")
            if r["status"] == "FAIL":
                lines = r["output"].splitlines()
                print("\n".join(lines[:CAP_LINES]))
                if len(lines) > CAP_LINES:
                    print(f"... {len(lines) - CAP_LINES} more lines")
                print(f"static: full output: {r['findings_path']}")
    if missing and values["static.require"]:
        print(f"static: required tools not installed: {', '.join(sorted(set(missing)))}", file=sys.stderr)
        return 3
    return 1 if any(r["status"] == "FAIL" for r in results) else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
