#!/usr/bin/env python3
"""Proof, model, replay, mutant and boundary gate for tests/progress_cuts.

Runs under the Raven run directory. Missing tools, missing witnesses and
skipped stages fail. The real process cases are check.py.
"""
import json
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
HERE = ROOT / 'tests' / 'progress_cuts'
SEED = 12345
TRACES = 80
DEPTH = 24
DIRECTED = ['happy_run', 'sleep_run', 'elapsed_run', 'equality_run', 'before_equality_run', 'regression_run',
            'lost_run', 'cancel_expiry_run', 'equality_claim_run', 'lost_claim_run', 'orphan_run',
            'unknown_append_run', 'receipt_run', 'reopen_dispatch_run', 'reopen_reserved_run', 'unsafe_run',
            'replace_run']
ADMISSION = ('runstate', 'admission.odin')
PRIORITY_LINE = 'if clock_lost || now < last_ms || !remaining {return {priority = .Timeout}}'
# name, package, file, anchor, mutant, trace, step, action, fields that must differ
CONTROLS = [
    ('equality-allowed', *ADMISSION, PRIORITY_LINE,
     'if clock_lost || now < last_ms || (!remaining && now != h.start_ms + h.deadline_ms) '
     '{return {priority = .Timeout}}', 'equality_claim_run', 4, 'append', ['term', 'phase']),
    ('lost-ignored', *ADMISSION, PRIORITY_LINE,
     'if now < last_ms || !remaining {return {priority = .Timeout}}', 'lost_claim_run', 4, 'append',
     ['term', 'phase']),
    ('orphan-selected', 'runstore', 'monitor.odin', 'if e.digest != journal {return .Replaced}', '',
     'orphan_run', 3, 'select_orphan', ['chain', 'stat']),
    ('receipt-bypass', 'runhost', 'receipt_darwin.odin', 'if o.missing {return .Install}',
     'if o.missing {return .Unchanged}', 'happy_run', 5, 'receipt', ['rcpt']),
    ('replayed-launch', 'runhost', 'pure.odin', 'if right == nil || !right.present || right.spent {',
     'if right == nil || !right.present {', 'happy_run', 8, 'consume', ['launches', 'stat']),
    ('unsafe-confirmation', 'runprogress', 'replace.odin', 'if !f.effects_safe {return .Unsafe_Effects}', '',
     'unsafe_run', 5, 'replace', ['deny', 'repl']),
]


def watch_budget_replay(run, note, work):
    target = ROOT / 'tests' / 'attempt_watch'
    model = target / 'budget.qnt'
    note(run('watch-quint-check', ['quint', 'typecheck', model]).returncode == 0, 'watch budget Quint types')
    directed = work / 'watch-directed'
    seeded = work / 'watch-seeded'
    directed.mkdir()
    seeded.mkdir()
    r = run('watch-quint-directed', ['quint', 'test', model, '--backend', 'typescript',
                                     '--match', '_run$', f'--seed={SEED}', '--out-itf',
                                     directed / '{test}.itf.json'])
    witnesses = [directed / (name + '.itf.json') for name in
                 ('last_unit_run', 'handover_first_run', 'rerun_first_run')]
    note(r.returncode == 0 and all(p.is_file() for p in witnesses), 'watch budget directed witnesses')
    r = run('watch-quint-seeded', ['quint', 'run', model, '--backend', 'typescript', '--invariant', 'safe',
                                   '--max-samples', TRACES, '--n-traces', TRACES, '--max-steps', DEPTH,
                                   '--seed', SEED, '--out-itf', seeded / '{seq}.itf.json'])
    corpus = sorted(seeded.glob('*.itf.json'))
    note(r.returncode == 0 and len(corpus) == TRACES, f'watch budget seeded corpus (seed {SEED})')
    binary = work / 'watch-budget-replay'
    built = run('watch-budget-replay-build', ['odin', 'build', target / 'replay', '-vet', check_modes.tool(),
                                             f'-out:{binary}'])
    if not note(built.returncode == 0, 'watch budget replay build'):
        return
    traces = witnesses + corpus
    r = run('watch-budget-replay', [binary, *traces])
    note(r.returncode == 0 and f'Replayed {len(traces)} traces (attemptwatchbudget)' in r.stdout
         and 'leaks=0 bad_frees=0' in r.stdout, 'watch budget production replay')


def main():
    faults = fault_controls.wanted("verify:progress-cuts", [
        (name, ROOT / "odin" / package / filename, old) for name, package, filename, old, *_ in CONTROLS
    ])
    os.chdir(ROOT)
    if not os.environ.get('RAVEN_RUN_DIR'):
        os.execv('.raven/raven', ['.raven/raven', 'builds', 'run', '--',
                                  sys.executable, '-B', str(Path(__file__).resolve())])
    evidence = ROOT / '.raven' / 'progress-cuts-check'
    evidence.mkdir(parents=True, exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix='gate.', dir=evidence))
    failures = []

    def note(ok, label):
        if not ok:
            failures.append(label)
            print('FAIL:', label, flush=True)
        return ok

    def run(name, args, extra=None):
        result = subprocess.run(list(map(str, args)), env=dict(os.environ, **(extra or {})),
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=900)
        log = work / (name + '.log')
        log.write_text('$ ' + ' '.join(map(str, args)) + '\n' + result.stdout + '\nexit %d\n' % result.returncode)
        print(name, 'exit', result.returncode, 'log', log, flush=True)
        return result

    proof = ROOT / 'odin' / 'runprogress' / 'proofs' / 'Restart.lean'
    r = run('lean-proof', ['mise', 'exec', '--', '.raven/raven', 'lean', 'prove', proof],
            {'RAVEN_LEAN_SRC': str(ROOT)})
    audit = re.search(r'axiom audit ok: .*\(\d+ declarations, [1-9]\d* theorems?, '
                      r'only propext/Classical.choice/Quot.sound\)', r.stdout)
    note(r.returncode == 0 and audit is not None, 'Lean restart theorem and axiom audit')

    r = run('test-recovery-rule', ['odin', 'test', ROOT / 'odin' / 'recovery', *check_modes.plain(), '-vet',
                                   '-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true', '-define:ODIN_TEST_THREADS=1',
                                   '-define:ODIN_TEST_NAMES=recovery.first_claim_accepts_only_a_rotated_'
                                   'reservation_of_its_ticket', '-out:' + str(work / 'recovery-test')])
    note(r.returncode == 0 and 'Finished 1 test' in r.stdout, 'rotated reservation claim rule')

    model = HERE / 'model.qnt'
    note(run('quint-check', ['mise', 'exec', '--', '.raven/raven', 'quint', 'check', model]).returncode == 0,
         'Quint check')
    directed = work / 'directed'
    directed.mkdir()
    r = run('quint-directed', ['mise', 'exec', '--', 'quint', 'test', model, '--backend', 'rust',
                               '--match', '_run$', f'--seed={SEED}', '--out-itf', directed / '{test}.itf.json'])
    traces = {p.name[:-len('.itf.json')]: p for p in directed.glob('*.itf.json')}
    missing = [n for n in DIRECTED if n not in traces]
    note(r.returncode == 0 and not missing, f'Quint witnesses (missing {missing})')
    r = run('quint-refused', ['mise', 'exec', '--', 'quint', 'test', model, '--backend', 'rust',
                              '--match', '_refused$', f'--seed={SEED}'])
    note(r.returncode == 0 and '1 passing' in r.stdout, 'Quint disabled issue after an unknown append')
    seeded = work / 'seeded'
    seeded.mkdir()
    r = run('quint-seeded', ['mise', 'exec', '--', 'quint', 'run', model, '--backend', 'rust', '--invariant', 'safe',
                             '--max-samples', TRACES, '--n-traces', TRACES, '--max-steps', DEPTH, '--seed', SEED,
                             '--out-itf', seeded / '{seq}.itf.json'])
    corpus = sorted(seeded.glob('*.itf.json'))
    note(r.returncode == 0 and len(corpus) == TRACES, f'Quint seeded corpus ({len(corpus)} traces, seed {SEED})')

    names = [traces[n] for n in DIRECTED if n in traces] + corpus
    for mode, extra in check_modes.select((('debug', ['-debug']), ('speed', ['-o:speed']))):
        binary = work / f'replay-{mode}'
        built = run(f'replay-build-{mode}', ['odin', 'build', HERE / 'replay', '-vet', *extra, f'-out:{binary}'])
        if not note(built.returncode == 0, f'replay build {mode}'):
            continue
        r = run(f'replay-{mode}', [binary, *names])
        if not note(r.returncode == 0 and f'Replayed {len(names)} traces (progresscuts)' in r.stdout
                    and 'leaks=0 bad_frees=0' in r.stdout, f'replay {mode}'):
            # The retained log may be out of reach of the next reader. Name the trace and fields here.
            for line in r.stdout.splitlines()[:30]:
                print(f'FAIL: replay {mode}: exit {r.returncode}: {line}', flush=True)

    for name, package, filename, anchor, mutant, trace, step, action, fields in CONTROLS if faults else ():
        tree = work / f'tree-{name}'
        # A full copy keeps every sibling import on the mutated tree.
        shutil.copytree(ROOT / 'odin', tree / 'odin', symlinks=True)
        (tree / 'vendor').symlink_to(ROOT / 'vendor')
        (tree / 'examples').symlink_to(ROOT / 'examples')
        shutil.copytree(HERE / 'replay', tree / 'tests' / 'progress_cuts' / 'replay')
        source = tree / 'odin' / package / filename
        text = source.read_text()
        if not note(text.count(anchor) == 1 and trace in traces, f'control {name}: anchor and trace present'):
            continue

        def replay(label):
            binary = work / f'control-{name}-{label}'
            built = run(f'control-{name}-{label}-build', ['odin', 'build', tree / 'tests' / 'progress_cuts' / 'replay', *check_modes.plain(),
                                                          '-vet', f'-out:{binary}'])
            return run(f'control-{name}-{label}', [binary, traces[trace]]) if built.returncode == 0 else None

        source.write_text(text.replace(anchor, mutant))
        broken = replay('mutant')
        lines = broken.stdout.splitlines() if broken else []
        head = f'{traces[trace]} step {step} action {action} kind STATE_MISMATCH'
        seen = [line.strip().split(':')[0][len('field '):] for line in lines if line.strip().startswith('field ')]
        note(broken is not None and broken.returncode == 1 and head in lines and set(fields) <= set(seen),
             f'control {name}: mutant fails {trace} step {step} with {fields}, saw {seen}')
        source.write_text(text)
        restored = replay('restored')
        note(restored is not None and restored.returncode == 0, f'control {name}: restored source passes')

    deps = ['mise', 'exec', '--', 'python', '.agents/skills/odin-package-design/scripts/deps.py']
    for package, forbidden in (('runprogress', ('runhost', 'runstore')), ('runstate', ('recovery', 'runhost'))):
        args = deps + [f'odin/{package}']
        for p in forbidden:
            args += ['--forbid', f'odin/{p}']
        note(run(f'deps-{package}', args).returncode == 0, f'dependency boundary odin/{package}')
    r = run('deps-replay', deps + ['tests/progress_cuts/replay', '--require', 'odin/runhost',
                                   '--require', 'odin/runprogress'])
    note(r.returncode == 0, 'replay imports the public packages')

    watch_budget_replay(run, note, work)

    (work / 'result.json').write_text(json.dumps({'seed': SEED, 'traces': len(names), 'failures': failures}))
    if failures:
        print('progress-cuts gate FAILED:', failures, 'logs', work, flush=True)
        return 1
    print('progress-cuts gate ok, logs', work, flush=True)
    return 0


if __name__ == '__main__':
    sys.exit(main())
