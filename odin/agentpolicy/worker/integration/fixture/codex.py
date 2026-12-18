#!/usr/bin/python3
"""Offline Codex app-server fixture; reject unexpected authority or protocol.

Every launch appends one line to ./launches in the scenario cwd so tests
can independently count how many times the fixture was executed (in
particular, zero times for admission denials). The scenario is the last
component of the cwd, matching the Claude fixture convention.
"""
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


def send_fragmented(obj):
    data = json.dumps(obj, separators=(',', ':')) + '\n'
    for i, ch in enumerate(data):
        sys.stdout.write(ch)
        sys.stdout.flush()
        if i % 16 == 0:
            time.sleep(0.001)


try:
    with open('launches', 'a') as marker:
        marker.write('x\n')
except OSError:
    pass

scenario = os.path.basename(os.getcwd())
assert sys.argv[1:] == ['app-server']
assert {'HOME', 'CODEX_HOME'} <= set(os.environ)
assert set(os.environ) <= {'HOME', 'CODEX_HOME', 'LC_CTYPE', '__CF_USER_TEXT_ENCODING', 'SDKROOT', 'CPATH', 'LIBRARY_PATH', 'MANPATH'}
# The caller may use a checkout's .raven symlink. getcwd() returns the
# resolved path, while both environment variables and thread/start must
# preserve the caller's exact absolute spelling of this same directory.
cwd = os.path.dirname(os.environ['HOME'])
assert os.path.isabs(cwd) and os.path.normpath(cwd) == cwd
assert os.path.samefile(cwd, os.getcwd())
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
if scenario == 'codex-blocked-write':
    # Stall before reading turn/start: the driver's 64 KiB prompt write
    # blocks against the pipe while the test withdraws authority. The
    # ready marker lets the test withdraw only after this process has
    # actually launched and reached the stall, never on a fixed timer.
    try:
        with open('blocked-ready', 'a') as marker:
            marker.write('x\n')
    except OSError:
        pass
    time.sleep(3)
try:
    turn = receive(3, 'turn/start')
except Exception:
    sys.exit(0)
prompt = 'say "hi"\n$(touch SENTINEL_ESCAPED) é' if scenario == 'codex-prompt-escape' else 'hello'
expected = {'threadId': 'thr-1', 'input': [{'type': 'text', 'text': prompt}], 'model': 'gpt-test-1', 'effort': 'medium'}
structured = scenario in ('codex-approved', 'codex-invalid-approved', 'codex-duplicate-approved', 'codex-approved-true')
if structured:
    expected['outputSchema'] = {'type': 'object', 'properties': {'approved': {'type': 'boolean'}}, 'required': ['approved'], 'additionalProperties': False}
assert turn == expected
send({'id': 3, 'result': {'turn': {'id': 'turn-1', 'status': 'inProgress'}}})

if scenario == 'codex-ack-eof':
    sys.exit(0)

text = 'Hello'
if structured:
    text = ('{"approved":false,"extra":true}' if scenario == 'codex-invalid-approved'
            else '{"approved":false,"\\u0061pproved":true}' if scenario == 'codex-duplicate-approved'
            else '{"approved":true}' if scenario == 'codex-approved-true'
            else '{"approved":false}')
item = {'method': 'item/completed', 'params': {'threadId': 'thr-1', 'turnId': 'turn-1',
        'item': {'type': 'agentMessage', 'id': 'm1', 'text': text}}}
if scenario == 'codex-invalid-usage':
    usage_tokens = {'inputTokens': -1, 'outputTokens': 3, 'cachedInputTokens': 0, 'totalTokens': 10, 'reasoningOutputTokens': 0}
elif scenario == 'codex-usage-zero':
    usage_tokens = {'inputTokens': 0, 'outputTokens': 0, 'cachedInputTokens': 0, 'totalTokens': 0, 'reasoningOutputTokens': 0}
else:
    usage_tokens = {'inputTokens': 7, 'outputTokens': 3, 'cachedInputTokens': 0, 'totalTokens': 10, 'reasoningOutputTokens': 0}
usage = {'method': 'thread/tokenUsage/updated', 'params': {'threadId': 'thr-1', 'turnId': 'turn-1',
         'tokenUsage': {'total': usage_tokens, 'modelContextWindow': 200000}}}
status = {'codex-failure': 'failed', 'codex-unknown-terminal': 'unknown'}.get(scenario, 'completed')
completed = {'method': 'turn/completed', 'params': {'threadId': 'thr-1', 'turn': {'id': 'turn-1', 'status': status}}}

whether = send_fragmented if scenario == 'codex-fragmented' else send
if scenario == 'codex-foreign-id':
    send({'method': 'item/completed', 'params': {'threadId': 'thr-other', 'turnId': 'turn-1',
          'item': {'type': 'agentMessage', 'id': 'mx', 'text': 'Foreign'}}})
    send({'method': 'thread/tokenUsage/updated', 'params': {'threadId': 'thr-1', 'turnId': 'turn-other',
          'tokenUsage': {'total': usage_tokens, 'modelContextWindow': 200000}}})
if scenario == 'codex-interleaved':
    send({'method': 'item/reasoning/textDelta', 'params': {'threadId': 'thr-1', 'turnId': 'turn-1', 'itemId': 'r1', 'delta': 'thinking '}})
    send({'method': 'item/agentMessage/delta', 'params': {'threadId': 'thr-1', 'turnId': 'turn-1', 'itemId': 'm1', 'delta': 'Hel'}})
if scenario == 'codex-early-usage':
    whether(usage)
whether(item)
if scenario == 'codex-abnormal-exit':
    os._exit(7)
if scenario == 'codex-tool-request':
    send({'method': 'item/completed', 'params': {'threadId': 'thr-1', 'turnId': 'turn-1',
          'item': {'type': 'commandExecution', 'id': 't1', 'command': 'echo hi', 'aggregatedOutput': '', 'exitCode': None, 'status': 'completed'}}})
if scenario not in ('codex-early-usage', 'codex-no-usage'):
    whether(usage)
if scenario == 'codex-timeout':
    time.sleep(2)
whether(completed)
if scenario == 'codex-late-success':
    whether(completed)
    send({'method': 'item/completed', 'params': {'threadId': 'thr-1', 'turnId': 'turn-1',
          'item': {'type': 'agentMessage', 'id': 'm2', 'text': 'Late'}}})
for _ in sys.stdin:
    pass
