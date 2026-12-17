#!/usr/bin/python3
"""Offline Codex app-server fixture; reject unexpected authority or protocol."""
import json
import os
import sys
import time


def receive(expected_id, method):
    obj = json.loads(sys.stdin.readline())
    assert obj.get('id') == expected_id and obj.get('method') == method
    return obj['params']


def send(obj):
    print(json.dumps(obj, separators=(',', ':')), flush=True)


assert sys.argv[1:] == ['app-server']
assert {'HOME', 'CODEX_HOME'} <= set(os.environ)
assert set(os.environ) <= {'HOME', 'CODEX_HOME', 'LC_CTYPE', '__CF_USER_TEXT_ENCODING', 'SDKROOT', 'CPATH', 'LIBRARY_PATH', 'MANPATH'}
cwd = os.getcwd()
assert os.environ['HOME'] == cwd + '/home'
assert os.environ['CODEX_HOME'] == cwd + '/codex-home'
assert receive(1, 'initialize')['clientInfo']['name'] == 'miko'
send({'id': 1, 'result': {'codexHome': os.environ['CODEX_HOME']}})
receive(None, 'initialized')
thread = receive(2, 'thread/start')
assert thread['cwd'] == cwd and thread['model'] == 'gpt-test-1'
assert thread['sandbox'] == 'read-only' and thread['approvalPolicy'] == 'never'
assert thread['config']['web_search'] == 'disabled' and thread['config']['mcp_servers'] == {}
send({'id': 2, 'result': {'thread': {'id': 'thr-1'}}})
turn = receive(3, 'turn/start')
expected = {'threadId': 'thr-1', 'input': [{'type': 'text', 'text': 'hello'}], 'model': 'gpt-test-1'}
structured = os.path.basename(cwd) in ('codex-approved', 'codex-invalid-approved', 'codex-duplicate-approved', 'codex-approved-true')
if structured:
    expected['outputSchema'] = {'type': 'object', 'properties': {'approved': {'type': 'boolean'}}, 'required': ['approved'], 'additionalProperties': False}
assert turn == expected
send({'id': 3, 'result': {'turn': {'id': 'turn-1', 'status': 'inProgress'}}})
send({'method': 'item/completed', 'params': {'threadId': 'thr-1', 'turnId': 'turn-1', 'item': {'type': 'agentMessage', 'id': 'm1', 'text': ('{"approved":false,"extra":true}' if os.path.basename(cwd) == 'codex-invalid-approved' else '{"approved":false,"\\u0061pproved":true}' if os.path.basename(cwd) == 'codex-duplicate-approved' else '{"approved":true}' if os.path.basename(cwd) == 'codex-approved-true' else '{"approved":false}') if structured else 'Hello'}}})
if os.path.basename(cwd) == 'codex-timeout':
    time.sleep(2)
input_tokens = -1 if os.path.basename(cwd) == 'codex-invalid-usage' else 7
send({'method': 'thread/tokenUsage/updated', 'params': {'threadId': 'thr-1', 'turnId': 'turn-1', 'tokenUsage': {'total': {'inputTokens': input_tokens, 'outputTokens': 3, 'cachedInputTokens': 0, 'totalTokens': 10, 'reasoningOutputTokens': 0}, 'modelContextWindow': 200000}}})
status = {'codex-failure': 'failed', 'codex-unknown-terminal': 'unknown'}.get(os.path.basename(cwd), 'completed')
send({'method': 'turn/completed', 'params': {'threadId': 'thr-1', 'turn': {'id': 'turn-1', 'status': status}}})
for _ in sys.stdin:
    pass
