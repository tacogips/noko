"""Require a completed, named transcript from the real offline typed dispatcher."""

from contextlib import ExitStack
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "tests/typed_provider"))
import check as fixture

STATUS_CASES = (201, 302, 401, 402, 429, 500, 502, 503, 524, 529)
ROWS = ("openrouter_decisions", "openrouter_extractions", "typesafe_systemone")
PREFLIGHT = {
    "uninstalled": 1, "loopback-sibling-rejects-public-grammar": 2,
    "consent": 3, "grant-provider": 3, "grant-route": 3, "grant-model": 3,
    "grant-endpoint": 2, "grant-credential-fd": 3,
    "bad-workspace-id-0": 2, "bad-generation-01": 2, "bad-generation-184467": 2,
    "bad-grant-sha256-FFFFFF": 2, "bad-deadline-ms-60001": 2, "bad-deadline-ms-01": 2,
    "bad-credential-fd-02": 2, "bad-credential-fd-65536": 2, "bad-provider-OpenRo": 2,
    "underlying-revoke-alias": 2, "underlying-stdin-alias": 2, "terminal-input": 2,
    "revoked-data": 3, "revoked-hup": 3, "typesafe-extraction": 2, "digest-includes-lf": 3,
    "wrong-model": 2, "decoded-duplicate-key": 2, "assets": 2, "oversized": 2,
    "trailing-document": 2, "invalid-utf8": 2, "extraction-number": 2, "extraction-date": 2,
    "credential-wait-timeout": 124,
}
SETTLEMENT = {
    "digest-matches-lf": 0, "input-65535": 0, "input-65536": 0,
    "credential-at-cap": 0, "cancel-read": 130, "cancel-close": 130, "cancel-open": 130,
    "missing-eof": 1, "unclean": 1, "trailing-http": 1,
    "missing-timeout": 1, "reject-timeout": 1, "read-fails-after-write": 1,
    "open-fails-before-write": 1, "closed-output": 1, "refused": 1, "refused-reflected": 1,
    "bad-usage": 1, "reflection": 1, "byte-offset": 1, "escaped-reflection": 1,
    "empty-extraction-list": 0, "optional-system-usage": 0, "mixed-system-questions": 0,
}


def shipped_refusal(binary, scratch):
    case = scratch / "typed-product"
    case.mkdir(mode=0o700)
    env = dict.fromkeys(("HOME", "TMPDIR", "TMP", "TEMP"), str(case))
    env["PATH"] = "/usr/bin:/bin"
    row = fixture.ROWS[2]
    model = secrets.token_hex(10)
    body, _, _ = fixture.fixture_data(row, model + "-wrong")
    with ExitStack() as pipes:
        credential, writer = os.pipe()
        pipes.callback(os.close, credential)
        with os.fdopen(writer, "wb") as output:
            output.write(fixture.TOKEN)
        revoke, keep_open = os.pipe()
        pipes.callback(os.close, revoke)
        pipes.callback(os.close, keep_open)
        args = fixture.command(row, model, body, credential, revoke)
        result = subprocess.run([*fixture.SANDBOX, binary, *args], input=body, cwd=case,
                                env=env, capture_output=True, pass_fds=(credential, revoke), timeout=8)
        assert (result.returncode, result.stdout, result.stderr) == (
            2, b"", b"noko: invalid decision request\n",
        ), (result.returncode, result.stdout, result.stderr)
        assert os.read(credential, len(fixture.TOKEN) + 1) == fixture.TOKEN
    assert not list(case.iterdir())
    print("Shipped CLI refused the mismatched direct TypeSafe request before reading credentials.")


def main():
    if len(sys.argv) != 3:
        raise SystemExit("usage: typed.py SCRATCH CLI")
    scratch, binary = (Path(arg).resolve(strict=True) for arg in sys.argv[1:])
    shipped_refusal(binary, scratch)
    answer = subprocess.run(
        [sys.executable, "-B", ROOT / "tests/typed_provider/check.py", "--scratch", scratch],
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
    )
    sys.stdout.buffer.write(answer.stdout)
    sys.stdout.flush()
    if answer.returncode:
        raise SystemExit(answer.returncode)
    expected = {
        **dict.fromkeys(ROWS, 0),
        **{f"{row}-{status}": 1 for row in ROWS for status in STATUS_CASES},
        **{f"unsafe-base-{n}": 2 for n in range(8)},
        **{f"bad-option-{n}": 2 for n in range(11)},
        **{f"credential-invalid-{n}": 1 for n in range(4)},
        **PREFLIGHT,
        **SETTLEMENT,
    }
    reported = re.findall(rb"^typed provider (\S+): exit (\d+)$", answer.stdout, re.M)
    actual = sorted((name.decode("ascii"), int(status)) for name, status in reported)
    assert actual == sorted(expected.items()), (actual, expected)
    print(f"Matched all {len(expected)} named typed exchange results.")


if __name__ == "__main__":
    main()
