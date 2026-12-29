#!/usr/bin/env python3
"""Derive a run's display status without changing the registry."""
import contextlib
import json
import os
import re
import stat
import subprocess
import sys
import time

ID_RE = re.compile(r"^[A-Za-z0-9._-]+$")
CLAUDE_ID_RE = re.compile(r"^claude-[A-Za-z0-9._-]+\Z")
GHOST_IDLE_SECONDS = 30 * 60


def _runs_dir():
    return os.environ.get("AGENT_RUNS_DIR") or os.path.expanduser("~/.agent-runs")


def _pid_alive(value):
    try:
        num = float(value) if not isinstance(value, bool) and value is not None else 0
        if num > 0 and num.is_integer():
            os.kill(int(num), 0)
            return True
    except PermissionError:
        return True
    except (OSError, OverflowError, ValueError, TypeError):
        pass
    return False


def _ghost_ended(record):
    run_id = record.get("id")
    if not isinstance(run_id, str) or not CLAUDE_ID_RE.match(run_id):
        return False
    if _pid_alive(record.get("pid")):
        return False
    try:
        registry_mtime = os.stat(os.path.join(_runs_dir(), run_id + ".run.json")).st_mtime
    except OSError:
        return False
    log_mtime = 0
    log = record.get("log")
    if isinstance(log, str) and log:
        try:
            log_mtime = os.stat(log).st_mtime
        except OSError:
            pass
    return time.time() - max(registry_mtime, log_mtime) >= GHOST_IDLE_SECONDS


def derive(record):
    status = record.get("status")
    if status == "running" and _pid_alive(record.get("holder")):
        return "running"
    runner = record.get("runner")
    # Same coercion as extension/runstate.js (`Number(run.runner) > 0`): a numeric string counts.
    try:
        runner = int(float(runner)) if not isinstance(runner, bool) and runner is not None else 0
    except (TypeError, ValueError, OverflowError):
        runner = 0
    if status == "running" and runner > 0:
        try:
            os.kill(runner, 0)
            return "running"
        except ProcessLookupError:
            return "stale"
        except PermissionError:
            return "running"
        except OSError:
            return "running"
    if status == "running" and _ghost_ended(record):
        return "done"
    return status


def _mtime(root, name):
    helper = os.path.join(os.path.dirname(os.path.abspath(__file__)), "safefile.py")
    try:
        value = subprocess.check_output(
            [sys.executable, helper, "--root", root, "mtime", name],
            stderr=subprocess.DEVNULL, text=True,
        ).strip()
        return int(value)
    except (OSError, ValueError, subprocess.CalledProcessError):
        return None


def line(record):
    result = "%s %s" % (record["id"], derive(record))
    root = record.get("cwd")
    if isinstance(root, str) and root:
        ask_name = record["id"] + ".ask"
        ask_path = os.path.join(root, "build", "logs", ask_name)
        try:
            ask_stat = os.lstat(ask_path)
            ask_mode = ask_stat.st_mode
        except OSError:
            ask_mode = None
        ask = _mtime(root, ask_name)
        answer = _mtime(root, record["id"] + ".answer")
        if ask is None and ask_mode is not None and not stat.S_ISREG(ask_mode):
            ask = 0  # Unsafe entries remain visible as pending; the waiter refuses their contents.
        if (ask is not None and not (ask_mode is not None and stat.S_ISREG(ask_mode) and ask_stat.st_size == 0)
                and (answer is None or ask > answer)):
            result += " asking"
    return result


SESSION_LOGS = ("claude", "codex", "agy", "opencode")
SESSION_RE = re.compile(r"^[A-Za-z0-9._-]+$")


def _log_path(record):
    """Log path from the record, or the conventional build/logs path, or empty."""
    log = record.get("log")
    cwd, ident = record.get("cwd"), record.get("id")
    if isinstance(log, str) and log:
        if not os.path.isabs(log) and isinstance(cwd, str) and cwd:
            return os.path.join(cwd, log)
        return log
    if isinstance(cwd, str) and cwd and isinstance(ident, str) and ID_RE.match(ident):
        return os.path.join(cwd, "build", "logs", ident + ".log")
    return ""


def _log_stat(record):
    """Regular-file stat of the run log, refusing symlinks and non-files."""
    path = _log_path(record)
    if not path:
        return None
    try:
        metadata = os.lstat(path)
    except OSError:
        return None
    return metadata if stat.S_ISREG(metadata.st_mode) else None


def _read_log(record):
    """Regular run log text (up to 4 MiB), or empty on any read error."""
    metadata = _log_stat(record)
    if metadata is None:
        return ""
    try:
        descriptor = os.open(_log_path(record), os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0))
        with os.fdopen(descriptor, "rb") as handle:
            data = handle.read(4 * 1024 * 1024)
    except OSError:
        return ""
    return data.decode("utf-8", "replace")


def _valid_session(value):
    return value if isinstance(value, str) and SESSION_RE.match(value) else ""


def _json_event(line):
    try:
        raw = json.loads(line)
    except ValueError:
        return None
    return raw if isinstance(raw, dict) else None


def _log_session(tool, text):
    """Session id in a worker log for the known stream-json forms."""
    last = ""
    for line in text.splitlines():
        if line.lstrip().startswith("--- agent-run resume "):
            last = ""
            continue
        event = _json_event(line)
        if event is None:
            continue
        if tool == "claude":
            kind = event.get("type")
            if kind == "result" or (kind == "system" and event.get("subtype") == "init"):
                last = _valid_session(event.get("session_id")) or last
        elif tool == "codex":
            if event.get("type") == "thread.started":
                last = _valid_session(event.get("thread_id")) or last
        elif tool == "agy":
            result = event.get("result")
            step = event.get("step_update")
            cid = result.get("conversation_id") if isinstance(result, dict) else None
            if cid is None:
                cid = event.get("conversation_id")
            if cid is None and isinstance(step, dict):
                cid = step.get("conversation_id")
            last = _valid_session(cid) or last
        elif tool == "opencode":
            last = _valid_session(event.get("sessionID")) or last
    return last


def session_details(record):
    """Tool name and session id for a resume line when the tool has a known form.

    Args:
        record: run record dictionary.

    Returns:
        Tuple of (tool, session id); both empty when the tool or id is unknown.
    """
    tool = record.get("agent")
    if not isinstance(tool, str) or not tool:
        launcher = record.get("launcher")
        tool = launcher[6:] if isinstance(launcher, str) and launcher.startswith("agent-") else ""
    if tool not in SESSION_LOGS:
        return "", ""
    for key in ("session_id", "sessionId", "session"):
        session = _valid_session(record.get(key))
        if session:
            return tool, session
    session = _log_session(tool, _read_log(record))
    return (tool, session) if session else ("", "")


def log_idle_seconds(record, now=None):
    """Seconds since the run log was last modified, or None when unknown.

    Args:
        record: run record dictionary.
        now: current Unix time; None reads the clock.

    Returns:
        Non-negative elapsed seconds, or None when no log or record timestamp exists.
    """
    metadata = _log_stat(record)
    mtime = metadata.st_mtime if metadata is not None else None
    if mtime is None:
        ident = record.get("id")
        if isinstance(ident, str) and ID_RE.match(ident):
            try:
                mtime = os.stat(os.path.join(_runs_dir(), ident + ".run.json")).st_mtime
            except OSError:
                mtime = None
    if mtime is None:
        return None
    return max(0.0, (time.time() if now is None else now) - mtime)


def dead_lines(record):
    """agent-wait lines for a dead run with no result, plus its resume command when known.

    Args:
        record: run record dictionary.

    Returns:
        One or two output lines (the dead line and an optional resume line).
    """
    ident = record.get("id")
    metadata = _log_stat(record)
    mtime = metadata.st_mtime if metadata is not None else None
    if mtime is None:
        seconds = log_idle_seconds(record)
        mtime = time.time() - seconds if seconds is not None else None
    stamp = time.strftime("%H:%M", time.localtime(mtime)) if mtime is not None else "--:--"
    lines = ["%s dead (no result, log idle since %s)" % (ident, stamp)]
    tool, session = session_details(record)
    if tool and session:
        lines.append("resume: agent-%s %s --resume %s" % (tool, ident, session))
    return lines


def wait_state(record):
    """agent-wait terminal state: derive() plus stale when the recorded pids are gone.

    Args:
        record: run record dictionary.

    Returns:
        Derived state string, with dead recorded pids reported as stale.
    """
    state = derive(record)
    if state == "running" and record.get("status") == "running":
        runner = record.get("runner")
        try:
            runner = int(float(runner)) if not isinstance(runner, bool) and runner is not None else 0
        except (TypeError, ValueError, OverflowError):
            runner = 0
        if not _pid_alive(record.get("holder")) and runner <= 0 and not _pid_alive(record.get("pid")):
            return "stale"
    return state


def read_record(run_id):
    if not ID_RE.match(run_id):
        return None
    directory = _runs_dir()
    try:
        with open(os.path.join(directory, run_id + ".run.json"), encoding="utf-8") as handle:
            record = json.load(handle)
    except (OSError, ValueError, TypeError):
        return None
    return record if isinstance(record, dict) and record.get("id") == run_id else None


def notes(record):
    if record.get("agent") != "agy":
        return []
    root, log = record.get("cwd"), record.get("log")
    if not isinstance(root, str) or not root or not isinstance(log, str) or not log:
        return []
    try:
        import safefile
        with open(os.devnull, "w") as sink, contextlib.redirect_stderr(sink):
            directory = safefile.logs_fd(root)
            try:
                descriptor = safefile.open_file(directory, os.path.basename(log), os.O_RDONLY)
                with os.fdopen(descriptor, "rb") as handle:
                    size = os.fstat(handle.fileno()).st_size
                    limit = 2 * 1024 * 1024
                    handle.seek(max(0, size - limit))
                    data = handle.read(limit)
            finally:
                os.close(directory)
        if size > limit:
            data = data.partition(b"\n")[2]
        count = 0
        target = ""
        error_denial_seen = False
        last_command = ""
        last_command_has_error = False
        last_tool_index = None
        polls = 0
        for raw in data.splitlines():
            if raw.startswith(b"--- agent-run resume "):
                last_command = ""
                last_command_has_error = False
            if b"jetski: no output produced" in raw:
                if last_command and not last_command_has_error:
                    count += 1
                    target = last_command
                elif not error_denial_seen:
                    match = re.search(rb'the "([^"\r\n]+)" permission', raw)
                    target = match.group(1).decode("utf-8", "replace") if match else "(unknown)"
                    count += 1
                last_command = ""
            if not raw.lstrip().startswith(b"{"):
                continue
            try:
                event = json.loads(raw)
            except (ValueError, UnicodeDecodeError):
                continue
            if not isinstance(event, dict):
                continue
            step = event.get("step_update")
            if not isinstance(step, dict):
                step = event.get("step") if isinstance(event.get("step"), dict) else event
            state, info = step.get("state"), step.get("tool_info")
            tool = step.get("tool_name")
            if step.get("step_type") == "tool":
                index = step.get("step_index")
                if index != last_tool_index or tool != "run_command":
                    last_command = ""
                    last_command_has_error = False
                last_tool_index = index
                if state == "ACTIVE" and tool not in ("manage_task", "command_status", "wait", "wait_5_seconds"):
                    polls = 0
                if state in ("DONE", "ERROR"):
                    polls = polls + 1 if tool in ("manage_task", "command_status", "wait", "wait_5_seconds") else 0
            if tool == "run_command" and isinstance(info, dict):
                params = info.get("parameters")
                command = params.get("CommandLine") if isinstance(params, dict) else None
                if isinstance(command, str):
                    last_command = " ".join(command.splitlines())
                    last_command_has_error = False
            if state == "ERROR":
                error = info.get("error") if isinstance(info, dict) else None
                message = error.get("message") if isinstance(error, dict) else None
                if isinstance(message, str):
                    match = re.search(r'unsandboxed "(.*?)": user denied', message, re.DOTALL)
                    if not match and tool == "run_command":
                        match = re.search(r'denied permission to run command:\s*\n([^\n]+)', message)
                    if not match:
                        match = re.search(r'denied permission for (\S+)', message)
                    if match:
                        count += 1
                        target = " ".join(match.group(1).splitlines())
                        error_denial_seen = True
                        if tool == "run_command":
                            last_command_has_error = True
        result = []
        if count:
            try:
                from redact import redact
                strip = dict.fromkeys([code for code in range(32) if code not in (9, 10)] + [127])
                target = redact(target.translate(strip))[:80]
            except Exception:
                target = "(redaction unavailable)"
            result.append("denied: %s x%d" % (target, count))
        if polls >= 3 and derive(record) == "running":
            result.append("waiting-background: %d polls" % polls)
        return result
    except (Exception, SystemExit):
        return []


def main(argv):
    if len(argv) not in (2, 3) or (len(argv) == 3 and argv[2] not in ("--notes", "--notes-only")):
        return 2
    record = read_record(argv[1])
    if record is None:
        return 2
    if len(argv) == 2 or argv[2] == "--notes":
        print(line(record))
    if len(argv) == 3:
        for note in notes(record):
            print(note)
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
