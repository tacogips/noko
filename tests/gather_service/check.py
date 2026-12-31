#!/usr/bin/env python3
"""Drive the shipped one-shot resolver and native command/plugin guards.

Usage: python3 -B tests/gather_service/check.py NOKO CUT_CAPABLE_NOKO SCRATCH
Both binaries must be built from odin/cmd/noko at the same revision. The
second enables RUNHOST_DRIVER for the existing crash and late-delivery cuts.
SCRATCH must be a private local directory. Stdout is the redacted receipt log.
"""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import shlex
import signal
import subprocess
import sys
import time

TESTS = Path(__file__).resolve().parents[1]
sys.path[:0] = [str(TESTS), str(TESTS / "dynamic_fanout")]
import mixed
import one_shot

spec = importlib.util.spec_from_file_location("dynamic_checks", TESTS / "dynamic_fanout" / "check.py")
df = importlib.util.module_from_spec(spec)
spec.loader.exec_module(df)

WAIT = 20
ROOT_ID = "7"
SOURCE_KEYS = [(1, 0, 0, 0), (2, 0, 0, 1)]
WAVE_KEYS = [(3, 2, 0, 2), (4, 2, 1, 3)]


def digest(data):
    return hashlib.sha256(data).hexdigest()


def state_digest(snapshot):
    return digest(df.canonical({name: digest(data) for name, data in snapshot.items()}).encode())


def record(case, **fields):
    print(json.dumps({"case": case, **fields}, sort_keys=True), flush=True)


def mutation(run_id=ROOT_ID):
    return json.dumps({"query": f'mutation {{ launchWorkflow(runId: "{run_id}") {{ sessionId revision waiting cause }} }}'})


def launch_args(f, extra):
    h = f.home
    return [h.binary, "workflow", "serve", "--launch", ROOT_ID, "--store", str(h.store), "--once", *extra, f.plan]


def args(f):
    return ["--mixed-gather", *f.command, *f.plugin, *f.workflow, *f.consent]


def fixture(binary, scratch):
    script = Path(__file__).with_name("plugin.sh").read_text()
    f = mixed.Fixture(df, binary, scratch, plugin_worker=script)
    f.home.prefix = ["workflow"]
    # The program itself carries executable identity. Its interpreter and
    # fixture files are local, with all effects below the private case root.
    executable = f.home.work / "offline-command"
    # Keep the interpreter and worker in the pinned executable. A shebang
    # alone cannot name a Python installation on a volume with whitespace.
    interpreter = shlex.quote(str(Path(sys.executable).resolve()))
    worker = shlex.quote(f.worker.read_text())
    executable.write_text(f'#!/bin/sh\nexec {interpreter} -IB -c {worker} "$@"\n')
    executable.chmod(0o700)
    plan_path = Path(f.plan)
    plan = json.loads(plan_path.read_bytes())
    command = next(n["command"] for n in plan["nodes"] if n["kind"] == "command")
    command["argv"] = [str(executable), str(f.home.root), "command"]
    plan_path.write_text(df.canonical(plan))
    plan_path.chmod(0o600)
    return f, executable


def attempt(f, env=None):
    return one_shot.Host(launch_args(f, args(f)), f.home.env(env), f.home.root, refusable=True)


def wait_for(host, read):
    deadline = time.monotonic() + WAIT
    while time.monotonic() < deadline:
        try:
            if value := read():
                return value
        except (FileNotFoundError, json.JSONDecodeError):
            pass
        assert host.proc.poll() is None, f"service exited before the awaited event, exit {host.proc.returncode}"
        time.sleep(0.02)
    raise AssertionError("service event did not arrive")


def connect(host):
    assert host.port is not None and host.failure is None
    raw = one_shot.request_bytes(host.port, mutation(), host.token)
    sock, failure = one_shot.dispatch(host.port, raw, WAIT)
    assert not failure
    return sock


def framed_reply(host, sock):
    [(raw, failure)] = one_shot.gather([sock], time.monotonic() + WAIT)
    assert failure is None and not one_shot.holds([host.token], raw)
    status, body = one_shot.parse(raw)
    assert status == 200 and 0 < len(body.encode()) <= 65536
    return json.loads(body)


def projected(reply, cause):
    assert not reply.get("errors"), reply
    value = reply["data"]["launchWorkflow"]
    assert set(value) == {"sessionId", "revision", "waiting", "cause"}
    assert value["sessionId"] == ROOT_ID and value["revision"].isdigit()
    assert value["waiting"] is False and value["cause"] == cause
    return value


def resolver_refused(trip):
    assert trip.failure is None and trip.code == 0 and trip.status == 200
    reply = json.loads(trip.body)
    assert reply.get("data") is None
    assert [e["extensions"]["code"] for e in reply["errors"]] == ["RESOLVER"]


def finished(host, expected):
    code, after, err = host.finish(WAIT)
    assert code == expected and after == "" and not host.echoed, (code, after, err)
    return code


def no_effects(f):
    assert f.home.snapshot() == {}
    assert f.starts() == [] and f.event_rows() == []
    assert not list(f.plugin_events.glob("process-plugin-*"))
    assert not list(f.plugin_events.glob("request-plugin-*"))


def refused_before_bind(f, extra, expected):
    with one_shot.Host(launch_args(f, extra), f.home.env(None), f.home.root, refusable=True) as host:
        assert host.port is None and not host.line
        finished(host, expected)
    no_effects(f)


def admission(binary, scratch):
    f, _ = fixture(binary, scratch)
    groups = [["--mixed-gather"], f.command, f.plugin, f.workflow, f.consent]
    for omit in range(len(groups)):
        extra = [tok for n, group in enumerate(groups) if n != omit for tok in group]
        refused_before_bind(f, extra, 1 if omit == 0 else 2)
    refused_before_bind(f, args(f) + ["--max-steps", "10"], 2)
    plan = Path(f.plan)
    plan.chmod(0o644)
    refused_before_bind(f, args(f), 1)
    plan.chmod(0o600)
    plan.write_text(df.canonical({
        "format": "noko-plan-2", "id": "plain", "entryStepId": "x",
        "nodes": [df.literal("x", "plain")], "steps": [{"id": "x", "nodeId": "x"}],
        "transitions": [],
    }))
    refused_before_bind(f, args(f), 1)
    record("refused-before-bind", missing=["marker", "command", "plugin", "definitions", "consent"],
           extra_limit_exit=2, public_file_exit=1, ordinary_plan_exit=1, claims=0, sends=0)

    for value, bearer in (("8", None), (ROOT_ID, "0" * 64)):
        f, _ = fixture(binary, scratch)
        with attempt(f) as host:
            assert host.port is not None
            trip = host.round_trip(mutation(value), bearer=bearer, seconds=WAIT)
            if bearer is None:
                resolver_refused(trip)
            else:
                assert trip.failure is None and trip.code in (0, 1) and trip.status == 401
            assert not host.echoed
        no_effects(f)
        record("wrong-run-id" if bearer is None else "wrong-bearer",
               exit=trip.code, http=trip.status, attempts=1, claims=0, sends=0)


def replacements(binary, scratch):
    for resource in ("root-source", "callee", "command", "plugin", "store"):
        f, command = fixture(binary, scratch)
        with attempt(f) as host:
            assert host.port is not None
            if resource == "root-source":
                path = Path(f.plan)
                original = path.read_bytes()
                edited = original.replace(b'"id":"t"', b'"id":"u"', 1)
                assert len(edited) == len(original) and edited != original
                path.write_bytes(edited)
            elif resource == "callee":
                f.callee.write_bytes(f.callee.read_bytes() + b"\n")
            elif resource == "command":
                command.write_bytes(command.read_bytes() + b"\n")
            elif resource == "plugin":
                store = mixed.plugins.store_of(f.user)
                program = store / "installed" / "mixed-fixture" / "run.sh"
                edited = program.read_bytes() + b"\n"
                program.write_bytes(edited)
                rows = mixed.plugins.records_of(store)
                rows[0]["binary_digests"]["run.sh"] = digest(edited)
                mixed.plugins.publish(store, rows)
            else:
                store = f.home.store
                old = store.with_name("displaced")
                store.rename(old)
                store.mkdir(mode=0o700)
            trip = host.round_trip(mutation(), seconds=WAIT)
            resolver_refused(trip)
        no_effects(f)
        if resource == "store":
            assert list(old.iterdir()) == []
        record("changed-" + resource, exit=trip.code, http=trip.status,
               attempts=1, replies=1, claims=0, worker_starts=0, sends=0)



def under_owner_refusal(binary, scratch, stop_listener):
    f, command = fixture(binary, scratch)
    with attempt(f, {"RH_CUT_PAUSE": "observed", "RH_MIXED_EVENTS": str(f.events)}) as host:
        with connect(host) as connection:
            def stopped():
                state = subprocess.run(
                    ["/bin/ps", "-o", "state=", "-p", str(host.proc.pid)],
                    capture_output=True, text=True, timeout=2,
                )
                return state.returncode == 0 and state.stdout.strip().startswith("T")

            try:
                wait_for(host, stopped)
                assert (f.home.store / "owner.lock").is_file()
                no_effects(f)
                if stop_listener:
                    host.proc.send_signal(signal.SIGTERM)
                else:
                    command.write_bytes(command.read_bytes() + b"\n")
            finally:
                host.proc.send_signal(signal.SIGCONT)
            reply = framed_reply(host, connection)
            assert reply.get("data") is None
            assert [e["extensions"]["code"] for e in reply["errors"]] == ["RESOLVER"]
        exit_code = finished(host, 0)
    no_effects(f)
    record("stopped-under-owner" if stop_listener else "command-changed-under-owner",
           exit=exit_code, http=200, attempts=1, replies=1, claims=0, journal_entries=0, sends=0)

def history(f):
    return df.dependency_history(f.home)


def ticket(key):
    return key.serial, key.wave, key.item, key.step


def completions(f):
    return [(ticket(row["key"]), row["outcome"]) for row in history(f) if row["op"] == "complete"]



def result_bytes(f, row):
    key = row["key"]
    closure, = [c for c in row["closed"] if c["ticket"] == key.raw[72:96]]
    assert closure["attempt"] == key.attempt and closure["revision"] == row["revision"]
    size, hashed = closure["output"]
    name = "r-" + digest(key.raw + size.to_bytes(4, "little") + hashed)
    data = (f.home.store / df.cs.HOST_DIR / name).read_bytes()
    assert len(data) == size and hashlib.sha256(data).digest() == hashed
    return data

def issued(f):
    return [ticket(key) for row in history(f) for key in row["issued"]]


def wait_accepted(f, host, key):
    def read():
        return (key, 1) in completions(f)
    wait_for(host, read)


def workers(f, host):
    rows = []
    for route, item in (("command", 0), ("plugin", 1)):
        path = f.event_root(route) / f"start-{route}-1"
        row = wait_for(host, lambda: json.loads(path.read_bytes()))
        assert row["input"] == f.items[item:item + 1]
        rows.append(row)
    return rows


def joined(rows):
    deadline = time.monotonic() + WAIT
    for row in rows:
        while True:
            try:
                os.kill(row["pid"], 0)
            except ProcessLookupError:
                break
            assert time.monotonic() < deadline, f"worker still live: {row['pid']}"
            time.sleep(0.02)


def plugin_requests(f):
    inputs = [p.read_bytes() for p in sorted(f.plugin_events.glob("request-plugin-*"))]
    launches = sorted(f.plugin_events.glob("process-plugin-*"))
    assert len(launches) == len(inputs)
    assert all(i == df.canonical(f.items[1:]).encode() for i in inputs)
    return [digest(i) for i in inputs]


def assert_child(f, callee, snapshot):
    child, host, identity = mixed.child_location(f)
    record_file, = child.parent.glob("r-*")
    assert (host / "source").read_bytes() == callee
    assert (host / "receipt").is_file()
    assert b'{"ids":["a"]}' in [data for name, data in snapshot.items() if name.startswith(str(host.relative_to(f.home.store)))]
    argv = [f.home.binary, "workflow", "resume", "--store", str(child), "--run-id", identity,
            *f.plugin, *f.consent]
    denied = subprocess.run(argv, env=f.home.env(None), cwd=f.home.root, stdin=subprocess.DEVNULL,
                            capture_output=True, timeout=WAIT)
    assert denied.returncode != 0 and f.home.snapshot() == snapshot
    return {"claim": digest(record_file.read_bytes()), "callee": digest(callee),
            "receipt": digest((host / "receipt").read_bytes())}


def gather_result(f, previous, retry=False):
    want = df.canonical({"context": None, "itemCount": 2, "items": f.items, "selectedCount": 2}).encode()
    snapshot = f.home.snapshot()
    journal = history(f)
    assert result_bytes(f, journal[-1]) == want
    assert df.sink(previous) == df.ref(want), df.describe(previous)
    prefix = SOURCE_KEYS + WAVE_KEYS
    if retry:
        prefix += [(5, 2, 0, 2)]
    key = (6 if retry else 5, 0, 0, 4)
    assert issued(f) == prefix + [key]
    assert completions(f).count((key, 1)) == 1
    return want, snapshot


def inspect(f, verb, *flags, env=None):
    return subprocess.run(f.home.argv(verb, flags), env=f.home.env(env), cwd=f.home.root,
                          stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=WAIT)


def reopen_twice(f, snapshot, want):
    for _ in range(2):
        result = inspect(f, "resume", *f.resume_flags)
        assert result.returncode == 0 and df.sink(result) == df.ref(want), df.describe(result)
        assert f.home.snapshot() == snapshot


def run_success(binary, scratch, first):
    f, _ = fixture(binary, scratch)
    with attempt(f) as host:
        with connect(host) as connection:
            rows = workers(f, host)
            f.release(first, 1)
            wait_accepted(f, host, WAVE_KEYS[{"command": 0, "plugin": 1}[first]])
            other = "plugin" if first == "command" else "command"
            f.release(other, 1)
            reply = projected(framed_reply(host, connection), "succeeded")
        exit_code = finished(host, 0)
    joined(rows)
    done = inspect(f, "status")
    want, snapshot = gather_result(f, done)
    ordered = WAVE_KEYS if first == "command" else WAVE_KEYS[::-1]
    assert completions(f) == [(key, 1) for key in SOURCE_KEYS + ordered + [(5, 0, 0, 4)]]
    lineage = assert_child(f, f.callee.read_bytes(), snapshot)
    assert reply["revision"] == str(history(f)[-1]["revision"])
    reopen_twice(f, snapshot, want)
    assert f.starts() == ["start-command-1", "start-plugin-1"]
    record("success-" + first, exit=exit_code, attempts=1, replies=1, reply=reply, starts=f.starts(),
           outgoing=plugin_requests(f), completed=completions(f), gather=df.ref(want),
           lineage=lineage, reopened=state_digest(snapshot))


def interrupted_retry(binary, scratch):
    f, _ = fixture(binary, scratch)
    h = f.home
    callee = f.callee.read_bytes()
    (h.root / "fail-first").touch()
    env = {"RH_CRASH_POINT": "after_receipt_commit:4", "RH_MIXED_EVENTS": str(f.events),
           "RH_MIXED_STALE": str(h.root / "old-envelope")}
    with attempt(f, env) as host:
        # Lose the response only after the real resolver has started both routes.
        with connect(host):
            rows = workers(f, host)
            f.release("plugin", 1)
            wait_accepted(f, host, WAVE_KEYS[1])
        f.release("command", 1)
        exit_code = finished(host, 42)
    joined(rows)
    assert issued(f) == SOURCE_KEYS + WAVE_KEYS
    assert completions(f) == [(key, 1) for key in SOURCE_KEYS + [WAVE_KEYS[1]]] + [(WAVE_KEYS[0], 2)]
    journal = history(f)
    assert journal[-1]["cause"] == 0
    failure = json.loads(result_bytes(f, journal[-1]))
    assert failure["status"] == "exited" and failure["code"] == 7
    accepted_external, = [r for r in journal if r["op"] == "complete" and ticket(r["key"]) == WAVE_KEYS[1]]
    assert result_bytes(f, accepted_external) == b'{"ids":["a"]}'
    before = h.snapshot()
    lineage = assert_child(f, callee, before)
    refused_before = [f.command + f.consent, f.plugin + f.consent, f.command + f.plugin]
    f.callee.unlink()
    f.defs.rmdir()
    for flags in refused_before:
        denied = inspect(f, "resume", *flags)
        assert denied.returncode != 0 and h.snapshot() == before, df.describe(denied)

    # A second launch with the same id must refuse even after the lost reply.
    # Use the original bytes and path so stale identity is the discriminator.
    f.defs.mkdir(mode=0o700)
    f.callee.write_bytes(callee)
    with attempt(f) as stale:
        assert stale.port is None and not stale.line
        finished(stale, 1)
    assert h.snapshot() == before
    f.callee.unlink()
    f.defs.rmdir()

    # Only the local command may run again. Preset its barrier so resume can
    # be collected through the normal exit path.
    f.release("command", 2)
    resume = inspect(f, "resume", *f.resume_flags,
                     env={"RH_MIXED_EVENTS": str(f.events), "RH_MIXED_STALE": str(h.root / "old-envelope")})
    assert resume.returncode == 0 and df.cause(resume) == "succeeded", df.describe(resume)
    want, snapshot = gather_result(f, resume, retry=True)
    assert f.starts() == ["start-command-1", "start-command-2", "start-plugin-1"]
    assert json.loads((h.root / "start-command-2").read_bytes())["input"] == rows[0]["input"]
    joined([json.loads((h.root / "start-command-2").read_bytes())])
    assert assert_child(f, callee, snapshot) == lineage
    events = f.event_rows()
    assert [row[0] for row in events] == ["batch", "accepted", "stale", "accepted", "gather"]
    accepted = [row for row in events if row[0] == "accepted"]
    assert [(r[3], r[5], r[6], r[8], r[11]) for r in accepted] == [
        ("4", "2", "1", "1", digest(b'{"ids":["a"]}')),
        ("5", "2", "0", "2", digest(b'{"ids":["z"]}')),
    ]
    assert accepted[0][1] != accepted[1][1]
    assert [r[3] for r in events if r[0] == "stale"] == ["5"]
    reopen_twice(f, snapshot, want)
    assert f.event_rows() == events
    record("lost-reply-recover", exit=exit_code, resume_exit=resume.returncode, attempts=1, replies=0,
           starts=f.starts(), outgoing=plugin_requests(f), completed=completions(f), events=events,
           gather=df.ref(want), failure={"status": failure["status"], "code": failure["code"]},
           lineage=lineage, before=state_digest(before), reopened=state_digest(snapshot))


def uncertain(binary, scratch, dispatched_only):
    f, _ = fixture(binary, scratch)
    point = "after_dispatch:3" if dispatched_only else "after_result_sync:2"
    with attempt(f, {"RH_CRASH_POINT": point, "RH_MIXED_EVENTS": str(f.events)}) as host:
        with connect(host) as connection:
            rows = [] if dispatched_only else workers(f, host)
            if not dispatched_only:
                f.release("command", 1)
            [(reply, error)] = one_shot.gather([connection], time.monotonic() + WAIT)
            assert reply == b"" and error is None
        exit_code = finished(host, 42)
    # The cut is deliberately abrupt. Release the held subprocess and check
    # that every actual PID is gone before a new owner touches the store.
    f.release("plugin", 1)
    joined(rows)
    if dispatched_only:
        assert f.starts() == []
        assert (WAVE_KEYS[0], 1) not in completions(f)
        assert ("dispatch", WAVE_KEYS[0]) in [(r["op"], ticket(r["key"])) for r in history(f)]
    f.callee.unlink()
    f.defs.rmdir()
    original_issues = issued(f)
    stopped = inspect(f, "resume", *f.resume_flags, env={"RH_MIXED_EVENTS": str(f.events)})
    assert stopped.returncode != 0 and df.cause(stopped) == "ambiguous", df.describe(stopped)
    before = f.home.snapshot()
    starts = f.starts()
    again = inspect(f, "resume", *f.resume_flags, env={"RH_MIXED_EVENTS": str(f.events)})
    assert df.cause(again) == "ambiguous" and f.home.snapshot() == before and f.starts() == starts
    assert issued(f) == original_issues
    assert all(r[0] not in ("accepted", "gather") for r in f.event_rows())
    assert starts == ([] if dispatched_only else ["start-command-1", "start-plugin-1"])
    record("interrupted-dispatch" if dispatched_only else "held-unknown-stop",
           exit=exit_code, resume_exit=stopped.returncode, attempts=1, replies=0, starts=starts,
           outgoing=plugin_requests(f), completed=completions(f), reopened=state_digest(before), replacements=0)


def stop(binary, scratch):
    f, _ = fixture(binary, scratch)
    with attempt(f) as host:
        with connect(host) as connection:
            rows = workers(f, host)
            host.proc.send_signal(signal.SIGTERM)
            reply = projected(framed_reply(host, connection), "cancelled")
        exit_code = finished(host, 0)
    joined(rows)
    assert f.starts() == ["start-command-1", "start-plugin-1"]
    assert all(key[0] < 3 for key, _ in completions(f))
    before = f.home.snapshot()
    done = inspect(f, "resume", *f.resume_flags)
    assert df.cause(done) == "cancelled" and f.home.snapshot() == before
    record("joined-stop", exit=exit_code, attempts=1, replies=1, reply=reply,
           starts=f.starts(), outgoing=plugin_requests(f), reopened=state_digest(before))


def main():
    assert len(sys.argv) == 4, __doc__
    binary, driver, scratch = (Path(arg).resolve(strict=True) for arg in sys.argv[1:])
    assert scratch.is_dir() and scratch.stat().st_mode & 0o777 == 0o700
    admission(binary, scratch)
    replacements(binary, scratch)
    run_success(binary, scratch, "plugin")
    run_success(binary, scratch, "command")
    stop(binary, scratch)
    under_owner_refusal(driver, scratch, stop_listener=False)
    under_owner_refusal(driver, scratch, stop_listener=True)
    interrupted_retry(driver, scratch)
    uncertain(driver, scratch, dispatched_only=False)
    uncertain(driver, scratch, dispatched_only=True)


if __name__ == "__main__":
    main()
