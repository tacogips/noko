"""Offline checks for generated workflow verification and proof handoff."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

import durable

ROOT = Path(__file__).resolve().parents[2]


class GeneratedProofTest(unittest.TestCase):
    def fixture(self):
        temporary = tempfile.TemporaryDirectory(prefix='generated-proof-', dir=(ROOT / '.raven').resolve())
        self.addCleanup(temporary.cleanup)
        root = Path(temporary.name)
        (root / '.raven').mkdir()
        scripts = root / 'scripts/migration'
        scripts.mkdir(parents=True)
        for name in ('verify.py', 'durable.py', 'evidence.py', 'recovery.py'):
            shutil.copy2(ROOT / 'scripts/migration' / name, scripts / name)
        package = root / 'odin/flowplan'
        package.mkdir(parents=True)
        (package / 'design.md').write_text('old snapshot\n')
        return root

    def test_all_generated_jobs_validate_and_handoff_paths_exist(self):
        root = self.fixture()
        definitions = root / '.riela/workflows'
        env = dict(os.environ, HOME=str(root), XDG_CONFIG_HOME=str(root / 'config'),
                   XDG_DATA_HOME=str(root / 'data'), XDG_CACHE_HOME=str(root / 'cache'))
        old = durable.JOBS
        count = 0
        try:
            for jobs in durable.LANES.values():
                durable.JOBS = jobs
                for pkg in jobs:
                    with self.subTest(package=pkg):
                        durable.materialize(pkg, definitions, '.raven/evidence')
                        bundle = definitions / ('noko-' + pkg)
                        graph = json.loads((bundle / 'workflow.json').read_text())
                        for entry in graph['nodes']:
                            node = json.loads((bundle / entry['nodeFile']).read_text())
                            if node['id'] == 'proof-handoff':
                                args = node['command']['arguments']
                                self.assertTrue((root / args[-1]).is_file(), args)
                            if node['id'] == 'verify':
                                self.assertEqual(node['command']['arguments'][-1], pkg)
                                self.assertTrue((ROOT / node['command']['arguments'][-2]).is_file())
                        result = subprocess.run(['riela', 'workflow', 'validate', 'noko-' + pkg,
                                                 '--workflow-definition-dir', str(definitions)],
                                                cwd=root, env=env, capture_output=True, text=True, timeout=60)
                        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                        count += 1
        finally:
            durable.JOBS = old
        self.assertEqual(count, 10)

    def test_verify_audit_failures_and_handoff(self):
        for failure in ('first', 'last', 'launch'):
            with self.subTest(failure=failure):
                root = self.fixture()
                bin_dir = root / 'bin'
                bin_dir.mkdir()
                if failure != 'launch':
                    mise = bin_dir / 'mise'
                    mise.write_text('#!/bin/sh\n'
                                    'if [ "$4" = scripts/verify-design.sh ]; then\n'
                                    '  echo audit >> audit-calls\n'
                                    '  n=$(wc -l < audit-calls)\n'
                                    f'  if [ "{failure}" = first ] || [ "$n" -eq 2 ]; then exit 7; fi\n'
                                    'fi\nexit 0\n')
                    mise.chmod(0o700)
                env = dict(os.environ, PATH=str(bin_dir) + ':/usr/bin:/bin',
                           RIELA_WORKFLOW_EXECUTION_ID='fixture-session')
                result = subprocess.run([sys.executable, '-B', str(root / 'scripts/migration/verify.py'), 'flowplan'],
                                        cwd=root, env=env, capture_output=True, text=True, timeout=60,
                                        input=json.dumps({'input': {'_rielaInput': {
                                            'workflowExecutionId': 'fixture-session', 'stepId': 'verify'}}}))
                self.assertEqual(result.returncode, 0, result.stderr)
                payload = json.loads(result.stdout)
                self.assertTrue(payload['proofFailed'])
                self.assertFalse(payload['passed'])
                log = root / payload['log']
                self.assertIn('verification result: proof', log.read_text())
                self.assertEqual((root / 'odin/flowplan/design.md').read_text(), 'old snapshot\n')
                handoff = ROOT / '.riela/workflows/noko-flowrun/handoff.py'
                message = {'deliveryKind': 'direct', 'lifecycleStatus': 'delivered',
                           'workflowExecutionId': 'fixture-session', 'toStepId': 'proof-handoff',
                           'fromStepId': 'verify', 'payload': payload}
                envelope = {'input': {'_rielaInput': {'workflowExecutionId': 'fixture-session', 'messages': [message]}}}
                result = subprocess.run([sys.executable, str(handoff)], cwd=root, input=json.dumps(envelope),
                                        capture_output=True, text=True, timeout=10)
                self.assertEqual(result.returncode, 0, result.stderr)
                output = json.loads(result.stdout)
                self.assertTrue(output['restartRevision'])
                self.assertEqual(output['log'], payload['log'])
                self.assertEqual(output['gate'], 'verify')

    def test_same_session_retries_preserve_attempt_logs(self):
        root = self.fixture()
        bin_dir = root / 'bin'
        bin_dir.mkdir()
        mise = bin_dir / 'mise'
        mise.write_text('#!/bin/sh\nif [ "$3" = odin ] && [ -f fail-package ]; then exit 3; fi\nexit 0\n')
        mise.chmod(0o700)
        env = dict(os.environ, PATH=str(bin_dir) + ':/usr/bin:/bin',
                   RIELA_WORKFLOW_EXECUTION_ID='fixture-session')
        envelope = json.dumps({'input': {'_rielaInput': {
            'workflowExecutionId': 'fixture-session', 'stepId': 'verify'}}})
        def invoke():
            result = subprocess.run([sys.executable, '-B', str(root / 'scripts/migration/verify.py'), 'flowplan'],
                                    cwd=root, env=env, input=envelope, capture_output=True, text=True, timeout=60)
            self.assertEqual(result.returncode, 0, result.stderr)
            return json.loads(result.stdout)
        (root / 'fail-package').touch()
        first = invoke()
        self.assertTrue(first['packageFailed'])
        self.assertFalse(first['passed'])
        first_log = (root / first['log']).read_bytes()
        (root / 'fail-package').rename(root / 'failure-observed')
        second = invoke()
        self.assertTrue(second['passed'])
        self.assertEqual((root / first['log']).read_bytes(), first_log)
        second_log = (root / second['log']).read_bytes()
        # A rejected review routes back through implementation and verification.
        third = invoke()
        self.assertTrue(third['passed'])
        self.assertEqual((root / first['log']).read_bytes(), first_log)
        self.assertEqual((root / second['log']).read_bytes(), second_log)
        logs = [item['log'] for item in (first, second, third)]
        self.assertEqual(len(set(logs)), 3)
        self.assertIn('verification result: package', (root / logs[0]).read_text())
        self.assertIn('verification result: passed', (root / logs[1]).read_text())
        self.assertIn('verification result: passed', (root / logs[2]).read_text())


if __name__ == '__main__':
    unittest.main()
