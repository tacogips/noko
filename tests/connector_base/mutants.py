"""Mutation controls for the connector base: each seeded defect builds and
makes exactly its named case fail; a clean run comes before and after.

usage: mutants.py <dir>
"""
from concurrent.futures import ThreadPoolExecutor
import contextlib
import json
from pathlib import Path
import subprocess
import sys
import threading
import types

import check
import evidence

sys.path.append(str(check.ROOT / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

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


@fault_controls.rehearsal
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


POST = check.REFRESH_REQUEST
WRONG_FORM = ("POST", "/token", b"grant_type=refresh&token=canary-other")


def six(number, generation):
    return [{"status_text": "ok", "generation": generation, "access_sha": check.token_digest(number)}] * 6


@contextlib.contextmanager
def stubbed_refresh(**changed):
    """single_refresh against stubbed wires: yields the maker of its case, a
    genuine run but for the rows changed. No process, file or socket."""
    refused = [{"status_text": "login required", "generation": 0, "access_sha": ""}] * 6
    row = {"first": six(2, 2), "second": six(3, 3), "waiter": six(4, 2)[0], "gone": refused,
           "wire": [[POST], [POST] * 2, [POST] * 2, [POST]], **changed}

    class Api:
        port = 1

        def __init__(self, waves):
            self.waves, self.requests = waves, []

        def send(self):
            self.requests = [{"method": method, "path": path, "body": body, "headers": []}
                             for method, path, body in next(self.waves)]

        def __enter__(self):
            return self

        def __exit__(self, *_):
            pass

    class Stub:
        def __init__(self):
            self.run, self.apis = self, 0
            wire = row["wire"]
            self.servers = iter([Api(iter(wire[:2])), Api(iter(wire[2:3])), Api(iter(wire[3:]))])
            self.results = iter([row["first"], row["second"], row["gone"]])
            self.dir = evidence.NullDir()

        def server(self, script):
            self.apis += 1
            api = next(self.servers)
            if self.apis == 2:  # the holder's and the waiter's requests have arrived
                api.send()
            return api

        def start(self, operation, secrets=None, **values):
            return types.SimpleNamespace(kill=lambda: None)

        def finish(self, process, code=0):
            return json.dumps(row["waiter"]).encode(), b""

    def six_of(c, server, **values):
        server.send()
        return next(c.results)

    saved = check.put, check.acquire_six, check.acquire_values, check.wait_for, check.record_paths, check.time
    check.put = lambda *_, **__: None
    check.acquire_six = six_of
    check.acquire_values = lambda *_, **__: {}
    check.wait_for = lambda *_: None
    check.record_paths = lambda c: []
    check.time = types.SimpleNamespace(sleep=lambda _: None)
    try:
        yield lambda name: Stub()
    finally:
        check.put, check.acquire_six, check.acquire_values, check.wait_for, check.record_paths, check.time = saved


@fault_controls.rehearsal
def token_stub():
    """single_refresh's own comparisons: stale tokens, wrong forms and a wrong
    waiter fail without credit; only repeated valid requests may credit
    no_reread."""
    def observe(**changed):
        with stubbed_refresh(**changed) as make:
            return evidence.run([check.single_refresh], make, lambda *_, **__: None)

    evidence.expect("token stub, genuine waves", observe(), {})
    again = [[POST] * 6, [POST] * 2, [POST] * 2, [POST]]
    evidence.expect("token stub, repeated refresh", observe(wire=again), MUTANTS["no_reread"])
    stale = six(1, 2)
    for what, changed in (
            ("all stale", {"first": stale}),
            ("one wrong client", {"first": six(2, 2)[:5] + stale[:1]}),
            ("a bad second wave", {"second": six(2, 3)}),
            ("a bad waiter", {"waiter": six(3, 2)[0]}),
            ("a wrong form", {"wire": [[WRONG_FORM], [WRONG_FORM] * 2, [POST] * 2, [POST]]}),
            ("repeated wrong forms", {"wire": [[WRONG_FORM] * 6, [POST] * 2, [POST] * 2, [POST]]}),
            ("a wrong waiter form", {"wire": [[POST], [POST] * 2, [POST, WRONG_FORM], [POST]]})):
        got = {name: (f.phase, f.observation) for name, f in observe(**changed).items()}
        if got != {"single_refresh": ("case", None)}:
            raise RuntimeError(f"token stub: {what} gave {got}")


def private_stub():
    """A header, a form, a record and an unexpected request that differ fail at
    a fixed label and show no value. No process, file or socket."""
    header = "Bearer canary-wrong-header"

    class Api:
        port = 1

        def __init__(self, requests):
            self.requests = requests

        def header_values(self, name):
            return {"authorization": [[header]], "host": [[check.API]], "accept-encoding": [[]]}[name]

        def __enter__(self):
            return self

        def __exit__(self, *_):
            pass

    class Wire:
        def __init__(self, requests):
            self.requests, self.run = requests, self

        def server(self, *args, **values):
            return Api(self.requests)

        def drive(self, operation, **values):
            return {"code": "None" if self.requests == [] else "Tls_Validation", "status": 200, "body": "hello",
                    "delivery": "Not_Sent"}

    evidence.private_failure(check.get_bearer, lambda name: Wire([]), "bearer once", ("canary",))
    sent = [{"headers": [("Authorization", header)], "body": b"canary-body"}]
    evidence.private_failure(check.tls_refused, lambda name: Wire(sent), "another name: plaintext", ("canary",))

    class Record:
        """Reads back other bytes than the case wrote."""
        def __init__(self):
            self.reads = 0

        def read_bytes(self):
            self.reads += 1
            if self.reads == 1:
                return b"noko-credential 2\naccount work\naccess canary-access-1\nend\n"
            return b"canary-other-record"

        def write_bytes(self, data):
            pass

    class Store:
        def __init__(self):
            self.record = Record()
            self.states = iter(["record from a newer version"] * 2)
            self.dir = self

        def __truediv__(self, name):
            return self.record if name.endswith(".cred") else self

        def drive(self, operation, secrets=None, **values):
            if operation == "inspect":
                return {"status_text": next(self.states)}
            status = "ok" if self.record.reads == 0 else "record from a newer version"
            return {"status_text": status, "generation": 1}

    evidence.private_failure(check.bad_records, lambda name: Store(), "version 3: unchanged", ("canary",))

    other_form = [("POST", "/token", b"token=canary-sent")]

    def form(c):
        check.same(other_form, [check.REFRESH_REQUEST], "refresh request")

    evidence.private_failure(form, lambda name: None, "refresh request", ("canary", check.token_digest(2)))

    # The reports of single_refresh itself: a wrong form in the right number of
    # requests, and the stale token at the refreshed generation.
    hidden = ("canary", check.token_digest(1), check.token_digest(2))
    for label, changed in (
            ("refresh request", {"wire": [[WRONG_FORM], [WRONG_FORM] * 2, [POST] * 2, [POST]]}),
            ("six leases", {"first": six(1, 2)})):
        with stubbed_refresh(**changed) as make:
            evidence.private_failure(check.single_refresh, make, label, hidden)


def read_checks():
    """atomic_reads' judgement of what the reader saw."""
    def row(generation, subject=None, expires=1, state="Active"):
        return {"generation": generation, "state": state, "expires_at": expires,
                "subject": f"subject-{generation - 2}" if subject is None else subject}

    good = {"status_text": "ok", "reads": check.READS, "met": True,
            "observed": [row(101), row(150), row(201)]}
    check.checked_reads(good)
    for what, changed in (
            ("a mixed subject", {"observed": [row(101), row(150, "subject-1")]}),
            ("a mixed expiry", {"observed": [row(101, expires=100)]}),
            ("a generation that went back", {"observed": [row(101), row(150), row(149)]}),
            ("no read between the writes", {"observed": [row(201)]}),
            ("nothing read", {"observed": None}),
            ("no rendezvous", {"met": False})):
        try:
            check.checked_reads({**good, **changed})
        except evidence.Mismatch:
            continue
        raise RuntimeError("read checks: accepted " + what)
    refusal = b"driver: a read with other scopes\n"
    check.checked_refusal(2, b"", refusal)
    for what, row in (("a result for other scopes", (0, b"{}\n", b"")),
                      ("another refusal", (2, b"", b"driver: rendezvous\n"))):
        try:
            check.checked_refusal(*row)
        except evidence.Mismatch:
            continue
        raise RuntimeError("read checks: accepted " + what)


def build(directory, name):
    out = directory / f"driver-{name or 'clean'}"
    define = [f"-define:CONNECTOR_MUTANT={name}"] if name else []
    subprocess.run(["odin", "build", str(check.HERE / "driver"), *check_modes.plain(), "-vet", f"-out:{out}", *define],
                   cwd=check.ROOT, check=True, timeout=check.PROCESS_LIMIT)
    return out


def read_stub():
    """Server._read and _serve against a stubbed socket: the same immutable
    bytes however the request is split, each byte copied into one buffer, and
    nothing logged or scripted for a request cut short. No process, file or
    socket."""
    module = sys.modules[check.Server.__module__]
    concatenated, appended, frozen = [], [], []

    class Piece(bytes):
        def __radd__(self, left):  # an immutable prefix copied again
            concatenated.append(len(left))
            return left + bytes(memoryview(self))

    class Buffer(bytearray):
        def __iadd__(self, more):
            appended.append(len(more))
            return super().__iadd__(more)

        def __bytes__(self):
            frozen.append(len(self))
            return bytes(memoryview(self))

    class Conn:
        def __init__(self, wire, cuts):
            edges = [0, *cuts, len(wire)]
            self.pieces = [Piece(wire[a:b]) for a, b in zip(edges, edges[1:]) if b > a]

        def recv(self, size):
            return self.pieces.pop(0) if self.pieces else b""

        def settimeout(self, _):
            pass

        def close(self):
            pass

        def __enter__(self):
            return self

        def __exit__(self, *_):
            pass

    def head(length):
        lines = ["POST /x?y=1 HTTP/1.1", "X-Twice: a", "x-twice: b"]
        if length is not None:
            lines.append(f"Content-Length: {length}")
        return ("\r\n".join(lines) + "\r\n\r\n").encode("latin-1")

    short, large = b"0123456789", bytes(range(256)) * 800
    end = len(head(len(short)))
    # label: (declared length, bytes sent after the head, cut positions or None for one byte each, body)
    whole = {
        "one": (len(short), short, [], short),
        "bytes": (len(short), short, None, short),
        "delimiter-1": (len(short), short, [end - 3], short),
        "delimiter-2": (len(short), short, [end - 2], short),
        "delimiter-3": (len(short), short, [end - 1, end + 4], short),
        "large": (len(large), large, list(range(65536, len(large), 65536)), large),
        "more-with-head": (4, short, [], short[:4]),
        "more-later": (4, short, [end + 2], short[:4]),
        "empty": (0, b"", [], b""),
        "no-length": (None, b"", [], b""),
    }
    for label, (length, sent, cuts, body) in whole.items():
        wire = head(length) + sent
        if cuts is None:
            cuts = list(range(1, len(wire)))
        del concatenated[:], appended[:], frozen[:]
        module.bytearray = Buffer
        try:
            got = check.Server._read(None, Conn(wire, cuts))
        finally:
            del module.bytearray
        evidence.require(got is not None, f"read_stub/{label}/refused")
        evidence.require(type(got["body"]) is bytes and got["body"] == body, f"read_stub/{label}/body")
        evidence.equal((got["method"], got["path"]), ("POST", "/x?y=1"), f"read_stub/{label}/line")
        evidence.equal(got["headers"][:2], [("X-Twice", "a"), ("x-twice", "b")], f"read_stub/{label}/headers")
        # What was received until the head ended, then the body once more.
        read_for_head = next(edge for edge in [*cuts, len(wire)] if edge >= len(head(length)))
        evidence.equal((concatenated, sum(appended), frozen), ([], read_for_head + len(body), [len(body)]),
                       f"read_stub/{label}/copies")

    full = head(len(short)) + short
    for label, keep, records in (("no-head", end - 1, 0), ("no-body", end, 0), ("short-body", len(full) - 1, 0),
                                 ("complete", len(full), 1)):
        calls = []
        server = object.__new__(check.Server)
        server.silent_handshake = False
        server.context = types.SimpleNamespace(wrap_socket=lambda raw, server_side: raw)
        server.requests, server.lock = [], threading.Lock()
        server.script = lambda request: calls.append(request) or {"close": True}
        server._announce = lambda: None
        server._serve(Conn(full[:keep], [3, end - 2]))
        evidence.equal((len(server.requests), len(calls)), (records, records), f"read_stub/{label}/logged")


def write_stub():
    """A large fixed-length response keeps each TLS write within its budget."""
    body = bytes(range(256)) * 513
    frames = []

    class Conn:
        def sendall(self, data):
            evidence.require(len(data) <= 65536, "fixture exceeded its per-write budget")
            frames.append(bytes(data))

        def unwrap(self):
            pass

    server = object.__new__(check.Server)
    server.requests, server.lock = [], threading.Lock()
    server.arrived = None
    server.script = [check.reply(body=body)]
    server._answer(Conn(), {})
    evidence.require(f"Content-Length: {len(body)}\r\n".encode() in frames[0], "response length")
    evidence.equal(b"".join(frames[1:]), body, "response bytes")


def main():
    evidence.self_test()
    read_stub()
    write_stub()
    retry_stub()
    reap_stub()
    token_stub()
    private_stub()
    read_checks()
    if not fault_controls.wanted("verify:connector-base", fault_controls.defines(
        "CONNECTOR_MUTANT", MUTANTS, "odin/connectors")):
        return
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
