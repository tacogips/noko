import json
import hashlib
from pathlib import Path
import sys

envelope = json.load(sys.stdin)
metadata = envelope['input']['_rielaInput']
session = metadata['workflowExecutionId']
if not isinstance(session, str) or not session:
    raise ValueError('missing workflow execution identity')
messages = metadata['messages']
if len(messages) != 1:
    raise ValueError('expected one direct proof failure')
message = messages[0]
step = message.get('fromStepId')
payload = message.get('payload')
if (message.get('deliveryKind') != 'direct' or message.get('lifecycleStatus') != 'delivered'
        or message.get('workflowExecutionId') != session
        or message.get('toStepId') != 'proof-handoff'
        or step not in ('proof-gate', 'proof-recheck', 'verify')
        or not isinstance(payload, dict)):
    raise ValueError('invalid proof failure message')
if step == 'verify':
    valid = payload.get('proofFailed') is True and payload.get('passed') is False
    gate = 'verify'
else:
    gate = 'record' if step == 'proof-gate' else 'recheck'
    valid = (payload.get('passed') is False and payload.get('restartRevision') is True
             and payload.get('gate') == gate and payload.get('workflowExecutionId') == session)
log = payload.get('log')
if not valid or not isinstance(log, str) or not Path(log).is_file():
    raise ValueError('invalid proof failure evidence')
print(json.dumps({'accepted': False, 'restartRevision': True,
                  'workflowExecutionId': session, 'gate': gate, 'log': log,
                  'logSha256': hashlib.sha256(Path(log).read_bytes()).hexdigest()}))
