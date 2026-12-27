#!/usr/bin/env bash
# Install agent-kit as immutable releases with a `current` symlink (bash 3.2).
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BOOTSTRAP_UV=0
EXTRA=()
VENV_FROM_SET=0
boot_tmp=""
cleanup_boot() { [[ -z "$boot_tmp" ]] || rm -f "$boot_tmp"; }
trap cleanup_boot EXIT
usage() {
    echo "usage: install.sh [--bootstrap-uv] [--offline] [--venv-from DIR]"
}
while [[ $# -gt 0 ]]; do
    case "$1" in
        --bootstrap-uv)
            BOOTSTRAP_UV=1; shift
            ;;
        --offline)
            EXTRA+=("--offline"); shift
            ;;
        --venv-from)
            [[ $# -ge 2 && -n "${2:-}" ]] || {
                usage >&2; exit 2
            }
            EXTRA+=("--venv-from" "$2")
            VENV_FROM_SET=1
            shift 2
            ;;
        -h | --help)
            usage; exit 0
            ;;
        *)
            echo "install.sh: unknown argument: $1" >&2
            usage >&2; exit 2
            ;;
    esac
done
find_uv() {
    if [[ -n "${AGENT_KIT_UV:-}" ]]; then
        [[ -x "$AGENT_KIT_UV" ]] && printf '%s\n' "$AGENT_KIT_UV" && return 0
        return 1
    fi
    if command -v uv >/dev/null 2>&1; then
        command -v uv
        return 0
    fi
    if [[ -x "$HOME/.local/bin/uv" ]]; then
        printf '%s\n' "$HOME/.local/bin/uv"
        return 0
    fi
    return 1
}
UV="$(find_uv || true)"
if [[ -z "$UV" ]]; then
    if [[ "$BOOTSTRAP_UV" != 1 ]]; then
        echo "agent-kit: uv is required; install with: curl -LsSf https://astral.sh/uv/install.sh | sh" >&2
        exit 1
    fi
    command -v curl >/dev/null 2>&1 || {
        echo "agent-kit: curl is required for --bootstrap-uv" >&2; exit 1
    }
    echo "installing uv ..." >&2
    boot_tmp="$(mktemp "${TMPDIR:-/tmp}/uv-install.XXXXXX")"
    curl -LsSf https://astral.sh/uv/install.sh -o "$boot_tmp"
    UV_INSTALL_DIR="$HOME/.local/bin" UV_NO_MODIFY_PATH=1 sh "$boot_tmp"
    UV="$(find_uv || true)"
    [[ -n "$UV" ]] || {
        echo "agent-kit: uv installation did not produce uv" >&2; exit 1
    }
fi
if [[ "$VENV_FROM_SET" != 1 && -x "$HERE/.venv/bin/python" ]]; then
    EXTRA+=("--venv-from" "$HERE/.venv")
fi
PY=python3
if ! "$PY" -c 'import sys; raise SystemExit(0 if sys.version_info >= (3, 11) else 1)' >/dev/null 2>&1; then
    PY="$("$UV" python find '>=3.11' 2>/dev/null || true)"
    if [[ -z "$PY" ]]; then
        "$UV" python install 3.12 >/dev/null
        PY="$("$UV" python find '>=3.11')"
    fi
fi
if [[ ":$PATH:" != *":$HOME/.local/bin:"* ]]; then
    echo "WARNING: add to your shell profile: export PATH=\"\$HOME/.local/bin:\$PATH\"" >&2
fi
echo "run (yourself, once): agent-kit install-user   # includes USER.md in ~/.claude/CLAUDE.md" >&2
echo "run (yourself, once): agent-kit install-hooks   # mirrors Claude subagents into the monitor" >&2
echo "reload the window (Developer: Reload Window)" >&2
PYTHONPATH="$HERE" exec "$PY" -m agentkit.cli.install --source "$HERE" --uv "$UV" ${EXTRA[@]+"${EXTRA[@]}"}
