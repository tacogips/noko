"""The native runhost suite in the selected compile modes (scripts/check_modes.py), at most NOKO_CHECK_WORKERS at once.

usage, from the checkout root inside `raven builds run`: python -B tests/runhost_native.py

Each mode runs in a new private directory with an empty .raven, and writes its
binary to the run directory. See docs/migration/noko-parallel-checks.md.
"""

import os
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.append(str(ROOT / "scripts"))
sys.path.append(str(ROOT / "tests/parallel"))
import check_modes  # noqa: E402
import pool  # noqa: E402


def modes():
    return check_modes.select(("none", "speed"))


def command(package, work, mode):
    return [
        "odin", "test", str(package), "-vet", f"-o:{mode}",
        "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
        f"-out:{work}/{mode}",
    ]


def suite(package, work, mode):
    def action():
        fixture = Path(tempfile.mkdtemp(prefix="runhost-fixture.", dir=work))
        (fixture / ".raven").mkdir()
        return pool.exit_status(pool.call(command(package, work, mode), cwd=fixture))

    return pool.Job(f"runhost native -o:{mode}", action)


def main():
    work = os.environ.get("RAVEN_RUN_DIR", "")
    if not os.path.isabs(work) or not os.path.isdir(work) or Path.cwd().resolve() != ROOT:
        print("runhost-native: run from the checkout root inside a Raven run", file=sys.stderr)
        return 2
    package = ROOT / "odin/runhost"
    logs = Path(tempfile.mkdtemp(prefix="runhost-native.", dir=work))
    with pool.Control() as control:
        result = pool.run_jobs(
            [suite(package, work, mode) for mode in modes()], pool.worker_count(), control,
            logs=logs, emit=lambda line: pool.line(f"runhost-native: {line}"),
        )
    return result.status


if __name__ == "__main__":
    sys.exit(main())
