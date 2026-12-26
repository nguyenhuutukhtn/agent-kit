"""Architecture ratchet: measure the tree, compare with a checked-in baseline (docs/ARCHITECTURE.md).

Rewrite the baseline to the current (lower) numbers, never raising one:
    python3 -m agentkit.tests.arch_guard --rewrite-baseline      (first creation: add --init)
"""

import ast
import json
import os
import re
import sys

MAX_FILE = 800
MAX_FUNC = 120
BASELINE = os.path.join(os.path.dirname(os.path.abspath(__file__)), "architecture_baseline.json")
ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
SCAN = ("bin", "lib", "agentkit")
_BASH_FUNC = re.compile(r"^(\s*)(?:function\s+)?([A-Za-z_][\w:-]*)\s*\(\)\s*(.*)$")
_PY_HEREDOC = re.compile(r"\bpython3?\b[^\n]*<<-?\s*[\"']?\w+")


def _files(root):
    for top in SCAN:
        for dp, dns, fns in os.walk(os.path.join(root, top)):
            dns[:] = sorted(d for d in dns if d not in ("__pycache__", ".git"))
            for fn in sorted(fns):
                p = os.path.join(dp, fn)
                if os.path.isfile(p) and not os.path.islink(p):
                    yield os.path.relpath(p, root).replace(os.sep, "/"), p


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
    if kind == "bash":
        n = len(_PY_HEREDOC.findall(text))
        if n:
            m["heredocs"][rel] = n
    elif kind == "py":
        n = len(re.findall(r"#\s*noqa\b", text))
        if n:
            m["noqa"][rel] = n


def measure(root=ROOT):
    """Return current numbers; offenders only (over a limit / any heredoc)."""
    m = {"file_lines": {}, "func_lines": {}, "heredocs": {}, "noqa": {}, "lib_files": []}
    for rel, path in _files(root):
        if rel.startswith("lib/"):
            m["lib_files"].append(rel)
        _measure_one(rel, path, m)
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
    limits = {"file_lines": MAX_FILE, "func_lines": MAX_FUNC, "heredocs": 0, "noqa": 0}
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
    sections = ("file_lines", "func_lines", "heredocs", "noqa")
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
