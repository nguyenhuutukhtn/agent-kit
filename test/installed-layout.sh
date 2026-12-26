#!/usr/bin/env bash
# Shared fixture: lay out a fake installed kit exactly as install.sh does (bin, lib, agentkit without tests, share, hooks).
# Usage: . test/installed-layout.sh; fake_installed_layout <home> [<source-checkout>]
#   -> <home>/.local/bin, <home>/.local/share/agent-kit/{lib,agentkit,share,hooks,test}; sets INST_BIN, INST_KIT, INST_LIB.
fake_installed_layout() {
    local home=$1 src=${2:-${SOURCE:-${HERE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}}}
    INST_BIN=$home/.local/bin INST_KIT=$home/.local/share/agent-kit INST_LIB=$INST_KIT/lib
    mkdir -p "$INST_BIN" "$INST_LIB" "$INST_KIT/hooks" "$INST_KIT/test"
    cp "$src"/bin/agent-* "$INST_BIN/" && cp "$src"/lib/*.py "$src"/lib/*.sh "$INST_LIB/" || return 1
    (cd "$src" && find agentkit -name '*.py' -not -path 'agentkit/tests/*' | while IFS= read -r f; do mkdir -p "$INST_KIT/${f%/*}" && cp "$f" "$INST_KIT/$f" || exit 1; done) || return 1
    if [[ -d $src/share ]]; then cp -R "$src/share" "$INST_KIT/" || return 1; fi
    cp "$src"/hooks/*.py "$src"/hooks/*.sh "$INST_KIT/hooks/" && cp "$src/test/fake_agent.sh" "$INST_KIT/test/" && cp "$src/USER.md" "$INST_KIT/USER.md" || return 1
    echo "$src" > "$INST_KIT/source"
}
