#!/usr/bin/env python3
"""Export replay cases from Quint ITF; no production behavior is modeled here."""
from __future__ import annotations

import argparse
import copy
import json
import os
from pathlib import Path
import subprocess
import time
import re

MODEL = Path('tests/usage_route/UsageRoute.qnt')


def replay(runner, path, mutation=None):
    result = subprocess.run([str(runner), str(path)], text=True, capture_output=True)
    if mutation is None:
        if result.returncode:
            raise RuntimeError(f'{runner}: pristine replay failed\n{result.stdout}{result.stderr}')
    else:
        field, step = mutation
        diagnostic = result.stdout + result.stderr
        if result.returncode != 1 or not re.search(
            rf'(?m)^step {step} {field} mismatch:', diagnostic
        ):
            raise RuntimeError(f'{runner}: expected exit 1 and step {step} {field} mismatch; '
                               f'got exit {result.returncode}\n{diagnostic}')


def mutations(cases):
    for field in ('effects', 'presence'):
        corrupt = copy.deepcopy(cases)
        changed = False
        for group in ('directed', 'seeded'):
            for case in corrupt[group]:
                for step, state in enumerate(case['expected']):
                    if field == 'effects' and 'usage' in state['effects'] and 'answer' in state['effects']:
                        state['effects'].reverse()
                        changed = True
                        break
                    if field == 'presence' and state['row'] and state['presence'] == 'present' and state['value'] == 0:
                        state['presence'] = 'unknown'
                        changed = True
                        break
                if changed:
                    break
            if changed:
                break
        if not changed:
            raise RuntimeError(f'no trace suitable for {field} mutation')
        yield field, step, corrupt


def decode(value):
    if isinstance(value, list):
        return [decode(item) for item in value]
    if isinstance(value, dict):
        if set(value) == {'#bigint'}:
            return int(value['#bigint'])
        return {key: decode(item) for key, item in value.items() if key != '#meta'}
    return value


def export(path):
    trace = json.loads(path.read_text())
    if trace.get('#meta', {}).get('format') != 'ITF':
        raise ValueError(f'{path}: expected Quint ITF')
    states = trace['states']
    if not states or states[0]['op'] != 'init':
        raise ValueError(f'{path}: missing initial state')
    return {
        'source': path.name,
        'inputs': [{'op': row['op'], 'input': decode(row['input'])} for row in states],
        'expected': [decode(row['state']) for row in states],
    }


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--seed', default='5162887')
    parser.add_argument('--output', type=Path)
    args = parser.parse_args()
    base = Path(os.environ.get('RAVEN_RUN_DIR', '.raven'))
    output = args.output or base / f'usage-replay-{time.time_ns()}'
    output.mkdir(parents=True, exist_ok=False)
    directed = output / 'directed'
    seeded = output / 'seeded'
    directed.mkdir()
    seeded.mkdir()
    commands = [
        ['quint', 'test', str(MODEL), '--backend', 'rust', '--match', '_run$',
         '--out-itf', str(directed / '{test}-{seq}.itf.json')],
        ['quint', 'run', str(MODEL), '--backend', 'rust', '--init', 'init', '--step', 'step',
         '--invariant', 'invariant', '--seed', args.seed, '--max-samples', '100',
         '--n-traces', '100', '--max-steps', '12', '--out-itf', str(seeded / '{seq}.itf.json')],
    ]
    for command in commands:
        subprocess.run(command, check=True)
    cases = {}
    for name, directory in [('directed', directed), ('seeded', seeded)]:
        traces = sorted(directory.glob('*.itf.json'))
        if not traces:
            raise RuntimeError(f'Quint emitted no {name} ITF traces')
        cases[name] = [export(path) for path in traces]
    if len(cases['seeded']) != 100:
        raise RuntimeError(f'expected 100 seeded traces, got {len(cases["seeded"])}')
    named = set(re.findall(r'(?m)^\s*run\s+(\w+_run)\s*=', MODEL.read_text()))
    emitted = {case['source'].rsplit('-', 1)[0] for case in cases['directed']}
    missing = named - emitted
    if not named or missing:
        raise RuntimeError(f'missing directed traces: {sorted(missing)}')
    cases = {'seed': args.seed, **cases}
    pristine = output / 'replay.json'
    pristine.write_text(json.dumps(cases, indent=2) + '\n')
    runners = []
    for mode in ('none', 'speed'):
        runner = output / f'runner-{mode}'
        subprocess.run(['odin', 'build', 'tests/usage_route/replay_runner', '-vet', f'-o:{mode}', f'-out:{runner}'], check=True)
        runners.append(runner)
    for runner in runners:
        replay(runner, pristine)
        for field, step, corrupt in mutations(cases):
            path = output / f'mutated-{field}.json'
            path.write_text(json.dumps(corrupt, indent=2) + '\n')
            replay(runner, path, (field, step))
        replay(runner, pristine)
    print(f'Exported {len(cases["directed"])} directed and {len(cases["seeded"])} seeded traces to {output}')


if __name__ == '__main__':
    main()
