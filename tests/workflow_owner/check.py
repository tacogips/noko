"""Observe real workflow records calls in a privately staged driver."""

from contextlib import contextmanager
import difflib
import fcntl
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import signal
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
HERE = Path(__file__).resolve().parent
SERVICE = Path("odin/records/client/service")
PROCESS = Path("odin/records/process")
HOST = Path("odin/statestep/host")
TIMEOUT = 20
FILES = ("records.sqlite", "records.lock")

sys.path.insert(0, str(ROOT / "scripts"))
import check_modes
import fault_controls


def instrument(stage, path, anchor, addition, diff):
    source = stage / path
    old = source.read_text()
    if old.count(anchor) != 1:
        raise AssertionError(f"observer anchor changed in {path}: {anchor!r}")
    new = old.replace(anchor, addition)
    fault_controls.adapt(source, anchor, addition)
    diff.extend(difflib.unified_diff(old.splitlines(True), new.splitlines(True), str(path), str(path)))


def stage_driver(scratch, events, base_only):
    spec = importlib.util.spec_from_file_location("workflow_owner_staging", ROOT / "tests/command_steps/mutations.py")
    staging = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(staging)
    work = Path(tempfile.mkdtemp(prefix="workflow-owner.", dir=scratch))
    stage = staging.stage(work, "src")
    revision = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=ROOT, text=True).strip()
    if base_only:
        revision = "dc222b576e5ce684d2f3b280042a0e992046835e"
        (stage / "odin").rename(work / "candidate-sources")
        with tempfile.TemporaryFile(dir=work) as archive:
            subprocess.run(["git", "archive", revision, "odin"], cwd=ROOT, stdout=archive, check=True)
            archive.seek(0)
            subprocess.run(["tar", "-xf", "-"], cwd=stage, stdin=archive, check=True)
    diff = []
    service_file = SERVICE / "service_darwin.odin"
    instrument(stage, service_file, 'import "base:intrinsics"', 'import "base:intrinsics"\nimport "core:fmt"', diff)
    anchor = "\tframe, fail := client.reply_frame(id, status_of(oerr), out, allocator)"
    instrument(stage, service_file, anchor, """\tobserve_hold(fmt.tprintf("reply %v %v %s", req.op, req.kind, req.key),
\t             fmt.tprintf("%d %v %t %d", id, oerr, res.applied, res.revision))
""" + anchor, diff)
    install_observer(stage, SERVICE, "recordsservice", events, diff)
    if not base_only:
        lifecycle_instrumentation(stage, events, diff)
    (work / "observer.diff").write_text("".join(diff))
    binary = work / "driver"
    argv = ["odin", "build", "odin/runhost/tests/driver", *check_modes.plain(), "-define:RUNHOST_DRIVER=true",
            "-out:" + str(binary)]
    done = subprocess.run(argv, cwd=stage, capture_output=True, text=True, timeout=180)
    log = work / "build.log"
    log.write_text(f"revision={revision}\ncommand={argv!r}\n{done.stdout}{done.stderr}\nexit={done.returncode}\n")
    print(f"observer build exit={done.returncode} log={log} insertions={work / 'observer.diff'}", flush=True)
    done.check_returncode()
    return binary


def install_observer(stage, package_dir, package, events, diff):
    path = package_dir / "observer_darwin.odin"
    target = stage / path
    shutil.copyfile(HERE / "observer.odin", target)
    fault_controls.adapt(target, "OBSERVER_PACKAGE", package)
    fault_controls.adapt(target, "OBSERVER_DIRECTORY", json.dumps(str(events)))
    source = target.read_text()
    diff.extend(difflib.unified_diff([], source.splitlines(True), "/dev/null", str(path)))


def lifecycle_instrumentation(stage, events, diff):
    parent = PROCESS / "parent_darwin.odin"
    child = PROCESS / "child_darwin.odin"
    host = HOST / "records_darwin.odin"
    for path in (parent, child):
        instrument(stage, path, 'import "core:c"', 'import "core:c"\nimport "core:fmt"', diff)
    anchor = "\tif h.close_failed {return .Descriptor}"
    instrument(stage, parent, anchor,
               '''\tclosed := null < 0
\tfor fd in child {closed = closed && fd < 0}
\tobserve_event(fmt.tprintf("spawn.%d", pid), fmt.tprintf("%d %t", pid, closed))
''' + anchor, diff)
    anchor = "\tdefer {h.result.close_failed = h.close_failed}"
    instrument(stage, parent, anchor, """\tdefer {
\t\th.result.close_failed = h.close_failed
\t\tif h.pid > 0 {
\t\t\tstatus: c.int
\t\t\tgone := ro_waitpid(c.int(h.pid), &status, RO_WNOHANG) == -1 && posix.errno() == .ECHILD
\t\t\tclosed := h.dir < 0 && !h.control.open
\t\t\tfor fd in h.clients {closed = closed && fd < 0}
\t\t\tobserve_event(fmt.tprintf("reap.%d", h.pid),
\t\t\t    fmt.tprintf("%d %d %t %t %t %t %d %v", h.pid, h.result.code,
\t\t\t        h.result.killed, h.result.reaped, gone, closed && !h.close_failed, h.child_code, h.owner_error))
\t\t}
\t}""", diff)
    anchor = "\tchannels, chok := service.owner_channels(cfg.bindings)"
    instrument(stage, child, anchor, '\tobserve_hold("before-open", "directory-pinned")\n' + anchor, diff)
    anchor = "\tready.attempted = true"
    instrument(stage, child, anchor, '\tobserve_hold("before-ready", "channels-adopted")\n' + anchor, diff)
    anchor = "\tstart := time.tick_now()"
    instrument(stage, host, anchor, '''\tobserve_snapshot("before")
\tdefer if !ok {observe_snapshot("after")}
''' + anchor, diff)
    anchor = "\tout.client = c"
    instrument(stage, host, anchor, anchor + '''\n\tobserve_wire(c)
\tobserve_hold("client-adopted", fmt.tprintf("%d", out.owner.pid))''', diff)
    anchor = "\tresult := process.records_owner_stop(&r.owner)"
    instrument(stage, host, anchor, anchor + '\n\tobserve_snapshot("after")', diff)
    template = (HERE / "host_observer.odin").read_text()
    path = HOST / "host_observer_darwin.odin"
    (stage / path).write_text(template)
    diff.extend(difflib.unified_diff([], template.splitlines(True), "/dev/null", str(path)))
    install_observer(stage, HOST, "statestephost", events, diff)
    install_observer(stage, PROCESS, "recordsprocess", events, diff)


def process_tree(parent):
    done = subprocess.run(["/bin/ps", "-axo", "pid=,ppid="], check=True,
                          capture_output=True, text=True, timeout=3)
    pairs = [tuple(map(int, line.split())) for line in done.stdout.splitlines()]
    descendants = {parent}
    while True:
        new = {pid for pid, ppid in pairs if ppid in descendants} - descendants
        if not new:
            return descendants
        descendants.update(new)


def descriptor_inventory(pid):
    done = subprocess.run(["/usr/sbin/lsof", "-nP", "-a", "-p", str(pid), "-F0pfDi"], check=True,
                          capture_output=True, text=True, timeout=3)
    if done.stdout.split("\0", 1)[0] != f"p{pid}" or done.stderr:
        raise AssertionError(f"incomplete FD inspection for {pid}: {done.stderr!r}")
    inventory = {}
    for record in done.stdout.splitlines()[1:]:
        fields = {item[0]: item[1:] for item in record.split("\0") if item}
        if fields.get("f", "").isdigit() and "D" in fields and "i" in fields:
            inventory[int(fields["f"])] = (int(fields["D"], 16), int(fields["i"]))
    return inventory


def assert_holders(parent, child, directory):
    identities = {}
    for name in FILES:
        st = (directory / name).stat()
        identities[name] = st.st_dev, st.st_ino
    parent_inventory = descriptor_inventory(parent)
    extra = [name for name, identity in identities.items() if identity in parent_inventory.values()]
    if extra:
        raise AssertionError(f"workflow parent holds {', '.join(extra)}: pid {parent}")
    inventories = {pid: descriptor_inventory(pid) for pid in process_tree(parent) - {parent}}
    for name, identity in identities.items():
        holders = {pid for pid, fds in inventories.items() if identity in fds.values()}
        if holders != {child}:
            raise AssertionError(f"{name} holders {holders}, expected live owner {child}")


def negative_control(scratch):
    directory = Path(tempfile.mkdtemp(prefix="parent-holder.", dir=scratch))
    for name in FILES:
        (directory / name).touch(mode=0o600)
    with (directory / FILES[0]).open("rb"), (directory / FILES[1]).open("rb"):
        inventory = descriptor_inventory(os.getpid())
        for name in FILES:
            st = (directory / name).stat()
            assert (st.st_dev, st.st_ino) in inventory.values(), f"negative control never held {name}"
        try:
            assert_holders(os.getpid(), -1, directory)
        except AssertionError as error:
            if "workflow parent holds records.sqlite" in str(error):
                return
            raise
    raise AssertionError("observer accepted a parent holding both records files")


@contextmanager
def launch(harness, box, nodes, run_id=7, state=None, allow=()):
    plan = harness.write_plan(box.h, nodes, name=f"held{run_id}.json")
    argv = box.argv("run", plan, run_id=run_id, state=state or box.state, allow=allow)
    with subprocess.Popen(argv, cwd=box.h.root, env=box.h.env(None), process_group=0,
                          stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as job:
        try:
            yield job
        finally:
            try:
                os.killpg(job.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            if job.poll() is None:
                job.communicate(timeout=TIMEOUT)


def complete(job):
    out, err = job.communicate(timeout=TIMEOUT)
    return subprocess.CompletedProcess(job.args, job.returncode, out, err)


def arrive(events, job, selector):
    deadline = time.monotonic() + TIMEOUT
    while time.monotonic() < deadline:
        for path in events.glob("held.*"):
            pid, parent, detail = path.read_text().strip().split(" ", 2)
            if detail.startswith(selector + " "):
                path.rename(events / f"observed.{pid}")
                return int(pid), int(parent), detail.removeprefix(selector + " ").split()
        if job.poll() is not None:
            raise AssertionError(f"{selector} never arrived: {complete(job)!r}")
        time.sleep(0.005)
    raise AssertionError(f"timed out waiting for {selector}")


def arm(events, selector):
    pending = events / ".arm"
    pending.write_text(selector)
    pending.replace(events / "arm")


def release(events, pid):
    (events / f"release.{pid}").touch(mode=0o600)


def event_paths(events, label, parent):
    return list(events.glob(f"{label}.*.{parent}"))


def event_words(path):
    return path.read_text().strip().split()


def wait_for(predicate, description, timeout=TIMEOUT):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        found = predicate()
        if found:
            return found
        time.sleep(0.005)
    raise AssertionError(f"timed out waiting for {description}")


def process_gone(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return True
    return False


def kv(harness, op, key, **config):
    return [harness.seed(), harness.records("k", "kv-" + op, {"key": key, **config})]


def page(harness, action, **config):
    return [harness.seed('{"s":{"t":"{{x}}"}}'),
            harness.records("p", "page-state", {"action": action, "pageId": "p", **config})]


def checkpoint(harness, action, **config):
    return [harness.seed(),
            harness.records("c", "collection-checkpoint", {"action": action, "key": "k", **config})]


def observe_call(harness, events, box, nodes, selector, revision, applied, run_id=7, base_only=False):
    arm(events, selector)
    with launch(harness, box, nodes, run_id) as job:
        pid, ppid, fields = arrive(events, job, selector)
        try:
            assert_holders(job.pid, pid, box.state / "records")
            harness.expect(ppid == job.pid and pid != job.pid, f"owner {pid} is a direct child of {job.pid}")
            if not base_only:
                harness.expect((events / f"spawn.{pid}.{job.pid}").is_file(), f"launcher recorded owner {pid}")
        except AssertionError as error:
            harness.expect(False, str(error))
        finally:
            release(events, pid)
        harness.expect(int(fields[0]) > 0 and fields[1:] == ["None", str(applied).lower(), str(revision)],
                       f"{selector} applied={applied} at revision {revision}: {fields!r}")
        harness.succeeded(complete(job), selector + " completed")
        if not base_only:
            words = event_words(events / f"reap.{pid}.{job.pid}")
            harness.expect(words[3:6] == ["0", "false", "true"], f"owner shut down cooperatively: {words!r}")
    return job.pid


def wire_denials(harness, events, binary, scratch):
    b = harness.Box(binary, scratch, "owner_wire")
    (events / "wire").touch(mode=0o600)
    with launch(harness, b, kv(harness, "get", "wire")) as job:
        harness.succeeded(complete(job), "authorized read survives the two wire refusals")
    words = event_words(events / f"wire.{job.pid}")
    harness.expect(words[2:] == ["Denied", "Denied", "2"], f"both requests reached the owner: {words!r}")
    harness.succeeded(b.run(kv(harness, "get", "wire", scope="ungranted"), run_id=8, allow=["kv:ungranted"]),
                      "authorized read of the previously ungranted scope")
    harness.expect([row["found"] for row in b.outputs("get")] == [False, False],
                   "wire refusals left both scopes unchanged")


def contention(harness, events, binary, scratch):
    items = [{"id": "1", "version": "a"}]
    checkpoint_write = checkpoint(harness, "record", expectedRevision=0, items=items, cursor=None)
    cases = [
        ("reply Head Ordinary serialized", kv(harness, "set", "serialized", value=1),
         kv(harness, "set", "other", value=2), False),
        ("reply Get Internal noko/page-state/flow-checkpoint/" + hashlib.sha256(b"k").hexdigest(),
         checkpoint_write, checkpoint_write, True),
    ]
    for selector, first, second, conflict in cases:
        a = harness.Box(binary, scratch, "owner_first")
        b = harness.Box(binary, scratch, "owner_contender")
        arm(events, selector)
        with launch(harness, a, first) as earlier:
            pid, _, _ = arrive(events, earlier, selector)
            with launch(harness, b, second, state=a.state) as later:
                wait_for(lambda: any(event_words(p)[-2:] == ["68", "In_Use"]
                                     for p in event_paths(events, "reap", later.pid)),
                         "a valid Open/In_Use READY under contention", timeout=4)
                release(events, pid)
                harness.succeeded(complete(earlier), "first workflow keeps the lock through its write")
                result = complete(later)
                if conflict:
                    harness.refused(result, "collection-checkpoint", "conflict")
                else:
                    harness.succeeded(result, "second KV workflow runs after the first")
        if conflict:
            harness.succeeded(a.run(checkpoint(harness, "load"), run_id=8), "checkpoint reopens after contention")
            harness.expect([row["revision"] for row in a.payloads()] == [1, 1],
                           "checkpoint contention advanced the revision once")
        else:
            for run_id, (key, expected) in enumerate((("serialized", 1), ("other", 2)), start=8):
                harness.succeeded(a.run(kv(harness, "get", key), run_id=run_id), f"reopen serialized KV {key}")
                harness.expect(a.outputs("get")[-1]["value"] == expected, f"serialized KV {key} preserved")

    a = harness.Box(binary, scratch, "owner_page_race_first")
    b = harness.Box(binary, scratch, "owner_page_race_second")
    nodes = page(harness, "update", expectedRevision=0, state={"n": 1})
    selector = "reply Set Internal noko/page-state/70"
    arm(events, selector)
    with launch(harness, a, nodes) as first:
        pid, _, _ = arrive(events, first, selector)
        with launch(harness, b, page(harness, "update", expectedRevision=0, state={"n": 2}), state=a.state) as second:
            wait_for(lambda: any(event_words(p)[-1] == "In_Use" for p in event_paths(events, "reap", second.pid)),
                     "page update competing behind the first owner", timeout=4)
            release(events, pid)
            harness.succeeded(complete(first), "first CAS wins the page race")
            harness.refused(complete(second), "page-state", "conflict")
    harness.succeeded(a.run(page(harness, "load"), run_id=8), "load after two racing CAS requests")
    harness.expect([row["revision"] for row in a.payloads()] == [1, 1] and
                   a.payloads()[-1]["state"] == {"n": 1}, "the page race advanced exactly once")


def bounded_contention(harness, events, binary, scratch):
    b = harness.Box(binary, scratch, "owner_locked")
    nodes = kv(harness, "set", "busy", value=1)
    harness.succeeded(b.run(kv(harness, "get", "busy")), "prepare the store for an independent lock")
    with (b.state / "records" / "records.lock").open("rb") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        started = time.monotonic()
        with launch(harness, b, nodes, run_id=8) as job:
            harness.refused(complete(job), "kv-set", "busy")
        elapsed = time.monotonic() - started
        harness.expect(4.7 <= elapsed < 8, f"one bounded acquisition budget under contention: {elapsed:.2f}s")
        with launch(harness, b, nodes, run_id=9) as job:
            wait_for(lambda: any(event_words(p)[-1] == "In_Use" for p in event_paths(events, "reap", job.pid)),
                     "contention before SIGINT", timeout=4)
            job.send_signal(signal.SIGINT)
            result = complete(job)
            harness.expect(harness.cause(result) == "cancelled", "stop during contention " + harness.describe(result))
        fcntl.flock(lock, fcntl.LOCK_UN)
    harness.succeeded(b.run(kv(harness, "get", "busy"), run_id=10), "reopen after Busy and stop")
    harness.expect([row["found"] for row in b.outputs("get")] == [False, False], "contention caused no write")


def replacement(harness, events, binary, scratch):
    b = harness.Box(binary, scratch, "owner_replaced")
    arm(events, "before-open")
    with launch(harness, b, kv(harness, "set", "substituted", value=1)) as job:
        pid, _, _ = arrive(events, job, "before-open")
        original = b.state / "records"
        held = b.state / "held"
        original.rename(held)
        original.mkdir(mode=0o700)
        release(events, pid)
        harness.refused(complete(job), "kv-set", "unsafe")
    harness.expect(not list(original.iterdir()) and not list(held.iterdir()), "substitution left both directories untouched")
    original.rmdir()
    held.rename(original)
    harness.succeeded(b.run(kv(harness, "get", "substituted"), run_id=8), "the original directory still reopens")
    harness.expect(b.outputs("get")[-1]["found"] is False, "no write after directory substitution")


def startup_cuts(harness, events, binary, scratch):
    for stop in (False, True):
        b = harness.Box(binary, scratch, "owner_startup_cut")
        arm(events, "before-ready")
        with launch(harness, b, kv(harness, "set", "startup", value=1)) as job:
            pid, ppid, _ = arrive(events, job, "before-ready")
            harness.expect(ppid == job.pid and pid != job.pid, "startup barrier reached by the owned child")
            assert_holders(job.pid, pid, b.state / "records")
            if stop:
                job.send_signal(signal.SIGINT)
                done = complete(job)
                harness.expect(harness.cause(done) == "cancelled", "stop before READY " + harness.describe(done))
            else:
                os.kill(pid, signal.SIGKILL)
                harness.refused(complete(job), "kv-set", "storage")
            harness.expect(not (events / "arm").exists(), "startup barrier was consumed")
        harness.succeeded(b.run(kv(harness, "get", "startup"), run_id=8), "immediate reopen after interrupted READY")
        harness.expect(b.outputs("get")[-1]["found"] is False, "interrupted startup never dispatched a write")


def reply_cuts(harness, events, binary, scratch):
    item = {"id": "1", "version": "a"}
    checkpoint_load = checkpoint(harness, "load")
    cases = [
        ("Get Ordinary read-loss", kv(harness, "get", "read-loss"), kv(harness, "get", "read-loss"), "kv-get", False, False),
        ("Head Ordinary head-loss", kv(harness, "set", "head-loss", value=1), kv(harness, "get", "head-loss"), "kv-set", False, False),
        ("Set Ordinary committed", kv(harness, "set", "committed", value=1), kv(harness, "get", "committed"), "kv-set", True, False),
        ("Get Ordinary readback", kv(harness, "set", "readback", value=1), kv(harness, "get", "readback"), "kv-set", True, False),
        ("Set Internal noko/page-state/70", page(harness, "update", expectedRevision=0, state={"n": 1}),
         page(harness, "load"), "page-state", True, False),
        ("Set Internal noko/page-state/70", page(harness, "update", expectedRevision=0, state={"n": 1}),
         page(harness, "load"), "page-state", True, True),
        ("Get Internal noko/page-state/flow-checkpoint/" + hashlib.sha256(b"k").hexdigest(),
         checkpoint(harness, "record", expectedRevision=0, cursor=None, items=[item]),
         checkpoint_load, "collection-checkpoint", False, False),
    ]
    for match, nodes, reopen, op, committed, stall in cases:
        b = harness.Box(binary, scratch, "owner_reply_cut")
        selector = "reply " + match
        arm(events, selector)
        with launch(harness, b, nodes) as job:
            pid, _, fields = arrive(events, job, selector)
            harness.expect((events / f"spawn.{pid}.{job.pid}").is_file(), "reply cut reached the spawned owner")
            if committed:
                harness.expect(int(fields[0]) > 0 and fields[1] == "None" and fields[3] == "1" and
                               (not match.startswith("Set ") or fields[2] == "true"),
                               f"reply cut found a committed revision 1: {fields!r}")
            if not stall:
                os.kill(pid, signal.SIGKILL)
            done = complete(job)
            if committed:
                harness.expect(harness.cause(done) == "ambiguous" and harness.view(done).get("highest_attempt") == "2",
                               "lost write reply is ambiguous " + harness.describe(done))
            else:
                harness.refused(done, op, "storage")
            if stall:
                reaped = event_words(events / f"reap.{pid}.{job.pid}")
                harness.expect(reaped[3:5] == ["-9", "true"], f"stalled owner required SIGKILL: {reaped!r}")
        if committed:
            before = b.h.snapshot()
            again = b.call("resume")
            harness.expect(harness.cause(again) == "ambiguous" and harness.view(again).get("highest_attempt") == "2" and
                           b.h.snapshot() == before, "ordinary resume did not redispatch " + harness.describe(again))
        _, kind, key = match.split(" ", 2)
        observe_call(harness, events, b, reopen, f"reply Get {kind} {key}", int(committed), False, run_id=8)
        if op.startswith("kv-"):
            row = b.outputs("get")[-1]
            harness.expect(row["found"] is committed and
                           (not committed or row["value"] == 1),
                           f"KV reopen observes precisely the expected row: {row!r}")
        else:
            row = b.payloads()[-1]
            harness.expect(row["revision"] == int(committed) and (not committed or row["state"] == {"n": 1}),
                           f"internal reopen observes precisely the expected revision: {row!r}")


def parent_eof(harness, events, binary, scratch):
    b = harness.Box(binary, scratch, "owner_parent_eof")
    arm(events, "client-adopted")
    with launch(harness, b, kv(harness, "set", "eof", value=1)) as job:
        pid, _, words = arrive(events, job, "client-adopted")
        child = int(words[0])
        harness.expect(pid == job.pid, "workflow paused after adopting its client")
        assert_holders(job.pid, child, b.state / "records")
        job.kill()
        harness.expect(complete(job).returncode == -signal.SIGKILL, "workflow died with its control socket open")
        wait_for(lambda: process_gone(child), f"owner {child} to exit on parent control EOF", timeout=5)
    harness.succeeded(b.run(kv(harness, "get", "eof"), run_id=8), "reopen immediately after parent death")
    harness.expect(b.outputs("get")[-1]["found"] is False, "parent died before dispatch")
    return job.pid


def verify_lifecycle(harness, events, abandoned):
    owners = 0
    parents = set()
    for spawn in events.glob("spawn.*.*"):
        _, child, parent = spawn.name.split(".")
        owners += 1
        parents.add(parent)
        harness.expect(event_words(spawn)[2:] == [child, "true"], f"child-side descriptors closed for {child}")
        if int(parent) in abandoned:
            harness.expect(process_gone(int(child)), f"parentless owner {child} is gone")
            continue
        path = events / f"reap.{child}.{parent}"
        words = event_words(path) if path.is_file() else []
        harness.expect(len(words) == 10 and words[0] == parent and words[2] == child and
                       words[5:8] == ["true", "true", "true"],
                       f"waitpid, ECHILD and descriptor closure for owner {child}: {words!r}")
        harness.expect(process_gone(int(child)), f"owner {child} is gone")
    harness.expect(owners >= 20, f"observed real owner launches across the gate: {owners}")
    for parent in parents - {str(pid) for pid in abandoned}:
        before = set(event_words(events / f"before.{parent}")[2:])
        after = set(event_words(events / f"after.{parent}")[2:])
        # The coordinator writes its journal on another thread. Its open
        # descendants of the held run store can come and go while this worker
        # captures the complete FD tables. Sockets and state descriptors are
        # still compared by descriptor number and filesystem identity.
        stores = [word.split(":", 4)[4] for word in before & after
                  if word.endswith("/store") and word.split(":", 4)[4].startswith(str(events.parent) + "/")]
        changed = {word for word in before ^ after
                   if not any(word.split(":", 4)[4].startswith(store + "/") for store in stores)}
        harness.expect(not changed, f"worker FD inventory restored for {parent}: {sorted(changed)!r}")


def run(harness, scratch, output, base_only=False):
    events = Path(tempfile.mkdtemp(prefix="owner-events.", dir=scratch))
    binary = stage_driver(output, events, base_only)
    try:
        journeys(harness, scratch, events, binary, base_only)
    finally:
        evidence = binary.parent / "events"
        shutil.copytree(events, evidence)
        print(f"observer events: {evidence}", flush=True)


def journeys(harness, scratch, events, binary, base_only):
    b = harness.Box(binary, scratch, "workflow_owner_pid")
    templated = kv(harness, "set", "last", valueTemplate={"count": "{{n}}"})
    templated[0] = harness.seed('{"n":3}')
    observe_call(harness, events, b, templated, "reply Set Ordinary last", 1, True, base_only=base_only)
    negative_control(scratch)
    if base_only:
        return
    observe_call(harness, events, b, kv(harness, "get", "last"), "reply Get Ordinary last", 1, False, run_id=8)
    harness.expect(b.outputs("get")[-1]["value"] == {"count": 3}, "the second run reads the typed template")
    b = harness.Box(binary, scratch, "owner_page")
    update = page(harness, "update", expectedRevision=0, state="{{s}}")
    observe_call(harness, events, b, update, "reply Set Internal noko/page-state/70", 1, True)
    observe_call(harness, events, b, page(harness, "load"), "reply Get Internal noko/page-state/70", 1, False, run_id=8)
    harness.refused(b.run(update, run_id=9), "page-state", "conflict")
    harness.succeeded(b.run(page(harness, "load"), run_id=10), "load after stale page update")
    harness.expect(len(b.payloads()) == 3 and
                   all(row["revision"] == 1 and row["state"] == {"t": "{{x}}"} for row in b.payloads()),
                   "page holder runs and stale refusal preserve literal state at revision 1")

    for case in (harness.case_kv, harness.case_scope, harness.case_checkpoint):
        case(binary, scratch)
    checkpoint_round_trip(harness, binary, scratch)
    wire_denials(harness, events, binary, scratch)
    contention(harness, events, binary, scratch)
    bounded_contention(harness, events, binary, scratch)
    replacement(harness, events, binary, scratch)
    startup_cuts(harness, events, binary, scratch)
    reply_cuts(harness, events, binary, scratch)
    abandoned = parent_eof(harness, events, binary, scratch)
    verify_lifecycle(harness, events, {abandoned})


def checkpoint_round_trip(harness, binary, scratch):
    b = harness.Box(binary, scratch, "owner_checkpoint")
    items = [{"id": "1", "version": "a"}, {"id": "2", "version": "a"}]
    record = checkpoint(harness, "record", expectedRevision=0, items=items, cursor=None)
    ack = checkpoint(harness, "acknowledge", expectedRevision=1, items=items[:1])
    harness.succeeded(b.run(record), "record checkpoint in the private owner")
    harness.succeeded(b.run(ack, run_id=8), "acknowledge checkpoint in a second run")
    harness.refused(b.run(ack, run_id=9), "collection-checkpoint", "conflict")
    harness.succeeded(b.run(checkpoint(harness, "load"), run_id=10), "load the acknowledged checkpoint")
    payloads = b.payloads()
    harness.expect(len(payloads) == 3 and [row["revision"] for row in payloads] == [1, 2, 2] and
                   payloads[-1]["pending"] == items[1:] and payloads[-1]["acknowledged"] == items[:1],
                   f"checkpoint stale refusal preserved revision and typed rows: {payloads!r}")
