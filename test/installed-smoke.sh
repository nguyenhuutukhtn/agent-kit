#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
# Fast smoke (<15 s): install.sh into a temp HOME, import every installed lib/*.py and agentkit module, run --help for every bin/agent-*.
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export HOME="$T/home" CODEX_HOME="$T/home/.codex" AGENT_RUNS_DIR="$T/runs" AGENT_KIT_JAIL=off
mkdir -p "$HOME" "$AGENT_RUNS_DIR"
bash "$HERE/install.sh" >"$T/install.out" 2>&1 || { cat "$T/install.out"; echo "FAIL install.sh"; exit 1; }
KIT="$HOME/.local/share/agent-kit"
FAIL=0
fail() { echo "FAIL $*"; FAIL=1; }
[[ -d $KIT/agentkit && ! -d $KIT/agentkit/tests ]] || fail "installed agentkit package missing or ships tests"
# Import every installed module in one interpreter, from the installed copy only (cwd is the temp dir, not the checkout).
(cd "$T" && PYTHONDONTWRITEBYTECODE=1 PYTHONPATH="$KIT/lib:$KIT" python3 -I -c '
import importlib, importlib.util, os, pathlib, sys
sys.path[:0] = [os.environ["PYTHONPATH"].split(":")[0], os.environ["PYTHONPATH"].split(":")[1]]
kit = pathlib.Path(sys.path[1]); bad = []
for p in sorted((kit / "lib").glob("*.py")):
    try:
        spec = importlib.util.spec_from_file_location("lib_" + p.stem.replace("-", "_"), p)
        spec.loader.exec_module(importlib.util.module_from_spec(spec))
    except SystemExit: pass
    except (ValueError, IndexError) as exc:  # script-style module reading sys.argv at import: loading it is enough
        if "sys.argv" not in p.read_text(): bad.append("lib/%s: %r" % (p.name, exc))
    except Exception as exc: bad.append("lib/%s: %r" % (p.name, exc))
for p in sorted((kit / "agentkit").rglob("*.py")):
    name = ".".join(p.relative_to(kit).with_suffix("").parts).removesuffix(".__init__")
    try: importlib.import_module(name)
    except Exception as exc: bad.append("%s: %r" % (name, exc))
print("\n".join(bad)); sys.exit(1 if bad else 0)') || fail "import from installed copy"
# --help of every bin/agent-*, with a 10 s cap each (python subprocess; no `timeout` binary needed).
python3 -I - "$HERE" "$T" <<'PYHELP' || FAIL=1
import glob, os, re, subprocess, sys
here, tmp = sys.argv[1:]
env = dict(os.environ, PATH=os.path.join(os.environ["HOME"], ".local/bin") + ":" + os.environ["PATH"])
bad = re.compile(r"Traceback|ModuleNotFoundError|No such file or directory.*(lib|agentkit)|cannot find")
fails = []
for b in sorted(glob.glob(os.path.join(here, "bin", "agent-*"))):
    name = os.path.basename(b)
    try:
        p = subprocess.run([os.path.join(env["PATH"].split(":")[0], name), "--help"], cwd=tmp, env=env, stdin=subprocess.DEVNULL,
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=10)
    except subprocess.TimeoutExpired:
        fails.append("%s --help: timeout" % name); continue
    if p.returncode > 2 or bad.search(p.stdout):
        fails.append("%s --help (exit %d): %s" % (name, p.returncode, p.stdout[:200]))
print("\n".join("FAIL " + f for f in fails)); sys.exit(1 if fails else 0)
PYHELP
[[ $FAIL -eq 0 ]] && echo "ok installed smoke"
exit "$FAIL"
