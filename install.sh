#!/usr/bin/env bash
# Idempotent installer: bin -> ~/.local/bin, extension -> VSCode/Cursor, skill -> ~/.claude/skills.
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
VER="$(sed -n 's/.*"version": *"\([^"]*\)".*/\1/p' "$HERE/extension/package.json" | head -1)"

mkdir -p "$HOME/.local/bin"
for f in "$HERE"/bin/agent-*; do ln -sf "$f" "$HOME/.local/bin/$(basename "$f")"; done
echo "linked $(ls "$HERE"/bin | wc -l | tr -d ' ') commands into ~/.local/bin"
case ":$PATH:" in *":$HOME/.local/bin:"*) ;; *) echo "WARNING: add to your shell profile: export PATH=\"\$HOME/.local/bin:\$PATH\"" ;; esac

for d in "$HOME/.vscode/extensions" "$HOME/.cursor/extensions"; do
    [[ -d "$d" ]] || continue
    rm -rf "$d"/local.agent-monitor-0.1.0 "$d/local.agent-monitor-$VER"
    mkdir -p "$d/local.agent-monitor-$VER"
    cp -R "$HERE"/extension/. "$d/local.agent-monitor-$VER/"
    echo "installed $d/local.agent-monitor-$VER"
done

mkdir -p "$HOME/.claude/skills"
ln -sfn "$HERE/skill/agent-orchestration" "$HOME/.claude/skills/agent-orchestration"
echo "skill linked: ~/.claude/skills/agent-orchestration"
echo "run (yourself, once): agent-kit install-hooks   # mirrors Claude subagents into the monitor"
echo "reload the window (Developer: Reload Window)"
