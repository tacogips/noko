"""Synthetic typed NRW1 worker for the review target checks.

The worker reads script.json in HOME. It reads the gate from the first request
line and dispatches to the handler of that gate only. There is no default
handler. It logs one effect before it replies. The repair handler decodes the
stored set it was sent and logs the rules. Nothing touches a provider, an
account or a user file.

Script keys, all optional:
  reviews      list indexed by content revision. null passes. A dict with "to"
               and "findings" rejects to that gate. A dict with "raw" sends
               those bytes with "verdict" reject or pass.
  verify_raw   replaces the verification reply payload.
  kill_parent  1 based serial. The child kills its parent after its effect.
  edit_role    role number. The child appends to the tree before the reply.
"""
import json
import os
from pathlib import Path
import shlex
import signal
import struct
import sys

sys.path.insert(0, str(Path(__file__).resolve().parent))
from review_persist_fixture import HEADER  # noqa: E402

GATES = ("design", "implementation")


def rejection(to, *findings):
    """A rejection whose findings are 'RULE LOCATION SEVERITY DEFECT' strings."""
    return {"to": to, "findings": list(findings)}


def decode_rules(blob):
    """Rules and defects of a canonical set, read without production code."""
    count, pos, found = struct.unpack_from("<I", blob)[0], 4, []
    for _ in range(count):
        size = struct.unpack_from("<I", blob, pos)[0]
        item, pos = blob[pos + 4:pos + 4 + size], pos + 4 + size
        at, fields = 0, []
        for index in range(3):
            if index == 2:
                severity, at = item[at], at + 1
            length = struct.unpack_from("<I", item, at)[0]
            fields.append(item[at + 4:at + 4 + length].decode())
            at += 4 + length
        assert at == len(item)
        found.append([fields[0], fields[1], severity, fields[2]])
    assert pos == len(blob)
    return found


def controller():
    home = Path(os.environ["HOME"])
    script = json.loads((home / "script.json").read_text())
    tree = Path((home / "tree").read_text())
    request = sys.stdin.buffer.read()
    fields = list(HEADER.unpack_from(request))
    magic, version, tag, role, verdict, reserved, run, serial, step, wave, item, dev, ino, revision, size = fields
    assert (magic, version, tag, verdict, reserved, wave, item) == (b"NRW", 1, 1, 0, 0, 0, 0) and run > 0
    assert size == len(request) - HEADER.size
    head, _, body = request[HEADER.size:].decode().partition("\n")
    gate = head.removeprefix("noko-target-2 ")
    assert head == "noko-target-2 " + gate and gate in GATES, head

    def run_gate(expected):
        assert gate == expected
        repaired = []
        if role == 2:
            prefix = "noko-findings-2 " + expected + " "
            assert body.startswith(prefix), body
            repaired = decode_rules(bytes.fromhex(body[len(prefix):]))
        else:
            assert body == "seed", body
        with (home / "effects").open("a") as log:
            print(json.dumps([role, serial, step, revision, os.getpid(), run, expected, repaired]), file=log)
            log.flush()
            os.fsync(log.fileno())

    handlers = {"design": lambda: run_gate("design"), "implementation": lambda: run_gate("implementation")}
    handlers[gate]()
    if script.get("kill_parent") == serial:
        os.kill(os.getppid(), signal.SIGKILL)
        return
    if script.get("edit_role") == role:
        with (tree / "work.txt").open("a") as work:
            work.write("edited by role %d\n" % role)

    fields[2] = 2
    fields[4] = (1, 1, 3, 4)[role]
    echo = "noko-target-2 " + gate + "\n"
    payload = echo + ("checked", "approved", "fixed", "accepted")[role]
    if role == 0 and "verify_raw" in script:
        payload = script["verify_raw"]
    reviews = script.get("reviews", [])
    planned = reviews[revision] if revision < len(reviews) else None
    if role == 1 and planned is not None:
        if "raw" in planned:
            fields[4] = 2 if planned.get("verdict", "reject") == "reject" else 1
            payload = planned["raw"]
        else:
            fields[4] = 2
            lines = ["finding %s %s" % (planned["to"], finding) for finding in planned["findings"]]
            payload = echo + "prose that names no route\n" + "\n".join(lines) + "\n"
    if role == 2:
        (tree / "work.txt").write_text("revision %d\n" % (revision + 1))
    data = payload.encode()
    fields[-1] = len(data)
    sys.stdout.buffer.write(HEADER.pack(*fields) + data)
    sys.stdout.buffer.flush()


def use_typed_driver(case):
    case.driver.write_text("#!/bin/sh\nexec " + shlex.join(
        [sys.executable, "-IB", str(Path(__file__).resolve()), "--fixture"]) + "\n")
    case.driver.chmod(0o700)


def with_target(argv, target):
    """Insert the selection after the contract path and before --resume."""
    if target is None:
        return argv
    at = argv.index("--verifier-contract") + 2
    return argv[:at] + ["--review-target", target] + argv[at:]


if __name__ == "__main__" and sys.argv[1:] == ["--fixture"]:
    controller()
