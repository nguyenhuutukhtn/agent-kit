#!/usr/bin/env python3
"""`agent-task close <ID>`: the PM's bookkeeping in one command.

Sums every usage-ledger record of a task (coder, review, fix rounds), inserts the
`docs/token_log.md` row, appends a scorecard record, marks the runs closed so the Monitor
stops showing a handled `killed` run as failed, and prints one STATUS line for the PM.
"""
import argparse
import datetime
import importlib.util
import json
import os
import re
import stat
import sys
import tempfile

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import runstatus  # noqa: E402  (lib/ may not be on sys.path when loaded by file location)

SUFFIX = ".usage.jsonl"
SIZES = ("S", "M", "L")
RESULTS = ("pass", "fix", "fail")
# Same alphabet agent-task accepts for a task ID: never an absolute path or a traversal.
RUN_ID = re.compile(r"^[A-Za-z0-9._-]+$")
NOFOLLOW = getattr(os, "O_NOFOLLOW", 0)
CACHED_OUTSIDE_PROMPT = {"google"}


def fail(message):
    print(message, file=sys.stderr)
    return 1


def today():
    return datetime.date.today().isoformat()


def now_iso():
    return datetime.datetime.now().astimezone().isoformat()


def runs_dir():
    return os.environ.get("AGENT_RUNS_DIR") or os.path.expanduser("~/.agent-runs")


def safefile():
    """Load the sibling safefile.py (or the installed copy) for its O_NOFOLLOW append."""
    here = os.path.dirname(os.path.abspath(__file__))
    candidates = [os.path.join(here, "safefile.py")]
    installed = os.environ.get("AGENT_KIT_LIB")
    if installed:
        candidates.append(os.path.join(installed, "safefile.py"))
    for path in candidates:
        if not os.path.isfile(path):
            continue
        spec = importlib.util.spec_from_file_location("close_safefile", path)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module
    return None


def ledger_module():
    """Load ledger.py from beside close.py or the installed library path."""
    here = os.path.dirname(os.path.abspath(__file__))
    candidates = [os.path.join(here, "ledger.py")]
    installed = os.environ.get("AGENT_KIT_LIB")
    if installed:
        candidates.append(os.path.join(installed, "ledger.py"))
    for path in candidates:
        if not os.path.isfile(path):
            continue
        spec = importlib.util.spec_from_file_location("close_ledger", path)
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module
    return None


def safe_run_id(run_id):
    """Reject any run id that could escape build/logs or the runs directory."""
    return bool(RUN_ID.match(run_id)) and run_id not in (".", "..")


def safe_text(value):
    """One log field: no pipes/newlines, so a markdown table row cannot break."""
    if not isinstance(value, str):
        value = "" if value is None else str(value)
    text = value.replace("\r", " ").replace("\n", " ").strip()
    return text.replace("|", "\\|")


def fmt_num(value):
    number = int(value or 0)
    if abs(number) < 10000:
        return str(number)
    if abs(number) < 1000000:
        return ("%.1fk" % (number / 1000.0)).replace(".0k", "k")
    return ("%.1fM" % (number / 1000000.0)).replace(".0M", "M")


def ledger_number(usage, key):
    value = usage.get(key) if isinstance(usage, dict) else None
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return 0
    return int(value)


def read_records(logs_dir, run_ids):
    """Every ledger line of every run id, oldest first."""
    records = []
    for run_id in run_ids:
        if not safe_run_id(run_id):
            continue
        path = os.path.join(logs_dir, run_id + SUFFIX)
        try:
            metadata = os.lstat(path)
        except OSError:
            continue
        if not os.path.isfile(path) or os.path.islink(path):
            continue
        try:
            with open(path, encoding="utf-8") as handle:
                for line in handle:
                    line = line.strip()
                    if not line:
                        continue
                    try:
                        entry = json.loads(line)
                    except ValueError:
                        continue
                    if not isinstance(entry, dict) or entry.get("id") != run_id:
                        continue
                    records.append(entry)
        except OSError:
            continue
    module = ledger_module()
    if module is not None:
        records = [module.fill(entry) for entry in records]
    records.sort(key=lambda entry: (str(entry.get("time") or ""), str(entry.get("id") or "")))
    return records


def matching_ids(logs_dir, task_id):
    pattern = re.compile(r"^" + re.escape(task_id) + r"(-(review|rev|fix|qc)[0-9A-Za-z-]*)?$")
    found = []
    try:
        names = os.listdir(logs_dir)
    except OSError:
        return found
    for name in names:
        if not name.endswith(SUFFIX):
            continue
        run_id = name[: -len(SUFFIX)]
        if pattern.match(run_id):
            found.append(run_id)
    found.sort()
    return found


def task_records(roots, task_id, run_ids):
    """Ledger records and run ids from the first root whose build/logs has any.

    Args:
        roots: trees to search, in order.
        task_id: task identifier.
        run_ids: explicit run ids; empty matches by task identifier.
    """
    for root in roots:
        logs_dir = os.path.join(root, "build", "logs")
        ids = run_ids or matching_ids(logs_dir, task_id)
        records = read_records(logs_dir, ids)
        if records:
            return ids, records
    return run_ids, []


def copy_report(trees, pm_dir, pm_cwd, task_id):
    """Copy the worker's build/reports/<ID>.md into an external PM hub; an in-repo pm_dir keeps its committed report.

    Args:
        trees: trees that may hold the report, in order.
        pm_dir: PM directory receiving it.
        pm_cwd: main checkout, deciding whether pm_dir is external.
        task_id: task identifier.
    """
    repo = os.path.realpath(pm_cwd)
    if os.path.commonpath((repo, os.path.realpath(pm_dir))) == repo or not safe_run_id(task_id):
        return
    target = os.path.join(pm_dir, "reports", task_id + ".md")
    for tree in trees:
        source = os.path.join(os.path.realpath(tree), "build", "reports", task_id + ".md")
        # A symlink anywhere below the tree could publish any host file into the hub.
        if os.path.realpath(source) != source or not os.path.isfile(source):
            continue
        with open(source, "rb") as handle:
            data = handle.read()
        os.makedirs(os.path.dirname(target), exist_ok=True)
        descriptor, temporary = tempfile.mkstemp(dir=os.path.dirname(target), prefix=".report-")
        try:
            with os.fdopen(descriptor, "wb") as handle:
                handle.write(data)
            os.replace(temporary, target)
        except BaseException:
            try:
                os.unlink(temporary)
            except OSError:
                pass
            raise
        print("report: " + target)
        return
    if not os.path.isfile(target):
        print("warning: no report found in build/reports for " + task_id, file=sys.stderr)


def totals_of(records):
    totals = {"requests": 0, "prompt": 0, "cached": 0, "output": 0, "by_provider": {}}
    for entry in records:
        usage = entry.get("usage")
        provider = entry.get("provider") or (usage.get("provider") if isinstance(usage, dict) else None) or "-"
        provider_totals = totals["by_provider"].setdefault(str(provider), {"prompt": 0, "cached": 0})
        prompt = ledger_number(usage, "prompt")
        cached = ledger_number(usage, "cached")
        input_tokens = prompt + cached if provider in CACHED_OUTSIDE_PROMPT else prompt
        totals["requests"] += ledger_number(usage, "requests")
        totals["prompt"] += input_tokens
        totals["cached"] += cached
        totals["output"] += ledger_number(usage, "output")
        provider_totals["prompt"] += input_tokens
        provider_totals["cached"] += cached
    return totals


def cached_percent(totals):
    prompt = totals["prompt"]
    if prompt <= 0:
        return "0.0"
    return "%.1f" % min(100.0, max(0.0, round(100.0 * totals["cached"] / prompt, 1)))


def provider_cached_percent(values):
    prompt = values["prompt"]
    if prompt <= 0:
        return "0.0"
    return "%.1f" % min(100.0, max(0.0, round(100.0 * values["cached"] / prompt, 1)))


def per_run_text(records):
    """`launcher/model (role)` per distinct run, with `×N` when the same run appears N times."""
    order = []
    counts = {}
    for entry in records:
        launcher = safe_text(entry.get("launcher")) or "-"
        model = safe_text(entry.get("model")) or "-"
        role = safe_text(entry.get("role")) or "-"
        key = "%s/%s (%s)" % (launcher, model, role)
        if key not in counts:
            order.append(key)
            counts[key] = 0
        counts[key] += 1
    parts = []
    for key in order:
        parts.append(key + (" ×%d" % counts[key] if counts[key] > 1 else ""))
    return ", ".join(parts)


def token_row(task_id, records, totals, note, date):
    cached = "%s%% cached" % cached_percent(totals)
    if len(totals["by_provider"]) >= 2:
        cached = "cached " + ", ".join("%s %s%%" % (safe_text(provider), provider_cached_percent(values))
                                        for provider, values in totals["by_provider"].items())
    return "| %s | %s | %s | %d req, %s prompt (%s), %s out | %s |" % (
        date, safe_text(task_id), per_run_text(records), totals["requests"],
        fmt_num(totals["prompt"]), cached, fmt_num(totals["output"]),
        safe_text(note))


def insert_token_row(path, row):
    """Insert the row directly below the header separator line (newest first)."""
    header = ("# Token log\n\n| Date | Task | Agent/model (effort) | Quota delta | Notes |\n"
              "| --- | --- | --- | --- | --- |\n")
    try:
        with open(path, encoding="utf-8") as handle:
            lines = handle.read().split("\n")
    except FileNotFoundError:
        lines = None
    except OSError:
        raise SystemExit(fail("cannot read %s" % path))
    if lines is None:
        text = header + row + "\n"
    else:
        index = None
        for position, line in enumerate(lines):
            if line.startswith("| ---"):
                index = position
                break
        if index is None:
            while lines and not lines[-1].strip():
                lines.pop()
            if not lines:
                text = header + row + "\n"
            else:
                text = "\n".join(lines + ["", row]) + "\n"
        else:
            text = "\n".join(lines[: index + 1] + [row] + lines[index + 1:])
    directory = os.path.dirname(os.path.abspath(path)) or "."
    os.makedirs(directory, exist_ok=True)
    descriptor, temporary = tempfile.mkstemp(prefix=".token-log-", dir=directory)
    try:
        with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
            handle.write(text)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temporary, path)
    except BaseException:
        try:
            os.unlink(temporary)
        except OSError:
            pass
        raise


def already_closed(path, task_id):
    try:
        with open(path, encoding="utf-8") as handle:
            for line in handle:
                line = line.strip()
                if not line:
                    continue
                try:
                    entry = json.loads(line)
                except ValueError:
                    continue
                if isinstance(entry, dict) and entry.get("task") == task_id:
                    return True
    except OSError:
        return False
    return False


def parse_iso(value):
    parsed = datetime.datetime.fromisoformat(value.replace("Z", "+00:00"))
    if parsed.tzinfo is None:
        raise ValueError("timestamp has no timezone: %s" % value)
    return parsed


def claude_roots():
    """(account, projects dir) for every Claude config dir; AGENT_CLAUDE_PROJECTS overrides."""
    override = os.environ.get("AGENT_CLAUDE_PROJECTS")
    if override:
        return [("override", override)]
    home = os.path.expanduser("~")
    dirs = [os.path.join(home, ".claude")]
    try:
        dirs += sorted(os.path.join(home, n) for n in os.listdir(home) if n.startswith(".claude-"))
    except OSError:
        pass
    if os.environ.get("CLAUDE_CONFIG_DIR"):
        dirs.append(os.path.expanduser(os.environ["CLAUDE_CONFIG_DIR"]))
    roots, seen = [], set()
    for d in dirs:
        real = os.path.realpath(d)
        projects = os.path.join(real, "projects")
        if real in seen or not os.path.isdir(projects):
            continue
        seen.add(real)
        roots.append((os.path.basename(real), projects))
    return roots


def walk_accounts(roots):
    for account, root in roots:
        for directory, _, files in os.walk(root):
            yield account, directory, files


def add_usage(result, account, model, incoming, output, read, write):
    """Add one request to the totals, the model bucket and (Claude only) the account bucket."""
    buckets = [result, result["by_model"].setdefault(model, {"requests": 0, "input": 0, "output": 0})]
    if account is not None:
        acct = result["by_account"].setdefault(
            account, {"requests": 0, "input": 0, "output": 0, "cache_read": 0, "cache_write": 0})
        acct["cache_read"] += read
        acct["cache_write"] += write
        buckets.append(acct)
    for values in buckets:
        values["requests"] += 1
        values["input"] += incoming
        values["output"] += output
    result["cache_read"] += read
    result["cache_write"] += write


def pm_usage(scorecard_path, records, cwd, since_override, until):
    roots = claude_roots()
    codex_root = os.environ.get("AGENT_CODEX_SESSIONS", os.path.expanduser("~/.codex/sessions"))
    try:
        if since_override:
            since = parse_iso(since_override)
        else:
            previous = []
            try:
                with open(scorecard_path, encoding="utf-8") as handle:
                    for line in handle:
                        try:
                            entry = json.loads(line)
                        except ValueError:
                            continue
                        if isinstance(entry, dict) and entry.get("closed_at"):
                            try:
                                previous.append(parse_iso(entry["closed_at"]))
                            except (ValueError, TypeError, AttributeError):
                                continue
            except FileNotFoundError:
                pass
            if previous:
                since = max(previous)
            else:
                since = min((parse_iso(entry["started"]) for entry in records if entry.get("started")),
                            default=parse_iso(until))
        end = parse_iso(until)
        target = os.path.realpath(cwd)
        result = {"source": "claude-transcript", "since": since.isoformat(), "until": until,
                  "requests": 0, "input": 0, "cache_read": 0, "cache_write": 0,
                  "output": 0, "by_model": {}, "by_account": {}}
        seen = set()
        for account, directory, files in walk_accounts(roots):
            for name in files:
                if not name.endswith(".jsonl"):
                    continue
                path = os.path.join(directory, name)
                try:
                    if os.stat(path).st_mtime < since.timestamp():
                        continue
                    with open(path, encoding="utf-8") as handle:
                        for line in handle:
                            try:
                                entry = json.loads(line)
                            except ValueError:
                                continue
                            if not isinstance(entry, dict) or entry.get("type") != "assistant":
                                continue
                            message = entry.get("message")
                            if not isinstance(message, dict) or not isinstance(message.get("usage"), dict):
                                continue
                            ident = message.get("id") or entry.get("requestId")
                            if not ident or ident in seen or not entry.get("timestamp") or not entry.get("cwd"):
                                continue
                            try:
                                stamp = parse_iso(entry["timestamp"])
                                location = os.path.realpath(entry["cwd"])
                                inside = os.path.commonpath([target, location]) == target
                            except (ValueError, TypeError, AttributeError):
                                continue  # one malformed record never voids the rest
                            if not since < stamp <= end or not inside:
                                continue
                            seen.add(ident)
                            usage = message["usage"]
                            read = ledger_number(usage, "cache_read_input_tokens")
                            write = ledger_number(usage, "cache_creation_input_tokens")
                            incoming = ledger_number(usage, "input_tokens") + read + write
                            output = ledger_number(usage, "output_tokens")
                            model = str(message.get("model") or "-")
                            add_usage(result, account, model, incoming, output, read, write)
                except OSError:
                    continue
        claude_requests = result["requests"]
        for directory, _, files in os.walk(codex_root):
            for name in files:
                if not name.endswith(".jsonl"):
                    continue
                path = os.path.join(directory, name)
                try:
                    if os.stat(path).st_mtime < since.timestamp():
                        continue
                    with open(path, encoding="utf-8") as handle:
                        try:
                            meta = json.loads(next(handle))
                            payload = meta.get("payload", {})
                            location = os.path.realpath(payload["cwd"])
                            if (meta.get("type") != "session_meta" or payload.get("source") == "exec"
                                    or os.path.commonpath([target, location]) != target):
                                continue
                        except (ValueError, TypeError, AttributeError, KeyError, StopIteration):
                            continue
                        model = "-"
                        for line in handle:
                            try:
                                entry = json.loads(line)
                                if not isinstance(entry, dict):
                                    continue
                                payload = entry.get("payload")
                                if not isinstance(payload, dict):
                                    continue
                                if entry.get("type") == "turn_context":
                                    model = str(payload.get("model") or "-")
                                    continue
                                if entry.get("type") != "event_msg" or payload.get("type") != "token_count":
                                    continue
                                info = payload.get("info")
                                usage = info.get("last_token_usage") if isinstance(info, dict) else None
                                if not isinstance(usage, dict) or not since < parse_iso(entry.get("timestamp")) <= end:
                                    continue
                            except (ValueError, TypeError, AttributeError):
                                continue
                            read = ledger_number(usage, "cached_input_tokens")
                            write = ledger_number(usage, "cache_write_input_tokens")
                            incoming = ledger_number(usage, "input_tokens")
                            output = ledger_number(usage, "output_tokens")
                            add_usage(result, None, model, incoming, output, read, write)
                except (OSError, UnicodeError):
                    continue
        if result["requests"] > claude_requests:
            result["source"] = "claude-transcript+codex-session" if claude_requests else "codex-session"
        return result if result["requests"] else None
    except (OSError, ValueError, StopIteration, UnicodeError) as error:
        print("close: PM usage unavailable: %s" % error, file=sys.stderr)
        return None


def scorecard(task_id, size, result, note, records, totals, date, path, pm, closed_at):
    """Append one scorecard line through the O_NOFOLLOW append, so a planted symlink is refused."""
    entry = {"date": date, "task": task_id, "size": size, "result": result, "note": note,
             "runs": records, "totals": totals, "pm": pm, "closed_at": closed_at}
    directory_path = os.path.dirname(os.path.abspath(path)) or "."
    os.makedirs(directory_path, exist_ok=True)
    name = os.path.basename(path)
    text = json.dumps(entry, ensure_ascii=False) + "\n"
    module = safefile()
    directory = os.open(directory_path, os.O_RDONLY | getattr(os, "O_DIRECTORY", 0) | NOFOLLOW)
    try:
        if module is not None:
            # safefile.refuse() names build/logs in its message; callers print the real path instead.
            saved, devnull = sys.stderr, None
            try:
                devnull = open(os.devnull, "w", encoding="utf-8")
                sys.stderr = devnull
            except OSError:
                pass
            try:
                handle = module.open_file(directory, name, os.O_WRONLY | os.O_CREAT | os.O_APPEND)
            finally:
                sys.stderr = saved
                if devnull is not None:
                    devnull.close()
        else:
            handle = os.open(name, os.O_WRONLY | os.O_CREAT | os.O_APPEND | NOFOLLOW, 0o600, dir_fd=directory)
            metadata = os.fstat(handle)
            if not stat.S_ISREG(metadata.st_mode) or metadata.st_nlink != 1:
                os.close(handle)
                raise OSError("unsafe scorecard file")
        with os.fdopen(handle, "a", encoding="utf-8") as stream:
            stream.write(text)
    finally:
        os.close(directory)


def mark_closed(run_id, stamp):
    """Set `closed` in one registry record with merge_registry's temp-file + os.replace."""
    if not safe_run_id(run_id):
        return "missing"
    path = os.path.join(runs_dir(), run_id + ".run.json")
    try:
        with open(path, encoding="utf-8") as handle:
            record = json.load(handle)
        if not isinstance(record, dict):
            return "missing"
        status = runstatus.derive(record)
        if status == "running":
            return "running"
        record["closed"] = stamp
        directory = os.path.dirname(os.path.abspath(path))
        descriptor, temporary = tempfile.mkstemp(prefix=".closed-", dir=directory)
        try:
            with os.fdopen(descriptor, "w", encoding="utf-8") as handle:
                json.dump(record, handle)
                handle.write("\n")
                handle.flush()
                os.fsync(handle.fileno())
            os.replace(temporary, path)
        except BaseException:
            try:
                os.unlink(temporary)
            except OSError:
                pass
            raise
    except (OSError, ValueError):
        return "missing"
    return "closed"


def status_line(task_id, result, records, totals, date, pm):
    line = "STATUS: - %s (%s, closed): %s; %d runs, %d req, %s prompt / %s out." % (
        task_id, date, result, len(records), totals["requests"],
        fmt_num(totals["prompt"]), fmt_num(totals["output"]))
    if pm is not None:
        line = line[:-1] + "; PM %d req, %s in / %s out." % (pm["requests"], fmt_num(pm["input"]), fmt_num(pm["output"]))
    return line


def main(argv=None):
    """Record one task as closed.

    Args:
        argv: command line without the program name.
    """
    parser = argparse.ArgumentParser(prog="close.py")
    parser.add_argument("--root", required=True)
    parser.add_argument("--pm-dir", required=True)
    parser.add_argument("--pm-cwd", required=True)
    parser.add_argument("--pm-since")
    parser.add_argument("--id", required=True)
    parser.add_argument("--size", default="")
    parser.add_argument("--result", default="pass")
    parser.add_argument("--note", default="")
    parser.add_argument("--runs", default="")
    parser.add_argument("--force", action="store_true")
    parser.add_argument("--task-tree", action="append", default=[])
    args = parser.parse_args(argv)
    if args.size and args.size not in SIZES:
        return fail("bad size: %s" % args.size)
    if args.result not in RESULTS:
        return fail("bad result: %s" % args.result)

    token_log = os.path.join(args.pm_dir, "token_log.md")
    scorecard_path = os.path.join(args.pm_dir, "scorecard.jsonl")

    if args.runs:
        run_ids = [part.strip() for part in args.runs.split(",") if part.strip()]
        bad = [run_id for run_id in run_ids if not safe_run_id(run_id)]
        if bad:
            return fail("bad run id: %s" % bad[0])
    else:
        run_ids = []
    run_ids, records = task_records([args.root] + args.task_tree, args.id, run_ids)
    if not records:
        return fail("no runs recorded for %s" % args.id)
    if not args.force and already_closed(scorecard_path, args.id):
        return fail("already closed: %s; use --force" % args.id)

    try:
        copy_report(args.task_tree, args.pm_dir, args.pm_cwd, args.id)
    except OSError:
        return fail("cannot copy the report into " + args.pm_dir)

    date = today()
    stamp = now_iso()
    pm = pm_usage(scorecard_path, records, args.pm_cwd, args.pm_since, stamp)
    totals = totals_of(records)
    row = token_row(args.id, records, totals, args.note, date)
    # Scorecard first: the idempotence guard reads it, so a failure here must leave no row behind.
    try:
        scorecard(args.id, args.size or "-", args.result, args.note, records, totals, date, scorecard_path, pm, stamp)
    except (OSError, SystemExit):
        return fail("cannot write %s" % scorecard_path)
    try:
        insert_token_row(token_log, row)
    except OSError:
        return fail("cannot write %s" % token_log)

    closed, running, missing = [], [], []
    for run_id in sorted({str(entry.get("id") or "") for entry in records}):
        if not run_id:
            continue
        outcome = mark_closed(run_id, stamp)
        if outcome == "closed":
            closed.append(run_id)
        elif outcome == "running":
            running.append(run_id)
        else:
            missing.append(run_id)

    counted = "runs: %d (%s); closed %d" % (len(records), ", ".join(run_ids), len(closed))
    if running:
        counted += ", skipped running: " + ", ".join(running)
    if missing:
        counted += ", no registry record: " + ", ".join(missing)
    print(counted)
    print("token_log: " + row)
    print("token_log path: " + os.path.abspath(token_log))
    print("scorecard: " + scorecard_path)
    print(status_line(args.id, args.result, records, totals, date, pm))
    return 0


if __name__ == "__main__":
    sys.exit(main())
