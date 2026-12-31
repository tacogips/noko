"""Exercise the built maintainer command before any launcher descriptors exist."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


class DeliveryCommand(unittest.TestCase):
    def test_help_and_usage_before_workspace_access(self):
        with tempfile.TemporaryDirectory(prefix="desktop delivery help ") as run:
            root = Path(run)
            missing_home = root / "home must stay missing"
            env = {
                "HOME": str(missing_home),
                "XDG_CONFIG_HOME": str(root / "xdg config"),
                "XDG_DATA_HOME": str(root / "xdg data"),
                "XDG_CACHE_HOME": str(root / "xdg cache"),
                "TMPDIR": str(root / "scratch"),
                "PATH": "",
            }

            def invoke(*args, overrides=None):
                return subprocess.run(
                    [BINARY, *args],
                    cwd=root,
                    env=env | (overrides or {}),
                    stdin=subprocess.DEVNULL,
                    capture_output=True,
                    close_fds=True,
                    timeout=10,
                    check=False,
                )

            help_call = invoke("--help")
            self.assertEqual(help_call.returncode, 0, help_call.stderr)
            self.assertEqual(help_call.stderr, b"")
            self.assertLessEqual(len(help_call.stdout), 8192)
            for fragment in (
                b"build --version", b"stage --build", b"inspect --bundle",
                b"status", b"package --bundle", b"install --bundle",
                b"rollback --previous", b"uninstall --expect",
                b"recover --transaction", b"--apply", b"NOKO_PACKAGING_DRY_RUN",
            ):
                self.assertIn(fragment, help_call.stdout)

            for args in (
                (), ("--help", "--help"), ("status", "--expect", "invalid"),
                ("build", "--version", "1.2.3", "--version", "2.0.0", "--build-number", "1"),
                ("build", "--version", "1.2.3", "--build-number", "18446744073709551616"),
                ("stage", "--build"), ("inspect", "--bundle", "invalid-pin"),
                ("package", "--signing", "do-not-open.toml", "--live"),
                ("uninstall", "--apply", "unreviewed"), ("recover", "--transaction", "invalid-id"),
            ):
                with self.subTest(args=args):
                    result = invoke(*args)
                    self.assertEqual(result.returncode, 2, (result.stdout, result.stderr))
                    for argument in args:
                        if argument.startswith(("invalid-", "do-not-open")):
                            self.assertNotIn(os.fsencode(argument), result.stderr)
            self.assertEqual(list(root.iterdir()), [])


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("usage: check_help.py /absolute/path/to/noko-desktop-delivery")
    binary = Path(sys.argv.pop()).resolve(strict=True)
    if not binary.is_file():
        raise SystemExit("the delivery command must be a built executable")
    BINARY = str(binary)
    unittest.main()
