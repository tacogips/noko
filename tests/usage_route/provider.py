"""Disposable offline provider; the work directory selects the protocol case."""
import json
import os
import signal
from pathlib import Path
import sys
import time

work = Path.cwd()
provider, scenario = work.name.split('-', 1)
home = work / 'home'
# Synthetic diagnostic canary must never escape the provider boundary.
print('provider-stderr-canary', file=sys.stderr, flush=True)
expected_env = {'HOME': str(home)}
if provider == 'claude':
    expected_env['PATH'] = '/usr/bin:/bin'
else:
    expected_env['CODEX_HOME'] = str(home)
# Python and macOS can add these at interpreter startup, after the adapter
# has supplied the child environment.  Keep rejecting every other extra key.
observed_env = dict(os.environ)
for key in ('LC_CTYPE', '__CF_USER_TEXT_ENCODING', '__PYVENV_LAUNCHER__'):
    observed_env.pop(key, None)
with (work.parent / 'events').open('a') as f:
    f.write(json.dumps({'pid': os.getpid(), 'argv': sys.argv[1:], 'env': observed_env, 'cwd': str(work)}) + '\n')
assert observed_env == expected_env, observed_env

def send(value):
    print(json.dumps(value, separators=(',', ':')), flush=True)

def recv(method, ident):
    value = json.loads(sys.stdin.readline())
    assert value.get('method') == method and value.get('id') == ident, value
    return value.get('params', {})

def delay_if_requested():
    # Receipt of the request/turn handshake, before entering the active wait.
    (work.parent / 'active').write_text('ready')
    if scenario in ('timeout', 'delayed', 'active', 'signal', 'cleanup-failure', 'ignore-term'):
        if scenario in ('cleanup-failure', 'ignore-term'):
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
        time.sleep(30)

if provider == 'claude':
    assert os.environ['HOME'] == str(home)
    assert sys.argv[1:] == ['-p', '--input-format', 'stream-json', '--output-format', 'stream-json', '--verbose', '--include-partial-messages', '--tools', '', '--permission-mode', 'dontAsk', '--disable-slash-commands', '--strict-mcp-config', '--mcp-config', '{"mcpServers":{}}', '--no-session-persistence']
    request = json.loads(sys.stdin.readline())
    assert request['message']['content'][0]['text'] in ('hello', '--usage')
    send({'type': 'system', 'subtype': 'init', 'session_id': 'private-session', 'model': 'fixture'})
    if scenario == 'failure':
        sys.exit(1)
    delay_if_requested()
    result = {'type': 'result', 'subtype': 'success', 'is_error': False, 'session_id': 'private-session', 'result': 'x' * 262144 if scenario == 'stalled' else 'ok', 'stop_reason': 'end_turn'}
    if scenario != 'missing':
        result['usage'] = {'input_tokens': 0, 'cache_creation_input_tokens': 0, 'cache_read_input_tokens': 0} if scenario == 'zero' else {'input_tokens': 4, 'cache_creation_input_tokens': 3, 'cache_read_input_tokens': 2}
        # Finite and accepted by the provider parser, but too large for u64
        # nanodollars in the ledger (the limit is about 18.4 billion USD).
        result['total_cost_usd'] = 20000000000.0 if scenario == 'overflow' else (0 if scenario == 'zero' else 0.25)
    if scenario == 'sparse':
        send({'type': 'assistant', 'session_id': 'private-session', 'message': {
            'role': 'assistant', 'content': [], 'usage': {
                'input_tokens': 4, 'cache_creation_input_tokens': 3,
                'cache_read_input_tokens': 2, 'output_tokens': 5}}})
        result['usage'] = {'output_tokens': 0}
        result.pop('total_cost_usd', None)
    if scenario in ('malformed-count', 'invalid-count'):
        result['usage']['input_tokens'] = -1
    if scenario in ('malformed-terminal', 'invalid-terminal'):
        result['is_error'] = 'false'
    send(result)
    if scenario in ('repeat-terminal', 'duplicate-terminal'):
        send(result)
else:
    assert sys.argv[1:] == ['app-server']
    assert os.environ['HOME'] == os.environ['CODEX_HOME'] == str(home)
    assert recv('initialize', 1)['clientInfo']['name'] == 'miko'
    send({'id': 1, 'result': {'codexHome': str(home)}})
    recv('initialized', None)
    thread = recv('thread/start', 2)
    assert thread['cwd'] == str(work) and thread['model'] == 'gpt-test-1'
    assert thread['sandbox'] == 'read-only' and thread['approvalPolicy'] == 'never'
    assert thread['config']['web_search'] == 'disabled' and thread['config']['mcp_servers'] == {}
    send({'id': 2, 'result': {'thread': {'id': 'private-thread'}}})
    turn = recv('turn/start', 3)
    assert turn['threadId'] == 'private-thread' and turn['input'][0]['text'] in ('hello', '--usage')
    send({'id': 3, 'result': {'turn': {'id': 'private-turn', 'status': 'inProgress'}}})
    if scenario == 'failure':
        sys.exit(1)
    delay_if_requested()
    if scenario != 'missing':
        for count in (10, 7):
            value = 0 if scenario == 'zero' else count
            tokens = {'inputTokens': value, 'outputTokens': 0 if scenario == 'zero' else 3, 'cachedInputTokens': 0, 'totalTokens': 0 if scenario == 'zero' else 42, 'reasoningOutputTokens': 0 if scenario == 'zero' else 1}
            usage = {'total': tokens, 'modelContextWindow': 0 if scenario == 'zero' else 200000}
            if scenario == 'sparse' and count == 7:
                usage = {'total': {'totalTokens': 0}}
            if scenario in ('malformed-count', 'invalid-count') and count == 7:
                usage['total']['inputTokens'] = -1
            send({'method': 'thread/tokenUsage/updated', 'params': {'threadId': 'private-thread', 'turnId': 'private-turn', 'tokenUsage': usage}})
    send({'method': 'item/completed', 'params': {'threadId': 'private-thread', 'turnId': 'private-turn', 'item': {'type': 'agentMessage', 'id': 'm1', 'text': 'ok'}}})
    terminal = {'method': 'turn/completed', 'params': {'threadId': 'private-thread', 'turn': {'id': 'private-turn', 'status': 'completed'}}}
    if scenario in ('malformed-terminal', 'invalid-terminal'):
        terminal['params']['turn']['status'] = 7
    send(terminal)
    if scenario in ('repeat-terminal', 'duplicate-terminal'):
        send(terminal)
    for line in sys.stdin:
        pass
