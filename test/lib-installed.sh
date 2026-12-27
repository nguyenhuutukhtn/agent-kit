#!/usr/bin/env bash
if [[ -z ${AGENT_KIT_JAIL:-} && -z ${AGENT_KIT_HOME:-} && -z ${AGENT_KIT_LIB:-} && -z ${AGENT_KIT_SHARE:-} && -z ${AGENT_KIT_UV:-} ]]; then
    . "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
fi
# Shared installed layout built by the real installer, cached once per source tree hash.
_INSTALLED_LAYOUT_SOURCE=$(cd -P "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
_INSTALLED_LAYOUT_CACHE_ROOT="${AGENT_KIT_INSTALLED_CACHE:-$_INSTALLED_LAYOUT_SOURCE/build/test-cache/installed}"

_installed_layout_uv() {
    local uv=${AGENT_KIT_UV:-} real_home
    if [[ -n $uv && -x $uv ]]; then
        printf '%s\n' "$uv"; return 0
    fi
    uv=$(command -v uv 2>/dev/null || true)
    if [[ -n $uv && -x $uv ]]; then
        printf '%s\n' "$uv"; return 0
    fi
    real_home=$(python3 -c 'import os,pwd; print(pwd.getpwuid(os.getuid()).pw_dir)' 2>/dev/null || true)
    if [[ -n $real_home && -x $real_home/.local/bin/uv ]]; then
        printf '%s\n' "$real_home/.local/bin/uv"; return 0
    fi
    return 1
}

_installed_layout_hash() {
    python3 -B - "$1" <<'PYHASH'
import hashlib, sys
from pathlib import Path
source = Path(sys.argv[1]).resolve()
sys.path.insert(0, str(source))
from agentkit.cli.install import _payload_hash
digest = hashlib.sha1()
digest.update(b"installed-layout-v1\0")
digest.update(_payload_hash(source).encode())
for path in (source / "install.sh", source / "test" / "lib-installed.sh"):
    digest.update(path.read_bytes())
print(digest.hexdigest()[:16])
PYHASH
}

installed_layout_use() {
    local source=$_INSTALLED_LAYOUT_SOURCE uv hash cache_root final home ready
    uv=$(_installed_layout_uv) || {
        echo 'installed layout: uv unavailable' >&2; return 1
    }
    hash=$(_installed_layout_hash "$source") || return 1
    cache_root=$_INSTALLED_LAYOUT_CACHE_ROOT
    final="$cache_root/$hash"
    home="$final/home"
    ready="$home/.local/share/agent-kit/current/.complete"
    mkdir -p "$cache_root" || return 1
    local lock="$cache_root/$hash.lock" pid
    if [[ ! -f $ready || -d $lock ]]; then
        while [[ ! -f $ready || -d $lock ]]; do
            if mkdir "$lock" 2>/dev/null; then
                printf '%s\n' "$$" >"$lock/pid"
                if [[ ! -f $ready ]]; then
                    rm -rf "$final"
                    mkdir -p "$home" || {
                        rm -rf "$lock"; return 1
                    }
                    if ! (cd "$source" && env -u CODEX_HOME -u AGENT_KIT_SOURCE -u AGENT_KIT_RELEASE -u AGENT_KIT_LIB -u AGENT_KIT_SHARE \
                        HOME="$home" AGENT_KIT_HOME="$home/.local/share/agent-kit" AGENT_KIT_BIN_DIR="$home/.local/bin" \
                        AGENT_KIT_UV="$uv" bash "$source/install.sh" --venv-from "$source/.venv") >"$cache_root/$hash.install.log" 2>&1; then
                        cat "$cache_root/$hash.install.log" >&2
                        rm -f "$cache_root/$hash.install.log"
                        rm -rf "$final" "$lock"
                        return 1
                    fi
                    rm -f "$cache_root/$hash.install.log"
                    chmod -R a-w "$final" 2>/dev/null || true
                fi
                rm -rf "$lock"
                if [[ ! -f $ready ]]; then
                    echo "installed layout: install did not create $ready" >&2
                    return 1
                fi
            else
                pid=
                [[ -f "$lock/pid" ]] && pid=$(cat "$lock/pid" 2>/dev/null || true)
                if [[ -n $pid ]] && ! kill -0 "$pid" 2>/dev/null; then
                    rm -rf "$lock"; continue
                fi
                sleep 0.2
            fi
        done
    fi
    _INSTALLED_LAYOUT_HOME="$home"
    INST_KIT="$home/.local/share/agent-kit"
    INST_BIN="$home/.local/bin"
    INST_LIB="$(cd "$INST_KIT/current" && pwd -P)/lib"
    export INST_KIT INST_BIN INST_LIB
    export AGENT_KIT_HOME="$INST_KIT" AGENT_KIT_BIN_DIR="$INST_BIN"
}

installed_layout_copy() {
    local dest=${1:?usage: installed_layout_copy <home>} src_home dest_abs old_root new_root
    installed_layout_use || return 1
    src_home=$_INSTALLED_LAYOUT_HOME
    mkdir -p "$dest" || return 1
    cp -R "$src_home/." "$dest/" || return 1
    chmod -R u+w "$dest" 2>/dev/null || true
    dest_abs=$(cd "$dest" && pwd -P) || return 1
    old_root="$src_home/.local/share/agent-kit"
    new_root="$dest_abs/.local/share/agent-kit"
    python3 -B - "$dest_abs/.local/bin" "$old_root" "$new_root" <<'PYCOPYW'
import pathlib, sys
bin_dir, old, new = sys.argv[1:]
for path in sorted(pathlib.Path(bin_dir).glob("agent-*")):
    if not path.is_file() or path.is_symlink():
        continue
    text = path.read_text(encoding="utf-8")
    if old in text:
        path.write_text(text.replace(old, new), encoding="utf-8")
PYCOPYW
    _INSTALLED_LAYOUT_HOME="$dest_abs"
    INST_KIT="$new_root"
    INST_BIN="$dest_abs/.local/bin"
    INST_LIB="$(cd "$INST_KIT/current" && pwd -P)/lib"
    export INST_KIT INST_BIN INST_LIB
    export AGENT_KIT_HOME="$INST_KIT" AGENT_KIT_BIN_DIR="$INST_BIN"
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    installed_layout_use || exit 1
    printf '%s\n%s\n' "$AGENT_KIT_HOME" "$AGENT_KIT_BIN_DIR"
fi
