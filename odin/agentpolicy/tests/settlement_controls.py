#!/usr/bin/env python3
"""Independent observation controls for failed settlement replay; not an acceptance gate."""
import json
from pathlib import Path
import subprocess
import sys

root = Path(__file__).resolve().parents[3]
evidence = root / '.raven' / 'agentpolicy-terra-settlement-controls'
evidence.mkdir(parents=True, exist_ok=True)
binary = evidence / 'replay'
build = subprocess.run(['odin', 'build', 'odin/agentpolicy/replay', '-vet', '-out:' + str(binary)], cwd=root)
if build.returncode:
    sys.exit(build.returncode)
base = dict(phase='Held', charged=False, published=False, spent=False, stopped=False,
            usage=False, unresolved=False, events=0, bytes=0, op='init',
            owner=True, returned=False, valid=False)
dispatch = dict(base, phase='Running', charged=True, op='dispatch')
for action in ('finish_invalid_usage', 'finish_cleanup', 'finish_tool',
               'finish_refusal', 'finish_truncated', 'finish_unverified'):
    finish = dict(dispatch, phase='Done', spent=True, unresolved=True,
                  op=action, returned=True, valid=True)
    for field, wrong in (('published', True), ('usage', True), ('unresolved', False), ('spent', False)):
        trace = {'#meta': {'format': 'ITF', 'source': 'independent settlement control'},
                 'vars': ['s'], 'states': [{'#meta': {'index': i}, 's': state.copy()}
                                           for i, state in enumerate((base, dispatch, finish))]}
        pristine = evidence / f'{action}-{field}-pristine.itf.json'
        mutant = evidence / f'{action}-{field}-mutant.itf.json'
        pristine.write_text(json.dumps(trace))
        trace['states'][-1]['s'][field] = wrong
        mutant.write_text(json.dumps(trace))
        for label, path, expected in (('pristine', pristine, 0), ('mutant', mutant, 1), ('restored', pristine, 0)):
            run = subprocess.run([str(binary), str(path)], cwd=root, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            (evidence / f'{action}-{field}-{label}.log').write_text(run.stdout + f'\nexit {run.returncode}\n')
            print(action, field, label, 'exit', run.returncode, flush=True)
            if run.returncode != expected or (label == 'mutant' and (f'step 2 action {action} kind STATE_MISMATCH' not in run.stdout or f'field {field}:' not in run.stdout)):
                sys.exit(1)
print('Settlement observation controls passed; this is not an acceptance gate.')
