#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
# agent-codex passes sandbox_workspace_write.network_access=true only for modes in sandbox.loopback_modes.
export AGENT_KIT_JAIL=off
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
export HOME="$T/home" AGENT_RUNS_DIR="$T/runs" AGENT_KIT_NO_ADDENDUM=1 TEST_CAPTURE="$T/args"
mkdir -p "$HOME" "$AGENT_RUNS_DIR" "$T/bin" "$T/repo"
cat > "$T/bin/agent-run" <<'STUB'
#!/usr/bin/env bash
mkdir -p build/logs; touch "build/logs/$1.log"
printf '%s\n' "$@" > "$TEST_CAPTURE"
STUB
chmod +x "$T/bin/agent-run"
export PATH="$T/bin:$HERE/bin:$PATH"
cd "$T/repo" && git init -q . && git -c user.email=t@t -c user.name=t commit -q --allow-empty -m init || exit 1
fail() { echo "FAIL: $*" >&2; exit 1; }
FLAG=sandbox_workspace_write.network_access=true
config() { printf '[sandbox]\n%s\n' "$1" > .agent-kit.toml; }
run() { rm -f "$TEST_CAPTURE"; agent-codex "$@" > /dev/null 2> "$T/err"; }

rm -f .agent-kit.toml
run A1 --go prompt || fail "default --go run: $(cat "$T/err")"
! grep -qx -- "$FLAG" "$TEST_CAPTURE" || fail 'default config: --go must not get network_access'
run A2 --pnpm prompt || fail 'default --pnpm run'
! grep -qx -- "$FLAG" "$TEST_CAPTURE" || fail 'default config: --pnpm must not get the setting'
run A3 --sandbox read-only prompt || fail 'default plain run'
! grep -qx -- "$FLAG" "$TEST_CAPTURE" || fail 'plain run must not get the setting'
config 'loopback_modes = ["go"]'
run B1 --go prompt || fail 'opted-in go run'
grep -qx -- "$FLAG" "$TEST_CAPTURE" || fail 'opted-in --go has no network_access setting'
config 'loopback_modes = []'
run B2 --go prompt || fail 'empty list run'
! grep -qx -- "$FLAG" "$TEST_CAPTURE" || fail 'empty loopback_modes must disable the setting'
config 'loopback_modes = ["pnpm", "gradle"]'
run C1 --go prompt || fail 'workspace config run (go)'
! grep -qx -- "$FLAG" "$TEST_CAPTURE" || fail 'mode not listed got the setting'
run C2 --pnpm prompt || fail 'workspace config run (pnpm)'
grep -qx -- "$FLAG" "$TEST_CAPTURE" || fail 'workspace config value did not reach the run'
# Workspace mode: non-git root with [workspace] repos reads the same key.
mkdir -p "$T/ws/apps/a" && git -C "$T/ws/apps/a" init -q .
printf '[workspace]\nrepos = ["apps/*"]\n[sandbox]\nloopback_modes = ["pnpm"]\n' > "$T/ws/.agent-kit.toml"
cd "$T/ws" || exit 1
run W1 --pnpm prompt || fail "workspace pnpm run: $(cat "$T/err")"
grep -qx -- "$FLAG" "$TEST_CAPTURE" || fail 'workspace-mode loopback_modes did not reach the run'
run W2 --go prompt || fail 'workspace go run'
! grep -qx -- "$FLAG" "$TEST_CAPTURE" || fail 'workspace mode: unlisted go got the setting'
cd "$T/repo" || exit 1
config 'loopback_modes = ["rust"]'
run D1 --go prompt; status=$?
[[ $status != 0 && ! -e "$TEST_CAPTURE" ]] || fail 'unknown mode must fail the run'
grep -q 'sandbox.loopback_modes: unknown mode' "$T/err" || fail "unknown mode message: $(cat "$T/err")"
# Consumer regression outside Owns: bin/agent-kit reads the repo .agent-kit.toml value for callers.
config 'loopback_modes = ["go", "pnpm"]'
modes=$(agent-kit config sandbox.loopback_modes 2> "$T/err") || fail "agent-kit config loopback modes: $(cat "$T/err")"
[[ "$modes" == $'go\npnpm' ]] || fail "agent-kit config loopback modes output: $modes"
config 'loopback_modes = ["bun"]'
agent-kit config sandbox.loopback_modes > "$T/out" 2> "$T/err"; config_status=$?
[[ $config_status == 2 ]] || fail "agent-kit config unknown mode exit: $config_status"
grep -q 'sandbox.loopback_modes: unknown mode' "$T/err" || fail "agent-kit config unknown mode message: $(cat "$T/err")"
echo OK
