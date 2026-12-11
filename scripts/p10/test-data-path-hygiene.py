#!/usr/bin/env python3
"""Regression checks for the fixture path scanner."""
import importlib.util
import hashlib
import pathlib
import subprocess
import sys
import tempfile
import unittest

spec = importlib.util.spec_from_file_location('hygiene', pathlib.Path(__file__).with_name('testdata-path-hygiene.py'))
hygiene = importlib.util.module_from_spec(spec)
spec.loader.exec_module(hygiene)


class HygieneTests(unittest.TestCase):
    def test_detects_home_and_temporary_paths(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            for value in ('/Users/example/project', '/home/example/project', '/var/folders/ab/c', '/private/var/folders/ab/c', '/tmp/noko-parity-123/project', '/private/tmp/nk-test/socket'):
                path = root / 'fixture.json'
                path.write_text(value)
                self.assertEqual(list(hygiene.violations(root)), [path])
            for value in ('<VEMNA_ROOT>/tmp/x', 'target/tmp/x'):
                path.write_text(value)
                self.assertEqual(list(hygiene.violations(root)), [])
            for value in ('"/tmp/x"', ' /private/tmp/x', 'file:///Users/example/project', r'\/Users\/example\/project', r'\/private\/var\/folders\/ab\/c', r'\/tmp\/noko-parity-123\/project', '[ /tmp/x', '[/tmp/x'):
                path.write_text(value)
                self.assertEqual(list(hygiene.violations(root)), [path])

    def test_allowlist_requires_reviewed_digest_and_reason(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            path = root / 'fixture.json'
            path.write_text('/home/example/project')
            entry = {'reason': 'synthetic parser input', 'sha256': hashlib.sha256(path.read_bytes()).hexdigest()}
            self.assertEqual(list(hygiene.violations(root, {'fixture.json': entry})), [])
            path.write_text('/home/other/project')
            self.assertEqual(list(hygiene.violations(root, {'fixture.json': entry})), [path])
            entry['sha256'] = hashlib.sha256(path.read_bytes()).hexdigest()
            entry['reason'] = ''
            self.assertEqual(list(hygiene.violations(root, {'fixture.json': entry})), [path])
            self.assertEqual(list(hygiene.violations(root, {'fixture.json': {}})), [path])
            self.assertEqual(list(hygiene.violations(root, {'fixture.json': {'sha256': entry['sha256']}})), [path])

    def test_cli_exits_nonzero_for_violation(self):
        with tempfile.TemporaryDirectory() as directory:
            root = pathlib.Path(directory)
            scripts = root / 'scripts' / 'p10'
            scripts.mkdir(parents=True)
            scanner = scripts / 'testdata-path-hygiene.py'
            scanner.write_bytes(pathlib.Path(hygiene.__file__).read_bytes())
            (scripts / 'testdata-path-hygiene-allowlist.json').write_text('{}')
            fixtures = root / 'testdata'
            fixtures.mkdir()
            (fixtures / 'bad.json').write_text('/home/example/project')
            result = subprocess.run([sys.executable, str(scanner)], capture_output=True, text=True)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn('bad.json', result.stdout)


if __name__ == '__main__':
    unittest.main()
