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
from dataclasses import dataclass
import subprocess
import time
import traceback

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


def ended(got, output, want=None):
    """The exit status of a driver, for a case that judges it itself. A signal,
    or the driver's own refusal to start (exit 2 and a "driver:" line), is not an
    observation."""
    tail = output.decode(errors="replace")[-800:]
    if got < 0 or (got == 2 and want != 2 and "driver:" in tail):
        raise Abnormal(f"exit {got}: {tail}")
    return got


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
