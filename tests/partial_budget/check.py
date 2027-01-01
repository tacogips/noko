#!/usr/bin/env python3
"""Command gate for RC5 local dispatch and partial writes.

Stages, each with a complete log under .raven/partial-budget-check/: Lean proof
audit, pure tests in checked and speed builds, Quint check, directed witnesses
and a seeded corpus, replay of every trace through production in both builds,
compiling semantic mutants with their intended observation, native coordinator
tests over private stores in both builds (killed children and a joined worker),
host fault controls, the importing consumer, the private seam probe and
dependency boundaries. Real noko document and discovery checks are task
dependencies in mise.toml.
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
PKG = ROOT / 'odin' / 'partialbudget'
SEED = 12345
SEEDED_TRACES = 200
SEEDED_DEPTH = 24
DIRECTED = [
    'throttle_run', 'longer_backoff_run', 'equal_run', 'below_run', 'above_run', 'single_run',
    'reopen_run', 'cold_run', 'deaf_run', 'queue_expiry_run', 'jump_run', 'regress_run',
    'mono_regress_run', 'frozen_run', 'epoch_run', 'lost_run', 'cancel_run', 'partial_run',
    'disconnect_run', 'unreadable_run', 'fenced_run', 'late_run', 'accepted_duplicate_run',
    'cleanup_run', 'conflict_run', 'oversized_delay_run', 'malformed_run', 'permanent_run']
REQUIRED_OPS = {'admit', 'check', 'dispatch', 'observe', 'join', 'reopen'}
REQUIRED_STOPS = {'none', 'cancelled', 'expired', 'clock_regressed', 'clock_lost', 'epoch_changed',
                  'cancel_source_lost', 'attempts_exhausted', 'delay_does_not_fit', 'bad_retry_after',
                  'rejected'}
NATIVE_TESTS = [
    'partial_budget_waits_the_longer_delay_once',
    'partial_budget_equality_refuses_without_sleep',
    'partial_budget_reopen_keeps_due_point_and_charges',
    'partial_budget_clock_and_cancel_faults_launch_nothing_more',
    'partial_budget_partial_effects_stay_unknown',
    'partial_budget_killed_child_leaves_dispatch_unknown',
    'partial_budget_delayed_child_is_joined_before_release',
    'partial_budget_store_faults_make_no_uncommitted_call',
    'partial_budget_impossible_admission_creates_nothing',
    'partial_budget_native_partial_write_stays_unknown',
    'partial_budget_production_resume_fences_a_queued_retry',
    'partial_budget_substituted_evidence_is_refused',
    'partial_budget_stop_before_call_keeps_the_charge',
    'partial_budget_conflicting_late_reply_is_unknown']
# name, source anchor, mutant, witness, operation, field that must diverge
REPLAY_CONTROLS = [
    ('prefix-loss', 'if s.applied != 0 {', 'if false {', 'partial_run', 'join', 'effect'),
    ('equality', 'f.delay_ms < f.remaining_ms', 'f.delay_ms <= f.remaining_ms', 'equal_run', 'join', 'phase'),
    ('shorter-delay', 'delay = max(delay, s.seen_retry_ms)', 'delay = min(delay, s.seen_retry_ms)',
     'throttle_run', 'join', 'due'),
    ('double-charge', 's.spent += 1', 's.spent += 2', 'throttle_run', 'dispatch', 'spent'),
    ('restart-refund', 's.generation = e.generation\n', 's.generation = e.generation\n\t\ts.spent = 0\n',
     'reopen_run', 'reopen', 'spent'),
    ('stale-wake', 'if e.generation != s.generation {', 'if false {', 'reopen_run', 'dispatch', 'res'),
    ('clock-reset',
     's.debit_ms = max(s.debit_ms, e.at.mono_ms - s.start_mono_ms, e.at.wall_ms - s.start_wall_ms)',
     's.debit_ms = 0', 'frozen_run', 'check', 'debit'),
    ('early-release', 'if !e.cleanup_ok {', 'if false {', 'cleanup_run', 'join', 'joined'),
    ('duplicate-publication', 's.accepted = s.stop == .None', 's.accepted = true', 'late_run', 'join', 'accepted'),
]
# name, source anchor, mutant, native test that must fail
HOST_CONTROLS = [
    ('route-swap', 'if binding != o.binding {', 'if false {', 'partial_budget_partial_effects_stay_unknown'),
    ('untrusted-resume', 'reopen.history_continuous, reopen.cancel_continuous = ports.continuity(ports.ctx)',
     'reopen.history_continuous, reopen.cancel_continuous = true, true',
     'partial_budget_reopen_keeps_due_point_and_charges'),
    ('native-cancel-source', 'return true, false', 'return true, true',
     'partial_budget_production_resume_fences_a_queued_retry'),
]


def value(v):
    if isinstance(v, dict) and '#bigint' in v:
        return int(v['#bigint'])
    if isinstance(v, dict):
        return {k: value(x) for k, x in v.items()}
    if isinstance(v, list):
        return [value(x) for x in v]
    return v


def rows(path):
    return [value(state) for state in json.loads(path.read_text())['states']]


def main():
    os.chdir(ROOT)
    if not os.environ.get('RAVEN_RUN_DIR'):
        os.execv('.raven/raven', ['.raven/raven', 'builds', 'run', '--',
                                  sys.executable, '-B', str(Path(__file__).resolve())])
    evidence = ROOT / '.raven' / 'partial-budget-check'
    evidence.mkdir(parents=True, exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix='control.', dir=evidence))
    failures = []

    def note(ok, label):
        if not ok:
            failures.append(label)
            print('FAIL:', label, flush=True)
        return ok

    with tempfile.TemporaryDirectory(prefix='run.', dir=os.environ['RAVEN_RUN_DIR']) as scratch:
        scratch = Path(scratch)
        env = dict(os.environ, TMPDIR=str(scratch), TMP=str(scratch), TEMP=str(scratch))

        def run(name, args, extra_env=None, cwd=None):
            result = subprocess.run(args, env=dict(env, **(extra_env or {})), cwd=cwd,
                                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=1200)
            (work / (name + '.log')).write_text(
                '$ ' + ' '.join(map(str, args)) + '\n' + result.stdout +
                '\nexit ' + str(result.returncode) + '\n')
            print(name, 'exit', result.returncode, 'log', work / (name + '.log'), flush=True)
            return result

        # Native tests run inside a fixture outside the checkout, where mise would
        # not read the pinned config. Resolve the pinned compiler from the root.
        odin = subprocess.run(['mise', 'which', 'odin'], cwd=ROOT, env=env, check=True,
                              stdout=subprocess.PIPE, text=True).stdout.strip()

        def odin_test(name, package, mode, names=None, cwd=None):
            args = [odin, 'test', str(package), '-vet', f'-o:{mode}',
                    '-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true', '-define:ODIN_TEST_THREADS=1',
                    '-out:' + str(scratch / f'test-{name}')]
            if names:
                args.append('-define:ODIN_TEST_NAMES=' + ','.join('runhost.' + n for n in names))
            return run('test-' + name, args, cwd=cwd)

        def passed(result, count):
            found = re.search(r'Finished (\d+) tests?', result.stdout)
            return (result.returncode == 0 and 'successful' in result.stdout and
                    found is not None and int(found.group(1)) >= count)

        def fixture(label):
            path = Path(tempfile.mkdtemp(prefix=label + '.', dir=scratch))
            (path / '.raven').mkdir()
            return path

        # Lean.
        proof_path = PKG / 'proofs' / 'PartialBudget.lean'
        proof = run('lean-proof', ['mise', 'exec', '--', '.raven/raven', 'lean', 'prove', str(proof_path)],
                    {'RAVEN_LEAN_SRC': str(ROOT)})
        audit = re.search(r'axiom audit ok: .*\((\d+) declarations, ([1-9]\d*) theorems?, '
                          r'only propext/Classical.choice/Quot.sound\)', proof.stdout)
        note(proof.returncode == 0 and audit is not None, 'Lean proof audit')
        code = '\n'.join(l for l in proof_path.read_text().splitlines() if not l.lstrip().startswith('--'))
        note(not re.search(r'\bsorry\b|native_decide|^\s*axiom\s', code, re.M),
             'proof file has no sorry, native_decide or axiom')

        # Pure and native tests in both builds.
        for mode in check_modes.select(('none', 'speed')):
            note(passed(odin_test(f'pure-{mode}', PKG, mode), 9), f'pure tests {mode}')
            result = odin_test(f'native-{mode}', ROOT / 'odin' / 'runhost', mode, NATIVE_TESTS,
                               cwd=fixture('native'))
            note(passed(result, len(NATIVE_TESTS)), f'native coordinator tests {mode}')

        # Quint.
        model = PKG / 'model.qnt'
        note(run('quint-check', ['mise', 'exec', '--', '.raven/raven', 'quint', 'check', str(model)]).returncode == 0,
             'Quint check')
        directed_dir = work / 'directed'
        directed_dir.mkdir()
        directed = run('quint-directed', [
            'mise', 'exec', '--', 'quint', 'test', str(model), '--backend', 'rust', '--match', '_run$',
            f'--seed={SEED}', '--out-itf', str(directed_dir / '{test}.itf.json')])
        traces = {p.name[:-len('.itf.json')]: p for p in sorted(directed_dir.glob('*.itf.json'))}
        missing = [n for n in DIRECTED if n not in traces]
        note(directed.returncode == 0 and not missing, f'Quint directed runs (missing {missing})')
        ops, stops = set(), set()
        for path in traces.values():
            for row in rows(path):
                ops.add(row['inp']['op'])
                stops.add(row['s']['stop'])
        note(REQUIRED_OPS <= ops and REQUIRED_STOPS <= stops,
             f'directed coverage (ops {REQUIRED_OPS - ops}, stops {REQUIRED_STOPS - stops})')
        seeded_dir = work / 'seeded'
        seeded_dir.mkdir()
        seeded = run('quint-seeded', [
            'mise', 'exec', '--', 'quint', 'run', str(model), '--backend', 'rust', '--invariant', 'safe',
            '--max-samples', str(SEEDED_TRACES), '--n-traces', str(SEEDED_TRACES),
            '--max-steps', str(SEEDED_DEPTH), '--seed', str(SEED), '--out-itf', str(seeded_dir / '{seq}.itf.json')])
        corpus = sorted(seeded_dir.glob('*.itf.json'))
        note(seeded.returncode == 0 and len(corpus) == SEEDED_TRACES,
             f'Quint seeded corpus seed {SEED} ({len(corpus)} traces)')

        # Replay through production.
        names = [str(traces[n]) for n in DIRECTED if n in traces]
        for mode, extra in check_modes.select((('debug', check_modes.plain()), ('speed', ['-o:speed']))):
            binary = scratch / f'replay-{mode}'
            built = run(f'replay-build-{mode}', ['mise', 'exec', '--', 'odin', 'build', str(PKG / 'replay'),
                                                 '-vet', *extra, '-out:' + str(binary)])
            if not note(built.returncode == 0, f'replay build {mode}'):
                continue
            for label, paths in (('directed', names), ('seeded', list(map(str, corpus)))):
                if not note(bool(paths), f'{label} traces exist'):
                    continue
                result = run(f'replay-{label}-{mode}', [str(binary), *paths])
                note(result.returncode == 0 and f'Replayed {len(paths)} traces (partialbudget)' in result.stdout
                     and 'leaks=0 bad_frees=0' in result.stdout, f'{label} replay {mode}')

        # Mutants run on copies. Everything else is linked from this checkout.
        def copy_tree(label, copied):
            tree = Path(tempfile.mkdtemp(prefix=label + '.', dir=scratch))
            (tree / 'odin').mkdir()
            for entry in sorted((ROOT / 'odin').iterdir()):
                if entry.name in copied:
                    shutil.copytree(entry, tree / 'odin' / entry.name, symlinks=True)
                else:
                    (tree / 'odin' / entry.name).symlink_to(entry)
            for name in ('vendor', 'examples'):
                (tree / name).symlink_to(ROOT / name)
            return tree

        faults = fault_controls.wanted("verify:partial-budget", [
            *((name, "odin/partialbudget/budget.odin", old) for name, old, *_ in REPLAY_CONTROLS),
            *((name, "odin/runhost/partial_budget_darwin.odin", old) for name, old, *_ in HOST_CONTROLS),
        ])
        for name, anchor, mutant, witness, op, field in REPLAY_CONTROLS if faults else ():
            tree = copy_tree('replay-' + name, {'partialbudget'})
            source = tree / 'odin' / 'partialbudget' / 'budget.odin'
            original = source.read_text()
            if not note(original.count(anchor) == 1 and witness in traces, f'control {name}: anchor present once'):
                continue
            source.write_text(original.replace(anchor, mutant))
            binary = scratch / f'mutant-{name}'
            build = ['mise', 'exec', '--', 'odin', 'build', str(tree / 'odin' / 'partialbudget' / 'replay'), *check_modes.plain(),
                     '-vet', '-out:' + str(binary)]
            if not note(run(f'control-{name}-build', build).returncode == 0, f'control {name}: mutant compiles'):
                continue
            broken = run(f'control-{name}', [str(binary), str(traces[witness])])
            fields = [l.strip().split(':')[0][len('field '):] for l in broken.stdout.splitlines()
                      if l.strip().startswith('field ')]
            note(broken.returncode == 1 and f'action {op} kind STATE_MISMATCH' in broken.stdout and field in fields,
                 f'control {name}: mutant diverges at {op} field {field} (saw {fields})')
            source.write_text(original)
            restored = scratch / f'restored-{name}'
            build[-1] = '-out:' + str(restored)
            note(run(f'restored-{name}-build', build).returncode == 0 and
                 run(f'restored-{name}', [str(restored), str(traces[witness])]).returncode == 0,
                 f'control {name}: restored passes')

        for name, anchor, mutant, test in HOST_CONTROLS if faults else ():
            tree = copy_tree('host-' + name, {'runhost'})
            source = tree / 'odin' / 'runhost' / 'partial_budget_darwin.odin'
            original = source.read_text()
            if not note(original.count(anchor) == 1, f'control {name}: anchor present once'):
                continue
            source.write_text(original.replace(anchor, mutant))
            broken = odin_test(f'mutant-{name}', tree / 'odin' / 'runhost', 'none', [test], cwd=fixture(name))
            note(broken.returncode != 0 and re.search(r'Finished 1 tests?', broken.stdout) is not None,
                 f'control {name}: mutant compiles and fails {test}')

        # Public imports and the private seam.
        for mode in check_modes.select(('none', 'speed')):
            binary = scratch / f'consumer-{mode}'
            built = run(f'consumer-build-{mode}', [
                'mise', 'exec', '--', 'odin', 'build', 'tests/partial_budget/consumer', '-vet',
                '-vet-packages:main', f'-o:{mode}', '-out:' + str(binary)])
            if note(built.returncode == 0, f'consumer build {mode}'):
                private = Path(tempfile.mkdtemp(prefix='consumer.', dir=scratch)).resolve()
                result = run(f'consumer-run-{mode}', [str(binary), str(private)])
                note(result.returncode == 0 and 'failures=0' in result.stdout, f'consumer {mode}')
        probe = run('probe-private', ['mise', 'exec', '--', 'odin', 'check', 'tests/partial_budget/probe_private'])
        note(probe.returncode != 0 and 'pb_execute' in probe.stdout and 'PB_Ports' in probe.stdout,
             'private seam is not importable')

        deps = ['mise', 'exec', '--', 'python', '.agents/skills/odin-package-design/scripts/deps.py']
        pure = [*deps, 'odin/partialbudget']
        for banned in ('runhost', 'runstore', 'flowrun', 'adapter', 'aicli', 'cmd'):
            pure += ['--forbid', 'odin/' + banned]
        note(run('deps-pure', pure).returncode == 0, 'pure package boundary')
        note(run('deps-replay', [*deps, 'odin/partialbudget/replay', '--require', 'odin/partialbudget',
                                 '--forbid', 'odin/runhost']).returncode == 0, 'replay boundary')
        note(run('deps-consumer', [*deps, 'tests/partial_budget/consumer', '--require', 'odin/runhost',
                                   '--require', 'odin/partialbudget']).returncode == 0, 'consumer boundary')

    status = 'FAIL: ' + ', '.join(failures) if failures else 'PASS: partial-budget gate'
    (work / 'summary.log').write_text(f'{status}\nexit={1 if failures else 0}\nseed={SEED}\n')
    print(status, 'logs', work, flush=True)
    return 1 if failures else 0


if __name__ == '__main__':
    sys.exit(main())
