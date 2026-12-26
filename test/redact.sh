#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
set -eu
cd "$(dirname "$0")/.."
check() {
    local input="$1" secret="$2" expected="$3" out
    out=$(printf '%s' "$input" | python3 lib/redact.py)
    case "$out" in *"$secret"*) echo "secret leaked: $input" >&2; exit 1;; esac
    case "$out" in *"$expected"*) ;; *) echo "missing mask: $out" >&2; exit 1;; esac
}
for flag in -d --data --data-raw --data-binary --data-urlencode -F --form; do check "curl $flag 'secret-value'" secret-value "$flag ***"; done
check 'curl -F name=SECRETV' SECRETV '-F ***'
check 'curl --form-string name=SECRETV' SECRETV '--form-string ***'
check "curl -d SECRETV -H 'Accept: x'" SECRETV "-d *** -H 'Accept: x'"
check 'curl -d SECRETV' SECRETV '-d ***'
for flag in -u --user --password --token --pass; do check "curl $flag user:secret-value" secret-value "$flag ***"; done
check 'https://user:secret-value@host' secret-value 'https://user:***@host'
for header in Authorization Proxy-Authorization Cookie X-Token X-Secret X-Key X-Auth; do check "curl -H '$header: secret-value'" secret-value "$header: ***"; done
check 'Bearer secret-value' secret-value 'Bearer ***'
check 'Basic secret-value' secret-value 'Basic ***'
for key in pass password passwd pwd secret token api_key access-key client_secret auth PGPASSWORD; do check "$key=secret-value" secret-value "$key=***"; done
check 'export TOKEN=secret-value cmd' secret-value 'TOKEN=***'
check 'PGPASSWORD=secret-value cmd' secret-value 'PGPASSWORD=***'
check '--data=secret-value' secret-value '--data=***'
check 'password: secret-value' secret-value 'password: ***'
check '{"password": "secret-value"}' secret-value '"password": "***"'
check '?password=secret-value&token=other-value' secret-value 'password=***'
for input in 'sed -n 1p README.md' 'git diff --stat' 'pnpm -C web test'; do
    out=$(printf '%s' "$input" | python3 lib/redact.py)
    if [[ "$out" != "$input" ]]; then
        printf 'non-secret changed: input=%s output=%s\n' "$input" "$out" >&2
        exit 1
    fi
done
[[ -z "$(printf '' | python3 lib/redact.py)" ]]
[[ "$(python3 -c 'print("x" * 201, end="")' | python3 lib/redact.py)" == "$(python3 -c 'print("x" * 200 + "…", end="")')" ]]
echo 'redact tests passed'
