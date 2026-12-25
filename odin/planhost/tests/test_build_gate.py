"""Exercise failed compiler invocations without running a stale planhost CLI."""
import contextlib
import io
from pathlib import Path
import runpy
import subprocess
import unittest
from unittest.mock import patch


class BuildGate(unittest.TestCase):
    def check_failure(self, failure, expected):
        main = runpy.run_path(str(Path(__file__).with_name("check.py")))["main"]
        state = main.__globals__
        calls = []

        def compile_cli(cmd, **kw):
            calls.append(cmd)
            self.assertEqual(cmd[:2], ["odin", "build"])
            self.assertEqual(kw["timeout"], 3000)
            output = Path(cmd[-1].removeprefix("-out:"))
            if len(calls) == 1:
                output.touch(mode=0o700)
            elif failure == "launch":
                raise FileNotFoundError("compiler unavailable")
            elif failure == "timeout":
                raise subprocess.TimeoutExpired(cmd, kw["timeout"])
            elif failure == "error":
                output.touch(mode=0o700)
                return subprocess.CompletedProcess(cmd, 1, b"", b"failed")
            return subprocess.CompletedProcess(cmd, 0, b"", b"")

        with patch.object(subprocess, "run", side_effect=compile_cli), contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(main(), 1)
        self.assertEqual(len(calls), 2)
        self.assertFalse(state["PRIVATE"].exists())
        self.assertIn("FAIL build-speed: " + expected, (state["RUN"] / "summary.log").read_text())

        if failure == "launch":
            self.assertIn(expected, (state["RUN"] / "02-build-speed.log").read_text())

    def test_compiler_launch_failure(self):
        self.check_failure("launch", "launch failed: compiler unavailable")

    def test_compile_timeout(self):
        self.check_failure("timeout", "timeout after 3000s")

    def test_exit_zero_without_executable(self):
        self.check_failure("missing", "missing executable")

    def test_nonzero_with_partial_executable(self):
        self.check_failure("error", "exit 1")


if __name__ == "__main__":
    unittest.main()
