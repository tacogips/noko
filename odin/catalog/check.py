#!/usr/bin/env python3
"""Build and exercise the shipped catalog CLI in Raven scratch."""
from pathlib import Path
import subprocess
import sys
import tempfile

import check_cli
import check_init
import check_commit
import check_server
import check_retry
import check_barrier
import check_private_fanout
import check_consumer
import check_link
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402


def main():
    root = Path(__file__).resolve().parents[2]
    with tempfile.TemporaryDirectory(prefix='catalog-cli-build-', dir=root / '.raven') as scratch:
        check_retry.run(root, Path(scratch))
        check_consumer.run(root, Path(scratch))
        binary = Path(scratch) / 'noko'
        build = subprocess.run(['odin', 'build', 'odin/cmd/noko', *check_modes.plain(), '-out:' + str(binary)], cwd=root, check=False)
        if build.returncode:
            return build.returncode
        durability = Path(scratch) / 'noko-durability'
        build = subprocess.run(['odin', 'build', 'odin/cmd/noko', *check_modes.plain(), '-define:NOKO_CATALOG_DURABILITY_PROBE=true', '-out:' + str(durability)], cwd=root, check=False)
        if build.returncode:
            return build.returncode
        for built in (binary, durability):
            check_link.check(built, root)
        check_init.run(binary, durability)
        check_commit.run(binary, durability)
        check_cli.run(binary)
        check_server.run(binary)
        check_private_fanout.main(binary)
        probe = Path(scratch) / 'noko-probe'
        build = subprocess.run(['odin', 'build', 'odin/cmd/noko', *check_modes.plain(), '-define:NOKO_CATALOG_PROBE=true', '-out:' + str(probe)], cwd=root, check=False)
        if build.returncode:
            return build.returncode
        check_link.check(probe, root)
        check_barrier.run(probe)
        return 0


if __name__ == '__main__':
    raise SystemExit(main())
