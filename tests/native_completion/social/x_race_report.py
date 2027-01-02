"""Check custody and coverage of the report emitted by the native race oracle."""
from collections import Counter
import hashlib
import json
import os
from pathlib import Path
import stat
import sys


PAIR_CONTROLS = (
    "Before_Consume@0", "After_Consume@0", "After_Action_Claim@0",
    "After_Phase_Claim@1", "After_Receipt@1", "settled", "peer-held",
    "stale-missing", "late-outstanding", "wrong-confirmation",
    "Exclusive_Consumed", "Exclusive_Action", "Exclusive_Claim", "Exclusive_Receipt",
    "Written_Consumed", "Written_Action", "Written_Claim", "Written_Receipt",
)
FAULTS = ("current-right", "unused-expiry", "unsafe-lock", "symlink-lock",
          "truncated-consumed", "bad-consumed-mac")
PROHIBITED = (b"synthetic-x", b"synthetic-consumer-secret", b"synthetic-user-token",
              b"synthetic-user-secret", b"provider-only-canary", b"fixture.invalid")
MAX_REPORT_BYTES = 1024 * 1024
TERMINAL_STAGES = ("historical_headers", "terminal", "terminals", "settlement-terminals")


def unique_fields(pairs):
    fields = dict(pairs)
    if len(fields) != len(pairs):
        raise ValueError("duplicate race report member")
    return fields


def check_report(binary, report):
    pairs = ("unrestricted", *(f"{case}-{role}" for case in PAIR_CONTROLS for role in (1, 2)))
    expected = Counter((sample, stage) for sample in pairs for stage in (
        "binding", "prediction", "historical_headers", "historical_wire", "terminals",
        "settlement-terminals", "peer-observation",
    ))
    expected.update((sample, stage) for sample in FAULTS for stage in ("prediction", "terminal"))
    expected.update({("historical-predicates", "control"): 6,
                     ("xdiag-safe4", "frozen-negative"): 1,
                     ("xdiag-attach1", "historical-reference"): 1})

    with binary.open("rb") as stream:
        digest = hashlib.file_digest(stream, "sha256").hexdigest()
    fd = os.open(report, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(stream.fileno())
        if (info.st_mode != stat.S_IFREG | 0o600 or info.st_uid != os.geteuid()
                or info.st_nlink != 1 or not 0 < info.st_size <= MAX_REPORT_BYTES):
            raise ValueError("unsafe race report")
        data = stream.read(info.st_size + 1)
    if len(data) != info.st_size or not data.endswith(b"\n") or any(value in data for value in PROHIBITED):
        raise ValueError("incomplete race report or prohibited content")

    seen = Counter()
    for line in data.splitlines():
        entry = json.loads(line, object_pairs_hook=unique_fields)
        if type(entry) is not dict or "failure" in entry:
            raise ValueError("race report contains a failed or malformed stage")
        key = entry["sample"], entry["stage"]
        seen[key] += 1
        if key[1] == "binding" and entry.get("binary_sha256") != digest:
            raise ValueError("race report driver identity differs")
        if key[1] == "prediction" and not isinstance(entry.get("value"), dict):
            raise ValueError("race report prediction is missing")
        if key[1] in TERMINAL_STAGES and not seen[key[0], "prediction"]:
            raise ValueError("race report read a terminal before its prediction")
        if key[1] == "historical_headers" and entry.get("any") is not True:
            raise ValueError("race report lacks the historical Complete header")
        if key[1] == "historical_wire" and entry.get("passed") is not True:
            raise ValueError("race report lacks the historical wire verdict")
    if seen != expected:
        raise ValueError("race report sample or stage coverage differs")


if __name__ == "__main__":
    try:
        check_report(*map(Path, sys.argv[1:]))
    except (OSError, ValueError, KeyError, TypeError) as error:
        # Parser diagnostics can carry contents of a malformed report.
        sys.exit(f"X race report rejected ({type(error).__name__})")
    print(f"X authenticated race report completed. Evidence: {sys.argv[2]}")
