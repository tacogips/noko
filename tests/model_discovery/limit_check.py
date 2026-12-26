#!/usr/bin/env python3
"""The process limits of the model discovery harnesses, and their outcomes.

    limit_check.py

Each wrapper's effective timeout is captured from a fake subprocess.run, which
also shows that a timeout, a nonzero exit, a failed build and the expected
failure of a mutant stay different outcomes. No program is started.
"""

from __future__ import annotations

import pathlib
import subprocess
import sys
import tempfile
from unittest import mock

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import check  # noqa: E402
import mutants  # noqa: E402
import replay_check  # noqa: E402
import tls_check  # noqa: E402

# No ordinary process gets less. Protocol and simulated deadlines are separate.
LEAST = 1800


def expect(condition, message):
    if not condition:
        raise SystemExit(f"FAIL: {message}")


def wrappers():
    """(name, call) of every place that starts an ordinary process."""
    home = mock.Mock(path=pathlib.Path("."))
    home.env.return_value = {}
    return (
        ("check.run", lambda: check.run("noko", home)),
        ("tls_check.fetch", lambda: tls_check.fetch("client", 1, "-")),
        ("mutants.run", lambda: mutants.run(["odin"], pathlib.Path("."))),
        ("replay_check.run", lambda: replay_check.run(["replay"])),
    )


def limits():
    for name, call in wrappers():
        seen = []

        def record(args, **kwargs):
            seen.append(kwargs.get("timeout"))
            return subprocess.CompletedProcess(args, 0, "", "")

        with mock.patch.object(subprocess, "run", record):
            call()
        expect(len(seen) == 1 and seen[0] is not None and seen[0] >= LEAST, f"{name}: timeout {seen}")

        def expire(args, **kwargs):
            raise subprocess.TimeoutExpired(args, kwargs["timeout"])

        with mock.patch.object(subprocess, "run", expire):
            try:
                call()
                raised = None
            except subprocess.TimeoutExpired as error:
                raised = error
        expect(raised is not None, f"{name}: a timeout was swallowed")


def mutant_outcomes():
    """mutants.main over a fake toolchain: clean run, check of the mutant, mutant run."""
    test = mutants.MUTANTS[0][5]
    ok, failed = (0, ""), (1, "")
    rows = (
        ("clean build fails", [failed], "the unmutated copy fails"),
        ("mutant does not compile", [ok, failed], "the mutant does not compile"),
        ("mutant survives", [ok, ok, (0, test)], "not caught by"),
        ("other failure", [ok, ok, (1, "another test")], "not caught by"),
        ("caught", [ok, ok, (1, test)] * len(mutants.MUTANTS), None),
    )
    for name, script, want in rows:
        if want is None:
            script = [step for mutant in mutants.MUTANTS for step in (ok, ok, (1, mutant[5]))]
        answers = list(script)

        def fake(args, **_kwargs):
            code, output = answers.pop(0)
            return subprocess.CompletedProcess(args, code, output, "")

        with tempfile.TemporaryDirectory() as root, mock.patch.object(subprocess, "run", fake):
            try:
                mutants.main([str(pathlib.Path(root) / "work")])
                outcome = None
            except SystemExit as error:
                outcome = str(error)
        expect(outcome is None if want is None else outcome is not None and want in outcome, f"mutants {name}: {outcome!r}")
        expect(not answers, f"mutants {name}: {len(answers)} steps left")


def main() -> int:
    limits()
    mutant_outcomes()
    print("model discovery limits and outcomes passed")
    return 0


if __name__ == "__main__":
    sys.exit(main())
