"""Journeys that read a durable run store through `session` commands."""
import fcntl
import json
import os
import signal
import subprocess
import time

import durable
from cli_cases import FANOUT, compact
from durable import require, sha
from harness import snapshot

STATUS_DENIED = "noko session: error: confirmed receipt unavailable\n"
EVENTS_DENIED = "noko session: error: confirmed events unavailable\n"
RESULT_DENIED = "noko session: error: result unavailable\n"
USAGE = "noko session: error: usage\n"


class Run:
    """One durable run of the unchanged fanout fixture."""

    def __init__(self, journey, name, run_id):
        self.store = journey.private_dir(name)
        self.plan = journey.fixture(f"{name}.json", FANOUT.read_bytes())
        self.rid = str(run_id)
        self.host = self.store / f"h-{run_id:016x}"
        self.journal = self.store / f"{run_id:016x}" / "journal"
        self.receipt = self.host / "receipt"
        self.binding = self.host / "binding"
        self.pin = self.host / "instance"

    def seed_args(self):
        return ["workflow", "run", "--store", self.store, "--run-id", self.rid, self.plan]


def seeded(journey, name="store", run_id=7):
    run = Run(journey, name, run_id)
    code, _, err = journey.cli(run.seed_args())
    require(code == 0 and err == "", f"durable fanout failed: {code} {err!r}")
    return run


def expected_policy(binding, journal, fixture):
    """Ordinary typed runs commit NOKOPLN1 over the legacy base digest."""
    durable.check_binding(binding, journal, durable.PLAN_MAGIC)
    revision = sha(fixture)
    boot, start = durable.boot_and_start(binding)
    base = durable.base_policy(durable.grant_fingerprint(), boot, start)
    return durable.plan_policy(revision, durable.instance_of(revision), base), base


def session_line(rid, revision, definition, policy, digest, terminal):
    return compact({"session": {"sessionId": rid, "revision": str(revision), "definition": definition.hex(),
                                "policy": policy.hex(), "digest": digest.hex(), "terminal": terminal}}) + "\n"


def parsed_read(journey, name, run, code, expected):
    """A successful JSON status read compared by value, with the store unchanged."""
    before = snapshot(run.store)
    actual = journey.cli(["session", "status", run.rid, "--store", run.store, "--output", "json"])
    journey.act(name, dict(code=code, reply=json.loads(expected), stderr="", storeUnchanged=True),
                dict(code=actual[0], reply=json.loads(actual[1]) if actual[1] else None, stderr=actual[2],
                     storeUnchanged=snapshot(run.store) == before))


def denied(journey, name, run, code=1, err=STATUS_DENIED, args=None):
    journey.read(name, run.store, ["session", "status", *(args or [run.rid, "--store", run.store])], code, err=err)


def wait_stopped(process):
    deadline = time.monotonic() + 30
    while time.monotonic() < deadline:
        pid, status = os.waitpid(process.pid, os.WUNTRACED | os.WNOHANG)
        if pid:
            if os.WIFSTOPPED(status) and os.WSTOPSIG(status) == signal.SIGSTOP:
                return
            process.returncode = os.waitstatus_to_exitcode(status)
            raise AssertionError(f"driver did not pause: {status}")
        time.sleep(0.01)
    raise AssertionError("driver did not stop in time")


def live_checks(journey):
    run = Run(journey, "live", 9)
    fixture = run.plan.read_bytes()
    process = subprocess.Popen(
        [str(journey.driver), "run", "--store", str(run.store), "--run-id", run.rid, str(run.plan)],
        cwd=journey.work, env=dict(journey.env, RH_PAUSE_POINT="after_create"),
        stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        wait_stopped(process)
        journal, binding = run.journal.read_bytes(), run.binding.read_bytes()
        receipt, pin = run.receipt.read_bytes(), run.pin.read_bytes()
        revision, digest = durable.seal_of(journal)
        require(revision == 1 and len(journal) == durable.HEADER + durable.SEAL, "expected a revision-one fixture")
        require(digest == binding[120:152], "revision-one digest is the header digest")
        definition = sha(fixture)
        require(pin == durable.instance_of(definition), "instance pin")
        policy, base = expected_policy(binding, journal, fixture)
        require(base != policy, "base-only policy must not describe a typed run")
        original = session_line(run.rid, 1, definition, policy, digest, None)
        parsed_read(journey, "live head", run, 0, original)

        changed = bytearray(journal[:durable.HEADER])
        changed[84:88] = (255).to_bytes(4, "little")
        changed[112:144] = sha(bytes(changed[:112]))
        seal = b"NOKOEND1" + (1).to_bytes(8, "little") + bytes(changed[112:144])
        run.journal.write_bytes(bytes(changed) + seal + sha(seal))
        run.receipt.write_bytes(durable.receipt_with(receipt, chain=bytes(changed[112:144])))
        denied(journey, "valid nonidentity header mismatch", run)

        # A second real definition that differs only in source whitespace.
        other = sha(fixture + b"\n")
        instance = durable.instance_of(other)
        boot, start = durable.boot_and_start(binding)
        other_policy = durable.plan_policy(other, instance,
                                           durable.base_policy(durable.grant_fingerprint(), boot, start))
        alternate = durable.rebound(binding, other, other_policy)
        other_digest = alternate[120:152]
        run.binding.write_bytes(alternate)
        run.pin.write_bytes(instance)
        run.journal.write_bytes(durable.revision_one_journal(alternate))
        run.receipt.write_bytes(durable.receipt_with(receipt, binding=alternate, chain=other_digest))
        parsed_read(journey, "valid alternate binding accepted", run, 0,
                    session_line(run.rid, 1, other, other_policy, other_digest, None))
        # Only the committed journal header differs from here.
        run.journal.write_bytes(journal)
        run.receipt.write_bytes(durable.receipt_with(receipt, binding=alternate, chain=digest))
        denied(journey, "alternate binding against committed header", run)

        run.pin.write_bytes(pin)
        # Binding, journal, seal and receipt agree, so only the policy is wrong.
        wrong = durable.rebound(binding, definition, bytes([policy[0] ^ 1]) + policy[1:])
        run.binding.write_bytes(wrong)
        run.journal.write_bytes(durable.revision_one_journal(wrong))
        run.receipt.write_bytes(durable.receipt_with(receipt, binding=wrong, chain=wrong[120:152]))
        denied(journey, "stale policy on committed header", run)

        run.binding.write_bytes(binding)
        run.journal.write_bytes(journal)
        run.receipt.write_bytes(receipt)
        parsed_read(journey, "original live head restored", run, 0, original)
        process.send_signal(signal.SIGCONT)
        out, err = process.communicate(timeout=30)
        journey.note(f"driver exit {process.returncode}: {out!r} {err!r}")
        journey.act("live driver completes", dict(code=0, cause="succeeded", stderr=""),
                    dict(code=process.returncode, cause=json.loads(out)["terminal"]["cause"], stderr=err.decode()))
        run.receipt.write_bytes(receipt)
        denied(journey, "stale receipt", run)
    finally:
        if process.returncode is None:
            process.kill()
            process.communicate(timeout=15)


def session_status(journey):
    live_checks(journey)
    run = Run(journey, "store", 7)
    fixture = run.plan.read_bytes()
    code, out, err = journey.cli(run.seed_args())
    journal, binding, saved = run.journal.read_bytes(), run.binding.read_bytes(), run.receipt.read_bytes()
    revision, digest = durable.seal_of(journal)
    definition = sha(fixture)
    view = json.loads(out)
    journey.act("seed", dict(code=0, head=[str(revision), digest.hex(), definition.hex()], stderr=""),
                dict(code=code, head=[view["revision"], view["digest"], view["definition"]], stderr=err))
    require(run.pin.read_bytes() == durable.instance_of(definition), "instance pin")
    policy, base = expected_policy(binding, journal, fixture)
    require(base != policy, "base-only policy must not describe a typed run")

    plan = json.loads(fixture)
    items = plan["transitions"][0]["target"]["fanoutDecl"]["items"]
    sink = json.dumps(items, separators=(",", ":"), ensure_ascii=False).encode()
    final = str(len(items) + 2)  # start, fanout items, end
    end = str(next(i for i, step in enumerate(plan["steps"]) if step["id"] == "end"))
    terminal = {"cause": "succeeded", "decisive": [final, end, "0", "0", final],
                "sink": {"size": str(len(sink)), "hash": sha(sink).hex()}, "uncertain": []}
    matching = session_line(run.rid, revision, definition, policy, digest, terminal)
    parsed_read(journey, "matching head", run, 0, matching)
    denied(journey, "unknown session", run, args=["8", "--store", run.store])

    before = snapshot(run.store)
    text = journey.cli(["session", "status", run.rid, "--store", run.store])
    head = (f"sessionId: {run.rid}\nrevision: {revision}\ndefinition: {definition.hex()}\n"
            f"policy: {policy.hex()}\ndigest: {digest.hex()}\nterminal: ")
    journey.act("text", dict(code=0, head=head, stderr="", storeUnchanged=True),
                dict(code=text[0], head=text[1][:len(head)], stderr=text[2],
                     storeUnchanged=snapshot(run.store) == before))

    run.plan.unlink()
    (run.host / "source").unlink()
    parsed_read(journey, "missing sources", run, 0, matching)
    with (run.store / "owner.lock").open("r+b") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        parsed_read(journey, "locked owner", run, 0, matching)
        busy = journey.cli(["workflow", "status", "--store", run.store, "--run-id", run.rid])
        journey.act("workflow busy", dict(code=1, stdout="", busy=True),
                    dict(code=busy[0], stdout=busy[1], busy="busy" in busy[2].lower()))
    denied(journey, "bad usage", run, 2, USAGE, [run.rid, "--store"])

    run.receipt.unlink()
    denied(journey, "missing receipt", run)
    run.receipt.write_bytes(saved)
    run.receipt.chmod(0o600)
    run.receipt.write_bytes(saved[:-1] + bytes([saved[-1] ^ 1]))
    denied(journey, "malformed receipt", run)
    wrong = bytearray(saved)
    wrong[248] ^= 1
    run.receipt.write_bytes(durable.reseal(wrong))
    denied(journey, "valid receipt with wrong head", run)
    run.receipt.write_bytes(saved)
    run.journal.rename(run.journal.with_name("journal.saved"))
    denied(journey, "missing journal", run)
    run.journal.with_name("journal.saved").rename(run.journal)

    run.binding.write_bytes(binding[:-1] + bytes([binding[-1] ^ 1]))
    denied(journey, "binding mismatch", run)
    # Canonical envelope with a policy that no formula produces.
    stale = durable.rebound(binding, definition, bytes([policy[0] ^ 1]) + policy[1:])
    run.binding.write_bytes(stale)
    run.receipt.write_bytes(durable.terminal_receipt_with(saved, stale))
    denied(journey, "stale policy", run)

    other = sha(fixture + b"\n")
    instance = durable.instance_of(other)
    boot, start = durable.boot_and_start(binding)
    alternate = durable.rebound(binding, other, durable.plan_policy(
        other, instance, durable.base_policy(durable.grant_fingerprint(), boot, start)))
    run.binding.write_bytes(alternate)
    run.pin.write_bytes(instance)
    run.receipt.write_bytes(durable.terminal_receipt_with(saved, alternate))
    denied(journey, "valid alternate binding header", run)
    run.binding.write_bytes(binding)
    run.pin.write_bytes(durable.instance_of(definition))
    run.receipt.write_bytes(saved)

    run.journal.write_bytes(journal[:20] + bytes([journal[20] ^ 1]) + journal[21:])
    denied(journey, "header mismatch", run)
    run.journal.write_bytes(journal[:144] + bytes([journal[144] ^ 1]) + journal[145:])
    denied(journey, "chain corruption", run)
    run.journal.write_bytes(journal)


def page(rows, head, rid, after, limit):
    base = max(1, after)
    chosen = rows[base - 1:base - 1 + limit]
    return {"sessionId": rid, "headRevision": str(head),
            "nextAfter": chosen[-1]["revision"] if chosen else str(after),
            "hasMore": base + len(chosen) < head, "events": chosen}


def session_logs(journey):
    run = seeded(journey)
    rows, head = durable.event_rows(run.journal)
    require(head >= 5, "journal is too short to page")
    args = ["session", "events", run.rid, "--store", run.store]

    def line(after, limit):
        return compact(page(rows, head, run.rid, after, limit)) + "\n"

    journey.read("default page", run.store, args, 0, line(0, 32))
    journey.read("multirow page", run.store, [*args, "--after", "2", "--limit", "2"], 0, line(2, 2))
    before = snapshot(run.store)
    seen, cursor, codes = [], 0, set()
    for _ in range(head + 2):
        code, out, err = journey.cli([*args, "--after", cursor, "--limit", "1"])
        codes.add((code, err))
        current = json.loads(out)
        seen += current["events"]
        if not current["hasMore"]:
            break
        cursor = int(current["nextAfter"])
    journey.act("limit one walk", dict(code=0, events=rows, more=False, stderr="", storeUnchanged=True),
                dict(code=max(c for c, _ in codes), events=seen, more=current["hasMore"],
                     stderr="".join(e for _, e in codes), storeUnchanged=snapshot(run.store) == before))
    journey.read("empty head page", run.store, [*args, "--after", head], 0, line(head, 32))
    for name, tail in (("reject limit zero", ["--limit", "0"]), ("reject limit 65", ["--limit", "65"]),
                       ("reject after 4097", ["--after", "4097"])):
        journey.read(name, run.store, [*args, *tail], 2, err=USAGE)
    journey.read("absent run", run.store, ["session", "events", "8", "--store", run.store], 1, err=EVENTS_DENIED)
    image = run.journal.read_bytes()
    run.journal.write_bytes(image[:184] + bytes([image[184] ^ 1]) + image[185:])
    journey.read("corrupt journal", run.store, args, 1, err=EVENTS_DENIED)


def session_export(journey):
    run = seeded(journey)
    args = ["session", "result", run.rid, "--store", run.store]
    journey.read("export root result", run.store, args, 0, '["left","right"]')
    journey.read("missing run", run.store, ["session", "result", "8", "--store", run.store], 1, err=RESULT_DENIED)
    # A canonical receipt that claims another result hash.
    damaged = bytearray(run.receipt.read_bytes())
    require(bytes(damaged[489:521]) == sha(b'["left","right"]'), "sink hash offset")
    damaged[489] ^= 1
    run.receipt.write_bytes(durable.reseal(damaged))
    journey.read("damaged result evidence", run.store, args, 1, err=RESULT_DENIED)
    journey.read("bad arguments", run.store, ["session", "result", run.rid], 2, err=USAGE)
