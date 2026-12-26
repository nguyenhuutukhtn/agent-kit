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
FEATURES = {"chain", "task", "routing", "review"}
# package -> packages it may import (itself always allowed); cli and tests are unrestricted
ALLOWED = {
    **{f: {"ports", "shared"} for f in FEATURES},
    "adapters": {"ports", "shared"},
    "ports": {"shared"},
    "shared": set(),
}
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
            if re.match(r"^%s\}\s*(?:#.*)?$" % re.escape(indent), lines[j]):
                out[name] = max(j - i + 1, out.get(name, 0))
                break
    return out


def measure(root=ROOT):
    """Return current numbers; offenders only (over a limit / any heredoc)."""
    m = {"file_lines": {}, "func_lines": {}, "heredocs": {}, "lib_files": []}
    for rel, path in _files(root):
        if rel.startswith("lib/"):
            m["lib_files"].append(rel)
        kind = _kind(rel, path)
        if not kind:
            continue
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
                m["func_lines"]["%s::%s" % (rel, name)] = ln
        if kind == "bash":
            n = len(_PY_HEREDOC.findall(text))
            if n:
                m["heredocs"][rel] = n
    m["lib_files"].sort()
    return m


def _imports(root):
    """module name -> set of imported agentkit module names."""
    graph = {}
    base = os.path.join(root, "agentkit")
    for dp, dns, fns in os.walk(base):
        dns[:] = [d for d in dns if d != "__pycache__"]
        for fn in fns:
            if not fn.endswith(".py"):
                continue
            p = os.path.join(dp, fn)
            parts = os.path.relpath(p, root)[:-3].split(os.sep)
            is_pkg = parts[-1] == "__init__"
            if is_pkg:
                parts = parts[:-1]
            mod = ".".join(parts)
            pkg = parts if is_pkg else parts[:-1]
            graph.setdefault(mod, set())
            try:
                with open(p, encoding="utf-8") as f:
                    tree = ast.parse(f.read())
            except (SyntaxError, OSError):
                continue
            for n in ast.walk(tree):
                if isinstance(n, ast.Import):
                    graph[mod].update(a.name for a in n.names if a.name.split(".")[0] == "agentkit")
                elif isinstance(n, ast.ImportFrom):
                    if n.level:
                        up = pkg[: len(pkg) - n.level + 1]
                        target = ".".join(up + ([n.module] if n.module else []))
                    else:
                        target = n.module or ""
                    if target.split(".")[0] != "agentkit":
                        continue
                    graph[mod].add(target)
                    for a in n.names:
                        sub = target + "." + a.name
                        if os.path.exists(os.path.join(root, *sub.split(".")) + ".py") or os.path.isdir(
                            os.path.join(root, *sub.split("."))
                        ):
                            graph[mod].add(sub)
    for deps in graph.values():
        deps.intersection_update(graph.keys())
    for mod, deps in graph.items():
        deps.discard(mod)
    return graph


def find_cycles(graph):
    """Strongly connected components with more than one module."""
    index, low, on, stack, out = {}, {}, set(), [], []
    counter = [0]

    def visit(v):
        index[v] = low[v] = counter[0]
        counter[0] += 1
        stack.append(v)
        on.add(v)
        for w in sorted(graph[v]):
            if w not in index:
                visit(w)
                low[v] = min(low[v], low[w])
            elif w in on:
                low[v] = min(low[v], index[w])
        if low[v] == index[v]:
            comp = []
            while True:
                w = stack.pop()
                on.discard(w)
                comp.append(w)
                if w == v:
                    break
            if len(comp) > 1:
                out.append(sorted(comp))

    sys.setrecursionlimit(max(1000, 4 * len(graph) + 100))
    for v in sorted(graph):
        if v not in index:
            visit(v)
    return out


def layer_violations(graph):
    bad = []
    for mod, deps in sorted(graph.items()):
        a = mod.split(".")[1] if mod.count(".") >= 1 else None
        parsed = [(d, d.split(".")[1] if d.count(".") >= 1 else None) for d in sorted(deps)]
        for d, b in parsed:
            if b == "tests" and a != "tests":
                bad.append("%s must not import tests (%s)" % (mod, d))
        if a not in ALLOWED:
            continue
        for d, b in parsed:
            if b and b != "tests" and b != a and b not in ALLOWED[a]:
                bad.append("%s (%s) must not import %s (%s)" % (mod, a, d, b))
    return bad


def load_baseline(path=BASELINE):
    with open(path, encoding="utf-8") as f:
        return json.load(f)


def compare(cur, base, root=ROOT):
    """Return (failures, hints)."""
    fails, hints = [], []
    limits = {"file_lines": MAX_FILE, "func_lines": MAX_FUNC, "heredocs": 0}
    for sec, limit in limits.items():
        old = base.get(sec, {})
        for key, n in sorted(cur[sec].items()):
            if key not in old:
                fails.append("%s: %s = %d, limit %d, baseline none (new offender)" % (sec, key, n, limit))
            elif n > old[key]:
                fails.append("%s: %s = %d, limit %d, baseline %d (grew)" % (sec, key, n, limit, old[key]))
        for key, b in sorted(old.items()):
            n = cur[sec].get(key, 0)
            if n < b:
                hints.append("%s: %s shrank %d -> %d; lower the baseline" % (sec, key, b, n))
    for f in cur["lib_files"]:
        if f not in base.get("lib_files", []):
            fails.append("lib_files: %s is new; new code goes in agentkit/, not lib/" % f)
    for c in find_cycles(_imports(root)):
        fails.append("import cycle in agentkit: %s" % " <-> ".join(c))
    fails.extend("layer rule: " + v for v in layer_violations(_imports(root)))
    if hints:
        hints.append("hint: python3 -m agentkit.tests.arch_guard --rewrite-baseline")
    return fails, hints


def rewrite(root=ROOT, path=BASELINE, init=False):
    """Lower the baseline to current numbers. Returns (new_baseline, errors); never raises a number."""
    if init:
        if os.path.exists(path):
            return None, ["baseline already exists: %s (--init only creates the first baseline)" % path]
        return measure(root), []
    cur = measure(root)
    base = load_baseline(path)
    fails, _ = compare(cur, base, root)
    fails = [f for f in fails if not f.startswith(("import cycle", "layer rule"))]
    if fails:
        return None, fails
    new = {sec: {k: min(v, base[sec][k]) for k, v in cur[sec].items()} for sec in ("file_lines", "func_lines", "heredocs")}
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
