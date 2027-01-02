#!/usr/bin/env python3
"""Gate of the shared usage settlement across all Miko vendors.

Quint check, directed and seeded traces, the public consumer and replay
package in debug and speed, and compiling production mutants in private
copies. Each mutant must fail at its intended mismatch. Clean and restored
copies must pass. Standard library only. The real tree is never edited.
"""
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
HERE = 'tests/agent_usage_settlement'
MODEL = HERE + '/Settlement.qnt'
REPLAY = HERE + '/replay'
SEED = '731129'
SEEDED = 100
TRACE_TEST = 'agent_usage_settlement_replay.traces_replay_production'

# name, file, old, new, witness run, intended mismatch
MUTANTS = [
    ('relabel', 'odin/agentusage/provider.odin',
     'case .PiRpc:       return .Pi_Rpc, true', 'case .PiRpc:       return .Codex, true',
     'mapping_run', 'slot.provider'),
    ('bypass', 'odin/agentusage/settle.odin',
     '\tif st := reserve(l, key); st != .Applied {',
     '\tif key.provider != .Claude_Code && key.provider != .Codex {\n\t\treturn .Applied\n\t}\n'
     '\tif st := reserve(l, key); st != .Applied {',
     'mapping_run', 'slot.phase'),
    ('double-count', 'odin/agentusage/ledger.odin',
     'fs.sum = sum\n', 'fs.sum = sum + row.sums[fi]\n',
     'mapping_run', 'view.sum'),
    ('missing-as-zero', 'odin/agentusage/project.odin',
     'if classify_field(s, f) == .Complete {', 'if classify_field(s, f) != .Invalid {',
     'mixed_run', 'view.complete'),
    ('all-two-providers', 'odin/agentusage/types.odin',
     'case .All:           return true', 'case .All:           return p == .Claude_Code || p == .Codex',
     'mapping_run', 'view.sealed'),
    ('cursor-style', 'odin/agentusage/provider.odin',
     'label = "cursor", style = .Standalone', 'label = "cursor", style = .Serial',
     'cursor_run', 'line'),
]


def main():
    os.chdir(ROOT)
    if not os.environ.get('RAVEN_RUN_DIR'):
        os.execv('.raven/raven', ['.raven/raven', 'builds', 'run', '--',
                                  sys.executable, '-B', str(Path(__file__).resolve())])
    evidence = ROOT / '.raven' / 'agent-usage-settlement'
    evidence.mkdir(parents=True, exist_ok=True)
    logs = Path(tempfile.mkdtemp(prefix='control.', dir=evidence))
    with tempfile.TemporaryDirectory(prefix='run.', dir=os.environ['RAVEN_RUN_DIR']) as scratch:
        run_gate(Path(scratch), logs)
    print('PASS: agent usage settlement gate, logs', logs)


def run_gate(scratch, logs):
    faults = fault_controls.wanted("test:agentusage", [
        (name, ROOT / rel, old) for name, rel, old, *_ in MUTANTS
    ])
    env = dict(os.environ, TMPDIR=str(scratch), TMP=str(scratch), TEMP=str(scratch))

    def run(name, args, extra=None, expect_ok=True):
        result = subprocess.run([str(a) for a in args], env=dict(env, **(extra or {})),
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        log = logs / (name + '.log')
        log.write_text('$ ' + ' '.join(map(str, args)) + '\n' + result.stdout +
                       '\nexit ' + str(result.returncode) + '\n')
        print(name, 'exit', result.returncode, 'log', log, flush=True)
        if expect_ok and result.returncode != 0:
            sys.exit(f'{name} failed\n{result.stdout[-4000:]}')
        return result

    run('deps', [sys.executable, '-B', '.agents/skills/odin-package-design/scripts/deps.py', REPLAY,
                 '--require', 'odin/agentusage', '--forbid', 'odin/adapter', '--forbid', 'odin/aicli',
                 '--forbid', 'odin/flowrun', '--forbid', 'odin/flowusage'])
    run('quint-check', ['.raven/raven', 'quint', 'check', MODEL])

    directed = logs / 'directed'
    directed.mkdir()
    run('quint-directed', ['quint', 'test', MODEL, '--backend', 'rust', '--match', '_run$',
                           f'--seed={SEED}', '--out-itf', directed / '{test}.itf.json'])
    names = set(re.findall(r'(?m)^\s*run\s+(\w+_run)\s*=', (ROOT / MODEL).read_text()))
    traces = {p.name[:-len('.itf.json')]: p for p in sorted(directed.glob('*.itf.json'))}
    if not names or set(traces) != names:
        sys.exit(f'directed traces differ: missing {sorted(names - set(traces))}, '
                 f'extra {sorted(set(traces) - names)}')

    seeded = logs / 'seeded'
    seeded.mkdir()
    run('quint-seeded', ['quint', 'run', MODEL, '--backend', 'rust', '--invariant', 'invariant',
                         '--seed', SEED, '--max-samples', str(SEEDED), '--n-traces', str(SEEDED),
                         '--max-steps', '12', '--out-itf', seeded / '{seq}.itf.json'])
    corpus = sorted(seeded.glob('*.itf.json'))
    if len(corpus) != SEEDED:
        sys.exit(f'expected {SEEDED} seeded traces, got {len(corpus)}')

    every = logs / 'traces.txt'
    every.write_text(''.join(f'{p}\n' for p in [*traces.values(), *corpus]))

    tests = sum(len(re.findall(r'(?m)^@\(test\)$', p.read_text()))
                for p in (ROOT / REPLAY).glob('*_test.odin'))

    def native(tree, label, mode, listing, only=None, expect_ok=True):
        args = ['odin', 'test', tree / REPLAY, '-vet', f'-o:{mode}',
                '-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true', '-define:ODIN_TEST_THREADS=1',
                f'-out:{scratch / label}']
        if only:
            args.append(f'-define:ODIN_TEST_NAMES={only}')
        return run(label, args, {'ASU_TRACES': str(listing)}, expect_ok)

    for mode in check_modes.select(('none', 'speed')):
        result = native(ROOT, f'consumer-replay-{mode}', mode, every)
        if f'Finished {tests} tests' not in result.stdout:
            sys.exit(f'{mode}: expected {tests} tests')

    tree = scratch / 'tree'
    shutil.copytree(ROOT / 'odin/agentusage', tree / 'odin/agentusage')
    shutil.copytree(ROOT / 'vendor/miko', tree / 'vendor/miko', symlinks=True)
    shutil.copytree(ROOT / REPLAY, tree / REPLAY)

    for name, rel, old, new, witness, mismatch in MUTANTS if faults else ():
        listing = logs / f'{name}.txt'
        listing.write_text(f'{traces[witness]}\n')
        path = tree / rel
        original = path.read_text()
        if original.count(old) != 1:
            sys.exit(f'mutant {name}: edit target not found exactly once in {rel}')
        native(tree, f'{name}-clean', 'none', listing, TRACE_TEST)
        path.write_text(original.replace(old, new))
        bad = native(tree, f'{name}-mutant', 'none', listing, TRACE_TEST, expect_ok=False)
        path.write_text(original)
        if bad.returncode == 0 or f'settlement mismatch {mismatch} at ' not in bad.stdout:
            sys.exit(f'mutant {name}: expected mismatch {mismatch}\n{bad.stdout[-4000:]}')
        native(tree, f'{name}-restored', 'none', listing, TRACE_TEST)
        print(f'mutant {name}: killed at {mismatch}', flush=True)


if __name__ == '__main__':
    main()
