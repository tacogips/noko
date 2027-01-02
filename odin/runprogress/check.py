#!/usr/bin/env python3
"""Command gate for odin/runprogress (R3-F1 pure seam).

Stages, each with a complete log under .raven/run-progress-check/: Lean proof
audit for the replacement predicate, package tests in checked and speed builds
with bad-memory failure, mutation controls on a scratch copy of the package
(pristine passes, mutant fails, restored passes), the Quint model with
directed witnesses and a seeded corpus, replay of every trace through the
external consumer odin/runprogress/replay in checked and speed builds,
compiling semantic mutants with the expected witness, step and field
divergences from tests/run_progress/replay_controls.json, and dependency
boundaries for the package and the consumer. The runhost argv tests run in
test:runhost, not here, and the real CLI cases run from tests/run_progress.

Replay drives production runstate.prepare, recovery.prepare and the runprogress
admission and replacement decisions. It covers one shot providers only, so
there is no nudge channel. Crash cuts inside progress_publish, the durable
chain and the live driver stay in the native runhost and runstore suites.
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
PKG = ROOT / 'odin' / 'runprogress'
SEED = 12345
SEEDED_TRACES = 120
SEEDED_DEPTH = 24
DIRECTED = ['valid_replace_run', 'root_limit_run', 'cap_run', 'unstopped_run', 'cancel_blocks_run',
            'cancel_between_run', 'deadline_run', 'deadline_equal_run', 'missed_ack_run', 'unsafe_run',
            'heartbeat_run', 'output_run', 'stale_run', 'reopen_run', 'dup_launch_run']
REQUIRED_OPS = ['init', 'adv', 'transfer', 'reserve', 'claim', 'start', 'beat', 'out', 'snap', 'ev_stale_gen',
                'ev_stale_key', 'ev_dup_seq', 'ev_inactive', 'stale_tick', 'poll', 'tick', 'confirm',
                'dup_confirm', 'late', 'try_replace', 'complete_ok', 'cancel', 'expire', 'reopen']
REQUIRED_STATS = ['ok', 'idle', 'ignored', 'stale_gen', 'stale_key', 'bad_seq', 'inactive', 'stale_rev', 'late',
                  'denied', 'blocked', 'replaced', 'reopened', 'transferred', 'cancelled', 'timeout']
REQUIRED_DENIES = ['none', 'cancelled', 'expired', 'latched', 'not_confirmed', 'root_limit']


def value(v):
    if isinstance(v, dict) and '#bigint' in v:
        return int(v['#bigint'])
    if isinstance(v, dict):
        return {k: value(x) for k, x in v.items()}
    if isinstance(v, list):
        return [value(x) for x in v]
    return v


UNIT_MUTANTS = [
    ('stale-generation', 'evidence.odin', 'if ev.generation != b.generation {return {}, .Stale_Generation}',
     'if false {return {}, .Stale_Generation}'),
    ('heartbeat-progress', 'evidence.odin', 'return rc.Request{id = id, op = .Heartbeat, key = b.key, seq = ev.seq}, .Liveness',
     'return rc.Request{id = id, op = .Progress, key = b.key, seq = ev.seq, progress = .Output}, .Liveness'),
    ('ignored-cancel', 'replace.odin', 'if f.cancelled {return .Cancelled}', ''),
    ('budget-bypass', 'replace.odin', 'if f.root_used >= f.root_limit {return .Root_Limit}', ''),
    ('stale-key', 'evidence.odin', 'if ev.key != b.key {return {}, .Stale_Key}', ''),
    ('bad-sequence', 'evidence.odin',
     'if b.last_seq == max(u64) || ev.seq != b.last_seq + 1 {return {}, .Bad_Sequence}', ''),
    ('unsafe-effects', 'replace.odin', 'if !f.effects_safe {return .Unsafe_Effects}', ''),
    ('refusal-mapping', 'outcome.odin', 'case .Provider_Refused: m.outcome = .Refused',
     'case .Provider_Refused: m.outcome = .Failed'),
    ('watch-root-budget-bypass', 'attempt_watch_budget.odin',
     'if u64(count) > u64(current.limit) - used {return current, .Root_Limit}', ''),
    ('watch-dispatch-stamp-bypass', 'attempt_watch_ingress.odin',
     'slot.stamp != packet.stamp || id == 0', 'id == 0'),
    ('missing-stop', 'replace.odin', 'if !f.stop_confirmed {return .Not_Confirmed}', ''),
]


def main():
    os.chdir(ROOT)
    if not os.environ.get('RAVEN_RUN_DIR'):
        os.execv('.raven/raven', ['.raven/raven', 'builds', 'run', '--',
                                  sys.executable, '-B', str(Path(__file__).resolve())])
    controls_path = ROOT / 'tests/run_progress/replay_controls.json'
    replay_controls = json.loads(controls_path.read_text())
    faults = fault_controls.wanted('verify:cli-matrix', [
        *((f"unit {name}", PKG / file, old) for name, file, old, _ in UNIT_MUTANTS),
        *((f"replay {control['name']} edit {index}",
           ROOT / 'odin' / control['package'] / control['file'], change['anchor'])
          for control in replay_controls for index, change in enumerate(control['edits'], 1)),
    ])
    evidence = ROOT / '.raven' / 'run-progress-check'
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

        sys.path.insert(0, str(ROOT / 'tests' / 'attempt_watch'))
        from miko import verify_miko
        verify_miko(ROOT, scratch, run, note)

        proof_path = PKG / 'proofs' / 'Replacement.lean'
        proof = run('lean-proof', ['mise', 'exec', '--', '.raven/raven', 'lean', 'prove', str(proof_path)],
                    {'RAVEN_LEAN_SRC': str(ROOT)})
        audit = re.search(r'axiom audit ok: .*\((\d+) declarations, ([1-9]\d*) theorems?, '
                          r'only propext/Classical.choice/Quot.sound\)', proof.stdout)
        note(proof.returncode == 0 and audit is not None, 'Lean proof audit')
        code = '\n'.join(l for l in proof_path.read_text().splitlines() if not l.lstrip().startswith('--'))
        note(not re.search(r'\bsorry\b|native_decide|^\s*axiom\s', code, re.M),
             'proof file has no sorry, native_decide or axiom')

        watch_proof_path = PKG / 'proofs' / 'AttemptWatch.lean'
        watch_proof = run('lean-watch-budget', ['mise', 'exec', '--', '.raven/raven', 'lean', 'prove',
                                                str(watch_proof_path)], {'RAVEN_LEAN_SRC': str(ROOT)})
        note(watch_proof.returncode == 0 and re.search(r'axiom audit ok: .*only propext/Classical.choice/Quot.sound',
                                                      watch_proof.stdout) is not None,
             'Lean watch budget proof audit')
        watch_code = '\n'.join(l for l in watch_proof_path.read_text().splitlines() if not l.lstrip().startswith('--'))
        note(not re.search(r'\bsorry\b|native_decide|^\s*axiom\s', watch_code, re.M),
             'watch proof has no sorry, native_decide or axiom')

        def test(name, target, mode):
            out = scratch / f'test-{name}-{mode}'
            return run(f'test-{name}-{mode}', ['odin', 'test', str(target), '-vet', f'-o:{mode}',
                                              '-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true',
                                              '-define:ODIN_TEST_THREADS=1', '-out:' + str(out)])

        for mode in check_modes.select(('none', 'speed')):
            r = test('pkg', PKG, mode)
            note(r.returncode == 0 and 'were successful' in r.stdout, f'package tests {mode}')

        if faults:
            tree = scratch / 'mutant'
            (tree / 'odin').mkdir(parents=True)
            for entry in sorted((ROOT / 'odin').iterdir()):
                if entry.name != 'runprogress':
                    (tree / 'odin' / entry.name).symlink_to(entry)
            (tree / 'vendor').symlink_to(ROOT / 'vendor')
            (tree / 'examples').symlink_to(ROOT / 'examples')
            target = tree / 'odin' / 'runprogress'
            shutil.copytree(PKG, target, symlinks=True)

            for name, filename, anchor, mutant in UNIT_MUTANTS:
                note(test('pristine-' + name, target, 'none').returncode == 0, f'control {name}: pristine passes')
                text = (target / filename).read_text()
                note(text.count(anchor) == 1, f'control {name}: anchor present once')
                if text.count(anchor) == 1:
                    (target / filename).write_text(text.replace(anchor, mutant))
                    broken = test('mutant-' + name, target, 'none')
                    note(broken.returncode != 0 and 'Error:' not in broken.stdout,
                         f'control {name}: mutant fails a test')
                    (target / filename).write_text(text)
                    note(test('restored-' + name, target, 'none').returncode == 0, f'control {name}: restored passes')

        # Quint model, directed witnesses and the seeded corpus.
        model = PKG / 'model.qnt'
        note(run('quint-prereq', ['mise', 'exec', '--', 'quint', '--version']).returncode == 0,
             'quint is installed')
        note(run('quint-check', ['mise', 'exec', '--', '.raven/raven', 'quint', 'check', str(model)]).returncode == 0,
             'Quint check')
        directed_dir = work / 'directed'
        directed_dir.mkdir(exist_ok=True)
        directed = run('quint-directed', [
            'mise', 'exec', '--', 'quint', 'test', str(model), '--backend', 'rust',
            '--match', '_run$', f'--seed={SEED}', '--out-itf', str(directed_dir / '{test}.itf.json')])
        traces = {p.name[:-len('.itf.json')]: p for p in sorted(directed_dir.glob('*.itf.json'))}
        missing_traces = [n for n in DIRECTED if n not in traces]
        note(directed.returncode == 0 and not missing_traces, f'Quint directed runs (missing {missing_traces})')

        def rows(path):
            return [value(st) for st in json.loads(path.read_text())['states']]

        seen_ops, seen_stats, seen_denies = set(), set(), set()
        nudged = False
        for name in DIRECTED:
            if name in traces:
                for row in rows(traces[name]):
                    seen_ops.add(row['inp']['op'])
                    seen_stats.add(row['s']['stat'])
                    seen_denies.add(row['s']['deny'])
                    nudged = nudged or row['s']['nudges'] != 0
        note(not (set(REQUIRED_OPS) - seen_ops), f'directed ops cover {sorted(set(REQUIRED_OPS) - seen_ops)}')
        note(not (set(REQUIRED_STATS) - seen_stats), f'directed results cover {sorted(set(REQUIRED_STATS) - seen_stats)}')
        note(not (set(REQUIRED_DENIES) - seen_denies), f'directed decisions cover {sorted(set(REQUIRED_DENIES) - seen_denies)}')
        note(not nudged and bool(seen_ops), 'one shot provider never nudges')

        seeded_dir = work / 'seeded'
        seeded_dir.mkdir(exist_ok=True)
        seeded = run('quint-seeded', [
            'mise', 'exec', '--', 'quint', 'run', str(model), '--backend', 'rust',
            '--invariant', 'safe', '--max-samples', str(SEEDED_TRACES), '--n-traces', str(SEEDED_TRACES),
            '--max-steps', str(SEEDED_DEPTH), '--seed', str(SEED),
            '--out-itf', str(seeded_dir / '{seq}.itf.json')])
        corpus = sorted(seeded_dir.glob('*.itf.json'))
        ops = {}
        for path in corpus:
            for row in rows(path):
                ops[row['inp']['op']] = ops.get(row['inp']['op'], 0) + 1
        (work / 'seeded-coverage.json').write_text(json.dumps(
            {'seed': SEED, 'traces': len(corpus), 'depth': SEEDED_DEPTH, 'ops': ops}, indent=1, sort_keys=True))
        note(seeded.returncode == 0 and len(corpus) == SEEDED_TRACES, f'Quint seeded corpus ({len(corpus)} traces)')

        # Replay on the production decisions through the external consumer.
        replay_dir = PKG / 'replay'
        names = [str(traces[n]) for n in DIRECTED if n in traces]
        for mode, extra in check_modes.select((('debug', check_modes.plain()), ('speed', ['-o:speed']))):
            binary = work / f'replay-{mode}'
            built = run(f'replay-build-{mode}', ['odin', 'build', str(replay_dir), '-vet', *extra, '-out:' + str(binary)])
            note(built.returncode == 0, f'replay build {mode}')
            if not binary.exists():
                continue
            result = run(f'replay-directed-{mode}', [str(binary), *names])
            note(result.returncode == 0 and f'Replayed {len(names)} traces (runprogress)' in result.stdout and
                 'leaks=0 bad_frees=0' in result.stdout, f'directed replay {mode}')
            if corpus:
                result = run(f'replay-seeded-{mode}', [str(binary), *map(str, corpus)])
                note(result.returncode == 0 and f'Replayed {len(corpus)} traces (runprogress)' in result.stdout and
                     'leaks=0 bad_frees=0' in result.stdout, f'seeded replay {mode}')

        # Compiling semantic mutants. Each one builds, fails the named witness at the
        # named step and operation, and shows the expected field divergences. The
        # restored source passes the same witness again.
        note(len(replay_controls) >= 6, 'replay controls cover the six approved faults')

        def mutant_tree(label, package):
            tree = scratch / f'replay-tree-{label}'
            (tree / 'odin').mkdir(parents=True)
            copies = {'runprogress', package}
            for entry in sorted((ROOT / 'odin').iterdir()):
                if entry.name not in copies:
                    (tree / 'odin' / entry.name).symlink_to(entry)
            (tree / 'vendor').symlink_to(ROOT / 'vendor')
            (tree / 'examples').symlink_to(ROOT / 'examples')
            for copied in sorted(copies):
                shutil.copytree(ROOT / 'odin' / copied, tree / 'odin' / copied, symlinks=True)
            return tree

        def replay_tree(label, tree, trace):
            binary = scratch / f'replay-{label}'
            built = run(f'control-{label}-build', ['odin', 'build', str(tree / 'odin' / 'runprogress' / 'replay'), *check_modes.plain(),
                                                   '-vet', '-out:' + str(binary)])
            if built.returncode != 0 or trace not in traces:
                return None
            return run(f'control-{label}', [str(binary), str(traces[trace])])

        for control in replay_controls if faults else ():
            name = control['name']
            tree = mutant_tree(name, control['package'])
            source = tree / 'odin' / control['package'] / control['file']
            original = source.read_text()
            text = original
            anchors_ok = True
            for edit in control['edits']:
                anchors_ok = anchors_ok and original.count(edit['anchor']) == 1
                text = text.replace(edit['anchor'], edit['mutant'])
            note(anchors_ok, f'replay control {name}: every anchor present once')
            if not anchors_ok:
                continue
            source.write_text(text)
            broken = replay_tree(name + '-mutant', tree, control['trace'])
            head = f"{traces.get(control['trace'], '')} step {control['step']} action {control['action']} kind STATE_MISMATCH"
            lines = broken.stdout.splitlines() if broken is not None else []
            fields = [l.strip().split(':')[0][len('field '):] for l in lines if l.strip().startswith('field ')]
            note(broken is not None and broken.returncode == 1 and head in lines,
                 f'replay control {name}: mutant fails {control["trace"]} at step {control["step"]} ({control["action"]})')
            note(set(control['require']) <= set(fields) and set(fields) <= set(control['allow']),
                 f'replay control {name}: field divergences {fields}')
            source.write_text(original)
            restored = replay_tree(name + '-restored', tree, control['trace'])
            note(restored is not None and restored.returncode == 0, f'replay control {name}: restored passes')
            note(source.read_text() == (ROOT / 'odin' / control['package'] / control['file']).read_text(),
                 f'replay control {name}: source restored')

        deps = ['mise', 'exec', '--', 'python', '.agents/skills/odin-package-design/scripts/deps.py']
        banned = ('runhost', 'runstore', 'cmd', 'adapter', 'aicli', 'tui')
        # odin/flowrun (a required dependency) itself imports odin/adapter, so adapter belongs to the
        # permitted transitive baseline and cannot be forbidden in the closure. Every other banned
        # package stays forbidden transitively, and all of them stay banned as direct imports.
        forbidden = [f'odin/{p}' for p in banned if p != 'adapter' and (ROOT / 'odin' / p).is_dir()]
        baseline = ['odin/recovery', 'odin/runstate', 'odin/flowrun', 'odin/adapter']

        def direct_imports(folder):
            hits = []
            for src in sorted(folder.glob('*.odin')):
                for line in src.read_text().splitlines():
                    line = line.strip()
                    if line.startswith('import ') and any(
                            re.search(r'"(\.\./)+' + name + r'(/[^"]*)?"', line) for name in banned):
                        hits.append(f'{src.name}: {line}')
            return hits

        for label, folder in (('runprogress', PKG), ('replay consumer', PKG / 'replay')):
            hits = direct_imports(folder)
            note(not hits, f'no direct import of a banned package in {label}: {hits}')
        args = deps + ['odin/runprogress']
        for p in baseline:
            args += ['--require', p]
        for p in forbidden:
            args += ['--forbid', p]
        note(run('deps-runprogress', args).returncode == 0, 'dependency boundary odin/runprogress')
        args = deps + ['odin/runprogress/replay', '--require', 'odin/runprogress']
        for p in baseline:
            args += ['--require', p]
        for p in forbidden:
            args += ['--forbid', p]
        note(run('deps-replay', args).returncode == 0, 'dependency boundary external replay consumer')

    if failures:
        print('run-progress check FAILED:', failures, 'logs', work, flush=True)
        return 1
    print('run-progress check ok, logs', work, flush=True)
    return 0


if __name__ == '__main__':
    sys.exit(main())
