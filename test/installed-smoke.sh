#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
# Fast smoke (<15 s): install.sh into a temp HOME, import every installed lib/*.py and agentkit module, run --help for every bin/agent-*.
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
REAL_HOME="$(python3 -c 'import os,pwd; print(pwd.getpwuid(os.getuid()).pw_dir)' 2>/dev/null || true)"
HOST_UV="${AGENT_KIT_UV:-$(command -v uv || true)}"
if [[ -z "$HOST_UV" && -x "$HOME/.local/bin/uv" ]]; then HOST_UV="$HOME/.local/bin/uv"; fi
if [[ -z "$HOST_UV" && -n "$REAL_HOME" && -x "$REAL_HOME/.local/bin/uv" ]]; then HOST_UV="$REAL_HOME/.local/bin/uv"; fi
HOST_UV_CACHE="${UV_CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/uv}"
[[ -d "$HOST_UV_CACHE/archive-v0" ]] || HOST_UV_CACHE=""
if [[ -z "$HOST_UV_CACHE" && -n "$REAL_HOME" && -d "$REAL_HOME/.cache/uv/archive-v0" ]]; then HOST_UV_CACHE="$REAL_HOME/.cache/uv"; fi
if [[ -d "$HOST_UV_CACHE" ]] && ! python3 -c 'import os, sys; p = sys.argv[1]; sys.exit(0 if os.access(p, os.W_OK) and not (os.statvfs(p).f_flag & os.ST_RDONLY) else 1)' "$HOST_UV_CACHE"; then
    cp -R "$HOST_UV_CACHE" "$T/uv-cache"; HOST_UV_CACHE="$T/uv-cache"; chmod -R u+w "$HOST_UV_CACHE"
fi
if [[ -n "$HOST_UV_CACHE" && -d "$HOST_UV_CACHE" ]]; then export UV_CACHE_DIR="$HOST_UV_CACHE"; fi
export HOME="$T/home" CODEX_HOME="$T/home/.codex" AGENT_RUNS_DIR="$T/runs" AGENT_KIT_JAIL=off
export AGENT_KIT_HOME="$HOME/.local/share/agent-kit" AGENT_KIT_BIN_DIR="$HOME/.local/bin" AGENT_KIT_UV="$HOST_UV"
mkdir -p "$HOME" "$AGENT_RUNS_DIR"
bash "$HERE/install.sh" --venv-from "$HERE/.venv" >"$T/install.out" 2>&1 || { cat "$T/install.out"; echo "FAIL install.sh"; exit 1; }
KIT="$HOME/.local/share/agent-kit"
FAIL=0
fail() { echo "FAIL $*"; FAIL=1; }
[[ -d $KIT/agentkit && ! -d $KIT/agentkit/tests ]] || fail "installed agentkit package missing or ships tests"
[[ -d $KIT/lib && ! -L $KIT/lib ]] || fail "compat lib is not a real directory"
[[ -d $KIT/agentkit && ! -L $KIT/agentkit ]] || fail "compat agentkit is not a real directory"
[[ -L $KIT/current && -f $KIT/current/.complete && -x $KIT/current/venv/bin/python ]] || fail "release current layout missing"
for f in "$AGENT_KIT_BIN_DIR"/agent-*; do
    name=${f##*/}
    cmp -s "$f" "$HERE/bin/$name" && fail "$name is a plain copy, not a wrapper"
    bash -n "$f" || fail "$name bash -n"
    grep -qF 'exec "$root/current/bin/'"$name"'" "$@"' "$f" || fail "$name wrapper exec missing"
    if grep -Eq '(\$\{[A-Za-z_][A-Za-z0-9_]*,,\}|declare -A|\[\[ -v|mapfile)' "$f"; then fail "$name bash-4 construct"; fi
    [[ $(wc -l < "$f" | tr -d ' ') -le 5 ]] || fail "$name wrapper too long"
done
complete="$KIT/current/.complete"
mv "$complete" "$complete.hold"
incomplete_out=$("$AGENT_KIT_BIN_DIR/agent-status" 2>&1); incomplete_status=$?
mv "$complete.hold" "$complete"
[[ $incomplete_status -ne 0 && $(printf '%s\n' "$incomplete_out" | wc -l | tr -d ' ') -eq 1 ]] || fail "wrapper accepts release without .complete"
grep -q '^agent-kit: release incomplete:' <<<"$incomplete_out" || fail "wrapper incomplete error line"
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
# Doctor and orient should resolve the checkout and accept freshly generated wrappers.
DOCTOR_OUT="$T/doctor.out"; ORIENT_OUT="$T/orient.out"
git init -q "$T/project" || fail "create doctor fixture"
(cd "$T/project" && AGENT_KIT_DOCTOR_FETCH=0 "$HOME/.local/bin/agent-kit" doctor >"$DOCTOR_OUT" 2>&1) || true
(cd "$T/project" && "$HOME/.local/bin/agent-kit" orient >"$ORIENT_OUT" 2>&1) || true
grep -q '^ok installed bin matches checkout' "$DOCTOR_OUT" || { grep -E 'installed|agent-kit source' "$DOCTOR_OUT"; fail "installed doctor wrapper drift"; }
if grep -q 'agent-kit source.*not a git checkout\|WARN installed bin copies' "$DOCTOR_OUT"; then fail "installed doctor source"; fi
grep -q '^== now ==' "$ORIENT_OUT" || fail "installed orient ran"
if grep -q 'install drift:.*bin' "$ORIENT_OUT"; then fail "installed orient wrapper drift"; fi
cp "$HOME/.local/bin/agent-status" "$T/status-wrapper"
printf '# changed\n' >>"$HOME/.local/bin/agent-status"
(cd "$T/project" && AGENT_KIT_DOCTOR_FETCH=0 "$HOME/.local/bin/agent-kit" doctor >"$DOCTOR_OUT" 2>&1) || true
(cd "$T/project" && "$HOME/.local/bin/agent-kit" orient >"$ORIENT_OUT" 2>&1) || true
grep -q '^WARN installed bin copies (1 files) differ' "$DOCTOR_OUT" || fail "doctor detects modified wrapper"
grep -q 'install drift: 1 files (bin)' "$ORIENT_OUT" || fail "orient detects modified wrapper"
cp "$T/status-wrapper" "$HOME/.local/bin/agent-status"
# Proves the released installer code from origin/<base> installs a payload taken wholly from HEAD,
# switches current to it, and can replace the wrappers and real compat lib directory. Base installer
# code and HEAD payload live in separate trees, so no directory mixes base and HEAD files.
BASE_BRANCH=$(cd "$HERE" && "$HERE/bin/agent-kit" config repo.base_branch 2>/dev/null || true)
[[ -n "$BASE_BRANCH" ]] || BASE_BRANCH=main
BASE_REF="refs/remotes/origin/$BASE_BRANCH"
BASE_SHA=$(git -C "$HERE" rev-parse -q --verify "$BASE_REF^{commit}" 2>/dev/null || true)
[[ -n "$BASE_SHA" ]] || fail "missing base ref origin/$BASE_BRANCH"
BASE_INSTALLER="$T/base-installer"; HEAD_SOURCE="$T/head-source"; OLD_CONTRACT="$T/old-contract"
mkdir -p "$BASE_INSTALLER" "$HEAD_SOURCE" "$OLD_CONTRACT/test" "$T/artifacts"
git -C "$HERE" archive "$BASE_SHA" install.sh agentkit | tar -x -C "$BASE_INSTALLER" || fail "read pre-release installer"
for item in agentkit bin lib share hooks extension skill test USER.md pyproject.toml uv.lock; do cp -R "$HERE/$item" "$HEAD_SOURCE/$item"; done
# Leave stale compat files and a broken wrapper behind so the base installer must replace them.
printf '\nraise RuntimeError("stale compat")\n' >>"$KIT/agentkit/__init__.py"
printf '\nraise RuntimeError("stale compat")\n' >>"$KIT/lib/runstatus.py"
printf '#!/bin/sh\nexit 9\n' >"$HOME/.local/bin/agent-wait"; chmod +x "$HOME/.local/bin/agent-wait"
OLD_CURRENT=$(readlink "$KIT/current")
( cd "$T" && PYTHONPATH="$BASE_INSTALLER" python3 -m agentkit.cli.install --source "$HEAD_SOURCE" --uv "$HOST_UV" --venv-from "$HERE/.venv" ) >"$T/old-install.out" 2>&1 || fail "pre-release installer over HEAD payload"
NEW_CURRENT=$(readlink "$KIT/current")
[[ -n "$NEW_CURRENT" && "$NEW_CURRENT" != "$OLD_CURRENT" ]] || fail "pre-release installer did not switch release"
ln -s "$HOME/.local/bin" "$OLD_CONTRACT/bin"
ln -s "$KIT/lib" "$OLD_CONTRACT/lib"
ln -s "$KIT/agentkit" "$OLD_CONTRACT/agentkit"
ln -s "$HERE/test/contract" "$OLD_CONTRACT/test/contract"
( unset AGENT_KIT_HOME AGENT_KIT_BIN_DIR AGENT_KIT_RELEASE; PATH="$HOME/.local/bin:$PATH" bash "$HERE/test/contract-case.sh" "$T/artifacts" ) >"$T/old-contract.out" 2>&1 || fail "pre-release contract fixtures"
python3 - "$HERE/test/contract.py" "$T/contract-installed.py" "$KIT" <<'PYCONTRACT'
import sys
source, target, share = sys.argv[1:]
text = open(source, encoding="utf-8").read()
text = text.replace('"AGENT_KIT_JAIL": "off",', '"AGENT_KIT_SHARE": ' + repr(share) + ', "AGENT_KIT_JAIL": "off",')
open(target, "w", encoding="utf-8").write(text)
PYCONTRACT
PATH="$HOME/.local/bin:$PATH" python3 -I "$T/contract-installed.py" "$OLD_CONTRACT" "$T/artifacts" >>"$T/old-contract.out" 2>&1 || { tail -20 "$T/old-contract.out"; fail "pre-release contract snapshots"; }
[[ $FAIL -eq 0 ]] && echo "ok installed smoke"
exit "$FAIL"
