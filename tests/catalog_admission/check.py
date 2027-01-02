"""Catalog admission acceptance fixtures 1, 2 and 3 on real noko binaries.

Usage: python3 -B tests/catalog_admission/check.py DEBUG_BINARY SPEED_BINARY

Both binaries must be the real Darwin CLI built without NOKO_CATALOG_PROBE. Each one
runs the same cases in its own private fixture under a fresh run directory below the
checkout-hashed build root. Servers are loopback children with a stdin token, the
review controller is the offline synthetic one, and no provider or network is used.
Only the owned run directory is removed on exit.
"""
import shutil
import sys
import tempfile
from pathlib import Path

from acceptance import flow, inputs, review
from acceptance.harness import Fixture, scratch_root
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402


def verify(label, binary, run):
    job = Path(tempfile.mkdtemp(prefix=label + ".", dir=run))
    fx = Fixture(str(binary), job)
    try:
        flows = flow.run(fx)
        inputs.run(fx)
        review.run(fx, flows)
    finally:
        fx.close()
    print(f"catalog admission {label}: registration, inputs and review-run passed with {fx.counter} request keys")


def main(argv):
    if not __debug__:
        raise RuntimeError("Assertions are required")
    if len(argv) != 3:
        raise SystemExit(__doc__)
    debug, speed = (Path(a).resolve(strict=True) if a else "" for a in argv[1:])
    if debug == speed:
        raise SystemExit("the debug and speed binaries must differ")
    run = scratch_root()
    try:
        for label, binary in check_modes.given((("debug", debug), ("speed", speed))):
            verify(label, binary, run)
    finally:
        shutil.rmtree(run, ignore_errors=True)


if __name__ == "__main__":
    main(sys.argv)
