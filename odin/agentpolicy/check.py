#!/usr/bin/env python3
"""Independent R4 command gate for odin/agentpolicy.

Runs the Lean proofs and axiom audit, every Lean/Odin differential, the
native suites (parent, worker, offline process fixtures and the external
transition consumer) in checked and optimized modes, dependency boundary
checks, the Quint model with seeded production replay, pristine/mutant/
restored replay controls, and production-code mutant controls built from a
scratch copy. Exit 0 only when every stage passes. Complete per-stage logs
with exit statuses are written under .raven/agentpolicy-check/control.*/.

Pending outside this package and not claimed here: CLI, GraphQL, restart
and durable-host consumer coverage (RC1-RC7 host tests, P6 service gates).
"""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / 'scripts'))
from odin_paths import build_dir
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402


def main():
    mutants = [
        ('prod-charged', 's.charged = true', 's.charged = false',
         'charged', "charged", 2, 'dispatch', 'true', 'false'),
        ('prod-published', 's.published = s.charged && s.verdict == .Ok',
         's.published = s.charged', 'published', "final-stop-published",
         3, 'finish_stopped', 'false', 'true'),
        ('prod-oom', 'if f.result_out_of_memory { return .Out_Of_Memory }',
         'if false { return .Out_Of_Memory }', 'verdict', "oom-verdict",
         3, 'finish_oom', 'Out_Of_Memory', 'Ok'),
    ]
    faults = fault_controls.wanted("test:agentpolicy", [
        (name, "odin/agentpolicy/lifecycle.odin", old) for name, old, *_ in mutants
    ])
    os.chdir(ROOT)
    evidence = ROOT / '.raven' / 'agentpolicy-check'
    evidence.mkdir(parents=True, exist_ok=True)
    work = Path(tempfile.mkdtemp(prefix='control.', dir=evidence))
    # Resolve before any possible HOME change; only this private directory is removed.
    root = build_dir(ROOT)
    failures = []

    def note(ok, label):
        if not ok:
            failures.append(label)
            print('FAIL:', label, flush=True)
        return ok

    with tempfile.TemporaryDirectory(prefix='run.', dir=root) as scratch:
        env = dict(os.environ, TMPDIR=scratch, TMP=scratch, TEMP=scratch)

        def run(name, args, extra_env=None):
            result = subprocess.run(args, env=dict(env, **(extra_env or {})),
                                    stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                    text=True)
            log = work / (name + '.log')
            log.write_text('$ ' + ' '.join(map(str, args)) + '\n' + result.stdout +
                           '\nexit ' + str(result.returncode) + '\n')
            print(name, 'exit', result.returncode, 'log', log, flush=True)
            return result

        def differential(name, script, expect):
            result = run(name, [sys.executable, '-B', script, str(work / name)])
            ok = result.returncode == 0 and all(
                line in result.stdout.splitlines() for line in expect)
            return note(ok, name + ' differential')

        differential('assessment', 'odin/agentpolicy/tests/assessment/check.py', [
            f'{mode}: matched 1080 assessments and 160 settlements'
            for mode in check_modes.select(('none', 'speed'))]) and print(
            'Lean/Odin assessment and settlement comparisons passed in both modes', flush=True)
        differential('clock', 'odin/agentpolicy/tests/clock/check.py', [
            f'{m}: matched 1372 clock decisions' for m in check_modes.select(('none', 'speed'))])
        differential('clock-sequence', 'odin/agentpolicy/tests/clock_sequence/compare.py', [
            f'{m}: matched 16807 three-sample sequences' for m in check_modes.select(('none', 'speed'))])
        differential('stream-bounds', 'odin/agentpolicy/tests/stream_bounds/compare.py', [
            f'{m}: matched 343 stream byte bounds' for m in check_modes.select(('none', 'speed'))])
        differential('event-bounds', 'odin/agentpolicy/tests/event_bounds/compare.py', [
            f'{m}: matched 49 event count bounds' for m in check_modes.select(('none', 'speed'))])

        proof = run('lean-proof', ['sh', 'scripts/verify-design.sh', 'agentpolicy', 'check'])
        note(proof.returncode == 0 and 'axiom audit ok' in proof.stdout, 'Lean proof audit')

        # The value-only turnprofile package and the model syntax leaf it calls
        # are the only additions to each closure. The previous exact closures
        # stay listed so a test can assert nothing else changed.
        shared = {'odin/turnprofile', 'odin/profilemodels'}
        previous = {
            'odin/agentpolicy': {'odin/agentpolicy', 'vendor/miko/agent'},
            'odin/agentpolicy/replay': {'odin/agentpolicy', 'odin/agentpolicy/replay',
                                        'vendor/miko/agent', 'vendor/raven/quint-odin'},
            'odin/agentpolicy/worker': {'odin/agentpolicy', 'odin/agentpolicy/worker',
                                        'vendor/miko/agent', 'vendor/miko/claude',
                                        'vendor/miko/codex', 'vendor/miko/process',
                                        'vendor/miko/wire'},
        }
        closures = {entry: want | shared for entry, want in previous.items()}
        note(all(closures[entry] - shared == want and not (shared & want)
                 for entry, want in previous.items()),
             'closures differ from the previous ones only by ' + ', '.join(sorted(shared)))
        forbidden = ('odin/cmd', 'odin/flowrun', 'odin/adapter',
                     'vendor/odin-http-client', 'vendor/odin-graphql')
        for entry, want in closures.items():
            args = ['mise', 'exec', '--', 'python',
                    '.agents/skills/odin-package-design/scripts/deps.py', entry]
            for req in sorted(want):
                args += ['--require', req]
            for bad in forbidden:
                args += ['--forbid', bad]
            result = run('deps-' + entry.rsplit('/', 1)[-1], args)
            # deps.py prints one relative directory per line; stderr from
            # mise/odin is merged into stdout, so keep only real directories.
            got = {line.strip() for line in result.stdout.splitlines()
                   if line.strip() and (ROOT / line.strip()).is_dir()}
            note(result.returncode == 0 and got == want,
                 'dependency boundary ' + entry)

        # Offline process fixtures: rebuild the pinned Claude fixture from
        # its vendor source and create the scenario workspaces the tests use.
        # The scenario is the last path component of the fixture cwd, so
        # every scenario needs its own directory below.
        fixtures = ROOT / '.raven' / 'agentpolicy-fixtures'
        scenarios = ('model', 'chunky', 'crlf', 'error_result', 'bad_json',
                     'partial_exit', 'exit7', 'kill_self', 'deny_tool',
                     'control_request', 'ignore_term', 'group_holder',
                     'usage_zero', 'empty', 'blank_fallback', 'dup_result',
                     'codex', 'codex-timeout', 'codex-failure',
                     'codex-unknown-terminal', 'codex-approved',
                     'codex-invalid-approved', 'codex-invalid-usage',
                     'codex-duplicate-approved', 'codex-approved-true',
                     'codex-prompt-escape', 'codex-fragmented',
                     'codex-interleaved', 'codex-foreign-id',
                     'codex-early-usage', 'codex-ack-eof', 'codex-tool-request',
                     'codex-late-success', 'codex-abnormal-exit',
                     'codex-usage-zero', 'codex-no-usage',
                     'codex-blocked-write')
        for scenario in scenarios:
            (fixtures / scenario / 'home').mkdir(parents=True, exist_ok=True)
            if scenario.startswith('codex'):
                (fixtures / scenario / 'codex-home').mkdir(parents=True, exist_ok=True)
        fixture_build = run('claude-fixture-build', [
            'odin', 'build', 'vendor/miko/claude/tests/fixture', *check_modes.plain(), '-vet',
            '-out:' + str(fixtures / 'claude')])
        note(fixture_build.returncode == 0, 'Claude fixture build')
        wrapper_build = run('claude-wrapper-build', [
            'odin', 'build', 'odin/agentpolicy/worker/integration/fixture/wrapper', *check_modes.plain(),
            '-vet', '-out:' + str(fixtures / 'claude-wrapper')])
        note(wrapper_build.returncode == 0, 'Claude wrapper fixture build')

        for pkg, label in (('odin/agentpolicy', 'package'),
                           ('odin/agentpolicy/worker', 'worker'),
                           ('odin/agentpolicy/worker/integration', 'integration'),
                           ('odin/agentpolicy/transitiontest', 'transition')):
            for mode in check_modes.select(('none', 'speed')):
                result = run(f'{label}-{mode}', [
                    'mise', 'exec', '--', 'odin', 'test', pkg, '-vet', '-o:' + mode,
                    '-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true',
                    '-define:ODIN_TEST_THREADS=1',
                    '-out:' + str(work / f'{label}-{mode}')])
                note(result.returncode == 0 and 'All tests were successful' in result.stdout,
                     f'{label} tests ({mode})')

        note(run('quint-check', ['mise', 'exec', '--', '.raven/raven', 'quint', 'check',
                                 'odin/agentpolicy/model.qnt']).returncode == 0,
             'Quint check')
        directed = run('quint-directed', [
            'mise', 'exec', '--', 'quint', 'test', 'odin/agentpolicy/model.qnt',
            '--backend', 'rust', '--match', '_run$'])
        note(directed.returncode == 0 and '28 passing' in directed.stdout, 'Quint directed runs')
        seeded = run('quint-seeded', [
            '.raven/raven', 'quint', 'test', 'odin/agentpolicy/model.qnt',
            'safe', '1000', '60', '12345'],
            {'RAVEN_RUNNER': 'odin/agentpolicy/replay'})
        note(seeded.returncode == 0 and 'Replayed 1000 traces (agentpolicy) leaks=0 bad_frees=0'
             in seeded.stdout and 'No violation found' in seeded.stdout, 'Quint seeded replay')

        binary = work / 'replay'
        built = run('build', ['odin', 'build', 'odin/agentpolicy/replay', *check_modes.plain(), '-vet',
                              '-out:' + str(binary)])
        if built.returncode != 0:
            print('FAIL: replay build')
            return 1
        # Full-schema states only: no legacy/partial trace shapes.
        base = dict(phase='Idle', grant_state='Fresh', charged=False, published=False,
                    spent=False, usage=False, unresolved=False, cleanup_failed=False,
                    cause='None', verdict='None', accepted=True, events=0, bytes=0,
                    dispatches=0, finishes=0, stutter_ok=True, op='init', owner=1,
                    serial=42, returned=False, valid=False, nbytes=0)
        begin = dict(base, phase='Held', grant_state='Held', op='begin')
        dispatch = dict(begin, phase='Running', charged=True, dispatches=1, op='dispatch')
        success = dict(dispatch, phase='Done', grant_state='Spent', published=True, spent=True,
                       verdict='Ok', finishes=1, op='finish', returned=True, valid=True)
        stop = dict(begin, phase='Stopping', cause='Cancelled', op='stop')
        final_stop = dict(dispatch, phase='Done', grant_state='Spent', spent=True, cause='Timeout',
                          verdict='Stopped', finishes=1, unresolved=True,
                          op='finish_stopped', returned=True, valid=True)
        event1 = dict(dispatch, op='event', events=1, bytes=1, nbytes=1)
        event2 = dict(event1, events=2, bytes=2)
        limit = dict(event2, phase='Stopping', cause='Limit', nbytes=1)
        usage = dict(success, usage=True, op='finish_usage')
        unknown = dict(success, unresolved=True, op='finish_unknown')
        refusal = dict(dispatch, phase='Done', grant_state='Spent', spent=True, verdict='Refused',
                       finishes=1, unresolved=True, op='finish_refusal', returned=True, valid=True)
        cleanup = dict(dispatch, phase='Done', grant_state='Spent', spent=True, verdict='Cleanup_Failed',
                       cleanup_failed=True, finishes=1, unresolved=True, op='finish_cleanup',
                       returned=True, valid=True)
        oom = dict(dispatch, phase='Done', grant_state='Spent', spent=True, verdict='Out_Of_Memory',
                   finishes=1, unresolved=True, op='finish_oom', returned=True, valid=True)
        stale_dispatch = dict(begin, op='dispatch', owner=2, accepted=False)
        stale_serial = dict(begin, op='dispatch', serial=43, accepted=False)
        I, B, D = base, begin, dispatch
        cases = [
            ('phase', [I, B, D], 'phase', 'Held', 'Running', 'Held'),
            ('grant-state', [I, B, D], 'grant_state', 'Fresh', 'Held', 'Fresh'),
            ('charged', [I, B, D], 'charged', False, 'true', 'false'),
            ('published', [I, B, D, success], 'published', False, 'true', 'false'),
            ('spent', [I, B, D, success], 'spent', False, 'true', 'false'),
            ('cause', [I, B, stop], 'cause', 'Timeout', 'Cancelled', 'Timeout'),
            ('verdict', [I, B, D, refusal], 'verdict', 'Truncated', 'Refused', 'Truncated'),
            ('accepted', [I, B, stale_dispatch], 'accepted', True, 'false', 'true'),
            ('cleanup-failed', [I, B, D, cleanup], 'cleanup_failed', False, 'true', 'false'),
            ('events', [I, B, D, event1, event2], 'events', 1, '2', '1'),
            ('bytes', [I, B, D, event1, event2], 'bytes', 1, '2', '1'),
            ('event-limit-phase', [I, B, D, event1, event2, limit], 'phase', 'Running', 'Stopping', 'Running'),
            ('final-stop-cause', [I, B, D, final_stop], 'cause', 'None', 'Timeout', 'None'),
            ('final-stop-published', [I, B, D, final_stop], 'published', True, 'false', 'true'),
            ('usage', [I, B, D, usage], 'usage', False, 'true', 'false'),
            ('unresolved', [I, B, D, unknown], 'unresolved', False, 'true', 'false'),
            ('oom-verdict', [I, B, D, oom], 'verdict', 'Ok', 'Out_Of_Memory', 'Ok'),
            ('stale-serial-charged', [I, B, stale_serial], 'charged', True, 'false', 'true'),
        ]
        traces = {}
        for name, states, field, wrong, expected, actual in cases:
            trace = {'#meta': {'format': 'ITF', 'source': 'independent control'},
                     'vars': ['s'], 'states': [
                         {'#meta': {'index': i}, 's': dict(state)}
                         for i, state in enumerate(states)]}
            clean = work / (name + '-pristine.itf.json')
            mutant = work / (name + '-mutant.itf.json')
            clean.write_text(json.dumps(trace))
            traces[name] = clean
            trace['states'][-1]['s'][field] = wrong
            mutant.write_text(json.dumps(trace))
            first = run(name + '-pristine', [str(binary), str(clean)])
            bad = run(name + '-mutant', [str(binary), str(mutant)])
            last = run(name + '-restored', [str(binary), str(clean)])
            step = len(states) - 1
            action = states[-1]['op']
            # Case tuples name the semantic values (correct, mutant); the
            # replay report prints the trace value as expected and the
            # production value as actual.
            exact = (f'step {step} action {action} kind STATE_MISMATCH' in bad.stdout and
                     f'field {field}: expected {actual} actual {expected}' in bad.stdout)
            note(first.returncode == 0 and bad.returncode == 1 and exact and
                 last.returncode == 0, 'replay control ' + name)
        print('replay control:', 'PASS' if not failures else 'FAIL', flush=True)

        # Checked-in regression traces must replay cleanly on the same binary.
        for trace in sorted((ROOT / 'odin/agentpolicy/replay/tests').glob('*.itf.json')):
            result = run('regression-' + trace.stem, [str(binary), str(trace)])
            note(result.returncode == 0, 'checked-in replay trace ' + trace.name)

        # Malformed traces must be rejected at decode, never tolerated as a
        # partial schema: a missing observable, an extra field, and an
        # unknown operation each fail before any production transition.
        import copy
        base_trace = json.loads((ROOT / 'odin/agentpolicy/replay/tests'
                                 / 'finish_refusal.itf.json').read_text())
        malformed = []
        missing = copy.deepcopy(base_trace)
        for state in missing['states']:
            state['s'].pop('verdict', None)
        malformed.append(('missing-verdict', missing, 'Missing_Field: verdict'))
        extra = copy.deepcopy(base_trace)
        extra['states'][-1]['s']['bogus'] = 1
        malformed.append(('extra-field', extra, 'Unexpected_Field: bogus'))
        unknown_op = copy.deepcopy(base_trace)
        unknown_op['states'][-1]['s']['op'] = 'bogus_op'
        malformed.append(('unknown-op', unknown_op, 'unknown operation'))
        for name, trace, detail in malformed:
            path = work / (name + '.itf.json')
            path.write_text(json.dumps(trace))
            result = run('malformed-' + name, [str(binary), str(path)])
            note(result.returncode == 1 and 'kind DECODE' in result.stdout
                 and detail in result.stdout, 'malformed trace ' + name)

        settlement = run('settlement-controls', [
            sys.executable, '-B', 'odin/agentpolicy/tests/settlement_controls.py',
            str(work / 'settlement-controls')])
        note(settlement.returncode == 0 and
             'Settlement observation controls passed' in settlement.stdout,
             'settlement observation controls')

        # Production-code mutants: built from a scratch copy so the checkout
        # is never modified. Each mutant must fail at its predicted field.
        if faults:
            copy_root = Path(scratch) / 'tree'
            (copy_root / 'odin').mkdir(parents=True)
            (copy_root / 'vendor' / 'raven').mkdir(parents=True)
            shutil.copytree(ROOT / 'odin/agentpolicy', copy_root / 'odin/agentpolicy',
                            symlinks=True)
            # agentpolicy imports the value-only turnprofile package, so the
            # scratch tree needs it for the replay production-mutant builds.
            shutil.copytree(ROOT / 'odin/turnprofile', copy_root / 'odin/turnprofile',
                            symlinks=True)
            shutil.copytree(ROOT / 'odin/profilemodels', copy_root / 'odin/profilemodels',
                            symlinks=True)
            shutil.copytree(ROOT / 'vendor/miko', copy_root / 'vendor/miko', symlinks=True)
            shutil.copytree(ROOT / 'vendor/raven/quint-odin',
                            copy_root / 'vendor/raven/quint-odin', symlinks=True)
            lifecycle = copy_root / 'odin/agentpolicy/lifecycle.odin'
            original = lifecycle.read_text()
            # Each mutant pairs with its own trace: pristine scratch build
            # passes it, the mutant build fails at the exact predicted
            # step/action/field, and the restored build (exit verified) passes
            # the same trace again.
            for label, anchor, replacement, field, witness, step, action, exp, act in mutants:
                trace = traces[witness]
                if anchor not in original:
                    note(False, label + ' (anchor missing)')
                    continue
                pristine_bin = work / (label + '-pristine-replay')
                built_p = run(label + '-pristine-build', [
                    'odin', 'build', str(copy_root / 'odin/agentpolicy/replay'), *check_modes.plain(), '-vet',
                    '-out:' + str(pristine_bin)])
                pre = run(label + '-pristine', [str(pristine_bin), str(trace)])
                mutant_bin = work / (label + '-replay')
                lifecycle.write_text(original.replace(anchor, replacement))
                built_m = run(label + '-build', [
                    'odin', 'build', str(copy_root / 'odin/agentpolicy/replay'), *check_modes.plain(), '-vet',
                    '-out:' + str(mutant_bin)])
                bad = run(label + '-mutant', [str(mutant_bin), str(trace)])
                lifecycle.write_text(original)
                restored_bin = work / (label + '-restored-replay')
                built_r = run(label + '-restore-build', [
                    'odin', 'build', str(copy_root / 'odin/agentpolicy/replay'), *check_modes.plain(), '-vet',
                    '-out:' + str(restored_bin)])
                good = run(label + '-restored', [str(restored_bin), str(trace)])
                exact = (f'step {step} action {action} kind STATE_MISMATCH' in bad.stdout and
                         f'field {field}: expected {exp} actual {act}' in bad.stdout)
                note(built_p.returncode == 0 and pre.returncode == 0 and
                     built_m.returncode == 0 and bad.returncode == 1 and exact and
                     built_r.returncode == 0 and good.returncode == 0,
                     'production mutant ' + label)

    if failures:
        print('FAIL: ' + ', '.join(failures))
        return 1
    print('PASS: agentpolicy command gate (differentials, native suites, proof, '
          'model/replay, trace and production mutants)')
    return 0


if __name__ == '__main__':
    sys.exit(main())
