#!/usr/bin/env python3
"""Deterministic cut, contention and inertness acceptance of the durable catalog start.

Usage: python3 -B tests/catalog_durable/driver_check.py DEBUG SPEED DRIVER

DEBUG and SPEED are the real Darwin CLI (debug and -o:speed). DRIVER is the same
CLI built with -define:RUNHOST_DRIVER=true. Three distinct absolute paths. The hook
vocabulary is tests/catalog_durable/driver_contract.md. Fixtures, vectors and the
independent oracles (SHA-256 of the exact source, instance stream, snapshot layout,
catalog policy preimage, fixture launch log, full runstore inventories and read-only
SQLite row dumps) are reused from process_check.py by loading it as a module, so
no other test file changes.

Every scenario runs once per real binary in a fresh private root below the
checkout-hashed build root (scripts/odin_paths.py), with a real Hako SQLite catalog,
a separate runstore, the scripted Claude fixture and an isolated HOME. No network,
provider or live data. Only the owned run directory is removed on exit.

Hooks run only on DRIVER. DEBUG and SPEED perform every rerun, resume and reader
step, and are separately run with every hook variable set to prove they ignore
them (no pause, no crash, no counter line, no failure probe) and do not contain
the hook names. Children are spawned with an owned pid, bounded waits, SIGSTOP
state observed through waitpid(WUNTRACED), and every child (stopped or running)
is killed and reaped in a finally block, also on assertion failure.

Scenarios
  cut         crash (exit 42) at every crash point: catalog_after_select,
              catalog_before_snapshot, catalog_after_snapshot, catalog_before_create,
              create_before_select, create_after_select, catalog_after_create,
              before_initial_receipt, after_create. Exact host files, journal
              presence, counter events, catalog rows unchanged, no start. Uncommitted
              cuts refuse resume and every reader, never promote pending data and
              reissue exactly once. Committed cuts survive v2 update and tombstone
              with the catalog hidden, resume from the stored snapshot with zero
              catalog events, keep one issue and the exact private bytes.
  unknown     create_unknown_ack: the real rename happened, the acknowledgement is
              reported as an I/O failure. Exact unknown_commit line with
              resolution=selected, no launch, one issue, then resume.
  release     RH_FAIL_PROBE=release_fail: committed, not launched, catalog_release.
  revalidate  RH_FAIL_PROBE=revalidate_fail: conflict, staged files, no journal.
  pause       SIGSTOP at every pause point. While the catalog owner is held, update,
              delete and a second start are refused as busy with nothing written;
              after release both catalog edits succeed. Continue completes on v1
              with one start; kill and reap leaves the committed or uncommitted state
              the point implies.
  postcopy    the staged source is replaced (same length, valid) after the catalog
              copy, at a pause before create and after commit. No launch carries the
              substituted bytes, every reader and resume refuse, and the restored
              store completes once.
  inert       DEBUG and SPEED with every hook variable set behave as hook-free runs.
  binaries    hook names are absent from DEBUG and SPEED, present in DRIVER.

Residual gaps, printed at the end:
  GAP-POWER   create_unknown_ack simulates a lost acknowledgement after a real
              rename. It is not power loss and no volume flush or torn directory
              state is exercised. The rename itself cannot be interrupted.
  GAP-CLOSE   one release probe covers owner close and selection finish together.
              The select_durable error-path close has no probe. A failed close
              cannot be injected apart from a failed finish.
  GAP-BORROW  mutation of borrowed inputs after copy, tracking-allocator and
              bad-memory failures, descriptor and slot counts are native tests.
  GAP-RIGHTS  Read-only and wrong-right callers are not reachable from the CLI.
  GAP-LEGACY  genuine old ordinary, model, profile, file and question stores need a
              pre-change binary that is not an input.
  GAP-ROUTE   the underlying route digest comes from the stored header, as in
              process_check.py.
  GAP-RACE    contention is proven at held pauses, not by an uncontrolled race, so
              an update that wins the instant before selection is process_check.py.
"""
import importlib.util
import os
import re
import shutil
import signal
import subprocess
import sys
import time
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
_spec = importlib.util.spec_from_file_location("catalog_process_check", HERE / "process_check.py")
pm = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(pm)

USAGE = "usage: driver_check.py DEBUG SPEED DRIVER (three distinct absolute paths)"
check = pm.check
RUN, ID, DEP, TOPIC = pm.RUN, pm.ID, pm.DEP, pm.TOPIC
V1_PROMPT = pm.DEFAULT_LEAD + pm.TOPIC
SUBSTITUTE_LEAD = b"w1:"
STOP_WAIT = 30.0
REAP_WAIT = 30.0
POLL = 0.01
OTHER_RUN = 2

EV_OPEN, EV_READ, EV_RELEASE = "owner_open", "snapshot_read", "release"
EV_HELD = [EV_OPEN, EV_READ]
EV_FULL = [EV_OPEN, EV_READ, EV_RELEASE]
FILES_SOURCE = {"source", "instance"}
FILES_SNAPSHOT = FILES_SOURCE | {"snapshot"}
FILES_FULL = FILES_SNAPSHOT | {"binding"}
UNKNOWN_RE = r"noko: workflow run: unknown_commit id=1 previous=none proposed=[1-9][0-9]*:[0-9a-f]{64} resolution=selected\n"

# name, committed, host files at the cut, journal pending present, catalog released
CRASH_POINTS = [
    ("catalog_after_select", False, set(), False, False),
    ("catalog_before_snapshot", False, FILES_SOURCE, False, False),
    ("catalog_after_snapshot", False, FILES_SNAPSHOT, False, False),
    ("catalog_before_create", False, FILES_FULL, False, False),
    ("create_before_select", False, FILES_FULL, True, False),
    ("create_after_select", True, FILES_FULL, False, False),
    ("catalog_after_create", True, FILES_FULL, False, False),
    ("before_initial_receipt", True, FILES_FULL, False, True),
    ("after_create", True, FILES_FULL, False, True),
]
# Pause points: the catalog owner is held at every one except after_create.
PAUSE_POINTS = ["catalog_begin_selected", "catalog_after_select", "catalog_before_snapshot", "catalog_after_snapshot",
                "catalog_before_create", "create_before_select", "create_after_select", "catalog_after_create", "after_create"]
COMMITTED_PAUSES = {"create_after_select", "catalog_after_create", "after_create"}
KILL_POINTS = ["catalog_begin_selected", "create_before_select", "create_after_select", "catalog_after_create"]
POSTCOPY_POINTS = ["catalog_before_create", "create_after_select"]
HOOK_NAMES = [b"RH_CRASH_POINT", b"RH_PAUSE_POINT", b"RH_COUNT_FD", b"RH_FAIL_PROBE", b"create_unknown_ack",
              b"create_before_select", b"create_after_select", b"catalog_begin_selected", b"catalog_after_select",
              b"catalog_before_snapshot", b"catalog_after_snapshot", b"catalog_before_create", b"catalog_after_create",
              b"release_fail", b"revalidate_fail"]
DRIVER_ONLY_NAMES = [b"RH_CRASH_POINT", b"RH_PAUSE_POINT", b"RH_COUNT_FD", b"RH_FAIL_PROBE"]


# ---------------------------------------------------------------------------
# Owned child processes.
# ---------------------------------------------------------------------------
class Child:
    """One spawned CLI with an owned pid. Output and counter lines go to private files."""

    live = []
    serial = 0

    def __init__(self, job, argv, extra_env=None, catalog=True):
        Child.serial += 1
        self.job = job
        env = dict(job.env if catalog else job.bare_env)
        base = job.dir / "tmp" / f"child{Child.serial}"
        self.paths = {n: base.with_suffix("." + n) for n in ("out", "err", "count")}
        flags = os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW
        self.out_fd = os.open(self.paths["out"], flags, 0o600)
        self.err_fd = os.open(self.paths["err"], flags, 0o600)
        self.count_fd = os.open(self.paths["count"], flags | os.O_APPEND, 0o600)
        env["RH_COUNT_FD"] = str(self.count_fd)
        env.update(extra_env or {})
        pass_fds = [self.count_fd] + (list(job.fds) if catalog else [])
        self.status = None
        self.stopped = False
        self.proc = subprocess.Popen(argv, env=env, cwd=job.dir / "cwd", stdin=subprocess.DEVNULL, stdout=self.out_fd,
                                     stderr=self.err_fd, pass_fds=tuple(pass_fds))
        self.pid = self.proc.pid
        self.argv = argv
        Child.live.append(self)

    def _wait(self, timeout):
        """Returns 'stopped', 'exited' or 'timeout'. Reaps only on exit."""
        end = time.monotonic() + timeout
        while self.status is None:
            try:
                pid, st = os.waitpid(self.pid, os.WNOHANG | os.WUNTRACED)
            except ChildProcessError:
                self.status = -1
                break
            if pid:
                if os.WIFSTOPPED(st):
                    self.stopped = True
                    return "stopped"
                self.status = os.waitstatus_to_exitcode(st)
                self.proc.returncode = self.status
                break
            if time.monotonic() > end:
                return "timeout"
            time.sleep(POLL)
        return "exited"

    def wait_stop(self, timeout=STOP_WAIT):
        return self._wait(timeout) == "stopped"

    def cont(self):
        self.stopped = False
        os.kill(self.pid, signal.SIGCONT)

    def wait_exit(self, timeout=pm.TIMEOUT):
        """Exit status, or None on timeout or an unexpected stop (the caller's check reports it)."""
        return self.status if self._wait(timeout) == "exited" else None

    def kill(self):
        if self.status is None:
            try:
                os.kill(self.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            end = time.monotonic() + REAP_WAIT
            while self.status is None and time.monotonic() < end:
                try:
                    pid, st = os.waitpid(self.pid, os.WNOHANG | os.WUNTRACED)
                except ChildProcessError:
                    self.status = -1
                    break
                if pid and not os.WIFSTOPPED(st):
                    self.status = os.waitstatus_to_exitcode(st)
                elif not pid:
                    time.sleep(POLL)
            if self.status is None:
                self.status = -1
            self.proc.returncode = self.status
        return self.status

    def events(self):
        return self.paths["count"].read_text().split()

    def result(self):
        text = lambda n: self.paths[n].read_text(encoding="utf-8", errors="replace")
        return subprocess.CompletedProcess(self.argv, self.status if self.status is not None else -1, text("out"), text("err"))

    def close(self):
        for fd in (self.out_fd, self.err_fd, self.count_fd):
            try:
                os.close(fd)
            except OSError:
                pass
        self.out_fd = self.err_fd = self.count_fd = -1

    def cleanup(self):
        self.kill()
        self.close()

    @staticmethod
    def reap_all():
        while Child.live:
            Child.live.pop().cleanup()


def go(job, args, binary=None, env=None, catalog=True):
    """Run one CLI to exit with hooks from env. Returns (result, counter events)."""
    child = Child(job, [binary or job.binary, *args], env, catalog)
    rc = child.wait_exit()
    check(rc is not None, f"{job.label}/{job.name}: child exited within the bound (stopped={child.stopped})")
    child.kill()
    return child.result(), child.events()


# ---------------------------------------------------------------------------
# Shared state helpers.
# ---------------------------------------------------------------------------
def host_files(job, rid=RUN):
    h = job.host(rid)
    return set(os.listdir(h)) if h.is_dir() else set()


def has_journal(job, rid=RUN):
    return (job.journal(rid) / "journal").exists()


def issued(job):
    return sorted(p.name for p in job.runs.iterdir() if p.is_dir() and not p.name.startswith("h-") and (p / "journal").exists())


def issued_names(*rids):
    return sorted("%016x" % r for r in rids)


def pairing_ok(events, what):
    """Every release follows exactly one snapshot read, and one start opens at most one owner."""
    check(events.count(EV_RELEASE) == events.count(EV_READ) and events.count(EV_OPEN) <= 1 and events.count(EV_READ) <= events.count(EV_OPEN),
          f"{what}: release count equals snapshot reads: {events}")


def error_line(r, verb, code):
    return r.returncode == 1 and r.stdout == "" and r.stderr == f"noko: workflow {verb}: {code}\n"


def refuses(r, what, verb="resume"):
    check(r.returncode not in (0, 42) and r.stdout == "" and re.fullmatch(pm.ERR_RE.format(verb=verb), r.stderr) is not None,
          f"{what}: refused with one error line and no output: rc={r.returncode} {r.stderr[:80]!r}")


def start_driver(job, hooks, rid=RUN, params=None, token=None):
    return go(job, job.start_args(token or job.token, params or job.pairs, (DEP,), rid=rid), job.driver, hooks)


def new_job(run, label, binary, driver, name):
    """A job with the v1 entry imported. Returns the job with source, token, pairs and rows attached."""
    job = pm.Job(run, label, binary, driver, name)
    job.cat_ok("init")
    job.source, job.token = pm.setup(job)
    job.pairs = pm.pairs_of()
    job.rows = job.db()
    return job


def readers_no_effect(job, what, expect_inventory):
    """Every reader succeeds or refuses explicitly. None starts anything. Returns the status view when it succeeded."""
    status = {}
    started = len(job.launches())
    for name, argv in job.readers().items():
        before = pm.full_inventory(job.runs)
        rr = job.noko(argv)
        check(rr.returncode == 0 or rr.stdout == "", f"{what}: reader {name} refuses with no output: rc={rr.returncode}")
        check(len(job.launches()) == started, f"{what}: reader {name} starts nothing")
        if expect_inventory:
            check(pm.full_inventory(job.runs) == before, f"{what}: reader {name} writes nothing")
        if name == "workflow status" and rr.returncode == 0:
            status = pm.view_of(rr)
    return status


# ---------------------------------------------------------------------------
# After a cut: uncommitted and committed continuations.
# ---------------------------------------------------------------------------
def after_uncommitted(job, what):
    """No journal. Resume and every reader refuse, nothing is promoted, then exactly one reissue."""
    w = f"{job.label}/{job.name} {what}"
    check(not has_journal(job), f"{w}: no journal selected")
    inv = pm.full_inventory(job.runs)
    launches = len(job.launches())
    refuses(job.noko(job.resume_args(job.pairs, (DEP,))), f"{w}: resume of an uncommitted ID")
    for name, argv in job.readers().items():
        rr = job.noko(argv)
        check(rr.returncode != 0 and rr.stdout == "", f"{w}: reader {name} refuses an uncommitted ID: rc={rr.returncode}")
    # The first store open on a never-used store root creates the empty private owner.lock
    # (runstore open_lock_entry). That is the only allowed difference, and nothing else.
    now = pm.full_inventory(job.runs)
    lock_only = {k: v for k, v in now.items() if k not in inv} == {"owner.lock": (0o600, 1, ("file", b""))}
    same = now == inv or (lock_only and {k: v for k, v in now.items() if k != "owner.lock"} == inv)
    check(same and len(job.launches()) == launches == 0 and not has_journal(job),
          f"{w}: refusals promote nothing, write nothing and start nothing")
    r = job.noko(job.start_args(job.token, job.pairs, (DEP,)))
    rid = RUN
    if r.returncode != 0:
        refuses(r, f"{w}: reusing the reserved ID, when refused,", verb="run")
        check(not has_journal(job) and job.launches() == [], f"{w}: refused reuse leaves no journal and no start")
        r = job.noko(job.start_args(job.token, job.pairs, (DEP,), rid=OTHER_RUN))
        rid = OTHER_RUN
    print(f"{w}: reissued at run id {rid}", flush=True)
    binding = pm.verify_private(job, rid, job.token, job.source, job.pairs, what=what)
    pm.verify_view(job, r, rid, job.token, job.source, job.pairs, binding, f"{what} reissue", [V1_PROMPT])
    check(issued(job) == issued_names(rid), f"{w}: exactly one issue: {issued(job)}")
    check(job.db() == job.rows, f"{w}: catalog rows unchanged")
    job.catalog_free(w)


def after_committed(job, what, receipt):
    """Committed. Conflicting reissue, v2 update and tombstone, hidden catalog resume, zero catalog events."""
    w = f"{job.label}/{job.name} {what}"
    binding = pm.verify_private(job, RUN, job.token, job.source, job.pairs, what=what)
    check(issued(job) == issued_names(RUN) and job.launches() == [], f"{w}: one issue and no start before resume: {issued(job)}")
    host_before = pm.full_inventory(job.host())
    # Existing run conflict: same ID again changes and starts nothing.
    before = job.effects()
    r, ev = start_driver(job, {})
    pm.refused(job, r, "run", f"{w}: run ID already committed", before)
    pairing_ok(ev, f"{w}: conflicting start")
    check(pm.full_inventory(job.host()) == host_before, f"{w}: conflicting start leaves the host files untouched")
    # Readers before resume.
    status = readers_no_effect(job, w, expect_inventory=receipt)
    # Wrong inputs on the driver write no counter event and start nothing.
    before = job.effects()
    r, ev = go(job, job.resume_args([], ()), job.driver, catalog=False)
    pm.refused(job, r, "resume", f"{w}: resume without inputs", before)
    check(ev == [], f"{w}: refused resume reads no catalog: {ev}")
    # Catalog edits after selection cannot redirect or revoke the run.
    s2 = job.update(ID, pm.plan_v2(), job.token)
    job.delete(ID, s2)
    job.hide_catalog()
    reordered = list(reversed(job.pairs))
    r, v = pm.resume_ok(job, reordered, (DEP,), job.token, job.source, job.pairs, binding, f"{what} resume on v1 (catalog hidden)",
                        [V1_PROMPT], catalog=False)
    check(len(job.launches()) == 1 and all(pm.V2_LEAD not in p and pm.V2_LITERAL not in p for p in job.prompts()),
          f"{w}: one projected v1 start and no v2 step")
    check(issued(job) == issued_names(RUN), f"{w}: no duplicate issue after resume: {issued(job)}")
    # Resume legitimately appends its own outputs (start receipt, results, model files) to the
    # host directory. Every file that existed before resume must keep its exact bytes, mode and
    # link count. The only name production may replace is the receipt, which must still exist.
    host_after = pm.full_inventory(job.host())
    check(all(host_after.get(k) == v for k, v in host_before.items() if k != "receipt")
          and ("receipt" not in host_before or "receipt" in host_after),
          f"{w}: host files byte-identical after resume")
    if status:
        for key in ("id", "definition", "policy", "planRevision", "planInstance", "snapshot"):
            check(status.get(key) == v.get(key), f"{w}: status {key} equals the resumed run")
    pm.verify_private(job, RUN, job.token, job.source, job.pairs, what=f"{what} after resume")
    # Terminal resume on the driver: zero counter events, no new start, same identity.
    inv = pm.full_inventory(job.runs)
    again, ev = go(job, job.resume_args(job.pairs, (DEP,)), job.driver, catalog=False)
    av = pm.view_of(again)
    check(again.returncode == 0 and ev == [] and len(job.launches()) == 1 and pm.full_inventory(job.runs) == inv
          and all(av.get(k) == v.get(k) for k in ("policy", "planInstance", "snapshot", "digest")),
          f"{w}: terminal resume reads no catalog, starts nothing, keeps identity: ev={ev} rc={again.returncode}")


# ---------------------------------------------------------------------------
# Scenarios.
# ---------------------------------------------------------------------------
def scenario_cut(run, label, binary, driver, point):
    spec = {p[0]: p for p in CRASH_POINTS}[point]
    _, committed, files, pending, released = spec
    job = new_job(run, label, binary, driver, "cut-" + point)
    try:
        r, ev = start_driver(job, {"RH_CRASH_POINT": point})
        w = f"{label}/cut {point}"
        check(r.returncode == 42 and r.stdout == "", f"{w}: stops with exit 42 and no output: rc={r.returncode} {r.stderr[:80]!r}")
        check(ev == (EV_FULL if released else EV_HELD), f"{w}: counter events: {ev}")
        check(job.launches() == [] and job.db() == job.rows, f"{w}: no start and catalog rows unchanged")
        check(has_journal(job) == committed, f"{w}: journal selected iff committed")
        if not committed:
            check(host_files(job) == files, f"{w}: host files {sorted(files)}: {sorted(host_files(job))}")
            check((job.journal() / "pending").exists() == pending, f"{w}: pending present is {pending}")
        job.catalog_free(w)
        if committed:
            after_committed(job, point, receipt=(point == "after_create"))
        else:
            after_uncommitted(job, point)
    finally:
        Child.reap_all()
        job.close()


def scenario_unknown(run, label, binary, driver):
    """create_unknown_ack: a real rename then an injected I/O result. Not power loss."""
    job = new_job(run, label, binary, driver, "unknown")
    try:
        r, ev = start_driver(job, {"RH_CRASH_POINT": "create_unknown_ack"})
        w = f"{label}/unknown"
        check(r.returncode == 1 and r.stdout == "" and re.fullmatch(UNKNOWN_RE, r.stderr) is not None,
              f"{w}: unknown commit line with resolution=selected: rc={r.returncode} {r.stderr[:160]!r}")
        check(ev == EV_FULL and job.launches() == [] and job.db() == job.rows, f"{w}: one read, one release, no start: {ev}")
        check(has_journal(job) and issued(job) == issued_names(RUN), f"{w}: the real rename selected exactly one journal")
        job.catalog_free(w)
        after_committed(job, "unknown acknowledgement", receipt=False)
    finally:
        Child.reap_all()
        job.close()


def scenario_release(run, label, binary, driver):
    job = new_job(run, label, binary, driver, "release")
    try:
        r, ev = start_driver(job, {"RH_FAIL_PROBE": "release_fail"})
        w = f"{label}/release"
        check(error_line(r, "run", "catalog_release"), f"{w}: committed, refused to launch, reports catalog_release: rc={r.returncode} {r.stderr[:80]!r}")
        check(ev == EV_FULL and job.launches() == [] and has_journal(job) and job.db() == job.rows,
              f"{w}: real release ran once, no start, journal committed: {ev}")
        check(issued(job) == issued_names(RUN), f"{w}: one issue")
        job.catalog_free(w)
        after_committed(job, "failed release", receipt=False)
    finally:
        Child.reap_all()
        job.close()


def scenario_revalidate(run, label, binary, driver):
    job = new_job(run, label, binary, driver, "revalidate")
    try:
        r, ev = start_driver(job, {"RH_FAIL_PROBE": "revalidate_fail"})
        w = f"{label}/revalidate"
        check(error_line(r, "run", "conflict"), f"{w}: stale head is a conflict: rc={r.returncode} {r.stderr[:80]!r}")
        check(ev == EV_FULL and job.launches() == [] and job.db() == job.rows, f"{w}: one release, no start, rows unchanged: {ev}")
        check(host_files(job) == FILES_FULL and not has_journal(job), f"{w}: staged files only, no journal")
        job.catalog_free(w)
        after_uncommitted(job, "stale at revalidation")
    finally:
        Child.reap_all()
        job.close()


def contention(job, child, point, w):
    """While the catalog owner is held: update, delete and a second start are refused as busy."""
    v2 = job.write(ID + "-u.json", pm.plan_v2())
    inv = pm.full_inventory(job.runs)
    upd = job.cat("update", ID, v2, "--expected", job.token, *pm.input_flags(job.pairs, (DEP,)), "--request", job.key(), "--reason", "held")
    check(upd.returncode != 0 and upd.stdout == "" and job.db() == job.rows, f"{w}: update refused while the owner is held: rc={upd.returncode}")
    dele = job.cat("delete", ID, "--expected", job.token, "--request", job.key(), "--reason", "held")
    check(dele.returncode != 0 and dele.stdout == "" and job.db() == job.rows, f"{w}: delete refused while the owner is held: rc={dele.returncode}")
    r, ev = start_driver(job, {}, rid=OTHER_RUN)
    check(error_line(r, "run", "busy") and ev == [], f"{w}: a second start is busy and opens nothing: rc={r.returncode} {r.stderr[:80]!r} {ev}")
    check(pm.full_inventory(job.runs) == inv and job.launches() == [] and job.db() == job.rows, f"{w}: contention changes and starts nothing")


def scenario_pause(run, label, binary, driver, point, ending):
    job = new_job(run, label, binary, driver, f"pause-{point}-{ending}")
    w = f"{label}/pause {point} {ending}"
    try:
        child = Child(job, [driver, *job.start_args(job.token, job.pairs, (DEP,))], {"RH_PAUSE_POINT": point})
        stopped = child.wait_stop()
        check(stopped, f"{w}: the driver stopped at the point")
        if not stopped:
            return
        released = point == "after_create"
        committed = point in COMMITTED_PAUSES
        check(child.events() == (EV_FULL if released else EV_HELD), f"{w}: events at the pause: {child.events()}")
        check(has_journal(job) == committed and job.launches() == [], f"{w}: journal selected iff committed, no start")
        if released:
            # The owner is gone: both edits succeed and cannot reach the run.
            s2 = job.update(ID, pm.plan_v2(), job.token)
            job.delete(ID, s2)
            check(job.db() != job.rows, f"{w}: update and delete succeeded after release")
        else:
            contention(job, child, point, w)
        if ending == "kill":
            child.kill()
            check(child.events() == EV_HELD and job.launches() == [], f"{w}: killed with the owner held, no release line, no start")
            job.catalog_free(w)
            if committed:
                after_committed(job, point, receipt=False)
            else:
                after_uncommitted(job, point)
            return
        child.cont()
        rc = child.wait_exit()
        check(rc == 0, f"{w}: continues to exit 0: rc={rc} {child.result().stderr[:80]!r}")
        child.kill()
        binding = pm.verify_private(job, RUN, job.token, job.source, job.pairs, what=w)
        pm.verify_view(job, child.result(), RUN, job.token, job.source, job.pairs, binding, point, [V1_PROMPT])
        check(child.events() == EV_FULL, f"{w}: one open, one read, one release: {child.events()}")
        check(issued(job) == issued_names(RUN), f"{w}: exactly one issue: {issued(job)}")
        job.catalog_free(w)
        if not released:
            # The refusals were contention and not a malformed request.
            s2 = job.update(ID, pm.plan_v2(), job.token)
            check(s2 != "", f"{w}: update succeeds after the run released the catalog")
        pm.verify_private(job, RUN, job.token, job.source, job.pairs, what=f"{w} after catalog edits")
    finally:
        Child.reap_all()
        job.close()


def scenario_postcopy(run, label, binary, driver, point):
    """Same-length valid source substitution after the catalog copy."""
    job = new_job(run, label, binary, driver, "postcopy-" + point)
    w = f"{label}/postcopy {point}"
    try:
        child = Child(job, [driver, *job.start_args(job.token, job.pairs, (DEP,))], {"RH_PAUSE_POINT": point})
        stopped = child.wait_stop()
        check(stopped, f"{w}: the driver stopped at the point")
        if not stopped:
            return
        edited = job.source.replace(pm.DEFAULT_LEAD.encode(), SUBSTITUTE_LEAD)
        check(edited != job.source and len(edited) == len(job.source), f"{w}: substitution is valid and the same length")
        src = job.host() / "source"
        src.write_bytes(edited)
        child.cont()
        rc = child.wait_exit()
        check(rc is not None, f"{w}: child exited within the bound")
        child.kill()
        res = child.result()
        check(all(SUBSTITUTE_LEAD.decode() not in (p or "") for p in job.prompts()), f"{w}: no launch carries the substituted bytes: {job.prompts()}")
        check(len(job.launches()) <= 1, f"{w}: at most one start")
        committed = has_journal(job)
        inv, launches = pm.full_inventory(job.runs), len(job.launches())
        refuses(job.noko(job.resume_args(job.pairs, (DEP,))), f"{w}: resume of the damaged store")
        if committed:
            for name, argv in job.readers().items():
                rr = job.noko(argv)
                check(rr.returncode != 0 and rr.stdout == "", f"{w}: reader {name} refuses the damaged store: rc={rr.returncode}")
        check(pm.full_inventory(job.runs) == inv and len(job.launches()) == launches, f"{w}: refusals write and start nothing")
        if committed:
            src.write_bytes(job.source)
            pm.verify_private(job, RUN, job.token, job.source, job.pairs, what=f"{w} restored")
            rr = job.noko(job.resume_args(job.pairs, (DEP,)))
            v = pm.view_of(rr)
            check(rr.returncode == 0 and (v.get("terminal") or {}).get("cause") == "succeeded" and v.get("snapshot") == job.token,
                  f"{w}: the restored store completes: rc={rr.returncode} {rr.stderr[:80]!r}")
            check(job.prompts() == [V1_PROMPT] and issued(job) == issued_names(RUN), f"{w}: one start and one issue after restoration")
        else:
            check(res.returncode != 0 and job.launches() == [], f"{w}: uncommitted start was refused with no start")
            r = job.noko(job.start_args(job.token, job.pairs, (DEP,), rid=OTHER_RUN))
            b = pm.verify_private(job, OTHER_RUN, job.token, job.source, job.pairs, what=f"{w} reissue")
            pm.verify_view(job, r, OTHER_RUN, job.token, job.source, job.pairs, b, f"{w} reissue", [V1_PROMPT])
            check(not has_journal(job), f"{w}: the damaged run was never promoted")
        check(job.db() == job.rows, f"{w}: catalog rows unchanged")
    finally:
        Child.reap_all()
        job.close()


INERT_VARIANTS = [
    {"RH_CRASH_POINT": "create_unknown_ack", "RH_FAIL_PROBE": "revalidate_fail", "RH_PAUSE_POINT": "catalog_begin_selected"},
    {"RH_CRASH_POINT": "before_initial_receipt", "RH_FAIL_PROBE": "release_fail", "RH_PAUSE_POINT": "after_create"},
    {"RH_CRASH_POINT": "catalog_before_create", "RH_PAUSE_POINT": "create_after_select"},
    {"RH_CRASH_POINT": "after_receipt_commit:1", "RH_PAUSE_POINT": "catalog_after_create", "RH_FAIL_PROBE": "release_fail"},
]


def scenario_inert(run, label, binary, driver, index):
    job = new_job(run, label, binary, driver, f"inert{index}")
    w = f"{label}/inert{index}"
    try:
        child = Child(job, [binary, *job.start_args(job.token, job.pairs, (DEP,))], INERT_VARIANTS[index])
        rc = child.wait_exit()
        check(rc == 0 and not child.stopped, f"{w}: hook variables change nothing: rc={rc} stopped={child.stopped}")
        child.kill()
        check(child.events() == [], f"{w}: no counter line is written: {child.events()}")
        b = pm.verify_private(job, RUN, job.token, job.source, job.pairs, what=w)
        pm.verify_view(job, child.result(), RUN, job.token, job.source, job.pairs, b, w, [V1_PROMPT])
        check(issued(job) == issued_names(RUN) and job.db() == job.rows, f"{w}: one issue, rows unchanged")
    finally:
        Child.reap_all()
        job.close()


def scenario_binaries(debug, speed, driver):
    data = {n: Path(p).read_bytes() for n, p in check_modes.given((("debug", debug), ("speed", speed), ("driver", driver)))}
    for name in (n for n in data if n != "driver"):
        for hook in HOOK_NAMES:
            check(hook not in data[name], f"{name}: binary does not carry {hook.decode()}")
    for hook in DRIVER_ONLY_NAMES:
        check(hook in data["driver"], f"driver: binary carries {hook.decode()} (positive control)")


# ---------------------------------------------------------------------------
def main(argv):
    if not __debug__:
        raise SystemExit("assertions are required")
    if len(argv) != 4 or not all(os.path.isabs(a) for a in argv[1:] if a) or not (argv[1] and argv[3]):
        raise SystemExit(USAGE)
    debug, speed, driver = (str(Path(a).resolve(strict=True)) if a else "" for a in argv[1:])
    if len({debug, speed, driver}) != 3:
        raise SystemExit("DEBUG, SPEED and DRIVER must be three different binaries")
    scenarios = [(f"cut-{p[0]}", (lambda point: lambda *a: scenario_cut(*a, point))(p[0])) for p in CRASH_POINTS]
    scenarios += [("unknown", scenario_unknown), ("release", scenario_release), ("revalidate", scenario_revalidate)]
    for point in PAUSE_POINTS:
        scenarios.append((f"pause-{point}-continue", (lambda pt: lambda *a: scenario_pause(*a, pt, "continue"))(point)))
    for point in KILL_POINTS:
        scenarios.append((f"pause-{point}-kill", (lambda pt: lambda *a: scenario_pause(*a, pt, "kill"))(point)))
    for point in POSTCOPY_POINTS:
        scenarios.append((f"postcopy-{point}", (lambda pt: lambda *a: scenario_postcopy(*a, pt))(point)))
    for i in range(len(INERT_VARIANTS)):
        scenarios.append((f"inert{i}", (lambda n: lambda *a: scenario_inert(*a, n))(i)))
    run = pm.scratch_root()
    try:
        try:
            scenario_binaries(debug, speed, driver)
        except Exception as exc:
            check(False, f"binaries raised {type(exc).__name__}: {exc}")
        print(f"binaries: done (checked={pm.checked} failures={len(pm.failures)})", flush=True)
        for label, binary in check_modes.given((("debug", debug), ("speed", speed))):
            for name, fn in scenarios:
                try:
                    fn(run, label, binary, driver)
                except Exception as exc:  # a crashed scenario is a failed gate, never a skip
                    check(False, f"{label}/{name} raised {type(exc).__name__}: {exc}")
                finally:
                    Child.reap_all()
                print(f"{label}/{name}: done (checked={pm.checked} failures={len(pm.failures)})", flush=True)
    finally:
        Child.reap_all()
        shutil.rmtree(run, ignore_errors=True)
    print("labelled gaps: GAP-POWER GAP-CLOSE GAP-BORROW GAP-RIGHTS GAP-LEGACY GAP-ROUTE GAP-RACE (see the module docstring)")
    print(f"catalog durable driver check: scenarios={pm.Job.count} checked={pm.checked} failures={len(pm.failures)}")
    return 1 if pm.failures else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
