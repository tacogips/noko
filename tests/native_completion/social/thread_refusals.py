"""Check the shipped Threads CLI's account and broken-output exit paths."""

import os
from pathlib import Path
import subprocess
import sys


def check(cli, home):
    prefix = (cli, "connector", "thread")
    username = "offline_fixture"
    follow = ("intent-follow", "--username", username, "--account", "local", "--grant", "intent-follow")
    read = ("profile-lookup", "--username", username)
    grants = ("--account", "missing-fixture", "--grant", "profile-lookup")

    def invoke(args, stdout=subprocess.PIPE):
        return subprocess.run(
            (*prefix, *args), cwd=home, stdin=subprocess.DEVNULL,
            stdout=stdout, stderr=subprocess.PIPE, timeout=30, check=False,
        )

    def expect(result, status, output, diagnostic):
        actual = (result.returncode, result.stdout, result.stderr)
        assert actual == (status, output, diagnostic), (result.args, actual)

    expect(invoke(follow), 0, b"https://www.threads.com/intent/follow?username=offline_fixture\n", b"")
    reader, writer = os.pipe()
    try:
        os.close(reader)
        expect(invoke(follow, writer), 1, None, b"noko: error: writing the result failed\n")
    finally:
        os.close(writer)

    expect(invoke((*read, *grants, "--grant", "me")), 2, b"",
           b"noko: invalid Threads arguments or grants\n")
    expect(invoke((*read, *grants)), 3, b"", b"noko: Threads account or journal unavailable\n")
    assert list(home.iterdir()) == [], "local intent and rejected reads left files in HOME"
    print("Threads CLI accounted for all four invocations and left HOME empty.")


if __name__ == "__main__":
    check(sys.argv[1], Path(os.environ["HOME"]))
