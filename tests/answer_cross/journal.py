"""Independent decoder and history oracle for the durable question journal.

Nothing here calls the code under test. The layout is read from committed bytes.
The oracle judges decoded records plus the fake's own launch log.
"""
import hashlib
import json
from collections import namedtuple

HEADER_BYTES, FRAME_BYTES, SEAL_BYTES, BODY_BYTES = 144, 1088, 80, 1042
OPS = {0: "reserve", 1: "dispatch", 2: "progress", 3: "complete", 4: "stop", 5: "poll",
       6: "recover", 7: "park", 8: "answer_true", 9: "answer_false"}
CAUSE_NONE, CAUSE_SUCCEEDED, CAUSE_AMBIGUOUS = 0, 1, 7
SUCCESS, UNCERTAIN = 1, 4

Key = namedtuple("Key", "raw serial step wave item attempt")


class Bad(Exception):
    pass


def le(data):
    return int.from_bytes(data, "little")


def need(cond, what):
    if not cond:
        raise Bad(what)


def ticket(key):
    """Identity and ticket bytes, without the attempt."""
    return key.raw[:96]


def read_key(data):
    return Key(bytes(data), le(data[80:84]), le(data[84:88]), le(data[88:92]), le(data[92:96]), le(data[96:104]))


def read_ref(data):
    return le(data[:4]), bytes(data[4:36])


def ref_of(text):
    raw = text.encode()
    return len(raw), hashlib.sha256(raw).digest()


def read_receipt(data):
    return {"ticket": bytes(data[:24]), "attempt": le(data[24:32]), "revision": le(data[32:40]),
            "disposition": data[40], "output": read_ref(data[41:77]), "failure": data[77]}


def read_body(body):
    need(len(body) == BODY_BYTES, "body size")
    need(body[96] in OPS, "unknown operation")
    issued_count, closed_count = le(body[411:415]), le(body[571:575])
    need(issued_count <= 2 and closed_count <= 2, "slot count")
    terminal = body[597:1042]
    return {
        "identity": bytes(body[:72]),
        "expected": le(body[72:80]),
        "revision": le(body[80:88]),
        "op": OPS[body[96]],
        "key": read_key(body[97:201]),
        "outcome": body[201],
        "reason": body[202],
        "issued": [read_key(body[203 + 104 * i:307 + 104 * i]) for i in range(issued_count)],
        "closed": [read_receipt(body[415 + 78 * i:493 + 78 * i]) for i in range(closed_count)],
        "cause": terminal[80],
        "sink": read_ref(terminal[197:233]),
        "uncertain": le(terminal[441:445]),
    }


def decode(data):
    """Every record of one complete sealed image. Partial images are refused."""
    size = len(data) - HEADER_BYTES - SEAL_BYTES
    need(size >= 0 and size % FRAME_BYTES == 0, "partial journal")
    need(data[:8] == b"NOKORUN1", "header magic")
    previous = hashlib.sha256(data[:112]).digest()
    need(previous == data[112:144], "header digest")
    records = []
    for i in range(size // FRAME_BYTES):
        frame = data[HEADER_BYTES + i * FRAME_BYTES:HEADER_BYTES + (i + 1) * FRAME_BYTES]
        need(frame[:8] == b"NOKOREC1" and le(frame[8:10]) == 1 and le(frame[10:12]) == BODY_BYTES
             and le(frame[12:14]) == 0, "frame envelope")
        previous = hashlib.sha256(previous + frame[:1056]).digest()
        need(previous == frame[1056:], "frame chain")
        record = read_body(frame[14:1056])
        need(record["expected"] == i + 1 and record["revision"] == i + 2, "revision sequence")
        records.append(record)
    seal = data[-SEAL_BYTES:]
    need(seal[:8] == b"NOKOEND1" and le(seal[8:16]) == len(records) + 1 and seal[16:48] == previous
         and hashlib.sha256(seal[:48]).digest() == seal[48:], "seal")
    return records


def joined(answer):
    return json.dumps(["left-out", f"{answer}-out"], separators=(",", ":"))


def judge(records, prompts, answer, outcome, ops=None):
    """Every violated invariant of one history of the questioned ticket.

    outcome is "succeeded", "ambiguous", "parked" or "answered". ops, when
    given, is the exact committed operation sequence of the path.
    """
    errors = []

    def want(cond, what):
        if not cond:
            errors.append(what)

    names = [r["op"] for r in records]
    if ops is not None:
        want(names == ops, f"operations {names} != {ops}")
    parks = [r for r in records if r["op"] == "park"]
    if len(parks) != 1:
        return errors + [f"{len(parks)} park records"]
    park = parks[0]["key"]
    want(park.item == 1 and park.wave > 0, "park is not the questioned item")
    questioned = ticket(park)
    live, successes, high = {}, {}, 0
    consumes = claims = completions = joins = 0
    pending = False
    for r in records:
        op, key = r["op"], r["key"]
        want(r["outcome"] == (SUCCESS if op == "complete" else 0) and r["reason"] == 0, f"{op}: outcome or reason")
        for k in r["issued"]:
            want(k.attempt == high + 1, f"{op}: attempt {k.attempt} after {high}")
            high = max(high, k.attempt)
            if op == "recover":
                want(not (pending and ticket(k) == questioned), "a pending question rotated its attempt")
                want(ticket(k) in live, "recover issued an unknown ticket")
            else:
                want(ticket(k) not in live and ticket(k) not in successes, f"{op}: ticket issued twice")
            live[ticket(k)] = k
        if op in ("dispatch", "complete", "park", "answer_true", "answer_false"):
            want(live.get(ticket(key)) == key, f"{op}: key is not the live key")
        if op == "park":
            pending = True
        if op.startswith("answer_"):
            consumes += 1
            want(pending, "answer without a pending question")
            want(op == f"answer_{answer}", f"committed {op}, expected {answer}")
            want(key == park and not r["issued"] and not r["closed"], "answer identity or effects")
            pending = False
        if op == "dispatch" and ticket(key) == questioned:
            claims += 1
            want(consumes == 1, "dispatch before the answer")
        for c in r["closed"]:
            t = questioned[:72] + c["ticket"]
            want(t not in successes, "ticket closed twice")
            if c["disposition"] == SUCCESS:
                successes[t] = c
                if t == questioned:
                    completions += 1
                    want(claims == 1 and c["output"] == ref_of(f"{answer}-out"), "questioned receipt")
                elif c["ticket"] != park.raw[72:96] and len(successes) == 2:
                    want(c["output"] == ref_of("left-out"), "sibling receipt output")
            live.pop(t, None)
        if r["cause"] == CAUSE_SUCCEEDED:
            joins += 1
            want(r["sink"] == ref_of(joined(answer)), "ordered join bytes")
    want(0 <= joins <= completions <= claims <= consumes <= 1,
         f"counts joins={joins} completions={completions} claims={claims} consumes={consumes}")
    starts = prompts.count(answer) if answer else 0
    want(starts <= claims, f"{starts} starts for {claims} claims")
    want(prompts.count("left") == 1 and "right" not in prompts, f"sibling launches {prompts}")
    want(len(prompts) == 1 + starts, f"unexpected launches {prompts}")
    cause = records[-1]["cause"]
    if outcome == "succeeded":
        want((consumes, claims, completions, joins, starts) == (1, 1, 1, 1, 1), "a clean answer did not finish once")
        want(cause == CAUSE_SUCCEEDED, "not succeeded")
        want(len(successes) == 4, f"{len(successes)} successful receipts")
    elif outcome == "ambiguous":
        want((consumes, claims, completions, joins) == (1, 1, 0, 0), "ambiguous counts")
        want(cause == CAUSE_AMBIGUOUS and records[-1]["uncertain"] == 1, "not ambiguous")
        want([c["disposition"] for c in records[-1]["closed"]] == [UNCERTAIN], "uncertain receipt")
    elif outcome == "parked":
        want((consumes, claims, completions, joins, starts) == (0, 0, 0, 0, 0), "parked counts")
        want(pending and cause == CAUSE_NONE, "not parked")
    elif outcome == "answered":
        want((consumes, claims, completions, joins, starts) == (1, 0, 0, 0, 0), "answered counts")
        want(not pending and cause == CAUSE_NONE, "not answered")
    else:
        errors.append(f"unknown outcome {outcome}")
    return errors


def bad_histories(records, prompts, answer):
    """Corrupted copies of one good history. The oracle must reject each one."""
    other = "false" if answer == "true" else "true"
    at = next(i for i, r in enumerate(records) if r["op"].startswith("answer_"))
    ans = records[at]
    claim = records[at + 1]
    end = records[-1]

    def swap(i, **changes):
        out = list(records)
        out[i] = dict(out[i], **changes)
        return out

    fresh = claim["key"]
    fresh = read_key(fresh.raw[:96] + (fresh.attempt + 1).to_bytes(8, "little"))
    reversed_join = json.dumps([f"{answer}-out", "left-out"], separators=(",", ":"))
    lost = json.dumps([f"{answer}-out"], separators=(",", ":"))
    return {
        "double-consume": (records[:at + 1] + [ans] + records[at + 1:], prompts),
        "reject-all": (records[:at], prompts[:1]),
        "fresh-attempt": (swap(at + 1, key=fresh), prompts),
        "swapped-boolean": (swap(at, op=f"answer_{other}"), prompts),
        "lost-sibling": (swap(len(records) - 1, sink=ref_of(lost)), prompts),
        "reversed-join": (swap(len(records) - 1, sink=ref_of(reversed_join)), prompts),
        "ambiguous-redispatch": (records[:at + 2] + [claim] + records[at + 2:-1] + [end], prompts + [answer]),
    }
