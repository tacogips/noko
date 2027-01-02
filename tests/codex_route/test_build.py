import importlib.util
from pathlib import Path
import unittest
from unittest.mock import patch
import sys
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402


spec = importlib.util.spec_from_file_location('codex_route_check', Path(__file__).with_name('check.py'))
check = importlib.util.module_from_spec(spec)
spec.loader.exec_module(check)


class PrivateBuildTest(unittest.TestCase):
    def test_each_run_builds_entry_point_into_its_own_directory(self):
        with patch.object(check.subprocess, 'run') as run:
            first = check.build_binary('/run/first')
            second = check.build_binary('/run/second')

        self.assertEqual(first, Path('/run/first/noko'))
        self.assertEqual(second, Path('/run/second/noko'))
        for call, binary in zip(run.call_args_list, (first, second)):
            args = call.args[0]
            self.assertEqual(args[:3], ['odin', 'build', 'odin/cmd/noko', *check_modes.plain()])
            self.assertIn(f'-out:{binary}', args)
            self.assertTrue(call.kwargs['check'])


if __name__ == '__main__':
    unittest.main()
