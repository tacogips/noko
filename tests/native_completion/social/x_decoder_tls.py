"""Keep individual strict receipts for the twelve decoder fixture rows."""
from contextlib import redirect_stderr, redirect_stdout
import os
from pathlib import Path
import subprocess
import sys


sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
import native_tests  # noqa: E402


ROWS = (
    "full", "singleton", "historical-clean-omission", "only-second",
    "reversed-request", "omission-with-error", "full-with-error",
    "duplicate-id", "foreign-id", "malformed-json", "nonobject-root", "nonarray-data",
)
NAME = "x.x_execution_tls_posts_decoder_coverage"


def run_row(directory, binary, name):
    row = os.environ["NOKO_X_POSTS_COVERAGE_ROW"]
    if row not in ROWS or name != NAME:
        raise ValueError("unexpected decoder row or native selector")
    log = directory / f"{row}.log"
    status = 1
    with log.open("x") as stream, redirect_stdout(stream), redirect_stderr(stream):
        # Reap the native process before the fixture's outer 120 s command cap.
        native_tests.LIMIT = 100
        try:
            status = native_tests.main([binary, "1", name])
        except (OSError, subprocess.SubprocessError) as error:
            print(f"Native decoder row failed ({type(error).__name__})")
        finally:
            print(f"\nExit status: {status}")
    print(f"X decoder {row} exit={status} {log}", flush=True)
    return status


def run_peer(directory, peer, binary, name):
    if name != NAME:
        raise ValueError("unexpected decoder native selector")
    directory.mkdir(mode=0o700)
    native_tests.clean_controls([name])
    status = subprocess.run(
        [sys.executable, "-B", peer, "posts-decoder-coverage", sys.executable, "-IB",
         __file__, "row", directory, binary, name],
        stdin=subprocess.DEVNULL,
    ).returncode
    if status != 0:
        return status
    if {entry.name for entry in directory.iterdir()} != {f"{row}.log" for row in ROWS}:
        raise ValueError("incomplete decoder row receipts")
    for row in ROWS:
        output = (directory / f"{row}.log").read_text()
        if not output.endswith("\nExit status: 0\n"):
            raise ValueError(f"failed decoder row receipt: {row}")
        native_tests.clean([name], 0, output)
    # The dispatch has one named selection. Forward a genuine native report
    # after all twelve per-row receipts and the foreground peer have passed.
    print(output.removesuffix("\nExit status: 0\n"), end="", flush=True)
    return 0


if __name__ == "__main__":
    try:
        if sys.argv[1] == "row":
            directory, binary, name = sys.argv[2:]
            status = run_row(Path(directory), binary, name)
        else:
            directory, peer, runner, binary, name = sys.argv[1:]
            if Path(runner) != Path(native_tests.__file__):
                raise ValueError("unexpected native runner path")
            status = run_peer(Path(directory), peer, binary, name)
    except (OSError, ValueError, KeyError, native_tests.Rejected) as error:
        sys.exit(str(error).splitlines()[0])
    sys.exit(status)
