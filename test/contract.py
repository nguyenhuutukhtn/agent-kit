"""CLI contract snapshots. argv: repo-root artifacts-dir. Env AGENT_CONTRACT_UPDATE=1 rewrites the snapshots."""

import difflib, glob, json, os, re, select, shutil, signal, subprocess, sys, tempfile, time

ROOT, ART = sys.argv[1:3]
SNAP = os.path.join(ROOT, "test", "contract")
UPDATE = os.environ.get("AGENT_CONTRACT_UPDATE") == "1"
# Commands skipped with no arguments: they would stop runs, hit the network or launch a worker.
NO_ARGS_SKIP = {"agent-stop", "agent-quota", "agent-fake"}
# Commands skipped with --help / unknown flag: they treat the argument as an ID and wait or launch.
HELP_SKIP = set()
UNKNOWN_SKIP = {"agent-ask"}
ATTACHED_CMDS = {
    "agent-agy",
    "agent-claude",
    "agent-codex",
    "agent-deepseek",
    "agent-glm",
    "agent-opencode",
    "agent-qwen",
}


def scrub(text, home, temp_dir):
    """Scrub temporary paths, home directory, and line numbers from CLI output.

    Args:
        text: Raw command output text.
        home: Temporary home directory path.
        temp_dir: Temporary directory path to mask.
    """
    for value, tag in ((home, "<HOME>"), (ROOT, "<REPO>"), (temp_dir, "<TMP>")):
        text = text.replace(value, tag)
        text = text.replace(os.path.realpath(value), tag)
    text = re.sub(r"(?:\S*/)?bin/(agent-[\w-]+): line \d+:", r"bin/\1: line N:", text)
    text = re.sub(r"/tmp/[\w.-]+", "<TMP>", text)
    text = re.sub(r"since \d\d:\d\d", "since <HH:MM>", text)
    return text


def _base_env(home):
    """Build the isolated environment used for contract CLI runs."""
    return {
        "PATH": os.path.join(ROOT, "bin") + os.pathsep + os.environ["PATH"],
        "HOME": home,
        "TMPDIR": home,
        "LANG": "C.UTF-8",
        "AGENT_KIT_JAIL": "off",
        "AGENT_NOTIFY": "0",
        "AGENT_RUNS_DIR": os.path.join(home, "runs"),
        "AGENT_KIT_LIB": os.path.join(ROOT, "lib"),
        "AGENT_AGY_ACCOUNTS_DIR": os.path.join(home, "no-agy"),
        "XDG_CONFIG_HOME": os.path.join(home, "xdg"),
    }


def run(cmd, args, home):
    """Run one CLI command outside a repo and return its exit code and scrubbed output.

    Args:
        cmd: Command basename under bin/.
        args: Argument list for the command.
        home: Temporary home directory path.
    """
    env = _base_env(home)
    try:
        r = subprocess.run(
            ["bash", os.path.join(ROOT, "bin", cmd)] + args,
            env=env,
            cwd=home,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=30,
        )
    except subprocess.TimeoutExpired:
        raise SystemExit("FAIL contract: %s %s timed out" % (cmd, " ".join(args)))
    output = scrub(r.stdout + r.stderr, home, home)
    return "exit %d\n%s" % (r.returncode, output)


def _run_agent_run_case(context, label, args, extra_env=None, check_run=None):
    """Run one agent-run contract case inside repo and format its snapshot block."""
    home, repo, base_env = context
    env = dict(base_env)
    if extra_env:
        env.update(extra_env)
    process = subprocess.Popen(
        ["bash", os.path.join(ROOT, "bin", "agent-run")] + args,
        env=env,
        cwd=repo,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE if check_run else subprocess.STDOUT,
        text=True,
    )
    try:
        stdout, stderr = process.communicate(timeout=30)
    except subprocess.TimeoutExpired:
        process.kill()
        process.communicate()
        raise SystemExit("FAIL contract: agent-run %s timed out" % label)
    if check_run and any(line.startswith("agent-run: ") for line in stderr.splitlines()):
        raise SystemExit("FAIL contract: agent-run %s stderr: %s" % (label, stderr))
    output = scrub(stdout, home, home)
    output = re.sub(r"pid \d+,", "pid <PID>,", output)
    output = re.sub(r"\(pid \d+\)", "(pid <PID>)", output)
    lines = ["$ agent-run %s" % label, "exit %d" % process.returncode]
    if output:
        lines.append(output.rstrip("\n"))
    if check_run:
        check_run_id, pid_file = check_run
        worker_pid, worker_ppid = open(pid_file).read().strip().splitlines()
        record = json.load(open(os.path.join(home, "runs", check_run_id + ".run.json")))
        lines.append(
            "run.json pid==worker: %s, runner==agent-run: %s, worker_ppid==runner: %s, pid!=runner: %s, status: %s"
            % (
                record.get("pid") == int(worker_pid),
                record.get("runner") == process.pid,
                int(worker_ppid) == process.pid,
                record.get("pid") != record.get("runner"),
                record.get("status"),
            )
        )
    return "\n".join(lines) + "\n"


def _run_agent_run_term_case(context, label, args):
    """Start agent-run, wait for its launch line, send SIGTERM, and format the exit 143 snapshot."""
    home, repo, base_env = context
    process = subprocess.Popen(
        ["bash", os.path.join(ROOT, "bin", "agent-run")] + args,
        env=base_env,
        cwd=repo,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    lines = ["$ agent-run %s" % label]
    prefix: list[str] = []
    stream = process.stdout
    if stream is None:
        process.kill()
        process.communicate()
        raise SystemExit("FAIL contract: agent-run %s has no output pipe" % label)
    deadline = time.monotonic() + 30
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0 or not select.select([stream.fileno()], [], [], remaining)[0]:
            process.kill()
            process.communicate()
            raise SystemExit("FAIL contract: agent-run %s timed out" % label)
        line = stream.readline()
        if not line:
            break
        prefix.append(line)
        if line.startswith(args[0] + ": pid "):
            break
    process.send_signal(signal.SIGTERM)
    try:
        rest, _ = process.communicate(timeout=30)
    except subprocess.TimeoutExpired:
        process.kill()
        process.communicate()
        raise SystemExit("FAIL contract: agent-run %s timed out" % label)
    output = scrub("".join(prefix) + rest, home, home)
    output = re.sub(r"pid \d+,", "pid <PID>,", output)
    lines.append("exit %d" % process.returncode)
    if output:
        lines.append(output.rstrip("\n"))
    return "\n".join(lines) + "\n"


def _agent_run_repo_cases(home):
    """Run in-repo agent-run cases covering exits 2, 3, 75, 124, 143, usage and pid/runner."""
    repo = os.path.join(home, "agent-run-repo")
    os.makedirs(repo, exist_ok=True)
    subprocess.run(["git", "init", "-q", repo], check=True, capture_output=True, text=True)
    context = (home, repo, _base_env(home))
    exit_pids = os.path.join(home, "exit3.pids")
    cap_pids = os.path.join(home, "cap.pids")
    runs = os.path.join(home, "runs")
    os.makedirs(runs, exist_ok=True)
    live_record = {
        "id": "LIVE",
        "agent": "bash",
        "pid": os.getpid(),
        "runner": os.getpid(),
        "cwd": repo,
        "started": "2026-01-01T00:00:00+0000",
        "log": os.path.join(repo, "build", "logs", "LIVE.log"),
        "status": "running",
    }
    with open(os.path.join(runs, "LIVE.run.json"), "w", encoding="utf-8") as handle:
        json.dump(live_record, handle)
    cases = [
        _run_agent_run_case(context, "(repo) bad flag", ["BAD1", "--zzz-unknown", "--", "true"]),
        _run_agent_run_case(context, "(repo) bad role", ["BAD2", "--role", "boss", "--", "true"]),
        _run_agent_run_case(context, "(repo) no command", ["BAD3", "--"]),
        _run_agent_run_case(context, "(repo) missing option value", ["BAD4", "--model"]),
        _run_agent_run_case(
            context,
            "(repo) exit passthrough",
            ["EXIT3", "--", "bash", "-c", 'printf "%s\\n%s\\n" "$$" "$PPID" > "$1"; exit 3', "_", exit_pids],
            check_run=("EXIT3", exit_pids),
        ),
        _run_agent_run_case(
            context,
            "(repo) time cap 124",
            [
                "CAP",
                "--minutes",
                "1",
                "--",
                "bash",
                "-c",
                'printf "%s\\n%s\\n" "$$" "$PPID" > "$1"; sleep 30',
                "_",
                cap_pids,
            ],
            extra_env={"AGENT_RUN_TEST_CAP_SECONDS": "0", "AGENT_RUN_WATCHDOG_INTERVAL": "0.05"},
            check_run=("CAP", cap_pids),
        ),
        _run_agent_run_case(context, "(repo) live resume 75", ["LIVE", "--append", "--", "true"]),
        _run_agent_run_term_case(context, "(repo) SIGTERM 143", ["TERM", "--", "sleep", "30"]),
    ]
    return cases


def schema(v):
    """Compute a JSON type schema structure for snapshot comparison.

    Args:
        v: Decoded JSON value to summarize by type.
    """
    if isinstance(v, dict):
        return {k: schema(v[k]) for k in sorted(v)}
    if isinstance(v, list):
        kinds = {json.dumps(schema(x), sort_keys=True) for x in v}
        return [json.loads(k) for k in sorted(kinds)]
    return {bool: "bool", int: "int", float: "float", str: "str", type(None): "null"}[type(v)]


def _dead_wait_case(home):
    """Create a dead run record and log for the agent-wait contract case."""
    runs = os.path.join(home, "runs")
    logs = os.path.join(home, "build", "logs")
    os.makedirs(runs, exist_ok=True)
    os.makedirs(logs, exist_ok=True)
    log = os.path.join(logs, "DEAD.log")
    with open(log, "w", encoding="utf-8") as handle:
        handle.write('{"type":"system","subtype":"init","session_id":"contract-session"}\n')
    record = {
        "id": "DEAD",
        "agent": "claude",
        "pid": 999999999,
        "runner": 999999999,
        "cwd": home,
        "started": "2026-01-01T00:00:00+0000",
        "log": log,
        "status": "running",
    }
    with open(os.path.join(runs, "DEAD.run.json"), "w", encoding="utf-8") as handle:
        json.dump(record, handle)


def build(home):
    """Build all CLI and JSON contract snapshots into a relative-path mapping.

    Args:
        home: Temporary home directory path used for isolated runs.
    """
    snaps = {}
    cmds = sorted(os.path.basename(p) for p in glob.glob(os.path.join(ROOT, "bin", "agent-*")))
    for c in cmds:
        parts = []
        for label, args, skip in (
            ("--help", ["--help"], HELP_SKIP),
            ("no arguments", [], NO_ARGS_SKIP),
            ("unknown flag", ["--zzz-unknown"], UNKNOWN_SKIP),
        ):
            parts.append("$ %s %s\n%s" % (c, label, "SKIPPED" if c in skip else run(c, args, home)))
        if c in ATTACHED_CMDS:
            parts.append("$ %s --attached\n%s" % (c, run(c, ["ATTACHED-ID", "--attached"], home)))
        if c == "agent-wait":
            _dead_wait_case(home)
            parts.append("$ agent-wait dead run\n" + run("agent-wait", ["DEAD"], home))
        if c == "agent-run":
            parts.extend(_agent_run_repo_cases(home))
        snaps["cli/%s.txt" % c] = "\n".join(parts)
    for p in sorted(glob.glob(os.path.join(ART, "*.json"))):
        name = os.path.basename(p)
        snaps["json/%s.txt" % name] = json.dumps(schema(json.load(open(p))), indent=1, sort_keys=True) + "\n"
    return snaps


def main():
    """Check or update CLI and JSON contract snapshots."""
    home = tempfile.mkdtemp(prefix="contract-home.")
    try:
        snaps = build(home)
    finally:
        shutil.rmtree(home, ignore_errors=True)
    if UPDATE:
        for sub in ("cli", "json"):
            for old in glob.glob(os.path.join(SNAP, sub, "*.txt")):
                os.remove(old)
        for rel, text in snaps.items():
            path = os.path.join(SNAP, rel)
            os.makedirs(os.path.dirname(path), exist_ok=True)
            open(path, "w").write(text if text.endswith("\n") else text + "\n")
        print("contract snapshots written: %d" % len(snaps))
        return 0
    bad = 0
    have = {os.path.relpath(p, SNAP) for p in glob.glob(os.path.join(SNAP, "*", "*.txt"))}
    for rel in sorted(set(snaps) | have):
        path = os.path.join(SNAP, rel)
        want = open(path).read() if rel in have else None
        got = snaps.get(rel)
        if got is not None and not got.endswith("\n"):
            got += "\n"
        if want != got:
            bad += 1
            print("FAIL contract: %s" % rel)
            a = (want or "<missing snapshot>\n").splitlines(True)
            b = (got or "<command or file gone>\n").splitlines(True)
            sys.stdout.writelines(difflib.unified_diff(a, b, "snapshot", "actual", n=1))
    if bad:
        print("%d contract mismatch(es); regenerate with AGENT_CONTRACT_UPDATE=1 bash test/contract.sh" % bad)
        return 1
    print("contract ok (%d snapshots)" % len(snaps))
    return 0


sys.exit(main())
