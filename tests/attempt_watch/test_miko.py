"""Offline contract checks for the Miko lanes of the progress gate."""

from pathlib import Path
import sys
import tempfile
from types import SimpleNamespace
import unittest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'scripts'))
import check_modes
from miko import verify_miko


class MikoSelectionTests(unittest.TestCase):
    def check_gate(self, *, driver_count=24, steer_count=5, responses=None,
                   stop_driver=None, stop_steer=None, pin_only=False, failures=()):
        with tempfile.TemporaryDirectory(prefix='watch miko ') as directory:
            root = Path(directory) / 'synthetic checkout'
            root.mkdir()
            scratch = Path(directory) / 'private scratch'
            scratch.mkdir()
            self.record_gate(root, scratch, driver_count, steer_count, responses or {},
                             stop_driver, stop_steer, pin_only, failures)

    def record_gate(self, root, scratch, driver_count, steer_count, responses,
                    stop_driver, stop_steer, pin_only, failures):
        repo = root / 'vendor' / 'miko'
        codex = repo / 'codex'
        raven = root / '.raven' / 'raven'
        work = scratch / 'watch-miko'
        home = work / 'home'
        fixture = work / 'codex-fixture'
        consumer = work / 'consumer'
        peer = work / 'peer'
        mode = check_modes.tool()
        expected_env = dict(HOME=str(home), TMPDIR=str(work), TMP=str(work),
                            TEMP=str(work), RAVEN_RUN_DIR=str(work))

        revision = 'a' * 40
        outputs = {
            'pin': (0, f'160000 commit {revision}\tvendor/miko\n'),
            'head': (0, revision + '\n'),
        }
        expected = [
            ('pin', ['git', 'ls-tree', 'HEAD', '--', 'vendor/miko']),
            ('head', ['git', '-C', repo, 'rev-parse', 'HEAD']),
        ]
        products = {}

        def lane(main, model, source, names, stop_after):
            traces = work / main
            out_itf = traces / '{test}.itf.json'
            products[main + '-directed'] = names
            replay = work / (main + '-replay')
            witnesses = [traces / (name + '.itf.json') for name in names]
            calls = [
                (main + '-directed', ['quint', 'test', model, '--main', main,
                                      '--backend', 'typescript', '--match', '_run$',
                                      '--seed=12345', '--out-itf', out_itf]),
                (main + '-build', ['odin', 'build', source, mode, '-vet', f'-out:{replay}']),
                (main + '-replay', [replay, *witnesses]),
            ]
            if main == 'driver':
                calls += [
                    ('mutate-reaps', [replay, '--mutate-reaps', *witnesses]),
                    ('mutate-correlation', [replay, '--mutate-correlation', *witnesses]),
                ]
            calls.append((main + '-seeded', ['quint', 'run', model, '--main', main,
                                             '--backend', 'typescript', '--invariant=safe',
                                             '--max-samples=100', '--max-steps=60',
                                             '--seed=12345', '--verbosity=1']))
            if stop_after is not None:
                stop_index = [name for name, _ in calls].index(stop_after)
                return calls[:stop_index + 1]
            return calls

        if not pin_only:
            outputs.update({
                'lean': (0, 'axiom audit ok: Codex'),
                'native': (0, 'All tests were successful.'),
                'mutate-reaps': (1, 'mismatch'),
                'mutate-correlation': (1, 'mismatch'),
            })
            expected += [
                ('lean', [raven, 'lean', 'prove', codex / 'proofs' / 'Codex.lean']),
                ('quint-types', [raven, 'quint', 'check', codex / 'driver.qnt']),
            ]
            expected.append(('fixture', ['odin', 'build', codex / 'tests' / 'fixture', mode,
                                         '-vet', f'-out:{fixture}']))
            expected.append(('native', ['odin', 'test', codex, mode, '-vet',
                                        '-define:ODIN_TEST_THREADS=1',
                                        '-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true',
                                        f'-out:{work / "test-codex"}']))
            expected.append(('consumer-build', ['odin', 'build', codex / 'tests' / 'consumer',
                                                mode, '-vet', f'-out:{consumer}']))
            expected.append(('consumer', [consumer, fixture, peer]))
            expected += lane('driver', codex / 'driver.qnt', codex / 'replay',
                             [f'driver_{i:02d}_run' for i in range(driver_count)], stop_driver)
            expected += lane('steer', codex / 'steer.qnt', codex / 'replay' / 'steer',
                             [f'steer_{i:02d}_run' for i in range(steer_count)], stop_steer)

        outputs.update(responses)
        expected_calls = [('watch-miko-' + name, list(map(str, argv)), expected_env)
                          for name, argv in expected]
        calls = []
        failed_notes = []

        def run(name, argv, env):
            index = len(calls)
            call = (name, list(argv), dict(env))
            self.assertLess(index, len(expected_calls), f'unexpected call {name}')
            self.assertEqual(call, expected_calls[index], f'call {index + 1}: {name}')
            calls.append(call)
            self.assertTrue(home.is_dir())
            key = name.removeprefix('watch-miko-')
            if key == 'consumer':
                self.assertTrue(peer.is_dir())
            if key in products:
                template = Path(argv[argv.index('--out-itf') + 1])
                self.assertEqual(list(template.parent.iterdir()), [])
                for trace in reversed(products[key]):
                    template.with_name(template.name.replace('{test}', trace)).touch(exist_ok=False)
                for decoy in ('decoy.itf.json', 'decoy_run.itf.json.bak'):
                    template.with_name(decoy).touch(exist_ok=False)
            returncode, stdout = outputs.get(key, (0, ''))
            return SimpleNamespace(returncode=returncode, stdout=stdout)

        def note(ok, label):
            if not ok:
                failed_notes.append(label)
            return ok

        verify_miko(root, scratch, run, note)
        self.assertEqual(calls, expected_calls)
        self.assertEqual(failed_notes, list(failures))

    def test_directed_and_seeded_select_each_lane_and_replay_all_matches(self):
        for driver_count, steer_count in ((24, 5), (27, 8)):
            with self.subTest(driver_count=driver_count, steer_count=steer_count):
                self.check_gate(driver_count=driver_count, steer_count=steer_count)

    def test_trace_minimum_is_per_lane(self):
        self.check_gate(driver_count=23, steer_count=6, stop_driver='driver-directed',
                        failures=('watch Miko driver traces',))
        self.check_gate(driver_count=25, steer_count=4, stop_steer='steer-directed',
                        failures=('watch Miko steer traces',))

    def test_directed_failure_skips_lane_even_with_enough_products(self):
        self.check_gate(stop_driver='driver-directed', responses={'driver-directed': (1, '')},
                        failures=('watch Miko driver-directed',))
        self.check_gate(stop_steer='steer-directed', responses={'steer-directed': (1, '')},
                        failures=('watch Miko steer-directed',))

    def test_build_failure_skips_replay_and_seed(self):
        self.check_gate(stop_driver='driver-build', responses={'driver-build': (1, '')},
                        failures=('watch Miko driver-build',))
        self.check_gate(stop_steer='steer-build', responses={'steer-build': (1, '')},
                        failures=('watch Miko steer-build',))

    def test_replay_or_seed_failure_survives_other_successes(self):
        for name in ('driver-replay', 'driver-seeded', 'steer-replay', 'steer-seeded'):
            with self.subTest(call=name):
                self.check_gate(responses={name: (1, '')}, failures=('watch Miko ' + name,))

    def test_each_driver_mutant_requires_exit_one_and_mismatch(self):
        for name in ('mutate-reaps', 'mutate-correlation'):
            for result in ((0, 'mismatch'), (1, 'unrelated failure'), (2, 'mismatch')):
                with self.subTest(call=name, result=result):
                    self.check_gate(responses={name: result}, failures=('watch Miko ' + name,))

    def test_gitlink_mismatch_stops_after_head(self):
        self.check_gate(pin_only=True, responses={'head': (0, 'b' * 40 + '\n')},
                        failures=('Miko tested revision matches the selected gitlink',))

    def test_audit_and_native_markers_are_required_on_exit_zero(self):
        self.check_gate(responses={'lean': (0, '')}, failures=('watch Miko proof audit',))
        self.check_gate(responses={'native': (0, '')}, failures=('watch Miko native test summary',))


if __name__ == '__main__':
    unittest.main()
