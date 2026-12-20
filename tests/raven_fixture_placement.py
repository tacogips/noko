"""Focused checks for Raven fixture ownership and standalone cleanup."""
import importlib.util
import os
from pathlib import Path
import tempfile
from unittest.mock import patch

root = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("scratch", root / "odin/runhost/scratch.py")
scratch = importlib.util.module_from_spec(spec)
spec.loader.exec_module(scratch)

with tempfile.TemporaryDirectory(dir=(root / '.raven').resolve()) as temporary:
    checkout = Path(temporary)
    raven = checkout / '.raven'
    raven.mkdir()
    run = raven / 'run.0123456789abcdef'
    run.mkdir(mode=0o700)
    with patch.object(scratch, 'ROOT', checkout), patch.dict(os.environ, {'RAVEN_RUN_DIR': str(run)}):
        with scratch.fixture_directory(checkout) as fixture:
            fixture = Path(fixture)
            assert fixture.parent == run
        assert fixture.is_dir()
        cwd = scratch.fixture_cwd()
        assert cwd.parent == run and (cwd / '.raven').is_dir()
        with patch.dict(os.environ, {'RAVEN_RUN_DIR': str(raven / 'invalid')}):
            try:
                scratch.active_run()
            except ValueError:
                pass
            else:
                raise AssertionError('invalid hint accepted')
        alias = raven / 'run.fedcba9876543210'
        alias.symlink_to(run, target_is_directory=True)
        with patch.dict(os.environ, {'RAVEN_RUN_DIR': str(alias)}):
            try:
                scratch.active_run()
            except ValueError:
                pass
            else:
                raise AssertionError('symlink hint accepted')
        run.chmod(0o755)
        try:
            try:
                scratch.active_run()
            except ValueError:
                pass
            else:
                raise AssertionError('nonprivate run accepted')
        finally:
            run.chmod(0o700)
    with patch.dict(os.environ, {}, clear=True):
        with scratch.fixture_directory(checkout) as fixture:
            fixture = Path(fixture)
            assert fixture.is_dir()
        assert not fixture.exists()
print('fixture placement checks passed')
