#!/usr/bin/env python3
"""RC1 run identity and damaged-neighbour isolation at the real durable CLI.

Usage: python check.py ORDINARY_NOKO DRIVER_NOKO

Both binaries are odin/cmd/noko. The driver is built with
-define:RUNHOST_DRIVER=true. Every store is synthetic and lives below TMPDIR.
The only worker is the offline scripted claude fixture.
"""
import fcntl
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from collections import Counter
from pathlib import Path

if len(sys.argv) != 3 or not all(os.path.isabs(a) for a in sys.argv[1:]):
    sys.exit("usage: check.py ORDINARY_NOKO DRIVER_NOKO")
BIN, DRIVER = sys.argv[1], sys.argv[2]
ROOT = Path(__file__).resolve().parents[2]
if not os.environ.get("TMPDIR"):
    sys.exit("TMPDIR must name a private run directory")
WORK = Path(os.path.realpath(tempfile.mkdtemp(prefix="run-identity-", dir=os.environ["TMPDIR"])))
MAX_ID = 18446744073709551615
DRIVER_WORDS = (b"RH_ACCESS_LOG", b"RH_STAT_FAULT", b"RH_CUT_EXIT", b"RH_CUT_PAUSE", b"RH_PEEK",
                b"RH_MIXED_EVENTS", b"RH_MIXED_STALE")

checked = 0
procs = []


def check(cond, what):
    global checked
    checked += 1
    if not cond:
        raise AssertionError(what)


def h_name(i):
    return "h-%016x" % i


def j_name(i):
    return "%016x" % i


def stale():
    return (1, "", "noko: workflow run: stale_reserve\n")


def tup(r):
    return (r.returncode, r.stdout, r.stderr)


def wf(nodes, steps, transitions):
    return {"format": "noko-local-v1", "id": "t", "entryStepId": "start",
            "nodes": nodes, "steps": steps, "transitions": transitions}


def local(src, dst, **extra):
    return {"fromStepId": src, "target": {"kind": "local", "toStepId": dst, **extra}}


LITERAL = wf(
    [{"id": "seed", "kind": "literal", "text": "go"}, {"id": "copy", "kind": "pass"}],
    [{"id": "start", "nodeId": "seed"}, {"id": "end", "nodeId": "copy"}],
    [local("start", "end")],
)
AGENT = wf(
    [{"id": "askn", "kind": "literal", "text": "ask"}, {"id": "ag", "kind": "agent"},
     {"id": "cp", "kind": "pass"}, {"id": "halt", "kind": "literal", "text": "stop"}],
    [{"id": "start", "nodeId": "askn"}, {"id": "a", "nodeId": "ag"},
     {"id": "end", "nodeId": "cp"}, {"id": "stop", "nodeId": "halt"}],
    [local("start", "a"), local("a", "end", equals="green"),
     local("a", "stop", otherwise=True), local("stop", "end")],
)


class Case:
    count = 0

    def __init__(self):
        Case.count += 1
        self.dir = WORK / f"case{Case.count}"
        self.store = self.dir / "store"
        self.home = self.dir / "home"
        self.wd = self.dir / "wd"
        for p in (self.dir, self.store, self.home, self.wd):
            p.mkdir()
            p.chmod(0o700)
        self.claude = self.dir / "claude"
        fixture = (ROOT / "odin/flowrun/tests/claude_fixture.py").read_text()
        self.claude.write_text(f"#!{sys.executable}\n" + fixture)
        self.claude.chmod(0o755)
        (self.home / "script.json").write_text(
            json.dumps({"rules": [{"prompt": "ask", "action": "reply", "text": "green"}]}))
        self.literal = self.dir / "literal.json"
        self.literal.write_text(json.dumps(LITERAL))
        self.agent = self.dir / "agent.json"
        self.agent.write_text(json.dumps(AGENT))
        self.logs = 0

    def env(self, extra=None):
        return {"PATH": "/usr/bin:/bin", "HOME": str(self.home), **(extra or {})}

    def grant(self):
        return ["--authorize-launch", "--claude", str(self.claude),
                "--workdir", str(self.wd), "--home", str(self.home)]

    def argv(self, verb, i, grant=False, file=None, store=None):
        out = ["workflow", verb, "--store", str(store or self.store), "--run-id", str(i)]
        if grant:
            out += self.grant()
        if file:
            out.append(str(file))
        return out

    def call(self, args, binary=None, extra=None):
        return subprocess.run([binary or BIN, *args], capture_output=True, text=True,
                              timeout=60, env=self.env(extra))

    def run(self, i, agent=False, binary=None, extra=None, store=None):
        file = self.agent if agent else self.literal
        return self.call(self.argv("run", i, agent, file, store), binary, extra)

    def status(self, i, binary=None, extra=None):
        return self.call(self.argv("status", i), binary, extra)

    def resume(self, i, grant=False, binary=None, extra=None):
        return self.call(self.argv("resume", i, grant), binary, extra)

    def spawn(self, i, extra, agent=False):
        file = self.agent if agent else self.literal
        p = subprocess.Popen([DRIVER, *self.argv("run", i, agent, file)], stdout=subprocess.PIPE,
                             stderr=subprocess.PIPE, text=True, env=self.env(extra))
        procs.append(p)
        return p

    def launches(self):
        log = self.home / "launches.log"
        return len(log.read_text().splitlines()) if log.exists() else 0

    def names(self):
        return sorted(n for n in os.listdir(self.store) if n != "owner.lock")

    def observed(self, action, extra=None):
        """Run action(extra_env) with access evidence and return complete records."""
        self.logs += 1
        log = self.dir / f"access{self.logs}.log"
        result = action({**(extra or {}), "RH_ACCESS_LOG": str(log)})
        check(log.exists(), f"missing access evidence {log}")
        text = log.read_text()
        check(text.endswith("\n"), "truncated access evidence")
        lines = text.splitlines()
        check(len(lines) >= 2 and lines[0] == "start", "access evidence has no start marker")
        done = re.fullmatch(r"done\t(\d+)", lines[-1])
        check(done and int(done[1]) == len(lines) - 2, "access evidence has no exact completion marker")
        records = []
        for line in lines[1:-1]:
            parts = line.split("\t")
            check(len(parts) == 2 and "?" not in parts[1], f"unattributed or overflowed evidence {line!r}")
            records.append((parts[0], parts[1]))
        return result, records


def under_store(case, records):
    prefix = str(case.store)
    for op, path in records:
        if path == prefix or path.startswith(prefix + "/"):
            rel = path[len(prefix):].lstrip("/")
            yield op, rel


def foreign(case, records, own):
    allowed = {"", ".", "owner.lock", h_name(own), j_name(own)}
    return [(op, rel) for op, rel in under_store(case, records) if rel.split("/")[0] not in allowed]


def shape(case, records):
    """Order-free store activity with content-derived leaf names folded."""
    return Counter((op, re.sub(r"(^|/)([tr])-[^/]*$", r"\1\2-*", rel)) for op, rel in under_store(case, records))


def snapshot(path):
    out = {}
    for base, dirs, files in os.walk(path):
        for name in dirs + files:
            p = os.path.join(base, name)
            info = os.lstat(p)
            if os.path.islink(p):
                body = os.readlink(p)
            elif os.path.isfile(p):
                body = Path(p).read_bytes()
            else:
                body = None
            out[os.path.relpath(p, path)] = (info.st_ino, info.st_mode, body)
    return out


def flip(path):
    data = bytearray(path.read_bytes())
    check(len(data) > 0, f"nothing to damage in {path}")
    data[len(data) // 2] ^= 0xFF
    path.write_bytes(bytes(data))


def succeeded(r, i):
    check(r.returncode == 0 and r.stderr == "", f"run {i} succeeds: {tup(r)}")
    view = json.loads(r.stdout)
    check(view["id"] == str(i) and view["terminal"]["cause"] == "succeeded", f"run {i} terminal: {view}")


def no_accepted_history(r, what):
    check(r.returncode == 1, f"{what}: must fail {tup(r)}")
    if r.stdout:
        view = json.loads(r.stdout)
        check(set(view) == {"id", "revision", "digest", "terminal", "verification"}
              and view["verification"] == "structural", f"{what}: only structural evidence {view}")


def wait_stopped(p):
    end = time.monotonic() + 30
    while time.monotonic() < end:
        pid, status = os.waitpid(p.pid, os.WNOHANG | os.WUNTRACED)
        if pid == p.pid:
            if os.WIFSTOPPED(status):
                return
            p.returncode = os.waitstatus_to_exitcode(status)
            raise AssertionError(f"process exited before its cut: {p.returncode} {p.stderr.read()!r}")
        time.sleep(0.01)
    raise AssertionError("process never reached its cut")


def finish(p):
    out, err = p.communicate(timeout=60)
    return (p.returncode, out, err)


def persisted_neighbours():
    """Persisted runs, one pruned identity, one damaged source."""
    c = Case()
    for i in (41, 86, 88):
        succeeded(c.run(i, agent=i == 41), i)
    views = {i: c.status(i) for i in (41, 86, 88)}
    check(all(v.returncode == 0 for v in views.values()), "persisted views are verified")
    inodes = {n: os.lstat(c.store / n).st_ino for i in (41, 86, 88) for n in (h_name(i), j_name(i))}
    for name in (h_name(88), j_name(88)):
        for child in (c.store / name).iterdir():
            child.unlink()
        check(list((c.store / name).iterdir()) == [], "pruned payload is empty")
    source = c.store / h_name(41) / "source"
    size = source.stat().st_size
    flip(source)
    check(source.stat().st_size == size, "source damage keeps the length")

    # Fresh creation beside damage: own activity only, no enumeration.
    r, records = c.observed(lambda env: c.run(7, binary=DRIVER, extra=env))
    succeeded(r, 7)
    check(any(rel.split("/")[0] in (h_name(7), j_name(7)) for _, rel in under_store(c, records)),
          "fresh run records its own activity")
    check(foreign(c, records, 7) == [], f"foreign access: {foreign(c, records, 7)[:5]}")
    check(not any(op == "scan" for op, _ in records), "fresh run enumerated a directory")
    empty = Case()
    r, baseline = empty.observed(lambda env: empty.run(7, binary=DRIVER, extra=env))
    succeeded(r, 7)
    check(shape(c, records) == shape(empty, baseline),
          f"history changes startup work: {shape(c, records) - shape(empty, baseline)} "
          f"{shape(empty, baseline) - shape(c, records)}")
    check(tup(c.status(7))[0] == 0, "fresh run reopens")
    check(tup(c.status(86)) == tup(views[86]), "intact neighbour is unchanged")

    # Positive control: the same watched IDs produce real reads on status.
    r, records = c.observed(lambda env: c.status(86, binary=DRIVER, extra=env))
    check(r.returncode == 0, "observed status succeeds")
    reads = {rel for op, rel in under_store(c, records) if op == "read"}
    check(f"{h_name(86)}/source" in reads and f"{j_name(86)}/journal" in reads,
          f"real source and journal reads are observed: {reads}")

    # Negative controls: a real and a failed prior access must be rejected.
    for i, peek, op in ((9, f"{h_name(86)}/source", "read"), (10, f"{h_name(99)}/missing", "open")):
        r, records = c.observed(lambda env: c.run(i, binary=DRIVER, extra=env), {"RH_PEEK": peek})
        succeeded(r, i)
        check((op, peek) in foreign(c, records, i), f"zero check misses an injected {op} of {peek}")

    before, launched = snapshot(c.store), c.launches()
    for i in (41, 86, 88, 7):
        check(tup(c.run(i, agent=i == 41)) == stale(), f"reuse of {i} refused")
    check(snapshot(c.store) == before and c.launches() == launched, "refusal replaced, repaired or launched")
    check(all(os.lstat(c.store / n).st_ino == ino for n, ino in inodes.items()), "reservation identity kept")
    check(tup(c.status(88)) == (1, "", "noko: workflow status: missing_read\n"), "pruned run shows no history")

    journal = c.store / j_name(41) / "journal"
    journal_before = journal.read_bytes()
    r, records = c.observed(lambda env: c.resume(41, grant=True, binary=DRIVER, extra=env))
    check(r.returncode == 1 and r.stderr == "noko: workflow resume: corrupt_validate\n",
          f"damaged resume error: {tup(r)}")
    no_accepted_history(r, "damaged resume")
    check(not any(op == "dispatch" for op, _ in records) and c.launches() == launched, "damaged resume dispatched")
    check(journal.read_bytes() == journal_before, "damaged resume wrote the journal")
    r = c.status(41)
    check(r.stderr == "noko: workflow status: corrupt_validate\n", f"damaged status error: {tup(r)}")
    no_accepted_history(r, "damaged status")


def unfinished_resume():
    """A runnable unfinished run: intact control dispatches, damaged copy does not."""
    for damaged in (False, True):
        c = Case()
        r = c.run(12, agent=True, binary=DRIVER, extra={"RH_CRASH_POINT": "after_create"})
        check(r.returncode == 42 and c.launches() == 0, f"stopped before dispatch: {tup(r)}")
        if damaged:
            flip(c.store / h_name(12) / "source")
        journal = c.store / j_name(12) / "journal"
        before = journal.read_bytes()
        r, records = c.observed(lambda env: c.resume(12, grant=True, binary=DRIVER, extra=env))
        dispatches = sum(op == "dispatch" for op, _ in records)
        if damaged:
            check(r.returncode == 1 and r.stderr == "noko: workflow resume: corrupt_validate\n",
                  f"damaged unfinished resume: {tup(r)}")
            no_accepted_history(r, "damaged unfinished resume")
            check(json.loads(r.stdout)["terminal"] is None, "unfinished work has a null terminal")
            check(dispatches == 0 and c.launches() == 0 and journal.read_bytes() == before,
                  "damaged unfinished resume started work")
        else:
            succeeded(r, 12)
            # The green path is start, a, end. Each dispatches once and only a launches.
            receipts = json.loads(r.stdout)["receipts"]
            check(dispatches == 3 and len(receipts) == 3 and c.launches() == 1,
                  f"intact control dispatches: {tup(r)} {dispatches}")


def damaged_history():
    c = Case()
    succeeded(c.run(41, agent=True), 41)
    host = c.store / h_name(41)
    results = sorted(host.glob("r-*"))
    check(results, "agent run stores a result")
    targets = [c.store / j_name(41) / "journal", host / "binding", results[0]]
    for target in targets:
        for mode in ("missing", "corrupt"):
            saved = target.read_bytes()
            aside = c.dir / "aside"
            if mode == "missing":
                target.rename(aside)
            else:
                flip(target)
            launched = c.launches()
            no_accepted_history(c.status(41), f"{mode} {target.name} status")
            no_accepted_history(c.resume(41, grant=True), f"{mode} {target.name} resume")
            check(c.launches() == launched, f"{mode} {target.name} launched work")
            check(tup(c.run(41, agent=True)) == stale(), f"{mode} {target.name} reuse")
            if mode == "missing":
                aside.rename(target)
            else:
                target.write_bytes(saved)
    check(c.status(41).returncode == 0, "restored history verifies")


def singletons_and_malformed():
    for removed in ("journal", "source", "J", "H"):
        c = Case()
        succeeded(c.run(5), 5)
        if removed == "journal":
            (c.store / j_name(5) / "journal").unlink()
        elif removed == "source":
            (c.store / h_name(5) / "source").unlink()
        else:
            shutil.rmtree(c.store / (j_name(5) if removed == "J" else h_name(5)))
        before = snapshot(c.store)
        check(tup(c.run(5)) == stale() and snapshot(c.store) == before, f"removed {removed} stays fenced")
        succeeded(c.run(6), 6)

    def directory(p):
        p.mkdir(mode=0o700)

    def loose(p):
        p.mkdir()
        p.chmod(0o777)

    def linked(p):
        target = p.parent.parent / "target"
        target.mkdir(exist_ok=True)
        p.symlink_to(target)

    shapes = {"empty": directory, "mode": loose, "file": lambda p: p.write_bytes(b"x"),
              "dangling": lambda p: p.symlink_to(p.parent / "nowhere"), "linked": linked,
              "fifo": lambda p: os.mkfifo(p, 0o600)}
    for label, make in shapes.items():
        for name_of in (h_name, j_name):
            c = Case()
            make(c.store / name_of(9))
            check(tup(c.run(9)) == stale(), f"{label} {name_of.__name__} is occupied")
            check(c.names() == [name_of(9)], f"{label} {name_of.__name__} gained a sibling")
            succeeded(c.run(10), 10)

    # A malformed pair occupies both positions and is never completed or repaired.
    for label, make in shapes.items():
        c = Case()
        # The first acquire creates the permanent lock. Make it before the snapshot.
        succeeded(c.run(8), 8)
        for name_of in (h_name, j_name):
            make(c.store / name_of(9))
        before = snapshot(c.store)
        check(tup(c.run(9)) == stale(), f"{label} pair is occupied")
        check(snapshot(c.store) == before, f"{label} pair was changed")
        succeeded(c.run(10), 10)

    # A case alias resolves on a case-insensitive volume and then fences the ID.
    for name_of, alias in ((h_name, "H-00000000000000AB"), (j_name, "00000000000000AB")):
        c = Case()
        (c.store / alias).mkdir(mode=0o700)
        if os.path.lexists(c.store / name_of(171)):
            check(tup(c.run(171)) == stale(), f"alias {alias} is occupied")
            check(c.names() == [alias], "alias gained a sibling")
        else:
            succeeded(c.run(171), 171)

    for name_of in (h_name, j_name):
        name = name_of(9)
        # One hard error followed by a would-be ENOENT must not admit.
        for label, spec in (("hard error", f"{name}:5:1"), ("exhausted EINTR", f"{name}:4:1000")):
            c = Case()
            r = c.run(9, binary=DRIVER, extra={"RH_STAT_FAULT": spec})
            check(tup(r) == stale() and c.names() == [], f"{label} on {name} refused: {tup(r)}")
        c = Case()
        succeeded(c.run(9, binary=DRIVER, extra={"RH_STAT_FAULT": f"{name}:4:3"}), 9)


def identifiers():
    c = Case()
    for text in ("0", str(MAX_ID + 1), "01", "007"):
        r = c.call(["workflow", "run", "--store", str(c.store), "--run-id", text, str(c.literal)])
        check(tup(r) == (2, "", "noko: workflow run: usage\n"), f"syntax {text}: {tup(r)}")
    check(list(c.store.iterdir()) == [], "rejected syntax touched the store")
    for i in (MAX_ID, 1):
        succeeded(c.run(i), i)
        check(tup(c.run(i)) == stale(), f"reuse of {i}")


def broken_authority():
    def refused(c, r, what, launched=0):
        check(r.returncode == 1 and r.stdout == "" and r.stderr.startswith("noko: workflow run: ")
              and "stale" not in r.stderr, f"{what}: {tup(r)}")
        check(c.launches() == launched, f"{what}: launched")

    def no_names(c, what):
        check(not (c.store / h_name(3)).exists() and not (c.store / j_name(3)).exists(), f"{what}: reserved")

    c = Case()
    c.store.chmod(0o755)
    refused(c, c.run(3, agent=True), "loose root")
    no_names(c, "loose root")

    c = Case()
    alias = c.dir / "alias"
    alias.symlink_to(c.store)
    refused(c, c.run(3, agent=True, store=alias), "linked root")
    no_names(c, "linked root")

    for label, make in (("linked lock", lambda c: (c.store / "owner.lock").symlink_to(c.dir / "lock-target")),
                        ("nonempty lock", lambda c: (c.store / "owner.lock").write_bytes(b"x"))):
        c = Case()
        (c.dir / "lock-target").write_bytes(b"")
        make(c)
        lock = c.store / "owner.lock"
        if not lock.is_symlink():
            lock.chmod(0o600)
        before = snapshot(c.store)
        refused(c, c.run(3, agent=True), label)
        check(snapshot(c.store) == before, f"{label}: repaired")

    c = Case()
    fd = os.open(c.store / "owner.lock", os.O_RDWR | os.O_CREAT | os.O_EXCL, 0o600)
    try:
        os.fchmod(fd, 0o600)
        fcntl.flock(fd, fcntl.LOCK_EX)
        r = c.run(3, agent=True)
        check(tup(r) == (1, "", "noko: workflow run: busy_acquire\n"), f"held owner: {tup(r)}")
        no_names(c, "held owner")
    finally:
        os.close(fd)

    # The binding is lost after both observations and before the first mkdir.
    for lose in (False, True):
        c = Case()
        p = c.spawn(3, {"RH_CUT_PAUSE": "observed"})
        wait_stopped(p)
        no_names(c, "before mkdir")
        if lose:
            (c.store / "owner.lock").rename(c.store / "owner.moved")
        p.send_signal(signal.SIGCONT)
        out = finish(p)
        if lose:
            check(out == (1, "", "noko: workflow run: ownership_lost_reserve\n"), f"lost binding: {out}")
            no_names(c, "lost binding")
        else:
            check(out[0] == 0, f"intact binding control: {out}")


def creators_crashes_and_sync():
    c = Case()
    p = c.spawn(4, {"RH_CUT_PAUSE": "synced_host"})
    wait_stopped(p)
    r = c.run(4)
    check(tup(r) == (1, "", "noko: workflow run: busy_acquire\n"), f"paused winner holds owner: {tup(r)}")
    p.send_signal(signal.SIGCONT)
    check(finish(p)[0] == 0, "paused winner completes")
    check(tup(c.run(4)) == stale(), "late loser is stale")

    for round_ in range(5):
        c = Case()
        pair = [c.spawn(4, {}) for _ in range(2)]
        out = [finish(p) for p in pair]
        winners = [o for o in out if o[0] == 0]
        losers = [o for o in out if o[0] != 0]
        check(len(winners) == 1 and len(losers) == 1 and losers[0][2] in
              ("noko: workflow run: busy_acquire\n", stale()[2]), f"race {round_}: {out}")

    cuts = (("synced_host", {"RH_CUT_PAUSE": "synced_host"}, (True, False, False)),
            ("synced_run", {"RH_CUT_PAUSE": "synced_run"}, (True, True, False)),
            ("after_create", {"RH_PAUSE_POINT": "after_create"}, (True, True, True)))
    for label, extra, want in cuts:
        c = Case()
        p = c.spawn(4, extra, agent=True)
        wait_stopped(p)
        p.kill()
        p.wait(timeout=30)
        have = ((c.store / h_name(4)).is_dir(), (c.store / j_name(4)).is_dir(),
                (c.store / j_name(4) / "journal").exists())
        check(have == want and c.launches() == 0, f"{label}: surviving entries {have}")
        before = snapshot(c.store)
        check(tup(c.run(4, agent=True)) == stale() and snapshot(c.store) == before, f"{label}: fenced")
        succeeded(c.run(8), 8)

    for fault, run_exists in (("host_sync", False), ("run_sync", True)):
        c = Case()
        r = c.run(4, agent=True, binary=DRIVER, extra={"RH_FAULT_POINT": fault})
        check(tup(r) == (1, "", "noko: workflow run: io_reserve\n"), f"{fault}: {tup(r)}")
        check((c.store / h_name(4)).is_dir() and (c.store / j_name(4)).is_dir() == run_exists
              and not (c.store / j_name(4) / "journal").exists() and c.launches() == 0,
              f"{fault}: surviving entries {c.names()}")
        check(tup(c.run(4, agent=True)) == stale(), f"{fault}: fenced")
        succeeded(c.run(8), 8)


def release_exclusion():
    ordinary, driver = Path(BIN).read_bytes(), Path(DRIVER).read_bytes()
    for word in DRIVER_WORDS:
        check(word not in ordinary, f"ordinary binary carries {word}")
        check(word in driver, f"driver control lacks {word}")
    symbols = subprocess.run(["/usr/bin/nm", BIN], capture_output=True, check=True, timeout=60).stdout
    check(b"probe_note" not in symbols and b"driver_peek" not in symbols, "ordinary binary has probe symbols")
    c = Case()
    log = c.dir / "ordinary-access.log"
    r = c.run(9, extra={"RH_ACCESS_LOG": str(log), "RH_PEEK": "missing", "RH_CUT_EXIT": "synced_host",
                        "RH_CUT_PAUSE": "observed", "RH_FAULT_POINT": "host_sync",
                        "RH_STAT_FAULT": f"{h_name(9)}:5:1"})
    succeeded(r, 9)
    check(not log.exists(), "ordinary binary wrote probe output")


def audit_direct_calls():
    """Every store lookup and open must pass an observing wrapper."""
    bare = re.compile(r"posix\.(openat|fstatat)\(")
    # Path-based calls bypass the wrappers. These files use them only for
    # launch profile inputs, /dev/null and a driver barrier. The store walk
    # may open the filesystem root and nothing else by path.
    by_path = re.compile(r"posix\.(open|stat|lstat|opendir)\(")
    path_callers = {"profile_host_darwin.odin", "gitfinal_proc_darwin.odin",
                    "session_diff_barrier_darwin.odin"}
    # Path calls outside the run store, each named with its exact text and count.
    path_calls = {
        "catalog_preflight_darwin.odin": {"posix.open(cstring(raw_data(buf[:])), {.DIRECTORY, .CLOEXEC})": 1},
        # The append stream and immutable envelope both belong to the private driver fixture.
        "driver_darwin.odin": {
            "posix.open(cpath, {.WRONLY, .CREAT, .APPEND, .CLOEXEC, .NOFOLLOW}, {.IRUSR, .IWUSR})": 1,
            "posix.open(cpath, {.WRONLY, .CREAT, .EXCL, .CLOEXEC, .NOFOLLOW}, {.IRUSR, .IWUSR})": 1},
        # Only the explicitly selected workflow source uses these path calls.
        # The opened descriptor is checked against the measured source inode.
        "launch_darwin.odin": {"posix.stat(path_c, &s)": 1, "posix.lstat(path_c, &s)": 1},
        "effective_darwin.odin": {"posix.open(cstring(raw_data(raw[:])), flags)": 1},
        "session_history_store_darwin.odin": {"posix.lstat(name, &file)": 1, "posix.lstat(directory, &parent)": 1,
                                              "posix.lstat(name, &st)": 1,
                                              "posix.open(name, {.NOFOLLOW, .CLOEXEC, .NONBLOCK})": 1},
        "session_maintenance_darwin.odin": {"posix.lstat(cstring(&buf[0]), &meta)": 1},
        "session_recovery_darwin.odin": {
            "posix.lstat(name, &st)": 1,
            "posix.open(name, {.CREAT, .RDWR, .NOFOLLOW, .CLOEXEC}, transmute(posix.mode_t)u16(0o600))": 1},
    }
    for package in ("odin/runhost", "odin/runstore"):
        for path in sorted((ROOT / package).glob("*.odin")):
            if path.name.endswith("_test.odin") or path.name == "probe_darwin.odin":
                continue
            text = path.read_text()
            named = path_calls.get(path.name, {})
            for call, count in named.items():
                check(text.count(call) == count, f"path call {path.name}: {call} is there {text.count(call)} times")
            lines = text.splitlines()
            for n, line in enumerate(lines):
                check(not bare.search(line), f"unobserved call {path.name}:{n + 1}")
                root_open = path.name == "fs_darwin.odin" and 'posix.open("/",' in line
                rest = line
                for call in named:
                    rest = rest.replace(call, "")
                check(not by_path.search(rest) or path.name in path_callers or root_open,
                      f"unobserved path call {path.name}:{n + 1}")
                if "posix.fdopendir(" in line:
                    check("note_scan(" in lines[n - 1], f"unobserved scan {path.name}:{n + 1}")


def main():
    try:
        audit_direct_calls()
        persisted_neighbours()
        unfinished_resume()
        damaged_history()
        singletons_and_malformed()
        identifiers()
        broken_authority()
        creators_crashes_and_sync()
        release_exclusion()
    finally:
        for p in procs:
            if p.poll() is None:
                p.kill()
                p.wait(timeout=30)
    print(f"run identity checks passed: {checked}")


if __name__ == "__main__":
    main()
