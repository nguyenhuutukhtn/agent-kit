"""Detached, tracked full checks: `agent-task check <ID> --detach [--pr]` and the wait side of `agent-chain --wait`.

Record: <runs>/checks/<ID>.json {id, repo, state running|pass|fail|died, pid, started, finished, log, pr_url}.
Subcommands: start | run (internal runner) | show | wait.
Wait exit codes: 0 pass, 8 check failed, 9 check died, 3 timeout; chain exit codes pass through unchanged.
"""

from __future__ import annotations

import datetime
import json
import os
import subprocess
import sys
import tempfile
import time
from typing import Any

Record = dict[str, Any]

CHECK_EXIT = {"pass": 0, "fail": 8, "died": 9}


def directory() -> str:
    return os.path.join(os.environ.get("AGENT_RUNS_DIR") or os.path.expanduser("~/.agent-runs"), "checks")


def _now() -> str:
    return datetime.datetime.now(datetime.UTC).isoformat()


def _alive(pid: Any) -> bool:
    try:
        os.kill(int(pid), 0)
    except ProcessLookupError:
        return False
    except (PermissionError, ValueError, TypeError):
        return True
    try:  # a zombie child counts as dead
        with open(f"/proc/{int(pid)}/stat") as f:
            return f.read().rsplit(")", 1)[1].split()[0] != "Z"
    except (OSError, IndexError):
        return True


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
    os.makedirs(directory(), exist_ok=True)
    fd, tmp = tempfile.mkstemp(dir=directory(), prefix=".tmp-")
    with os.fdopen(fd, "w") as f:
        json.dump(rec, f)
    os.replace(tmp, _path(rec["id"]))


def read(ident: str) -> Record | None:
    """Record with a running state whose pid is gone reported (and stored) as died."""
    try:
        with open(_path(ident)) as f:
            rec: Any = json.load(f)
    except (OSError, ValueError):
        return None
    if not isinstance(rec, dict) or rec.get("id") != ident:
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
    import safefile  # build/logs writes go through safefile (no symlink/hardlink following)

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


def wait(args: list[str]) -> int:
    """`agent-chain --wait` args: wake on the chain wait (a child, exit codes and output unchanged) or on a detached check.

    `--wait ID` reports a check of that ID in any terminal state; `--all` watches running checks, checks finished in the last 30 s and checks
    started after the wait began. An ID whose chain record is not running goes to the check when it is running or fresh.
    """
    chain_py = os.path.join(
        os.environ.get("AGENT_KIT_LIB")
        or os.path.join(os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__)))), "lib"),
        "chain_registry.py",
    )
    every = "--all" in args
    minutes = (
        args[args.index("--minutes") + 1] if "--minutes" in args and args.index("--minutes") + 1 < len(args) else "240"
    )
    ids = [a for a in args if not a.startswith("--") and a != minutes]
    if not minutes.isdigit() or int(minutes) < 1 or (not every and not ids):
        return subprocess.call([sys.executable, chain_py, "wait", *args])  # chain wait owns usage and its exit code
    began = time.time()
    poll = float(os.environ.get("AGENT_CHAIN_WAIT_POLL_SECONDS") or 2)
    known = {r["id"]: r for r in repo_checks()}
    recent = _iso(began - 30)
    fresh = lambda r: r["state"] == "running" or (_when(r.get("finished")) or _iso(0)) >= recent
    chain_path = lambda i: os.path.join(os.path.dirname(directory()), "chains", i + ".json")

    def chain_state(i):
        try:
            with open(chain_path(i)) as f:
                return json.load(f).get("state")
        except (OSError, ValueError):
            return None

    # a chain record keeps its ID unless it is not running while the ID's check is running or fresh
    to_chain = lambda i: (
        i not in known or (os.path.exists(chain_path(i)) and (chain_state(i) == "running" or not fresh(known[i])))
    )
    if every:
        watched = {i for i, r in known.items() if fresh(r)}
    else:
        watched = {
            i for i in ids if i in known and (not to_chain(i) or fresh(known[i]))
        }  # a running chain and a live check of one ID are both watched
    chain_args = (
        None
        if not every and not any(to_chain(i) for i in ids)
        else [a for a in args if a == minutes or a.startswith("--") or every or to_chain(a)]
    )
    deadline = began + float(minutes) * 60
    tmp = tempfile.TemporaryFile("w+")
    errf = tempfile.TemporaryFile("w+")
    chain = (
        subprocess.Popen([sys.executable, chain_py, "wait", *chain_args], stdout=tmp, stderr=errf, text=True)
        if chain_args is not None
        else None
    )
    try:
        while True:
            if every:
                for r in repo_checks():
                    if r["id"] not in watched and (
                        r["state"] == "running" or (_when(r.get("started")) or _iso(0)) >= _iso(began)
                    ):
                        watched.add(r["id"])
            for i in sorted(watched):
                r = read(i)
                if r and r["state"] in CHECK_EXIT:
                    if chain and chain.poll() is None:
                        chain.terminate()
                        chain.wait()
                    print(describe(r))
                    return CHECK_EXIT[r["state"]]
            if chain and chain.poll() is not None:
                tmp.seek(0)
                errf.seek(0)
                out, err = tmp.read(), errf.read()
                if every and chain.returncode == 2 and "no chains to watch" in err and watched:
                    chain = None
                else:
                    sys.stdout.write(out)
                    sys.stderr.write(err)
                    if chain.returncode == 3:
                        for i in sorted(watched):
                            print(f"{i} check running")
                    return chain.returncode
            if not chain and time.time() >= deadline:  # a chain child times out by itself and prints its own lines
                for i in sorted(watched):
                    print(f"{i} check running")
                return 3
            if not chain and not watched:
                print("no chains to watch", file=sys.stderr)
                return 2
            time.sleep(poll)
    finally:
        if chain and chain.poll() is None:
            chain.kill()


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
