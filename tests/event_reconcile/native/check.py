#!/usr/bin/env python3
"""Real CLI acceptance of `noko events` reconciliation and the version 2 ledger.

Usage:
    python3 -B tests/event_reconcile/native/check.py
    python3 -B tests/event_reconcile/native/check.py DEBUG_NOKO SPEED_NOKO FAULT_NOKO

Without arguments the harness builds three executables from odin/cmd/noko into
private scratch: a checked debug build (-o:none), an optimized build (-o:speed)
and a debug build with -define:EVENTSTORE_FAULTS=true that honours the test-only
NOKO_EVENTS_FAULT and NOKO_EVENTS_BARRIER controls. With three absolute paths it
uses those builds instead. Only the fault build is ever given a fault control,
and the harness checks that the debug and speed builds ignore one.

Every run happens below a fresh private 0700 run directory under the per-user
temp directory (AGENTS.md resolves it with scripts/odin_paths.py). HOME, TMPDIR,
TMP and TEMP of every child point there, envelopes are synthetic and nothing
outside that directory is read or written. Only that directory is removed at
exit. No network and no user data. Children run in the foreground to exit and
every timeout kills the child.

The standard library `sqlite3` module opens a store file only to inspect rows
of the harness' own private synthetic stores and to damage them on purpose.
Production code never links a system SQLite; the harness never loads one into
a noko process.

Coverage: usage and help without I/O, version 1 identity and unchanged frames,
version 2 binding, queue and skip sources, permissions and revisions, retry
grants and refusals, idempotent repeats after later progress, quarantine, a crash
at every fault point with an independent reopen, arm and loss, deleted evidence,
swapped and truncated frames, two-link and staged-only states, simultaneous
writers, a killed live owner, cancellation by fault and by signal, full disk,
lost replies, hot journals, damaged databases, overflow and unsafe retries.
Actual links are counted by remembering every inode ever seen at the final leaf.
"""
import atexit
import json
import os
import shutil
import signal
import sqlite3
import subprocess
import sys
import tempfile
import time
import traceback
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[3] / "scripts"))
import check_modes  # noqa: E402

ROOT = Path(__file__).resolve().parents[3]
INSTANCE = "local"
SINK1, SINK2 = "local-sink-1", "local-sink-2"
DEFAULT_BINDS = ("feed=local-sink-1,skip", "queue=local-sink-1,queue", "other=local-sink-2,skip")
FAULT_EXIT = 86
MAX_I64 = 9223372036854775807
ATTR = "-custom-attribute:raven_checked,raven_wrap"
CHILD_TIMEOUT = 120


def private_run_dir():
    """Create a private 0700 run directory under the AGENTS build path.

    The root is derived under the canonical per-user temp directory, so every
    ancestor is owned by the user and not writable by others. Only the returned
    directory is removed at exit.
    """
    user_tmp = subprocess.run(["getconf", "DARWIN_USER_TEMP_DIR"], check=True, stdout=subprocess.PIPE,
                              stdin=subprocess.DEVNULL, timeout=30).stdout.decode().strip()
    env = dict(os.environ, ODIN_BUILD_ROOT=os.path.join(os.path.realpath(user_tmp), "odin"))
    root = subprocess.run(["python3", "-B", str(ROOT / "scripts" / "odin_paths.py")], check=True, env=env, cwd=ROOT,
                          stdout=subprocess.PIPE, stdin=subprocess.DEVNULL, timeout=60).stdout.decode().strip()
    path = Path(tempfile.mkdtemp(prefix="run.", dir=root)).resolve()
    os.chmod(path, 0o700)
    atexit.register(shutil.rmtree, path, True)
    return path


PRIVATE = private_run_dir()
WORK = PRIVATE / "event-reconcile-native"
WORK.mkdir(mode=0o700)
HOME = PRIVATE / "home"
HOME.mkdir(mode=0o700)
BASE_ENV = {"PATH": "/usr/bin:/bin", "HOME": str(HOME), "TMPDIR": str(PRIVATE), "TMP": str(PRIVATE), "TEMP": str(PRIVATE)}
failures = []
checked = [0]
counter = [0]


def check(cond, what):
    checked[0] += 1
    if not cond:
        failures.append(what)
        print(f"FAIL: {what}", flush=True)
    return bool(cond)


def build_binaries():
    """Builds the debug, speed and fault executables into private scratch."""
    if shutil.which("odin") is None:
        sys.exit("odin is not on PATH; run through mise or pass three prebuilt absolute paths")
    out = {}
    for name, flags in check_modes.select((("debug", ["-o:none"]), ("speed", ["-o:speed"]), ("fault", ["-o:none", "-define:EVENTSTORE_FAULTS=true"]))):
        target = WORK / f"noko-{name}"
        cmd = ["odin", "build", "odin/cmd/noko", "-vet", "-vet-packages:main,operator,eventstore", *flags, ATTR, f"-out:{target}"]
        log = WORK / f"build-{name}.log"
        p = subprocess.run(cmd, cwd=ROOT, env=dict(os.environ, **{k: BASE_ENV[k] for k in ("HOME", "TMPDIR", "TMP", "TEMP")}),
                           stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=3600)
        log.write_bytes(b"$ " + " ".join(cmd).encode() + b"\n" + p.stdout + f"\n[exit {p.returncode}]\n".encode())
        print(f"{'ok  ' if p.returncode == 0 else 'FAIL'} build-{name}: exit {p.returncode} log: {log}", flush=True)
        if p.returncode != 0:
            sys.exit(f"build of the {name} executable failed, see {log}")
        out[name] = str(target)
    return out


def resolve_binaries():
    if len(sys.argv) == 1:
        built = build_binaries()
        return built["debug"], check_modes.path(built, "speed"), built["fault"]
    if len(sys.argv) != 4 or not all(os.path.isabs(a) for a in sys.argv[1:] if a) or not (sys.argv[1] and sys.argv[3]):
        sys.exit("usage: check.py [ABS_DEBUG_NOKO ABS_SPEED_NOKO ABS_FAULT_NOKO]")
    for path in filter(None, sys.argv[1:]):
        if not os.access(path, os.X_OK):
            sys.exit(f"not an executable: {path}")
    return sys.argv[1], sys.argv[2], sys.argv[3]


class Res:
    def __init__(self, code, out, err):
        self.code, self.out, self.err = code, out, err
        try:
            self.j = json.loads(out) if out else {}
        except ValueError:
            self.j = {}

    def __repr__(self):
        return f"exit {self.code} out {self.out!r} err {self.err!r}"


class Ev:
    def __init__(self, source, event, pos, token=""):
        self.source, self.event, self.pos, self.token = source, event, pos, token


def fresh(name):
    counter[0] += 1
    d = WORK / f"{counter[0]:03d}-{name}"
    d.mkdir(mode=0o700)
    os.chmod(d, 0o700)
    return d


def envelope(source, event, pos, payload):
    body = payload.encode()
    return (f"noko-event 1\ninstance {INSTANCE}\nsource {source}\nevent {event}\ncursor {pos}\nlength {len(body)}\n").encode() + body


class Ledger:
    """One private store and the executables that act on it."""

    def __init__(self, binary, name):
        self.binary = binary
        self.dir = fresh(name)
        self.root = self.dir / "store"
        self.barrier = self.dir / "barrier"
        self.barrier.mkdir(mode=0o700)
        self.n = 0
        self.inodes = set()

    # process plumbing
    def env(self, extra=None):
        e = dict(BASE_ENV)
        e.update(extra or {})
        return e

    def run(self, *args, env=None, stdout=subprocess.PIPE, binary=None):
        p = subprocess.run([binary or self.binary, "events", *args], env=self.env(env), stdin=subprocess.DEVNULL,
                           stdout=stdout, stderr=subprocess.PIPE, timeout=CHILD_TIMEOUT, cwd=self.dir)
        return Res(p.returncode, (p.stdout or b"").decode(), p.stderr.decode())

    def popen(self, *args, env=None):
        return subprocess.Popen([self.binary, "events", *args], env=self.env(env), stdin=subprocess.DEVNULL,
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, cwd=self.dir)

    def argv(self, leaf, ev=None, cursor=True, **named):
        a = [leaf, "--store", str(self.root), "--instance", INSTANCE]
        if ev is not None:
            a += ["--source", ev.source, "--event", ev.event]
            if cursor:
                a += ["--cursor", str(ev.pos)]
        for key, value in named.items():
            a += [f"--{key}", str(value)]
        return a

    # leaves
    def init(self, binds=DEFAULT_BINDS):
        self.root.mkdir(mode=0o700, exist_ok=True)
        os.chmod(self.root, 0o700)
        extra = []
        for b in binds:
            extra += ["--bind", b]
        return self.run(*self.argv("init"), *extra)

    def recv(self, source, event, pos, payload="hello", env=None):
        self.n += 1
        leaf = f"in{self.n}.env"
        path = self.root / "inbox" / leaf
        path.write_bytes(envelope(source, event, pos, payload))
        os.chmod(path, 0o600)
        ev = Ev(source, event, pos)
        res = self.run(*self.argv("receive", ev, file=leaf), env=env)
        ev.token = res.j.get("token", "")
        return res, ev

    def replay(self, ev):
        return self.run(*self.argv("replay", ev, cursor=False))

    def deliver(self, ev, rev, sink=SINK1, env=None, stdout=subprocess.PIPE):
        return self.run(*self.argv("deliver", ev, token=ev.token, sink=sink, revision=rev), env=env, stdout=stdout)

    def deliver_v1(self, ev, env=None):
        return self.run(*self.argv("deliver", ev, token=ev.token), env=env)

    def ack(self, ev, rev, sink=SINK1, env=None, stdout=subprocess.PIPE):
        return self.run(*self.argv("ack", ev, token=ev.token, sink=sink, revision=rev), env=env, stdout=stdout)

    def ack_v1(self, ev, env=None):
        return self.run(*self.argv("ack", ev, token=ev.token), env=env)

    def reconcile(self, ev, rev, action, sink=SINK1, env=None, stdout=subprocess.PIPE):
        return self.run(*self.argv("reconcile", ev, token=ev.token, sink=sink, revision=rev, action=action), env=env, stdout=stdout)

    def reconcile_argv(self, ev, rev, action, sink=SINK1):
        return self.argv("reconcile", ev, token=ev.token, sink=sink, revision=rev, action=action)

    # inspection
    def sink_dir(self, n=1):
        return self.root / "sink" / f"sink-{n}"

    def names(self, n=1):
        d = self.sink_dir(n)
        return sorted(p.name for p in d.iterdir()) if d.is_dir() else []

    def final(self, ev, n=1):
        return self.sink_dir(n) / ev.token

    def stage(self, ev, n=1):
        return self.sink_dir(n) / f".stage-{ev.token}"

    def observe(self, ev, n=1):
        """Remembers the inode of the final leaf so deleted effects still count."""
        try:
            s = os.lstat(self.final(ev, n))
        except OSError:
            return
        self.inodes.add((s.st_dev, s.st_ino))

    def db(self, sql, *params):
        """Rows of a read-only view of the private store, or None when unreadable."""
        try:
            con = sqlite3.connect(f"file:{self.root / 'events.db'}?mode=ro", uri=True, timeout=5)
            try:
                return con.execute(sql, params).fetchall()
            finally:
                con.close()
        except sqlite3.Error:
            return None

    def damage(self, *statements):
        """Runs raw statements on the private store with check constraints off."""
        con = sqlite3.connect(str(self.root / "events.db"), timeout=5)
        try:
            con.execute("PRAGMA ignore_check_constraints=1")
            for s in statements:
                con.execute(s)
            con.commit()
        finally:
            con.close()

    def tree(self):
        out = {}
        for p in sorted(self.root.rglob("*")):
            if p.is_file() and not p.is_symlink():
                out[str(p.relative_to(self.root))] = p.read_bytes()
        return out

    # held children
    def hold(self, argv, point, env=None):
        for name in (f"reached-{point}", f"release-{point}"):
            (self.barrier / name).unlink(missing_ok=True)
        merged = {"NOKO_EVENTS_FAULT": f"hold@{point}", "NOKO_EVENTS_BARRIER": str(self.barrier)}
        merged.update(env or {})
        p = self.popen(*argv, env=merged)
        reached = self.barrier / f"reached-{point}"
        for _ in range(500):
            if reached.exists() or p.poll() is not None:
                break
            time.sleep(0.02)
        check(reached.exists(), f"the held child reached {point}")
        return p

    def release(self, point):
        (self.barrier / f"release-{point}").write_bytes(b"")

    @staticmethod
    def finish(p):
        try:
            out, err = p.communicate(timeout=CHILD_TIMEOUT)
        except subprocess.TimeoutExpired:
            p.kill()
            out, err = p.communicate()
            check(False, "a held child did not exit")
        return Res(p.returncode, out.decode(), err.decode())


# Result assertions

def ok(res, what, **want):
    good = check(res.code == 0 and res.j.get("ok") is True and res.out.count("\n") == 1, f"{what}: {res!r}")
    for key, value in want.items():
        check(res.j.get(key) == value, f"{what}: {key} is {res.j.get(key)!r}, want {value!r}")
    return res.j


def refused(res, what, slug, code=1, **want):
    good = res.code == code and res.j.get("ok") is False and res.j.get("error") == slug and res.err == f"noko: error: {slug}\n"
    check(good, f"{what}: want {slug}, saw {res!r}")
    for key, value in want.items():
        check(res.j.get(key) == value, f"{what}: {key} is {res.j.get(key)!r}, want {value!r}")
    return res.j


def new_store(binary, name, binds=DEFAULT_BINDS):
    ledger = Ledger(binary, name)
    ok(ledger.init(binds), f"{name}: init")
    return ledger


def pending(binary, name):
    ledger = new_store(binary, name)
    res, ev = ledger.recv("feed", "e1", 1, "hello")
    ok(res, f"{name}: receive", phase="pending", revision=1, generation=0, sink=SINK1, outcome="none", armed=False, fault=None)
    return ledger, ev


def frame_text(ledger, ev, generation, payload="hello", sink=SINK1, store=None):
    """Expected version 2 frame bytes. The store id is read from the frame itself."""
    if store is None:
        store = ledger.final(ev).read_bytes().split(b"\n")[1][len(b"store "):].decode()
    return (f"noko-delivery 2\nstore {store}\ntoken {ev.token}\ninstance {INSTANCE}\nsource {ev.source}\nevent {ev.event}\n"
            f"cursor {ev.pos}\nsink {sink}\ngeneration {generation}\nlength {len(payload)}\n{payload}").encode()


# Case groups

def usage_cases(binary):
    ledger = Ledger(binary, "usage")
    absent = ledger.dir / "absent-store"
    base = ["--store", str(absent), "--instance", "a", "--source", "s", "--event", "e", "--cursor", "1", "--token", "0" * 32,
            "--sink", SINK1, "--revision", "1", "--action", "retry"]
    flags = ["--store", "--instance", "--source", "--event", "--cursor", "--token", "--sink", "--revision", "--action"]
    cases = [[], ["bogus"], ["reconcile"], ["reconcile", "--store", str(absent)]]
    for flag in flags:
        # Each required flag omitted once.
        trimmed, i = [], 0
        while i < len(base):
            if base[i] == flag:
                i += 2
                continue
            trimmed += base[i:i + 2]
            i += 2
        cases.append(["reconcile", *trimmed])
        # Each required flag repeated once.
        i = base.index(flag)
        cases.append(["reconcile", *base, flag, base[i + 1]])
    cases += [
        ["reconcile", *base, "--force", "1"],
        ["reconcile", *base, "--file", "x"],
        ["reconcile", *base, "--bind", "a=local-sink-1,skip"],
        ["reconcile", *base, "extra"],
        ["reconcile", *base[:-1]],
    ]
    for action in ("RETRY", "Retry", "retry ", "force", "", "retry,quarantine", "--retry"):
        cases.append(["reconcile", *base[:-1], action])
    for rev in ("0", "01", "-1", "9223372036854775808", "abc", "1.5", " 1", ""):
        cases.append(["reconcile", *base[:15], rev, *base[16:]])
    for leaf in ("deliver", "ack"):
        plain = ["--store", str(absent), "--instance", "a", "--source", "s", "--event", "e", "--cursor", "1", "--token", "0" * 32]
        cases.append([leaf, *plain, "--sink", SINK1])
        cases.append([leaf, *plain, "--revision", "1"])
        cases.append([leaf, *plain, "--sink", SINK1, "--revision", "0"])
        cases.append([leaf, *plain, "--sink", SINK1, "--revision", "1", "--revision", "2"])
    init = ["init", "--store", str(absent), "--instance", "a"]
    cases += [
        [*init, "--bind", "feed"], [*init, "--bind", "feed=local-sink-1"], [*init, "--bind", "feed=local-sink-3,skip"],
        [*init, "--bind", "feed=local-sink-1,Skip"], [*init, "--bind", "=local-sink-1,skip"],
        [*init, "--bind", "feed=local-sink-1,skip,queue"], [*init, "--bind", "bad id=local-sink-1,skip"],
        [*init, "--bind", "--bind"],
    ]
    seventeen = []
    for i in range(17):
        seventeen += ["--bind", f"s{i:02d}=local-sink-1,skip"]
    cases.append([*init, *seventeen])
    before = sorted(p.name for p in ledger.dir.iterdir())
    for args in cases:
        res = ledger.run(*args)
        check(res.code == 2 and res.out == "" and res.err.startswith("noko: error: usage\n"), f"usage {args[:3]}...: {res!r}")
    check(not absent.exists(), "a usage error never creates a store")
    check(sorted(p.name for p in ledger.dir.iterdir()) == before, "usage errors touch nothing in the working directory")
    for args in (["--help"], ["-h"], ["reconcile", "--help"], ["reconcile", "-h"], ["init", "--help"], ["deliver", "-h"], ["ack", "--help"]):
        res = ledger.run(*args)
        check(res.code == 0 and "noko events" in res.out and res.err == "", f"help {args}: {res!r}")
    listing = ledger.run("--help").out
    check("reconcile" in listing, "events help lists the reconcile command")
    check("--action" in ledger.run("reconcile", "--help").out, "reconcile help names its action flag")
    check(not absent.exists(), "help never creates a store")
    # Well formed but invalid values are refusals that still create nothing.
    dup = ledger.run("init", "--store", str(absent), "--instance", "a", "--bind", "feed=local-sink-1,skip", "--bind", "feed=local-sink-2,queue")
    check(dup.code == 2 and not absent.exists(), f"duplicate sources are refused before creation: {dup!r}")


def init_cases(binary):
    ledger = Ledger(binary, "init")
    ledger.root.mkdir(mode=0o700)
    res = ledger.run(*ledger.argv("init"), "--bind", "feed=local-sink-1,skip")
    check(res.code == 0 and res.j == {"ok": True, "op": "init", "format": "bound"}, f"bound init: {res!r}")
    check(ledger.names(1) == [] and not ledger.sink_dir(2).exists(), "only the sink a source uses is created")
    for sub in (ledger.root, ledger.root / "sink", ledger.sink_dir(1), ledger.root / "inbox"):
        check(os.stat(sub).st_mode & 0o777 == 0o700, f"{sub.name} is private")
    check(os.stat(ledger.root / "events.db").st_mode & 0o777 == 0o600, "database is private")
    refused(ledger.run(*ledger.argv("init"), "--bind", "feed=local-sink-1,skip"), "a second init", "unsafe_store")
    refused(ledger.run(*ledger.argv("init")), "plain init over a bound store", "unsafe_store")
    both = new_store(binary, "init-two-sinks")
    check(both.sink_dir(1).is_dir() and both.sink_dir(2).is_dir(), "each used sink has its own directory")
    check(os.stat(both.sink_dir(1)).st_ino != os.stat(both.sink_dir(2)).st_ino, "the sink directories are distinct")
    stray, _ = both.recv("nobody", "e1", 1)
    refused(stray, "an unbound source", "unbound_source")
    plain = Ledger(binary, "init-plain")
    plain.root.mkdir(mode=0o700)
    res = plain.run(*plain.argv("init"))
    check(res.code == 0 and res.j == {"ok": True, "op": "init"}, f"plain init stays version 1: {res!r}")
    refused(plain.run(*plain.argv("init"), "--bind", "feed=local-sink-1,skip"), "bind over an existing store", "unsafe_store")


def legacy_cases(binary):
    ledger = Ledger(binary, "legacy")
    ledger.root.mkdir(mode=0o700)
    ok(ledger.run(*ledger.argv("init")), "v1 init")
    res, ev = ledger.recv("feed", "e1", 1, "hello")
    ok(res, "v1 receive", phase="pending")
    check("revision" not in res.j and "sink" not in res.j and "generation" not in res.j, "v1 results carry no v2 fields")
    refused(ledger.deliver(ev, 1), "v2 deliver on a v1 store", "unsupported")
    refused(ledger.ack(ev, 1), "v2 ack on a v1 store", "unsupported")
    d = ok(ledger.deliver_v1(ev), "v1 deliver", phase="issued", published=True)
    check("revision" not in d, "v1 deliver has no revision")
    want = (f"noko-delivery 1\ntoken {ev.token}\ninstance local\nsource feed\nevent e1\ncursor 1\nlength 5\nhello").encode()
    check(ledger.root.joinpath("sink", ev.token).read_bytes() == want, "the v1 frame bytes are unchanged")
    check(sorted(p.name for p in (ledger.root / "sink").iterdir()) == [ev.token], "v1 keeps sink/<token> and no v2 directory")
    before = ledger.tree()
    refused(ledger.reconcile(ev, 1, "retry"), "v1 reconcile retry", "unsupported")
    refused(ledger.reconcile(ev, 1, "quarantine"), "v1 reconcile quarantine", "unsupported")
    bad = Ev("feed", "e1", 1, "f" * 32)
    refused(ledger.reconcile(bad, 1, "retry"), "v1 reconcile with a wrong token", "wrong_token")
    ok(ledger.replay(ev), "v1 replay", phase="issued")
    check(ledger.tree() == before, "v1 replay and refused reconciliation wrote nothing")
    a = ok(ledger.ack_v1(ev), "v1 ack", phase="confirmed", committed=1)
    check(isinstance(a.get("receipt"), int), "v1 receipt")
    check(ledger.replay(ev).j.get("committed") == 1, "v1 reopen")
    # An uncertain v1 attempt has no durable pre-effect record and is never inferred.
    lost = Ledger(FAULT, "legacy-lost")
    lost.root.mkdir(mode=0o700)
    ok(lost.run(*lost.argv("init")), "v1 init for loss")
    _, e2 = lost.recv("feed", "e1", 1, "hello")
    check(lost.deliver_v1(e2, env={"NOKO_EVENTS_FAULT": "crash@stage-written"}).code == FAULT_EXIT, "v1 crash after issue")
    refused(lost.deliver_v1(e2), "v1 restart deliver", "uncertain")
    refused(lost.reconcile(e2, 1, "retry"), "v1 reconcile of an uncertain event", "unsupported")
    refused(lost.reconcile(e2, 1, "quarantine"), "v1 quarantine of an uncertain event", "unsupported")
    check(lost.replay(e2).j.get("phase") == "uncertain", "v1 stays uncertain")


def cycle_cases(binary, label):
    ledger, ev = pending(binary, f"cycle-{label}")
    refused(ledger.deliver_v1(ev), "v1 deliver on a v2 store", "unsupported")
    refused(ledger.ack_v1(ev), "v1 ack on a v2 store", "unsupported")
    refused(ledger.deliver(ev, 5), "stale revision", "stale_revision", phase="pending", revision=1)
    refused(ledger.deliver(ev, 1, sink=SINK2), "wrong sink", "wrong_sink", phase="pending")
    refused(ledger.deliver(ev, 1, sink="bad sink"), "invalid sink", "invalid_input", code=2)
    refused(ledger.deliver(Ev("feed", "e1", 1, "0" * 32), 1), "wrong token", "wrong_token")
    refused(ledger.deliver(Ev("feed", "e1", 2, ev.token), 1), "wrong cursor", "wrong_cursor")
    refused(ledger.ack(ev, 1), "ack before delivery", "not_issued")
    check(ledger.names() == [], "refusals publish nothing")
    d = ok(ledger.deliver(ev, 1), "deliver", phase="issued", published=True, armed=True, outcome="published", generation=1, revision=4, sink=SINK1)
    check(d.get("fault") is None and d.get("quarantined") is False and d.get("waiting") is False, "deliver result flags")
    check(ledger.names() == [ev.token], f"one final leaf and no stage: {ledger.names()}")
    ledger.observe(ev)
    body = ledger.final(ev).read_bytes()
    check(body == frame_text(ledger, ev, 1), "the final leaf is the exact version 2 frame")
    check(os.stat(ledger.final(ev)).st_mode & 0o777 == 0o600 and os.stat(ledger.final(ev)).st_nlink == 1, "private single-link final")
    again = ok(ledger.deliver(ev, 4), "deliver repeat", duplicate=True, generation=1, revision=4)
    ok(ledger.deliver(ev, 1), "deliver repeat with an older revision", duplicate=True)
    check(ledger.names() == [ev.token] and len(again) > 0, "repeats publish nothing more")
    before = ledger.tree()
    ok(ledger.replay(ev), "replay", phase="issued", revision=4, armed=True)
    check(ledger.tree() == before, "replay writes nothing")
    k = ok(ledger.ack(ev, 4), "ack", phase="confirmed", committed=1, revision=5, generation=1)
    check(isinstance(k.get("receipt"), int), "ack receipt")
    k2 = ok(ledger.ack(ev, 4), "ack repeat", duplicate=True, phase="confirmed")
    check(k2.get("receipt") == k.get("receipt"), "ack repeat keeps the receipt")
    ok(ledger.deliver(ev, 4), "deliver after confirm", duplicate=True, phase="confirmed")
    ok(ledger.recv("feed", "e1", 1, "hello")[0], "receive duplicate after confirm", duplicate=True, phase="confirmed")
    refused(ledger.recv("feed", "e1", 1, "HELLO")[0], "altered payload after confirm", "conflict")
    check(len(ledger.inodes) == 1, f"exactly one link was ever made: {len(ledger.inodes)}")
    # Another store never shares a store identity or a token.
    other, oev = pending(binary, f"cycle-other-{label}")
    ok(other.deliver(oev, 1), "other deliver")
    other_body = other.final(oev).read_bytes()
    check(other_body.split(b"\n")[1] != body.split(b"\n")[1], "frames bind distinct store identities")
    check(oev.token != ev.token, "tokens differ between stores")
    # A swapped frame from another store is never evidence.
    victim, vev = pending(binary, f"cycle-swap-{label}")
    ok(victim.deliver(vev, 1), "swap deliver")
    victim.final(vev).write_bytes(other_body)
    os.chmod(victim.final(vev), 0o600)
    refused(victim.ack(vev, 4), "a swapped frame", "evidence_mismatch")
    check(victim.replay(vev).j.get("committed") == 0, "swapped frame did not move the cursor")


def policy_cases(binary):
    ledger = new_store(binary, "policy")
    _, a = ledger.recv("feed", "e1", 1, "a")
    refused(ledger.recv("feed", "e2", 2, "b")[0], "skip overlap", "overlap")
    refused(ledger.recv("feed", "e2", 1, "b")[0], "occupied position", "conflict")
    refused(ledger.recv("feed", "e1", 2, "a")[0], "moved position", "conflict")
    ok(ledger.recv("feed", "e1", 1, "a")[0], "exact duplicate", duplicate=True)
    _, q1 = ledger.recv("queue", "q1", 1, "one")
    refused(ledger.recv("queue", "q3", 3, "x")[0], "queue gap", "gap")
    res, q2 = ledger.recv("queue", "q2", 2, "two")
    ok(res, "queue waiter", waiting=True, revision=1, phase="pending")
    ok(ledger.recv("queue", "q2", 2, "two")[0], "waiter duplicate", duplicate=True, waiting=True)
    refused(ledger.recv("queue", "q3", 3, "x")[0], "queue saturation", "overlap")
    refused(ledger.deliver(q2, 1), "waiter deliver", "not_head")
    refused(ledger.ack(q2, 1), "waiter ack", "not_head")
    refused(ledger.reconcile(q2, 1, "retry"), "waiter reconcile", "not_issued")
    d = ok(ledger.deliver(q1, 1), "head deliver", phase="issued")
    ok(ledger.ack(q1, d["revision"]), "head ack", phase="confirmed", committed=1)
    ok(ledger.replay(q2), "waiter promoted", waiting=False, revision=2, phase="pending")
    ok(ledger.recv("queue", "q3", 3, "three")[0], "next waiter", waiting=True)
    ok(ledger.deliver(q2, 2), "promoted head deliver", phase="issued")
    # Sources are independent and may reuse event IDs and positions.
    res, o = ledger.recv("other", "e1", 1, "a")
    ok(res, "other source", sink=SINK2, committed=0)
    check(o.token != a.token, "tokens differ across sources")
    ok(ledger.deliver(o, 1, sink=SINK2), "other deliver on its own sink", phase="issued")
    check(ledger.names(2) == [o.token] and ledger.names(1) == sorted([q1.token, q2.token]),
          f"sink directories stay separate {ledger.names(1)} {ledger.names(2)}")
    refused(ledger.deliver(a, 1, sink=SINK2), "a feed event through the other sink", "wrong_sink")
    check(ledger.names(2) == [o.token], "the wrong sink received nothing")


def permission_cases(binary):
    # Loosened root, loosened sink, extra entry, substituted and missing sink, loosened database.
    ledger, ev = pending(binary, "perm-root")
    os.chmod(ledger.root, 0o755)
    for res in (ledger.replay(ev), ledger.deliver(ev, 1), ledger.reconcile(ev, 1, "retry")):
        check(res.code == 1 and res.j.get("error") == "unsafe_store", f"loosened root: {res!r}")
    os.chmod(ledger.root, 0o770)
    check(ledger.replay(ev).j.get("error") == "unsafe_store", "group access is refused")
    os.chmod(ledger.root, 0o700)
    ok(ledger.replay(ev), "restored root works")

    ledger, ev = pending(binary, "perm-sink")
    os.chmod(ledger.sink_dir(1), 0o755)
    refused(ledger.deliver(ev, 1), "loosened sink", "unsafe_store")
    os.chmod(ledger.sink_dir(1), 0o700)
    check(ledger.names() == [] and ledger.replay(ev).j.get("revision") == 1, "a refused loosened sink issued nothing")
    ok(ledger.deliver(ev, 1), "restored sink works", phase="issued")

    ledger, ev = pending(binary, "perm-swap")
    moved = ledger.root / "sink" / "old"
    ledger.sink_dir(1).rename(moved)
    ledger.sink_dir(1).mkdir(mode=0o700)
    refused(ledger.deliver(ev, 1), "substituted sink directory", "unsafe_store")
    check(ledger.names() == [] and list(moved.iterdir()) == [], "nothing was written to either directory")
    check(ledger.replay(ev).j.get("revision") == 1, "substitution issued nothing")

    ledger, ev = pending(binary, "perm-link")
    moved = ledger.root / "sink" / "real"
    ledger.sink_dir(1).rename(moved)
    ledger.sink_dir(1).symlink_to(moved)
    refused(ledger.deliver(ev, 1), "symlinked sink directory", "unsafe_store")
    check(list(moved.iterdir()) == [], "nothing was written through the link")

    ledger, ev = pending(binary, "perm-missing")
    ledger.sink_dir(1).rmdir()
    refused(ledger.deliver(ev, 1), "missing sink directory", "missing_store")
    check(not ledger.sink_dir(1).exists(), "a missing sink directory is not recreated")

    ledger, ev = pending(binary, "perm-extra")
    (ledger.root / "stray").write_bytes(b"x")
    refused(ledger.replay(ev), "foreign root entry", "unsafe_store")
    refused(ledger.deliver(ev, 1), "foreign root entry deliver", "unsafe_store")

    ledger, ev = pending(binary, "perm-db")
    os.chmod(ledger.root / "events.db", 0o644)
    refused(ledger.replay(ev), "loosened database", "unsafe_store")
    refused(ledger.deliver(ev, 1), "loosened database deliver", "unsafe_store")

    ledger, ev = pending(binary, "perm-relative")
    res = ledger.run("replay", "--store", "relative/store", "--instance", INSTANCE, "--source", "feed", "--event", "e1")
    check(res.code == 1 and res.j.get("error") == "unsafe_store", f"relative store path: {res!r}")
    res = ledger.run("replay", "--store", str(ledger.dir / "missing"), "--instance", INSTANCE, "--source", "feed", "--event", "e1")
    check(res.code == 1 and res.j.get("error") == "missing_store", f"missing store: {res!r}")
    wrong = ledger.run("replay", "--store", str(ledger.root), "--instance", "wrong", "--source", "feed", "--event", "e1")
    check(wrong.code == 1 and wrong.j.get("error") == "wrong_instance", f"wrong instance: {wrong!r}")

    # Every created object stays private after a full cycle.
    ledger, ev = pending(binary, "perm-modes")
    d = ok(ledger.deliver(ev, 1), "modes deliver")
    ok(ledger.ack(ev, d["revision"]), "modes ack")
    for p in [ledger.root, *ledger.root.rglob("*")]:
        check(os.stat(p).st_mode & 0o077 == 0, f"{p.relative_to(ledger.root) if p != ledger.root else '.'} is private")
    # A group and other writable parent is refused.
    shared = Ledger(binary, "perm-parent")
    parent = shared.dir / "shared"
    parent.mkdir(mode=0o700)
    os.chmod(parent, 0o777)
    shared.root = parent / "store"
    shared.root.mkdir(mode=0o700)
    check(shared.init().code != 0 and not (shared.root / "events.db").exists(), "a writable parent is refused before any database exists")
    os.chmod(parent, 0o700)


def corruption_cases(binary):
    statements = [
        ("cursor", "UPDATE sources SET cursor=1", "corrupt"),
        ("armed", "UPDATE attempts SET armed=0", "corrupt"),
        ("outcome", "UPDATE attempts SET outcome=0", "corrupt"),
        ("closed", "UPDATE attempts SET closed=0", "corrupt"),
        ("history", "DELETE FROM attempts", "corrupt"),
        ("generation", "UPDATE events SET generation=7", "corrupt"),
        ("quarantine", "UPDATE events SET quarantined=1", "corrupt"),
        ("published", "UPDATE events SET published=0", "corrupt"),
        ("phase", "UPDATE events SET phase=3", "corrupt"),
        ("receipt", "INSERT INTO receipts(row_id,generation,sink) VALUES(1,1,'local-sink-1')", "corrupt"),
        ("binding", "UPDATE bindings SET sink='local-sink-2' WHERE source='feed'", "corrupt"),
        ("pin", "DELETE FROM sinks WHERE sink='local-sink-2'", "corrupt"),
        ("authority", "UPDATE meta SET authority=x'00'", "corrupt"),
        ("extra-table", "CREATE TABLE extra(x)", "corrupt"),
        ("view", "CREATE VIEW stray AS SELECT 1", "corrupt"),
        ("application", "PRAGMA application_id=7", "corrupt"),
        ("decision", "INSERT INTO reconciliations(row_id,input_revision,action,sink,token,position,evidence,result_revision) "
                     "VALUES(1,2,0,'local-sink-1','00000000000000000000000000000000',1,0,3)", "corrupt"),
        ("mixed-format", "UPDATE meta SET version=1", "corrupt"),
        ("unsupported-version", "UPDATE meta SET version=3", "unsupported"),
    ]
    for name, sql, slug in statements:
        ledger, ev = pending(binary, f"corrupt-{name}")
        d = ok(ledger.deliver(ev, 1), f"corrupt {name}: deliver")
        ledger.damage(sql)
        rev = d["revision"]
        refused(ledger.replay(ev), f"corrupt {name}: replay", slug)
        refused(ledger.ack(ev, rev), f"corrupt {name}: ack", slug)
        refused(ledger.deliver(ev, rev), f"corrupt {name}: deliver", slug)
        refused(ledger.reconcile(ev, rev, "retry"), f"corrupt {name}: reconcile", slug)
        refused(ledger.recv("other", "e1", 1)[0], f"corrupt {name}: receive", slug)
        check(ledger.names() == [ev.token], f"corrupt {name}: the sink is untouched")

    # Damaged and foreign files are refused and never recreated.
    images = {"empty": b"", "header-only": b"SQLite format 3\x00", "text": b"this is not a database at all, only text" * 4}
    for name, image in images.items():
        ledger, ev = pending(binary, f"file-{name}")
        (ledger.root / "events.db").write_bytes(image)
        for res in (ledger.replay(ev), ledger.deliver(ev, 1), ledger.reconcile(ev, 1, "retry")):
            check(res.code == 1 and res.j.get("ok") is False and res.j.get("error") in ("corrupt", "storage_failure", "unsafe_store"), f"damaged {name}: {res!r}")
        check(ledger.names() == [], f"damaged {name}: nothing was published")
        check((ledger.root / "events.db").read_bytes() == image or name in ("empty", "header-only"), f"damaged {name}: not rewritten")

    # Truncated, altered and swapped evidence are mismatch. A stray extra link is unknown.
    for how in ("truncated", "altered", "trailing", "empty-file", "loose-mode"):
        ledger, ev = pending(binary, f"evidence-{how}")
        ok(ledger.deliver(ev, 1), f"evidence {how}: deliver")
        body = ledger.final(ev).read_bytes()
        mode = 0o600
        if how == "truncated":
            body = body[:-1]
        elif how == "altered":
            body = body[:-1] + bytes([body[-1] ^ 1])
        elif how == "trailing":
            body += b"x"
        elif how == "empty-file":
            body = b""
        else:
            mode = 0o644
        ledger.final(ev).write_bytes(body)
        os.chmod(ledger.final(ev), mode)
        refused(ledger.ack(ev, 4), f"evidence {how}", "evidence_mismatch")
        check(ledger.replay(ev).j.get("committed") == 0, f"evidence {how}: cursor unchanged")
        check(ledger.final(ev).read_bytes() == body, f"evidence {how}: bytes preserved")
    ledger, ev = pending(binary, "evidence-deleted")
    ok(ledger.deliver(ev, 1), "deleted: deliver")
    ledger.observe(ev)
    ledger.final(ev).unlink()
    refused(ledger.ack(ev, 4), "deleted final", "evidence_missing")
    check(ledger.replay(ev).j.get("phase") == "issued", "deleted evidence stays issued")
    d = ledger.deliver(ev, 4)
    check(d.j.get("duplicate") is True and ledger.names() == [], "a published mark is never re-published after deletion")


def overflow_cases(binary):
    ledger, ev = pending(binary, "overflow")
    for rev in (str(MAX_I64 + 1), "99999999999999999999"):
        res = ledger.run(*ledger.argv("deliver", ev, token=ev.token, sink=SINK1, revision=rev))
        check(res.code == 2, f"revision {rev} is a usage error")
        res = ledger.run(*ledger.argv("receive", Ev("feed", "e9", int(rev)), file="x.env"))
        check(res.code == 2, f"cursor {rev} is a usage error")
    refused(ledger.recv("other", "far", MAX_I64)[0], "position at the signed limit", "gap")
    ledger.damage(f"UPDATE events SET revision={MAX_I64 - 4}")
    refused(ledger.deliver(ev, MAX_I64 - 4), "no room for three increments", "exhausted")
    check(ledger.names() == [] and ledger.db("SELECT count(*) FROM attempts") == [(0,)], "exhaustion issued nothing")
    ledger.damage(f"UPDATE events SET revision={MAX_I64 - 5}")
    ok(ledger.deliver(ev, MAX_I64 - 5), "exactly enough room", phase="issued", revision=MAX_I64 - 2)
    ledger, ev = pending(binary, "overflow-generation")
    ledger.damage(f"UPDATE meta SET next_generation={MAX_I64}")
    refused(ledger.deliver(ev, 1), "generation counter at the limit", "corrupt")
    check(ledger.names() == [], "generation exhaustion published nothing")
    ledger = new_store(binary, "overflow-row")
    ledger.damage(f"UPDATE meta SET next_row={MAX_I64}")
    refused(ledger.recv("feed", "e1", 1)[0], "row counter at the limit", "corrupt")
    check(ledger.db("SELECT count(*) FROM events") == [(0,)], "row exhaustion stored nothing")


def inert_controls(binary, label):
    # The shipped executables never read a fault control.
    for point in ("receive-write", "issue-committed", "arm-committed", "publish-linked", "mark-committed", "reconcile-committed", "ack-committed"):
        ledger, ev = pending(binary, f"inert-{label}-{point}")
        env = {"NOKO_EVENTS_FAULT": f"crash@{point}", "NOKO_EVENTS_BARRIER": str(ledger.barrier)}
        d = ledger.deliver(ev, 1, env=env)
        ok(d, f"{label}: deliver ignores crash@{point}", phase="issued")
        k = ledger.ack(ev, d.j.get("revision", 0), env=env)
        ok(k, f"{label}: ack ignores crash@{point}", phase="confirmed")
        res, _ = ledger.recv("other", "e1", 1, env=env)
        ok(res, f"{label}: receive ignores crash@{point}")
    ledger, ev = pending(binary, f"inert-{label}-hold")
    start = time.monotonic()
    ok(ledger.deliver(ev, 1, env={"NOKO_EVENTS_FAULT": "hold@issue-committed", "NOKO_EVENTS_BARRIER": str(ledger.barrier)}), f"{label}: hold is ignored")
    check(time.monotonic() - start < 20 and not any(ledger.barrier.iterdir()), f"{label}: no barrier file is ever written")


# Fault-build cases

def crash_state(point):
    """What each deliver fault point leaves, and the class of recovery that follows."""
    table = {
        "issue-before": ("pending", 1, False),
        "issue-write": ("pending", 1, True),
        "issue-committed": ("clean", 2, False),
        "stage-written": ("stage", 2, False),
        "arm-before": ("stage", 2, False),
        "arm-write": ("stage", 2, True),
        "arm-committed": ("armed-stage", 3, False),
        "link-before": ("armed-stage", 3, False),
        "publish-linked": ("linked", 3, False),
        "publish-synced": ("final", 3, False),
        "mark-before": ("final", 3, False),
        "mark-committed": ("published", 4, False),
    }
    return table[point]


def crash_cases():
    for point in ("issue-before", "issue-write", "issue-committed", "stage-written", "arm-before", "arm-write", "arm-committed",
                  "link-before", "publish-linked", "publish-synced", "mark-before", "mark-committed"):
        klass, rev, journal = crash_state(point)
        ledger, ev = pending(FAULT, f"crash-{point}")
        res = ledger.deliver(ev, 1, env={"NOKO_EVENTS_FAULT": f"crash@{point}"})
        check(res.code == FAULT_EXIT and res.out == "", f"crash at {point}: {res!r}")
        ledger.observe(ev)
        token, stage = ev.token, f".stage-{ev.token}"
        want_names = {"pending": [], "clean": [], "stage": [stage], "armed-stage": [stage], "linked": sorted([token, stage]),
                      "final": [token], "published": [token]}[klass]
        check(ledger.names() == want_names, f"{point}: sink holds {ledger.names()}, want {want_names}")
        check((ledger.root / "events.db-journal").exists() == journal, f"{point}: journal presence")
        before = ledger.tree()
        if journal:
            refused(ledger.replay(ev), f"{point}: replay before recovery", "unsafe_store")
            check(ledger.tree() == before, f"{point}: refused replay wrote nothing")
            refused(ledger.deliver(Ev("feed", "e1", 1, "f" * 32), rev), f"{point}: a wrong token cannot recover", "wrong_token")
        else:
            expect_phase = {"pending": "pending", "published": "issued"}.get(klass, "issued")
            j = ok(ledger.replay(ev), f"{point}: replay after the crash", phase=expect_phase, revision=rev,
                   armed=klass in ("armed-stage", "linked", "final", "published"), published=klass == "published")
            check(ledger.tree() == before and len(j) > 0, f"{point}: replay is read only")
        recover_crash(ledger, ev, point, klass, rev)
        ledger.observe(ev)
        check(len(ledger.inodes) <= 1, f"{point}: at most one link was ever made, saw {len(ledger.inodes)}")
        attempts = ledger.db("SELECT count(*) FROM attempts WHERE outcome=1")
        check(attempts in ([(0,)], [(1,)], None), f"{point}: at most one published attempt, saw {attempts}")


def recover_crash(ledger, ev, point, klass, rev):
    token, stage = ev.token, f".stage-{ev.token}"
    if klass == "pending":
        ok(ledger.deliver(ev, rev), f"{point}: deliver after the crash issues once", phase="issued", published=True, generation=1, revision=4)
        check(ledger.names() == [token], f"{point}: one publication")
        ok(ledger.ack(ev, 4), f"{point}: ack", phase="confirmed", committed=1)
        return
    if klass == "published":
        ok(ledger.deliver(ev, rev), f"{point}: repeat is the stored result", duplicate=True, phase="issued", published=True)
        ok(ledger.ack(ev, rev), f"{point}: ack", phase="confirmed", committed=1)
        check(ledger.names() == [token], f"{point}: one publication")
        return
    lost = refused(ledger.deliver(ev, rev), f"{point}: the next writer classifies the abandoned issue", "uncertain",
                   phase="uncertain", revision=rev + 1, fault="owner_lost")
    check(lost.get("outcome") == "uncertain", f"{point}: outcome {lost.get('outcome')}")
    now = rev + 1
    refused(ledger.deliver(ev, now), f"{point}: an uncertain event never publishes again", "uncertain", revision=now)
    if klass == "clean":
        refused(ledger.ack(ev, now), f"{point}: no evidence", "evidence_missing")
        grant = ok(ledger.reconcile(ev, now, "retry"), f"{point}: retry is granted", phase="pending", action="retry", evidence="missing",
                   input_revision=now, result_revision=now + 1)
        check(ledger.names() == [] and grant.get("committed") == 0, f"{point}: the grant sent nothing")
        ok(ledger.reconcile(ev, now, "retry"), f"{point}: exact repeat", duplicate=True, result_revision=now + 1)
        refused(ledger.reconcile(ev, now, "quarantine"), f"{point}: a changed request", "conflict")
        refused(ledger.deliver(ev, now), f"{point}: the old revision cannot publish", "stale_revision")
        d = ok(ledger.deliver(ev, now + 1), f"{point}: a separate deliver issues a fresh generation", phase="issued", published=True, generation=2)
        ok(ledger.deliver(ev, now + 1), f"{point}: racing repeat sends nothing", duplicate=True, generation=2)
        ok(ledger.reconcile(ev, now, "retry"), f"{point}: the historical result survives progress", duplicate=True, result_revision=now + 1)
        ok(ledger.ack(ev, d["revision"]), f"{point}: ack", phase="confirmed", committed=1, generation=2)
        check(ledger.names() == [token], f"{point}: one publication after the retry")
        return
    # Every armed, staged or linked cut stays unresolved.
    refused(ledger.reconcile(ev, now, "retry"), f"{point}: retry stays refused", "uncertain", phase="uncertain", revision=now)
    refused(ledger.reconcile(ev, now, "quarantine"), f"{point}: quarantine of unknown evidence", "uncertain", phase="uncertain", revision=now)
    refused(ledger.reconcile(ev, now - 1, "retry"), f"{point}: stale authority", "stale_revision")
    if klass in ("stage", "armed-stage"):
        data = ledger.stage(ev).read_bytes()
        refused(ledger.ack(ev, now), f"{point}: a staged file is no receipt", "evidence_missing")
        check(ledger.names() == [stage] and ledger.stage(ev).read_bytes() == data, f"{point}: the stage is untouched")
        check(ledger.replay(ev).j.get("committed") == 0 and ledger.replay(ev).j.get("phase") == "uncertain", f"{point}: still unresolved")
        return
    frame = ledger.final(ev).read_bytes()
    ok(ledger.ack(ev, now), f"{point}: ack of a durable armed final", phase="confirmed", committed=1)
    check(ledger.names() == [token] and ledger.final(ev).read_bytes() == frame, f"{point}: only the staging name was removed")


def reconcile_crash_cases():
    # A crash before the decision commits changes nothing. A crash after it keeps the decision.
    for point in ("reconcile-write", "reconcile-committed"):
        ledger2, ev2 = pending(FAULT, f"reconcile-crash-{point}")
        check(ledger2.deliver(ev2, 1, env={"NOKO_EVENTS_FAULT": "crash@issue-committed"}).code == FAULT_EXIT, f"{point}: setup crash")
        refused(ledger2.deliver(ev2, 2), f"{point}: setup classification", "uncertain", revision=3)
        res = ledger2.reconcile(ev2, 3, "retry", env={"NOKO_EVENTS_FAULT": f"crash@{point}"})
        check(res.code == FAULT_EXIT, f"{point}: crash exit {res!r}")
        if point == "reconcile-write":
            check((ledger2.root / "events.db-journal").exists(), f"{point}: hot journal")
            # reconcile opens the store read only first, so a hot journal needs a writing
            # command before it can proceed. Either result is acceptable, a double grant is not.
            first = ledger2.reconcile(ev2, 3, "retry")
            if first.code != 0:
                check(first.j.get("error") == "unsafe_store", f"{point}: blocked only by the journal {first!r}")
                print(f"note: {point}: reconcile is refused with unsafe_store until a writing command recovers the journal", flush=True)
                refused(ledger2.deliver(ev2, 3), f"{point}: recovery through an authorized writer", "uncertain", revision=3)
                ok(ledger2.reconcile(ev2, 3, "retry"), f"{point}: retry after recovery", phase="pending", result_revision=4)
            else:
                ok(first, f"{point}: retry", phase="pending", result_revision=4)
            check(ledger2.db("SELECT count(*) FROM reconciliations") == [(1,)], f"{point}: exactly one decision")
        else:
            ok(ledger2.replay(ev2), f"{point}: the decision committed", phase="pending", revision=4)
            ok(ledger2.reconcile(ev2, 3, "retry"), f"{point}: a lost reply is recovered by an exact repeat", duplicate=True, phase="pending",
               result_revision=4, evidence="missing")
            check(ledger2.db("SELECT count(*) FROM reconciliations") == [(1,)], f"{point}: exactly one decision")
        check(ledger2.names() == [], f"{point}: nothing was sent")
        d = ok(ledger2.deliver(ev2, 4), f"{point}: a separate deliver issues generation two", phase="issued", generation=2)
        ledger2.observe(ev2)
        check(len(ledger2.inodes) == 1, f"{point}: one link")
        ok(ledger2.ack(ev2, d["revision"]), f"{point}: ack", phase="confirmed")
    for point in ("ack-verified", "ack-write", "ack-committed"):
        ledger, ev = pending(FAULT, f"ack-crash-{point}")
        d = ok(ledger.deliver(ev, 1), f"{point}: deliver")
        res = ledger.ack(ev, d["revision"], env={"NOKO_EVENTS_FAULT": f"crash@{point}"})
        check(res.code == FAULT_EXIT, f"{point}: crash exit {res!r}")
        if point == "ack-write":
            check((ledger.root / "events.db-journal").exists(), f"{point}: hot journal")
            refused(ledger.replay(ev), f"{point}: replay before recovery", "unsafe_store")
        k = ok(ledger.ack(ev, d["revision"]), f"{point}: restart ack", phase="confirmed", committed=1)
        k2 = ok(ledger.ack(ev, d["revision"]), f"{point}: repeat", duplicate=True)
        check(k.get("receipt") == k2.get("receipt"), f"{point}: one receipt")
        check(ledger.db("SELECT count(*) FROM receipts") == [(1,)] and ledger.names() == [ev.token], f"{point}: one receipt and one leaf")
    for point in ("receive-write", "receive-committed"):
        ledger = new_store(FAULT, f"recv-crash-{point}")
        res, _ = ledger.recv("feed", "e1", 1, env={"NOKO_EVENTS_FAULT": f"crash@{point}"})
        check(res.code == FAULT_EXIT, f"{point}: crash exit {res!r}")
        again, _ = ledger.recv("feed", "e1", 1)
        ok(again, f"{point}: restart receive", duplicate=point == "receive-committed", revision=1)


def arm_and_loss_cases():
    # Cancelled after arm: the stage is removed, nothing is linked, yet the history is armed.
    ledger, ev = pending(FAULT, "loss-cancel-armed")
    res = ledger.deliver(ev, 1, env={"NOKO_EVENTS_FAULT": "cancel@link-before"})
    j = refused(res, "cancel after arm", "uncertain", phase="uncertain", armed=True, revision=4, fault="cancelled")
    check(ledger.names() == [] and len(j) > 0, "cancel after arm removed the stage and linked nothing")
    refused(ledger.reconcile(ev, 4, "retry"), "armed loss is never retried", "uncertain")
    refused(ledger.ack(ev, 4), "armed loss has no receipt", "evidence_missing")
    sealed = ok(ledger.reconcile(ev, 4, "quarantine"), "armed loss with absent final is sealed", quarantined=True, evidence="missing", action="quarantine",
                input_revision=4, result_revision=5)
    check(sealed.get("phase") == "uncertain" and sealed.get("committed") == 0, "quarantine neither confirms nor advances")
    refused(ledger.deliver(ev, 5), "quarantined deliver", "quarantined")
    refused(ledger.ack(ev, 5), "quarantined ack", "quarantined")
    refused(ledger.reconcile(ev, 5, "retry"), "quarantined retry", "quarantined")
    ok(ledger.reconcile(ev, 4, "quarantine"), "quarantine repeat", duplicate=True, result_revision=5)
    refused(ledger.recv("feed", "e2", 2)[0], "quarantine blocks its source", "quarantined")
    res, other = ledger.recv("other", "e1", 1)
    ok(res, "another source still receives")
    d = ok(ledger.deliver(other, 1, sink=SINK2), "another source still delivers", phase="issued")
    ok(ledger.ack(other, d["revision"], sink=SINK2), "another source still confirms", phase="confirmed", committed=1)
    check(ledger.db("SELECT count(*) FROM attempts WHERE armed=1 AND outcome=2") == [(1,)], "the armed attempt is kept")

    # Cancelled after staging, before arm: provably unarmed, so retry is granted.
    ledger, ev = pending(FAULT, "loss-cancel-staged")
    refused(ledger.deliver(ev, 1, env={"NOKO_EVENTS_FAULT": "cancel@stage-written"}), "cancel after staging", "uncertain",
            phase="uncertain", armed=False, revision=3, fault="cancelled")
    check(ledger.names() == [], "the cancelled stage was removed")
    ok(ledger.reconcile(ev, 3, "retry"), "unarmed loss is retried", phase="pending", result_revision=4)
    d = ok(ledger.deliver(ev, 4), "fresh deliver after the grant", phase="issued", generation=2)
    ledger.observe(ev)
    check(len(ledger.inodes) == 1, "one link in total")
    ok(ledger.ack(ev, d["revision"]), "ack", phase="confirmed")

    # A deleted final after a real link is unresolved and only quarantine seals it.
    ledger, ev = pending(FAULT, "loss-deleted")
    check(ledger.deliver(ev, 1, env={"NOKO_EVENTS_FAULT": "crash@mark-before"}).code == FAULT_EXIT, "crash after sync, before the mark")
    ledger.observe(ev)
    ledger.final(ev).unlink()
    refused(ledger.deliver(ev, 3), "owner loss with a deleted final", "uncertain", revision=4)
    refused(ledger.reconcile(ev, 4, "retry"), "deleted final is not absence", "uncertain")
    refused(ledger.ack(ev, 4), "deleted final is no receipt", "evidence_missing")
    ok(ledger.reconcile(ev, 4, "quarantine"), "deleted final is sealed", quarantined=True, evidence="missing")
    check(len(ledger.inodes) == 1 and ledger.names() == [], "the one link made is counted although it was deleted")

    # A two-link crash is unknown until the extra link is gone.
    ledger, ev = pending(FAULT, "loss-two-link")
    check(ledger.deliver(ev, 1, env={"NOKO_EVENTS_FAULT": "crash@publish-synced"}).code == FAULT_EXIT, "crash after sync")
    os.link(ledger.final(ev), ledger.sink_dir(1) / "stray")
    refused(ledger.deliver(ev, 3), "two-link owner loss", "uncertain", revision=4)
    refused(ledger.ack(ev, 4), "two links are no evidence", "evidence_missing")
    refused(ledger.reconcile(ev, 4, "retry"), "two links are not absence", "uncertain")
    refused(ledger.reconcile(ev, 4, "quarantine"), "two links are not mismatch", "uncertain")
    (ledger.sink_dir(1) / "stray").unlink()
    ok(ledger.ack(ev, 4), "ack once the foreign link is gone", phase="confirmed")

    # A final that exists without a durable arm is an inconsistent history.
    ledger, ev = pending(FAULT, "loss-unarmed-final")
    check(ledger.deliver(ev, 1, env={"NOKO_EVENTS_FAULT": "crash@issue-committed"}).code == FAULT_EXIT, "crash before staging")
    refused(ledger.deliver(ev, 2), "classification", "uncertain", revision=3)
    check(not (ledger.sink_dir(1) / ev.token).exists(), "no final yet")
    (ledger.sink_dir(1) / ev.token).write_bytes(b"planted before any arm")
    os.chmod(ledger.sink_dir(1) / ev.token, 0o600)
    refused(ledger.ack(ev, 3), "an unarmed final is never evidence", "evidence_missing")
    refused(ledger.reconcile(ev, 3, "retry"), "a planted final is never absence", "uncertain")
    sealed = ok(ledger.reconcile(ev, 3, "quarantine"), "a planted final is a mismatch to seal", quarantined=True, evidence="mismatch")
    check(sealed.get("committed") == 0 and (ledger.sink_dir(1) / ev.token).read_bytes() == b"planted before any arm", "bytes preserved and cursor unmoved")


def race_cases():
    # Two retry calls: one grant, then one new issue and at most one effect.
    ledger, ev = pending(FAULT, "race-retry")
    check(ledger.deliver(ev, 1, env={"NOKO_EVENTS_FAULT": "crash@issue-committed"}).code == FAULT_EXIT, "setup crash")
    refused(ledger.deliver(ev, 2), "setup classification", "uncertain", revision=3)
    first = ledger.hold(ledger.reconcile_argv(ev, 3, "retry"), "reconcile-write")
    second = ledger.reconcile(ev, 3, "retry")
    check(second.code == 1 and second.j.get("error") == "busy", f"the second retry waits out the lock and is busy: {second!r}")
    third = ledger.deliver(ev, 3)
    check(third.code == 1 and third.j.get("error") == "busy", f"deliver is busy while a retry is committing: {third!r}")
    ledger.release("reconcile-write")
    won = Ledger.finish(first)
    ok(won, "the held retry commits", phase="pending", result_revision=4)
    ok(ledger.reconcile(ev, 3, "retry"), "the losing retry gets the stored decision", duplicate=True, result_revision=4)
    check(ledger.db("SELECT count(*) FROM reconciliations") == [(1,)], "one grant")
    a = ledger.hold(ledger.argv("deliver", ev, token=ev.token, sink=SINK1, revision=4), "issue-committed")
    b = ledger.deliver(ev, 4)
    check(b.code == 1 and b.j.get("error") == "busy", f"the racing deliver is busy: {b!r}")
    ledger.release("issue-committed")
    ok(Ledger.finish(a), "the first deliver publishes", phase="issued", published=True, generation=2)
    ok(ledger.deliver(ev, 4), "the racing deliver sees the stored result", duplicate=True, generation=2)
    ledger.observe(ev)
    check(len(ledger.inodes) == 1 and ledger.names() == [ev.token], "at most one effect")
    check(ledger.db("SELECT count(*) FROM attempts") == [(2,)] and ledger.db("SELECT count(*) FROM attempts WHERE outcome=1") == [(1,)], "one new issue")
    ok(ledger.ack(ev, 7), "ack", phase="confirmed", committed=1)

    # A live owner is hit by SIGKILL after arming. Stale authority is then rejected.
    ledger, ev = pending(FAULT, "race-kill")
    live = ledger.hold(ledger.argv("deliver", ev, token=ev.token, sink=SINK1, revision=1), "arm-committed")
    for res in (ledger.reconcile(ev, 3, "retry"), ledger.deliver(ev, 3), ledger.ack(ev, 3)):
        check(res.code == 1 and res.j.get("error") == "busy", f"a live owner blocks others: {res!r}")
    live.send_signal(signal.SIGKILL)
    Ledger.finish(live)
    check(ledger.names() == [f".stage-{ev.token}"], f"the killed owner left its stage {ledger.names()}")
    refused(ledger.reconcile(ev, 3, "retry"), "an issued event is not yet uncertain", "not_issued")
    refused(ledger.deliver(ev, 3), "the next writer classifies the loss", "uncertain", revision=4, armed=True, fault="owner_lost")
    refused(ledger.reconcile(ev, 3, "retry"), "the old revision is stale", "stale_revision")
    refused(ledger.reconcile(ev, 4, "retry"), "armed loss is unresolved", "uncertain")
    refused(ledger.ack(ev, 4), "no receipt", "evidence_missing")
    check(ledger.inodes == set() and not ledger.final(ev).exists(), "no final link was ever made")

    # A real SIGTERM while held after arming cancels before the link.
    ledger, ev = pending(FAULT, "race-term")
    live = ledger.hold(ledger.argv("deliver", ev, token=ev.token, sink=SINK1, revision=1), "arm-committed")
    live.send_signal(signal.SIGTERM)
    ledger.release("arm-committed")
    res = Ledger.finish(live)
    check(res.code == 1 and res.j.get("error") == "uncertain" and res.j.get("armed") is True, f"signalled deliver: {res!r}")
    check(ledger.names() == [] and not ledger.final(ev).exists(), "the signalled owner linked nothing")
    refused(ledger.reconcile(ev, 4, "retry"), "a signalled armed attempt is not retried", "uncertain")
    ok(ledger.reconcile(ev, 4, "quarantine"), "a signalled armed attempt may be sealed", quarantined=True)

    # Signal during a reconcile never grants half a decision.
    ledger, ev = pending(FAULT, "race-term-reconcile")
    check(ledger.deliver(ev, 1, env={"NOKO_EVENTS_FAULT": "crash@issue-committed"}).code == FAULT_EXIT, "setup crash")
    refused(ledger.deliver(ev, 2), "setup classification", "uncertain", revision=3)
    res = ledger.reconcile(ev, 3, "retry", env={"NOKO_EVENTS_FAULT": "cancel@reconcile-write"})
    check(res.code == 0 or res.j.get("error") in ("cancelled", "full"), f"cancel during reconcile: {res!r}")
    state = ledger.replay(ev).j
    check(state.get("phase") in ("pending", "uncertain") and ledger.names() == [], f"cancel during reconcile left {state.get('phase')}")


def failure_cases():
    # Full disk and cancellation at each write leave a state that one authorized writer resolves.
    expectations = {
        "issue-write": ("pending", None),
        "stage-written": ("clean", "retry"),
        "arm-before": ("clean", "retry"),
        "arm-write": ("clean", "retry"),
        "link-before": ("armed", "quarantine"),
        "mark-before": ("final", "ack"),
    }
    for point, (klass, route) in expectations.items():
        ledger, ev = pending(FAULT, f"full-{point}")
        res = ledger.deliver(ev, 1, env={"NOKO_EVENTS_FAULT": f"fail@{point}"})
        check(res.code == 1 and res.j.get("error") in ("full", "uncertain"), f"fail at {point}: {res!r}")
        state = ledger.replay(ev)
        ledger.observe(ev)
        if klass == "pending":
            ok(state, f"{point}: nothing was committed", phase="pending", revision=1)
            ok(ledger.deliver(ev, 1), f"{point}: the retry issues once", phase="issued", generation=1)
            continue
        j = ok(state, f"{point}: replay", phase="uncertain")
        rev = j["revision"]
        if route == "retry":
            check(ledger.names() == [], f"{point}: the failed stage was removed")
            ok(ledger.reconcile(ev, rev, "retry"), f"{point}: unarmed failure is retried", phase="pending", result_revision=rev + 1)
            ok(ledger.deliver(ev, rev + 1), f"{point}: fresh deliver", phase="issued", generation=2)
        elif route == "quarantine":
            check(j.get("armed") is True and ledger.names() == [], f"{point}: armed and unlinked")
            refused(ledger.reconcile(ev, rev, "retry"), f"{point}: armed failure is not retried", "uncertain")
            ok(ledger.reconcile(ev, rev, "quarantine"), f"{point}: sealed", quarantined=True)
        else:
            check(ledger.names() == [ev.token], f"{point}: the final leaf exists")
            ok(ledger.ack(ev, rev), f"{point}: ack of an uncertain published frame", phase="confirmed", committed=1)
        ledger.observe(ev)
        check(len(ledger.inodes) <= 1, f"{point}: at most one link")
    for leaf, point in (("receive", "receive-write"), ("ack", "ack-write"), ("reconcile", "reconcile-write")):
        ledger, ev = pending(FAULT, f"full-{leaf}")
        env = {"NOKO_EVENTS_FAULT": f"fail@{point}"}
        if leaf == "receive":
            res, _ = ledger.recv("other", "e1", 1, env=env)
            check(res.code == 1 and res.j.get("error") in ("full", "storage_failure"), f"{point}: {res!r}")
            check(ledger.replay(Ev("other", "e1", 1)).j.get("error") == "unknown_event", f"{point}: nothing stored")
        elif leaf == "ack":
            d = ok(ledger.deliver(ev, 1), "full ack: deliver")
            res = ledger.ack(ev, d["revision"], env=env)
            check(res.code == 1 and res.j.get("error") in ("full", "storage_failure"), f"{point}: {res!r}")
            check(ledger.replay(ev).j.get("committed") == 0, f"{point}: cursor unmoved")
            ok(ledger.ack(ev, d["revision"]), "full ack: the retry confirms", phase="confirmed")
        else:
            check(ledger.deliver(ev, 1, env={"NOKO_EVENTS_FAULT": "crash@issue-committed"}).code == FAULT_EXIT, "full reconcile: setup")
            refused(ledger.deliver(ev, 2), "full reconcile: classification", "uncertain", revision=3)
            res = ledger.reconcile(ev, 3, "retry", env=env)
            check(res.code == 1 and res.j.get("error") in ("full", "storage_failure"), f"{point}: {res!r}")
            ok(ledger.replay(ev), "full reconcile: nothing was granted", phase="uncertain", revision=3)
            check(ledger.db("SELECT count(*) FROM reconciliations") == [(0,)], f"{point}: no decision recorded")
            ok(ledger.reconcile(ev, 3, "retry"), "full reconcile: the retry grants", phase="pending")


def lost_reply_cases(binary, label):
    # The decision commits but stdout is gone. An exact repeat returns the stored result.
    ledger, ev = pending(binary, f"reply-{label}")
    r, w = os.pipe()
    os.close(r)
    try:
        res = ledger.deliver(ev, 1, stdout=w)
    finally:
        os.close(w)
    check(res.code == 1 and "writing the result failed" in res.err, f"lost deliver reply: {res!r}")
    ok(ledger.replay(ev), "the delivery committed", phase="issued", published=True, revision=4)
    ok(ledger.deliver(ev, 4), "deliver repeat", duplicate=True)
    r, w = os.pipe()
    os.close(r)
    try:
        res = ledger.ack(ev, 4, stdout=w)
    finally:
        os.close(w)
    check(res.code == 1, f"lost ack reply: {res!r}")
    ok(ledger.ack(ev, 4), "ack repeat", duplicate=True, phase="confirmed", committed=1)
    check(ledger.db("SELECT count(*) FROM receipts") in ([(1,)], None), "one receipt")
    if binary != FAULT:
        return
    ledger, ev = pending(FAULT, f"reply-reconcile-{label}")
    check(ledger.deliver(ev, 1, env={"NOKO_EVENTS_FAULT": "crash@issue-committed"}).code == FAULT_EXIT, "setup crash")
    refused(ledger.deliver(ev, 2), "setup classification", "uncertain", revision=3)
    r, w = os.pipe()
    os.close(r)
    try:
        res = ledger.reconcile(ev, 3, "retry", stdout=w)
    finally:
        os.close(w)
    check(res.code == 1, f"lost reconcile reply: {res!r}")
    ok(ledger.reconcile(ev, 3, "retry"), "reconcile repeat", duplicate=True, phase="pending", result_revision=4)
    check(ledger.db("SELECT count(*) FROM reconciliations") == [(1,)], "one decision")


def main():
    global DEBUG, SPEED, FAULT
    DEBUG, SPEED, FAULT = resolve_binaries()
    cases = []
    for label, binary in check_modes.given((("debug", DEBUG), ("speed", SPEED))):
        cases += [
            (usage_cases, binary), (init_cases, binary), (legacy_cases, binary), (cycle_cases, binary, label), (policy_cases, binary),
            (permission_cases, binary), (corruption_cases, binary), (overflow_cases, binary), (inert_controls, binary, label),
            (lost_reply_cases, binary, label),
        ]
    cases += [(lost_reply_cases, FAULT, "fault"), (cycle_cases, FAULT, "fault"), (crash_cases,), (reconcile_crash_cases,),
              (arm_and_loss_cases,), (race_cases,), (failure_cases,)]
    for fn, *args in cases:
        label = " ".join([fn.__name__, *(os.path.basename(str(a)) for a in args)])
        started = time.monotonic()
        before = len(failures)
        try:
            fn(*args)
        except Exception:
            failures.append(f"{label} raised")
            print(f"FAIL: {label} raised\n{traceback.format_exc()}", flush=True)
        print(f"{'ok  ' if len(failures) == before else 'FAIL'} {label} in {time.monotonic() - started:.1f}s", flush=True)
    if failures:
        print(f"\n{len(failures)} failures in {checked[0]} checks", flush=True)
        for f in failures:
            print(f"  {f}", flush=True)
        sys.exit(1)
    print(f"event reconcile native acceptance ok ({checked[0]} checks)")


main()
