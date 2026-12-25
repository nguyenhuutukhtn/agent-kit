#!/usr/bin/env bash
# Idempotent installer: bin -> ~/.local/bin, extension -> VSCode/Cursor, skill -> ~/.claude/skills and ${CODEX_HOME:-~/.codex}/skills.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VER="$(sed -n 's/.*"version": *"\([^"]*\)".*/\1/p' "$HERE/extension/package.json" | head -1)"

mkdir -p "$HOME/.local/bin" "$HOME/.local/share/agent-kit/lib"
# Copies, not symlinks: a worker editing bin/agent-run during an agent-kit task must not change the
# script that is running it (a symlinked agent-run died mid-run with a syntax error). Re-run after changes.
for f in "$HERE"/bin/agent-*; do
    dest="$HOME/.local/bin/$(basename "$f")"
    [[ -L "$dest" ]] && rm -f "$dest"  # cp onto an old symlink would write through into the repo
    # temp + mv: a run of the old script keeps its inode instead of reading a half-written file
    { cp "$f" "$dest.tmp.$$" && chmod +x "$dest.tmp.$$" && mv -f "$dest.tmp.$$" "$dest"; } \
        || { echo "install failed: $f -> $dest" >&2; exit 1; }
done
echo "copied $(ls "$HERE"/bin | wc -l | tr -d ' ') commands into ~/.local/bin (re-run install.sh after changes)"
for f in "$HERE"/lib/*.py "$HERE"/lib/*.sh; do
    dest="$HOME/.local/share/agent-kit/lib/$(basename "$f")"
    { cp "$f" "$dest.tmp.$$" && chmod +x "$dest.tmp.$$" && mv -f "$dest.tmp.$$" "$dest"; } \
        || { echo "install failed: $f -> $dest" >&2; exit 1; }
done
echo "copied agent-kit libraries into ~/.local/share/agent-kit/lib"
# Python package (importable with PYTHONPATH=~/.local/share/agent-kit); tests stay in the checkout.
# Stage the package, then swap it in: a worker importing agentkit never sees a missing or half-copied package.
pkg="$HOME/.local/share/agent-kit/agentkit"
stage="$pkg.new.$$"
rm -rf "$stage"
{ (cd "$HERE" && find agentkit -name '*.py' -not -path 'agentkit/tests/*' -print0 | xargs -0 -I{} sh -c 'mkdir -p "$1/$(dirname "$2")" && cp "$2" "$1/$2"' _ "$stage.d" {}) \
    && mv "$stage.d/agentkit" "$stage" && rm -rf "$stage.d" && { [[ ! -d "$pkg" ]] || mv "$pkg" "$pkg.old.$$"; } && mv "$stage" "$pkg" && rm -rf "$pkg.old.$$"; } \
    || { rm -rf "$stage" "$stage.d"; echo "install failed: agentkit" >&2; exit 1; }
echo "copied agentkit package into ~/.local/share/agent-kit/agentkit"
if [[ -d "$HERE/share" ]]; then
    mkdir -p "$HOME/.local/share/agent-kit/share"
    while IFS= read -r f; do
        rel=${f#"$HERE"/share/}
        dest="$HOME/.local/share/agent-kit/share/$rel"
        mkdir -p "$(dirname "$dest")"
        { cp "$f" "$dest.tmp.$$" && mv -f "$dest.tmp.$$" "$dest"; } \
            || { echo "install failed: $f -> $dest" >&2; exit 1; }
    done < <(find "$HERE/share" -type f)
fi
mkdir -p "$HOME/.local/share/agent-kit/hooks" "$HOME/.local/share/agent-kit/test"
cp "$HERE"/hooks/*.py "$HERE"/hooks/*.sh "$HOME/.local/share/agent-kit/hooks/"
cp "$HERE"/test/fake_agent.sh "$HOME/.local/share/agent-kit/test/"
cp "$HERE/USER.md" "$HOME/.local/share/agent-kit/USER.md"
echo "$HERE" > "$HOME/.local/share/agent-kit/source"   # doctor compares installed bin/ with this checkout
case ":$PATH:" in *":$HOME/.local/bin:"*) ;; *) echo "WARNING: add to your shell profile: export PATH=\"\$HOME/.local/bin:\$PATH\"" ;; esac

for d in "$HOME/.vscode/extensions" "$HOME/.cursor/extensions" "$HOME/.vscode-server/extensions" "$HOME/.cursor-server/extensions"; do
    [[ -d "$d" ]] || continue
    rm -rf "$d"/local.agent-monitor-0.1.0 "$d/local.agent-monitor-$VER"
    mkdir -p "$d/local.agent-monitor-$VER"
    cp -R "$HERE"/extension/. "$d/local.agent-monitor-$VER/"
    echo "installed $d/local.agent-monitor-$VER"
done

mkdir -p "$HOME/.claude/skills"
ln -sfn "$HERE/skill/agent-orchestration" "$HOME/.claude/skills/agent-orchestration"
echo "skill linked: ~/.claude/skills/agent-orchestration"
ln -sfn "$HERE/skill/pm-core" "$HOME/.claude/skills/pm-core"
echo "skill linked: ~/.claude/skills/pm-core"

mkdir -p "${CODEX_HOME:-$HOME/.codex}/skills"
ln -sfn "$HERE/skill/agent-orchestration" "${CODEX_HOME:-$HOME/.codex}/skills/agent-orchestration"
echo "skill linked: ${CODEX_HOME:-$HOME/.codex}/skills/agent-orchestration"
ln -sfn "$HERE/skill/pm-core" "${CODEX_HOME:-$HOME/.codex}/skills/pm-core"
echo "skill linked: ${CODEX_HOME:-$HOME/.codex}/skills/pm-core"
echo "run (yourself, once): agent-kit install-user   # includes USER.md in ~/.claude/CLAUDE.md"
echo "run (yourself, once): agent-kit install-hooks   # mirrors Claude subagents into the monitor"
echo "reload the window (Developer: Reload Window)"
