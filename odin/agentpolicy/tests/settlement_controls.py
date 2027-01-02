#!/usr/bin/env python3
"""Independent observation controls for failed settlement replay; not an acceptance gate.

Usage: settlement_controls.py [evidence-dir]
"""
import json
from pathlib import Path
import subprocess
import sys
sys.path.append(str(Path(__file__).resolve().parents[3] / "scripts"))
import check_modes  # noqa: E402

root = Path(__file__).resolve().parents[3]
evidence = Path(sys.argv[1]) if len(sys.argv) > 1 else root / '.raven' / 'agentpolicy-terra-settlement-controls'
evidence.mkdir(parents=True, exist_ok=True)
binary = evidence / 'replay'
build = subprocess.run(['odin', 'build', 'odin/agentpolicy/replay', *check_modes.plain(), '-vet', '-out:' + str(binary)], cwd=root)
if build.returncode:
    sys.exit(build.returncode)
BASE = dict(phase='Idle', grant_state='Fresh', charged=False, published=False, spent=False,
            usage=False, unresolved=False, cleanup_failed=False, cause='None', verdict='None',
            accepted=True, events=0, bytes=0, dispatches=0, finishes=0, stutter_ok=True,
            op='init', owner=1, serial=42, returned=False, valid=False, nbytes=0)
BEGIN = dict(BASE, phase='Held', grant_state='Held', op='begin')
DISP = dict(BEGIN, phase='Running', charged=True, dispatches=1, op='dispatch')
VERDICTS = {
    'finish_invalid_usage': ('Invalid_Usage', 'Ok'),
    'finish_cleanup': ('Cleanup_Failed', 'Ok'),
    'finish_tool': ('Tool_Stop', 'Refused'),
    'finish_refusal': ('Refused', 'Truncated'),
    'finish_truncated': ('Truncated', 'Refused'),
    'finish_unverified': ('Unverified', 'Ok'),
}
for action, (verdict, wrong_verdict) in VERDICTS.items():
    finish = dict(DISP, phase='Done', grant_state='Spent', spent=True, unresolved=True,
                  finishes=1, verdict=verdict, cleanup_failed=(action == 'finish_cleanup'),
                  op=action, returned=True, valid=True)
    controls = (('published', True), ('usage', True), ('unresolved', False), ('spent', False),
                ('verdict', wrong_verdict), ('cause', 'Timeout'),
                ('cleanup_failed', action != 'finish_cleanup'))
    for field, wrong in controls:
        trace = {'#meta': {'format': 'ITF', 'source': 'independent settlement control'},
                 'vars': ['s'], 'states': [{'#meta': {'index': i}, 's': state.copy()}
                                           for i, state in enumerate((BASE, BEGIN, DISP, finish))]}
        pristine = evidence / f'{action}-{field}-pristine.itf.json'
        mutant = evidence / f'{action}-{field}-mutant.itf.json'
        pristine.write_text(json.dumps(trace))
        trace['states'][-1]['s'][field] = wrong
        mutant.write_text(json.dumps(trace))
        for label, path, expected in (('pristine', pristine, 0), ('mutant', mutant, 1), ('restored', pristine, 0)):
            run = subprocess.run([str(binary), str(path)], cwd=root, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            (evidence / f'{action}-{field}-{label}.log').write_text(run.stdout + f'\nexit {run.returncode}\n')
            print(action, field, label, 'exit', run.returncode, flush=True)
            if run.returncode != expected or (label == 'mutant' and (f'step 3 action {action} kind STATE_MISMATCH' not in run.stdout or f'field {field}:' not in run.stdout)):
                sys.exit(1)
print('Settlement observation controls passed; this is not an acceptance gate.')
