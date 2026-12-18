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

APPROVED = {
    'odin/agentusage/design.md': 'c75a3a70cce9c46b7f6bb362f54f0b062d1af35c293ef1f01ef1739fc87d5084',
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


def main():
    os.chdir(ROOT)
    evidence = ROOT / '.raven' / 'agentusage-check'
    evidence.mkdir(parents=True, exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix='control.', dir=evidence))
    failures = []

    def note(ok, label):
        if not ok:
            failures.append(label)
            print('FAIL:', label, flush=True)
        return ok

    # Checkout-hashed scratch via scripts/odin_paths.build_dir, falling
    # back to .raven scratch when the build root is not writable here.
    try:
        scratch_parent = build_dir(ROOT)
        probe = Path(tempfile.mkdtemp(prefix='probe.', dir=scratch_parent))
        probe.rmdir()
    except OSError:
        scratch_parent = evidence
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

        # Lean proof audit.
        proof = run('lean-proof', ['sh', 'scripts/verify-design.sh', 'agentusage', 'check'])
        note(proof.returncode == 0 and 'axiom audit ok' in proof.stdout, 'Lean proof audit')

        # Quint check + directed runs with ITF output.
        note(run('quint-check', ['mise', 'exec', '--', '.raven/raven', 'quint', 'check',
                                 'odin/agentusage/model.qnt']).returncode == 0, 'Quint check')
        directed_dir = work / 'directed'
        directed_dir.mkdir(exist_ok=True)
        directed = run('quint-directed', [
            'mise', 'exec', '--', 'quint', 'test', 'odin/agentusage/model.qnt',
            '--backend', 'rust', '--match', '_run$', f'--seed={SEED}',
            '--out-itf', str(directed_dir / '{test}.itf.json')])
        traces = {p.name[:-len('.itf.json')]: p for p in sorted(directed_dir.glob('*_run.itf.json'))}
        want_names = {'worked_run', 'rc3_run', 'reset_replay_run', 'conflict_run',
                      'discard_run', 'partial_run', 'bad_key_run', 'sealed_exhaustion_run'}
        note(directed.returncode == 0 and set(traces) == want_names and '8 passing' in directed.stdout,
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
        for mode, extra in (('debug', []), ('speed', ['-o:speed'])):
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

        # Seeded random ITF replay through the production runner.
        seeded = run('quint-seeded', ['mise', 'exec', '--', '.raven/raven', 'quint', 'test',
                                      'odin/agentusage/model.qnt', 'safe',
                                      str(SEEDED_TRACES), str(SEEDED_DEPTH), str(SEED)],
                     {'RAVEN_RUNNER': 'odin/agentusage/replay'})
        note(seeded.returncode == 0 and
             f'Replayed {SEEDED_TRACES} traces (agentusage) leaks=0 bad_frees=0' in seeded.stdout and
             'No violation found' in seeded.stdout, 'Quint seeded replay')

        # Dependency boundaries.
        closures = {
            'odin/agentusage': {'odin/agentusage', 'vendor/miko/agent'},
            'odin/agentusage/replay': {'odin/agentusage', 'odin/agentusage/replay',
                                       'vendor/miko/agent', 'vendor/raven/quint-odin'},
        }
        forbidden = ('odin/cmd', 'odin/flowrun', 'odin/aicli', 'odin/adapter',
                     'odin/agentpolicy', 'odin/agentquota', 'vendor/odin-graphql')
        for entry, want in closures.items():
            args = ['mise', 'exec', '--', 'python',
                    '.agents/skills/odin-package-design/scripts/deps.py', entry]
            for req in sorted(want):
                args += ['--require', req]
            for bad in forbidden:
                args += ['--forbid', bad]
            result = run('deps-' + entry.rsplit('/', 1)[-1], args)
            got = {line.strip() for line in result.stdout.splitlines()
                   if line.strip() and (ROOT / line.strip()).is_dir()}
            note(result.returncode == 0 and got == want, 'dependency boundary ' + entry)

        # Odin check + native suites in both modes.
        note(run('odin-check', ['odin', 'check', 'odin/agentusage', '-no-entry-point',
                                '-vet']).returncode == 0, 'odin check')
        for mode in ('none', 'speed'):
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
            bad_cases.append(('trailing-junk', {'raw': json.dumps(base).encode() + b' x'}, 'PARSE'))
            for name, kw, kind in bad_cases:
                bad, _ = replay_doc('malformed-' + name + '.itf.json', **kw)
                note(bad.returncode == 1 and f'kind {kind}' in bad.stdout, 'malformed trace ' + name)

        # Production-code mutants from a scratch copy (checkout untouched).
        if traces.get('worked_run') and traces.get('reset_replay_run'):
            copy_root = scratch / 'tree'
            (copy_root / 'odin').mkdir(parents=True)
            (copy_root / 'vendor' / 'raven').mkdir(parents=True)
            shutil.copytree(PKG, copy_root / 'odin' / 'agentusage', symlinks=True)
            shutil.copytree(ROOT / 'vendor' / 'miko', copy_root / 'vendor' / 'miko', symlinks=True)
            shutil.copytree(ROOT / 'vendor' / 'raven' / 'quint-odin',
                            copy_root / 'vendor' / 'raven' / 'quint-odin', symlinks=True)
            ledger_src = copy_root / 'odin' / 'agentusage' / 'ledger.odin'
            convert_src = copy_root / 'odin' / 'agentusage' / 'convert.odin'
            render_src = copy_root / 'odin' / 'agentusage' / 'render.odin'
            originals = {p: p.read_text() for p in (ledger_src, convert_src, render_src)}

            def scratch_replay(label):
                out_bin = work / (label + '-replay')
                built = run(label + '-build', ['odin', 'build',
                                               str(copy_root / 'odin/agentusage/replay'), '-vet',
                                               '-out:' + str(out_bin)])
                return built, out_bin

            def prod_mutant(label, path, anchor, replacement, trace_name, step, action, field, exp, act):
                if anchor not in originals[path]:
                    note(False, label + ' (anchor missing)')
                    return
                pristine_bin = work / (label + '-pristine-replay')
                built_p = run(label + '-pristine-build', ['odin', 'build',
                                                          str(copy_root / 'odin/agentusage/replay'), '-vet',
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
                        'if ok && last_matches_obs(slot, ev, s) {\n\t\t\treturn .Duplicate\n\t\t}',
                        'if ok && last_matches_obs(slot, ev, s) {\n\t\t\treturn .Applied\n\t\t}',
                        'reset_replay_run', 4, 'observe', 'status', 'Duplicate', 'Applied')
            prod_mutant('prod-presence-loss', ledger_src,
                        'if .Input in delta.present { out.present += {.Input}; out.input_tokens = delta.input_tokens }',
                        'if false { out.present += {.Input}; out.input_tokens = delta.input_tokens }',
                        'worked_run', 2, 'observe', 'curAdd', '10', '-1')
            prod_mutant('prod-reset-loss', ledger_src,
                        'cand.banked_sum[i] = sum',
                        'cand.banked_sum[i] = cand.banked_sum[i] + (sum - sum)',
                        'worked_run', 4, 'observe', 'bankSum', '7', '0')
            prod_mutant('prod-cost-rounding', convert_src,
                        'scaled := u128(sig) * u128(NANO_SCALE)',
                        'scaled := u128(sig) * (u128(NANO_SCALE) / 2)',
                        'worked_run', 2, 'observe', 'curAdd', '250000000', '125000000')
            prod_mutant('prod-duplicate-finish', ledger_src,
                        'if ok && last_matches_fin(slot, rc, s) {\n\t\t\t\treturn .Duplicate\n\t\t\t}',
                        'if ok && last_matches_fin(slot, rc, s) {\n\t\t\t\tslot.sequence = rc.sequence + 100\n\t\t\t\treturn .Applied\n\t\t\t}',
                        'worked_run', 6, 'finish', 'status', 'Duplicate', 'Applied')

            # Reversed render output: native test must name the failure.
            anchor = '"claude" if row.key.provider == .Claude_Code else "codex"'
            if anchor in originals[render_src]:
                test_args = ['odin', 'test', str(copy_root / 'odin/agentusage'), '-vet', '-o:speed',
                             '-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true', '-define:ODIN_TEST_THREADS=1',
                             '-define:ODIN_TEST_NAMES=agentusage.render_exact_and_short_buffer']
                pre = run('render-pristine-test', ['mise', 'exec', '--', *test_args])
                render_src.write_text(originals[render_src].replace(
                    anchor, '"codex" if row.key.provider == .Claude_Code else "claude"'))
                bad = run('render-mutant-test', ['mise', 'exec', '--', *test_args])
                render_src.write_text(originals[render_src])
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
