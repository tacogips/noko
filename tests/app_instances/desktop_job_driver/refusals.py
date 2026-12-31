#!/usr/bin/env python3
"""Usage: python3 -B refusals.py NOKO DRIVER PRIVATE_SCRATCH."""

from pathlib import Path
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from desktop_jobs import Case, available, require


def main():
    if len(sys.argv) != 4:
        raise SystemExit(__doc__)
    noko, driver, scratch = (Path(arg).resolve(strict=True) for arg in sys.argv[1:])
    require(scratch.is_dir() and scratch.stat().st_mode & 0o777 == 0o700, "PRIVATE_SCRATCH must have mode 0700")
    base = Path(tempfile.mkdtemp(prefix="desktop-job-refusals.", dir=scratch))
    for mode, outcome in (
        ("mismatched-catalog", b"job Stale false 0 false"),
        ("mismatched-grant", b"job Refused false 0 false"),
        ("expired", b"job Refused true 512 false"),
    ):
        case = Case(base, mode, noko, driver)
        case.seed()
        with case.invoke(mode) as p:
            require(outcome in case.finish(p, 0).splitlines(), f"unexpected outcome for {mode}")
        case.no_journal()
        require(available(case.slot / "desktop-0.lock"), f"lifetime lock leaked for {mode}")


if __name__ == "__main__":
    main()
