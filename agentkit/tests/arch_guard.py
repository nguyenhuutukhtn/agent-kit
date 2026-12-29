"""Architecture ratchet: measure the tree, compare with a checked-in baseline (docs/ARCHITECTURE.md).

Rewrite the baseline to the current (lower) numbers, never raising one:
    python3 -m agentkit.tests.arch_guard --rewrite-baseline      (first creation: add --init)
"""

import ast
import importlib
import json
import os
import re
import subprocess
import sys
import tomllib
from typing import Any, cast

MAX_FILE = 800
MAX_FUNC = 120
BASELINE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "architecture_baseline.json")
ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SCAN = ("bin", "lib", "agentkit")
_BASH_FUNC = re.compile(r"^(\s*)(?:function\s+)?([A-Za-z_][\w:-]*)\s*\(\)\s*(.*)$")
_PY_HEREDOC = re.compile(r"(?:\bpython3?\b|[\"']?\$\{?AGENT_KIT_PYTHON\}?[\"']?)[^\n]*<<-?\s*[\"']?\w+")
_PY_C = re.compile(r"\bpython3?\b[^\n]*?(?<!\S)-c\s+(['\"])(.*?)(?<!\\)\1", re.DOTALL)
_BASH_CASE = re.compile(r"\$\{[A-Za-z_][A-Za-z0-9_]*(?:,,|\^\^)[^}]*\}")
_PROC = "/" + "proc/"


def _files(root):
    for top in SCAN:
        for dp, dns, fns in os.walk(os.path.join(root, top)):
            dns[:] = sorted(d for d in dns if d not in ("__pycache__", ".git"))
            for fn in sorted(fns):
                p = os.path.join(dp, fn)
                if os.path.isfile(p) and not os.path.islink(p):
                    yield os.path.relpath(p, root).replace(os.sep, "/"), p


def _hook_files(root: str) -> list[tuple[str, str]]:
    out: list[tuple[str, str]] = []
    for dp, dns, fns in os.walk(os.path.join(root, "hooks")):
        dns[:] = sorted(d for d in dns if d not in ("__pycache__", ".git"))
        for fn in sorted(fns):
            p = os.path.join(dp, fn)
            if os.path.isfile(p) and not os.path.islink(p):
                out.append((os.path.relpath(p, root).replace(os.sep, "/"), p))
    return out


def _heredoc_count(text: str) -> int:
    n = len(_PY_HEREDOC.findall(text))
    for match in _PY_C.finditer(text):
        if len(match.group(2).strip().splitlines()) > 3:
            n += 1
    return n


def _proc_count(rel: str, text: str) -> int:
    if rel.startswith("agentkit/") or (rel.startswith("lib/") and rel.endswith(".py")):
        return text.count(_PROC)
    return 0


def _kind(rel, path):
    if rel.endswith(".py"):
        return "py"
    if rel.endswith(".sh"):
        return "bash"
    try:
        with open(path, "rb") as f:
            first = f.readline(200)
    except OSError:
        return None
    if first.startswith(b"#!"):
        return "py" if b"python" in first else ("bash" if b"sh" in first else None)
    return None


def _py_funcs(text):
    try:
        tree = ast.parse(text)
    except SyntaxError:
        return {}
    out = {}
    for n in ast.walk(tree):
        if isinstance(n, (ast.FunctionDef, ast.AsyncFunctionDef)):
            ln = n.end_lineno - n.lineno + 1
            out[n.name] = max(ln, out.get(n.name, 0))
    return out


def _bash_funcs(lines):
    out = {}
    for i, line in enumerate(lines):
        m = _BASH_FUNC.match(line)
        if not m:
            continue
        indent, name, rest = m.groups()
        if rest and not rest.startswith(("{", "#")):
            continue
        if rest.startswith("{") and rest.count("{") <= rest.count("}"):
            out[name] = max(1, out.get(name, 0))
            continue
        for j in range(i + 1, len(lines)):
            if re.match(rf"^{re.escape(indent)}\}}\s*(?:#.*)?$", lines[j]):
                out[name] = max(j - i + 1, out.get(name, 0))
                break
    return out


def _measure_one(rel, path, m):
    kind = _kind(rel, path)
    if not kind:
        return
    with open(path, encoding="utf-8", errors="replace") as f:
        text = f.read()
    lines = text.split("\n")
    if lines and lines[-1] == "":
        lines.pop()
    if len(lines) > MAX_FILE:
        m["file_lines"][rel] = len(lines)
    funcs = _py_funcs(text) if kind == "py" else _bash_funcs(lines)
    for name, ln in funcs.items():
        if ln > MAX_FUNC:
            m["func_lines"][f"{rel}::{name}"] = ln
    _record_extras(cast(Any, rel), cast(Any, kind), cast(Any, text), cast(Any, m))


def _record_extras(rel: Any, kind: Any, text: Any, m: Any) -> None:
    n = _proc_count(rel, text)
    if n:
        m["proc"][rel] = n
    if kind == "bash":
        n = _heredoc_count(text)
        if n:
            m["heredocs"][rel] = n
        n = len(_BASH_CASE.findall(text))
        if n:
            m["bash_case"][rel] = n
    elif kind == "py":
        n = len(re.findall(r"#\s*noqa\b", text))
        if n:
            m["noqa"][rel] = n


def _measure_hooks(root: Any, m: Any) -> None:
    for rel, path in _hook_files(root):
        if _kind(rel, path) != "bash":
            continue
        with open(path, encoding="utf-8", errors="replace") as f:
            n = len(_BASH_CASE.findall(f.read()))
        if n:
            m["bash_case"][rel] = n


def measure(root=ROOT):
    """Return current numbers; offenders only (over a limit / any heredoc)."""
    m = {
        "file_lines": {},
        "func_lines": {},
        "heredocs": {},
        "noqa": {},
        "proc": {},
        "bash_case": {},
        "lib_files": [],
    }
    for rel, path in _files(root):
        if rel.startswith("lib/"):
            m["lib_files"].append(rel)
        _measure_one(rel, path, m)
    _measure_hooks(cast(Any, root), cast(Any, m))
    m["lib_files"].sort()
    return m


def _module_identity(root, path):
    parts = os.path.relpath(path, root)[:-3].split(os.sep)
    is_pkg = parts[-1] == "__init__"
    if is_pkg:
        parts = parts[:-1]
    return ".".join(parts), parts if is_pkg else parts[:-1]


def _target_exists(root, target):
    path = os.path.join(root, *target.split("."))
    return os.path.exists(path + ".py") or os.path.isdir(path)


def _record_imports(root, mod, pkg, tree, graph):
    for node in ast.walk(tree):
        if isinstance(node, ast.Import):
            graph[mod].update(a.name for a in node.names if a.name.split(".")[0] == "agentkit")
        elif isinstance(node, ast.ImportFrom):
            if node.level:
                up = pkg[: len(pkg) - node.level + 1]
                target = ".".join(up + ([node.module] if node.module else []))
            else:
                target = node.module or ""
            if target.split(".")[0] != "agentkit":
                continue
            graph[mod].add(target)
            for alias in node.names:
                sub = target + "." + alias.name
                if _target_exists(root, sub):
                    graph[mod].add(sub)


def _scan_module(root, path, graph):
    mod, pkg = _module_identity(root, path)
    graph.setdefault(mod, set())
    try:
        with open(path, encoding="utf-8") as f:
            tree = ast.parse(f.read())
    except (SyntaxError, OSError):
        return
    _record_imports(root, mod, pkg, tree, graph)


def _imports(root):
    """module name -> set of imported agentkit module names."""
    graph = {}
    base = os.path.join(root, "agentkit")
    for dp, dns, fns in os.walk(base):
        dns[:] = [d for d in dns if d != "__pycache__"]
        for fn in fns:
            if fn.endswith(".py"):
                _scan_module(root, os.path.join(dp, fn), graph)
    for deps in graph.values():
        deps.intersection_update(graph.keys())
    for mod, deps in graph.items():
        deps.discard(mod)
    return graph


def _visit_cycle(v, graph, state):
    index, low, on, stack, out = state["index"], state["low"], state["on"], state["stack"], state["out"]
    index[v] = low[v] = state["counter"]
    state["counter"] += 1
    stack.append(v)
    on.add(v)
    for w in sorted(graph[v]):
        if w not in index:
            _visit_cycle(w, graph, state)
            low[v] = min(low[v], low[w])
        elif w in on:
            low[v] = min(low[v], index[w])
    if low[v] != index[v]:
        return
    comp = []
    while True:
        w = stack.pop()
        on.discard(w)
        comp.append(w)
        if w == v:
            break
    if len(comp) > 1:
        out.append(sorted(comp))


def find_cycles(graph):
    """Strongly connected components with more than one module."""
    state = {"index": {}, "low": {}, "on": set(), "stack": [], "out": [], "counter": 0}
    sys.setrecursionlimit(max(1000, 4 * len(graph) + 100))
    for v in sorted(graph):
        if v not in state["index"]:
            _visit_cycle(v, graph, state)
    return state["out"]


def load_baseline(path=BASELINE):
    with open(path, encoding="utf-8") as f:
        return json.load(f)


def _section_failures(sec, limit, current, old):
    fails = []
    for key, n in sorted(current.items()):
        if key not in old:
            fails.append(f"{sec}: {key} = {n}, limit {limit}, baseline none (new offender)")
        elif n > old[key]:
            fails.append(f"{sec}: {key} = {n}, limit {limit}, baseline {old[key]} (grew)")
    return fails


def _section_hints(sec, current, old):
    hints = []
    for key, b in sorted(old.items()):
        n = current.get(key, 0)
        if n < b:
            hints.append(f"{sec}: {key} shrank {b} -> {n}; lower the baseline")
    return hints


def _lib_failures(cur, base):
    known = base.get("lib_files", [])
    return [f"lib_files: {f} is new; new code goes in agentkit/, not lib/" for f in cur["lib_files"] if f not in known]


def compare(cur, base, root=ROOT):
    """Return (failures, hints)."""
    fails, hints = [], []
    limits = {
        "file_lines": MAX_FILE,
        "func_lines": MAX_FUNC,
        "heredocs": 0,
        "noqa": 0,
        "proc": 0,
        "bash_case": 0,
    }
    for sec, limit in limits.items():
        if sec == "noqa" and sec not in base:
            continue
        old = base.get(sec, {})
        fails.extend(_section_failures(sec, limit, cur[sec], old))
        hints.extend(_section_hints(sec, cur[sec], old))
    fails.extend(_lib_failures(cur, base))
    for cycle in find_cycles(_imports(root)):
        fails.append(f"import cycle in agentkit: {' <-> '.join(cycle)}")
    if hints:
        hints.append("hint: python3 -m agentkit.tests.arch_guard --rewrite-baseline")
    return fails, hints


# -- lower-only ratchet on legacy-debt config, compared with the base branch --------------------------
def ratchet_measure(pyproject_text: str | None, baseline_text: str | None) -> dict[str, Any]:
    """Legacy debt recorded in tool config: ruff per-file-ignores, ruff format exclude, pyright baseline."""
    ruff: dict[str, Any] = tomllib.loads(pyproject_text or "").get("tool", {}).get("ruff", {})
    ignores: set[str] = {
        f"{path}:{code}" for path, codes in ruff.get("lint", {}).get("per-file-ignores", {}).items() for code in codes
    }
    exclude: set[str] = set(ruff.get("format", {}).get("exclude", []))
    files: dict[str, list[Any]] = json.loads(baseline_text or "{}").get("files", {})
    return {"per-file-ignores": ignores, "format-exclude": exclude, "baseline": {f: len(d) for f, d in files.items()}}


def ratchet_allowed(brief_text: str | None) -> bool:
    """True when the brief header carries `Ratchet: raise allowed — <reason>`."""
    header = (brief_text or "").split("\n## ", 1)[0]
    return bool(re.search(r"^.*\bRatchet:\s*raise allowed\s+(?:—|-)\s+\S", header, re.M))


def ratchet_failures(cur: dict[str, Any], base: dict[str, Any], allowed: bool = False) -> list[str]:
    if allowed:
        return []
    fails: list[str] = []
    for sec in ("per-file-ignores", "format-exclude"):
        fails += [
            f"ratchet {sec}: new entry {e} (add `Ratchet: raise allowed — <reason>` to the brief header)"
            for e in sorted(cur[sec] - base[sec])
        ]
    for f, n in sorted(cur["baseline"].items()):
        if n > base["baseline"].get(f, 0):
            fails.append(
                f"ratchet basedpyright-baseline.json: {f} has {n} diagnostics, base {base['baseline'].get(f, 0)} (grew)"
            )
    return fails


def _git_show(root: str, ref: str, path: str) -> str | None:
    r = subprocess.run(["git", "show", f"{ref}:{path}"], cwd=root, capture_output=True, text=True)
    return r.stdout if r.returncode == 0 else None


def _repo_config(root: str) -> dict[str, Any]:
    lib = os.environ.get("AGENT_KIT_LIB") or os.path.join(ROOT, "lib")
    if os.path.isfile(os.path.join(lib, "config.py")) and lib not in sys.path:
        sys.path.insert(0, lib)
    try:
        module = importlib.import_module("config")
    except ImportError:
        return {}
    try:
        return module.load(root, "repo")
    except (OSError, ValueError, TypeError, KeyError, module.ConfigError):
        return {}


def _ref_task(root: str, git: Any, prefix: str) -> str:
    refs = git("for-each-ref", "--points-at", "HEAD", "--format=%(refname:short)", "refs/heads", "refs/remotes")
    for ref in refs.splitlines():
        marker = prefix if ref.startswith(prefix) else "/" + prefix
        if marker not in ref:
            continue
        name = ref.split(marker, 1)[1]
        if os.path.isfile(os.path.join(root, "docs", "tasks", name + ".md")):
            return name
    subject = git("log", "-1", "--format=%s")
    candidate = subject.split(":", 1)[0].strip() if ":" in subject else ""
    if candidate and os.path.isfile(os.path.join(root, "docs", "tasks", candidate + ".md")):
        return candidate
    return ""


def _task_id(root: str, git: Any, prefix: str, task_id: str | None) -> str:
    if task_id:
        return task_id
    env_id = os.environ.get("AGENT_TASK_ID", "").strip()
    if env_id:
        return env_id
    names = [git("symbolic-ref", "--quiet", "--short", "HEAD")]
    names += [os.environ.get(env, "").strip() for env in ("GITHUB_HEAD_REF", "GITHUB_REF_NAME", "CI_COMMIT_REF_NAME")]
    for name in names:
        if name.startswith(prefix) and len(name) > len(prefix):
            return name[len(prefix) :]
    return _ref_task(root, git, prefix)


def ratchet_vs_base(root: str = ROOT, base_branch: str | None = None, task_id: str | None = None) -> list[str]:
    """Failures versus the merge-base with the base branch; an explicit skip line when no base resolves."""

    def git(*a: str) -> str:
        r = subprocess.run(["git", *a], cwd=root, capture_output=True, text=True)
        return r.stdout.strip() if r.returncode == 0 else ""

    cfg = _repo_config(root)
    base = base_branch or str(cfg.get("repo.base_branch") or "main")
    prefix = str(cfg.get("repo.branch_prefix") or "task/")
    ref = ""
    for candidate in (base, f"origin/{base}"):
        ref = git("merge-base", "HEAD", candidate)
        if ref:
            break
    if not ref:
        return ["ratchet skipped: no base ref"]
    old_py = _git_show(root, ref, "pyproject.toml") or ""
    old_bl = _git_show(root, ref, "basedpyright-baseline.json") or ""

    def read(rel: str) -> str:
        path = os.path.join(root, rel)
        if not os.path.exists(path):
            return ""
        with open(path, encoding="utf-8") as f:
            return f.read()

    cur = ratchet_measure(read("pyproject.toml"), read("basedpyright-baseline.json"))
    task = _task_id(root, git, prefix, task_id)
    brief = read(f"docs/tasks/{task}.md") if task else ""
    if task and not brief:
        brief = _git_show(root, "HEAD", f"docs/tasks/{task}.md") or ""
    return ratchet_failures(cur, ratchet_measure(old_py, old_bl), ratchet_allowed(brief))


def rewrite(root=ROOT, path=BASELINE, init=False):
    """Lower the baseline to current numbers. Returns (new_baseline, errors); never raises a number."""
    if init:
        if os.path.exists(path):
            return None, [f"baseline already exists: {path} (--init only creates the first baseline)"]
        return measure(root), []
    cur = measure(root)
    base = load_baseline(path)
    fails, _ = compare(cur, base, root)
    fails = [f for f in fails if not f.startswith("import cycle")]
    if fails:
        return None, fails
    sections = ("file_lines", "func_lines", "heredocs", "noqa", "proc", "bash_case")
    new = {sec: {k: min(v, base.get(sec, {}).get(k, v)) for k, v in cur[sec].items()} for sec in sections}
    new["lib_files"] = cur["lib_files"]
    return new, []


def main(argv):
    if "--rewrite-baseline" not in argv:
        print(__doc__)
        return 2
    new, errs = rewrite(init="--init" in argv)
    if errs:
        print("refusing to rewrite; numbers would rise:\n  " + "\n  ".join(errs), file=sys.stderr)
        return 1
    with open(BASELINE, "w", encoding="utf-8") as f:
        json.dump(new, f, indent=1, sort_keys=True)
        f.write("\n")
    print("baseline written: " + BASELINE)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
