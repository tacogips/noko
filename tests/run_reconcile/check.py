#!/usr/bin/env python3
"""Real multi-process acceptance for the version two reconcile contract.

usage: check.py ABSOLUTE_PATH_TO_NOKO ABSOLUTE_PATH_TO_CRASH_DRIVER

Every case runs the built binaries in separate processes against the offline
scripted Claude fixture (odin/flowrun/tests/claude_fixture.py). No network,
provider or credential is used. Expectations come from independent oracles:
the fixture's own launch records and pid files, SHA-256 computed here, and
byte snapshots of the private store. Synchronization uses fixture rendezvous
files and process exit. Crashes use the compile-time crash driver barriers
(odin/runhost/driver_darwin.odin) or a real SIGKILL of the host after the
fixture publishes its first effect. Production binaries have no
environment-controlled interruption hook.

Not expressible without a production seam, and covered by the runstore tests
instead, are disk full, storage loss and a lost acknowledgement after
selection (see docs/migration/noko-run-reconcile.md).
"""
import hashlib
import json
import os
import re
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

if len(sys.argv) != 3 or not all(os.path.isabs(a) for a in sys.argv[1:]):
    sys.exit("usage: check.py ABSOLUTE_PATH_TO_NOKO ABSOLUTE_PATH_TO_CRASH_DRIVER")
BIN, DRIVER = sys.argv[1], sys.argv[2]
ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "odin/runhost"))
from scratch import active_run  # noqa: E402

WORK = Path(os.path.realpath(tempfile.mkdtemp(prefix="run-reconcile-", dir=active_run() or (ROOT / ".raven").resolve(strict=True))))
ENV = {"PATH": "/usr/bin:/bin"}
HEX64 = re.compile(r"[0-9a-f]{64}")
FIXTURE = (ROOT / "odin/flowrun/tests/claude_fixture.py").read_text()

failures = []
checked = 0
procs = []
child_pids = []


def check(cond, what):
    global checked
    checked += 1
    if not cond:
        failures.append(what)
        print(f"FAIL: {what}", flush=True)


def run(args, timeout=30):
    return subprocess.run([BIN, *args], capture_output=True, text=True, timeout=timeout, env=ENV)


def run_driver(args, extra_env, timeout=30):
    return subprocess.run([DRIVER, *args], capture_output=True, text=True, timeout=timeout,
                          env={**ENV, **extra_env})


def spawn(args):
    p = subprocess.Popen([BIN, *args], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=ENV)
    procs.append(p)
    return p


def finish(p, timeout=30):
    out, err = p.communicate(timeout=timeout)
    return p.returncode, out, err


def wait_until(pred, timeout=25):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if pred():
            return True
        time.sleep(0.01)
    return False


def pid_gone(pid, timeout=15):
    def gone():
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return True
        except PermissionError:
            return False
        return False
    return wait_until(gone, timeout)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def err(verb, code):
    return f"noko: workflow {verb}: {code}\n"


def kill_pid(pid):
    try:
        os.kill(pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError):
        pass


def cleanup():
    for case in WORK.iterdir():
        home = case / "home"
        if home.is_dir():
            for release in home.glob("release-*"):
                release.touch(exist_ok=True)
    for p in procs:
        if p.poll() is None:
            p.terminate()
    for p in procs:
        try:
            p.wait(timeout=5)
        except subprocess.TimeoutExpired:
            p.kill()
            p.wait(timeout=5)
    for pid in child_pids:
        kill_pid(pid)
    for launch in WORK.glob("*/home/launch-*"):
        try:
            kill_pid(int(launch.read_text().strip()))
        except (ValueError, OSError):
            pass
    for pid in child_pids:
        check(pid_gone(pid, 5), f"fixture child {pid} reaped at cleanup")


def lit(i, text):
    return {"id": i, "kind": "literal", "text": text}


def node(i, kind):
    return {"id": i, "kind": kind}


def step(i, n):
    return {"id": i, "nodeId": n}


def local(src, dst, **extra):
    return {"fromStepId": src, "target": {"kind": "local", "toStepId": dst, **extra}}


def wf(nodes, steps, transitions):
    return {"format": "noko-local-v1", "id": "t", "entryStepId": "start",
            "nodes": nodes, "steps": steps, "transitions": transitions}


CHAIN = wf(
    [lit("askn", "ask"), node("ag", "agent"), node("cp", "pass"), lit("halt", "stop")],
    [step("start", "askn"), step("a", "ag"), step("end", "cp"), step("stop", "halt")],
    [local("start", "a"), local("a", "end", equals="green"),
     local("a", "stop", otherwise=True), local("stop", "end")],
)

FANOUT = wf(
    [lit("seed", "go"), node("ag", "agent"), node("cp", "pass")],
    [step("start", "seed"), step("each", "ag"), step("end", "cp")],
    [{"fromStepId": "start", "target": {"kind": "fanout", "targetStepId": "each", "joinStepId": "end",
                                         "fanoutDecl": {"items": ["left", "right"], "concurrency": 2}}}],
)

GATE_ASK = [{"prompt": "ask", "action": "gate", "key": "A", "text": "green"}]


class Case:
    _next = 0

    def __init__(self, rules, wf_obj=CHAIN):
        Case._next += 1
        self.dir = WORK / f"case{Case._next}"
        self.dir.mkdir(parents=True)
        self.store = self.dir / "store"
        self.store.mkdir(mode=0o700)
        self.home = self.dir / "home"
        self.home.mkdir()
        self.wd = self.dir / "wd"
        self.wd.mkdir()
        self.claude = self.dir / "claude"
        self.claude.write_text(f"#!{sys.executable}\n" + FIXTURE)
        self.claude.chmod(0o755)
        (self.home / "script.json").write_text(json.dumps({"rules": rules}))
        self.file = self.dir / "wf.json"
        self.file.write_text(json.dumps(wf_obj))
        self.rid = Case._next + 100

    def grant(self, home=None):
        return ["--authorize-launch", "--claude", str(self.claude),
                "--workdir", str(self.wd), "--home", str(home or self.home)]

    def run_args(self):
        return ["--store", str(self.store), "--run-id", str(self.rid), "--pause-uncertain",
                *self.grant(), str(self.file)]

    def launches(self):
        log = self.home / "launches.log"
        if not log.exists():
            return []
        return [json.loads(x) for x in log.read_text().splitlines() if x.strip()]

    def run_dir(self):
        return self.store / ("%016x" % self.rid)

    def snapshot(self):
        return {str(p.relative_to(self.store)): p.read_bytes()
                for p in sorted(self.store.rglob("*")) if p.is_file()}

    def journal(self):
        return (self.run_dir() / "journal").read_bytes()

    def verb(self, verb, extra=()):
        return run(["workflow", verb, "--store", str(self.store), "--run-id", str(self.rid), *extra])

    def status(self):
        r = self.verb("status")
        return r, (json.loads(r.stdout) if r.stdout.startswith("{") else {})

    def resume(self):
        r = self.verb("resume", self.grant())
        return r, (json.loads(r.stdout) if r.stdout.startswith("{") else {})

    def launch_pid(self, key):
        path = self.home / f"launch-{key}"
        wait_until(lambda: path.exists() and path.read_text().strip().isdigit())
        pid = int(path.read_text().strip())
        child_pids.append(pid)
        return pid

    def reconcile_args(self, v, p, **over):
        a = {"revision": v["revision"], "digest": v["digest"], "operation": p["operation"],
             "dispatch-revision": p["dispatch_revision"], "dispatch-digest": p["dispatch_digest"]}
        a.update(over)
        out = ["--store", str(self.store), "--run-id", str(self.rid)]
        for k in ("revision", "digest", "operation", "dispatch-revision", "dispatch-digest"):
            out += [f"--{k}", a[k]]
        return [*out, "--confirm-failure"]

    def reconcile(self, v, p, grant=True, **over):
        return run(["workflow", "reconcile", *self.reconcile_args(v, p, **over), *(self.grant() if grant else [])])


def crash_after_first_effect(rules, wf_obj, keys):
    """Real SIGKILL of the host after every key's fixture child published its pid."""
    c = Case(rules, wf_obj)
    p = spawn(["workflow", "run", *c.run_args()])
    pids = [c.launch_pid(k) for k in keys]
    p.send_signal(signal.SIGKILL)
    p.wait(timeout=10)
    for pid in pids:
        kill_pid(pid)
        check(pid_gone(pid), f"fixture child {pid} reaped after host kill")
    return c


def paused_view_ok(c, what, pending=1):
    r, v = c.status()
    ok = (r.returncode == 0 and v.get("contract") == "2" and v.get("state") == "paused_uncertain"
          and v.get("terminal") is None and len(v.get("pending", [])) == pending
          and all(HEX64.fullmatch(x["operation"]) and HEX64.fullmatch(x["dispatch_digest"]) for x in v.get("pending", []))
          and HEX64.fullmatch(v.get("digest", "")))
    check(ok, f"{what}: paused view with {pending} pending: rc={r.returncode} {r.stdout[:300]!r} {r.stderr!r}")
    return v


def reopen_twice(c, what, launches):
    """Status and resume twice: identical views, no append, no launch."""
    first = c.snapshot()
    s1, s2 = c.status(), c.status()
    r1, v1 = c.resume()
    r2, v2 = c.resume()
    check(s1[0].stdout == s2[0].stdout and s1[0].returncode == 0, f"{what}: status repeats identically")
    check(r1.returncode == 1 and r2.returncode == 1 and r1.stdout == r2.stdout and r1.stdout != "",
          f"{what}: paused resume exits 1 with the same view twice: {r1.returncode} {r1.stderr!r}")
    check(v1.get("pending") == s1[1].get("pending") and v1.get("digest") == s1[1].get("digest"),
          f"{what}: resume and status report the same pending IDs and head")
    check(c.journal() == first[str(c.run_dir().relative_to(c.store) / "journal")],
          f"{what}: reopening leaves journal bytes unchanged")
    check(len(c.launches()) == launches, f"{what}: reopening launches {len(c.launches())}, want {launches}")
    return s1[1]


def case_help_and_usage():
    c = Case(GATE_ASK)
    r = run(["workflow", "reconcile", "--help"])
    check(r.returncode == 0 and r.stderr == "" and r.stdout.startswith("usage: noko workflow reconcile --store ROOT --run-id ID --revision REV")
          and "--confirm-failure [GRANT]" in r.stdout, f"reconcile --help usage: {r.returncode} {r.stdout!r}")
    r = run(["workflow", "run", "--store", "--help"])
    check(r.returncode == 0 and "[--pause-uncertain]" in r.stdout, "run --store --help names --pause-uncertain")
    z = "0" * 64
    base = ["workflow", "reconcile", "--store", str(c.store), "--run-id", "1", "--revision", "1", "--digest", z,
            "--operation", z, "--dispatch-revision", "2", "--dispatch-digest", z, "--confirm-failure"]
    bad = {
        "missing confirmation": base[:-1],
        "duplicate confirmation": base + ["--confirm-failure"],
        "extra argument": base + ["extra"],
        "leading zero revision": base[:6] + ["01"] + base[7:],
        "uppercase digest": base[:8] + ["A" * 64] + base[9:],
        "short operation": base[:10] + ["ab"] + base[11:],
        "overflow dispatch revision": base[:12] + ["99999999999999999999999"] + base[13:],
        "swapped order": base[:4] + ["--revision", "1", "--run-id", "1"] + base[8:],
    }
    for name, argv in bad.items():
        r = run(argv)
        check((r.returncode, r.stdout, r.stderr) == (2, "", err("reconcile", "usage")), f"{name} is usage: {r.returncode} {r.stderr!r}")
    check(list(c.store.iterdir()) == [], "invalid argv creates nothing in the store")
    # A well-formed command on a missing run is a store error, not usage. The
    # store owner lock is the only entry the verb may publish; no run, host or
    # receipt state may appear.
    r = run(base)
    check((r.returncode, r.stdout, r.stderr) == (1, "", err("reconcile", "missing_read")),
          f"well-formed command on a missing run: {r.returncode} {r.stdout!r} {r.stderr!r}")
    names = sorted(x.name for x in c.store.iterdir())
    check(names in ([], ["owner.lock"]), f"missing run creates no run state: {names}")


def case_crash_before_spawn():
    c = Case(GATE_ASK)
    r = run_driver(["run", *c.run_args()], {"RH_CRASH_POINT": "after_dispatch"})
    check(r.returncode == 42, f"driver stops after Dispatch: {r.returncode} {r.stderr!r}")
    check(c.launches() == [], "crash after Dispatch before spawn launched zero children")
    v = paused_view_ok(c, "before spawn")
    v = reopen_twice(c, "before spawn", 0)
    # The right was possibly issued, so the run stays paused and never retries.
    check(len(v.get("pending", [])) == 1, "before spawn keeps its pending dispatch")
    return c


def case_crash_after_first_effect():
    c = crash_after_first_effect(GATE_ASK, CHAIN, ["A"])
    check(len(c.launches()) == 1, "first effect recorded by the fixture itself")
    v = paused_view_ok(c, "after first effect")
    v = reopen_twice(c, "after first effect", 1)
    check(not (c.home / "release-A").exists(), "no fixture was released by recovery")
    return c, v


def case_denials(c, v):
    p = v["pending"][0]
    before = c.snapshot()
    flip = lambda h: ("0" if h[0] != "0" else "1") + h[1:]
    other_home = c.dir / "home2"
    other_home.mkdir()
    # A genuine different committed frame: the head of another real run. This
    # run's head may itself be the Dispatch, so it cannot serve as the other.
    _, other = fresh_paused()
    check(HEX64.fullmatch(other["digest"]) is not None and other["digest"] != p["dispatch_digest"]
          and other["digest"] != v["digest"], "other run's frame digest is distinct from this Dispatch and head")
    cases = {
        "stale head revision": dict(revision=str(int(v["revision"]) - 1)),
        "stale head digest": dict(digest=flip(v["digest"])),
        "foreign operation id": dict(operation=flip(p["operation"])),
        "wrong dispatch revision": dict(**{"dispatch-revision": str(int(p["dispatch_revision"]) + 1)}),
        "wrong dispatch prefix digest": dict(**{"dispatch-digest": flip(p["dispatch_digest"])}),
        "hash of a different frame": dict(**{"dispatch-digest": other["digest"]}),
    }
    for name, over in cases.items():
        r = c.reconcile(v, p, **over)
        check(r.returncode == 1 and r.stdout == "" and r.stderr.startswith("noko: workflow reconcile: "),
              f"{name} rejected: {r.returncode} {r.stderr!r}")
        check(c.snapshot() == before, f"{name} appends nothing")
    r = c.reconcile(v, p, grant=False)
    check(r.returncode == 1 and c.snapshot() == before, f"missing grant is denied without append: {r.returncode} {r.stderr!r}")
    r = run(["workflow", "reconcile", *c.reconcile_args(v, p), *c.grant(home=other_home)])
    check(r.returncode == 1 and c.snapshot() == before, f"changed grant is denied without append: {r.returncode} {r.stderr!r}")
    # A damaged journal is refused before any decision and never repaired.
    journal = c.run_dir() / "journal"
    good = journal.read_bytes()
    journal.write_bytes(good[:-1] + bytes([good[-1] ^ 1]))
    damaged = c.snapshot()
    r = c.reconcile(v, p)
    check(r.returncode == 1 and c.snapshot() == damaged, f"malformed evidence rejected before any effect: {r.returncode} {r.stderr!r}")
    journal.write_bytes(good)
    check(c.snapshot() == before and len(c.launches()) == 1, "denials leave the store and launch count unchanged")


def confirmed_reads(c, what, reconciled, want_revision=None, loss=False):
    """Confirmed session reads of a version two run: status, event paging, self
    diff and result refusal. Reading never appends, launches or repairs."""
    sid, store = str(c.rid), str(c.store)
    journal = c.journal()
    launches = len(c.launches())
    st = run(["session", "status", sid, "--store", store, "--output", "json"])
    sv = json.loads(st.stdout)["session"] if st.stdout.startswith("{") else {}
    check(st.returncode == 0 and sv.get("revision", "").isdigit() and HEX64.fullmatch(sv.get("digest", "")),
          f"{what}: session status confirms the head: {st.returncode} {st.stdout[:200]!r} {st.stderr!r}")
    if want_revision is not None:
        check(sv.get("revision") == want_revision, f"{what}: status head {sv.get('revision')} is the receipt head {want_revision}")
    check((sv.get("terminal") is not None) == reconciled, f"{what}: status terminal presence")
    if reconciled:
        check((sv.get("terminal") or {}).get("cause") == "failed" and not (sv["terminal"].get("sink")),
              f"{what}: status reports Failed with no sink")
    again = run(["session", "status", sid, "--store", store, "--output", "json"])
    check(again.stdout == st.stdout, f"{what}: repeated status is stable")

    def page(after, limit):
        r = run(["session", "events", sid, "--store", store, "--after", str(after), "--limit", str(limit)])
        ok = r.returncode == 0 and r.stdout.startswith("{")
        check(ok, f"{what}: events page after={after} limit={limit}: {r.returncode} {r.stderr!r}")
        return json.loads(r.stdout) if ok else {"events": [], "hasMore": False, "nextAfter": str(after), "headRevision": "0"}

    full = page(0, 64)
    check(full.get("headRevision") == sv.get("revision") and not full["hasMore"],
          f"{what}: full event page ends at the status head")
    kinds = [e["kind"] for e in full["events"]]
    check(("reconcile" in kinds) == reconciled and kinds.count("reconcile") <= 1, f"{what}: reconcile event only after the decision: {kinds}")
    losses = [e for e in full["events"] if e["kind"] == "loss"]
    check(len(losses) == (1 if loss else 0), f"{what}: loss event count {len(losses)} for live loss {loss}")
    for e in losses:
        check(e.get("outcome") == "lost" and e.get("serial") is not None and e.get("attempt") is not None,
              f"{what}: loss row is keyed with outcome lost: {e}")
    if reconciled:
        last = full["events"][-1]
        check(last["kind"] == "reconcile" and last["outcome"] == "failed" and last["cause"] == "failed"
              and last["serial"] is not None and last["attempt"] is not None,
              f"{what}: reconcile row is keyed with outcome and terminal cause: {last}")
    singles, after = [], 0
    while True:
        one = page(after, 1)
        if not one["events"]:
            check(not one["hasMore"], f"{what}: the empty final page has no more")
            break
        singles += one["events"]
        after = int(one["nextAfter"])
        if len(singles) > 200:
            check(False, f"{what}: single record paging never ended")
            break
    check(singles == full["events"], f"{what}: single record pages equal the full stream")

    d = run(["session", "diff", sid, sid, "--store", store, "--output", "json"])
    dv = json.loads(d.stdout)["diff"] if d.stdout.startswith("{") else {}
    check(d.returncode == 0 and dv.get("equal") is True and not dv.get("policyChanged") and not dv.get("terminalChanged"),
          f"{what}: diff against itself is equal: {d.returncode} {d.stdout[:200]!r} {d.stderr!r}")
    # Explicit refusal: metadata proves no output, so no result bytes appear.
    res = run(["session", "result", sid, "--store", store])
    check(res.returncode == 1 and res.stdout == "", f"{what}: result refused with empty stdout: {res.returncode} {res.stderr!r}")
    check(c.journal() == journal and len(c.launches()) == launches, f"{what}: reads leave the journal and launches unchanged")
    return sv


def case_reconcile_once(c, v):
    p = v["pending"][0]
    rev0 = int(v["revision"])
    confirmed_reads(c, "paused v2 head", False, str(rev0))
    r = c.reconcile(v, p)
    out = json.loads(r.stdout) if r.stdout.startswith("{") else {}
    term = out.get("terminal") or {}
    check(r.returncode == 0 and term.get("cause") == "failed" and not term.get("sink") and r.stderr == "",
          f"confirmed failure exits 0 with a failed terminal and no output: {r.returncode} {r.stdout[:300]!r} {r.stderr!r}")
    check(int(out.get("revision", "0")) == rev0 + 1, f"exactly one revision appended: {out.get('revision')}")
    confirmed_reads(c, "reconciled v2 head", True, out.get("revision"))
    after = c.snapshot()
    again = c.reconcile(v, p)
    check(again.returncode == 1 and again.stdout == "" and c.snapshot() == after, f"repeated reconcile rejected without append: {again.returncode} {again.stderr!r}")
    for _ in range(2):
        r2, v2 = c.resume()
        check(r2.returncode == 1 and (v2.get("terminal") or {}).get("cause") == "failed" and v2.get("revision") == out.get("revision"),
              f"resume after reconcile adds no revision: {r2.returncode} {r2.stderr!r}")
    check(len(c.launches()) == 1, "one total fixture launch after reconcile and resumes")
    # Receipt repair never repeats the decision.
    receipt = c.store / ("h-%016x" % c.rid) / "receipt"
    check(receipt.exists(), f"receipt exists after reconcile: {receipt}")
    good = receipt.read_bytes()
    receipt.unlink()
    r3, v3 = c.resume()
    check(r3.returncode == 1 and receipt.exists() and v3.get("revision") == out.get("revision")
          and len(c.launches()) == 1, f"receipt repair after reconcile adds no revision or launch: {r3.returncode} {r3.stderr!r}")
    check(receipt.read_bytes() == good, "repaired receipt matches the one published with the decision")
    s = run(["session", "status", str(c.rid), "--store", str(c.store)])
    check(s.returncode == 0, f"session status confirms the reconciled head: {s.stderr!r}")


def case_multi_pending():
    rules = [{"prompt": "left", "action": "gate", "key": "L", "text": "l"},
             {"prompt": "right", "action": "gate", "key": "R", "text": "r"}]
    c = crash_after_first_effect(rules, FANOUT, ["L", "R"])
    v = paused_view_ok(c, "two siblings", pending=2)
    ids = [p["operation"] for p in v["pending"]]
    check(len(set(ids)) == 2, "two pending dispatches have distinct IDs")
    before = c.snapshot()
    for p in v["pending"]:
        r = c.reconcile(v, p)
        check(r.returncode == 1 and r.stdout == "" and c.snapshot() == before,
              f"reconcile with several pending is rejected without mutation: {r.returncode} {r.stderr!r}")
    check(len(c.launches()) == 2, "both siblings launched exactly once")
    reopen_twice(c, "two siblings", 2)


def fresh_paused():
    c = crash_after_first_effect(GATE_ASK, CHAIN, ["A"])
    return c, paused_view_ok(c, "fresh paused run")


def case_writer_race():
    c, v = fresh_paused()
    p = v["pending"][0]
    argv = ["workflow", "reconcile", *c.reconcile_args(v, p), *c.grant()]
    a, b = spawn(argv), spawn(argv)
    ra, rb = finish(a), finish(b)
    codes = sorted([ra[0], rb[0]])
    check(codes == [0, 1], f"two reconcile writers have one winner: {codes} {ra[2]!r} {rb[2]!r}")
    r, final = c.status()
    check((final.get("terminal") or {}).get("cause") == "failed" and int(final["revision"]) == int(v["revision"]) + 1,
          f"race leaves one terminal and one appended revision: {final.get('revision')}")
    check(len(c.launches()) == 1, "race launches nothing")


def case_cancel_race():
    c, v = fresh_paused()
    p = v["pending"][0]
    rev0 = int(v["revision"])
    rec = spawn(["workflow", "reconcile", *c.reconcile_args(v, p), *c.grant()])
    can = spawn(["workflow", "cancel", "--store", str(c.store), "--run-id", str(c.rid)])
    rr, cr = finish(rec), finish(can)
    r, final = c.status()
    cause = (final.get("terminal") or {}).get("cause")
    check(cause in ("failed", "cancelled"), f"cancel against confirmation leaves a terminal: {cause} {rr[2]!r} {cr[2]!r}")
    check(int(final.get("revision", "0")) == rev0 + 1, f"one winner appended one revision: {final.get('revision')}")
    check((rr[0] == 0) == (cause == "failed"), f"reconcile exits 0 only when its decision won: {rr[0]} {cause}")
    snap = c.snapshot()
    again = c.reconcile(v, p)
    check(again.returncode == 1 and c.snapshot() == snap, "loser cannot append a stale decision later")
    check(len(c.launches()) == 1, "cancel race launches nothing")


def case_disconnect_and_unreadable():
    # Disconnect: the live host sees the child vanish without a reply.
    c = Case(GATE_ASK)
    p = spawn(["workflow", "run", *c.run_args()])
    pid = c.launch_pid("A")
    kill_pid(pid)
    code, out, serr = finish(p)
    check(code == 1 and pid_gone(pid), f"disconnect ends the host with exit 1 and a reaped child: {code} {serr!r}")
    v = paused_view_ok(c, "disconnect")
    confirmed_reads(c, "disconnect live loss", False, v.get("revision"), loss=True)
    reopen_twice(c, "disconnect", 1)
    # Unreadable reply.
    c = Case([{"prompt": "ask", "action": "garbage"}])
    r = run(["workflow", "run", *c.run_args()])
    check(r.returncode == 1, f"unreadable reply exits 1: {r.returncode} {r.stderr!r}")
    v = paused_view_ok(c, "unreadable reply")
    confirmed_reads(c, "unreadable live loss", False, v.get("revision"), loss=True)
    reopen_twice(c, "unreadable reply", 1)


def case_crash_after_completion():
    # Crash after the result blob but before the completion commit stays paused.
    c = Case([{"prompt": "ask", "action": "reply", "text": "green"}])
    r = run_driver(["run", *c.run_args()], {"RH_CRASH_POINT": "after_result_sync"})
    check(r.returncode == 42 and len(c.launches()) == 1, f"driver stops after result sync: {r.returncode} {r.stderr!r}")
    paused_view_ok(c, "after result sync")
    reopen_twice(c, "after result sync", 1)
    # Crash after the committed completion recovers the confirmed output.
    c = Case([{"prompt": "ask", "action": "reply", "text": "green"}])
    r = run_driver(["run", *c.run_args()], {"RH_CRASH_POINT": "after_receipt_commit:2"})
    check(r.returncode == 42 and len(c.launches()) == 1, f"driver stops after the committed receipt: {r.returncode} {r.stderr!r}")
    for i in range(2):
        r, v = c.resume()
        check(r.returncode == 0 and (v.get("terminal") or {}).get("cause") == "succeeded"
              and (v["terminal"].get("sink") or {}).get("hash") == sha(b"green") and len(c.launches()) == 1,
              f"committed completion recovers confirmed output without relaunch (pass {i}): {r.returncode} {r.stderr!r}")


def case_success_export_controls():
    """Healthy runs keep terminal success export on both contracts."""
    exported = []
    for v2 in (False, True):
        c = Case([{"prompt": "ask", "action": "reply", "text": "green"}])
        args = [a for a in c.run_args() if v2 or a != "--pause-uncertain"]
        r = run(["workflow", "run", *args])
        out = json.loads(r.stdout) if r.stdout.startswith("{") else {}
        check(r.returncode == 0 and (out.get("terminal") or {}).get("cause") == "succeeded",
              f"healthy {'v2' if v2 else 'v1'} run succeeds: {r.returncode} {r.stderr!r}")
        res = run(["session", "result", str(c.rid), "--store", str(c.store)])
        check(res.returncode == 0 and res.stdout.strip() == "green",
              f"healthy {'v2' if v2 else 'v1'} export writes the exact result: {res.returncode} {res.stdout!r} {res.stderr!r}")
        exported.append(res.stdout)
        ev = run(["session", "events", str(c.rid), "--store", str(c.store)])
        check(ev.returncode == 0 and '"kind":"reconcile"' not in ev.stdout and '"kind":"loss"' not in ev.stdout,
              f"healthy {'v2' if v2 else 'v1'} history has no loss or reconcile row")
        d = run(["session", "diff", str(c.rid), str(c.rid), "--store", str(c.store), "--output", "json"])
        check(d.returncode == 0 and '"equal":true' in d.stdout, f"healthy {'v2' if v2 else 'v1'} self diff is equal")
        check(len(c.launches()) == 1, "one launch for the healthy control")
    check(exported[0] == exported[1] and exported[0] != "", "v1 and v2 exports are byte identical")


def main():
    try:
        case_help_and_usage()
        case_crash_before_spawn()
        c, v = case_crash_after_first_effect()
        case_denials(c, v)
        case_reconcile_once(c, v)
        case_multi_pending()
        case_writer_race()
        case_cancel_race()
        case_disconnect_and_unreadable()
        case_crash_after_completion()
        case_success_export_controls()
    finally:
        cleanup()
    print(f"checked={checked} failures={len(failures)}")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
