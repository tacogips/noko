"""The workers client's tests in odin/webhost: the test binary is built once
and only these five are selected when it runs. The whole webhost suite, which
this screen does not own, is never run.

usage: webhost_client.py <dir of the mode> <none|speed>
"""
from pathlib import Path
import subprocess
import sys

sys.path.append(str(Path(__file__).resolve().parents[1] / "app_shell"))
import harness  # noqa: E402
from harness import PROCESS_LIMIT, ROOT, require  # noqa: E402

NAMES = ("workers_client_requests", "workers_client_bootstrap", "workers_client_snapshot",
         "workers_client_faults", "workers_client_bound_send")


def check(directory, mode, run=subprocess.run):
    directory = Path(directory).resolve()
    binary = directory / "webhost-client-tests"
    run(["odin", "build", str(ROOT / "odin/webhost"), "-build-mode:test", "-vet", f"-o:{mode}",
         "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1", f"-out:{binary}"],
        cwd=ROOT, check=True, timeout=PROCESS_LIMIT)
    work = directory / "webhost-client"
    work.mkdir(mode=0o700)
    selection = "-tests:" + ",".join(f"webhost.{name}" for name in NAMES)
    stdout, stderr, returncode = harness.captured(run, [str(binary), selection], work)
    print(stdout + stderr, flush=True)
    # A name the binary lacks is reported and left out, so the count refuses it.
    failed = harness.read_summary(stdout, stderr, returncode, "webhost", len(NAMES), "webhost client")
    require(not failed, f"webhost client tests failed: {failed}")


if __name__ == "__main__":
    check(*sys.argv[1:])
