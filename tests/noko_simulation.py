import os
from pathlib import Path
import shlex
import sys
import subprocess
import shutil
import tempfile
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / 'scripts'))
from noko_simulation import run_dir, simulation_dir
from quint_version import pinned_quint_version


class Placement(unittest.TestCase):
    def test_failed_simulation_is_not_replayed(self):
        with tempfile.TemporaryDirectory(dir=os.environ.get('TMPDIR')) as tmp:
            root = Path(tmp)
            source = Path(__file__).resolve().parents[1]
            run = root / '.raven/run.0123456789abcdef'
            trace = run / 'traces.fixture'
            trace.mkdir(parents=True)
            for i in range(100):
                (trace / f'{i}.itf.json').touch()
            (root / 'scripts').mkdir()
            for name in ('check-noko.sh', 'noko_simulation.py', 'check-modes.sh', 'check_modes.py', 'fault_controls.py', 'quint_version.py'):
                shutil.copyfile(source / 'scripts' / name, root / 'scripts' / name)
            shutil.copyfile(source / 'mise.toml', root / 'mise.toml')
            version = pinned_quint_version(root)
            (root / 'scripts/verify-design.sh').write_text('exit 0\n')
            (root / 'scripts/check-replay-mutation.py').write_text('')
            (root / 'scripts/migration').mkdir()
            (root / 'scripts/migration/formal.py').write_text(
                'import os, sys\nos.execvp(sys.argv[1], sys.argv[1:])\n'
            )
            (root / 'odin/flowapi').mkdir(parents=True)
            shutil.copyfile(source / 'odin/flowapi/check.py', root / 'odin/flowapi/check.py')
            raven = root / '.raven/raven'
            raven.write_text('#!/bin/sh\nif test "$2" = simulate; then\n'
                             'echo "ITF directory .raven/run.0123456789abcdef/traces.fixture (seed 12345)"\n'
                             'echo stdout-diagnostic\n echo stderr-diagnostic >&2\n exit 37\nfi\n')
            raven.chmod(0o755)
            bin_dir = root / 'bin'
            bin_dir.mkdir()
            for name, body in {
                'mise': 'shift 2\nexec "$@"',
                'odin': 'for arg do case "$arg" in -out:*) p=${arg#-out:}; printf \'#!/bin/sh\\nprintf "%%s\\n" "$@" >> "$REPLAY_INPUTS"\\nexit 0\\n\' > "$p"; chmod +x "$p";; esac; done',
                'quint': f'if test "$1" = --version; then echo {shlex.quote(version)}; fi\n'
                         'if test "$1" = test; then for arg do case "$arg" in *"{test}"*) for name in fixture success denied double_close; do p=$(printf "%s" "$arg" | sed "s/{test}/${name}_run/"); echo \'{"states":[{}, {}, {}, {"accepted":true}]}\' > "$p"; done;; esac; done; fi',
            }.items():
                path = bin_dir / name
                path.write_text('#!/bin/sh\n' + body + '\n')
                path.chmod(0o755)
            env = dict(os.environ, RAVEN_RUN_DIR=str(run), REPLAY_INPUTS=str(root / 'replay-inputs'), PATH=str(bin_dir) + os.pathsep + os.environ['PATH'])
            shell = subprocess.run(['sh', 'scripts/check-noko.sh', 'cliargs'], cwd=root, env=env, capture_output=True, text=True)
            self.assertEqual(shell.returncode, 37, shell.stdout + shell.stderr)
            self.assertIn('stdout-diagnostic', shell.stdout)
            self.assertIn('stderr-diagnostic', shell.stdout)
            log = next(run.glob('noko-cliargs.*/simulation.log'))
            self.assertIn(str(log), shell.stderr)
            self.assertIn('stderr-diagnostic', log.read_text())
            replay_inputs = (root / 'replay-inputs').read_text().splitlines()
            self.assertTrue(any(p.endswith('fixture_run.itf.json') for p in replay_inputs))
            self.assertFalse(any('traces.fixture' in p for p in replay_inputs))
            flow = subprocess.run([sys.executable, '-B', 'odin/flowapi/check.py', '--stage', 'model', '--stage', 'replay'], cwd=root, env=env, capture_output=True, text=True)
            self.assertEqual(flow.returncode, 1, flow.stdout + flow.stderr)
            self.assertIn('stdout-diagnostic', flow.stdout)
            self.assertIn('stderr-diagnostic', flow.stdout)
            log = next(run.glob('check.*/05-raven-simulate.log'))
            self.assertIn(str(log), flow.stdout)
            self.assertIn('[exit 37]', log.read_text())
            self.assertIn('stdout-diagnostic', log.read_text())
            self.assertIn('stderr-diagnostic', log.read_text())
            flow_replay_inputs = (root / 'replay-inputs').read_text().splitlines()
            self.assertFalse(any('traces.fixture' in p for p in flow_replay_inputs))
            summary = next(run.glob('check.*/summary.log')).read_text()
            self.assertIn('model: FAIL', summary)
            self.assertIn('FAIL raven-simulate: exit 37', summary)
            self.assertIn('expected 100 simulated traces, found 0', summary)
            self.assertFalse(list(run.glob('check.*/*replay-simulated.log')))
            self.assertNotIn('replay-simulated:', flow.stdout)
            mismatch = 'FAIL quint version does not match mise.toml'
            self.assertNotIn(mismatch, flow.stdout)

            # Even output containing the full pin must be refused if it has a suffix.
            for wrong_version in ('not-a-version', f'{version}-fixture'):
                with self.subTest(wrong_version=wrong_version):
                    (bin_dir / 'quint').write_text(f'#!/bin/sh\necho {shlex.quote(wrong_version)}\n')
                    rejected = subprocess.run(
                        [sys.executable, '-B', 'odin/flowapi/check.py', '--stage', 'model'],
                        cwd=root, env=env, capture_output=True, text=True,
                    )
                    self.assertEqual(rejected.returncode, 1, rejected.stdout + rejected.stderr)
                    self.assertIn(mismatch, rejected.stdout)

    def test_each_entry_starts_managed_run(self):
        with tempfile.TemporaryDirectory(dir=os.environ.get('TMPDIR')) as tmp:
            root = Path(tmp)
            (root / '.raven').mkdir()
            raven = root / '.raven' / 'raven'
            raven.write_text('#!/bin/sh\nprintf "%s\\n" "$@"\nexit 37\n')
            raven.chmod(0o755)
            script = Path(__file__).resolve().parents[1] / 'scripts/check-noko.sh'
            env = dict(os.environ)
            env.pop('RAVEN_RUN_DIR', None)
            for package in ('adapter', 'cliargs', 'aicli', 'pdfcli', 'flowgraph'):
                with self.subTest(package=package):
                    result = subprocess.run(['sh', str(script), package], cwd=root,
                                            env=env, capture_output=True, text=True)
                    self.assertEqual(result.returncode, 37)
                    self.assertEqual(result.stdout.splitlines(),
                                     ['builds', 'run', '--', 'sh', 'scripts/check-noko.sh', package])

    def test_flowapi_standalone_starts_managed_run(self):
        with tempfile.TemporaryDirectory(dir=os.environ.get('TMPDIR')) as tmp:
            root = Path(tmp)
            (root / '.raven').mkdir()
            raven = root / '.raven' / 'raven'
            raven.write_text('#!/bin/sh\npwd\nprintf "%s\\n" "$@"\nexit 37\n')
            raven.chmod(0o755)
            source = Path(__file__).resolve().parents[1]
            (root / 'scripts').mkdir()
            for name in ('noko_simulation.py', 'check_modes.py', 'fault_controls.py', 'quint_version.py'):
                shutil.copyfile(source / 'scripts' / name, root / 'scripts' / name)
            (root / 'odin/flowapi').mkdir(parents=True)
            check = root / 'odin/flowapi/check.py'
            shutil.copyfile(source / 'odin/flowapi/check.py', check)
            env = dict(os.environ)
            env.pop('RAVEN_RUN_DIR', None)
            result = subprocess.run([sys.executable, '-B', str(check), '--offline-only'],
                                    cwd=Path(tmp).parent, env=env, capture_output=True, text=True)
            self.assertEqual(result.returncode, 37, result.stderr)
            self.assertEqual(result.stdout.splitlines(),
                             [str(root), 'builds', 'run', '--', sys.executable, '-B', str(check), '--offline-only'])

    def test_inherited_shell_placement(self):
        with tempfile.TemporaryDirectory(dir=os.environ.get('TMPDIR')) as tmp:
            root = Path(tmp)
            base = root / '.raven'
            run = base / 'run.0123456789abcdef'
            run.mkdir(parents=True)
            scripts = root / 'scripts'
            scripts.mkdir()
            source = Path(__file__).resolve().parents[1] / 'scripts'
            for name in ('check-noko.sh', 'noko_simulation.py', 'check-modes.sh', 'check_modes.py'):
                shutil.copyfile(source / name, scripts / name)
            (scripts / 'verify-design.sh').write_text('exit 0\n')
            bin_dir = root / 'bin'
            bin_dir.mkdir()
            mise = bin_dir / 'mise'
            mise.write_text('#!/bin/sh\nshift 2\nexec "$@"\n')
            mise.chmod(0o755)
            odin = bin_dir / 'odin'
            odin.write_text('#!/bin/sh\nexit 37\n')
            odin.chmod(0o755)
            env = dict(os.environ, RAVEN_RUN_DIR=str(run), PATH=str(bin_dir) + os.pathsep + os.environ['PATH'])
            for package in ('adapter', 'cliargs', 'aicli', 'pdfcli', 'flowgraph'):
                result = subprocess.run(['sh', 'scripts/check-noko.sh', package], cwd=root,
                                        env=env, capture_output=True, text=True)
                self.assertEqual(result.returncode, 37, result.stderr)
                dirs = list(run.glob('noko-' + package + '.*'))
                self.assertEqual(len(dirs), 1)
                self.assertIn(str(dirs[0]), result.stdout)

    def test_validation(self):
        with tempfile.TemporaryDirectory(dir=os.environ.get('TMPDIR')) as tmp:
            root = Path(tmp) / 'checkout'
            root.mkdir()
            base = Path(tmp) / 'physical space'
            base.mkdir()
            (root / '.raven').symlink_to(base, target_is_directory=True)
            run = base / 'run.0123456789abcdef'
            run.mkdir()
            env = {'RAVEN_RUN_DIR': str(run)}
            trace = run / 'traces.abc-123'
            trace.mkdir()
            for i in range(100):
                (trace / f'{i}.itf.json').touch()
            line = 'ITF directory .raven/run.0123456789abcdef/traces.abc-123 (seed 12345)'
            self.assertEqual(run_dir(root, env), run)
            self.assertEqual(simulation_dir(root, line, env), trace)
            scripts = root / 'scripts'
            scripts.mkdir()
            script = scripts / 'noko_simulation.py'
            shutil.copyfile(Path(__file__).resolve().parents[1] / 'scripts/noko_simulation.py', script)
            log = root / 'simulation.log'
            log.write_bytes(line.encode())
            cli_env = dict(os.environ, **env)
            cli_env.pop('RAVEN_QUINT_KEEP_ALL', None)
            def cli():
                return subprocess.run([sys.executable, '-B', str(script), 'simulation', str(log)],
                                      env=cli_env, capture_output=True, text=True)
            result = cli()
            self.assertEqual(result.returncode, 0)
            self.assertEqual(result.stdout, str(trace) + '\n')
            log.write_bytes((line + '\rtrailing').encode())
            result = cli()
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(result.stdout, '')
            self.assertTrue(result.stderr)
            for bad in ('', line + '\n' + line, line.replace('12345', '1'),
                        line.replace('0123456789abcdef', '1123456789abcdef'),
                        line.replace('.raven/', '/.raven/'),
                        line.replace('traces.abc-123', 'traces.missing'),
                        line.replace('traces.abc-123', '../traces.abc-123'),
                        line + '\vtrailing', line + '\rtrailing',
                        line + '\nITF directory malformed',
                        line.replace(run.name, 'run.0123456789abcdeF'),
                        line.replace('traces.abc-123', 'traces.'),
                        line.replace('traces.abc-123', 'traces.bad.name')):
                with self.assertRaises(ValueError):
                    simulation_dir(root, bad, env)
            (trace / 'extra.itf.json').touch()
            with self.assertRaises(ValueError):
                simulation_dir(root, line, env)
            (trace / 'extra.itf.json').unlink()
            (trace / '0.itf.json').unlink()
            with self.assertRaises(ValueError):
                simulation_dir(root, line, env)
            (trace / '0.itf.json').symlink_to(trace / '1.itf.json')
            with self.assertRaises(ValueError):
                simulation_dir(root, line, env)
            top = base / 'traces.keep'
            top.mkdir()
            for i in range(100):
                (top / f'{i}.itf.json').touch()
            unmanaged = 'ITF directory .raven/traces.keep (seed 12345)'
            self.assertEqual(simulation_dir(root, unmanaged, {}), top)
            self.assertEqual(simulation_dir(root, unmanaged, dict(env, RAVEN_QUINT_KEEP_ALL='1')), top)
            log.write_text(unmanaged)
            for mode in ('unmanaged', 'keep'):
                if mode == 'unmanaged':
                    cli_env.pop('RAVEN_RUN_DIR', None)
                else:
                    cli_env.update(env, RAVEN_QUINT_KEEP_ALL='1')
                result = cli()
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout, str(top) + '\n')
            with self.assertRaises(ValueError):
                simulation_dir(root, unmanaged, env)
            alias = run / 'traces.alias'
            alias.symlink_to(top, target_is_directory=True)
            with self.assertRaises(ValueError):
                simulation_dir(root, line.replace('traces.abc-123', 'traces.alias'), env)
            other = base / 'run.1123456789abcdef'
            other.mkdir()
            other_trace = other / trace.name
            other_trace.mkdir()
            for i in range(100):
                (other_trace / f'{i}.itf.json').touch()
            foreign = Path(tmp) / 'foreign' / other.name
            foreign.mkdir(parents=True)
            with self.assertRaises(ValueError):
                simulation_dir(root, line.replace(run.name, other.name), env)
            with self.assertRaises(ValueError):
                run_dir(root, {'RAVEN_RUN_DIR': str(root / '.raven' / run.name)})
            with self.assertRaises(ValueError):
                run_dir(root, {'RAVEN_RUN_DIR': str(foreign)})
            link = base / 'run.aaaaaaaaaaaaaaaa'
            link.symlink_to(run, target_is_directory=True)
            with self.assertRaises(ValueError):
                run_dir(root, {'RAVEN_RUN_DIR': str(link)})
            file_trace = run / 'traces.file'
            file_trace.touch()
            with self.assertRaises(ValueError):
                simulation_dir(root, line.replace('traces.abc-123', 'traces.file'), env)


if __name__ == '__main__':
    unittest.main()
