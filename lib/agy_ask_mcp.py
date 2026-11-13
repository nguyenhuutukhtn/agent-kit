#!/usr/bin/env python3
"""Minimal stdio MCP bridge for edit-only agy workers."""
import json
import os
import re
import subprocess
import sys
import tempfile


def setup(home):
    config = os.path.join(home, '.gemini', 'config')
    agents = os.path.join(config, 'agents')
    agent = os.path.join(agents, 'agent-kit-edit-only.md')
    mcp = os.path.join(config, 'mcp_config.json')
    # Check all components before creating directories or touching either file.
    for path in (os.path.join(home, '.gemini'), config, agents, agent, mcp):
        if os.path.islink(path):
            raise ValueError('refusing symlink: ' + path)
    try:
        with open(mcp, encoding='utf-8') as f:
            raw = f.read()
        data = json.loads(raw) if raw.strip() else {}
    except FileNotFoundError:
        data = {}
    if not isinstance(data, dict):
        raise ValueError('mcp_config.json must be a JSON object')
    servers = data.setdefault('mcpServers', {})
    if not isinstance(servers, dict):
        raise ValueError('mcpServers must be a JSON object')
    entry = {'command': 'python3', 'args': [os.path.abspath(__file__)]}
    changed = servers.get('agentkit') != entry
    servers['agentkit'] = entry
    body = ('---\nname: agent-kit-edit-only\ndescription: Edit-only coding worker\n'
            'mainAgent: true\nsubagent: false\ntools: [read_file, edit_file, write_file]\n'
            '---\nEdit-only coding worker: use file tools only; ask the PM with ask_pm.\n')
    def write(path, content):
        try:
            with open(path, encoding='utf-8') as f:
                if f.read() == content:
                    return
        except FileNotFoundError:
            pass
        fd, tmp = tempfile.mkstemp(dir=os.path.dirname(path), prefix='.agentkit-')
        try:
            with os.fdopen(fd, 'w', encoding='utf-8') as f:
                f.write(content)
            os.replace(tmp, path)
        finally:
            if os.path.exists(tmp):
                os.unlink(tmp)
    os.makedirs(agents, exist_ok=True)
    write(agent, body)
    if changed or not os.path.exists(mcp):
        write(mcp, json.dumps(data, indent=2, ensure_ascii=False) + '\n')


def serve():
    run_id = os.environ.get('AGENT_KIT_ASK_ID', '')
    valid = bool(re.fullmatch(r'[A-Za-z0-9._-]+', run_id))
    def content(text, error=False):
        result = {'content': [{'type': 'text', 'text': text}]}
        if error:
            result['isError'] = True
        return result
    for line in sys.stdin:
        try:
            msg = json.loads(line)
            if not isinstance(msg, dict) or 'id' not in msg:
                continue
            method = msg.get('method')
            params = msg.get('params') or {}
            response = {'jsonrpc': '2.0', 'id': msg['id']}
            if method == 'initialize':
                response['result'] = {'protocolVersion': params.get('protocolVersion') or '2025-03-26', 'capabilities': {'tools': {}}, 'serverInfo': {'name': 'agentkit', 'version': '1.0'}}
            elif method == 'server/discover':
                response['result'] = {}
            elif method == 'tools/list':
                response['result'] = {'tools': ([{'name': 'ask_pm', 'description': 'Ask the PM and wait for an answer', 'inputSchema': {'type': 'object', 'properties': {'question': {'type': 'string'}}, 'required': ['question']}}] if valid else [])}
            elif method == 'tools/call':
                args = params.get('arguments') or {}
                question = args.get('question') if isinstance(args, dict) else None
                if not valid:
                    result = content('Invalid or missing run ID', True)
                elif params.get('name') != 'ask_pm':
                    result = content('Unknown tool', True)
                elif not isinstance(question, str) or not question.strip():
                    result = content('Question must not be empty', True)
                else:
                    try:
                        pending = subprocess.run(['agent-ask', run_id, '--pending'], capture_output=True, text=True)
                        if pending.returncode not in (0, 1):
                            result = content('agent-ask --pending failed: ' + (pending.stderr.strip() or str(pending.returncode)), True)
                        else:
                            # --await returns 2 immediately if neither an ask nor an answer exists.
                            # Check it before re-asking: the PM may already have removed the ask.
                            answer = None
                            if pending.returncode == 1:
                                answer = subprocess.run(['agent-ask', run_id, '--await', '1'], capture_output=True, text=True)
                            if answer is not None and answer.returncode == 0:
                                result = content(answer.stdout)
                            elif answer is not None and answer.returncode == 3:
                                result = content('The PM has not answered yet. Call ask_pm again with the same question to keep waiting (it will not ask twice), or continue with steps that do not need the answer.')
                            elif answer is not None and answer.returncode != 2:
                                result = content('agent-ask --await failed: ' + (answer.stderr.strip() or str(answer.returncode)), True)
                            else:
                                if pending.returncode != 0 or pending.stdout.rstrip('\n') != question:
                                    asked = subprocess.run(['agent-ask', run_id, '--no-wait', question], capture_output=True, text=True)
                                else:
                                    asked = None
                                if asked is not None and asked.returncode:
                                    result = content('agent-ask --no-wait failed: ' + (asked.stderr.strip() or str(asked.returncode)), True)
                                else:
                                    wait = os.environ.get('AGENT_KIT_ASK_WAIT', '150')
                                    if not wait.isdigit() or not 1 <= int(wait) <= 170:
                                        wait = '150'
                                    proc = subprocess.run(['agent-ask', run_id, '--await', wait], capture_output=True, text=True)
                                    if proc.returncode == 0:
                                        result = content(proc.stdout)
                                    elif proc.returncode == 3:
                                        result = content('The PM has not answered yet. Call ask_pm again with the same question to keep waiting (it will not ask twice), or continue with steps that do not need the answer.')
                                    else:
                                        result = content('agent-ask --await failed: ' + (proc.stderr.strip() or str(proc.returncode)), True)
                    except OSError as exc:
                        result = content('agent-ask failed: ' + str(exc), True)
                response['result'] = result
            elif method == 'ping':
                response['result'] = {}
            else:
                response['error'] = {'code': -32601, 'message': 'Method not found'}
            print(json.dumps(response), flush=True)
        except (ValueError, TypeError, AttributeError) as exc:
            print('agentkit MCP: ' + str(exc), file=sys.stderr)


if __name__ == '__main__':
    if len(sys.argv) == 3 and sys.argv[1] == '--setup':
        try:
            setup(sys.argv[2])
        except (OSError, ValueError) as exc:
            print('agent-agy: edit-only setup: ' + str(exc), file=sys.stderr)
            sys.exit(2)
    else:
        serve()
