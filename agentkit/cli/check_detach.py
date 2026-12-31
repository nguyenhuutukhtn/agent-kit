"""Detached, tracked full checks: `agent-task check <ID> --detach [--pr]` and the wait side of `agent-chain --wait`.

Record: <runs>/checks/<ID>.json {id, repo, state running|pass|fail|died, pid, started, finished, log, pr_url}.
Subcommands: start | run (internal runner) | show | wait.
Wait exit codes: 0 pass, 8 check failed, 9 check died, 3 timeout; chain exit codes pass through unchanged.
"""

from __future__ import annotations

import datetime
import importlib
import json
import os
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass
from typing import Any, Protocol, cast

from agentkit.gate import core as gate_core
from agentkit.shared import chain_state, procs, records

Record = dict[str, Any]

CHECK_EXIT = {"pass": 0, "fail": 8, "died": 9}


class _SafeFile(Protocol):
    def logs_fd(self, root: str) -> int: ...
    def open_file(self, directory: int, name: str, flags: int, mode: int = 0o600) -> int: ...


def directory() -> str:
    return os.path.join(os.environ.get("AGENT_RUNS_DIR") or os.path.expanduser("~/.agent-runs"), "checks")


def _now() -> str:
    return datetime.datetime.now(datetime.UTC).isoformat()


def _alive(pid: Any) -> bool:
    try:
        number = int(pid)
    except (TypeError, ValueError):
        return True
    return procs.is_alive(number)


def repo_key(path: str = ".") -> str:
    try:
        out = subprocess.check_output(
            ["git", "-C", path, "rev-parse", "--path-format=absolute", "--git-common-dir"],
            stderr=subprocess.DEVNULL,
            text=True,
        ).strip()
    except (OSError, subprocess.CalledProcessError):
        out = os.path.abspath(path)
    return os.path.realpath(out)


def _path(ident: str) -> str:
    return os.path.join(directory(), ident + ".json")


def write(rec: Record) -> None:
    """Atomically write a check record preserving keys, order, types and unknown extras."""
    model = rec if isinstance(rec, records.CheckRecord) else records.CheckRecord.from_data(rec)
    data = model.dump()
    os.makedirs(directory(), exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=directory(), prefix=".tmp-")
    with os.fdopen(fd, "w") as f:
        json.dump(data, f)
    os.replace(tmp, _path(data["id"]))


def read(ident: str) -> Record | None:
    """Record with a running state whose pid is gone reported (and stored) as died."""
    try:
        with open(_path(ident)) as f:
            parsed = records.CheckRecord.parse(f.read())
    except (OSError, ValueError):
        return None
    if parsed is None:
        return None
    rec = parsed.dump()
    if rec.get("id") != ident:
        return None
    if rec.get("state") == "running" and not _alive(rec.get("pid")):
        rec.update(state="died", finished=_now())
        write(rec)
    return rec


def repo_checks(repo: str | None = None) -> list[Record]:
    repo = repo or repo_key()
    try:
        names = sorted(os.listdir(directory()))
    except FileNotFoundError:
        return []
    recs = [read(n[:-5]) for n in names if n.endswith(".json") and not n.startswith(".")]
    return [r for r in recs if r and r.get("repo") == repo]


def start(ident: str, log: str, check_cmd: list[str], pr_cmd: list[str] | None) -> int:
    """Spawn the runner in its own session; return once the record says running."""
    cmd = [
        sys.executable,
        "-m",
        "agentkit.cli.check_detach",
        "run",
        ident,
        log,
        repo_key(),
        json.dumps(check_cmd),
        json.dumps(pr_cmd),
    ]
    root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    env = dict(os.environ, PYTHONPATH=os.pathsep.join(filter(None, [root, os.environ.get("PYTHONPATH")])))
    with open(os.devnull, "r+b") as null:
        proc = subprocess.Popen(cmd, stdin=null, stdout=null, stderr=null, start_new_session=True, env=env)
    for _ in range(100):
        rec = read(ident)
        if rec and rec.get("pid") == proc.pid:
            break
        time.sleep(0.05)
    print(f"{ident} check running (pid {proc.pid}), log {log}; wait with: agent-chain --wait --all --new")
    return 0


def run(ident: str, log: str, repo: str, check_cmd: list[str], pr_cmd: list[str] | None) -> int:
    """Runner (own session): check, then the PR command only after pass; the record holds the outcome."""
    rec: Record = dict(
        id=ident, repo=repo, state="running", pid=os.getpid(), started=_now(), finished=None, log=log, pr_url=None
    )
    write(rec)
    rc = 1
    lib = os.path.join(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))), "lib")
    sys.path.insert(0, os.environ.get("AGENT_KIT_LIB") or lib)
    # build/logs writes go through safefile (no symlink/hardlink following)
    safefile = cast(_SafeFile, importlib.import_module("safefile"))

    logs = safefile.logs_fd(os.path.dirname(os.path.dirname(os.path.dirname(log))))
    try:
        out = os.fdopen(safefile.open_file(logs, os.path.basename(log), os.O_WRONLY | os.O_CREAT | os.O_APPEND), "ab")
    finally:
        os.close(logs)
    with out:
        rc = subprocess.call(check_cmd, stdin=subprocess.DEVNULL, stdout=out, stderr=out)
        if rc == 0 and pr_cmd:
            proc = subprocess.run(pr_cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=out, text=True)
            out.write(proc.stdout.encode())
            lines = proc.stdout.split()
            rec["pr_url"] = lines[-1] if proc.returncode == 0 and lines else None
            rc = proc.returncode
    rec.update(state="pass" if rc == 0 else "fail", finished=_now())
    write(rec)
    return 0


def describe(rec: Record) -> str:
    text = f"{rec['id']} check {rec['state']}\nlog: {rec.get('log')}"
    return text + ("\npr: " + rec["pr_url"] if rec.get("pr_url") else "")


def _flag(args: list[str], name: str) -> str | None:
    """Remove `name <value>` from args; return the value or None."""
    if name not in args:
        return None
    i = args.index(name)
    value = args[i + 1] if i + 1 < len(args) else None
    del args[i : i + 2]
    return value


def _iso(ts: float) -> datetime.datetime:
    return datetime.datetime.fromtimestamp(ts, datetime.UTC)


def _when(text: Any) -> datetime.datetime | None:
    try:
        return datetime.datetime.fromisoformat(text)
    except (TypeError, ValueError):
        return None


def _fresh(rec: Record, recent: datetime.datetime) -> bool:
    return rec["state"] == "running" or (_when(rec.get("finished")) or _iso(0)) >= recent


def _chain_path(ident: str) -> str:
    return os.path.join(os.path.dirname(directory()), "chains", ident + ".json")


def _chain_state(ident: str) -> str | None:
    """Return one chain's effective state from pipeline or legacy registry, or None."""
    try:
        with open(_chain_path(ident)) as f:
            parsed = records.ChainRecord.parse(f.read())
    except (OSError, ValueError):
        return None
    if parsed is None:
        return None
    state = parsed.data.get("state")
    legacy = state if isinstance(state, str) else None
    return chain_state.effective_state(ident, os.path.dirname(_chain_path(ident)), legacy)


def _to_chain(ident: str, known: dict[str, Record], recent: datetime.datetime) -> bool:
    # a chain record keeps its ID unless it is not running while the ID's check is running or fresh
    return ident not in known or (
        os.path.exists(_chain_path(ident)) and (_chain_state(ident) == "running" or not _fresh(known[ident], recent))
    )


def _wait_minutes(args: list[str]) -> str:
    if "--minutes" in args:
        index = args.index("--minutes")
        if index + 1 < len(args):
            return args[index + 1]
        return ""
    return "240"


def _bad_wait_args(args: list[str]) -> bool:
    if args.count("--minutes") > 1:
        return True
    for i, arg in enumerate(args):
        if arg == "--minutes":
            if i + 1 >= len(args) or not args[i + 1].isdigit() or int(args[i + 1]) < 1:
                return True
        elif arg in ("--all", "--new"):
            continue
        elif arg.startswith("-"):
            return True
    return False


def _watched(every: bool, ids: list[str], known: dict[str, Record], recent: datetime.datetime) -> set[str]:
    if every:
        return {i for i, r in known.items() if _fresh(r, recent)}
    # a running chain and a live check of one ID are both watched
    return {i for i in ids if i in known and (not _to_chain(i, known, recent) or _fresh(known[i], recent))}


def _chain_args(
    args: list[str], ids: list[str], minutes: str, known: dict[str, Record], recent: datetime.datetime
) -> list[str] | None:
    every = "--all" in args
    gate_ids = {str(r.get("id")) for r in gate_core.all_records()}

    def wanted(ident: str) -> bool:
        if ident not in known and ident in gate_ids and not os.path.exists(_chain_path(ident)):
            return False
        return _to_chain(ident, known, recent)

    if not every and not any(wanted(i) for i in ids):
        return None
    return [a for a in args if a == minutes or a.startswith("--") or every or wanted(a)]


def _add_new_checks(watched: set[str], began: float) -> None:
    for r in repo_checks():
        if r["id"] not in watched and (r["state"] == "running" or (_when(r.get("started")) or _iso(0)) >= _iso(began)):
            watched.add(r["id"])


def _terminal_check(watched: set[str]) -> Record | None:
    for i in sorted(watched):
        r = read(i)
        if r and r["state"] in CHECK_EXIT:
            return r
    return None


def _gate_recent(rec: Record, since: datetime.datetime) -> bool:
    when = _when(rec.get("ended")) or _when(rec.get("enqueued")) or _iso(0)
    return when >= since


def _gate_fresh(rec: Record, recent: datetime.datetime) -> bool:
    return rec.get("state") in gate_core.ACTIVE_STATES or _gate_recent(rec, recent)


def _initial_gates(every: bool, ids: list[str], records: list[Record], recent: datetime.datetime) -> set[str]:
    if every:
        return {str(r.get("key")) for r in records if _gate_fresh(r, recent)}
    keys: set[str] = set()
    for ident in ids:
        matches = [r for r in records if r.get("id") == ident]
        if matches:
            keys.add(str(max(matches, key=gate_core.order_key).get("key")))
    return keys


def _add_new_gates(state: _WaitState, records: list[Record]) -> None:
    began = _iso(state.began)
    for rec in records:
        key = str(rec.get("key") or "")
        if not key or key in state.gates:
            continue
        if not state.every and str(rec.get("id")) not in state.ids:
            continue
        if rec.get("state") in gate_core.ACTIVE_STATES or _gate_recent(rec, began):
            state.gates.add(key)


def _terminal_gate(gates: set[str]) -> Record | None:
    for key in sorted(gates):
        rec = gate_core.read_record(key)
        if rec and rec.get("state") in gate_core.GATE_EXIT:
            return rec
    return None


@dataclass
class _WaitState:
    chain: subprocess.Popen[str] | None
    tmp: Any
    errf: Any
    every: bool
    watched: set[str]
    gates: set[str]
    ids: frozenset[str]
    began: float
    deadline: float
    poll: float


def _report_chain(state: _WaitState) -> int | None:
    chain = state.chain
    assert chain is not None
    state.tmp.seek(0)
    state.errf.seek(0)
    out, err = state.tmp.read(), state.errf.read()
    if state.every and chain.returncode == 2 and "no chains to watch" in err and (state.watched or state.gates):
        state.chain = None
        return None
    sys.stdout.write(out)
    sys.stderr.write(err)
    if chain.returncode == 3:
        for i in sorted(state.watched):
            print(f"{i} check running")
    return chain.returncode


def _stop_chain(state: _WaitState) -> None:
    chain = state.chain
    if chain and chain.poll() is None:
        chain.terminate()
        chain.wait()


def _wait_loop(state: _WaitState) -> int:
    while True:
        chain = state.chain
        if state.every:
            _add_new_checks(state.watched, state.began)
        _add_new_gates(state, gate_core.all_records())
        rec = _terminal_check(state.watched)
        if rec:
            _stop_chain(state)
            print(describe(rec))
            return CHECK_EXIT[rec["state"]]
        gate_rec = _terminal_gate(state.gates)
        if gate_rec:
            _stop_chain(state)
            print(gate_core.describe_gate(gate_rec))
            state_state = str(gate_rec.get("state"))
            return gate_core.GATE_EXIT[state_state]
        if chain and chain.poll() is not None:
            code = _report_chain(state)
            if code is not None:
                return code
            chain = state.chain
        if not chain and time.time() >= state.deadline:  # a chain child times out by itself and prints its own lines
            for i in sorted(state.watched):
                print(f"{i} check running")
            return 3
        if not chain and not state.watched and not state.gates:
            print("no chains to watch", file=sys.stderr)
            return 2
        time.sleep(state.poll)


def wait(args: list[str]) -> int:
    """`agent-chain --wait` args: wake on the chain wait (child unchanged) or on a detached check.

    `--wait ID` reports a check of that ID in any terminal state; `--all` watches running checks,
    checks finished in the last 30 s and checks started after the wait began.
    An ID whose chain record is not running goes to the check when it is running or fresh.
    """
    chain_py = os.path.join(
        os.environ.get("AGENT_KIT_LIB")
        or os.path.join(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))), "lib"),
        "chain_registry.py",
    )
    if _bad_wait_args(args):
        print("usage: agent-chain --wait ID [ID...] | --all [--minutes N] [--new]", file=sys.stderr)
        return 2
    every = "--all" in args
    minutes = _wait_minutes(args)
    ids = [a for a in args if not a.startswith("--") and a != minutes]
    if not minutes.isdigit() or int(minutes) < 1 or (not every and not ids):
        return subprocess.call([sys.executable, chain_py, "wait", *args])  # chain wait owns usage and its exit code
    began = time.time()
    poll = float(os.environ.get("AGENT_CHAIN_WAIT_POLL_SECONDS") or 2)
    known: dict[str, Record] = {r["id"]: r for r in repo_checks()}
    recent = _iso(began - 30)
    watched = _watched(every, ids, known, recent)
    gates = _initial_gates(every, ids, gate_core.all_records(), recent)
    chain_args = _chain_args(args, ids, minutes, known, recent)
    deadline = began + float(minutes) * 60
    with tempfile.TemporaryFile("w+") as tmp, tempfile.TemporaryFile("w+") as errf:
        chain = (
            subprocess.Popen([sys.executable, chain_py, "wait", *chain_args], stdout=tmp, stderr=errf, text=True)
            if chain_args is not None
            else None
        )
        state = _WaitState(chain, tmp, errf, every, watched, gates, frozenset(ids), began, deadline, poll)
        try:
            return _wait_loop(state)
        finally:
            if state.chain and state.chain.poll() is None:
                state.chain.kill()


def main(argv: list[str]) -> int:
    cmd, rest = (argv[0], argv[1:]) if argv else ("", [])
    if cmd == "start" and len(rest) >= 3:
        pr = _flag(rest, "--pr-cmd")
        return start(rest[0], rest[1], json.loads(rest[2]), json.loads(pr) if pr else None)
    if cmd == "run" and len(rest) == 5:
        return run(rest[0], rest[1], rest[2], json.loads(rest[3]), json.loads(rest[4]))
    if cmd == "show" and len(rest) == 1:
        rec = read(rest[0])
        print(describe(rec) if rec else "no detached check " + rest[0])
        return 0 if rec else 3
    if cmd == "wait":
        return wait(rest)
    print(
        "usage: check_detach start ID LOG CHECK_JSON [--pr-cmd PR_JSON] | show ID | wait <agent-chain --wait args>",
        file=sys.stderr,
    )
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
