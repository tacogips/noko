#!/usr/bin/env python3
"""Independent partial replay control. Exit nonzero until the R4 gate is complete."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
from odin_paths import build_dir


def main():
    os.chdir(ROOT)
    evidence = ROOT / '.raven' / 'agentpolicy-check'
    evidence.mkdir(parents=True, exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix='control.', dir=evidence))
    # Resolve before any possible HOME change; only this private directory is removed.
    root = build_dir(ROOT)
    results = []
    with tempfile.TemporaryDirectory(prefix='run.', dir=root) as scratch:
        env = dict(os.environ, TMPDIR=scratch, TMP=scratch, TEMP=scratch)
        def run(name, args):
            result = subprocess.run(args, env=env, stdout=subprocess.PIPE,
                                    stderr=subprocess.STDOUT, text=True)
            log = work / (name + '.log')
            log.write_text('$ ' + ' '.join(map(str, args)) + '\n' + result.stdout +
                           '\nexit ' + str(result.returncode) + '\n')
            print(name, 'exit', result.returncode, 'log', log, flush=True)
            return result

        comparison = run('assessment', [
            sys.executable, '-B', 'odin/agentpolicy/tests/assessment/check.py', str(work / 'vectors')])
        if comparison.returncode or not all(
            f'{mode}: matched 1080 assessments and 160 settlements' in comparison.stdout.splitlines()
            for mode in ('none', 'speed')
        ):
            print('FAIL: incomplete Lean/Odin assessment and settlement comparison')
            return 1
        print('Lean/Odin assessment and settlement comparisons passed in both modes', flush=True)

        binary = work / 'replay'
        built = run('build', ['odin', 'build', 'odin/agentpolicy/replay', '-vet', '-out:' + str(binary)])
        if built.returncode != 0:
            return 1
        base = {'phase': 'Held', 'charged': False, 'published': False,
                'spent': False, 'stopped': False, 'op': 'init', 'owner': True,
                'returned': False, 'valid': False}
        dispatch = dict(base, phase='Running', charged=True, op='dispatch')
        success = dict(dispatch, phase='Done', published=True, spent=True,
                       op='finish', returned=True, valid=True)
        stop = dict(base, phase='Stopping', stopped=True, op='stop')
        final_stop = dict(dispatch, phase='Done', spent=True, stopped=True,
                          op='finish_stopped', returned=True, valid=True)
        full_base = dict(base, events=0, bytes=0, usage=False, unresolved=False)
        full_dispatch = dict(full_base, phase='Running', charged=True, op='dispatch')
        event = dict(full_dispatch, op='event', events=1, bytes=1048576)
        usage = dict(full_dispatch, phase='Done', spent=True, published=True,
                     usage=True, op='finish_usage', returned=True, valid=True)
        unknown = dict(full_dispatch, phase='Done', spent=True, published=True,
                       unresolved=True, op='finish_unknown', returned=True, valid=True)
        cases = [
            ('phase', [base, dispatch], 'phase', 'Held', 'Held', 'Running'),
            ('charged', [base, dispatch], 'charged', False, 'false', 'true'),
            ('published', [base, dispatch, success], 'published', False, 'false', 'true'),
            ('spent', [base, dispatch, success], 'spent', False, 'false', 'true'),
            ('stopped', [base, stop], 'stopped', False, 'false', 'true'),
            ('final-stop-stopped', [base, dispatch, final_stop], 'stopped', False, 'false', 'true'),
            ('final-stop-published', [base, dispatch, final_stop], 'published', True, 'true', 'false'),
            ('events', [full_base, full_dispatch, event], 'events', 0, '0', '1'),
            ('bytes', [full_base, full_dispatch, event], 'bytes', 0, '0', '1048576'),
            ('usage', [full_base, full_dispatch, usage], 'usage', False, 'false', 'true'),
            ('unresolved', [full_base, full_dispatch, unknown], 'unresolved', False, 'false', 'true'),
        ]
        for name, states, field, wrong, expected, actual in cases:
            trace = {'#meta': {'format': 'ITF', 'source': 'independent control'},
                     'vars': ['s'], 'states': [
                         {'#meta': {'index': i}, 's': dict(state)}
                         for i, state in enumerate(states)]}
            clean = work / (name + '-pristine.itf.json')
            mutant = work / (name + '-mutant.itf.json')
            clean.write_text(json.dumps(trace))
            trace['states'][-1]['s'][field] = wrong
            mutant.write_text(json.dumps(trace))
            first = run(name + '-pristine', [str(binary), str(clean)])
            bad = run(name + '-mutant', [str(binary), str(mutant)])
            last = run(name + '-restored', [str(binary), str(clean)])
            step = len(states) - 1
            action = states[-1]['op']
            exact = (f'step {step} action {action} kind STATE_MISMATCH' in bad.stdout and
                     f'field {field}: expected {expected} actual {actual}' in bad.stdout)
            results.append(first.returncode == 0 and bad.returncode == 1 and exact and last.returncode == 0)
    print('replay control:', 'PASS' if all(results) else 'FAIL')
    # A partial control must never masquerade as the independent acceptance gate.
    print('FAIL: remaining policy differentials, complete allocation-failure coverage, '
          'worker fixtures, full model/replay and remaining negative controls are not implemented.')
    return 1


if __name__ == '__main__':
    sys.exit(main())
