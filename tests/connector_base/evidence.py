"""Case selection and mutation evidence shared by the connector gates
(connector_base, google_auth, gmail_read, gmail_write, calendar, google_docs).

A case passes, or fails in one phase: setup, case, scan, teardown or abnormal.
Only a Defect raised by the case body names an observation, and only that counts
for a mutation control. credit() raises one when what was sent, stored or printed
is exactly what a seeded defect does. An ordinary Mismatch (an exit status, an
output), a timeout, a crash, a scan finding or a broken harness fails the run but
proves nothing about a seeded defect.
"""
from concurrent.futures import ThreadPoolExecutor
import contextlib
from dataclasses import dataclass
import io
import subprocess
import time
import traceback
import types
from urllib.parse import parse_qsl, quote

WORKERS = 2


class Mismatch(AssertionError):
    """A difference in what was sent, stored or printed. It fails the case and
    credits no mutation control."""

    def __init__(self, label, detail=""):
        super().__init__(f"{label}: {detail}" if detail else label)


class Defect(AssertionError):
    """The behaviour of one seeded defect. observation is its stable
    case/subcase/field name, free of secrets and of paths of the run."""

    def __init__(self, observation):
        super().__init__(observation)
        self.observation = observation


def credit(clean, defects, label):
    """clean: a correct program did what is expected here. defects maps the
    observation of each seeded defect that can show here to a call that says
    whether the program did exactly that. Any other difference is a Mismatch."""
    if clean:
        return
    for observation, predicted in defects.items():
        if predicted():
            raise Defect(observation)
    raise Mismatch(label)


class Abnormal(Exception):
    """The program under test ended in a way that observes nothing."""


class Selection(Exception):
    """The command line names no runnable set of cases."""


def require(ok, observation, detail=""):
    if not ok:
        raise Mismatch(observation, detail)


def equal(got, want, observation):
    if got != want:
        raise Mismatch(observation, f"got {got!r}, want {want!r}")


def same(got, want, label):
    """equal() for records, tokens and requests that carry secrets: a difference
    names only the label, never a field or a value. Keep secret literals out of
    the calling line, which a traceback shows."""
    require(got == want, label)


def form_pairs(body, label):
    """The pairs of a form body in their order, blank values kept, so that a
    repeated or an extra field stays visible to the comparison. A body that is
    not a strict form fails at label, which is all that is told: the decoder's
    own error would quote the field."""
    try:
        return parse_qsl(body.decode("ascii"), keep_blank_values=True, strict_parsing=True, errors="strict")
    except ValueError:  # UnicodeDecodeError is one
        raise Mismatch(label) from None


def form_bodies(good):
    """Raw bodies that a comparison with the pairs good has to refuse: a wrong
    value before the correct one, another order, a further blank field, a field
    without a value and bytes that are no text. Each carries a canary."""
    fields = [f"{key}={quote(value, safe='')}" for key, value in good]
    name = good[-1][0]
    exact = "&".join(fields)
    reordered = ["&".join(fields[::-1])] if len(fields) > 1 else []  # one field has one order
    return [body.encode("latin-1") for body in (
        "&".join([f"{name}=canary-shadowed", *fields]),
        *reordered,
        exact + "&canary-extra=",
        exact + "&canary-bare",
        exact + "&canary-bytes=\xff",
        exact + "&canary-percent=%ff")]


def hand(processes, process, payload=None):
    """Lists a started child before its input is written, so that teardown owns
    it whatever fails next, then writes the input and closes it."""
    processes.append(process)
    if payload is not None:
        process.stdin.write(payload)
    process.stdin.close()
    process.stdin = None
    return process


def collect(processes, process, limit):
    """The output of a child that ends within limit. It stays listed when it
    does not, for teardown."""
    out, err = process.communicate(timeout=limit)
    processes.remove(process)
    return out, err


def teardown(processes, servers, limit):
    """Kills and reaps every listed child and closes every server, each of them
    also when another one fails, then raises the first error. A child stays
    listed until its exit is known; one whose pipes cannot be drained is waited
    for without them. Every drain and wait ends after limit."""
    errors = []

    def attempt(step):
        try:
            step()
        except Exception as e:
            errors.append(e)

    def stop(process):
        if process.poll() is None:
            process.kill()

    for process in list(processes):
        if process.stdin:  # its input failed half way
            try:
                process.stdin.close()
            except OSError:
                pass  # the child closed its end
            process.stdin = None
        attempt(lambda: stop(process))
        try:
            process.communicate(timeout=limit)
        except Exception as e:
            errors.append(e)
            for pipe in (process.stdout, process.stderr):
                if pipe:  # a case can give the child a descriptor of its own
                    attempt(pipe.close)
            attempt(lambda: stop(process))
            if process.returncode is None:
                attempt(lambda: process.wait(timeout=limit))
        if process.returncode is not None:
            processes.remove(process)
    for server in servers:
        attempt(server.close)
    if errors:
        raise errors[0]


def _observes_nothing(got, want, tail):
    return got < 0 or (got == 2 and want != 2 and "driver:" in tail)


def ended(got, output, want=None):
    """The exit status of a driver, for a case that judges it itself. A signal,
    or the driver's own refusal to start (exit 2 and a "driver:" line), is not an
    observation."""
    tail = output.decode(errors="replace")[-800:]
    if _observes_nothing(got, want, tail):
        raise Abnormal(f"exit {got}: {tail}")
    return got


def private_ended(got, output, want=None):
    """ended() for output that can hold a secret: none of it is told."""
    if _observes_nothing(got, want, output.decode(errors="replace")[-800:]):
        raise Abnormal("exit by a signal" if got < 0 else "the driver refused to start")
    return got


def private_exited(got, want, output):
    """exited() for output that can hold a secret."""
    private_ended(got, output, want)
    require(got == want, "exit")


def exited(got, want, output):
    """Compares a driver's exit status."""
    ended(got, output, want)
    require(got == want, f"exit {got}, want {want}", output.decode(errors="replace")[-800:])


@dataclass(frozen=True)
class Failure:
    phase: str
    observation: object  # str for a Defect of the case body, else None
    trace: str


def select(cases, names):
    """The cases to run, in registered order. names None means every case; a
    list names each wanted case exactly once."""
    registered = [c.__name__ for c in cases]
    if len(set(registered)) != len(registered):
        raise Selection("a case name is registered twice")
    if names is None:
        return list(cases)
    if not names:
        raise Selection("no case named")
    if len(set(names)) != len(names):
        raise Selection(f"a case is named twice: {names}")
    unknown = sorted(set(names) - set(registered))
    if unknown:
        raise Selection(f"unknown cases: {unknown}")
    return [c for c in cases if c.__name__ in names]


def arguments(argv, usage):
    """run <driver> <noko> <dir> or case <driver> <noko> <dir> <name>...; returns
    (driver, noko, directory, names), names None for run."""
    if len(argv) < 4 or argv[0] not in ("run", "case"):
        raise Selection(usage)
    mode, driver, noko, directory, *names = argv
    if mode == "run" and names:
        raise Selection(f"run takes no case names: {names}")
    if mode == "case" and not names:
        raise Selection("case needs at least one name")
    return driver, noko, directory, names if mode == "case" else None


def run(chosen, make, say=print, executor=ThreadPoolExecutor):
    """Runs each chosen case once, at most WORKERS at a time; returns
    {name: Failure} of the failed ones. make(name) builds the case's context,
    which may have scan() and close()."""
    invoked = []

    def one(case):
        name = case.__name__
        start = time.monotonic()
        context, phase, failure = None, "setup", None
        try:
            context = make(name)
            phase = "case"
            invoked.append(name)
            case(context)
            phase = "scan"
            if hasattr(context, "scan"):
                context.scan()
        except Defect as e:
            failure = Failure(phase, e.observation if phase == "case" else None, traceback.format_exc())
        except Mismatch:
            failure = Failure(phase, None, traceback.format_exc())
        except Exception:
            failure = Failure("abnormal" if phase == "case" else phase, None, traceback.format_exc())
        try:
            if hasattr(context, "close"):
                context.close()
        except Exception:
            failure = Failure("teardown", None, traceback.format_exc() + (failure.trace if failure else ""))
        say(f"{'ok  ' if failure is None else 'FAIL'} {name} {time.monotonic() - start:.1f}s", flush=True)
        return name, failure

    with executor(WORKERS) as pool:
        results = list(pool.map(one, chosen))
    failed = {name: failure for name, failure in results if failure is not None}
    unstarted = [name for name, failure in failed.items() if failure.phase == "setup"]
    if sorted(invoked + unstarted) != sorted(c.__name__ for c in chosen):
        raise RuntimeError(f"ran {sorted(invoked)}, chose {sorted(c.__name__ for c in chosen)}")
    return failed


def run_suite(cases, names, setup, say=print):
    """Selects before setup() makes anything, then runs. setup() returns make."""
    chosen = select(cases, names)
    return run(chosen, setup(), say)


def private_failure(case, make, label, hidden, reporter=None):
    """Runs one case that has to fail at label, without credit for a mutation
    control, and prints it through the report: exit 1 and the label, and none of
    the hidden strings in the trace or the printed report. reporter replaces the
    report in the controls of this check."""
    failed = run([case], make, lambda *_, **__: None)
    failure = failed.get(case.__name__)
    last = f"Mismatch: {label}"
    if (not failure or (failure.phase, failure.observation) != ("case", None)
            or not failure.trace.rstrip().endswith(last)):
        raise RuntimeError(f"private failure: {case.__name__} did not fail at {label}")
    printed, status = io.StringIO(), None
    try:
        with contextlib.redirect_stdout(printed):
            (reporter or report)(failed, 1)
    except SystemExit as e:
        status = e.code
    if status != 1:
        raise RuntimeError(f"private failure: the report of {case.__name__} ended with {status}, want 1")
    if last + "\n" not in printed.getvalue():
        raise RuntimeError(f"private failure: the report of {case.__name__} lacks {label}")
    for part in hidden:
        if part in failure.trace or part in printed.getvalue():
            raise RuntimeError(f"private failure: {case.__name__} shows a secret value")


class NullDir:
    """A directory for a stubbed case. Nothing is made or written."""

    def __truediv__(self, name):
        return self

    def write_text(self, text):
        pass

    def write_bytes(self, data):
        pass


def lifecycle_stub(module, make, start):
    """Child ownership of one gate's Case against stubbed children and servers.
    module.subprocess is replaced while it runs. make(servers) returns a case
    with those stub servers and no child; start(case) starts one child through
    it. Whatever fails, every started child is reaped once, every server is
    closed, the first error stays in the trace and no observation is credited.
    No process, file or socket is used."""
    class Child:
        def __init__(self, fault):
            self.fault, self.reaped, self.returncode = fault, 0, None
            self.stdin = self
            self.stdout = self.stderr = types.SimpleNamespace(close=lambda: None)

        def write(self, data):
            if self.fault == "pipe":
                raise BrokenPipeError("input")

        def close(self):
            if self.fault == "pipe":
                raise BrokenPipeError("input")

        def poll(self):
            return self.returncode

        def kill(self):
            if self.fault == "kill":
                raise OSError("kill")

        def reap(self):
            self.reaped += 1
            self.returncode = 0

        def communicate(self, timeout):
            if self.fault == "drain":
                raise OSError("drain")
            self.reap()
            return b"", b""

        def wait(self, timeout):
            self.reap()

    class Server:
        def __init__(self, fault):
            self.fault, self.closes = fault, 0

        def close(self):
            self.closes += 1
            if self.fault:
                raise OSError("server")

    # name, child faults, server faults, what the trace of a teardown failure keeps
    rows = (("broken input", (None, "pipe", None), (None, None), "BrokenPipeError: input"),
            ("a failed drain", ("drain", None, None), (None, None), "OSError: drain"),
            ("a failed kill", ("kill", None, None), (None, None), "OSError: kill"),
            ("a failed server close", (None, None), ("close", None), "OSError: server"))
    for what, faults, server_faults, kept in rows:
        children, plan = [], iter(faults)
        servers = [Server(fault) for fault in server_faults]

        def launch(*args, **values):
            children.append(Child(next(plan)))
            return children[-1]

        def body(c):
            for _ in faults:
                start(c)
            raise Defect("wire")

        real = module.subprocess
        module.subprocess = types.SimpleNamespace(Popen=launch, PIPE=subprocess.PIPE,
                                                  TimeoutExpired=subprocess.TimeoutExpired)
        try:
            failed = run([body], lambda name: make(servers), lambda *_, **__: None)
        finally:
            module.subprocess = real
        reaped = [child.reaped for child in children]
        closes = [server.closes for server in servers]
        if reaped != [1] * len(children) or closes != [1] * len(servers) or not children:
            raise RuntimeError(f"lifecycle stub: {what} reaped {reaped}, closed {closes}")
        failure = failed["body"]
        if what == "broken input":
            # The case fails at its second start; its own teardown is clean.
            if (failure.phase, failure.observation, len(children)) != ("abnormal", None, 2) or kept not in failure.trace:
                raise RuntimeError(f"lifecycle stub: {what} gave {failure.phase} {len(children)}")
        elif (failure.phase, failure.observation) != ("teardown", None) or any(
                text not in failure.trace for text in ("Defect: wire", kept)):
            raise RuntimeError(f"lifecycle stub: {what} gave {failure.phase}")


def serialization_stub(module, make, start, servers):
    """Secrets that cannot be encoded fail one gate's Case.start before a child
    exists. module.subprocess is replaced while it runs. make(stubbed) returns a
    case that holds those servers and no child; start(case, secrets) is its real
    start. No launch is attempted, the registry stays empty, every server is
    closed once, the encoding error stays in the trace and nothing is credited."""
    class Server:
        closes = 0

        def close(self):
            self.closes += 1

    stubbed = [Server() for _ in range(servers)]
    launches, cases = [], []

    def launch(*args, **values):
        launches.append(1)  # counted before it can raise
        raise OSError("launch")

    def context(name):
        cases.append(make(stubbed))
        return cases[-1]

    def body(c):
        start(c, {"access": object()})

    real = module.subprocess
    module.subprocess = types.SimpleNamespace(Popen=launch, PIPE=subprocess.PIPE,
                                              TimeoutExpired=subprocess.TimeoutExpired)
    try:
        failed = run([body], context, lambda *_, **__: None)
    finally:
        module.subprocess = real
    closes = [server.closes for server in stubbed]
    if launches or [c.processes for c in cases] != [[]] or closes != [1] * servers:
        raise RuntimeError(f"serialization stub: {len(launches)} launches, closed {closes}")
    failure = failed.get("body")
    if (not failure or (failure.phase, failure.observation) != ("abnormal", None)
            or "TypeError: Object of type object is not JSON serializable" not in failure.trace):
        raise RuntimeError("serialization stub: the case did not fail at the encoding")
    try:
        expect("serialization stub", failed, {"body": "wire"})
    except AssertionError:
        return
    raise RuntimeError("serialization stub: an encoding failure was credited")


def report(failed, total):
    """Prints the failures and ends with their status."""
    for name, failure in failed.items():
        print(f"--- {name} ({failure.phase})\n{failure.trace}")
    print(f"{total - len(failed)} of {total} cases passed")
    raise SystemExit(1 if failed else 0)


def expect(mutant, failed, expected):
    """expected is {case: observation}: exactly those cases fail, each in its
    body and with that observation."""
    got = {name: (f.phase, f.observation) for name, f in failed.items()}
    want = {name: ("case", observation) for name, observation in expected.items()}
    if got != want:
        traces = "".join(f.trace for f in failed.values())
        raise AssertionError(f"mutant {mutant}: failed {got}, expected {want}\n{traces}")


def self_test():
    """Stub controls for the selection, the invocation count and the mutation
    comparison. No process, file or socket is used."""
    def quiet(*_, **__):
        pass

    def named(name, body=lambda context: None):
        def case(context):
            body(context)
        case.__name__ = name
        return case

    def refused(call, what):
        try:
            call()
        except (Selection, AssertionError):
            return
        raise RuntimeError("control accepted: " + what)

    ran, setups = [], []
    stubs = [named(n, lambda context, n=n: ran.append(n)) for n in ("alpha", "beta")]

    def setup():
        setups.append(1)
        return lambda name: None

    for names in (["gamma"], ["alpha", "gamma"], ["alpha", "alpha"], [], [""]):
        refused(lambda: run_suite(stubs, names, setup, quiet), f"names {names}")
    refused(lambda: run_suite([stubs[0], stubs[0]], None, setup, quiet), "a name registered twice")
    for argv in (["run", "d", "n", "dir", "alpha"], ["case", "d", "n", "dir"], ["other", "d", "n", "dir"],
                 ["run", "d", "n"]):
        refused(lambda: arguments(argv, "usage"), f"arguments {argv}")
    if ran or setups:
        raise RuntimeError("a refused selection reached setup")
    if run_suite(stubs, ["beta"], setup, quiet) or ran != ["beta"]:
        raise RuntimeError(f"one named case ran {ran}")
    ran.clear()
    if run_suite(stubs, None, setup, quiet) or sorted(ran) != ["alpha", "beta"]:
        raise RuntimeError(f"run-all ran {ran}")

    workers = []

    def counting(count):
        workers.append(count)
        return ThreadPoolExecutor(count)

    ran.clear()
    run(stubs, lambda name: None, quiet, counting)
    if workers != [2] or sorted(ran) != ["alpha", "beta"]:
        raise RuntimeError(f"workers {workers}, ran {ran}")

    def fail_with(error):
        def body(context):
            raise error
        return body

    def control(body, make=lambda name: None, extra=()):
        cases = [named("wanted", body), *extra]
        expect("stub", run(cases, make, quiet), {"wanted": "wire"})

    wire = fail_with(Defect("wire"))
    control(wire)
    for what, body in (("timeout", fail_with(subprocess.TimeoutExpired("driver", 1))),
                       ("crash", lambda context: exited(-5, 0, b"")),
                       ("driver refusal", lambda context: exited(2, 0, b"driver: config")),
                       ("an ordinary assertion in the right case", fail_with(Mismatch("wire"))),
                       ("another defect in the right case", fail_with(Defect("elsewhere"))),
                       ("no failure", lambda context: None)):
        refused(lambda: control(body), what)
    refused(lambda: control(wire, extra=[named("other", wire)]), "an extra failure")

    def two_rows(first, code, sent):
        """An unrelated row, then the row of the defect with its exit and wire."""
        def body(context):
            exited(first, 0, b"")
            credit(code == 0 and sent == "encoded", {"wire": lambda: code == 5 and sent == "raw"}, "second row")
        return body

    control(two_rows(0, 5, "raw"))
    for what, body in (("the exit pair on an earlier row", two_rows(5, 5, "raw")),
                       ("no wire evidence", two_rows(0, 5, None)),
                       ("other wire evidence", two_rows(0, 5, "other"))):
        refused(lambda: control(body), what)

    class Scanned:
        def scan(self):
            raise Defect("wire")

    class Stuck:
        def close(self):
            raise OSError("close")

    def broken(name):
        raise Defect("wire")

    refused(lambda: control(lambda context: None, make=lambda name: Scanned()), "a scan finding")
    refused(lambda: control(wire, make=lambda name: Stuck()), "a teardown failure")
    refused(lambda: control(wire, make=broken), "a setup failure")
