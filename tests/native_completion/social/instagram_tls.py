"""Require the real Instagram peer result and the exact native test report."""
from pathlib import Path
import subprocess
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from native_tests import Rejected, clean, clean_controls  # noqa: E402


def main(argv):
    scratch, odin, python, selected, *mode_flags = argv
    names = selected.split(",")
    clean_controls(names)
    result = subprocess.run(
        [python, "-B", "odin/connectors/instagram/tests/offline.py", scratch, odin,
         *mode_flags, "-define:ODIN_TEST_LOG_STATE_CHANGES=true"],
        stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=240,
    )
    output = result.stdout.decode(errors="replace")
    print(output, end="", flush=True)
    clean(names, result.returncode, output)


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except Rejected as error:
        print(str(error).splitlines()[0], file=sys.stderr)
        sys.exit(1)
