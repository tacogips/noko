#!/usr/bin/env python3
"""Independent R4 command gate for odin/agentusage.

Runs the Lean proof audit, Quint check + directed runs, seeded Rust-Quint
ITF replay (400 traces, depth 14, seed 12345) against the production
replay binary, trace-mutation and production-code mutant controls built
from a scratch copy, dependency boundary checks, and native suites in
checked and optimized modes. Exit 0 only when every stage passes.
Complete per-stage logs are written under .raven/agentusage-check/.

Host integration (adapter/aicli/flowrun joins) is covered by the
consumer gates recorded in implementation.md, not by this package
gate. Still pending outside this package and not claimed here:
GraphQL and restart coverage (RC3/RC5/RC6 consumer tests, P6 gates).
"""
import copy
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / 'odin' / 'agentusage'
sys.path.insert(0, str(ROOT / 'scripts'))
from odin_paths import build_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

APPROVED = {
    'odin/agentusage/design.md': 'c75a3a70cce9c46b7f6bb362f54f0b062d1af35c293ef1f01ef1739fc87d5084',
    'odin/agentusage/design-review.md': 'd1232ffe221a0d964f4d9fdb81a9732e503388e0876d0ff17951ffe28516c5de',
    'odin/agentusage/proofs/Agentusage.lean': '3af025588b04af83d2e18fc76d1b492db1d57957480a8fb2c88e56169e21aa9c',
}
SEED = 12345
SEEDED_TRACES = 400
SEEDED_DEPTH = 14


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def value(v):
    if isinstance(v, dict) and '#bigint' in v:
        return int(v['#bigint'])
    if isinstance(v, dict):
        return {k: value(x) for k, x in v.items()}
    if isinstance(v, list):
        return [value(x) for x in v]
    return v



def compare_vectors(expected_rows, actual_rows):
    if expected_rows is None or actual_rows is None:
        return 'missing vector records'
    if len(expected_rows) != len(actual_rows):
        return f'record count: expected {len(expected_rows)}, actual {len(actual_rows)}'
    for expected_row, actual_row in zip(expected_rows, actual_rows):
        if expected_row != actual_row:
            if expected_row[:3] != actual_row[:3]:
                return f'record identity: expected {expected_row[:3]}, actual {actual_row[:3]}'
            return (f'{expected_row[0]} step {expected_row[1]} {expected_row[2]}: '
                    f'expected {expected_row[3]}, actual {actual_row[3]}')
    return None

def wrong_result_control(baseline_ok, built_ok, expected, mutated, restored, comparator=compare_vectors):
    diagnostic = comparator(expected, mutated)
    print('vector mutant comparator:', diagnostic)
    return (baseline_ok and built_ok and
            diagnostic == 'mixed_routes step 8 summary.claude.sealed: expected 0, actual 1' and
            comparator(expected, restored) is None)


VECTOR_GUARD = "if !filter_matches(filter, slot.key.provider) {"
RENDER_LABELS = ('label = "claude"', 'label = "codex"')
PRODUCTION_ANCHORS = {
    'prod-duplicate-observe': ('ledger.odin', 'if ok && last_matches_obs(slot, ev, s) {\n\t\t\treturn .Duplicate\n\t\t}'),
    'prod-presence-loss': ('ledger.odin', 'if .Input in delta.present { out.present += {.Input}; out.input_tokens = delta.input_tokens }'),
    'prod-reset-loss': ('ledger.odin', 'cand.banked_sum[i] = sum'),
    'prod-cost-rounding': ('convert.odin', 'scaled := u128(sig) * u128(NANO_SCALE)'),
    'prod-duplicate-finish': ('ledger.odin', 'if ok && last_matches_fin(slot, rc, s) {\n\t\t\t\treturn .Duplicate\n\t\t\t}'),
}

def main():
    faults = fault_controls.wanted("test:agentusage", [
        ("vector filter", PKG / "ledger.odin", VECTOR_GUARD),
        ("render labels", PKG / "provider.odin", RENDER_LABELS),
        *((name, PKG / file, old) for name, (file, old) in PRODUCTION_ANCHORS.items()),
    ])
    os.chdir(ROOT)
    if not os.environ.get('RAVEN_RUN_DIR'):
        os.execv('.raven/raven', ['.raven/raven', 'builds', 'run', '--',
                                  sys.executable, str(Path(__file__).resolve())])
    evidence = ROOT / '.raven' / 'agentusage-check'
    evidence.mkdir(parents=True, exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix='control.', dir=evidence))
    failures = []


    def note(ok, label):
        if not ok:
            failures.append(label)
            print('FAIL:', label, flush=True)
        return ok

    scratch_parent = Path(os.environ['RAVEN_RUN_DIR'])
    with tempfile.TemporaryDirectory(prefix='run.', dir=scratch_parent) as scratch:
        scratch = Path(scratch)
        env = dict(os.environ, TMPDIR=str(scratch), TMP=str(scratch), TEMP=str(scratch))

        def run(name, args, extra_env=None):
            result = subprocess.run(args, env=dict(env, **(extra_env or {})),
                                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                    text=True)
            log = work / (name + '.log')
            log.write_text('$ ' + ' '.join(map(str, args)) + '\n' + result.stdout +
                           '\nexit ' + str(result.returncode) + '\n')
            print(name, 'exit', result.returncode, 'log', log, flush=True)
            return result

        # Approved inputs preserved.
        for rel, want in APPROVED.items():
            note(sha256(ROOT / rel) == want, 'approved digest ' + rel)
        review_first = (PKG / 'design-review.md').read_text().splitlines()[0]
        note(review_first == 'APPROVED', 'design-review APPROVED')

        comparator_test = run('vector-comparator-test', [sys.executable, str(PKG / 'tests/test_vector_comparator.py')])
        note(comparator_test.returncode == 0, 'vector comparator regression')

        # Lean proof audit.
        proof = run('lean-proof', ['sh', 'scripts/verify-design.sh', 'agentusage', 'check'])
        note(proof.returncode == 0 and 'axiom audit ok' in proof.stdout, 'Lean proof audit')

        # Shared executable decisions: compare every ordered record, including
        # its case, step and field. A failed build or malformed stream fails closed.
        vectors = PKG / 'vectors'
        inputs = vectors / 'inputs.tsv'
        rows = [line.split('\t') for line in inputs.read_text().splitlines()
                if line and not line.startswith('#') and not line.startswith('case\t')]
        steps = [(row[0], row[1]) for row in rows]
        anchors = {'mixed_routes', 'replace_correction', 'refusals',
                   'invalid_and_range', 'wide_intervals', 'discard'}
        note(len(steps) == len(set(steps)) and anchors <= {x[0] for x in steps},
             'vector named anchors and unique steps')
        olean = run('vectors-olean', ['mise', 'exec', '--', '.raven/raven', 'lean',
                                      'olean', str(PKG / 'proofs/Agentusage.lean')],
                    {'RAVEN_LEAN_SRC': str(PKG / 'proofs'), 'RAVEN_LEAN_OLEAN': str(work / 'olean')})
        lean = run('vectors-lean', ['mise', 'exec', '--', 'lean', '--run',
                                    str(PKG / 'proofs/Vectors/Decisions.lean'), str(inputs)],
                   {'LEAN_PATH': str(work / 'olean')}) if olean.returncode == 0 else None

        def records(result):
            if result is None or result.returncode != 0:
                return None
            lines = [line.split('\t') for line in result.stdout.splitlines()]
            if not lines or any(len(line) != 4 for line in lines):
                return None
            observed = list(dict.fromkeys((line[0], line[1]) for line in lines))
            keys = [(line[0], line[1], line[2]) for line in lines]
            if observed != steps or len(keys) != len(set(keys)):
                return None
            return lines

        expected = records(lean)
        note(expected is not None, 'vector Lean records')
        anchor_values = {
            ('mixed_routes', '2', 'status'): 'Applied',
            ('mixed_routes', '3', 'status'): 'Applied',
            ('mixed_routes', '5', 'status'): 'Applied',
            ('mixed_routes', '6', 'status'): 'Applied',
            ('mixed_routes', '7', 'status'): 'Applied',
            ('mixed_routes', '8', 'status'): 'Applied',
            ('mixed_routes', '8', 'summary.claude.sealed'): '0',
            ('mixed_routes', '8', 'summary.codex.sealed'): '1',
            ('mixed_routes', '9', 'status'): 'Applied',
            ('mixed_routes', '11', 'status'): 'Duplicate',
            ('mixed_routes', '12', 'status'): 'Conflict',
            ('mixed_routes', '13', 'status'): 'Closed',
            ('replace_correction', '5', 'status'): 'Applied',
            ('replace_correction', '5', 'slot.1.input.current'): '5',
            ('replace_correction', '5', 'slot.1.output.current'): 'absent',
            ('replace_correction', '6', 'status'): 'Applied',
            ('invalid_and_range', '3', 'status'): 'Invalid_Usage',
            ('invalid_and_range', '4', 'status'): 'Invalid_Usage',
            ('invalid_and_range', '5', 'status'): 'Range',
            ('invalid_and_range', '6', 'status'): 'Applied',
            ('invalid_and_range', '7', 'status'): 'Applied',
            ('wide_intervals', '4', 'status'): 'Applied',
            ('wide_intervals', '5', 'status'): 'Applied',
            ('wide_intervals', '5', 'slot.1.input.sum'): '36893488147419103230',
            ('discard', '4', 'status'): 'Applied',
            ('discard', '5', 'status'): 'Applied',
            ('discard', '5', 'slot.1.input.sum'): '0',
        }
        def anchored(result):
            if result is None:
                return False
            lookup = {tuple(row[:3]): row[3] for row in result}
            return all(lookup.get(key) == val for key, val in anchor_values.items())

        note(anchored(expected), 'vector Lean behavioral anchors')

        baseline_ok = True
        for mode, flags in check_modes.select((('debug', check_modes.plain()), ('speed', ['-o:speed']))):
            binary = work / ('vectors-' + mode)
            build = run('vectors-build-' + mode, ['mise', 'exec', '--', 'odin', 'build',
                        str(vectors), '-vet', *flags, '-out:' + str(binary)])
            actual = run('vectors-run-' + mode, [str(binary), str(inputs)]) if build.returncode == 0 else None
            got = records(actual)
            passed = compare_vectors(expected, got) is None and anchored(got)
            note(passed, 'vector strict records and anchors ' + mode)
            baseline_ok = baseline_ok and passed

        # Check the executable consumer's dependency closure as well.
        dep = run('deps-vectors', ['mise', 'exec', '--', 'python',
                  '.agents/skills/odin-package-design/scripts/deps.py',
                  'odin/agentusage/vectors', '--require', 'odin/agentusage',
                  '--require', 'odin/agentusage/vectors', '--require', 'vendor/miko/agent'])
        paths = {line.strip() for line in dep.stdout.splitlines()
                 if line.strip() and (ROOT / line.strip()).is_dir()}
        note(dep.returncode == 0 and paths == {'odin/agentusage', 'odin/agentusage/vectors',
                                               'vendor/miko/agent'}, 'vector dependency boundary')
        # Change an actual returned status in a disposable copy, then rebuild
        # the restored source. Require the precise record to change.
        if faults:
            tree = scratch / 'vector-control'
            (tree / 'odin').mkdir(parents=True)
            (tree / 'vendor').mkdir()
            shutil.copytree(PKG, tree / 'odin/agentusage', symlinks=True)
            shutil.copytree(ROOT / 'vendor/miko', tree / 'vendor/miko', symlinks=True)
            source = tree / 'odin/agentusage/ledger.odin'
            original = source.read_text()
            anchor = VECTOR_GUARD
            replacement = 'if false {'
            control_ok = original.count(anchor) == 1
            if control_ok:
                source.write_text(original.replace(anchor, replacement))
                mutant = work / 'vectors-mutant'
                built = run('vectors-mutant-build', ['mise', 'exec', '--', 'odin', 'build',
                            str(tree / 'odin/agentusage/vectors'), *check_modes.plain(), '-vet', '-out:' + str(mutant)])
                bad = run('vectors-mutant-run', [str(mutant), str(inputs)]) if built.returncode == 0 else None
                mutated = records(bad)
                source.write_text(original)
                restored = work / 'vectors-restored'
                rebuilt = run('vectors-restored-build', ['mise', 'exec', '--', 'odin', 'build',
                              str(tree / 'odin/agentusage/vectors'), *check_modes.plain(), '-vet', '-out:' + str(restored)])
                clean = run('vectors-restored-run', [str(restored), str(inputs)]) if rebuilt.returncode == 0 else None
                control_ok = wrong_result_control(
                    baseline_ok, built.returncode == 0 and rebuilt.returncode == 0,
                    expected, mutated, records(clean))
            note(control_ok, 'vector wrong-result control')

        # Quint check + directed runs with ITF output.
        note(run('quint-check', ['mise', 'exec', '--', '.raven/raven', 'quint', 'check',
                                 'odin/agentusage/model.qnt']).returncode == 0, 'Quint check')
        directed_dir = work / 'directed'
        directed_dir.mkdir(exist_ok=True)
        directed = run('quint-directed', [
            'mise', 'exec', '--', 'quint', 'test', 'odin/agentusage/model.qnt',
            '--backend', 'rust', '--match', '(_run|mixedRoutesTest)$', f'--seed={SEED}',
            '--out-itf', str(directed_dir / '{test}.itf.json')])
        traces = {p.name[:-len('.itf.json')]: p for p in sorted(directed_dir.glob('*.itf.json'))}
        want_names = {'worked_run', 'rc3_run', 'reset_replay_run', 'conflict_run',
                      'discard_run', 'partial_run', 'bad_key_run', 'sealed_exhaustion_run', 'mixedRoutesTest'}
        note(directed.returncode == 0 and set(traces) == want_names and '9 passing' in directed.stdout,
             'Quint directed runs')

        # Coverage over directed traces.
        counts = {}

        def hit(k):
            counts[k] = counts.get(k, 0) + 1

        for path in traces.values():
            for s in json.loads(path.read_text())['states']:
                sv = value(s)
                hit(f"op:{sv['inp']['op']}:{sv['status']}")
                if sv['inp']['op'] == 'observe' and sv['inp']['kind'] == 'Reset' and sv['status'] == 'Applied':
                    hit('reset:applied')
                if sv['inp']['op'] == 'finish' and sv['inp']['mode'] == 'Discard' and sv['status'] == 'Applied':
                    hit('discard:applied')
                if sv['inp']['op'] == 'reserve' and sv['status'] == 'Applied':
                    hit(f"reserve-owner:{sv['inp']['owner']}")
        required = ['op:reserve:Applied', 'op:reserve:Duplicate', 'op:observe:Applied',
                    'op:observe:Duplicate', 'op:observe:Conflict', 'op:observe:Stale',
                    'op:observe:Wrong_Run', 'op:observe:Invalid_Key', 'op:observe:Wrong_Owner',
                    'op:finish:Applied', 'op:finish:Duplicate', 'op:finish:Conflict',
                    'op:finish:Closed', 'op:finish:Invalid_Event',
                    'reset:applied', 'discard:applied', 'reserve-owner:1', 'reserve-owner:2']
        missing = [r for r in required if counts.get(r, 0) < 1]
        (work / 'coverage.json').write_text(json.dumps(counts, indent=1, sort_keys=True))
        note(not missing, f'Quint coverage (missing {missing})')

        # Replay builds (debug + speed) and directed replay.
        replay_bins = {}
        for mode, extra in check_modes.select((('debug', check_modes.plain()), ('speed', ['-o:speed']))):
            binary = work / f'replay-{mode}'
            built = run(f'replay-build-{mode}', ['odin', 'build', 'odin/agentusage/replay',
                                                 '-vet', *extra, '-out:' + str(binary)])
            replay_bins[mode] = binary
            note(built.returncode == 0, f'replay build {mode}')
        for mode, binary in replay_bins.items():
            if binary.exists():
                result = run(f'replay-directed-{mode}', [str(binary), *[str(traces[n]) for n in sorted(traces)]])
                note(result.returncode == 0 and
                     f'Replayed {len(traces)} traces (agentusage) leaks=0 bad_frees=0' in result.stdout,
                     f'directed replay {mode}')

        # Checked-in regression traces must replay on the same binary.
        checked_in = sorted((PKG / 'replay' / 'tests').glob('*.itf.json'))
        if replay_bins.get('debug') and replay_bins['debug'].exists() and checked_in:
            result = run('replay-checked-in', [str(replay_bins['debug']),
                                               *[str(p) for p in checked_in]])
            note(result.returncode == 0 and
                 f'Replayed {len(checked_in)} traces (agentusage) leaks=0 bad_frees=0' in result.stdout,
                 'checked-in replay traces')

        # Retain the generated corpus until it has been replayed and measured.
        seeded_dir = scratch / 'seeded'
        seeded_dir.mkdir()
        seeded = run('quint-seeded', ['mise', 'exec', '--', 'quint', 'run',
                     'odin/agentusage/model.qnt', '--backend', 'rust', '--invariant', 'safe',
                     '--max-samples', str(SEEDED_TRACES), '--n-traces', str(SEEDED_TRACES),
                     '--max-steps', str(SEEDED_DEPTH), '--seed', str(SEED),
                     '--out-itf', str(seeded_dir / '{seq}.itf.json')])
        corpus = sorted(seeded_dir.glob('*.itf.json'))
        seeded_replay = run('replay-seeded', [str(replay_bins['debug']), *map(str, corpus)]) if corpus and replay_bins['debug'].exists() else None
        resets = seals = 0
        for path in corpus:
            states = [value(s) for s in json.loads(path.read_text())['states']]
            resets += sum(s['inp']['op'] == 'observe' and s['inp']['kind'] == 'Reset' and s['status'] == 'Applied' for s in states)
            seals += sum(s['inp']['op'] == 'finish' and s['status'] == 'Applied' for s in states)
        (work / 'seeded-coverage.json').write_text(json.dumps({'traces': len(corpus), 'accepted_resets': resets, 'sealed_rows': seals}, indent=1))
        note(seeded.returncode == 0 and len(corpus) == SEEDED_TRACES and
             seeded_replay is not None and seeded_replay.returncode == 0 and
             f'Replayed {SEEDED_TRACES} traces (agentusage) leaks=0 bad_frees=0' in seeded_replay.stdout and
             resets > 0 and seals > 0, 'Quint seeded replay and coverage')

        # Dependency boundaries.
        closures = {
            'odin/agentusage': {'odin/agentusage', 'vendor/miko/agent'},
            'odin/agentusage/replay': {'odin/agentusage', 'odin/agentusage/replay',
                                       'vendor/miko/agent', 'vendor/raven/quint-odin'},
        }
        forbidden = ('odin/cmd', 'odin/flowrun', 'odin/aicli', 'odin/adapter', 'odin/codexturn',
                     'odin/agentpolicy', 'odin/agentquota', 'vendor/odin-graphql')
        for entry, want in closures.items():
            args = ['mise', 'exec', '--', 'python',
                    '.agents/skills/odin-package-design/scripts/deps.py', entry]
            for req in sorted(want):
                args += ['--require', req]
            for bad in forbidden:
                # deps.py accepts only directories present in this checkout.
                # The exact closure comparison below still rejects any extra
                # dependency, including a forbidden directory added later.
                if (ROOT / bad).is_dir():
                    args += ['--forbid', bad]
            result = run('deps-' + entry.rsplit('/', 1)[-1], args)
            got = {line.strip() for line in result.stdout.splitlines()
                   if line.strip() and (ROOT / line.strip()).is_dir()}
            note(result.returncode == 0 and got == want, 'dependency boundary ' + entry)

        # Odin check + native suites in both modes.
        note(run('odin-check', ['odin', 'check', 'odin/agentusage', '-no-entry-point',
                                '-vet']).returncode == 0, 'odin check')
        for mode in check_modes.select(('none', 'speed')):
            result = run(f'native-{mode}', [
                'mise', 'exec', '--', 'odin', 'test', 'odin/agentusage', '-vet', '-o:' + mode,
                '-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true',
                '-define:ODIN_TEST_THREADS=1',
                '-out:' + str(work / f'native-{mode}')])
            m = re.search(r'Finished (\d+) tests', result.stdout)
            note(result.returncode == 0 and 'All tests were successful' in result.stdout and
                 m and int(m.group(1)) >= 18, f'native tests ({mode})')

        # Trace-level negative controls on worked_run.
        binary = replay_bins.get('debug')
        worked_path = traces.get('worked_run')

        def replay_doc(name, doc=None, raw=None):
            path = work / name
            path.write_bytes(raw if raw is not None else json.dumps(doc).encode())
            return run('trace-' + name.replace('.itf.json', '').replace('/', '-'),
                       [str(binary), str(path)]), path

        if binary and binary.exists() and worked_path:
            base = json.loads(worked_path.read_text())
            clean = run('worked-pristine', [str(binary), str(worked_path)])
            note(clean.returncode == 0, 'worked trace pristine')

            def expect_mutation(name, mutate, step, action, field, expected, actual):
                doc = copy.deepcopy(base)
                mutate(doc)
                bad, _ = replay_doc(name + '.itf.json', doc)
                exact = (f'step {step} action {action} kind STATE_MISMATCH' in bad.stdout and
                         f'field {field}: expected {expected} actual {actual}' in bad.stdout)
                note(bad.returncode == 1 and exact, 'trace mutant ' + name)

            expect_mutation('oracle-projection', lambda d: d['states'][5]['reference']['allSummary']['fields'][0].__setitem__(
                                'sum', {'#bigint': '1'}),
                            5, 'finish', 'allSummary.fields[0].sum', '1', '9')
            expect_mutation('status', lambda d: d['states'][6].__setitem__('status', 'Applied'),
                            6, 'finish', 'status', 'Applied', 'Duplicate')
            expect_mutation('epoch', lambda d: d['states'][4]['st']['slots'][0].__setitem__(
                                'epoch', {'#bigint': '1'}),
                            4, 'observe', 'epoch', '1', '2')
            expect_mutation('costsum', lambda d: d['states'][5]['st']['sum'].__setitem__(
                                'costSum', {'#bigint': '0'}),
                            5, 'finish', 'costSum', '0', '250000000')
            expect_mutation('presence', lambda d: d['states'][2]['st']['slots'][0]['curAdd'].__setitem__(
                                0, {'#bigint': '-1'}),
                            2, 'observe', 'curAdd', '-1', '10')

            bad_cases = []
            missing = copy.deepcopy(base)
            del missing['states'][2]['status']
            bad_cases.append(('missing-status', {'doc': missing}, 'DECODE'))
            extra = copy.deepcopy(base)
            extra['states'][2]['surplus'] = True
            bad_cases.append(('extra-field', {'doc': extra}, 'DECODE'))
            unknown = copy.deepcopy(base)
            unknown['states'][2]['inp']['op'] = 'frobnicate'
            bad_cases.append(('unknown-op', {'doc': unknown}, 'DECODE'))
            empty = copy.deepcopy(base)
            empty['states'] = []
            bad_cases.append(('empty-run', {'doc': empty}, 'BAD_TRACE'))
            encoded = json.dumps(base).encode()
            first_state = json.dumps(base['states'][0]).encode()
            state_start = encoded.index(first_state)
            truncated = encoded[:state_start + len(first_state) // 2]
            bad_cases.append(('truncated-state', {'raw': truncated}, 'PARSE'))
            bad_cases.append(('trailing-junk', {'raw': json.dumps(base).encode() + b' x'}, 'PARSE'))
            for name, kw, kind in bad_cases:
                bad, _ = replay_doc('malformed-' + name + '.itf.json', **kw)
                note(bad.returncode == 1 and f'kind {kind}' in bad.stdout, 'malformed trace ' + name)

        # Production-code mutants from a scratch copy (checkout untouched).
        if faults and traces.get('worked_run') and traces.get('reset_replay_run'):
            copy_root = scratch / 'tree'
            (copy_root / 'odin').mkdir(parents=True)
            (copy_root / 'vendor' / 'raven').mkdir(parents=True)
            shutil.copytree(PKG, copy_root / 'odin' / 'agentusage', symlinks=True)
            shutil.copytree(ROOT / 'vendor' / 'miko', copy_root / 'vendor' / 'miko', symlinks=True)
            shutil.copytree(ROOT / 'vendor' / 'raven' / 'quint-odin',
                            copy_root / 'vendor' / 'raven' / 'quint-odin', symlinks=True)
            ledger_src = copy_root / 'odin' / 'agentusage' / 'ledger.odin'
            convert_src = copy_root / 'odin' / 'agentusage' / 'convert.odin'
            provider_src = copy_root / 'odin' / 'agentusage' / 'provider.odin'
            originals = {p: p.read_text() for p in (ledger_src, convert_src, provider_src)}

            def scratch_replay(label):
                out_bin = work / (label + '-replay')
                built = run(label + '-build', ['odin', 'build',
                                               str(copy_root / 'odin/agentusage/replay'), *check_modes.plain(), '-vet',
                                               '-out:' + str(out_bin)])
                return built, out_bin

            def prod_mutant(label, path, anchor, replacement, trace_name, step, action, field, exp, act):
                if anchor not in originals[path]:
                    note(False, label + ' (anchor missing)')
                    return
                pristine_bin = work / (label + '-pristine-replay')
                built_p = run(label + '-pristine-build', ['odin', 'build',
                                                          str(copy_root / 'odin/agentusage/replay'), *check_modes.plain(), '-vet',
                                                          '-out:' + str(pristine_bin)])
                trace = traces[trace_name]
                pre = run(label + '-pristine', [str(pristine_bin), str(trace)])
                path.write_text(originals[path].replace(anchor, replacement))
                built_m, mutant_bin = scratch_replay(label)
                bad = run(label + '-mutant', [str(mutant_bin), str(trace)]) \
                    if built_m.returncode == 0 and mutant_bin.exists() else \
                    run(label + '-mutant-missing', ['true'])
                path.write_text(originals[path])
                built_r, restored_bin = scratch_replay(label + '-restored')
                good = run(label + '-restored', [str(restored_bin), str(trace)])
                exact = (f'step {step} action {action} kind STATE_MISMATCH' in bad.stdout and
                         f'field {field}: expected {exp} actual {act}' in bad.stdout)
                note(built_p.returncode == 0 and pre.returncode == 0 and
                     built_m.returncode == 0 and bad.returncode == 1 and exact and
                     built_r.returncode == 0 and good.returncode == 0,
                     'production mutant ' + label)

            prod_mutant('prod-duplicate-observe', ledger_src,
                        PRODUCTION_ANCHORS['prod-duplicate-observe'][1],
                        'if ok && last_matches_obs(slot, ev, s) {\n\t\t\treturn .Applied\n\t\t}',
                        'reset_replay_run', 4, 'observe', 'status', 'Duplicate', 'Applied')
            prod_mutant('prod-presence-loss', ledger_src,
                        PRODUCTION_ANCHORS['prod-presence-loss'][1],
                        'if false { out.present += {.Input}; out.input_tokens = delta.input_tokens }',
                        'worked_run', 2, 'observe', 'curAdd', '10', '-1')
            prod_mutant('prod-reset-loss', ledger_src,
                        PRODUCTION_ANCHORS['prod-reset-loss'][1],
                        'cand.banked_sum[i] = cand.banked_sum[i] + (sum - sum)',
                        'worked_run', 4, 'observe', 'bankSum', '7', '0')
            prod_mutant('prod-cost-rounding', convert_src,
                        PRODUCTION_ANCHORS['prod-cost-rounding'][1],
                        'scaled := u128(sig) * (u128(NANO_SCALE) / 2)',
                        'worked_run', 2, 'observe', 'curAdd', '250000000', '125000000')
            prod_mutant('prod-duplicate-finish', ledger_src,
                        PRODUCTION_ANCHORS['prod-duplicate-finish'][1],
                        'if ok && last_matches_fin(slot, rc, s) {\n\t\t\t\tslot.sequence = rc.sequence + 100\n\t\t\t\treturn .Applied\n\t\t\t}',
                        'worked_run', 6, 'finish', 'status', 'Duplicate', 'Applied')

            # Reversed render output: native test must name the failure.
            claude, codex = RENDER_LABELS
            labels = originals[provider_src]
            if labels.count(claude) == 1 and labels.count(codex) == 1:
                test_args = ['odin', 'test', str(copy_root / 'odin/agentusage'), '-vet', check_modes.tool(),
                             '-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true', '-define:ODIN_TEST_THREADS=1',
                             '-define:ODIN_TEST_NAMES=agentusage.render_exact_and_short_buffer']
                pre = run('render-pristine-test', ['mise', 'exec', '--', *test_args])
                provider_src.write_text(labels.replace(claude, 'label = "swap"')
                                        .replace(codex, claude)
                                        .replace('label = "swap"', codex))
                bad = run('render-mutant-test', ['mise', 'exec', '--', *test_args])
                provider_src.write_text(labels)
                good = run('render-restored-test', ['mise', 'exec', '--', *test_args])
                note(pre.returncode == 0 and 'successful' in pre.stdout and
                     bad.returncode != 0 and 'render_exact_and_short_buffer' in bad.stdout and
                     good.returncode == 0 and 'successful' in good.stdout,
                     'production mutant render-reversed')
            else:
                note(False, 'render-reversed (anchor missing)')

        # Approved inputs still pristine at the end.
        for rel, want in APPROVED.items():
            note(sha256(ROOT / rel) == want, 'approved digest preserved ' + rel)

    summary = work / 'summary.log'
    status_line = ('PASS: agentusage command gate (proof, Quint, seeded replay, mutants, '
                   'native suites, deps)') if not failures else ('FAIL: ' + ', '.join(failures))
    summary.write_text(status_line + f'\nwork={work}\nexit={0 if not failures else 1}\n')
    (ROOT / '.raven' / 'noko-agentusage-check.log').write_text(
        f'$ python odin/agentusage/check.py\n{status_line}\nlog={summary}\n'
        f'control={work}\nexit {0 if not failures else 1}\n')
    print(status_line, flush=True)
    print('summary', summary, flush=True)
    return 1 if failures else 0


if __name__ == '__main__':
    sys.exit(main())
