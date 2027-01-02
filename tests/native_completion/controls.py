"""Run each required offline native completion control suite by its exact file."""

import importlib.util
from pathlib import Path
import sys
import unittest
from unittest.mock import patch


HERE = Path(__file__).resolve().parent
SUITES = (
    "test_launch.py",
    "social/test_social.py",
    "social/test_x_sandbox.py",
    "services/test_ordinary_services.py",
    "social/test_inventory.py",
)
# Add future standalone desktop and productivity control suites here. The shared
# launcher fixtures already cover both routes. Services owns the exporter suite.


def run_suite(path):
    name = "_native_completion_" + path.stem
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    sys.modules[name] = module
    try:
        # Keep -I and make only the checked-in suite's directory importable.
        with patch.object(sys, "path", [str(path.parent), *sys.path]):
            spec.loader.exec_module(module)
            suite = unittest.TestLoader().loadTestsFromModule(module)
            count = suite.countTestCases()
            if count == 0:
                raise ValueError(f"{path}: no control cases")
            print(f"Running {count} controls from {path}", flush=True)
            result = unittest.TextTestRunner(verbosity=2).run(suite)
    finally:
        del sys.modules[name]
    if (result.testsRun != count or not result.wasSuccessful()
            or result.skipped or result.expectedFailures):
        raise ValueError(f"{path}: all {count} control cases must pass")


def main():
    if len(sys.argv) != 1 or not sys.flags.isolated or not sys.dont_write_bytecode or not __debug__:
        raise ValueError("run controls.py with python -IB and assertions enabled")
    for name in SUITES:
        if not (HERE / name).is_file():
            raise ValueError(f"missing required control suite: {name}")
    for name in SUITES:
        run_suite(HERE / name)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError) as error:
        sys.exit(str(error))
