#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
export HOME="$T/home" PATH="$HERE/bin:$PATH" AGENT_KIT_DOCTOR_FETCH=0
mkdir -p "$HOME" "$T/repo"
cd "$T/repo"
git init -q
agent-kit init >"$T/out"
grep -qx 'AGENTS.md: block added' "$T/out"
cp AGENTS.md "$T/fresh"
python3 -c 'import os; os.utime("AGENTS.md", (1000000000, 1000000000))'
agent-kit init >"$T/out"
grep -qx 'AGENTS.md: block up to date' "$T/out"
cmp AGENTS.md "$T/fresh"
python3 -c 'import os; assert os.stat("AGENTS.md").st_mtime_ns == 1000000000000000000'
[[ $(grep -c '^<!-- agent-kit -->$' AGENTS.md) == 1 ]]
python3 - "$T" <<'PY'
from pathlib import Path
import sys
p = Path(sys.argv[1]); fresh = (p / 'fresh').read_bytes()
block = fresh[fresh.index(b'<!-- agent-kit -->'):]
prefix, suffix = b'# Title\nintro\n', b'\n## Mine\nkeep me'
old = b'\n'.join(line for line in block.split(b'\n') if not line.startswith(b'- After `agent-ask`,'))
(p / 'expected').write_bytes(prefix + block + suffix)
(p / 'stale').write_bytes(prefix + old + suffix)
PY
cp "$T/stale" AGENTS.md
chmod 640 AGENTS.md
agent-kit init >"$T/out"
grep -qx 'AGENTS.md: block updated' "$T/out"
cmp AGENTS.md "$T/expected"
python3 -c 'import os,stat; assert stat.S_IMODE(os.stat("AGENTS.md").st_mode) == 0o640'
python3 - "$T/stale" <<'PY'
from pathlib import Path
import sys
p = Path(sys.argv[1]); b = p.read_bytes()
b = b.replace(b'<!-- agent-kit -->\n', b'<!-- agent-kit -->  \r\n')
b = b.replace(b'<!-- /agent-kit -->\n', b'<!-- /agent-kit -->\t\r\n')
Path('AGENTS.md').write_bytes(b)
PY
agent-kit init >"$T/out"
grep -qx 'AGENTS.md: block updated' "$T/out"
python3 - "$T" <<'PYCRLF'
from pathlib import Path
import sys
p = Path(sys.argv[1]); b = (p / 'expected').read_bytes()
prefix, block = b.split(b'<!-- agent-kit -->', 1)
block, suffix = block.split(b'<!-- /agent-kit -->\n', 1)
(p / 'expected-crlf').write_bytes(prefix + b'<!-- agent-kit -->' + block.replace(b'\n', b'\r\n') + b'<!-- /agent-kit -->\r\n' + suffix)
PYCRLF
cmp AGENTS.md "$T/expected-crlf"
doctor() {
    local status=0
    agent-kit doctor >"$T/doctor" 2>"$T/doctor-err" || status=$?
    [[ $(grep -c ' AGENTS.md block ' "$T/doctor") == 1 ]]
    grep -Fxq "$1" "$T/doctor"
    DOCTOR_STATUS=$status
}
doctor 'ok AGENTS.md block current'
current_status=$DOCTOR_STATUS
cp "$T/stale" AGENTS.md
doctor 'WARN AGENTS.md block stale — run agent-kit init'
[[ $DOCTOR_STATUS == "$current_status" ]]
rm AGENTS.md
doctor 'WARN AGENTS.md block missing — run agent-kit init'
[[ $DOCTOR_STATUS == "$current_status" ]]
for kind in start double end ends reversed pairs; do
    if [[ $kind == start ]]; then
        printf 'header\n<!-- agent-kit -->\nunfinished\n' > AGENTS.md
    elif [[ $kind == double ]]; then
        printf '<!-- agent-kit -->\n<!-- agent-kit -->\n<!-- /agent-kit -->\n' > AGENTS.md
    elif [[ $kind == end ]]; then
        printf 'header\n<!-- /agent-kit -->\n' > AGENTS.md
    elif [[ $kind == ends ]]; then
        printf '<!-- agent-kit -->\n<!-- /agent-kit -->\n<!-- /agent-kit -->\n' > AGENTS.md
    elif [[ $kind == reversed ]]; then
        printf '<!-- /agent-kit -->\n<!-- agent-kit -->\n' > AGENTS.md
    else
        printf '<!-- agent-kit -->\n<!-- /agent-kit -->\n<!-- agent-kit -->\n<!-- /agent-kit -->\n' > AGENTS.md
    fi
    case $kind in start|double|end) line=2 ;; ends|pairs) line=3 ;; reversed) line=1 ;; esac
    cp AGENTS.md "$T/malformed"
    doctor "WARN AGENTS.md block malformed (line $line) — fix by hand"
    [[ $DOCTOR_STATUS == "$current_status" ]]
    rm -f .gitignore
    agent-kit init >"$T/out" 2>"$T/err"
    cmp AGENTS.md "$T/malformed"
    grep -qx "AGENTS.md: agent-kit block malformed (line $line); fix by hand" "$T/err"
    grep -qxF 'build/logs/' .gitignore
done
printf 'user text without newline' > AGENTS.md
cp AGENTS.md "$T/prefix"
agent-kit init >"$T/out"
grep -qx 'AGENTS.md: block added' "$T/out"
python3 - "$T" <<'PYEXTRA'
from pathlib import Path
import sys
p = Path(sys.argv[1]); fresh = (p / 'fresh').read_bytes()
block = fresh[fresh.index(b'<!-- agent-kit -->'):]
assert Path('AGENTS.md').read_bytes() == (p / 'prefix').read_bytes() + b'\n\n' + block
(p / 'current-crlf').write_bytes((p / 'expected-crlf').read_bytes())
PYEXTRA
cp "$T/current-crlf" AGENTS.md
python3 -c 'import os; os.utime("AGENTS.md", (1000000000, 1000000000))'
agent-kit init >"$T/out"
grep -qx 'AGENTS.md: block up to date' "$T/out"
cmp AGENTS.md "$T/current-crlf"
python3 -c 'import os; assert os.stat("AGENTS.md").st_mtime_ns == 1000000000000000000'
doctor 'ok AGENTS.md block current'
[[ $DOCTOR_STATUS == "$current_status" ]]
rm AGENTS.md
cp "$T/stale" "$T/target"
ln -s "$T/target" AGENTS.md
doctor 'WARN AGENTS.md block stale — run agent-kit init'
agent-kit init >"$T/out" 2>"$T/err"
grep -qx 'AGENTS.md: is a symlink; block not updated' "$T/err"
[[ -L AGENTS.md ]]
cmp "$T/target" "$T/stale"
rm AGENTS.md
mkdir AGENTS.md
agent-kit init >"$T/out" 2>"$T/err"
grep -q '^AGENTS.md: cannot read (.*); left unchanged$' "$T/err"
! grep -q Traceback "$T/err"
doctor 'WARN AGENTS.md block unreadable — Is a directory'
[[ $DOCTOR_STATUS == "$current_status" ]]
rmdir AGENTS.md
if [[ $(id -u) != 0 ]]; then
    cp "$T/stale" AGENTS.md
    chmod 000 AGENTS.md
    agent-kit init >"$T/out" 2>"$T/err"
    grep -q '^AGENTS.md: cannot read (.*); left unchanged$' "$T/err"
    ! grep -q Traceback "$T/err"
    doctor 'WARN AGENTS.md block unreadable — Permission denied'
    [[ $DOCTOR_STATUS == "$current_status" ]]
    chmod 600 AGENTS.md
    cmp AGENTS.md "$T/stale"
fi
mkdir "$T/probe-bin"
REAL_PYTHON=$(command -v python3)
export REAL_PYTHON
cat >"$T/probe-bin/python3" <<'PYWRAPPER'
#!/usr/bin/env bash
if [[ ${1:-} == - && ${2:-} == */AGENTS.md && ${3:-} == check ]]; then
    if [[ ${PROBE_RESULT:-} == fail ]]; then exit 1; fi
    printf '%s\n' unexpected
    exit 0
fi
exec "$REAL_PYTHON" "$@"
PYWRAPPER
chmod +x "$T/probe-bin/python3"
for result in fail unexpected; do
    status=0
    PATH="$HERE/bin:$T/probe-bin:$PATH" PROBE_RESULT=$result AGENT_KIT_PYTHON="$T/probe-bin/python3" agent-kit doctor >"$T/doctor" 2>"$T/doctor-err" || status=$?
    [[ $status == "$current_status" ]]
    [[ $(grep -c ' AGENTS.md block ' "$T/doctor") == 1 ]]
    grep -Fxq 'WARN AGENTS.md block unknown probe result' "$T/doctor"
    grep -q ' mode ' "$T/doctor"
done
echo 'init block tests passed'  
