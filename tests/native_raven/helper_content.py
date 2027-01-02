"""Compare the decoded content of Raven E's real helper observations.

Pass the unmodified Readback from open_launch().read() and the same reviewed
SealedPlan used there. Structural and filesystem validation belongs to that
reader. This step uses only decoded evidence and the seal, including the
independently reviewed ReuseRule count receipt.
"""

import hashlib
import os
import re

from helper_observation import (
    AUDIT_NEGATIVES, AUDIT_SLOT, Entry, ObservationError, Readback, SealedPlan,
    _absolute, _canonical, _check_plan, _exit_code, _fields, _require,
)


LARGE = 16 * 1024


def _stream_text(data):
    value = data.decode("utf-8", "backslashreplace")
    if len(value) > LARGE:
        digest = hashlib.sha256(value.encode("utf-8")).hexdigest()
        return f"<{len(value)} characters, sha256 {digest}>"
    return value


def _sealed_stream(raw, expected, *, work=None):
    _require(type(raw) is bytes, "expected decoded stream bytes")
    if work is not None:
        offset = expected.index(AUDIT_SLOT)
        directory = os.fsencode(work) + b"/p/.raven/audit/run."
        path = re.compile(re.escape(directory) + rb"[a-z0-9_]{8}/RavenAudited\.lean")
        match = path.match(raw, offset)
        _require(match is not None, "audit path differs at sealed slot")
        raw = raw[:offset] + AUDIT_SLOT + raw[match.end():]
    # Check bytes before backslash escaping or summarizing. Neither operation
    # may make a different raw diagnostic equivalent to the sealed one.
    _require(raw == expected, "raw stream differs from seal")
    return _stream_text(raw)


def _identity(entry):
    if entry is None:
        return None
    _require(type(entry) is dict, "invalid decoded file entry")
    if entry.keys() == {"mode", "data"}:
        data = entry["data"]
        _require(type(data) is bytes, "expected decoded file bytes")
        return Entry("file", entry["mode"], len(data), hashlib.sha256(data).hexdigest())
    _require(len(entry) == 1 and entry.keys() <= {"dir", "fifo", "link"},
             "invalid decoded file entry")
    kind, value = next(iter(entry.items()))
    return Entry(kind, value)


def _file_view(entry):
    if entry is None:
        return None
    if "data" not in entry:
        return dict(entry)
    text = entry["data"].decode("utf-8", "backslashreplace")
    encoded = text.encode("utf-8")
    if len(encoded) > LARGE:
        return {"mode": entry["mode"], "length": len(encoded),
                "sha256": hashlib.sha256(encoded).hexdigest()}
    return {"mode": entry["mode"], "text": text}


def _sealed_files(changes, expected):
    inputs = dict(expected.inputs)
    outputs = dict(expected.outputs)
    _require(type(changes) is dict and changes.keys() == outputs.keys(),
             "file change index differs from seal")
    files = {}
    for name, change in changes.items():
        _fields(change, "before after", f"{name}: file change")
        before, after = change["before"], change["after"]
        # The independent plan seals byte identities. Project the verified
        # after side to the reported form only after checking both sides.
        _require(_identity(before) == inputs.get(name) and _identity(after) == outputs[name],
                 f"{name}: file change differs from seal")
        _require(before != after, f"{name}: unchanged entry in delta")
        files[name] = _file_view(after)
    return files


def _compare_row(row, expected):
    _require(type(row) is dict and row.get("case_id") == expected.case_id and
             type(row.get("ordinal")) is int and row["ordinal"] == expected.ordinal and
             row.get("input_digest") == expected.input_digest, "row identity differs from seal")
    exit_code = row.get("exit")
    _require(_exit_code(exit_code) and exit_code == expected.exit_code, "exit differs from seal")
    work = _absolute(row["work"]) if expected.case_id in AUDIT_NEGATIVES else None
    normalized = {
        "exit": exit_code,
        "stdout": _sealed_stream(row["stdout"], expected.stdout),
        "stderr": _sealed_stream(row["stderr"], expected.stderr, work=work),
        "files": _sealed_files(row["raw_files"], expected),
    }
    reported = row["result"]
    _fields(reported, "exit stdout stderr files", "reported result")
    for field, value in normalized.items():
        # JSON equality keeps the types of numbers and booleans distinct.
        _require(_canonical(reported[field]) == _canonical(value), f"reported {field} differs")
    return normalized


def verify_content(readback: Readback, plan: SealedPlan) -> tuple[dict, ...]:
    """Return the 130 normalized results in sealed order or raise ObservationError.

    Results preserve each signed case exit. The coordinator separately owns
    the helper process's final outcome and the exact Readback.document.
    """
    _check_plan(plan)
    _require(type(readback) is Readback and type(readback.document) is bytes and
             readback.document and type(readback.rows) is tuple and
             len(readback.rows) == len(plan.rows), "missing or incomplete observation")
    results = []
    for row, expected in zip(readback.rows, plan.rows, strict=True):
        try:
            results.append(_compare_row(row, expected))
        except (KeyError, TypeError, ValueError, RecursionError) as error:
            raise ObservationError(f"{expected.case_id}: {error}") from error
    return tuple(results)
