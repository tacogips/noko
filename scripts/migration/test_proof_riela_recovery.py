"""Drive proof recovery through scripts/migration/run_workflow.py and offline Riela.

Only the agent nodes are replaced by deterministic command workers. The tracked
proof-gate, proof-recheck, proof-handoff and verify nodes, the real pinned
verifier (Lean through scripts/verify-design.sh) and the real coordinator run
unchanged. Package tests in the branched verify script use an ``odin`` shim
because no product build is allowed; Lean is never simulated.
"""
import importlib.util
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import unittest

import test_proof_real as proof_real

ROOT = Path(__file__).resolve().parents[2]
_spec = importlib.util.spec_from_file_location('riela_recovery_coordinator', ROOT / 'scripts/migration/run_workflow.py')
coordinator = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(coordinator)

ODIN_ARGS: tuple[str, ...] = (
    'test',
    'odin/flowapi',
    '-vet',
    '-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true',
    '-custom-attribute:raven_checked,raven_wrap',
    '-out:.raven/noko-flowapi-native',
)
ODIN_MARKER = 'flowapi fixture odin: exact argument vector'

WORKER = r'''import hashlib, json, os, sys
from pathlib import Path
sys.path.insert(0, 'scripts/migration')
import proof_gate as gate

GOOD = 'theorem fixture_identity (p : Prop) : p -> p := by\n  intro h\n  exact h\n'
BAD = 'theorem broken_identity (p : Prop) : p := by\n  skip\n'
package, step, scenario = sys.argv[1:4]
sid = os.environ['RIELA_WORKFLOW_EXECUTION_ID']
history = Path('history.jsonl')
rows = [json.loads(line) for line in history.read_text().splitlines()] if history.exists() else []
sessions = list(dict.fromkeys(r['session'] for r in rows + [{'session': sid}]))
ordinal = sessions.index(sid)
mine = [r for r in rows if r['session'] == sid]
if len(rows) >= 40:
    sys.exit('fixture bound exceeded: more than 40 worker steps, unexpected repeated transition')
with history.open('a') as out:
    print(json.dumps({'session': sid, 'step': step, 'ordinal': ordinal,
                      'nodeExec': os.environ.get('RIELA_NODE_EXEC_ID')}), file=out)
raw = sys.stdin.read()
with Path('stdin-' + step + '-' + str(len(rows)) + '.json').open('w') as dump:
    dump.write(raw)
incoming = json.loads(raw)['input']['_rielaInput']['messages']
design, report, proof = [Path(p) for p in gate.paths(package)]


def write_inputs(text):
    design.parent.mkdir(parents=True, exist_ok=True)
    design.write_bytes(b'Reviewed design\n')
    if text is not None:
        proof.parent.mkdir(parents=True, exist_ok=True)
        proof.write_text(text)


def emit(value):
    print(json.dumps(value))


seen = sum(1 for r in rows if r['step'] == step)
if step == 'design':
    write_inputs(None if scenario == 'missing-proof' else
                 BAD if scenario in ('record-fail', 'unsealed-repair') else GOOD)
    emit({})
elif step == 'design-revision':
    write_inputs(GOOD)
    emit({})
elif step == 'design-review':
    if not proof.is_file():
        emit({'approved': False, 'findings': 'the Lean proof is missing'})
    else:
        digest = lambda path: hashlib.sha256(path.read_bytes()).hexdigest()
        # The command adapter exposes the node execution as <step>#<attempt>;
        # the event identity is design-review-attempt-<attempt>-exec-<n>.
        node, _, attempt = os.environ['RIELA_NODE_EXEC_ID'].partition('#')
        assert node == step and attempt.isdigit() and int(attempt) >= 1, os.environ['RIELA_NODE_EXEC_ID']
        # Riela's execution counter is global to the session: the review is the
        # immediate successor of the step that delivered the current message.
        latest = max(incoming, key=lambda m: m['createdOrder'])
        source = latest['sourceStepExecutionId']
        assert source.rsplit('-exec-', 1)[1].isdigit(), source
        own_id = f'design-review-attempt-{int(attempt)}-exec-{int(source.rsplit("-exec-", 1)[1]) + 1}'
        report.write_text('APPROVED\nRationale: independently inspected\n'
                          f'workflowExecutionId: {sid}\n'
                          f'sourceStepExecutionId: {own_id}\n'
                          f'designSha256: {digest(design)}\nproofSha256: {digest(proof)}\n')
        emit({'approved': True, 'reportSha256': digest(report)})
elif step == 'test':
    if scenario == 'recheck-fail' and ordinal == 0:
        proof.write_text(proof.read_text() + '\n-- edited after the sealed review\n')
    emit({})
elif step == 'review':
    if package in gate.LINEAR:
        emit({'accepted': True, 'verdict': 'REJECTED' if scenario == 'contradict' else 'APPROVED'})
    else:
        emit({'approved': not (scenario == 'unsealed-repair' and seen == 0)})
else:
    emit({})
'''

CHECK = r'''import sys
from pathlib import Path
scenario = Path('scenario.txt').read_text()
counter = Path('checks.txt')
count = counter.read_text().count('x') if counter.exists() else 0
with counter.open('a') as out:
    out.write('x')
if scenario == 'unsealed-repair' and count == 0:
    sys.exit(1)
if scenario == 'audit-fail' and count == 0:
    proof = Path('odin/flowapi/proofs/Flowapi.lean')
    proof.write_text(proof.read_text() + '\n-- rewritten by package code\n')
'''


class RielaRecoveryTest(unittest.TestCase):
    setUp = proof_real.RealProofVerifierTest.setUp

    def prepare(self, workflow: str, scenario: str) -> str:
        package = workflow.removeprefix('noko-')
        work = self.work
        bundle = work / '.riela/workflows' / workflow
        shutil.copytree(ROOT / '.riela/workflows' / workflow, bundle)
        shutil.copy2(ROOT / 'scripts/migration/run_workflow.py', work / 'scripts/migration/run_workflow.py')
        (work / 'worker.py').write_text(WORKER)
        (work / 'scenario.txt').write_text(scenario)
        for name in ('design', 'design-review', 'design-revision', 'implement', 'test', 'review'):
            node = {'id': name, 'nodeType': 'command', 'command': {
                'executable': sys.executable,
                'arguments': ['-B', 'worker.py', package, name, scenario]}}
            (bundle / 'nodes' / f'node-{name}.json').write_text(json.dumps(node))
        if package == 'flowapi':
            (work / 'odin/flowapi').mkdir(parents=True)
            (work / 'odin/flowapi/check.py').write_text(CHECK)
        env = dict(self.env)
        env.pop('RIELA_WORKFLOW_EXECUTION_ID')
        real = Path.home()
        for key, default in (('MISE_DATA_DIR', real / '.local/share/mise'),
                             ('MISE_CONFIG_DIR', real / '.config/mise'),
                             ('MISE_STATE_DIR', real / '.local/state/mise')):
            env.setdefault(key, str(default))
        # .raven is a symlink: Riela rejects registry paths that escape the
        # pinned root, so use fully resolved fixture paths everywhere.
        base = Path(self.tempdir.name).resolve()
        self.work = self.work.resolve()
        env.update(HOME=str(base), XDG_CONFIG_HOME=str(base / 'config'),
                   XDG_DATA_HOME=str(base / 'data'), XDG_CACHE_HOME=str(base / 'cache'),
                   TMPDIR=str(base), TMP=str(base), TEMP=str(base), MISE_JOBS='1')
        if package == 'flowapi':
            self._prepare_odin(env)
        self.env = env
        return package

    def _prepare_odin(self, env: dict[str, str]) -> None:
        shim = self.work / 'bin/odin'
        with shim.open('x') as out:
            print('#!/bin/sh', file=out)
            print(f'[ "$#" -eq {len(ODIN_ARGS)} ] || exit 1', file=out)
            for index, arg in enumerate(ODIN_ARGS, 1):
                print(f'[ "${index}" = {shlex.quote(arg)} ] || exit 1', file=out)
            print(f"printf '%s\\n' {shlex.quote(ODIN_MARKER)}", file=out)
            os.fchmod(out.fileno(), 0o755)
            self._odin_stat = os.fstat(out.fileno())

        # A checkout physically below the project inherits its mise tools.
        # Direct mise exec can select its Odin even when shell lookup finds ours.
        excluded = env.get('MISE_DISABLE_TOOLS', '')
        if 'odin' not in excluded.split(','):
            env['MISE_DISABLE_TOOLS'] = excluded + ',odin' if excluded else 'odin'
        bin_dir = str(shim.parent)
        if env['PATH'].split(os.pathsep, 1)[0] != bin_dir:
            env['PATH'] = bin_dir + os.pathsep + env['PATH']

        decoy = self.work / 'odin-decoy/odin'
        decoy.parent.mkdir()
        decoy.write_text('#!/bin/sh\nexit 1\n')
        decoy.chmod(0o755)
        decoy_env = dict(env, PATH=str(decoy.parent) + os.pathsep + env['PATH'])
        mismatch = f'private Odin lookup mismatch: selected {str(decoy)!r}, expected {str(shim)!r}'
        with self.assertRaisesRegex(AssertionError, r'\A' + re.escape(mismatch) + r'\n'):
            self._assert_odin_resolution(decoy_env)
        self._assert_odin_resolution(env)

        # Exercise the actual launch form before starting the recovery workflow.
        for argv, status, output in (
            (['mise', 'exec', '--', 'odin', *ODIN_ARGS], 0, ODIN_MARKER + '\n'),
            ([str(shim), *ODIN_ARGS[:-1], ODIN_ARGS[-1] + '.wrong'], 1, ''),
        ):
            result = subprocess.run(argv, cwd=self.work, env=env, text=True, capture_output=True,
                                    stdin=subprocess.DEVNULL, timeout=30)
            diagnostics = f'{argv!r}: status={result.returncode}, stdout={result.stdout!r}, stderr={result.stderr!r}'
            self.assertEqual(result.returncode, status, diagnostics)
            self.assertEqual(result.stdout, output, diagnostics)
            self.assertNotIn(ODIN_MARKER, result.stderr, diagnostics)

    def _assert_odin_resolution(self, env: dict[str, str]) -> None:
        result = subprocess.run(['mise', 'exec', '--', 'sh', '-c', 'command -v odin'],
                                cwd=self.work, env=env, text=True, capture_output=True,
                                stdin=subprocess.DEVNULL, timeout=30)
        diagnostics = f'lookup status={result.returncode}, stdout={result.stdout!r}, stderr={result.stderr!r}'
        self.assertEqual(result.returncode, 0, diagnostics)
        lines = result.stdout.splitlines()
        self.assertEqual(len(lines), 1, diagnostics)
        selected = Path(lines[0])
        self.assertTrue(selected.is_absolute(), diagnostics)
        shim = self.work / 'bin/odin'
        self.assertFalse(shim.is_symlink(), diagnostics)
        self.assertTrue(shim.is_file() and os.access(shim, os.X_OK), diagnostics)
        self.assertTrue(os.path.samestat(shim.stat(), self._odin_stat), diagnostics)
        try:
            resolved = selected.resolve(strict=True)
        except (OSError, RuntimeError) as error:
            self.fail(f'{diagnostics}\n{error}')
        if resolved != shim:
            self.fail(f'private Odin lookup mismatch: selected {lines[0]!r}, expected {str(shim)!r}\n{diagnostics}')

    def _assert_odin_calls(self, scenario: str) -> None:
        expected = {'unsealed-repair': (3,), 'recheck-fail': (0, 1), 'audit-fail': (1, 1)}[scenario]
        sessions = self.sessions()
        self.assertEqual(len(sessions), len(expected))
        calls = dict.fromkeys(sessions, 0)
        package_failures = dict.fromkeys(sessions, 0)
        audit_failures = dict.fromkeys(sessions, 0)
        verify_ids = set()
        odin_command = '$ mise exec -- odin ' + ' '.join(ODIN_ARGS)
        python_command = '$ mise exec -- python -B odin/flowapi/check.py'
        audit_argv = ['mise', 'exec', '--', 'sh', 'scripts/verify-design.sh', 'flowapi', 'recheck']
        audit_command = '$ ' + ' '.join(audit_argv)
        for path in (self.work / '.raven').glob('noko-flowapi-verify-*.log'):
            match = re.fullmatch(r'noko-flowapi-verify-(.+)-([0-9a-f]{32})\.log', path.name)
            self.assertIsNotNone(match, str(path))
            session, verify_id = match.groups()
            self.assertIn(session, calls, str(path))
            self.assertNotIn(verify_id, verify_ids, str(path))
            verify_ids.add(verify_id)
            calls[session] += 1

            log = path.read_text()
            lines = log.splitlines()
            diagnostics = f'{path}\n{log}'
            commands = [i for i, line in enumerate(lines) if line.startswith('$ mise ')]
            self.assertIn(len(commands), (2, 3), diagnostics)
            odin, python = commands[:2]
            self.assertEqual(odin, 0, diagnostics)
            self.assertEqual(lines[odin], odin_command, diagnostics)
            self.assertEqual(lines[python], python_command, diagnostics)
            self.assertEqual(lines[python - 1], 'exit 0', diagnostics)
            self.assertEqual(lines.count(ODIN_MARKER), 1, diagnostics)
            self.assertIn(ODIN_MARKER, lines[odin + 1:python - 1], diagnostics)

            if len(commands) == 2:
                self.assertEqual(lines[-1], 'exit 1', diagnostics)
                package_failures[session] += 1
                continue
            audit = commands[2]
            self.assertEqual(lines[audit], audit_command, diagnostics)
            self.assertEqual(lines[audit - 1], 'exit 0', diagnostics)
            if lines[-1] != 'exit 0':
                marker = json.loads(lines[-1])
                status = marker['exitCode']
                self.assertIs(type(status), int, diagnostics)
                self.assertNotEqual(status, 0, diagnostics)
                self.assertEqual(lines[-2], f'exit {status}', diagnostics)
                self.assertEqual(marker, dict(package='flowapi', workflowExecutionId=session,
                                              gate='verify', command=audit_argv, exitCode=status), diagnostics)
                audit_failures[session] += 1

        self.assertEqual(tuple(calls.values()), expected)
        self.assertEqual(tuple(package_failures.values()), (1,) if scenario == 'unsealed-repair' else (0, 0))
        self.assertEqual(tuple(audit_failures.values()), {
            'unsealed-repair': (0,), 'recheck-fail': (0, 0), 'audit-fail': (1, 0),
        }[scenario])
        self.assertEqual((self.work / 'checks.txt').read_text(), 'x' * sum(calls.values()))

    def coordinate(self, workflow):
        result = subprocess.run([sys.executable, '-B', 'scripts/migration/run_workflow.py', workflow],
                                cwd=self.work, env=self.env, text=True, capture_output=True)
        log = self.work / '.raven' / 'coordinator.log'
        log.write_text(result.stdout + '\n' + result.stderr + f'\nexit status: {result.returncode}\n')
        return result, log

    def history(self):
        return [json.loads(line) for line in (self.work / 'history.jsonl').read_text().splitlines()]

    def steps(self, ordinal):
        return [r['step'] for r in self.history() if r['ordinal'] == ordinal]

    def proof_log(self, package, mode, session):
        paths = sorted((self.work / '.raven').glob(f'noko-{package}-{mode}-{session}*.log'),
                       key=lambda path: path.stat().st_mtime_ns)
        return [p.read_text().splitlines() for p in paths]

    def sessions(self):
        return list(dict.fromkeys(r['session'] for r in self.history()))

    def accepted(self, workflow):
        result, log = self.coordinate(workflow)
        runs = '\n'.join(p.read_text()[:3000] for p in
                         sorted((self.work / '.raven' / 'workflow-runs').glob('*.jsonl')))
        self.assertEqual(result.returncode, 0, f'{log}\n{result.stdout}\n{result.stderr}\n{runs}')
        return result

    def assert_real_trace(self, workflow, skipped):
        """The captured offline trace passes, survives U+2028 framing, and rejects mutations."""
        runs = sorted((self.work / '.raven' / 'workflow-runs').glob('*.jsonl'),
                      key=lambda path: path.stat().st_mtime_ns)
        events = coordinator.read_jsonl(runs[-1])
        self.assertEqual(coordinator.check_session(events, workflow, False, 'accepted'),
                         events[0]['sessionId'])
        marked = [dict(events[0], note='a b c\u0085d')] + events[1:]
        copy = self.work / '.raven' / 'marked-trace.jsonl'
        copy.write_bytes(''.join(json.dumps(e, ensure_ascii=False) + '\n' for e in marked).encode('utf-8'))
        self.assertEqual(coordinator.check_session(coordinator.read_jsonl(copy), workflow, False, 'accepted'),
                         events[0]['sessionId'])
        for step in skipped:
            ids = {e['executionId'] for e in events
                   if e.get('type') == 'step_started' and e.get('currentStepId') == step}
            self.assertTrue(ids, step)
            last = [e for e in events if e.get('executionId') in ids]
            with self.subTest(dropped=step), self.assertRaises(ValueError):
                coordinator.check_session([e for e in events if e not in last], workflow, False, 'accepted')
            with self.subTest(unfinished=step), self.assertRaises(ValueError):
                coordinator.check_session([e for e in events if e is not last[-1]], workflow, False, 'accepted')
        failed = [dict(e, status='failed') if e.get('type') == 'session_completed' else e for e in events]
        with self.assertRaises(ValueError):
            coordinator.check_session(failed, workflow, False, 'accepted')

    # Linear workflows -------------------------------------------------

    def test_real_linear_trace_matches_the_acceptance_model(self):
        self.prepare('noko-adapter', 'missing-proof')
        self.accepted('noko-adapter')
        self.assert_real_trace('noko-adapter', ['proof-recheck', 'review'])

    def test_real_branched_trace_matches_the_acceptance_model(self):
        self.prepare('noko-flowapi', 'unsealed-repair')
        self.accepted('noko-flowapi')
        self._assert_odin_calls('unsealed-repair')
        self.assert_real_trace('noko-flowapi', ['proof-recheck', 'verify', 'accepted'])

    def test_worker_nodes_still_receive_json_on_stdin(self):
        self.prepare('noko-adapter', 'missing-proof')
        self.accepted('noko-adapter')
        dumps = sorted(self.work.glob('stdin-*.json'))
        self.assertTrue(dumps)
        for dump in dumps:
            self.assertIn('input', json.loads(dump.read_text()))

    def test_linear_missing_proof_is_created_by_revision_and_never_by_review(self):
        package = self.prepare('noko-adapter', 'missing-proof')
        self.accepted('noko-adapter')
        self.assertEqual(self.sessions().__len__(), 1)
        self.assertEqual(self.steps(0), ['design', 'design-review', 'design-revision', 'design-review',
                                         'implement', 'test', 'review'])
        sid = self.sessions()[0]
        self.assertEqual(self.proof_log(package, 'record', sid)[0][-1], 'exit status: 0')
        self.assertEqual(self.proof_log(package, 'recheck', sid)[0][-1], 'exit status: 0')

    def test_linear_record_failure_restarts_fresh_and_reaches_final_acceptance(self):
        package = self.prepare('noko-adapter', 'record-fail')
        self.accepted('noko-adapter')
        first, second = self.sessions()
        self.assertEqual(self.steps(0), ['design', 'design-review'])
        self.assertEqual(self.steps(1), ['design-revision', 'design-review', 'implement', 'test', 'review'])
        failed = self.proof_log(package, 'record', first)[0]
        self.assertEqual(failed[-1], 'exit status: 1')
        self.assertEqual(json.loads(failed[-2])['workflowExecutionId'], first)
        self.assertFalse((self.work / gate_snapshot(package, first)).exists())
        for mode in ('record', 'recheck'):
            self.assertEqual(self.proof_log(package, mode, second)[0][-1], 'exit status: 0')
        self.assertTrue((self.work / gate_snapshot(package, second)).is_file())

    def test_linear_recheck_failure_restarts_fresh_and_keeps_sealed_snapshot(self):
        package = self.prepare('noko-adapter', 'recheck-fail')
        self.accepted('noko-adapter')
        first, second = self.sessions()
        self.assertEqual(self.steps(0), ['design', 'design-review', 'implement', 'test'])
        self.assertEqual(self.steps(1), ['design-revision', 'design-review', 'implement', 'test', 'review'])
        self.assertEqual(self.proof_log(package, 'record', first)[0][-1], 'exit status: 0')
        failed = self.proof_log(package, 'recheck', first)[0]
        self.assertEqual(failed[-1], 'exit status: 1')
        self.assertEqual(json.loads(failed[-2])['mode'], 'recheck')
        self.assertTrue((self.work / gate_snapshot(package, first)).is_file())
        self.assertEqual(self.proof_log(package, 'recheck', second)[0][-1], 'exit status: 0')

    def test_linear_contradictory_final_verdict_is_rejected_after_real_checks(self):
        package = self.prepare('noko-adapter', 'contradict')
        result, log = self.coordinate('noko-adapter')
        self.assertNotEqual(result.returncode, 0, str(log))
        sid = self.sessions()[0]
        for mode in ('record', 'recheck'):
            self.assertEqual(self.proof_log(package, mode, sid)[0][-1], 'exit status: 0')
        self.assertEqual(self.steps(0)[-1], 'review')
        self.assertIn('did not produce an accepted result', result.stderr)

    # Branched workflow ------------------------------------------------

    def test_flowapi_unsealed_repair_package_failure_and_rejected_review_retries(self):
        package = self.prepare('noko-flowapi', 'unsealed-repair')
        self.accepted('noko-flowapi')
        self._assert_odin_calls('unsealed-repair')
        self.assertEqual(len(self.sessions()), 1)
        sid = self.sessions()[0]
        self.assertEqual(self.steps(0), [
            'design', 'design-review', 'design-revision', 'design-review',
            'implement', 'test', 'implement', 'test', 'review', 'implement', 'test', 'review'])
        records = self.proof_log(package, 'record', sid)
        self.assertEqual([r[-1] for r in records], ['exit status: 1', 'exit status: 0'])
        self.assertTrue(any('axiom audit ok:' in line for line in records[1]))
        self.assertEqual({r[-1] for r in self.proof_log(package, 'recheck', sid)}, {'exit status: 0'})
        self.assertEqual(len(self.proof_log(package, 'recheck', sid)), 3)

    def test_flowapi_sealed_recheck_failure_hands_off_to_fresh_session(self):
        package = self.prepare('noko-flowapi', 'recheck-fail')
        self.accepted('noko-flowapi')
        self._assert_odin_calls('recheck-fail')
        first, second = self.sessions()
        self.assertEqual(self.steps(0), ['design', 'design-review', 'implement', 'test'])
        self.assertEqual(self.steps(1), ['design-revision', 'design-review', 'implement', 'test', 'review'])
        self.assertEqual(self.proof_log(package, 'recheck', first)[0][-1], 'exit status: 1')
        self.assertEqual(self.proof_log(package, 'record', second)[0][-1], 'exit status: 0')
        self.assertEqual(self.proof_log(package, 'recheck', second)[0][-1], 'exit status: 0')

    def test_flowapi_audit_failure_after_passing_recheck_hands_off_to_fresh_session(self):
        package = self.prepare('noko-flowapi', 'audit-fail')
        self.accepted('noko-flowapi')
        self._assert_odin_calls('audit-fail')
        first, second = self.sessions()
        self.assertEqual(self.steps(0), ['design', 'design-review', 'implement', 'test'])
        self.assertEqual(self.steps(1), ['design-revision', 'design-review', 'implement', 'test', 'review'])
        self.assertEqual(self.proof_log(package, 'recheck', first)[0][-1], 'exit status: 0')
        audits = sorted((self.work / '.raven').glob(f'noko-{package}-verify-{first}-*.log'))
        self.assertEqual(len(audits), 1)
        lines = audits[0].read_text().splitlines()
        self.assertEqual(json.loads(lines[-1])['gate'], 'verify')
        self.assertNotEqual(json.loads(lines[-1])['exitCode'], 0)


def gate_snapshot(package, session):
    return proof_real.gate.snapshot_path(package, session)


if __name__ == '__main__':
    unittest.main()
