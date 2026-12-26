#!/usr/bin/env bash
. "$(dirname "${BASH_SOURCE[0]}")/quiet.sh"
export AGENT_KIT_JAIL=off
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
export HERE
python3 - <<'PY'
import hashlib, json, os, pathlib, subprocess, tempfile

here = pathlib.Path(os.environ['HERE'])
fail = 0
def case(name, fn):
    global fail
    try:
        fn()
        print('ok - ' + name, flush=True)
    except Exception as exc:
        fail += 1
        print('not ok - ' + name + ': ' + repr(exc), flush=True)

with tempfile.TemporaryDirectory() as t:
    root = pathlib.Path(t); home = root/'home'; home.mkdir(); repo = root/'repo'; repo.mkdir(); fake = root/'bin'; fake.mkdir()
    subprocess.run(['git','init','-q',str(repo)], check=True)
    (repo/'.agent-kit.toml').write_text('[agents]\nallowed = ["agy"]\n')
    agy = fake/'agy'
    agy.write_text('''#!/usr/bin/env python3
import json, os, sys
with open(os.environ['CAPTURE'], 'a') as f: f.write(json.dumps({'args':sys.argv[1:], 'id':os.getenv('AGENT_KIT_ASK_ID'), 'home':os.getenv('HOME')})+'\\n')
print(json.dumps({'event':'result','result':{'conversation_id':'11111111-2222-3333-4444-555555555555','status':'SUCCESS','response':'done'}}))
'''); agy.chmod(0o755)
    env = os.environ.copy(); env.update(HOME=str(home), PATH=str(fake)+':'+str(here/'bin')+':'+env['PATH'], AGENT_RUNS_DIR=str(root/'runs'), CAPTURE=str(root/'capture'), AGENT_NOTIFY='0', AGENT_KIT_NO_ADDENDUM='1', AGENT_AGY_NO_MODEL_CHECK='1', AGENT_RUN_WATCHDOG_INTERVAL='0.05', AGENT_RUN_NETWATCH_INTERVAL='0.02', AGENT_NOTIFY_CHILD_TIMEOUT='0.2')
    env.pop('AGENT_AGY_ACCOUNTS_DIR', None); env.pop('AGENT_KIT_LIB', None)
    def run(*args):
        return subprocess.run([str(here/'bin/agent-agy'), *args], cwd=repo, env=env, capture_output=True, text=True)
    def latest(): return json.loads((root/'capture').read_text().splitlines()[-1])
    def flag(record, name):
        a=record['args']; return a[a.index(name)+1]
    def launch():
        p=run('EDIT', '--edit-only', '--auto-resume', '0', '--allow', 'curl', 'prompt'); assert p.returncode == 0, p.stderr
    cfg=home/'.gemini/config'; cfg.mkdir(parents=True); mcp=cfg/'mcp_config.json'; mcp.write_text('{"other":1,"mcpServers":{"existing":{"command":"keep"}}}')
    def basic():
        launch(); r=latest(); assert flag(r,'--agent') == 'agent-kit-edit-only'; assert json.loads(flag(r,'--settings'))['permissions']['allow'] == ['mcp(agentkit/ask_pm)']; assert r['id']=='EDIT'
    case('edit-only passes agent and mcp rule', basic)
    def prompt():
        s=flag(latest(),'-p'); assert 'No shell' in s and 'ask_pm' in s and 'agent-ask' not in s and 'agent-brief verify' not in s
        p=run('PLAIN','--account','default','--auto-resume','0','prompt'); assert p.returncode == 0, p.stderr
        s=flag(latest(),'-p'); assert 'agent-ask' in s and 'Do not run `git -C`' in s
    case('edit-only prompt has no shell instructions', prompt)
    def files():
        agent=cfg/'agents/agent-kit-edit-only.md'; data=json.loads(mcp.read_text()); assert data['other']==1 and data['mcpServers']['existing']['command']=='keep'; assert pathlib.Path(data['mcpServers']['agentkit']['args'][0]).is_file()
        before=[hashlib.sha256(x.read_bytes()).digest() for x in (agent,mcp)]; launch(); assert before==[hashlib.sha256(x.read_bytes()).digest() for x in (agent,mcp)]
    case('edit-only writes agent file and merges mcp config', files)
    def account():
        acc=home/'.config/agent-kit/agy-accounts/acc9'; token=acc/'.gemini/antigravity-cli/antigravity-oauth-token'; token.parent.mkdir(parents=True); token.write_text('token')
        before={str(p.relative_to(home/'.gemini')): (p.read_bytes() if p.is_file() else None) for p in (home/'.gemini').rglob('*')}
        p=run('ACC','--account','acc9','--edit-only','--auto-resume','0','prompt'); assert p.returncode==0,p.stderr; assert (acc/'.gemini/config/agents/agent-kit-edit-only.md').is_file(); assert latest()['home']==str(acc); assert before=={str(p.relative_to(home/'.gemini')): (p.read_bytes() if p.is_file() else None) for p in (home/'.gemini').rglob('*')}
    case('edit-only uses account home', account)
    def refuses():
        mcp.unlink(); target=root/'target'; target.write_text('{}'); mcp.symlink_to(target); count=len((root/'capture').read_text().splitlines()); p=run('BAD','--account','default','--edit-only','prompt'); assert p.returncode==2 and len((root/'capture').read_text().splitlines())==count
        mcp.unlink(); mcp.write_text('{bad'); p=run('BAD','--account','default','--edit-only','prompt'); assert p.returncode==2 and mcp.read_text()=='{bad'
        mcp.write_text(''); p=run('EMPTY','--account','default','--edit-only','--auto-resume','0','prompt'); assert p.returncode==0,p.stderr
    case('edit-only refuses symlink and bad json', refuses)
    def resume():
        p=run('EDIT','--resume','last','--auto-resume','0','continue'); assert p.returncode==0,p.stderr; r=latest(); assert flag(r,'--agent')=='agent-kit-edit-only' and json.loads(flag(r,'--settings'))['permissions']['allow']==['mcp(agentkit/ask_pm)']
    case('edit-only survives resume', resume)
    server=here/'lib/agy_ask_mcp.py'
    def rpc(messages, e):
        p=subprocess.run(['python3',str(server)],input=''.join(json.dumps(x)+'\n' for x in messages), text=True,capture_output=True,cwd=repo,env=e); assert p.returncode==0,p.stderr; return [json.loads(x) for x in p.stdout.splitlines()]
    def protocol():
        e=env.copy(); e['AGENT_KIT_ASK_ID']='EDIT'; msgs=[{'jsonrpc':'2.0','method':'server/discover','id':1},{'jsonrpc':'2.0','method':'initialize','id':2,'params':{'protocolVersion':'2025-03-26'}},{'jsonrpc':'2.0','method':'notifications/initialized'},{'jsonrpc':'2.0','method':'tools/list','id':3},{'jsonrpc':'2.0','method':'notifications/roots/list_changed'},{'jsonrpc':'2.0','method':'unknown','id':4}]; r=rpc(msgs,e); assert len(r)==4 and r[0]['result']=={} and r[1]['result']['protocolVersion']=='2025-03-26' and r[2]['result']['tools'][0]['name']=='ask_pm' and r[3]['error']['code']==-32601
        assert rpc([{'jsonrpc':'2.0','id':5,'method':'initialize'}],e)[0]['result']['protocolVersion']=='2025-03-26'
        e.pop('AGENT_KIT_ASK_ID'); assert rpc([msgs[3]],e)[0]['result']['tools']==[]
    case('mcp server protocol', protocol)
    def ask():
        askbin=fake/'agent-ask'; askbin.write_text("#!/usr/bin/env python3\nimport os,sys,json\nwith open(os.environ['ASK_CAPTURE'],'a') as f: f.write(json.dumps([sys.argv[1:],os.getcwd()])+'\\n')\nmode=sys.argv[2]\nif mode=='--pending':\n print(os.environ.get('PENDING','')); sys.exit(0 if os.environ.get('PENDING') else 1)\nif mode=='--await':\n if sys.argv[3]=='1' and not os.environ.get('PENDING'): sys.exit(2)\n print('ANSWER-17'); sys.exit(int(os.environ.get('ASK_FAIL','0')))\n") ; askbin.chmod(0o755)
        e=env.copy(); e.update(AGENT_KIT_ASK_ID='EDIT', ASK_CAPTURE=str(root/'ask')); msg={'jsonrpc':'2.0','id':1,'method':'tools/call','params':{'name':'ask_pm','arguments':{'question':'What now?'}}}; r=rpc([msg],e)[0]['result']; assert 'ANSWER-17' in r['content'][0]['text']; calls=[json.loads(x) for x in (root/'ask').read_text().splitlines()]; assert calls==[[['EDIT','--pending'],str(repo)],[['EDIT','--await','1'],str(repo)],[['EDIT','--no-wait','What now?'],str(repo)],[['EDIT','--await','150'],str(repo)]]
        (root/'ask').unlink(); e['PENDING']='What now?'; e['ASK_FAIL']='3'; r=rpc([msg],e)[0]['result']; assert 'call ask_pm again' in r['content'][0]['text'].lower() and not r.get('isError'); assert '--no-wait' not in (root/'ask').read_text()
        e['ASK_FAIL']='1'; assert rpc([msg],e)[0]['result']['isError'] is True
    case('mcp ask_pm uses agent-ask', ask)
    def kept_answer():
        e=env.copy(); e.update(AGENT_KIT_ASK_ID='PRESERVED', ASK_CAPTURE=str(root/'answer-calls'))
        logs=repo/'build/logs'; logs.mkdir(parents=True,exist_ok=True)
        (logs/'PRESERVED.answer').write_text('ANSWER-PRESERVED')
        wrapper=fake/'agent-ask'; wrapper.write_text("#!/usr/bin/env bash\nprintf '%s\\n' \"$*\" >> \"$ASK_CAPTURE\"\nexec \"$REAL_ASK\" \"$@\"\n"); wrapper.chmod(0o755)
        e['REAL_ASK']=str(here/'bin/agent-ask')
        msg={'jsonrpc':'2.0','id':1,'method':'tools/call','params':{'name':'ask_pm','arguments':{'question':'What now?'}}}
        result=rpc([msg],e)[0]['result']; assert result['content'][0]['text']=='ANSWER-PRESERVED'; assert '--no-wait' not in (root/'answer-calls').read_text(); assert not (logs/'PRESERVED.answer').exists()
        (logs/'PRESERVED.answer').unlink(missing_ok=True); (root/'answer-calls').write_text(''); e['AGENT_KIT_ASK_WAIT']='1'
        msg2={'jsonrpc':'2.0','id':2,'method':'tools/call','params':{'name':'ask_pm','arguments':{'question':'Next question?'}}}
        result=rpc([msg2],e)[0]['result']; assert 'ANSWER-PRESERVED' not in result['content'][0]['text'] and 'not answered yet' in result['content'][0]['text']; assert '--no-wait' in (root/'answer-calls').read_text()
    case('mcp keeps answer after ask removed', kept_answer)
    def allow_validation():
        p=run('NOTE','--account','default','--edit-only','--auto-resume','0','prompt'); assert p.returncode==0 and 'edit-only ignores' not in p.stderr, p.stderr
        p=run('NOTE2','--account','default','--edit-only','--allow','curl','--auto-resume','0','prompt'); assert p.returncode==0 and 'edit-only ignores' in p.stderr, p.stderr
        before=(root/'capture').read_text(); p=run('BADALLOW','--account','default','--edit-only','--allow','curl;bad','prompt'); assert p.returncode==2 and 'unsafe --allow' in p.stderr and (root/'capture').read_text()==before
    case('edit-only validates and reports ignored options', allow_validation)
    def await_answer():
        e=env.copy(); e['PATH']=str(here/'bin')+':'+e['PATH']; askcmd=[str(here/'bin/agent-ask'),'WAIT']; logs=repo/'build/logs'
        def call(*args): return subprocess.run(askcmd+list(args),cwd=repo,env=e,text=True,capture_output=True)
        assert call('--no-wait','q').returncode==0
        assert call('--pending').stdout.strip()=='q'
        (logs/'WAIT.answer').write_text('answer')
        p=call('--await','2'); assert p.returncode==0 and p.stdout=='answer' and not (logs/'WAIT.ask').exists() and not (logs/'WAIT.answer').exists()
        assert call('--no-wait','q').returncode==0
        p=call('--await','1'); assert p.returncode==3 and 'NO ANSWER YET' in p.stdout and (logs/'WAIT.ask').exists()
    case('agent-ask await keeps answer', await_answer)
raise SystemExit(bool(fail))
PY
