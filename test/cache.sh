#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
# Offline cache launcher tests. Usage: bash test/cache.sh
set -uo pipefail
export AGENT_NOTIFY=0  # agent-run notifies on exit; tests never fire real desktop notifications
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PATH="$HERE/bin:$PATH"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
FAIL=0
ok() { if [[ "$2" == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: got '$2' want '$3'"; FAIL=1; fi; }
REPO="$T/repo"; mkdir -p "$REPO"; (cd "$REPO" && git init -q)
printf '[agents]\nallowed = ["codex"]\n' >"$REPO/.agent-kit.toml"
FAKE="$T/fake"; mkdir -p "$FAKE/go-dir" "$FAKE/pnpm-dir" "$FAKE/npm-dir" "$FAKE/flutter-dir" "$FAKE/flutter-sdk/bin/cache" "$FAKE/home/.local/share/pnpm/store/v10"
CODEX_LOG="$T/codex.log"; export CODEX_LOG
cat >"$FAKE/codex" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$CODEX_LOG"
SH
cat >"$FAKE/go-dir/go" <<'SH'
#!/usr/bin/env bash
if [[ "$1" == env && "$2" == GOMODCACHE ]]; then echo "$GO_CACHE"; fi
SH
cat >"$FAKE/pnpm-dir/pnpm" <<'SH'
#!/usr/bin/env bash
if [[ "$1" == store && "$2" == path ]]; then echo "$PNPM_REPORTED"; fi
if [[ "$1" == fetch ]]; then printf 'pnpm-fetch\n' >>"$PNPM_WARM_LOG"; printf '%s\n' "$PWD" >"$PNPM_CWD_LOG"; touch warm-touch; exit "${PNPM_EXIT:-0}"; fi
SH
cat >"$FAKE/pnpm-dir/node" <<'SH'
#!/usr/bin/env bash
exit 0
SH
FLUTTER_WARM_LOG="$T/flutter-warm.log"; export FLUTTER_WARM_LOG
cat >"$FAKE/flutter-sdk/bin/flutter" <<'SH'
#!/usr/bin/env bash
printf '%s|%s|%s|%s|%s\n' "$*" "$PWD" "${PUB_CACHE:-}" "${XDG_CONFIG_HOME:-}" "$0" >>"$FLUTTER_WARM_LOG"
if [[ "$1" == pub ]]; then touch warm-touch; exit "${FLUTTER_EXIT:-0}"; fi
exit 0
SH
printf '{"frameworkVersion":"3.27.0"}\n' >"$FAKE/flutter-sdk/bin/cache/flutter.version.json"
ln -s "$FAKE/flutter-sdk/bin/flutter" "$FAKE/flutter-dir/flutter"
NPM_WARM_LOG="$T/npm-warm.log"; export NPM_WARM_LOG
cat >"$FAKE/npm-dir/npm" <<'SH'
#!/usr/bin/env bash
files=$(ls -A "$PWD" 2>/dev/null | LC_ALL=C sort | tr '\n' ' ')
printf '%s|%s|%s|%s\n' "$*" "$PWD" "${npm_config_cache:-}" "$files" >>"$NPM_WARM_LOG"
touch warm-touch
exit "${NPM_EXIT:-0}"
SH
cp "$FAKE/pnpm-dir/node" "$FAKE/npm-dir/node"
chmod +x "$FAKE/codex" "$FAKE/go-dir/go" "$FAKE/pnpm-dir/pnpm" "$FAKE/pnpm-dir/node" "$FAKE/flutter-sdk/bin/flutter" "$FAKE/npm-dir/npm" "$FAKE/npm-dir/node"
export GO_CACHE="$FAKE/go-cache" PNPM_STORE="$FAKE/home/.local/share/pnpm/store/v10"
export PNPM_REPORTED="$PNPM_STORE"
mkdir -p "$GO_CACHE"
export HOME="$FAKE/home" AGENT_RUNS_DIR="$T/runs"
PNPM_WARM_LOG="$T/pnpm-warm.log"; export PNPM_WARM_LOG
PNPM_CWD_LOG="$T/pnpm-cwd.log"; export PNPM_CWD_LOG
COMMON=(PATH="$FAKE/go-dir:$FAKE/pnpm-dir:$FAKE/npm-dir:$FAKE/flutter-dir:$FAKE:$HERE/bin:/usr/bin:/bin" HOME="$HOME" AGENT_RUNS_DIR="$AGENT_RUNS_DIR" GO_CACHE="$GO_CACHE" PNPM_STORE="$PNPM_STORE" PNPM_REPORTED="$PNPM_REPORTED" FLUTTER_WARM_LOG="$FLUTTER_WARM_LOG" NPM_WARM_LOG="$NPM_WARM_LOG")
(cd "$REPO" && env "${COMMON[@]}" GO_CACHE="$GO_CACHE" PNPM_STORE="$PNPM_STORE" /bin/bash "$HERE/bin/agent-codex" CACHE-GO --go "go prompt" >/dev/null 2>&1)
go_argv=$(cat "$CODEX_LOG")
ok "go GOPROXY offline" "$([[ "$go_argv" == *'GOPROXY="off"'* ]] && echo yes || echo no)" yes
ok "go module cache" "$([[ "$go_argv" == *"GOMODCACHE=\"$GO_CACHE\""* ]] && echo yes || echo no)" yes
ok "go cache" "$([[ "$go_argv" == *"GOCACHE=\"$REPO/build/go-cache\""* ]] && echo yes || echo no)" yes
ok "go PATH first" "$([[ "$go_argv" == *"PATH=\"$FAKE/go-dir:$FAKE"* ]] && echo yes || echo no)" yes
MISE_BIN="$T/mise-bin"; MISE_GO="$T/mise-go/bin"; mkdir -p "$MISE_BIN" "$MISE_GO"
cp "$FAKE/go-dir/go" "$MISE_GO/go"; chmod +x "$MISE_GO/go"
cat >"$MISE_BIN/mise" <<'SH'
#!/usr/bin/env bash
if [[ "$1" == which && "$2" == go ]]; then echo "$MISE_GO/go"; else exit 1; fi
SH
chmod +x "$MISE_BIN/mise"
(cd "$REPO" && env PATH="$MISE_BIN:$FAKE/pnpm-dir:$FAKE:$HERE/bin:/usr/bin:/bin" MISE_GO="$MISE_GO" GO_CACHE="$GO_CACHE" /bin/bash "$HERE/bin/agent-codex" CACHE-MISE --go "mise prompt" >/dev/null 2>&1)
mise_argv=$(cat "$CODEX_LOG")
ok "mise go PATH first" "$([[ "$mise_argv" == *"PATH=\"$MISE_GO:"* ]] && echo yes || echo no)" yes
(cd "$REPO" && env "${COMMON[@]}" /bin/bash "$HERE/bin/agent-codex" CACHE-PNPM --pnpm "pnpm prompt" >/dev/null 2>&1)
pnpm_argv=$(cat "$CODEX_LOG")
ok "pnpm store" "$([[ "$pnpm_argv" == *"npm_config_store_dir=\"$PNPM_STORE\""* ]] && echo yes || echo no)" yes
ok "pnpm offline" "$([[ "$pnpm_argv" == *'npm_config_offline="true"'* ]] && echo yes || echo no)" yes
ok "pnpm engine-strict off" "$([[ "$pnpm_argv" == *'npm_config_engine_strict="false"'* ]] && echo yes || echo no)" yes

# Pinned Node/pnpm must be found in mise's install tree even when neither the
# PATH nor `mise which` can resolve them.
PICK_REPO="$T/pick-repo"; PICK_DATA="$T/pick-mise"; PICK_BIN="$T/pick-bin"
mkdir -p "$PICK_REPO" "$PICK_BIN" \
    "$PICK_DATA/installs/node/22.2.0/bin" \
    "$PICK_DATA/installs/node/24.15.0/bin" \
    "$PICK_DATA/installs/node/24.21.0/bin" \
    "$PICK_DATA/installs/pnpm/10.33.2" \
    "$PICK_DATA/installs/pnpm/11.24.0"
(cd "$PICK_REPO" && git init -q)
printf '[agents]\nallowed = ["codex"]\n' >"$PICK_REPO/.agent-kit.toml"
printf '24\n' >"$PICK_REPO/.nvmrc"
printf '{"packageManager":"pnpm@11.24.0","engines":{"node":">=24","pnpm":">=11"}}\n' >"$PICK_REPO/package.json"
for node_version in 22.2.0 24.15.0 24.21.0; do
    printf '#!/usr/bin/env bash\nexit 0\n' >"$PICK_DATA/installs/node/$node_version/bin/node"
    chmod +x "$PICK_DATA/installs/node/$node_version/bin/node"
done
cat >"$PICK_DATA/installs/pnpm/10.33.2/pnpm" <<'SH'
#!/usr/bin/env bash
if [[ "$1" == --version ]]; then echo 10.33.2; fi
if [[ "$1" == store && "$2" == path ]]; then echo "$PNPM_REPORTED"; fi
SH
cat >"$PICK_DATA/installs/pnpm/11.24.0/pnpm" <<'SH'
#!/usr/bin/env bash
if [[ "$1" == --version ]]; then echo 11.24.0; exit 0; fi
if [[ "$1" == fetch ]]; then
    printf '%s\n' "$*" >>"$PNPM_WARM_LOG"
    exit "${PNPM_EXIT:-0}"
fi
SH
cat >"$PICK_BIN/mise" <<'SH'
#!/usr/bin/env bash
echo 'mise: pnpm is a mise bin however it is not currently active' >&2
exit 1
SH
chmod +x "$PICK_DATA/installs/pnpm/10.33.2/pnpm" "$PICK_DATA/installs/pnpm/11.24.0/pnpm" "$PICK_BIN/mise"
pick_node() { MISE_DATA_DIR="$PICK_DATA" /bin/bash -c 'source "$1"; toolpick_node "$2"' _ "$HERE/lib/toolpick.sh" "$1"; }
pick_pnpm() { MISE_DATA_DIR="$PICK_DATA" /bin/bash -c 'source "$1"; toolpick_pnpm "$2"' _ "$HERE/lib/toolpick.sh" "$1"; }
ok "toolpick node from .nvmrc" "$(pick_node "$PICK_REPO")" "$PICK_DATA/installs/node/24.21.0/bin/node"
printf '2\n' >"$PICK_REPO/.nvmrc"
pick_node "$PICK_REPO" >/dev/null 2>&1; prefix_status=$?
ok "toolpick node prefix not substring" "$prefix_status" 1
printf '24\n' >"$PICK_REPO/.nvmrc"
ok "toolpick pnpm exact packageManager" "$(pick_pnpm "$PICK_REPO")" "$PICK_DATA/installs/pnpm/11.24.0/pnpm"
printf '{"engines":{"node":">=24","pnpm":">=11"}}\n' >"$PICK_REPO/package.json"
ok "toolpick pnpm engines fallback" "$(pick_pnpm "$PICK_REPO")" "$PICK_DATA/installs/pnpm/11.24.0/pnpm"
MISSING_DATA="$T/missing-mise"; mkdir -p "$MISSING_DATA/installs/node"
MISE_DATA_DIR="$MISSING_DATA" /bin/bash -c 'source "$1"; toolpick_node "$2"' _ "$HERE/lib/toolpick.sh" "$PICK_REPO" >/dev/null 2>&1; missing_pick=$?
ok "toolpick nothing installed" "$missing_pick" 1
printf '{"packageManager":"pnpm@11.24.0","engines":{"node":">=24","pnpm":">=11"}}\n' >"$PICK_REPO/package.json"
: >"$CODEX_LOG"
(cd "$PICK_REPO" && env PATH="$PICK_BIN:$FAKE:$HERE/bin:/usr/bin:/bin" HOME="$HOME" AGENT_RUNS_DIR="$AGENT_RUNS_DIR" MISE_DATA_DIR="$PICK_DATA" PNPM_REPORTED="$PNPM_REPORTED" /bin/bash "$HERE/bin/agent-codex" CACHE-PNPM11 --pnpm prompt >/dev/null 2>&1); pnpm11_launch=$?
pnpm11_argv=$(cat "$CODEX_LOG")
ok "codex pnpm11 PATH first" "$pnpm11_launch:$([[ "$pnpm11_argv" == *"PATH=\"$PICK_DATA/installs/node/24.21.0/bin:$PICK_DATA/installs/pnpm/11.24.0:"* ]] && echo yes || echo no)" "0:yes"
ok "codex pnpm11 store" "$([[ "$pnpm11_argv" == *"npm_config_store_dir=\"$PICK_REPO/build/pnpm-store\""* && "$pnpm11_argv" == *'npm_config_verify_deps_before_run="false"'* ]] && echo yes || echo no)" yes
printf '{"packageManager":"pnpm@10.33.2","engines":{"node":">=24","pnpm":">=10"}}\n' >"$PICK_REPO/package.json"
: >"$CODEX_LOG"
(cd "$PICK_REPO" && env PATH="$PICK_BIN:$FAKE:$HERE/bin:/usr/bin:/bin" HOME="$HOME" AGENT_RUNS_DIR="$AGENT_RUNS_DIR" MISE_DATA_DIR="$PICK_DATA" PNPM_REPORTED="$PNPM_REPORTED" /bin/bash "$HERE/bin/agent-codex" CACHE-PNPM10 --pnpm prompt >/dev/null 2>&1); pnpm10_launch=$?
pnpm10_argv=$(cat "$CODEX_LOG")
ok "codex pnpm10 store unchanged" "$pnpm10_launch:$([[ "$pnpm10_argv" == *"npm_config_store_dir=\"$PNPM_STORE\""* && "$pnpm10_argv" == *"$PICK_DATA/installs/pnpm/10.33.2:"* && "$pnpm10_argv" != *"installs/pnpm/11.24.0"* ]] && echo yes || echo no)" "0:yes"
printf '{"packageManager":"pnpm@11.24.0","engines":{"node":">=24","pnpm":">=11"}}\n' >"$PICK_REPO/package.json"
touch "$PICK_REPO/pnpm-lock.yaml"
: >"$PNPM_WARM_LOG"
(cd "$PICK_REPO" && env PATH="$PICK_BIN:$FAKE:$HERE/bin:/usr/bin:/bin" HOME="$HOME" AGENT_RUNS_DIR="$AGENT_RUNS_DIR" MISE_DATA_DIR="$PICK_DATA" /bin/bash "$HERE/bin/agent-kit" warm pnpm . >/dev/null 2>&1); warm_pnpm11=$?
ok "warm pnpm11 uses mise-free pick" "$warm_pnpm11:$(cat "$PNPM_WARM_LOG")" "0:fetch --store-dir $PICK_REPO/build/pnpm-store"
INSTALLED_BIN="$T/installed-bin"; INSTALLED_LIB="$T/installed-lib"; mkdir -p "$INSTALLED_BIN" "$INSTALLED_LIB"
cp "$HERE/bin/agent-codex" "$HERE/bin/agent-kit" "$INSTALLED_BIN/"
cp "$HERE"/lib/* "$INSTALLED_LIB/"
: >"$CODEX_LOG"
(cd "$PICK_REPO" && env PATH="$PICK_BIN:$FAKE:$INSTALLED_BIN:$HERE/bin:/usr/bin:/bin" HOME="$HOME" AGENT_RUNS_DIR="$AGENT_RUNS_DIR" AGENT_KIT_LIB="$INSTALLED_LIB" MISE_DATA_DIR="$PICK_DATA" /bin/bash "$INSTALLED_BIN/agent-codex" CACHE-PNPM11-INSTALLED --pnpm prompt >/dev/null 2>&1); installed_pick=$?
installed_argv=$(cat "$CODEX_LOG")
ok "toolpick installed copy" "$installed_pick:$([[ "$installed_argv" == *"npm_config_store_dir=\"$PICK_REPO/build/pnpm-store\""* ]] && echo yes || echo no)" "0:yes"
TOOLPICK_SNAPSHOT="$T/toolpick.sh"; cp "$HERE/lib/toolpick.sh" "$TOOLPICK_SNAPSHOT"
python3 - "$HERE/lib/toolpick.sh" <<'PY'
import sys
path = sys.argv[1]
with open(path, encoding="utf-8") as handle:
    text = handle.read()
old = "if best is None or candidate > best[0]:"
if text.count(old) != 1:
    raise SystemExit(2)
with open(path, "w", encoding="utf-8") as handle:
    handle.write(text.replace(old, "if best is None:"))
PY
mutated_node=$(pick_node "$PICK_REPO")
cp "$TOOLPICK_SNAPSHOT" "$HERE/lib/toolpick.sh"
ok "toolpick mutation check" "$([ "$mutated_node" != "$PICK_DATA/installs/node/24.21.0/bin/node" ] && echo yes || echo no):$(cmp -s "$TOOLPICK_SNAPSHOT" "$HERE/lib/toolpick.sh" && echo yes || echo no)" "yes:yes"
: >"$PNPM_WARM_LOG"
: >"$CODEX_LOG"
(cd "$REPO" && env "${COMMON[@]}" /bin/bash "$HERE/bin/agent-codex" CACHE-FLUTTER --flutter prompt >/dev/null 2>&1); flutter_launch=$?
flutter_argv=$(cat "$CODEX_LOG")
ok "flutter launch succeeds" "$flutter_launch" 0
ok "flutter SDK PATH first" "$([[ "$flutter_argv" == *"PATH=\"$REPO/build/flutter-sdk/3.27.0/bin:"* ]] && echo yes || echo no)" yes
ok "flutter pub cache" "$([[ "$flutter_argv" == *"PUB_CACHE=\"$REPO/build/pub-cache\""* ]] && echo yes || echo no)" yes
ok "flutter analytics suppressed" "$([[ "$flutter_argv" == *'FLUTTER_SUPPRESS_ANALYTICS="true"'* ]] && echo yes || echo no)" yes
ok "flutter config home" "$([[ "$flutter_argv" == *"XDG_CONFIG_HOME=\"$REPO/build/flutter-home\""* ]] && echo yes || echo no)" yes
ok "flutter SDK copied" "$([[ -f "$REPO/build/flutter-sdk/3.27.0/bin/flutter" ]] && echo yes || echo no)" yes
touch "$REPO/build/flutter-sdk/3.27.0/reuse-marker"
(cd "$REPO" && env "${COMMON[@]}" /bin/bash "$HERE/bin/agent-codex" CACHE-FLUTTER2 --flutter prompt >/dev/null 2>&1)
ok "flutter SDK copy reused" "$([[ -f "$REPO/build/flutter-sdk/3.27.0/reuse-marker" ]] && echo yes || echo no)" yes
FALLBACK_SDK="$T/fallback-sdk"; FALLBACK_DIR="$T/fallback-flutter-dir"; mkdir -p "$FALLBACK_SDK/bin" "$FALLBACK_DIR"
cp "$FAKE/flutter-sdk/bin/flutter" "$FALLBACK_SDK/bin/flutter"; printf '3.28.0\nignored\n' >"$FALLBACK_SDK/version"; ln -s "$FALLBACK_SDK/bin/flutter" "$FALLBACK_DIR/flutter"
(cd "$REPO" && env PATH="$FALLBACK_DIR:$FAKE:$HERE/bin:/usr/bin:/bin" HOME="$HOME" AGENT_RUNS_DIR="$AGENT_RUNS_DIR" /bin/bash "$HERE/bin/agent-codex" CACHE-FLUTTER-FALLBACK --flutter prompt >/dev/null 2>&1); fallback_launch=$?
ok "flutter root version fallback" "$fallback_launch:$([[ -f "$REPO/build/flutter-sdk/3.28.0/bin/flutter" ]] && echo yes || echo no)" "0:yes"
printf '../x\n' >"$FALLBACK_SDK/version"
(cd "$REPO" && env PATH="$FALLBACK_DIR:$FAKE:$HERE/bin:/usr/bin:/bin" HOME="$HOME" AGENT_RUNS_DIR="$AGENT_RUNS_DIR" /bin/bash "$HERE/bin/agent-codex" CACHE-FLUTTER-BADVER --flutter prompt >/dev/null 2>&1); ok "unsafe flutter version refused" "$?" 2
printf '3.28.0\n' >"$FALLBACK_SDK/version"
ln -s "$T/elsewhere" "$REPO/build/flutter-sdk/4.0.0"
printf '4.0.0\n' >"$FALLBACK_SDK/version"
(cd "$REPO" && env PATH="$FALLBACK_DIR:$FAKE:$HERE/bin:/usr/bin:/bin" HOME="$HOME" AGENT_RUNS_DIR="$AGENT_RUNS_DIR" /bin/bash "$HERE/bin/agent-codex" CACHE-FLUTTER-VER-SYM --flutter prompt >/dev/null 2>&1); ok "symlinked flutter version refused" "$?" 2
rm -f "$REPO/build/flutter-sdk/4.0.0"
mv "$REPO/build/pub-cache" "$REPO/build/pub-cache.saved"; ln -s "$T/elsewhere" "$REPO/build/pub-cache"
printf '4.1.0\n' >"$FALLBACK_SDK/version"
(cd "$REPO" && env PATH="$FALLBACK_DIR:$FAKE:$HERE/bin:/usr/bin:/bin" HOME="$HOME" AGENT_RUNS_DIR="$AGENT_RUNS_DIR" /bin/bash "$HERE/bin/agent-codex" CACHE-FLUTTER-PUB-SYM --flutter prompt >/dev/null 2>&1); guard_before_copy=$?
ok "flutter cache guard precedes SDK copy" "$guard_before_copy:$([[ ! -e "$REPO/build/flutter-sdk/4.1.0" ]] && echo yes || echo no)" "2:yes"
rm -f "$REPO/build/pub-cache"; mv "$REPO/build/pub-cache.saved" "$REPO/build/pub-cache"
RACE_MV_DIR="$T/race-mv"; mkdir -p "$RACE_MV_DIR"; printf '4.2.0\n' >"$FALLBACK_SDK/version"
cat >"$RACE_MV_DIR/mv" <<'SH'
#!/usr/bin/env bash
case "$2" in
    */build/flutter-sdk/4.2.0) mkdir -p "$2/bin"; touch "$2/bin/flutter"; exit 7 ;;
    *) exec /bin/mv "$@" ;;
esac
SH
chmod +x "$RACE_MV_DIR/mv"
(cd "$REPO" && env PATH="$RACE_MV_DIR:$FALLBACK_DIR:$FAKE:$HERE/bin:/usr/bin:/bin" HOME="$HOME" AGENT_RUNS_DIR="$AGENT_RUNS_DIR" /bin/bash "$HERE/bin/agent-codex" CACHE-FLUTTER-RACE --flutter prompt >/dev/null 2>&1); race_launch=$?
ok "flutter copy race reuses winner" "$race_launch:$([[ -f "$REPO/build/flutter-sdk/4.2.0/bin/flutter" ]] && echo yes || echo no)" "0:yes"
ok "flutter copy race removes temp" "$([[ -z "$(find "$REPO/build/flutter-sdk" -name '.tmp.*' -print | head -1)" ]] && echo yes || echo no)" yes
(cd "$REPO" && env "${COMMON[@]}" /bin/bash "$HERE/bin/agent-codex" CACHE-FLUTTER-RO --flutter --sandbox read-only prompt >/dev/null 2>&1); ok "flutter read-only refused" "$?" 2
(cd "$REPO" && env PATH="$FAKE:$HERE/bin:/usr/bin:/bin" HOME="$HOME" AGENT_RUNS_DIR="$AGENT_RUNS_DIR" /bin/bash "$HERE/bin/agent-codex" CACHE-FLUTTER-MISSING --flutter prompt >/dev/null 2>&1); ok "missing flutter refused" "$?" 2
BAD_SDK="$T/bad-sdk"; mkdir -p "$BAD_SDK/bin" "$T/bad-flutter-dir"; cp "$FAKE/flutter-sdk/bin/flutter" "$BAD_SDK/bin/flutter"; ln -s "$BAD_SDK/bin/flutter" "$T/bad-flutter-dir/flutter"
(cd "$REPO" && env PATH="$T/bad-flutter-dir:$FAKE:$HERE/bin:/usr/bin:/bin" HOME="$HOME" AGENT_RUNS_DIR="$AGENT_RUNS_DIR" /bin/bash "$HERE/bin/agent-codex" CACHE-FLUTTER-VERSION --flutter prompt >/dev/null 2>&1); ok "unreadable flutter version refused" "$?" 2
rm -rf "$REPO/build/flutter-sdk"; ln -s "$T/elsewhere" "$REPO/build/flutter-sdk"
(cd "$REPO" && env "${COMMON[@]}" /bin/bash "$HERE/bin/agent-codex" CACHE-FLUTTER-SYM --flutter prompt >/dev/null 2>&1); ok "symlinked flutter SDK refused" "$?" 2
rm -f "$REPO/build/flutter-sdk"; mkdir -p "$REPO/build/flutter-sdk"
FAIL_SDK="$T/fail-sdk"; FAIL_FLUTTER_DIR="$T/fail-flutter-dir"; FAIL_CP_DIR="$T/fail-cp-dir"
mkdir -p "$FAIL_SDK/bin/cache" "$FAIL_FLUTTER_DIR" "$FAIL_CP_DIR"
cp "$FAKE/flutter-sdk/bin/flutter" "$FAIL_SDK/bin/flutter"
printf '{"frameworkVersion":"9.9.9"}\n' >"$FAIL_SDK/bin/cache/flutter.version.json"
ln -s "$FAIL_SDK/bin/flutter" "$FAIL_FLUTTER_DIR/flutter"
cat >"$FAIL_CP_DIR/cp" <<'SH'
#!/usr/bin/env bash
exit 6
SH
chmod +x "$FAIL_CP_DIR/cp" "$FAIL_SDK/bin/flutter"
(cd "$REPO" && env PATH="$FAIL_CP_DIR:$FAIL_FLUTTER_DIR:$FAKE:$HERE/bin:/usr/bin:/bin" HOME="$HOME" AGENT_RUNS_DIR="$AGENT_RUNS_DIR" /bin/bash "$HERE/bin/agent-codex" CACHE-FLUTTER-COPY --flutter prompt >/dev/null 2>&1); flutter_copy_fail=$?
ok "failed flutter SDK copy is nonzero" "$flutter_copy_fail" 6
ok "failed flutter SDK copy has no destination" "$([[ ! -e "$REPO/build/flutter-sdk/9.9.9" ]] && echo yes || echo no)" yes
ok "failed flutter SDK copy removes temp" "$([[ -z "$(find "$REPO/build/flutter-sdk" -name '.tmp.*' -print -quit)" ]] && echo yes || echo no)" yes
: >"$CODEX_LOG"
(cd "$REPO" && env "${COMMON[@]}" /bin/bash "$HERE/bin/agent-codex" CACHE-NPM --npm prompt >/dev/null 2>&1); npm_launch=$?
npm_argv=$(cat "$CODEX_LOG")
ok "npm launch succeeds" "$npm_launch" 0
ok "npm private cache" "$([[ "$npm_argv" == *"npm_config_cache=\"$REPO/build/npm-cache\""* ]] && echo yes || echo no)" yes
ok "npm offline" "$([[ "$npm_argv" == *'npm_config_offline="true"'* ]] && echo yes || echo no)" yes
: >"$CODEX_LOG"
(cd "$REPO" && env "${COMMON[@]}" /bin/bash "$HERE/bin/agent-codex" CACHE-NPM-PNPM --npm --pnpm prompt >/dev/null 2>&1)
npm_pnpm_argv=$(cat "$CODEX_LOG")
ok "npm plus pnpm keeps store" "$([[ "$npm_pnpm_argv" == *"npm_config_store_dir=\"$PNPM_STORE\""* ]] && echo yes || echo no)" yes
npm_after_pnpm=${npm_pnpm_argv#*"npm_config_cache=\"$REPO/build/pnpm-cache\""}
ok "npm cache wins over pnpm" "$([[ "$npm_after_pnpm" != "$npm_pnpm_argv" && "$npm_after_pnpm" == *"npm_config_cache=\"$REPO/build/npm-cache\""* ]] && echo yes || echo no)" yes
cp "$FAKE/go-dir/go" "$FAKE/go-dir/go.saved"
(cd "$REPO" && env "${COMMON[@]}" /bin/bash "$HERE/bin/agent-codex" CACHE-RO --go --sandbox read-only prompt >/dev/null 2>&1); ok "cache read-only refused" "$?" 2
rm -f "$FAKE/go-dir/go"; (cd "$REPO" && env "${COMMON[@]}" /bin/bash "$HERE/bin/agent-codex" CACHE-MISSING --go prompt >"$T/missing.out" 2>&1); missing=$?
ok "missing tool refused" "$missing" 2
ok "missing tool message" "$(grep -c 'go not found (PATH or mise' "$T/missing.out")" 1
cp "$FAKE/go-dir/go.saved" "$FAKE/go-dir/go"
ln -s "$T/elsewhere" "$REPO/build/go-cache" 2>/dev/null || { mkdir -p "$REPO/build"; ln -s "$T/elsewhere" "$REPO/build/go-cache"; }
(cd "$REPO" && env "${COMMON[@]}" PATH="$FAKE/pnpm-dir:$FAKE:$HERE/bin:/usr/bin:/bin" /bin/bash "$HERE/bin/agent-codex" CACHE-SYM --go prompt >"$T/sym.out" 2>&1); sym=$?
ok "symlink cache refused" "$sym" 2
mkdir -p "$REPO/service"
printf '#!/usr/bin/env bash\nprintf warm-go >>"%s"\n' "$T/warm.log" >"$FAKE/go-dir/go"
chmod +x "$FAKE/go-dir/go"
(cd "$REPO" && env "${COMMON[@]}" /bin/bash "$HERE/bin/agent-kit" warm go service >"$T/warm.out" 2>&1); warm=$?
ok "warm go succeeds" "$warm" 0
ok "warm go directory" "$(cat "$T/warm.log")" warm-go
(cd "$REPO" && touch service/pnpm-lock.yaml service/pnpm-workspace.yaml service/.npmrc)
(cd "$REPO" && env "${COMMON[@]}" /bin/bash "$HERE/bin/agent-kit" warm pnpm service >"$T/warm-pnpm.out" 2>&1); warm_pnpm=$?
pnpm_tmp=$(cat "$PNPM_CWD_LOG")
ok "warm pnpm succeeds" "$warm_pnpm" 0
ok "warm pnpm fetch" "$(cat "$PNPM_WARM_LOG")" pnpm-fetch
ok "warm pnpm does not touch repo" "$([[ ! -e "$REPO/service/warm-touch" ]] && echo yes || echo no)" yes
ok "warm pnpm temp removed" "$([[ ! -d "$pnpm_tmp" ]] && echo yes || echo no)" yes
(cd "$REPO" && env "${COMMON[@]}" PNPM_EXIT=3 /bin/bash "$HERE/bin/agent-kit" warm pnpm service >/dev/null 2>&1); warm_pnpm_fail=$?
ok "warm pnpm propagates status" "$warm_pnpm_fail" 3
pnpm_tmp=$(cat "$PNPM_CWD_LOG")
ok "failed warm pnpm temp removed" "$([[ ! -d "$pnpm_tmp" ]] && echo yes || echo no)" yes
rm -f "$REPO/service/pnpm-lock.yaml"
(cd "$REPO" && env "${COMMON[@]}" /bin/bash "$HERE/bin/agent-kit" warm pnpm service >/dev/null 2>&1); ok "warm pnpm missing lockfile" "$?" 2
touch "$REPO/service/pnpm-lock.yaml"
printf 'name: fake\n' >"$REPO/service/pubspec.yaml"
printf 'dependency_overrides:\n  local:\n    path: ../shared\n' >"$REPO/service/pubspec_overrides.yaml"
touch "$REPO/service/pubspec.lock"
: >"$FLUTTER_WARM_LOG"
(cd "$REPO" && env "${COMMON[@]}" /bin/bash "$HERE/bin/agent-kit" warm flutter service >"$T/warm-flutter.out" 2>&1); warm_flutter=$?
flutter_version_log=$(sed -n '1p' "$FLUTTER_WARM_LOG")
flutter_pub_log=$(sed -n '2p' "$FLUTTER_WARM_LOG")
flutter_tmp=$(printf '%s' "$flutter_pub_log" | cut -d'|' -f2)
ok "warm flutter succeeds" "$warm_flutter" 0
ok "warm flutter runs version first" "$([[ "$flutter_version_log" == --version\|* ]] && echo yes || echo no)" yes
ok "warm flutter gets locked packages" "$([[ "$flutter_pub_log" == 'pub get --enforce-lockfile|'* ]] && echo yes || echo no)" yes
ok "warm flutter private pub cache" "$(printf '%s' "$flutter_pub_log" | cut -d'|' -f3)" "$REPO/build/pub-cache"
ok "warm flutter private config home" "$(printf '%s' "$flutter_pub_log" | cut -d'|' -f4)" "$REPO/build/flutter-home"
ok "warm flutter uses private SDK" "$(printf '%s' "$flutter_pub_log" | cut -d'|' -f5)" "$REPO/build/flutter-sdk/3.27.0/bin/flutter"
ok "warm flutter warns for overrides parent path" "$(grep -c '\.\./ path dependency' "$T/warm-flutter.out")" 1
ok "warm flutter does not touch repo" "$([[ ! -e "$REPO/service/warm-touch" ]] && echo yes || echo no)" yes
ok "warm flutter temp removed" "$([[ ! -d "$flutter_tmp" ]] && echo yes || echo no)" yes
: >"$FLUTTER_WARM_LOG"
(cd "$REPO" && env "${COMMON[@]}" FLUTTER_EXIT=4 /bin/bash "$HERE/bin/agent-kit" warm flutter service >/dev/null 2>&1); warm_flutter_fail=$?
ok "warm flutter propagates status" "$warm_flutter_fail" 4
flutter_tmp=$(sed -n '2p' "$FLUTTER_WARM_LOG" | cut -d'|' -f2)
ok "failed warm flutter temp removed" "$([[ ! -d "$flutter_tmp" ]] && echo yes || echo no)" yes
rm -f "$REPO/service/pubspec.lock"
(cd "$REPO" && env "${COMMON[@]}" /bin/bash "$HERE/bin/agent-kit" warm flutter service >/dev/null 2>&1); ok "warm flutter missing lockfile" "$?" 2
touch "$REPO/service/pubspec.lock"
rm -f "$REPO/service/pubspec.yaml"
(cd "$REPO" && env "${COMMON[@]}" /bin/bash "$HERE/bin/agent-kit" warm flutter service >/dev/null 2>&1); ok "warm flutter missing pubspec" "$?" 2
printf 'name: fake\n' >"$REPO/service/pubspec.yaml"
printf '{"name":"fake"}\n' >"$REPO/service/package.json"
printf '{"lockfileVersion":3}\n' >"$REPO/service/package-lock.json"
touch "$REPO/service/.npmrc"
: >"$NPM_WARM_LOG"
(cd "$REPO" && env "${COMMON[@]}" /bin/bash "$HERE/bin/agent-kit" warm npm service >/dev/null 2>&1); warm_npm=$?
npm_warm_line=$(tail -1 "$NPM_WARM_LOG"); npm_tmp=$(printf '%s' "$npm_warm_line" | cut -d'|' -f2)
ok "warm npm succeeds" "$warm_npm" 0
ok "warm npm ci flags" "$([[ "$npm_warm_line" == 'ci --ignore-scripts --no-audit --no-fund|'* ]] && echo yes || echo no)" yes
ok "warm npm private cache" "$(printf '%s' "$npm_warm_line" | cut -d'|' -f3)" "$REPO/build/npm-cache"
ok "warm npm copies manifests" "$(printf '%s' "$npm_warm_line" | cut -d'|' -f4)" ".npmrc package-lock.json package.json "
ok "warm npm does not touch repo" "$([[ ! -e "$REPO/service/warm-touch" ]] && echo yes || echo no)" yes
ok "warm npm temp removed" "$([[ ! -d "$npm_tmp" ]] && echo yes || echo no)" yes
: >"$NPM_WARM_LOG"
(cd "$REPO" && env "${COMMON[@]}" NPM_EXIT=5 /bin/bash "$HERE/bin/agent-kit" warm npm service >/dev/null 2>&1); warm_npm_fail=$?
ok "warm npm propagates status" "$warm_npm_fail" 5
npm_tmp=$(tail -1 "$NPM_WARM_LOG" | cut -d'|' -f2)
ok "failed warm npm temp removed" "$([[ ! -d "$npm_tmp" ]] && echo yes || echo no)" yes
rm -f "$REPO/service/package-lock.json"; printf '{"lockfileVersion":3}\n' >"$REPO/service/npm-shrinkwrap.json"; : >"$NPM_WARM_LOG"
(cd "$REPO" && env "${COMMON[@]}" /bin/bash "$HERE/bin/agent-kit" warm npm service >/dev/null 2>&1); warm_shrinkwrap=$?
npm_shrinkwrap_line=$(tail -1 "$NPM_WARM_LOG")
ok "warm npm shrinkwrap succeeds" "$warm_shrinkwrap" 0
ok "warm npm copies shrinkwrap" "$(printf '%s' "$npm_shrinkwrap_line" | cut -d'|' -f4)" ".npmrc npm-shrinkwrap.json package.json "
rm -f "$REPO/service/npm-shrinkwrap.json"
(cd "$REPO" && env "${COMMON[@]}" /bin/bash "$HERE/bin/agent-kit" warm npm service >/dev/null 2>&1); ok "warm npm missing lockfile" "$?" 2
(cd "$REPO" && env "${COMMON[@]}" /bin/bash "$HERE/bin/agent-kit" warm go /tmp >/dev/null 2>&1); ok "warm outside refused" "$?" 2
(cd "$REPO" && env "${COMMON[@]}" /bin/bash "$HERE/bin/agent-kit" warm rust . >/dev/null 2>&1); ok "warm bad tool refused" "$?" 2
printf '[sandbox]\nmise_dir = "."\n' >"$REPO/.agent-kit.toml"
ok "mise dir default" "$(cd "$REPO" && agent-kit config sandbox.mise_dir)" .
printf '[sandbox]\nmise_dir = "/abs"\n' >"$REPO/.agent-kit.toml"
(cd "$REPO" && agent-kit config sandbox.mise_dir >/dev/null 2>&1); ok "absolute mise dir refused" "$?" 2
exit "$FAIL"
