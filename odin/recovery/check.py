#!/usr/bin/env python3
"""Command gate for odin/recovery (RC3/R3 decision contract).

Stages, each with a complete log and exit status under .raven/recovery-check/:
Lean proof audit, Quint check and named runs with ITF output, replay of every
directed and seeded trace through the production prepare() in checked and
speed builds, pristine -> mutated -> restored controls on a scratch copy of
the package (cap check, uncertainty guard, heartbeat-as-progress), dependency
boundaries, native suites in checked and speed builds, and the independent
consumer under tests/recovery with a tracking allocator.

Scratch lives under the Raven run directory only. The consumer's synthetic
child and image file make no claim about disk safety. Host integration
(runhost, runstore, agentpolicy, agentquota, agentusage) remains follow-up
work; see impl-plans/noko-recovery/implementation.md.
"""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / 'odin' / 'recovery'
SEED = 12345
SEEDED_TRACES = 200
SEEDED_DEPTH = 20
MIN_NATIVE_TESTS = 20
DIRECTED = ['rc3_local_run', 'rc3_provider_run', 'rc3_exhaust_run', 'heartbeat_run',
            'handover_run', 'progress_run', 'uncertain_run', 'teardown_run',
            'cancel_run', 'deadline_run']
REQUIRED_OPS = ['claim', 'retry', 'start', 'beat', 'work', 'tick', 'delivered',
                'fence_ok', 'usage_zero', 'complete_refused', 'late']


def value(v):
    if isinstance(v, dict) and '#bigint' in v:
        return int(v['#bigint'])
    if isinstance(v, dict):
        return {k: value(x) for k, x in v.items()}
    if isinstance(v, list):
        return [value(x) for x in v]
    return v


def main():
    os.chdir(ROOT)
    if not os.environ.get('RAVEN_RUN_DIR'):
        os.execv('.raven/raven', ['.raven/raven', 'builds', 'run', '--',
                                  sys.executable, '-B', str(Path(__file__).resolve())])
    evidence = ROOT / '.raven' / 'recovery-check'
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

        def run(name, args, extra_env=None):
            result = subprocess.run(args, env=dict(env, **(extra_env or {})),
                                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
            (work / (name + '.log')).write_text(
                '$ ' + ' '.join(map(str, args)) + '\n' + result.stdout +
                '\nexit ' + str(result.returncode) + '\n')
            print(name, 'exit', result.returncode, 'log', work / (name + '.log'), flush=True)
            return result

        # Lean: production-equivalent monotonicity, single consumption, attempt
        # bound and stop precedence.
        proof = run('lean-proof', ['mise', 'exec', '--', '.raven/raven', 'lean', 'prove',
                                   str(PKG / 'proofs/Recovery.lean')],
                    {'RAVEN_LEAN_SRC': str(ROOT)})
        audit = re.search(r'axiom audit ok: .*\((\d+) declarations, ([1-9]\d*) theorems?, '
                          r'only propext/Classical.choice/Quot.sound\)', proof.stdout)
        note(proof.returncode == 0 and audit is not None, 'Lean proof audit')
        source = (PKG / 'proofs/Recovery.lean').read_text()
        code = '\n'.join(l for l in source.splitlines() if not l.lstrip().startswith('--'))
        note(not re.search(r'\bsorry\b|native_decide|^\s*axiom\s', code, re.M),
             'proof file has no sorry, native_decide or axiom')

        # Quint.
        note(run('quint-check', ['mise', 'exec', '--', '.raven/raven', 'quint', 'check',
                                 str(PKG / 'model.qnt')]).returncode == 0, 'Quint check')
        directed_dir = work / 'directed'
        directed_dir.mkdir(exist_ok=True)
        directed = run('quint-directed', [
            'mise', 'exec', '--', 'quint', 'test', str(PKG / 'model.qnt'), '--backend', 'rust',
            '--match', '_run$', f'--seed={SEED}', '--out-itf', str(directed_dir / '{test}.itf.json')])
        traces = {p.name[:-len('.itf.json')]: p for p in sorted(directed_dir.glob('*.itf.json'))}
        note(directed.returncode == 0 and set(DIRECTED) <= set(traces), 'Quint directed runs')

        seeded_dir = scratch / 'seeded'
        seeded_dir.mkdir()
        seeded = run('quint-seeded', [
            'mise', 'exec', '--', 'quint', 'run', str(PKG / 'model.qnt'), '--backend', 'rust',
            '--invariant', 'safe', '--max-samples', str(SEEDED_TRACES), '--n-traces', str(SEEDED_TRACES),
            '--max-steps', str(SEEDED_DEPTH), '--seed', str(SEED),
            '--out-itf', str(seeded_dir / '{seq}.itf.json')])
        corpus = sorted(seeded_dir.glob('*.itf.json'))
        ops = {}
        for path in corpus:
            for state in json.loads(path.read_text())['states']:
                op = value(state)['inp']['op']
                ops[op] = ops.get(op, 0) + 1
        (work / 'seeded-coverage.json').write_text(json.dumps(
            {'seed': SEED, 'traces': len(corpus), 'depth': SEEDED_DEPTH, 'ops': ops}, indent=1, sort_keys=True))
        missing = [o for o in REQUIRED_OPS if ops.get(o, 0) < 1]
        note(seeded.returncode == 0 and len(corpus) == SEEDED_TRACES and not missing,
             f'Quint seeded corpus (missing ops {missing})')

        # Replay on the genuine decision engine, checked and speed builds.
        bins = {}
        for mode, extra in (('debug', []), ('speed', ['-o:speed'])):
            binary = work / f'replay-{mode}'
            built = run(f'replay-build-{mode}', ['odin', 'build', str(PKG / 'replay'), '-vet', *extra,
                                                 '-out:' + str(binary)])
            note(built.returncode == 0, f'replay build {mode}')
            bins[mode] = binary
            if not binary.exists():
                continue
            directed_paths = [str(traces[n]) for n in DIRECTED if n in traces]
            result = run(f'replay-directed-{mode}', [str(binary), *directed_paths])
            note(result.returncode == 0 and f'Replayed {len(directed_paths)} traces (recovery)' in result.stdout
                 and 'leaks=0 bad_frees=0' in result.stdout, f'directed replay {mode}')
            if corpus:
                result = run(f'replay-seeded-{mode}', [str(binary), *map(str, corpus)])
                note(result.returncode == 0 and f'Replayed {len(corpus)} traces (recovery)' in result.stdout
                     and 'leaks=0 bad_frees=0' in result.stdout, f'seeded replay {mode}')

        # Pristine -> mutated -> restored controls on a scratch copy. Everything
        # except odin/recovery is linked read-only from this checkout.
        controls = [
            ('cap-check', 'engine.odin',
             'if mode != .Initial && s.allowance_used >= s.policy.max_replacements {',
             'if false && mode != .Initial && s.allowance_used >= s.policy.max_replacements {',
             'rc3_exhaust_run'),
            ('uncertainty-guard', 'engine.odin',
             '!t.retired || !safe {',
             '!t.retired || false && !safe {',
             'teardown_run'),
            ('heartbeat-progress', 'engine.odin',
             '\ta.last_heartbeat_ms = now\n\ta.last_seq = req.seq\n\tr.status, r.reason, r.committed',
             '\ta.last_heartbeat_ms = now\n\ta.last_progress_ms = now\n\ta.last_seq = req.seq\n\tr.status, r.reason, r.committed',
             'heartbeat_run'),
        ]
        tree = scratch / 'mutant'
        (tree / 'odin').mkdir(parents=True)
        for entry in sorted((ROOT / 'odin').iterdir()):
            if entry.name != 'recovery':
                (tree / 'odin' / entry.name).symlink_to(entry)
        (tree / 'vendor').symlink_to(ROOT / 'vendor')
        # Sibling packages #load fixtures relative to the checkout root.
        (tree / 'examples').symlink_to(ROOT / 'examples')

        # One scratch copy for all controls; each control restores the exact
        # original text before the next one. Nothing is ever deleted.
        target = tree / 'odin' / 'recovery'
        shutil.copytree(PKG, target, symlinks=True)

        def replay_with(label, target, trace):
            binary = scratch / f'replay-{label}'
            built = run(f'control-{label}-build', ['odin', 'build', str(target / 'replay'), '-vet',
                                                   '-out:' + str(binary)])
            if built.returncode != 0 or trace not in traces:
                return None
            return run(f'control-{label}', [str(binary), str(traces[trace])])

        for name, filename, anchor, mutant, trace in controls:
            pristine = replay_with(name + '-pristine', target, trace)
            note(pristine is not None and pristine.returncode == 0, f'control {name}: pristine passes')
            text = (target / filename).read_text()
            note(text.count(anchor) == 1, f'control {name}: anchor present once')
            if text.count(anchor) == 1:
                (target / filename).write_text(text.replace(anchor, mutant))
                broken = replay_with(name + '-mutant', target, trace)
                note(broken is not None and broken.returncode != 0 and 'recovery' in broken.stdout,
                     f'control {name}: mutant yields a specific counterexample')
                (target / filename).write_text(text)
                restored = replay_with(name + '-restored', target, trace)
                note(restored is not None and restored.returncode == 0, f'control {name}: restored passes')

        # Dependency boundaries: the engine reads runstate and flowrun and no
        # host, store, provider or process package.
        deps = ['mise', 'exec', '--', 'python', '.agents/skills/odin-package-design/scripts/deps.py']
        forbid = [p for p in ('odin/runhost', 'odin/runstore', 'odin/agentpolicy', 'odin/agentquota',
                              'odin/agentusage', 'odin/modelswitch', 'odin/cmd',
                              'odin/aicli', 'odin/tui', 'odin/workboard') if (ROOT / p).is_dir()]
        args = deps + ['odin/recovery', '--require', 'odin/runstate', '--require', 'odin/flowrun']
        for p in forbid:
            args += ['--forbid', p]
        note(run('deps-recovery', args).returncode == 0, 'dependency boundary odin/recovery')
        args = deps + ['tests/recovery/consumer', '--require', 'odin/recovery']
        for p in forbid:
            args += ['--forbid', p]
        note(run('deps-consumer', args).returncode == 0, 'dependency boundary consumer')

        # Native suites and the independent consumer, checked and speed builds.
        note(run('odin-check', ['odin', 'check', str(PKG), '-no-entry-point', '-vet']).returncode == 0,
             'odin check')
        for mode in ('none', 'speed'):
            result = run(f'native-{mode}', [
                'mise', 'exec', '--', 'odin', 'test', str(PKG), '-vet', '-o:' + mode,
                '-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true', '-define:ODIN_TEST_THREADS=1',
                '-out:' + str(work / f'native-{mode}')])
            m = re.search(r'Finished (\d+) tests', result.stdout)
            note(result.returncode == 0 and 'All tests were successful' in result.stdout and
                 m is not None and int(m.group(1)) >= MIN_NATIVE_TESTS, f'native suite {mode}')
            binary = work / f'consumer-{mode}'
            built = run(f'consumer-build-{mode}', ['odin', 'build', 'tests/recovery/consumer', '-vet',
                                                   '-o:' + mode, '-out:' + str(binary)])
            note(built.returncode == 0, f'consumer build {mode}')
            if binary.exists():
                private = scratch / f'consumer-{mode}'
                private.mkdir()
                result = run(f'consumer-run-{mode}', [str(binary), str(private)])
                note(result.returncode == 0 and 'failures=0 leaks=0 bad_frees=0' in result.stdout,
                     f'consumer {mode} (tracking allocator)')

    status = ('PASS: recovery command gate (proof, Quint, replay, controls, deps, native, consumer)'
              if not failures else 'FAIL: ' + ', '.join(failures))
    summary = work / 'summary.log'
    summary.write_text(status + f'\nexit={1 if failures else 0}\nseed={SEED}\n')
    (ROOT / '.raven' / 'noko-recovery-check.log').write_text(
        f'$ python odin/recovery/check.py\n{status}\nlog={summary}\ncontrol={work}\n'
        f'exit {1 if failures else 0}\n')
    print(status, flush=True)
    return 1 if failures else 0


if __name__ == '__main__':
    sys.exit(main())
