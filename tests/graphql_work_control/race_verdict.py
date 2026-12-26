"""Verdict of the replies to work control writes.

A confirmation is one completely framed HTTP 200 reply of one Content-Length
and no transfer coding, whose body is strict
UTF-8 JSON with unique keys, no errors and the six string fields of the
confirmed handover, in the order of the selection and with the expected values.
Of two competing writes exactly one is confirmed and the other is the
documented refusal: a completely framed HTTP 200 reply with null data and the
one RESOLVER error. A missing, truncated or unreadable reply is neither, so it
never counts as the losing write."""
import json
import re

import refusal

FIELDS = ("storeVersion", "revision", "generation", "attempt", "phase", "entry")


def parse(response):
    """(status, body) of one HTTP reply, read leniently for the probes of
    requests that must not be answered with data. status is None without a
    status line."""
    head, _, body = (response or b"").partition(b"\r\n\r\n")
    m = re.match(rb"HTTP/1\.[01] (\d{3}) ", head)
    return (int(m.group(1)) if m else None), body.decode("utf-8", "replace")


def framed(response):
    """((status, body text), None) of one complete reply, or (None, why)."""
    if not response:
        return None, "no reply"
    head, terminator, body = response.partition(b"\r\n\r\n")
    if not terminator:
        return None, "no header terminator"
    lines = head.split(b"\r\n")
    status = re.fullmatch(rb"HTTP/1\.[01] (\d{3}) [ -~]*", lines[0])
    if not status:
        return None, "no status line"
    lengths = []
    for line in lines[1:]:
        name, colon, value = line.partition(b":")
        if not colon:
            return None, "a header without a colon"
        # A fixed length reply has no transfer coding: the two framings conflict.
        if name.strip().lower() == b"transfer-encoding":
            return None, "a Transfer-Encoding header"
        if name.lower() == b"content-length":
            lengths.append(value.strip())
    if len(lengths) != 1 or not re.fullmatch(rb"[0-9]{1,9}", lengths[0]):
        return None, "not exactly one decimal Content-Length"
    if int(lengths[0]) != len(body):
        return None, f"Content-Length {int(lengths[0])} but {len(body)} body bytes"
    try:
        text = body.decode("utf-8")
    except UnicodeDecodeError:
        return None, "the body is not UTF-8"
    return (int(status.group(1)), text), None


def _unique(pairs):
    keys = [key for key, _ in pairs]
    if len(keys) != len(set(keys)):
        raise ValueError("duplicate key")
    return dict(pairs)


def expected(version, revision, generation, attempt, phase, entry):
    """The confirmation fields, in order. version and revision are those after
    the write."""
    return dict(zip(FIELDS, map(str, (version, revision, generation, attempt, phase, entry))))


def confirmation(response, want):
    """None if the reply confirms exactly `want`, else what is wrong."""
    parts, why = framed(response)
    if why is not None:
        return why
    return _confirms(*parts, want)


def _confirms(status, body, want):
    """confirmation() of an already framed reply."""
    if status != 200:
        return f"HTTP {status}"
    try:
        reply = json.loads(body, object_pairs_hook=_unique)
    except ValueError:
        return "not one JSON object with unique keys"
    if not isinstance(reply, dict) or set(reply) != {"data"}:
        return "not data alone"
    data = reply["data"]
    if not isinstance(data, dict) or set(data) != {"workHandover"}:
        return "no confirmation"
    entry = data["workHandover"]
    if not isinstance(entry, dict) or tuple(entry) != FIELDS:
        return "wrong or reordered fields"
    wrong = [name for name in FIELDS if not isinstance(entry[name], str) or entry[name] != want[name]]
    return f"wrong fields {wrong}" if wrong else None


def _lost(status, body):
    """None if the framed reply is the refusal of the losing write of a race,
    stale or busy, else what is wrong with it."""
    if status != 200:
        return f"HTTP {status}"
    refused = refusal.problem(body)
    if refused is not None:
        return refused
    reply = json.loads(body)
    if "data" not in reply:
        return "no null data"
    code = reply["errors"][0]["extensions"]["code"]
    return None if code == "RESOLVER" else f"{code}, not RESOLVER"


def judge(replies, wants):
    """(winner index, None), or (None, what is wrong). wants[i] is what writer i
    is confirmed with if it wins."""
    if len(replies) != 2 or len(wants) != 2:
        return None, f"expected two writers, got {len(replies)}"
    winners = []
    for index, (response, want) in enumerate(zip(replies, wants)):
        parts, why = framed(response)
        if why is not None:
            return None, f"writer {index}: {why}: {(response or b'')[:120]!r}"
        won = _confirms(*parts, want)
        if won is None:
            winners.append(index)
            continue
        refused = _lost(*parts)
        if refused is not None:
            return None, f"writer {index} is neither the winner ({won}) nor a refusal ({refused}): {parts[1][:200]!r}"
    if len(winners) != 1:
        return None, f"expected one winner of two writers, got {winners}"
    return winners[0], None
