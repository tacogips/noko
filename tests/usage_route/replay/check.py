#!/usr/bin/env python3
"""Export replay cases from Quint ITF; no production behavior is modeled here."""
from __future__ import annotations

import argparse
import copy
import hashlib
import json
import os
from pathlib import Path
import subprocess
import time
import re
import sys
sys.path.append(str(Path(__file__).resolve().parents[3] / "scripts"))
import check_modes  # noqa: E402

MODEL = Path('tests/usage_route/UsageRoute.qnt')
SEED = '5162887'


def require_current_seed(seed):
    """Fail when the task body or the CLI mutation order uses another seed."""
    task = Path('mise.toml').read_text().split('[tasks."test:usage-route"]', 1)[1].split('\n[tasks.', 1)[0]
    seeds = set(re.findall(r'--seed (\d+)', task))
    seeds |= set(re.findall(r'Random\((\d+)\)', Path('tests/usage_route/check.py').read_text()))
    if seeds != {seed}:
        raise RuntimeError(f'stale or mixed seeds {sorted(seeds)} for {seed}')


def replay(runner, path, mutation=None):
    result = subprocess.run([str(runner), str(path)], text=True, capture_output=True)
    if mutation is None:
        if result.returncode:
            raise RuntimeError(f'{runner}: pristine replay failed\n{result.stdout}{result.stderr}')
    else:
        field, step = mutation
        diagnostic = (result.stdout + result.stderr).splitlines()
        # The first diagnostic must name the corrupted step and field.
        if result.returncode != 1 or not diagnostic or not re.match(
            rf'step {step} {field} mismatch: got .+ expected .+$', diagnostic[0]
        ):
            raise RuntimeError(f'{runner}: expected exit 1 and step {step} {field} mismatch first; '
                               f'got exit {result.returncode}\n{diagnostic}')


def other_value(options, current):
    return next(option for option in options if option != current)


# Each field has a predicate for a state where the corruption is meaningful and
# a corruption that changes exactly that field. Presence turns an explicit zero
# into unknown and value alters a nonzero count.
FIELD_CORRUPTIONS = {
    'phase': (lambda s: True, lambda s: s.update(phase=other_value(('ready', 'running', 'report', 'done'), s['phase']))),
    'stop': (lambda s: True, lambda s: s.update(stop=other_value(('none', 'completed', 'cancelled', 'unverified', 'output_failed'), s['stop']))),
    'launches': (lambda s: True, lambda s: s.update(launches=s['launches'] + 1)),
    'row': (lambda s: True, lambda s: s.update(row=not s['row'])),
    'presence': (lambda s: s['row'] and s['presence'] == 'present' and s['value'] == 0,
                 lambda s: s.update(presence='unknown')),
    'value': (lambda s: s['presence'] == 'present' and s['value'] > 0,
              lambda s: s.update(value=s['value'] + 1)),
    'seals': (lambda s: s['seals'] == 1, lambda s: s.update(seals=0)),
    'exit': (lambda s: True, lambda s: s.update(exit=s['exit'] + 1)),
    'effects': (lambda s: 'usage' in s['effects'] and 'answer' in s['effects'],
                lambda s: s['effects'].reverse()),
}


def corrupt_one(cases, group, field):
    """Copy the cases with one expected field changed in the first fitting state of a group."""
    suitable, corrupt = FIELD_CORRUPTIONS[field]
    mutated = copy.deepcopy(cases)
    for case, original in zip(mutated[group], cases[group]):
        for step, state in enumerate(case['expected']):
            if suitable(state):
                corrupt(state)
                changed = [key for key in state if state[key] != original['expected'][step][key]]
                if changed != [field]:
                    raise RuntimeError(f'{field} corruption changed {changed}')
                return step, mutated
    raise RuntimeError(f'no {group} state suitable for {field} corruption')


def mutations(cases):
    for field in FIELD_CORRUPTIONS:
        for group in ('directed', 'seeded'):
            step, corrupt = corrupt_one(cases, group, field)
            yield f'{group}-{field}', field, step, corrupt


def witnesses(cases):
    """Corrupt the last step of each directed witness alone, so each must be reached."""
    for index, case in enumerate(cases['directed']):
        corrupt = copy.deepcopy(cases)
        corrupt['directed'] = [corrupt['directed'][index]]
        corrupt['seeded'] = corrupt['seeded'][:1]
        step = len(case['expected']) - 1
        corrupt['directed'][0]['expected'][step]['exit'] += 1
        yield case['source'], step, corrupt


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
    parser.add_argument('--seed', default=SEED)
    parser.add_argument('--output', type=Path)
    args = parser.parse_args()
    require_current_seed(args.seed)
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
    for mode in check_modes.select(('none', 'speed')):
        runner = output / f'runner-{mode}'
        subprocess.run(['odin', 'build', 'tests/usage_route/replay_runner', '-vet', f'-o:{mode}', f'-out:{runner}'], check=True)
        runners.append(runner)
    digest = hashlib.sha256(pristine.read_bytes()).hexdigest()
    for runner in runners:
        replay(runner, pristine)
        for name, field, step, corrupt in mutations(cases):
            path = output / f'{runner.name}-mutated-{name}.json'
            path.write_text(json.dumps(corrupt, indent=2) + '\n')
            replay(runner, path, (field, step))
        for source, step, corrupt in witnesses(cases):
            path = output / f'{runner.name}-witness-{source}'
            path.write_text(json.dumps(corrupt, indent=2) + '\n')
            replay(runner, path, ('exit', step))
        if hashlib.sha256(pristine.read_bytes()).hexdigest() != digest:
            raise RuntimeError('pristine replay file changed during corruption controls')
        replay(runner, pristine)
    print(f'Exported {len(cases["directed"])} directed and {len(cases["seeded"])} seeded traces to {output}')


if __name__ == '__main__':
    main()
