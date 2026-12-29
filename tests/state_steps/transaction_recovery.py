"""Cut real records transactions at their owner transport boundary."""
from contextlib import contextmanager
import fcntl
import importlib.util
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import tempfile

import transactions as tx


def load_module(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def stage_driver(root, output):
    observer = load_module("transaction_owner_observer", root / "tests/workflow_owner/check.py")
    work = Path(tempfile.mkdtemp(prefix="transaction-owner.", dir=output))
    events = work / "events"
    events.mkdir()
    stage = work / "source"
    stage.mkdir()
    shutil.copytree(root / "odin", stage / "odin")
    (stage / "vendor").symlink_to(root / "vendor", target_is_directory=True)
    diff = []
    file = observer.SERVICE / "service_darwin.odin"
    observer.instrument(stage, file, 'import "base:intrinsics"', 'import "base:intrinsics"\nimport "core:fmt"', diff)
    anchor = "\tres, oerr := owner.call(o, oreq, allocator)"
    observer.instrument(stage, file, anchor, '''	observe_hold(fmt.tprintf("request %v %v %s", req.op, req.kind, req.key), fmt.tprintf("%d", id))
''' + anchor, diff)
    anchor = "\tframe, fail := client.reply_frame(id, status_of(oerr), out, allocator)"
    observer.instrument(stage, file, anchor, '''	observe_hold(fmt.tprintf("reply %v %v %s", req.op, req.kind, req.key),
	             fmt.tprintf("%d %v %t %d", id, oerr, res.applied, res.revision))
''' + anchor, diff)
    observer.install_observer(stage, observer.SERVICE, "recordsservice", events, diff)
    observer.lifecycle_instrumentation(stage, events, diff)
    host = observer.HOST / "records_darwin.odin"
    anchor = "\treason := statestep.Reason.Storage"
    observer.instrument(stage, host, anchor, anchor + "\n\tobserved_start := start", diff)
    anchor = "\t\tleft := LOCK_WAIT - time.tick_since(start)\n"
    observer.instrument(stage, host, anchor, '''		if reason == .Busy && posix.unlink(fmt.ctprintf("%s/late-retry", observer_dir)) == .OK {
			observed_start = time.tick_add(time.tick_now(), 300 * time.Millisecond - LOCK_WAIT)
		}
		left := LOCK_WAIT - time.tick_since(observed_start)
''', diff)
    (work / "observer.diff").write_text("".join(diff))
    binary = work / "driver"
    argv = ["odin", "build", "odin/runhost/tests/driver", *observer.check_modes.plain(),
            "-define:RUNHOST_DRIVER=true", "-out:" + str(binary)]
    done = subprocess.run(argv, cwd=stage, capture_output=True, text=True, timeout=180)
    log = work / "build.log"
    log.write_text(f"command={argv!r}\n{done.stdout}{done.stderr}\nexit={done.returncode}\n")
    print(f"transaction observer exit={done.returncode} log={log}", flush=True)
    done.check_returncode()
    return observer, binary, events


@contextmanager
def resume(b, allow, env=None):
    argv = b.argv("resume", allow=allow)
    with subprocess.Popen(argv, cwd=b.h.root, env=b.h.env(env), stdin=subprocess.DEVNULL,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True) as job:
        try:
            yield job
        finally:
            if job.poll() is None:
                job.kill()
                job.communicate(timeout=15)


def manifest(state):
    matching = [r for r in tx.rows(state) if r[2].endswith(b"/manifest")]
    if len(matching) != 1:
        raise AssertionError(f"expected one transaction manifest, got {len(matching)}")
    return matching[0]


def setup(h, op, binary, scratch):
    j = tx.Journey(h, binary, scratch, "transaction_cut")
    if op == tx.QUEUE:
        j.call(op, tx.queue_config("enqueue", "initial", value={"fifo": 1}))
        j.call(op, tx.queue_config("enqueue", "next", value={"fifo": 2}))
        config = tx.queue_config("consume", "claim")
        expected = tx.queue_answer("claimed", value={"fifo": 1})

        def interpose():
            j.call(op, tx.queue_config("ack", "claim"), expect=tx.queue_answer("acknowledged"))
            j.call(op, tx.queue_config("consume", "next-claim"), expect=tx.queue_answer("claimed", value={"fifo": 2}))
    elif op == tx.SNAPSHOT:
        prior = tx.head_from(j.call(op, {"action": "commit", "expectedHead": None, "value": 1}), 1)
        config = {"action": "commit", "expectedHead": prior, "value": 2}
        next_head = {**prior, "version": 2}
        expected = tx.snapshot_answer(next_head, 2)

        def interpose():
            j.call(op, {"action": "commit", "expectedHead": next_head, "value": 3},
                   expect=tx.snapshot_answer({**prior, "version": 3}, 3))
    else:
        first = j.call(op, {"action": "stage", "key": "first", "serializedJSON": "null",
                            "selectedReference": None})["reference"]
        j.call(op, {"action": "stage", "key": "second", "serializedJSON": "true", "selectedReference": first})
        config = {"action": "clear", "released": True}
        expected = {"cleared": True}

        def interpose():
            reference = j.call(op, {"action": "stage", "key": "new", "serializedJSON": " [1] ",
                                    "selectedReference": None})["reference"]
            j.call(op, {"action": "load", "reference": reference},
                   expect={"found": True, "serializedJSON": " [1] "})
    return j, config, expected, interpose


def journal_copy(j, template):
    b = j.box()
    shutil.copytree(template.h.store, b.h.store, dirs_exist_ok=True)
    return b


def held_cut(h, box, allow, cut, observer, events, key):
    selector = ("request" if cut == "before" else "reply") + " Set Internal " + key
    observer.arm(events, selector)
    with resume(box, allow) as job:
        owner, parent, fields = observer.arrive(events, job, selector)
        h.expect(parent == job.pid and (events / f"spawn.{owner}.{job.pid}").is_file(),
                 "transaction boundary belongs to the real launched owner")
        if cut != "before":
            h.expect(fields[1:3] == ["None", "true"], "owner replied to one successful conditional Set")
        if cut == "lost":
            # Drop the reply at the transport while the worker stays alive.
            os.kill(owner, signal.SIGKILL)
            done = observer.complete(job)
            h.expect(h.cause(done) == "ambiguous", "lost manifest reply remains ambiguous " + h.describe(done))
            reap = observer.event_words(events / f"reap.{owner}.{job.pid}")
            h.expect(reap[5:8] == ["true", "true", "true"], "worker reaped child and closed its descriptors")
            before = box.h.snapshot()
            terminal = box.call("resume", allow=allow)
            h.expect(h.cause(terminal) == "ambiguous" and box.h.snapshot() == before,
                     "terminal resume does not redispatch a lost result")
        else:
            job.kill()
            observer.complete(job)
            if cut == "before":
                # The observer holds the child before owner.call. End it at
                # that boundary so a race with its parent-watch thread cannot
                # run the very Set that this cut is intended to exclude.
                try:
                    os.kill(owner, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            else:
                observer.release(events, owner)
        observer.wait_for(lambda: observer.process_gone(owner), "records child exits after cut")


def recover_family(h, binary, scratch, observer, events, op, cuts):
    for cut in cuts:
        j, config, expected, interpose = setup(h, op, binary, scratch)
        allow = [tx.GRANTS[op]]
        template = j.box()
        h.crashed(template, "after_dispatch:2", j.nodes(op, config), allow=allow)
        first = journal_copy(j, template)
        before = tx.rows(j.state)
        prior = manifest(j.state)
        key = prior[2].decode()
        if cut == "result":
            ended = first.call("resume", allow=allow, env={"RH_CRASH_POINT": "after_result_sync"})
            h.expect(ended.returncode == 42, "after_result_sync reached " + h.describe(ended))
        else:
            held_cut(h, first, allow, cut, observer, events, key)
        got = manifest(j.state)
        if cut == "before":
            h.expect(got == prior, "cut before manifest publication leaves the old manifest")
            if op == tx.SNAPSHOT:
                staged = [r for r in tx.rows(j.state) if b"/value/" in r[2] and r not in before]
                h.expect(len(staged) == 1, "the cut left one reusable spare payload row")
            h.succeeded(first.call("resume", allow=allow), "prepared resume completes the pending publication")
            got = manifest(j.state)
        h.expect(got[3] == prior[3] + 1, "manifest and receipt publish together at one revision")
        receipt = json.loads(got[5])["receipt"]
        answer = bytes.fromhex(receipt["output"])
        h.expect(json.loads(answer) == expected, "the manifest contains the exact new receipt at publication")
        if cut == "result":
            h.expect(answer in h.cs.results(first.h), "the cut happened after the byte-identical result synced")
        # First exercise current receipt replay, then archive replay after a
        # different ticket's advancement. A replay must issue no Set at all.
        for archive in (False, True):
            if archive:
                interpose()
            before = tx.rows(j.state)
            retry = journal_copy(j, template)
            h.succeeded(retry.call("resume", allow=allow), "independently prepared journal replays the original ticket")
            h.expect(tx.persisted_bytes(h, retry) == [answer], "receipt retry persists byte-identical result")
            h.expect(tx.rows(j.state) == before, "receipt retry changes no owner row or domain revision")


def cancelled_wait(h, binary, scratch, observer, events):
    j, config, _, _ = setup(h, tx.QUEUE, binary, scratch)
    allow = [tx.GRANTS[tx.QUEUE]]
    key = manifest(j.state)[2].decode()
    selector = "request Get Internal " + key
    observer.arm(events, selector)
    holder = j.box()
    with observer.launch(h, holder, j.nodes(tx.QUEUE, config), allow=allow) as active:
        child, _, _ = observer.arrive(events, active, selector)
        waiting = j.box()
        h.crashed(waiting, "after_dispatch:2", j.nodes(tx.QUEUE, tx.queue_config("consume", "other")), allow=allow)
        with resume(waiting, allow) as waiter:
            def refused_lock():
                return any("In_Use" in path.read_text() for path in observer.event_paths(events, "reap", waiter.pid))

            observer.wait_for(refused_lock, "a contending owner is reaped after refusing the lock")
            waiter.send_signal(signal.SIGINT)
            done = observer.complete(waiter)
            h.expect(h.cause(done) == "cancelled", "cancelled lock wait finishes without publication " + h.describe(done))
        observer.release(events, child)
        h.succeeded(observer.complete(active), "the lock holder can still publish the only FIFO claim")


def run(h, scratch, output, families=(tx.QUEUE, tx.SNAPSHOT, tx.INTENT), cuts=("before", "after", "lost", "result")):
    observer, binary, events = stage_driver(h.ROOT, output)
    for op in families:
        recover_family(h, binary, scratch, observer, events, op, cuts)
    if len(families) == 3:
        denied_before_owner(h, binary, scratch, observer, events)
        cancelled_wait(h, binary, scratch, observer, events)
        late_lock_retry(h, binary, scratch, observer, events)


def denied_before_owner(h, binary, scratch, observer, events):
    j = tx.Journey(h, binary, scratch, "owner_denials")
    queue = tx.queue_config("enqueue", "denied", value=1)
    for config, allow, reason in (
            (queue, [], "denied"),
            (queue, [tx.GRANTS[tx.SNAPSHOT]], "denied"),
            ({**queue, "storage": {**tx.MEMORY, "workflowId": "foreign"}}, [tx.GRANTS[tx.QUEUE]], "denied")):
        b = j.box()
        with observer.launch(h, b, j.nodes(tx.QUEUE, config), allow=allow) as job:
            h.refused(observer.complete(job), tx.QUEUE, reason)
            h.expect(not observer.event_paths(events, "spawn", job.pid), "authorization refusal starts no records owner")
    h.expect(not any(j.state.iterdir()), "authorization refusal creates no state area")


def late_lock_retry(h, binary, scratch, observer, events):
    b = h.Box(binary, scratch, "late_lock_retry")
    h.succeeded(b.run(observer.kv(h, "get", "late")), "initialize records before locking")
    before = tx.rows(b.state)
    with (b.state / "records" / "records.lock").open("rb") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        marker = events / "late-retry"
        marker.touch()
        with observer.launch(h, b, observer.kv(h, "set", "late", value=1), run_id=8) as job:
            h.refused(observer.complete(job), "kv-set", "busy")
            h.expect(not marker.exists(), "observed a valid lock refusal before advancing the clock")
            h.expect(len(observer.event_paths(events, "spawn", job.pid)) == 1,
                     "a short remaining budget launches no additional handshake")
    h.expect(tx.rows(b.state) == before, "exhausted acquisition changed no records")
