#!/usr/bin/env bash
# Offline cache launcher tests. Usage: bash test/cache.sh
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export PATH="$HERE/bin:$PATH"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
FAIL=0
ok() { if [[ "$2" == "$3" ]]; then echo "ok   $1"; else echo "FAIL $1: got '$2' want '$3'"; FAIL=1; fi; }
REPO="$T/repo"; mkdir -p "$REPO"; (cd "$REPO" && git init -q)
printf '[agents]\nallowed = ["codex"]\n' >"$REPO/.agent-kit.toml"
FAKE="$T/fake"; mkdir -p "$FAKE/go-dir" "$FAKE/pnpm-dir" "$FAKE/home/.local/share/pnpm/store/v10"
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
chmod +x "$FAKE/codex" "$FAKE/go-dir/go" "$FAKE/pnpm-dir/pnpm" "$FAKE/pnpm-dir/node"
export GO_CACHE="$FAKE/go-cache" PNPM_STORE="$FAKE/home/.local/share/pnpm/store/v10"
export PNPM_REPORTED="$PNPM_STORE"
mkdir -p "$GO_CACHE"
export HOME="$FAKE/home" AGENT_RUNS_DIR="$T/runs"
PNPM_WARM_LOG="$T/pnpm-warm.log"; export PNPM_WARM_LOG
PNPM_CWD_LOG="$T/pnpm-cwd.log"; export PNPM_CWD_LOG
COMMON=(PATH="$FAKE/go-dir:$FAKE/pnpm-dir:$FAKE:$HERE/bin:/usr/bin:/bin" HOME="$HOME" AGENT_RUNS_DIR="$AGENT_RUNS_DIR" GO_CACHE="$GO_CACHE" PNPM_STORE="$PNPM_STORE" PNPM_REPORTED="$PNPM_REPORTED")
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
(cd "$REPO" && env "${COMMON[@]}" /bin/bash "$HERE/bin/agent-codex" CACHE-FLUTTER --flutter prompt >/dev/null 2>&1); ok "agent-codex flutter removed" "$?" 2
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
(cd "$REPO" && env "${COMMON[@]}" /bin/bash "$HERE/bin/agent-kit" warm flutter . >/dev/null 2>&1); ok "agent-kit flutter removed" "$?" 2
(cd "$REPO" && env "${COMMON[@]}" /bin/bash "$HERE/bin/agent-kit" warm go /tmp >/dev/null 2>&1); ok "warm outside refused" "$?" 2
(cd "$REPO" && env "${COMMON[@]}" /bin/bash "$HERE/bin/agent-kit" warm rust . >/dev/null 2>&1); ok "warm bad tool refused" "$?" 2
printf '[sandbox]\nmise_dir = "."\n' >"$REPO/.agent-kit.toml"
ok "mise dir default" "$(cd "$REPO" && agent-kit config sandbox.mise_dir)" .
printf '[sandbox]\nmise_dir = "/abs"\n' >"$REPO/.agent-kit.toml"
(cd "$REPO" && agent-kit config sandbox.mise_dir >/dev/null 2>&1); ok "absolute mise dir refused" "$?" 2
exit "$FAIL"
