#!/usr/bin/python3
"""Synthetic, offline app-server for Noko route integration tests."""
import json
import os
from pathlib import Path
import signal
import sys
import time

cwd = Path.cwd()
scenario = cwd.name
home = cwd / 'home'
marker = cwd.parent / 'events'

def record(event):
    with marker.open('a') as f:
        f.write(json.dumps(event) + '\n')

def recv(method, ident):
    line = sys.stdin.readline()
    if not line:
        sys.exit(0)
    obj = json.loads(line)
    assert obj.get('method') == method and obj.get('id') == ident, obj
    return obj.get('params', {})

def send(obj):
    print(json.dumps(obj, separators=(',', ':')), flush=True)

record({'launch': os.getpid()})
assert sys.argv[1:] == ['app-server']
assert os.environ['HOME'] == os.environ['CODEX_HOME'] == str(home)
assert set(os.environ) <= {'HOME', 'CODEX_HOME', 'LC_CTYPE', '__CF_USER_TEXT_ENCODING', '__PYVENV_LAUNCHER__', 'PYTHONUTF8', 'PYTHONCOERCECLOCALE'}
if scenario == 'startup-timeout':
    time.sleep(10)
assert recv('initialize', 1)['clientInfo']['name'] == 'miko'
send({'id': 1, 'result': {'codexHome': str(home)}})
recv('initialized', None)
thread = recv('thread/start', 2)
# Without --model and without a configured default, neither request names a model.
model = {} if scenario == 'unnamed' else {'model': 'gpt-test-1'}
assert thread['cwd'] == str(cwd) and {k: v for k, v in thread.items() if k == 'model'} == model
assert thread['sandbox'] == 'read-only' and thread['approvalPolicy'] == 'never'
assert thread['config']['web_search'] == 'disabled' and thread['config']['mcp_servers'] == {}
send({'id': 2, 'result': {'thread': {'id': 'thr-1'}}})
turn = recv('turn/start', 3)
record({'turn': turn})
assert turn == {'threadId': 'thr-1', 'input': [{'type': 'text', 'text': 'hello'}], **model, 'effort': scenario if scenario in ('none', 'low', 'high', 'xhigh', 'max') else 'medium'}
send({'id': 3, 'result': {'turn': {'id': 'turn-1', 'status': 'inProgress'}}})
send({'method': 'item/agentMessage/delta', 'params': {'threadId': 'thr-1', 'turnId': 'turn-1', 'itemId': 'm1', 'delta': 'Hello'}})
if scenario in ('interrupt', 'deadline-interrupt'):
    interrupt = recv('turn/interrupt', 4)
    assert interrupt == {'threadId': 'thr-1', 'turnId': 'turn-1'}, interrupt
    record({'interrupt': interrupt})
    send({'id': 4, 'result': {}})
    if scenario == 'deadline-interrupt':
        send({'method': 'item/completed', 'params': {'threadId': 'thr-1', 'turnId': 'turn-1', 'item': {'type': 'agentMessage', 'id': 'm1', 'text': 'late output'}}})
    send({'method': 'turn/completed', 'params': {'threadId': 'thr-1', 'turn': {'id': 'turn-1', 'status': 'interrupted'}}})
    for line in sys.stdin:
        pass
    sys.exit(0)
if scenario in ('turn-timeout', 'ignore-interrupt'):
    if scenario == 'ignore-interrupt':
        signal.signal(signal.SIGINT, signal.SIG_IGN)
    time.sleep(10)
if scenario != 'interrupted':
    text = 'P' * 131072 if scenario == 'partial' else 'Hello'
    send({'method': 'item/completed', 'params': {'threadId': 'thr-1', 'turnId': 'turn-1', 'item': {'type': 'agentMessage', 'id': 'm1', 'text': text}}})
send({'method': 'turn/completed', 'params': {'threadId': 'thr-1', 'turn': {'id': 'turn-1', 'status': 'interrupted' if scenario == 'interrupted' else 'failed' if scenario == 'failed' else 'completed'}}})
for line in sys.stdin:
    pass
