"""Shared synthetic NRW1 controller and helpers for the durable review checks.

The controller is a private offline child. It reads its script from a JSON file
named script.json in HOME, which is the control directory outside the scoped
tree and the work directory. It writes one effect line per launch before it
replies. Nothing here touches a provider, an account or a user file.

Script keys, all optional:
  reviews       list indexed by content revision. A string is a rejection whose
                reply payload is that text. null passes. Past the end passes.
  kill_parent   1 based serial. The child kills its parent with SIGKILL after
                logging its effect and exits without a reply.
  edit_role     role number. The child appends to the scoped tree before reply.
  sleep_role    role number. The child sleeps long, for timeout and cancel.
  chmod_role    role number. The child loosens the work directory mode.
  extra_role    role number. The child appends one byte to its reply.
  fail_role     role number. The child exits 1 after a full reply.
  ticket_role   role number. The child answers with a wrong serial.
"""
import json
import os
from pathlib import Path
import shlex
import signal
import struct
import sys
import time

HEADER = struct.Struct("<3sBBBBBQIIIIQQQI")
ROLES = ("verify", "review", "repair", "accept")
IDS = ("check", "judge", "edit", "finish")
CONTRACT = "noko-review-contract-1\ncmd 1:61\n"


def controller():
    home = Path(os.environ["HOME"])
    script = json.loads((home / "script.json").read_text())
    tree = Path((home / "tree").read_text())
    request = sys.stdin.buffer.read()
    assert len(request) >= HEADER.size
    fields = list(HEADER.unpack_from(request))
    magic, version, tag, role, verdict, reserved, run, serial, step, wave, item, dev, ino, revision, size = fields
    assert (magic, version, tag, verdict, reserved, wave, item) == (b"NRW", 1, 1, 0, 0, 0, 0) and run > 0
    st = Path.cwd().stat()
    assert (dev, ino) == (st.st_dev, st.st_ino)
    assert size == len(request) - HEADER.size
    with (home / "effects").open("a") as log:
        print(json.dumps([role, serial, step, revision, os.getpid(), run]), file=log)
        log.flush()
        os.fsync(log.fileno())
    if script.get("kill_parent") == serial:
        os.kill(os.getppid(), signal.SIGKILL)
        return
    if script.get("sleep_role") == role:
        time.sleep(60)
    if script.get("chmod_role") == role:
        os.chmod(".", 0o755)
    if script.get("edit_role") == role:
        with (tree / "work.txt").open("a") as work:
            work.write("edited by role %d\n" % role)
    reviews = script.get("reviews", [])
    finding = reviews[revision] if revision < len(reviews) else None
    fields[2] = 2
    fields[4] = [1, 2 if finding is not None else 1, 3, 4][role]
    payload = [b"checked", (finding or "declined").encode(), b"fixed", b"accepted"][role]
    if role == 2:
        with (tree / "work.txt").open("w") as work:
            work.write("revision %d\n" % (revision + 1))
    if script.get("ticket_role") == role:
        fields[7] += 1
    fields[-1] = len(payload)
    reply = HEADER.pack(*fields) + payload
    if script.get("extra_role") == role:
        reply += b"!"
    sys.stdout.buffer.write(reply)
    sys.stdout.buffer.flush()
    if script.get("fail_role") == role:
        sys.exit(1)


def plan(limit):
    def edge(a, b, **cond):
        return {"fromStepId": a, "target": {"kind": "local", "toStepId": b, **cond}}

    return {
        "format": "noko-plan-1", "id": "gate", "entryStepId": "seed", "maxIssues": limit,
        "nodes": [{"id": "origin", "kind": "literal", "text": "seed"}]
                 + [{"id": "n" + n, "kind": "agent"} for n in IDS],
        "steps": [{"id": "seed", "nodeId": "origin"}]
                 + [{"id": n, "nodeId": "n" + n, "input": {"kind": "prefix", "value": n + ":"}} for n in IDS],
        "transitions": [edge("seed", "check"), edge("check", "judge"),
                        edge("judge", "finish", equals="approved"),
                        edge("judge", "edit", otherwise=True), edge("edit", "check")],
    }


class Case:
    """One private case directory with a store, a tree, a work directory and a driver."""

    def __init__(self, root, name, script=None, limit=60):
        self.dir = Path(os.path.realpath(root)) / name
        self.dir.mkdir(mode=0o700)
        self.store, self.work, self.home = self.dir / "store", self.dir / "work", self.dir / "control"
        self.tree, self.plan_file, self.contract = self.dir / "tree", self.dir / "plan.json", self.dir / "contract"
        for path in (self.store, self.work):
            path.mkdir(mode=0o700)
        self.home.mkdir()
        self.tree.mkdir()
        (self.tree / "work.txt").write_text("revision 0\n")
        (self.home / "tree").write_text(str(self.tree))
        self.verifier = self.home / "verifier"
        self.verifier.write_text("pass\n")
        self.effects = self.home / "effects"
        self.effects.write_text("")
        self.contract.write_text(CONTRACT)
        self.plan_file.write_text(json.dumps(plan(limit)))
        self.driver = self.dir / "driver"
        self.driver.write_text("#!/bin/sh\nexec " + shlex.join(
            [sys.executable, "-IB", str(Path(__file__).resolve()), "--fixture"]) + "\n")
        self.driver.chmod(0o700)
        self.script(script or {})

    def script(self, value):
        (self.home / "script.json").write_text(json.dumps(value))

    def suffix(self):
        roles = [x for role, step in zip(ROLES, IDS, strict=True) for x in ("--" + role, step)]
        return roles + ["--authorize-launch", "--review-driver", str(self.driver),
                        "--workdir", str(self.work), "--home", str(self.home)]

    def argv(self, binary, run_id, *, resume=False, steps=60, deadline=20000, contract=None):
        argv = [str(binary), "workflow", "review-run", "--store", str(self.store), "--run-id", str(run_id),
                "--verifier-contract", str(contract or self.contract)]
        if resume:
            return argv + ["--resume"] + self.suffix() + [str(self.plan_file)]
        return argv + self.suffix() + ["--max-steps", str(steps), "--deadline-ms", str(deadline), str(self.plan_file)]

    def effect_lines(self):
        return [json.loads(line) for line in self.effects.read_text().splitlines()]

    def roles(self):
        return [e[0] for e in self.effect_lines()]


def gone(pids):
    """Every recorded child is reaped or reparented and gone within two seconds."""
    end = time.monotonic() + 2
    for pid in pids:
        while True:
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                break
            assert time.monotonic() < end, ("child still alive", pid)
            time.sleep(0.02)


if __name__ == "__main__" and sys.argv[1:] == ["--fixture"]:
    controller()
