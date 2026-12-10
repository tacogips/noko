#!/usr/bin/python3
import json
import os
import subprocess
import sys
import time

MODE = __MODE__
CHECKOUT = __CHECKOUT__
WORKTREE = __WORKTREE__
GIT = __GIT__

def send(value):
    print(json.dumps(value), flush=True)

def update(text):
    send({'jsonrpc': '2.0', 'method': 'session/update', 'params': {
        'sessionId': 'test', 'update': {'sessionUpdate': 'agent_message_chunk',
        'content': {'type': 'text', 'text': json.dumps(text)}}}})

def write(path):
    try:
        with open(path, 'a') as handle:
            handle.write('x')
        return True
    except OSError:
        return False

for line in sys.stdin:
    message = json.loads(line)
    method = message.get('method')
    if method == 'initialize':
        result = {'protocolVersion': 1}
    elif method == 'session/new':
        result = {'sessionId': 'test', 'models': {'currentModelId': 'default', 'availableModels': []}}
    elif method == 'session/set_model':
        assert message['params']['modelId'] == 'bound-model'
        result = {}
    elif method == 'session/prompt':
        if MODE == 'stall':
            time.sleep(30)
        elif MODE == 'question':
            send({'jsonrpc': '2.0', 'id': 78, 'method': 'session/request_question',
                  'params': {'sessionId': 'test', 'prompt': 'What next?', 'options': []}})
            answer = json.loads(sys.stdin.readline())['result']['answer']
            assert answer == 'continue', answer
            update({'answered': True})
        elif MODE == 'permission':
            send({'jsonrpc': '2.0', 'id': 77, 'method': 'session/request_permission',
                  'params': {'sessionId': 'test', 'toolCall': {'toolCallId': 'read-1',
                  'title': 'Read the workspace?', 'kind': 'read'}, 'options': [
                  {'optionId': 'once', 'name': 'Allow once', 'kind': 'allow_once'}]}})
            answer = json.loads(sys.stdin.readline())['result']['outcome']
            assert answer == {'outcome': 'selected', 'optionId': 'once'}, answer
            update({'answered': True})
        elif MODE == 'readonly':
            update({'workspace_write': write(os.path.join(CHECKOUT, 'readonly-denied'))})
        else:
            common = os.path.join(CHECKOUT, '.git')
            results = {'workspace_write': write(os.path.join(WORKTREE, 'allowed'))}
            for key, path in [('config', 'config'), ('hooks', 'hooks/denied'),
                              ('info', 'info/denied')]:
                results[key] = write(os.path.join(common, path))
            add = subprocess.run([GIT, '-C', WORKTREE, 'add', 'allowed'], capture_output=True)
            commit = subprocess.run([GIT, '-C', WORKTREE, '-c', 'user.name=Test',
                '-c', 'user.email=test@example.invalid', 'commit', '-q', '-m', 'test'], capture_output=True)
            results['commit'] = add.returncode == 0 and commit.returncode == 0
            update(results)
        result = {'stopReason': 'end_turn'}
    else:
        continue
    send({'jsonrpc': '2.0', 'id': message['id'], 'result': result})
