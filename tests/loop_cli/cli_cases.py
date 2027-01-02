#!/usr/bin/env python3
"""Real noko executables over synthetic private review stores.

Usage: cli_cases.py PRODUCER NOKO...

Stores come from the shared loop view producer. Expected rows are written from
the scripted closures of its scenarios, not from program output. HOME and TMPDIR
of every child point into a private directory below TMPDIR of this process.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
PRODUCER = sys.argv[1]
BINARIES = sys.argv[2:]
FIXTURE = (ROOT / "tests/graphql_loop_views/fixture/fixture.odin").read_text()
PLAN = re.search(r"PLAN :: `([^`]*)`", FIXTURE).group(1).encode()
DEF = hashlib.sha256(PLAN).hexdigest()
OTHER = hashlib.sha256(PLAN.replace(b"SYNTHETIC", b"XYNTHETIC", 1)).hexdigest()

# (step, execution) of every closed role, then (decision, step, execution).
CLEAN = ([(1, 1), (2, 2), (4, 3)], [("passed", 2, 2), ("accepted", 4, 3)], "succeeded")
REPAIRED = ([(1, 1), (2, 2), (3, 3), (1, 4), (2, 5), (4, 6)],
            [("rejected", 2, 2), ("passed", 2, 5), ("accepted", 4, 6)], "succeeded")
REPEAT = ([(1, 1), (2, 2), (3, 3), (1, 4), (2, 5)], [("rejected", 2, 2), ("rejected", 2, 5)], "failed")
PASSED_ONLY = ([(1, 1), (2, 2)], [("passed", 2, 2)], "incomplete")
EMPTY = ([], [], "incomplete")

checks = 0


def check(condition, what):
    global checks
    checks += 1
    if not condition:
        raise SystemExit(f"FAIL {what}")


def compact(value):
    return (json.dumps(value, sort_keys=True, separators=(",", ":")) + "\n").encode()


def rows(shape):
    return [{"stepId": step, "executionId": str(serial), "status": "success"} for step, serial in shape[0]]


def gates(shape, keep=None):
    return [{"decision": d, "stepId": step, "executionId": str(serial)}
            for d, step, serial in shape[1] if keep is None or step == keep]


class Run:
    def __init__(self, run_id, shape, revision, definition):
        self.id, self.shape, self.revision, self.definition = run_id, shape, revision, definition

    def grant(self):
        return f"{self.id}:{self.revision}:{self.definition}"

    def snapshot(self):
        return {"sessionId": str(self.id), "revision": str(self.revision), "workflowId": self.definition,
                "status": self.shape[2], "executions": rows(self.shape)}

    def evidence(self):
        return {"schemaVersion": 1, "manifestId": str(self.id), "sessionId": str(self.id),
                "workflowId": self.definition, "revision": str(self.revision), "steps": rows(self.shape),
                "gates": [], "verification": []}

    def summary(self):
        counts = {name: sum(g[0] == name for g in self.shape[1]) for name in ("accepted", "passed", "rejected")}
        return {"sessionId": str(self.id), "workflowId": self.definition, "revision": str(self.revision),
                "sessionStatus": self.shape[2], "gateOutcomes": gates(self.shape), "gateSummary": counts}


class Env:
    def __init__(self, work, noko):
        self.work, self.noko = work, noko
        self.env = {"HOME": str(work / "home"), "TMPDIR": str(work), "TMP": str(work), "TEMP": str(work),
                    "PATH": "/usr/bin:/bin"}

    def raw(self, args):
        p = subprocess.run([self.noko, "loop", *args], env=self.env, stdin=subprocess.DEVNULL,
                           capture_output=True, timeout=30)
        # Canaries. Admitted source text and private paths never reach either stream.
        for secret in (b"SYNTHETIC", b"XYNTHETIC", str(self.work).encode()):
            check(secret not in p.stdout + p.stderr, f"{args}: private text reached output")
        return p

    def expect(self, args, code, out=b"", err=b""):
        p = self.raw(args)
        check((p.returncode, p.stdout, p.stderr) == (code, out, err),
              f"{args}: got {p.returncode} {p.stdout!r} {p.stderr!r}, want {code} {out!r} {err!r}")

    def refused(self, args):
        self.expect(args, 1, b"", b"noko loop: read unavailable\n")

    def usage(self, args):
        self.expect(args, 2, b"", b"noko loop: usage error\n")


def produce(env, store, run_id, scenario):
    store.mkdir(mode=0o700, exist_ok=True)
    p = subprocess.run([PRODUCER, str(store), str(run_id), scenario], env=env.env, stdin=subprocess.DEVNULL,
                       capture_output=True, timeout=60)
    check(p.returncode == 0, f"producer {scenario}: exit {p.returncode} {p.stderr[-2000:]!r}")


def granted(env, store, run_id, shape, definition):
    """The committed revision is the only one the reader accepts."""
    found = []
    for revision in range(1, 41):
        p = env.raw(["status", str(run_id), "--root", str(store), "--run", f"{run_id}:{revision}:{definition}"])
        if p.returncode == 0:
            found.append(revision)
        else:
            check(p.returncode == 1 and p.stdout == b"", f"probe {run_id}@{revision}: {p.returncode} {p.stdout!r}")
    check(len(found) == 1, f"run {run_id} answered at revisions {found}")
    return Run(run_id, shape, found[0], definition)


def one(env, verb, store, run, *extra):
    return [verb, str(run.id), "--root", str(store), "--run", run.grant(), *extra]


def many(verb, store, runs, *extra):
    args = [verb, "--root", str(store)]
    for run in runs:
        args += ["--run", run.grant()]
    return args + list(extra)


def tree(store):
    result = {}
    for path in sorted(store.rglob("*")):
        info = path.lstat()
        digest = hashlib.sha256(path.read_bytes()).hexdigest() if path.is_file() else ""
        result[str(path)] = (info.st_mode, info.st_size, info.st_mtime_ns, digest)
    return result


def single_cases(env, work):
    scenarios = [("Clean", CLEAN), ("Repaired", REPAIRED), ("Repeat", REPEAT), ("Passed_Only", PASSED_ONLY),
                 ("Initial", EMPTY), ("Dispatched", EMPTY)]
    for index, (scenario, shape) in enumerate(scenarios):
        store = work / f"one-{index}"
        produce(env, store, 7, scenario)
        run = granted(env, store, 7, shape, DEF)
        before = tree(store)
        env.expect(one(env, "status", store, run), 0, compact(run.snapshot()))
        env.expect(one(env, "status", store, run, "--output", "json"), 0, compact(run.snapshot()))
        env.expect(one(env, "evidence", store, run), 0, compact(run.evidence()))
        env.expect(one(env, "gates", store, run, "--output=json"), 0, compact(gates(shape)))
        rejected = any(g[0] == "rejected" for g in shape[1])
        passed = any(g[0] == "passed" for g in shape[1])
        accepted = any(g[0] == "accepted" for g in shape[1])
        for selector, step, satisfied, sees_reject in (
                (None, None, passed and accepted, rejected),
                ("review", 2, passed, rejected),
                ("accept", 4, accepted, False)):
            extra = ["--check"] + (["--gate", selector] if selector else [])
            code = 3 if sees_reject else 0 if satisfied else 1
            env.expect(one(env, "gates", store, run, *extra), code, compact(gates(shape, step)),
                       b"gate decisions pending\n" if code == 1 else b"")
        check(tree(store) == before, f"{scenario}: a read changed the store")

    store = work / "drift"
    produce(env, store, 7, "Drift")
    found = []
    for revision in range(1, 41):
        p = env.raw(["status", "7", "--root", str(store), "--run", f"7:{revision}:{DEF}"])
        if p.returncode == 0:
            found.append((revision, json.loads(p.stdout)))
    check(len(found) == 1, "drift run has one committed revision")
    revision, snapshot = found[0]
    check(snapshot["status"] == "failed", f"drift status {snapshot['status']}")
    check(snapshot["executions"][:2] == rows(PASSED_ONLY), "drift keeps verify and review")
    check(all(r["status"] != "success" for r in snapshot["executions"][2:]), "drift has no later success")
    env.expect(["gates", "7", "--root", str(store), "--run", f"7:{revision}:{DEF}"], 0, compact(gates(PASSED_ONLY)))


def page_cases(env, work):
    store = work / "page"
    produce(env, store, 2, "Other_Source")
    produce(env, store, 10, "Repaired")
    produce(env, store, 11, "Clean")
    two = granted(env, store, 2, CLEAN, OTHER)
    ten = granted(env, store, 10, REPAIRED, DEF)
    eleven = granted(env, store, 11, CLEAN, DEF)
    every = [two, ten, eleven]
    before = tree(store)

    def table(selected):
        text = "SESSION\tWORKFLOW\tSTATUS\tGATES\n"
        for r in selected:
            text += f"{r.id}\t{r.definition}\t{r.shape[2]}\t{len(r.shape[1])}\n"
        return text.encode()

    cases = [
        ([], every),
        (["--workflow", DEF], [ten, eleven]),
        ([DEF, "--limit", "1"], [ten]),
        (["--gate-decision", "accepted", "--limit=1"], [two]),
        (["--workflow", DEF, "--gate-decision", "accepted", "--limit", "1"], [ten]),
        (["--gate-decision", "rejected", "--status", "succeeded"], [ten]),
        (["--status", "succeeded"], every),
        (["--status", "incomplete"], []),
        (["--gate-decision", "passed", "--limit", "2"], [two, ten]),
        (["--status", "failed"], []),
        (["--workflow", "0" * 64], []),
    ]
    for order in (every, every[::-1], [eleven, two, ten]):
        for verb in ("list", "history"):
            for extra, selected in cases:
                default = [[r.snapshot(), gates(r.shape)] for r in selected]
                env.expect(many(verb, store, order, *extra), 0, compact(default))
                env.expect(many(verb, store, order, *extra, "--output", "json"), 0,
                           compact({"sessions": [r.summary() for r in selected]}))
                env.expect(many(verb, store, order, *extra, "--output", "table"), 0, table(selected))
    for extra, selected in (([], every), ([DEF], [ten, eleven]), ([DEF, "--limit", "1"], [ten]), (["0" * 64], [])):
        totals = {"sessions": len(selected), "gates": sum(len(r.shape[1]) for r in selected)}
        env.expect(many("stats", store, every[::-1], *extra), 0, compact(totals))
    check(tree(store) == before, "page reads changed the store")

    # Same definition under another verifier contract is still one workflow filter.
    produce(env, store, 12, "Other_Contract")
    twelve = granted(env, store, 12, CLEAN, DEF)
    env.expect(many("stats", store, [twelve, eleven], DEF), 0, compact({"gates": 4, "sessions": 2}))


def refusal_cases(env, work):
    store, other = work / "refuse", work / "elsewhere"
    produce(env, store, 10, "Repaired")
    produce(env, store, 11, "Clean")
    produce(env, other, 12, "Clean")
    ten = granted(env, store, 10, REPAIRED, DEF)
    eleven = granted(env, store, 11, CLEAN, DEF)
    twelve = granted(env, other, 12, CLEAN, DEF)
    good = many("list", store, [ten, eleven], "--limit", "1")

    def positive():
        p = env.raw(good)
        check(p.returncode == 0 and p.stderr == b"", f"positive control failed: {p.returncode} {p.stderr!r}")
        for secret in (b"SYNTHETIC", str(store).encode()):
            check(secret not in p.stdout, "private text reached stdout")

    positive()

    # A refused read leaves the store tree and bytes as it found them.
    def refused_unchanged(args):
        before = tree(store)
        env.refused(args)
        check(tree(store) == before, f"a refused read changed the store: {args}")

    missing = Run(99, CLEAN, 1, DEF)
    refused_unchanged(many("list", store, [ten, missing]))
    refused_unchanged(many("list", store, [ten, twelve]))
    env.refused(many("stats", work / "absent", [ten]))
    check(not (work / "absent").exists(), "a refused read created a store")
    refused_unchanged(many("list", store, [ten, Run(11, CLEAN, eleven.revision, OTHER)]))
    # The stale member sorts last and lies beyond the page and outside the filter.
    stale = Run(11, CLEAN, eleven.revision - 1, DEF)
    refused_unchanged(many("list", store, [ten, stale], "--limit", "1"))
    refused_unchanged(many("list", store, [ten, stale], "--gate-decision", "rejected"))

    host = store / f"h-{11:016x}"
    run_dir = store / f"{11:016x}"

    def altered(path, data):
        original = path.read_bytes()
        path.write_bytes(data)
        refused_unchanged(good)
        path.write_bytes(original)
        positive()

    altered(host / "receipt", (store / f"h-{10:016x}" / "receipt").read_bytes())
    altered(host / "source", (host / "source").read_bytes() + b" ")
    journal = bytearray((run_dir / "journal").read_bytes())
    journal[len(journal) // 2] ^= 1
    altered(run_dir / "journal", bytes(journal))
    pending = run_dir / "pending"
    pending.write_bytes(b"x")
    refused_unchanged(good)
    pending.unlink()
    positive()

    # A closed stdout is a reported failure and nothing else.
    read_end, write_end = os.pipe()
    os.close(read_end)
    p = subprocess.run([env.noko, "loop", *good], env=env.env, stdin=subprocess.DEVNULL, stdout=write_end,
                       stderr=subprocess.PIPE, timeout=30)
    os.close(write_end)
    check(p.returncode == 1 and p.stderr == b"noko loop: writing the result failed\n",
          f"closed stdout: {p.returncode} {p.stderr!r}")

    # Invalid shapes answer 2 even where any store access would answer 1.
    nowhere = str(work / "absent")
    grant = ten.grant()
    base = ["list", "--root", nowhere, "--run", grant]
    for args in (
            [*base, "--limit", "0"], [*base, "--limit", "51"], [*base, "--limit", "9" * 30],
            [*base, "--output", "yaml"], [*base, "--check"], [*base, "--run", grant],
            ["gates", "10", "--root", nowhere, "--run", grant, "--gate", "verify"],
            ["status", "11", "--root", nowhere, "--run", grant],
            ["status", "10", "--root", "relative", "--run", grant],
            ["status", "10", "--root", "/", "--run", grant],
            ["list", "--root", nowhere] + [a for i in range(1, 10) for a in ("--run", f"{i}:1:{DEF}")]):
        env.usage(args)
    env.refused(base)


def help_cases(env):
    for verb in ("status", "evidence", "gates", "list", "history", "stats"):
        for flag in ("-h", "--help"):
            p = env.raw([verb, flag])
            check(p.returncode == 0 and p.stderr == b"" and p.stdout.startswith(f"Usage: noko loop {verb} ".encode()),
                  f"help {verb}: {p.returncode} {p.stdout!r}")
    for flag in ("-h", "--help"):
        p = env.raw([flag])
        check(p.returncode == 0 and p.stderr == b"" and p.stdout.startswith(b"Usage: noko loop <status|"),
              f"family help {flag}: {p.returncode} {p.stdout!r}")


for binary in BINARIES:
    with tempfile.TemporaryDirectory(prefix="loop-cli.", dir=os.environ["TMPDIR"]) as scratch:
        work = Path(scratch).resolve()
        (work / "home").mkdir(mode=0o700)
        env = Env(work, binary)
        help_cases(env)
        single_cases(env, work)
        page_cases(env, work)
        refusal_cases(env, work)
    print(f"loop cli cases ok: {binary}", flush=True)
print(f"{checks} checks")
