"""Mutation controls for the connector base: each seeded defect builds and
makes exactly its named case fail; a clean run comes before and after.

usage: mutants.py <dir>
"""
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import subprocess
import sys
import types

import check
import evidence

sys.path.append(str(check.ROOT / "scripts"))
import check_modes  # noqa: E402

# What each defect must be seen to do: {case: the observation that fails}.
MUTANTS = {
    "credential_follows": {"redirect_credential": "redirect_credential/other-host/bearer"},
    "address_unchecked": {"address_refused": "address_refused/loopback/dialed"},
    "no_reread": {"single_refresh": "single_refresh/six-clients/refreshed-again"},
    "retry_unsafe": {"retry_table": "retry_table/post-lost-without-key/repeated"},
    "revoke_lost": {"revoke": "revoke/during-refresh/overwritten"},
}
# Every case that runs the driver alone; the shipped noko takes no define.
CASES = [f.__name__ for f in check.CASES if f.__name__ != "noko_gmail_denied"]


def retry_stub():
    """retry_table's own row checks against stubbed wires: only a repeat of the
    lost, unkeyed POST may credit retry_unsafe. No process, file or socket."""
    post = ("POST", "/x", b"b")
    get = ("GET", "/x", b"")
    keyed = (post, ["k-1"])
    bare = (post, [])
    read = (get, [])
    # One per row of retry_table, in its order: wire, waits, code, status, other fields.
    clean = [
        ([read] * 3, [500, 1000], "None", 200, {}),
        ([read] * 3, [500, 1000], "None", 503, {}),
        ([read] * 2, [2000], "None", 200, {}),
        ([read] * 2, [3000], "None", 200, {}),
        ([read], [], "Rate_Limited", 429, {"retry_after": 120}),
        ([bare], [], "None", 503, {}),
        ([bare], [], "Io", 0, {"delivery": "Unknown"}),
        ([keyed] * 2, [500], "None", 200, {}),
        ([read], [], "None", 500, {}),
        ([read], [], "None", 404, {}),
        ([read], [], "Io", 200, {"stream_bytes": 10}),
    ]
    unkeyed_503, lost = 5, 6

    class Api:
        port = 1
        header_values = check.Server.header_values

        def __init__(self, wire):
            self.requests = [{"method": method, "path": path, "body": body,
                              "headers": [("Idempotency-Key", key) for key in keys]}
                             for (method, path, body), keys in wire]

        def __enter__(self):
            return self

        def __exit__(self, *_):
            pass

    class Stub:
        def __init__(self, rows):
            self.rows, self.run = iter(rows), self

        def server(self, script):
            self.row = next(self.rows)
            return Api(self.row[0])

        def drive(self, operation, **values):
            _, waits, code, status, other = self.row
            return {"waits": waits, "code": code, "status": status, **other}

    def observe(at=None, row=None):
        rows = list(clean)
        if at is not None:
            rows[at] = row
        return evidence.run([check.retry_table], lambda name: Stub(rows), lambda *_, **__: None)

    def credited(failed):
        try:
            evidence.expect("retry_unsafe", failed, MUTANTS["retry_unsafe"])
        except AssertionError:
            return False
        return True

    def uncredited(what, at, row):
        got = {name: (f.phase, f.observation) for name, f in observe(at, row).items()}
        if got != {"retry_table": ("case", None)}:
            raise RuntimeError(f"retry stub: {what} gave {got}")

    passed = observe()
    evidence.expect("retry stub, clean rows", passed, {})
    if credited(passed):
        raise RuntimeError("retry stub: a clean run passed as a mutant")
    again = ([bare] * 2, [500], "None", 200, {})
    if not credited(observe(lost, again)):
        raise RuntimeError("retry stub: the repeated lost POST was not credited")
    uncredited("the same repeat of the 503 row", unkeyed_503, again)
    other = lambda method="POST", path="/x", body=b"b": [bare, ((method, path, body), [])]
    for what, wire, waits, code, status in (
            ("no second request", [bare], [500], "None", 200),
            ("no requests", [], [500], "None", 200),
            ("another method", other(method="PUT"), [500], "None", 200),
            ("another path", other(path="/y"), [500], "None", 200),
            ("another body", other(body=b""), [500], "None", 200),
            ("a key on the first request", [keyed, bare], [500], "None", 200),
            ("a key on the second request", [bare, keyed], [500], "None", 200),
            ("another wait", [bare] * 2, [1000], "None", 200),
            ("another code", [bare] * 2, [500], "Io", 200),
            ("another status", [bare] * 2, [500], "None", 503)):
        uncredited(what, lost, (wire, waits, code, status, {}))


def reap_stub():
    """Case.start, finish and close against stubbed children: whatever fails,
    every started child is reaped exactly once, and a failed cleanup credits no
    mutation control. No process, file or socket is used."""
    class Pipe:
        closed = False

        def close(self):
            self.closed = True

    class Child:
        def __init__(self, fault):
            self.fault, self.reaped, self.returncode, self.killed = fault, 0, None, False
            self.stdin = self
            self.stdout, self.stderr = Pipe(), Pipe()
            self.drained, self.waits = False, []

        def write(self, data):
            if self.fault == "pipe":
                raise BrokenPipeError

        def close(self):
            if self.fault == "pipe":
                raise BrokenPipeError

        def poll(self):
            return self.returncode

        def kill(self):
            if self.fault == "kill":
                raise OSError("kill")
            self.killed = True

        def communicate(self, timeout):
            if timeout != check.PROCESS_LIMIT:
                raise RuntimeError(f"reap stub: deadline {timeout}")
            if self.fault == "timeout" and not self.killed:
                raise subprocess.TimeoutExpired("driver", timeout)
            if self.fault == "drain":
                self.drained = True
                raise OSError("drain")
            self.reaped += 1
            self.returncode = 0
            return (b"not json" if self.fault == "invalid" else b"{}"), b""

        def wait(self, timeout):
            self.waits.append(timeout)
            self.reaped += 1
            self.returncode = 0

    class Stub(check.Case):
        def __init__(self):
            self.processes = []

        def config(self, **values):
            return None

        def command(self, operation, config):
            return []

        def environment(self):
            return {}

        dir = None

    def observe(faults, raised=None, children=None):
        children, plan = [] if children is None else children, iter(faults)

        def launch(*args, **values):
            fault = next(plan)
            if fault == "launch":
                raise OSError("launch")
            children.append(Child(fault))
            return children[-1]

        def body(c):
            processes = [c.start("acquire") for _ in faults]
            for process in processes:
                json.loads(c.finish(process)[0])
                if raised:
                    raise raised

        real, check.subprocess = check.subprocess, types.SimpleNamespace(Popen=launch, PIPE=subprocess.PIPE)
        try:
            failed = evidence.run([body], lambda name: Stub(), lambda *_, **__: None)
        finally:
            check.subprocess = real
        if [child.reaped for child in children] != [1] * len(children):
            raise RuntimeError(f"reap stub: {faults} reaped {[child.reaped for child in children]}")
        return failed

    for faults, phase in (([None, None, None], None), ([None, "launch", None], "abnormal"),
                          ([None, "pipe", None], "abnormal"), ([None, "timeout", None], "abnormal"),
                          ([None, "invalid", None], "abnormal"), ([None, "invalid", "kill"], "teardown")):
        got = {name: (f.phase, f.observation) for name, f in observe(faults).items()}
        want = {"body": (phase, None)} if phase else {}
        if got != want:
            raise RuntimeError(f"reap stub: {faults} gave {got}")
    # The original error stays in the report, and a child that could not be
    # killed takes the credit of an observation away.
    failed = observe([None, "kill"], evidence.Defect("wire"))
    if "Defect: wire" not in failed["body"].trace:
        raise RuntimeError("reap stub: the first error was lost")

    def refused(failed):
        try:
            evidence.expect("stub", failed, {"body": "wire"})
        except AssertionError:
            return
        raise RuntimeError("reap stub: a failed cleanup was credited")

    refused(failed)
    # The pipes of the second child cannot be drained: only the wait reaps it.
    children = []
    failed = observe([None, "drain", None], evidence.Defect("wire"), children)
    lost = children[1]
    got = (len(children), lost.drained, lost.stdout.closed, lost.stderr.closed,
           [child.waits for child in children])
    if got != (3, True, True, True, [[], [check.PROCESS_LIMIT], []]):
        raise RuntimeError(f"reap stub: an undrained child gave {got}")
    if (failed["body"].phase, failed["body"].observation) != ("teardown", None):
        raise RuntimeError("reap stub: an undrained child is not a teardown failure")
    for text in ("Defect: wire", "OSError: drain"):
        if text not in failed["body"].trace:
            raise RuntimeError("reap stub: the trace lost " + text)
    refused(failed)
    # This gate's case closes no server of its own.
    evidence.serialization_stub(check, lambda servers: Stub(), lambda c, secrets: c.start("acquire", secrets),
                                servers=0)


def build(directory, name):
    out = directory / f"driver-{name or 'clean'}"
    define = [f"-define:CONNECTOR_MUTANT={name}"] if name else []
    subprocess.run(["odin", "build", str(check.HERE / "driver"), *check_modes.plain(), "-vet", f"-out:{out}", *define],
                   cwd=check.ROOT, check=True, timeout=check.PROCESS_LIMIT)
    return out


def main():
    evidence.self_test()
    retry_stub()
    reap_stub()
    directory = Path(sys.argv[1]).resolve()
    directory.mkdir(parents=True, mode=0o700)
    names = ["", *MUTANTS]
    with ThreadPoolExecutor(2) as pool:
        drivers = dict(zip(names, pool.map(lambda n: build(directory, n), names)))

    def run(name, label):
        print(f"== {label}", flush=True)
        return check.run_cases(drivers[name], drivers[name], directory / label, CASES)

    evidence.expect("none, before", run("", "clean-before"), {})
    for name, expected in MUTANTS.items():
        evidence.expect(name, run(name, name), expected)
        print(f"mutant {name} observed in {sorted(expected)} only", flush=True)
    evidence.expect("none, after", run("", "clean-after"), {})


if __name__ == "__main__":
    main()
