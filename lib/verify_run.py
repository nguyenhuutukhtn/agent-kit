#!/usr/bin/env python3
"""Run Verify lines inside one hostlock hold (agent-chain starts this under `hostlock run heavy`).

usage: verify_run.py CONFIG.json
CONFIG: jobs [{line, cwd}], parallel, retry_max (seconds), duration (seconds, whole Verify), log (full output file),
        out (results JSON), tasks_max.
Each line runs in its own systemd scope with TasksMax (when systemd-run works), at most `parallel` at once. The first
final failure stops new lines from starting; lines already running finish. Results keep brief order; a line that
never started has no result. Statuses: pass, flaky, fail, timeout (our cap killed it), env (command not found).
"""
import json, os, shutil, signal, subprocess, sys, threading, time
from concurrent.futures import ThreadPoolExecutor
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import safefile

ENV_CODES = (126, 127)


def scope_prefix(tasks_max):
    if os.environ.get('AGENT_VERIFY_NO_SCOPE') == '1' or not shutil.which('systemd-run'):
        return []
    prefix = ['systemd-run', '--user', '--scope', '--quiet', '-p', 'TasksMax=%d' % tasks_max]
    try:
        ok = subprocess.run(prefix + ['true'], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=20).returncode == 0
    except (OSError, subprocess.SubprocessError):
        ok = False
    return prefix if ok else []


def main(cfg_path):
    with open(cfg_path, encoding='utf-8') as f:
        cfg = json.load(f)
    deadline = time.monotonic() + cfg['duration']
    prefix = scope_prefix(int(cfg.get('tasks_max', 300)))
    stop = threading.Event()
    guard = threading.Lock()
    results = {}

    def run_once(line, cwd):
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return 124, 'deadline expired\n', 0.0, True
        began = time.monotonic()
        try:
            p = subprocess.Popen(prefix + ['bash', '-c', line], stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                 start_new_session=True, cwd=cwd)
        except OSError as e:
            return 127, '%s\n' % e, 0.0, False
        try:
            data, _ = p.communicate(timeout=remaining)
            code, timed_out = p.returncode, False
        except subprocess.TimeoutExpired:
            os.killpg(p.pid, signal.SIGKILL)
            data, _ = p.communicate()
            code, timed_out = 124, True
        return code, data.decode('utf-8', 'replace'), time.monotonic() - began, timed_out

    def record(text):
        with guard:
            logs = safefile.logs_fd(os.path.dirname(os.path.dirname(os.path.dirname(cfg['log']))))
            try:
                fd = safefile.open_file(logs, os.path.basename(cfg['log']), os.O_WRONLY | os.O_CREAT | os.O_APPEND)
            finally:
                os.close(logs)
            with os.fdopen(fd, 'w', encoding='utf-8') as f:
                f.write(text)

    def job(index, item):
        if stop.is_set():
            return
        line, cwd = item['line'], item['cwd']
        code, data, secs, timed_out = run_once(line, cwd)
        res = {'status': 'pass', 'first': '', 'secs': secs}
        record('=== %s (exit %d, %.1fs)\n%s' % (line, code, secs, data if data.endswith('\n') or not data else data + '\n'))
        if code != 0 and not timed_out and code not in ENV_CODES and secs <= cfg['retry_max']:
            first = data
            code, data, secs2, timed_out = run_once(line, cwd)
            record('=== %s (retry, exit %d, %.1fs)\n%s' % (line, code, secs2, data if data.endswith('\n') or not data else data + '\n'))
            res.update(first=first, secs=secs2)
            if code == 0:
                res['status'] = 'flaky'
        if code != 0:
            res['status'] = 'timeout' if timed_out else 'env' if code in ENV_CODES else 'fail'
            res['data'] = data
            res['code'] = code
            stop.set()
        results[index] = res

    with ThreadPoolExecutor(max_workers=max(1, int(cfg['parallel']))) as pool:
        for future in [pool.submit(job, i, item) for i, item in enumerate(cfg['jobs'])]:
            future.result()
    tmp = cfg['out'] + '.tmp'
    with open(tmp, 'w', encoding='utf-8') as f:
        json.dump({str(i): r for i, r in results.items()}, f)
    os.replace(tmp, cfg['out'])
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv[1]))
