#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
set -eu
HERE=$(cd "$(dirname "$0")/.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/detach-test.XXXXXX")
trap 'rm -rf "$T"' EXIT
export ROOT="$HERE" T
python3 - <<'PY'
import json
import os
import pathlib
import re
import signal
import subprocess
import time

root = pathlib.Path(os.environ["ROOT"])
tmp = pathlib.Path(os.environ["T"])
repo = tmp / "repo"
home = tmp / "home"
fake = tmp / "fake"
runs = tmp / "runs"
for path in (repo, home, fake, runs, repo / "docs" / "tasks"):
    path.mkdir(parents=True, exist_ok=True)
subprocess.run(["git", "init", "-q", "-b", "main", str(repo)], check=True)
(repo / ".agent-kit.toml").write_text(
    '[repo]\nbase_branch = "main"\nforge = "github"\n'
    '[pm]\npm_dir = "docs"\nbriefs_dir = "docs/tasks"\nattribution = "none"\n'
    '[agents]\nallowed = ["claude", "codex", "qwen", "deepseek", "glm", "opencode", "agy"]\n'
)
(repo / "docs" / "token_log.md").write_text(
    "| Date | Task | Agent/model (effort) | Quota delta | Notes |\n| --- | --- | --- | --- | --- |\n"
)

def script(name, body):
    path = fake / name
    path.write_text("#!/usr/bin/env bash\n" + body)
    path.chmod(0o755)

script("qwen", '''
if [[ -n ${FAKE_WORKER_SLEEP:-} ]]; then sleep "$FAKE_WORKER_SLEEP"; fi
printf '%s\\n' "${FAKE_WORKER_STDOUT:-fake worker stdout}"
printf '%s\\n' "${FAKE_WORKER_STDERR:-fake worker stderr}" >&2
exit "${FAKE_WORKER_EXIT:-0}"
''')
script("claude", '''
if [[ ${1:-} == --version ]]; then echo fake-claude; exit 0; fi
if [[ -n ${FAKE_WORKER_SLEEP:-} ]]; then sleep "$FAKE_WORKER_SLEEP"; fi
printf '%s\\n' '{"type":"system","subtype":"init","session_id":"sess-fake-claude"}'
printf '%s\\n' '{"type":"result","subtype":"success","is_error":false,"result":"fake claude result","num_turns":1,"usage":{"input_tokens":1,"output_tokens":1},"session_id":"sess-fake-claude"}'
exit "${FAKE_WORKER_EXIT:-0}"
''')
script("codex", '''
out=""; prev=""
for arg in "$@"; do
    if [[ $prev == -o ]]; then out=$arg; fi
    prev=$arg
done
if [[ -n ${FAKE_WORKER_SLEEP:-} ]]; then sleep "$FAKE_WORKER_SLEEP"; fi
printf '%s\\n' '{"type":"thread.started","thread_id":"thread-fake"}'
if [[ -n $out ]]; then printf 'fake codex result\\n' > "$out"; fi
exit "${FAKE_WORKER_EXIT:-0}"
''')

base_env = dict(os.environ)
base_env.update({
    "HOME": str(home),
    "AGENT_RUNS_DIR": str(runs),
    "AGENT_KIT_JAIL": "off",
    "AGENT_NOTIFY": "0",
    "AGENT_NOTIFY_CHILD_TIMEOUT": "0.2",
    "AGENT_KIT_NO_ADDENDUM": "1",
    "AGENT_AGY_NO_MODEL_CHECK": "1",
    "AGENT_RUN_WATCHDOG_INTERVAL": "0.05",
    "AGENT_RUN_NETWATCH_INTERVAL": "0.02",
    "PATH": "%s:%s:%s" % (fake, root / "bin", os.environ.get("PATH", "/usr/bin:/bin")),
    "LANG": os.environ.get("LANG", "C.UTF-8"),
})
base_env.pop("AGENT_RUN_ATTACHED", None)
base_env.pop("AGENT_KIT_WORKER_DETACHED", None)

def alive(pid):
    if not isinstance(pid, int) or pid <= 1:
        return False
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return False
    stat_path = pathlib.Path("/proc") / str(pid) / "stat"
    try:
        fields = stat_path.read_text().rsplit(")", 1)[1].split()
    except OSError:
        return True
    return fields[0] != "Z"

def wait_until(check, timeout, message):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            value = check()
        except (OSError, ValueError):
            value = None
        if value:
            return value
        time.sleep(0.05)
    raise AssertionError(message)

def record(ident):
    path = runs / (ident + ".run.json")
    try:
        return json.loads(path.read_text())
    except (OSError, ValueError):
        return None

def command(launcher, ident, args):
    return ["/bin/bash", str(root / "bin" / launcher), ident, *args]

def env_with(**extra):
    env = dict(base_env)
    env.update({key: str(value) for key, value in extra.items()})
    return env

def survive_hup(launcher, ident, expect_out):
    env = env_with(FAKE_WORKER_SLEEP="5")
    proc = subprocess.Popen(command(launcher, ident, ["detached prompt"]), cwd=repo, env=env,
                            start_new_session=True, stdin=subprocess.DEVNULL,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        wait_until(lambda: (rec := record(ident)) and rec.get("status") == "running"
                   and alive(rec.get("pid")) and rec, 10, launcher + " did not start")
        os.killpg(proc.pid, signal.SIGHUP)
        try:
            os.killpg(proc.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        proc.wait(timeout=5)
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=5)
    def done():
        rec = record(ident)
        if not rec or rec.get("status") != "exit 0":
            return None
        if expect_out and not (repo / "build" / "logs" / (ident + ".out")).exists():
            return None
        return rec
    rec = wait_until(done, 15, launcher + " did not finish after the launcher was killed")
    assert rec.get("attached") is False, rec
    print("ok detach survives hup")

for launcher, ident, expect_out in (("agent-claude", "HUP-CLAUDE", True),
                                    ("agent-codex", "HUP-CODEX", True),
                                    ("agent-qwen", "HUP-QWEN", False)):
    survive_hup(launcher, ident, expect_out)

def attached_dies():
    env = env_with(FAKE_WORKER_SLEEP="5")
    ident = "ATT-DIES"
    proc = subprocess.Popen(command("agent-claude", ident, ["--attached", "attached prompt"]), cwd=repo,
                            env=env, start_new_session=True, stdin=subprocess.DEVNULL,
                            stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        rec = wait_until(lambda: (r := record(ident)) and r.get("status") == "running"
                         and alive(r.get("pid")) and r, 10, "attached launcher did not start")
        os.killpg(proc.pid, signal.SIGHUP)
        try:
            os.killpg(proc.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        proc.wait(timeout=5)
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=5)
    wait_until(lambda: not alive(rec.get("pid")), 5, "attached worker survived the launcher signals")
    assert rec.get("attached") is True, rec
    wait = subprocess.run([str(root / "bin" / "agent-wait"), ident], cwd=repo, env=base_env,
                          capture_output=True, text=True, timeout=15)
    assert wait.returncode == 1, (wait.returncode, wait.stdout, wait.stderr)
    assert wait.stdout.startswith(ident + " dead (no result, log idle since "), wait.stdout
    print("ok detach attached dies")

attached_dies()

def caller_contract():
    ident = "CALL-PASS"
    extra = {"FAKE_WORKER_EXIT": "7", "FAKE_WORKER_STDOUT": "out-marker", "FAKE_WORKER_STDERR": "err-marker"}
    attached = subprocess.run(command("agent-qwen", ident, ["--attached", "prompt"]), cwd=repo,
                              env=env_with(**extra), capture_output=True, text=True, timeout=20)
    log_attached = (repo / "build" / "logs" / (ident + ".log")).read_text()
    for path in list((repo / "build" / "logs").glob(ident + ".*")) + list(runs.glob(ident + "*.json")):
        path.unlink()
    detached = subprocess.run(command("agent-qwen", ident, ["prompt"]), cwd=repo,
                              env=env_with(**extra), capture_output=True, text=True, timeout=20)
    log_detached = (repo / "build" / "logs" / (ident + ".log")).read_text()
    assert attached.returncode == detached.returncode == 7, (attached.returncode, detached.returncode)
    assert log_detached == log_attached and "out-marker" in log_detached and "err-marker" in log_detached
    normalize = lambda value: re.sub(r"pid \d+", "pid <PID>", value)
    assert normalize(detached.stdout) == normalize(attached.stdout), (detached.stdout, attached.stdout)
    assert record(ident).get("attached") is False

    env_att = subprocess.run(command("agent-qwen", "CALL-ENV", ["prompt"]), cwd=repo,
                             env=env_with(AGENT_RUN_ATTACHED="1", FAKE_WORKER_EXIT="0"),
                             capture_output=True, text=True, timeout=20)
    assert env_att.returncode == 0 and record("CALL-ENV").get("attached") is True

    cap = subprocess.run(command("agent-qwen", "CALL-CAP", ["--minutes", "1", "prompt"]), cwd=repo,
                         env=env_with(FAKE_WORKER_SLEEP="30", AGENT_RUN_TEST_CAP_SECONDS="0"),
                         capture_output=True, text=True, timeout=20)
    assert cap.returncode == 124, (cap.returncode, cap.stdout, cap.stderr)

    proc = subprocess.Popen(command("agent-qwen", "CALL-STOP", ["prompt"]), cwd=repo,
                            env=env_with(FAKE_WORKER_SLEEP="30"), start_new_session=True,
                            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                            text=True)
    try:
        wait_until(lambda: (rec := record("CALL-STOP")) and rec.get("status") == "running"
                   and alive(rec.get("pid")) and rec, 10, "stop fixture did not start")
        stop = subprocess.run([str(root / "bin" / "agent-stop"), "CALL-STOP"], cwd=repo, env=base_env,
                              capture_output=True, text=True, timeout=10)
        assert stop.returncode == 0 and "stopped" in stop.stdout, (stop.returncode, stop.stdout, stop.stderr)
        out, err = proc.communicate(timeout=20)
        assert proc.returncode == 143, (proc.returncode, out, err)
    finally:
        if proc.poll() is None:
            proc.kill()
            proc.wait(timeout=5)
    wait_until(lambda: (rec := record("CALL-STOP")) and rec.get("status") == "exit 143", 5,
               "agent-stop did not leave exit 143")
    print("ok detach caller contract")

caller_contract()
PY
