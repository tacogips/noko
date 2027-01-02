#!/usr/bin/env python3
"""Gate for local definition prompt updates, undo and redo.

Run by `mise run verify:definition-edits`. RAVEN_RUN_DIR holds builds, traces
and logs. TMPDIR is a private run directory that holds every fixture. All
children are foreground or owned and reaped. Loopback only, synthetic data.
"""
import fcntl
import http.client
import json
import os
from pathlib import Path
import re
import secrets
import select
import signal
import sqlite3
import subprocess
import sys
import tempfile
import time
from contextlib import ExitStack
from types import SimpleNamespace

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "tests"))
sys.path.append(str(ROOT / "tests" / "web_editor"))
from judgments import Verdicts, one_summary  # noqa: E402
import workflow_fixture  # noqa: E402
from owned_server import Owned  # noqa: E402
# fd_env and the constants stay part of this module's surface for the gates that load it.
from workflow_fixture import DEPS, MEMORY, fd_env  # noqa: E402
from workflow_process import (  # noqa: E402
    PROCESS_LIMIT, Checkout, ScriptedTests, test_build, test_launches, test_run)
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR") or not os.environ.get("TMPDIR"):
    sys.exit("run through mise run verify:definition-edits")
RUN = Path(tempfile.mkdtemp(prefix="definition-edits.", dir=os.environ["RAVEN_RUN_DIR"]))
SCRATCH = Path(os.environ["TMPDIR"])
SENTINEL = "SENTINEL-PROMPT-7f3a"
CHECKOUT = Checkout(RUN, ROOT)


def require(cond, what):
    if not cond:
        raise SystemExit(f"FAIL {what} (logs in {RUN})")


def run(label, cmd, expect=(0,), checkout=None):
    done = (checkout or CHECKOUT)(label, cmd, expect=expect)
    require(done.ok, label)
    return done.text


# -- static gates -----------------------------------------------------------

def boundaries():
    run("deps-decision", ["python", "-B", DEPS, "odin/definitionedit", "--forbid", "odin/catalog", "--forbid",
                          "odin/flowplan", "--forbid", "odin/cmd", "--forbid", "vendor"])
    run("deps-catalog", ["python", "-B", DEPS, "odin/catalog", "--require", "odin/definitionedit", "--require",
                         "odin/flowplan", "--forbid", "odin/definitionapi", "--forbid", "odin/cmd", "--forbid",
                         "vendor/odin-graphql"])
    run("deps-api", ["python", "-B", DEPS, "odin/definitionapi", "--require", "odin/catalog", "--forbid", "odin/cmd"])
    run("deps-host", ["python", "-B", DEPS, "odin/cmd/noko", "--require", "odin/definitionapi"])
    out = run("probe-private", ["odin", "check", "tests/definition_edits/probe_private", "-max-error-count:20"], expect=(1,))
    for name in ("publish_prepared", "commit_publication", "load_branch", "plan_definition", "record_definition"):
        require(f"'{name}' is not exported by 'catalog'" in out, f"private name {name} was not refused")


def lean(source="odin/definitionedit/proofs/DefinitionEdit.lean", namespace="DefinitionEdit", count=6):
    proof = ROOT / source
    text = proof.read_text()
    require(re.search(r"\b(sorry|admit|axiom|native_decide|unsafe)\b", text) is None, "unchecked proof construct")
    run("lean", [".raven/raven", "lean", "prove", proof.relative_to(ROOT)])
    theorems = re.findall(r"^theorem (\w+)", text, re.M)
    require(len(theorems) == count, "the proof lost a theorem")
    audit = RUN / "Axioms.lean"
    audit.write_text(text + "".join(f"#print axioms {namespace}.{t}\n" for t in theorems))
    # A bare `lean` can be an elan shim with no default toolchain, so ask mise for the pinned install.
    where = run("lean-where", ["mise", "where", "github:leanprover/lean4"]).strip().splitlines()
    install = Path(where[-1] if where else "")
    require(install.is_absolute() and install.is_dir(), "missing pinned lean install")
    binary = next((p for p in (install / ".mise-bins" / "lean", install / "bin" / "lean") if p.is_file()), None)
    require(binary is not None and os.access(binary, os.X_OK), "missing pinned lean executable")
    require("version 4.36.0" in run("lean-version", [binary, "--version"]), "lean is not the pinned 4.36.0")
    out = run("lean-axioms", [binary, audit])
    found = set()
    for group in re.findall(r"depends on axioms: \[([^\]]*)\]", out):
        found |= {a.strip() for a in group.split(",") if a.strip()}
    require(found <= {"propext", "Classical.choice", "Quot.sound"}, f"unexpected axioms {found}")
    require(all(f"{namespace}.{t}" in out for t in theorems), "a theorem has no axiom report")


# package, the tests selected at run time (none selects all), the exact count
SUITES = (("odin/definitionedit", (), 4),
          ("odin/flowplan", tuple("flowplan." + n for n in (
              "text_replacement_changes_only_the_selected_token",
              "text_replacement_refuses_every_other_target",
              "text_replacement_enforces_the_decoded_limit",
              "text_replacement_escapes_controls_and_matches_decoded_ids",
              "text_replacement_enforces_the_escaped_document_limit",
              "text_replacement_refuses_inherited_and_bound_text")), 6),
          ("odin/catalog", tuple("catalog." + n for n in (
              "definition_edit_moves_replays_and_replaces_the_redo_branch",
              "definition_preview_and_refusals_write_nothing",
              "definition_ordinary_publication_starts_a_fresh_branch",
              "definition_delete_and_restore_start_a_fresh_branch",
              "definition_histories_and_request_keys_stay_independent",
              "definition_damaged_history_fails_closed",
              "definition_allocation_failure_writes_nothing")), 7))


def unit(run=run, root=RUN):
    for mode in check_modes.select(("none", "speed")):
        for package, names, count in SUITES:
            label = f"unit-{Path(package).name}-{mode}"
            test_build(run, f"build-{label}", package, root / label, ["-vet", f"-o:{mode}", *MEMORY])
            text, _ = test_run(run, label, root / label, names, count)
            require(one_summary(text, count), f"{label} did not run exactly {count} tests")


def check_launches():
    """Each suite is built once for a mode and selects its tests at run time. A
    failed build or an empty selection never passes. Nothing is compiled."""
    modes = check_modes.select(("none", "speed"))
    counts = {f"unit-definitionedit-{mode}": 4 for mode in modes}
    def scripted(**options):
        return Verdicts(ScriptedTests(require, counts, **options))

    good = scripted()
    unit(good, RUN / "controls")
    expected = {(package, f"-o:{mode}"): [names] for mode in modes for package, names, _ in SUITES}
    require(test_launches(good.test_commands()) == expected, f"test launches {good.test_commands()}")
    require([count for _, _, count in SUITES] == [4, 6, 7] and
            all(not names or len(names) == count for _, names, count in SUITES), "the suite counts changed")
    # A second count beside the genuine one is no finished run.
    echoed = {name: "Finished 9 tests in 1ms. All tests were successful.\n" for name in counts}
    try:
        unit(scripted(says=echoed), RUN / "controls")
    except SystemExit:
        pass
    else:
        require(False, "a unit run with two counts was accepted")
    for fault in (f"build-unit-flowplan-{modes[0]}", "selection"):
        try:
            unit(scripted(fault=fault), RUN / "controls")
        except SystemExit:
            continue
        require(False, f"a unit run with a {fault} fault was accepted")


MUTANTS = (("DEFINITION_MUTANT", "off_by_one", "both_directions", 2, "version"),
           ("DEFINITION_MUTANT", "missing_revision_check", "stale_aba", 3, "status"),
           ("DEFINITION_MUTANT", "retained_redo", "branch_replacement", 5, "branch"),
           ("REPLAY_MUTANT", "wrong_owner", "both_directions", 1, "cursor"),
           ("REPLAY_MUTANT", "double_publication", "both_directions", 1, "revision"))


def model():
    faults = fault_controls.wanted("verify:definition-edits", [
        row for key, mutant, *_ in MUTANTS
        for row in fault_controls.defines(key, (mutant,), "odin/definitionedit" if key == "DEFINITION_MUTANT"
                                          else "tests/definition_edits/replay")
    ])
    spec = "tests/definition_edits/DefinitionEdit.qnt"
    witnesses = ["both_directions", "branch_replacement", "stale_aba", "exact_retry", "revocation", "full_history"]
    traces = RUN / "traces"
    traces.mkdir()
    run("quint-check", [".raven/raven", "quint", "check", spec])
    run("quint-witnesses", ["quint", "test", spec, "--match", "_run$", "--backend", "rust", "--seed=12345",
                            "--out-itf", f"{traces}/{{test}}.itf.json"])
    run("quint-invariant", ["quint", "run", spec, "--invariant=safe", "--max-samples=1000", "--max-steps=12",
                            "--seed=12345", "--backend", "rust", "--verbosity=1"])
    named = [traces / f"{w}_run.itf.json" for w in witnesses]
    require(all(p.is_file() for p in named) and len(list(traces.glob("*.itf.json"))) == len(named),
            "the witness traces are not exactly the named set")
    replay = RUN / "replay"
    run("replay-build", ["odin", "build", "tests/definition_edits/replay", *check_modes.plain(), "-vet", f"-out:{replay}"])
    run("replay", [replay, *named])

    for key, mutant, witness, step, field in MUTANTS if faults else ():
        exe = RUN / f"replay-{mutant}"
        run(f"build-{mutant}", ["odin", "build", "tests/definition_edits/replay", *check_modes.plain(), f"-define:{key}={mutant}",
                                f"-out:{exe}"])
        out = run(f"mutant-{mutant}", [exe, traces / f"{witness}_run.itf.json"], expect=(1,))
        require(f"step={step} field={field}" in out, f"mutant {mutant} did not diverge at step {step} on {field}")


# -- processes --------------------------------------------------------------

def document(ident, first, second="same"):
    return ('{"format":"noko-local-v1","id":"%s","entryStepId":"s",  "nodes":['
            '{"id":"n","kind":"literal","text":%s},{"id":"m","kind":"literal","text":%s}],'
            '"steps":[{"id":"s","nodeId":"n"},{"id":"t","nodeId":"m"}],'
            '"transitions":[{"fromStepId":"s","target":{"kind":"local","toStepId":"t"}}]}\n'
            % (ident, json.dumps(first, ensure_ascii=False), json.dumps(second))).encode()


def request_id(n):
    return f"{n:032x}"


class Fixture(workflow_fixture.Fixture):
    """The shared job with this gate's scratch directory, logs and catalog consumer."""

    def __init__(self, binary, consumer, stack, checkout=None, scratch=None):
        super().__init__(binary, consumer, stack, scratch or SCRATCH, checkout or CHECKOUT, require, SENTINEL)

    def edit(self, verb, name, version, revision, n, *extra, expect=0):
        return self.call("definition", verb, name, "--expected-version", str(version), "--expected-revision",
                         str(revision), "--request-id", request_id(n), "--yes", "--output", "json", *extra,
                         expect=expect)

    def consume(self, *args):
        done = self.launch("consume", [self.consumer, args[0], self.job / "config", self.job / "store", *args[1:]],
                           cwd=ROOT, pass_fds=())
        require(done.returncode == 0, f"consumer {args[0]} exit {done.returncode}: {done.stderr[:600]!r}")
        return done.stdout

    def current(self, name):
        head, _, body = self.consume("current", name).partition(b"\n")
        version, revision = head.split()
        return int(version), int(revision), body

    def import_workflow(self, name, data):
        path = self.job / "project" / f"{name}.json"
        path.write_bytes(data)
        path.chmod(0o600)
        self.consume("import", name, str(path))

    def state(self):
        db = self.job / "store" / "catalog.sqlite"
        with sqlite3.connect(db.as_uri() + "?mode=ro", uri=True) as con:
            schema = con.execute("SELECT type, name, sql FROM sqlite_master ORDER BY name").fetchall()
            rows = {n: sorted(con.execute(f'SELECT * FROM "{n}"').fetchall(), key=repr)
                    for t, n, _ in schema if t == "table"}
        con.close()
        return schema, rows


ANNOUNCEMENT = rb"http://127\.0\.0\.1:([0-9]{1,5})/graphql\n"
ANNOUNCEMENT_LIMIT = 256
ANNOUNCEMENT_SECONDS = 20


def read_announcement(fd, seconds, limit=ANNOUNCEMENT_LIMIT, ready=select.select):
    """One line of at most `limit` bytes under one deadline, however it is split."""
    end, line = time.monotonic() + seconds, b""
    while b"\n" not in line:
        left = end - time.monotonic()
        require(left > 0, "no listener announcement")
        if not ready([fd], [], [], left)[0]:
            continue
        chunk = os.read(fd, limit + 1 - len(line))
        require(chunk, "the listener ended before its announcement")
        line += chunk
        require(len(line) <= limit, "the listener announcement is too long")
    return line


class Listener:
    def __init__(self, fixture, *flags, popen=subprocess.Popen, seconds=ANNOUNCEMENT_SECONDS, ready=select.select,
                 temporary=tempfile.TemporaryFile):
        self.token = secrets.token_hex(32)
        # The log belongs to this object: every way out closes it.
        self.stderr = temporary(dir=SCRATCH)
        self.closed = False
        try:
            self.proc = popen([fixture.binary, "workflow", "definition", "serve", *flags],
                              cwd=fixture.job / "cwd", env=fixture.env, pass_fds=fixture.fds,
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=self.stderr)
        except BaseException:
            try:
                self.stderr.close()
            except BaseException as error:
                print(f"the listener log close also failed: {type(error).__name__}: {error}", flush=True)
            raise
        self.owned = Owned(self.proc, "definition listener")
        try:
            self.proc.stdin.write(self.token.encode() + b"\n")
            self.proc.stdin.close()
            match = re.fullmatch(ANNOUNCEMENT, read_announcement(self.proc.stdout.fileno(), seconds, ready=ready))
            require(match, "bad listener announcement")
            self.port = int(match.group(1))
        except BaseException as error:
            self.close(error)
            raise

    def __enter__(self):
        return self

    def __exit__(self, _kind, error, _trace):
        self.close(error)

    def close(self, primary=None):
        """Ends and reaps the listener, then reads its log. An error here is
        raised only when `primary` is None."""
        if self.closed:
            return
        self.closed = True
        failure, leaked = None, False
        try:
            if self.proc.poll() is None:
                self.proc.terminate()
                self.proc.wait(timeout=15)
        except subprocess.TimeoutExpired:
            pass  # the release kills it
        except BaseException as error:
            failure = error
        try:
            self.owned.release(primary or failure)
        except BaseException as error:
            failure = failure or error
        try:
            self.stderr.seek(0)
            leaked = SENTINEL.encode() in self.stderr.read()
        except BaseException as error:
            failure = failure or error
        if leaked:
            failure = failure or SystemExit(f"FAIL the listener logged prompt text (logs in {RUN})")
        try:
            self.stderr.close()
        except BaseException as error:
            failure = failure or error
        if failure is not None:
            if primary is None:
                raise failure
            print(f"the listener cleanup also failed: {type(failure).__name__}: {failure}", flush=True)

    def post(self, query, variables=None, token=None):
        connection = http.client.HTTPConnection("127.0.0.1", self.port, timeout=30)
        try:
            body = {"query": query}
            if variables is not None:
                body["variables"] = variables
            connection.request("POST", "/graphql", json.dumps(body).encode(),
                               {"Content-Type": "application/json",
                                "Authorization": "Bearer " + (token or self.token)})
            response = connection.getresponse()
            return response.status, json.loads(response.read())
        finally:
            connection.close()


def run_writers(argvs, popen=subprocess.Popen, **options):
    """Starts every writer before it waits for one and gives (status, stdout,
    stderr) of each. Every started writer is reaped and its pipes closed, also
    after a failed start, wait or cleanup; the first error propagates."""
    writers, primary = [], None
    try:
        for argv in argvs:
            child = popen(argv, stdout=subprocess.PIPE, stderr=subprocess.PIPE, **options)
            writers.append(Owned(child, f"writer {len(writers)}"))
        replies = []
        for writer in writers:
            out, err = writer.process.communicate(timeout=PROCESS_LIMIT)
            replies.append((writer.process.returncode, out, err))
        return replies
    except BaseException as error:
        primary = error
        raise
    finally:
        failure = None
        for writer in writers:
            try:
                writer.release(primary)
            except BaseException as error:
                failure = failure or error
        if failure is not None and primary is None:
            raise failure


def durability_cut(argv, cwd, env, grants, point, popen=subprocess.Popen, pipe=os.pipe, duplicate=fcntl.fcntl):
    """Runs one probe up to `point`, kills it there, reaps it and gives its
    streams. Beyond the standard streams the child gets copies of `grants` and
    the two probe pipes on 3 and 4, and nothing else of this process. Every
    descriptor made here is closed before it returns."""
    with ExitStack() as stack:
        def own(fd):
            stack.callback(os.close, fd)
            return fd

        def pair():
            ends = pipe()
            return own(ends[0]), own(ends[1])

        # Occupy 3 and 4 so that no descriptor of the launch itself lands there.
        while own(os.open(os.devnull, os.O_RDONLY)) <= 4:
            pass
        sr, sw = pair()
        cr, cw = pair()
        granted = tuple(own(duplicate(fd, fcntl.F_DUPFD, 40)) for fd in grants)
        signal_end, control_end = (own(duplicate(fd, fcntl.F_DUPFD, 20)) for fd in (sw, cr))
        env = dict(env)
        fd_env(env, granted)

        def setup():
            os.dup2(signal_end, 3)
            os.dup2(control_end, 4)

        child = popen(argv, cwd=cwd, env=env, pass_fds=(3, 4, *granted), preexec_fn=setup,
                      stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        owned, primary = Owned(child, f"probe {point}"), None
        try:
            os.write(cw, b"NOKODUR1")
            require(select.select([sr], [], [], 15)[0], f"{point} was not reached")
            require(os.read(sr, 2) == b"D\n", point)
            child.kill()
            out, err = child.communicate(timeout=PROCESS_LIMIT)
            require(child.returncode == -signal.SIGKILL, point)
            return out, err
        except BaseException as error:
            primary = error
            raise
        finally:
            owned.release(primary)


# -- the judgments of the process helpers, before anything is compiled --------

def open_descriptors():
    found = set()
    for fd in range(256):
        try:
            os.fstat(fd)
            found.add(fd)
        except OSError:
            pass
    return found


def raised_by(action):
    try:
        action()
    except BaseException as error:
        return error
    return None


class Writer:
    """A scripted `Popen` child. `plan` answers communicate: an exception is
    raised once, else (status, out, err)."""

    def __init__(self, journal, plan, drain=None):
        self.journal, self.plan, self.drain = journal, list(plan), drain
        self.returncode, self.signals = None, 0
        self.stdout, self.stderr = tempfile.TemporaryFile(dir=SCRATCH), tempfile.TemporaryFile(dir=SCRATCH)

    def communicate(self, timeout):
        self.journal.append("wait")
        step = self.plan.pop(0) if self.plan else self.drain
        if isinstance(step, BaseException):
            raise step
        if step is None:
            self.returncode = -9 if self.returncode is None else self.returncode
            return b"", b""
        self.returncode = step[0]
        return step[1], step[2]

    def poll(self):
        return self.returncode

    def wait(self, timeout):
        self.returncode = -9 if self.returncode is None else self.returncode
        return self.returncode

    def kill(self):
        self.signals += 1


def check_writers():
    def scripted(*plans, fail_start=None):
        journal, started = [], []

        def popen(argv, **options):
            journal.append("start")
            if fail_start is not None and len(started) == fail_start:
                raise OSError("no second writer")
            started.append(Writer(journal, *plans[len(started)]))
            return started[-1]

        replies, error = None, None
        try:
            replies = run_writers([["a"], ["b"]], popen=popen)
        except BaseException as caught:
            error = caught
        require(all(w.returncode is not None and w.stdout.closed and w.stderr.closed for w in started),
                "control: a writer or its stream was left")
        return replies, error, journal

    clean, error, journal = scripted(([(0, b"x", b"")],), ([(1, b"", b"Busy\n")],))
    require(error is None and clean == [(0, b"x", b""), (1, b"", b"Busy\n")], f"control: replies {clean}")
    require(journal[:3] == ["start", "start", "wait"], f"control: writers did not overlap {journal}")
    _, error, journal = scripted(([],), fail_start=1)
    require(isinstance(error, OSError) and journal[:2] == ["start", "start"], "control: a failed second start")
    for first in (subprocess.TimeoutExpired("a", 1), KeyboardInterrupt()):
        _, error, _ = scripted(([first],), ([(0, b"", b"")],))
        require(error is first, "control: the first wait error was lost")
    first = KeyboardInterrupt()
    _, error, _ = scripted(([first], OSError("drain")), ([], OSError("drain again")))
    require(error is first, "control: a failed cleanup drain replaced the first error")


def check_listener():
    class Input:
        def __init__(self, failure):
            self.failure, self.closed = failure, False

        def write(self, data):
            if self.failure is not None:
                raise self.failure

        def close(self):
            self.closed = True

    class Log:
        """The listener's log file, whose close can fail after it closed."""

        def __init__(self, failure):
            self.file, self.failure = tempfile.TemporaryFile(dir=SCRATCH), failure

        def write(self, data):
            return self.file.write(data)

        def seek(self, at):
            return self.file.seek(at)

        def read(self):
            return self.file.read()

        @property
        def closed(self):
            return self.file.closed

        def close(self):
            if self.file.closed:
                return
            self.file.close()
            if self.failure is not None:
                raise self.failure

    class Child:
        def __init__(self, said, ended, log, stderr, write_failure, drain_failure):
            read, write = os.pipe()
            os.write(write, said)
            self.write = None if ended else write
            if ended:
                os.close(write)
            self.stdout = os.fdopen(read, "rb", buffering=0)
            self.stdin, self.drain_failure = Input(write_failure), drain_failure
            self.stderr, self.returncode, self.waits = None, None, 0
            stderr.write(log)

        def poll(self):
            return self.returncode

        def terminate(self):
            self.returncode = 0

        def kill(self):
            self.returncode = -9

        def wait(self, timeout):
            self.waits += 1
            return self.returncode

        def communicate(self, timeout):
            if self.drain_failure is not None:
                raise self.drain_failure
            return b"", None

    fixture = SimpleNamespace(binary="scripted", job=SCRATCH, env={}, fds=())

    def scripted(said, ended=False, log=b"", ready=select.select, write=None, drain=None, closing=None,
                 spawn=None, body=None):
        children, logs = [], []

        def temporary(dir):
            logs.append(Log(closing))
            return logs[-1]

        def popen(argv, stderr, **options):
            if spawn is not None:
                raise spawn
            children.append(Child(said, ended, log, stderr, write, drain))
            return children[-1]

        listener, error = None, None
        try:
            listener = Listener(fixture, popen=popen, seconds=1, ready=ready, temporary=temporary)
            with listener:
                if body is not None:
                    raise body
        except BaseException as caught:
            error = caught
        require(len(logs) == 1 and logs[0].closed, "control: the listener log was left open")
        for child in children:
            require(child.returncode is not None and child.waits > 0 and child.stdin.closed and child.stdout.closed,
                    "control: the listener was left")
            if child.write is not None:
                os.close(child.write)
        return listener, error

    line = b"http://127.0.0.1:4242/graphql\n"
    listener, error = scripted(line)
    require(error is None and listener.port == 4242, f"control: announcement {error}")
    # One byte at a time: the reader joins the pieces.
    read, write = os.pipe()
    try:
        pieces = iter([line[:1], line[1:9], line[9:]])

        def feed(fds, *_):
            os.write(write, next(pieces))
            return fds, [], []

        require(read_announcement(read, 1, ready=feed) == line, "control: a split announcement")
    finally:
        os.close(read)
        os.close(write)
    interrupted = KeyboardInterrupt()

    def interrupt(*_):
        raise interrupted

    for what, options, reason in (("a silent prefix", {"said": line[:20]}, "no listener announcement"),
                                  ("overflow", {"said": b"h" * 300}, "too long"),
                                  ("EOF", {"said": line[:20], "ended": True}, "ended before"),
                                  ("an extra line", {"said": line + b"x"}, "bad listener announcement")):
        _, error = scripted(**options)
        require(isinstance(error, SystemExit) and reason in str(error), f"control: {what} gave {error}")
    _, error = scripted(line, ready=interrupt)
    require(error is interrupted, "control: an interrupted read")
    _, error = scripted(line, log=SENTINEL.encode())
    require(isinstance(error, SystemExit) and "logged prompt text" in str(error), f"control: sentinel {error}")
    _, error = scripted(b"h" * 300, log=SENTINEL.encode())
    require(isinstance(error, SystemExit) and "too long" in str(error), "control: the first error was replaced")

    # The token write is interrupted and the cleanup drain fails too.
    _, error = scripted(line, write=interrupted, drain=OSError("drain"))
    require(error is interrupted, f"control: an interrupted token write gave {error}")
    # A log that cannot be closed replaces no earlier error and hides none.
    closing = OSError("close")
    refused = OSError("spawn")
    _, error = scripted(line, spawn=refused, closing=closing)
    require(error is refused, f"control: a refused spawn gave {error}")
    _, error = scripted(line + b"x", closing=closing)
    require(isinstance(error, SystemExit) and "bad listener announcement" in str(error),
            f"control: close over a startup error {error}")
    broken = ValueError("body")
    _, error = scripted(line, closing=closing, body=broken)
    require(error is broken, f"control: close over a body error {error}")
    _, error = scripted(line, log=SENTINEL.encode(), closing=closing)
    require(isinstance(error, SystemExit) and "logged prompt text" in str(error), "control: close over the sentinel")
    _, error = scripted(line, closing=closing)
    require(error is closing, f"control: a sole close failure gave {error}")


PROBE_CHILD = """import os, time
os.read(4, 8)
found = []
for fd in range(3, 256):
    try:
        os.fstat(fd)
        found.append(fd)
    except OSError:
        pass
print(*found, flush=True)
os.write(3, b"D\\n")
time.sleep(60)
"""


def check_probe_isolation():
    """Two successive real children see their own grants and pipes and nothing
    else; a refused pipe or duplicate leaves no descriptor behind."""
    with ExitStack() as stack:
        sentinel = os.open(os.devnull, os.O_RDONLY)
        stack.callback(os.close, sentinel)
        os.set_inheritable(sentinel, True)
        grants = []
        for _ in range(2):
            grant = os.open(os.devnull, os.O_RDONLY)
            stack.callback(os.close, grant)
            grants.append(grant)
        before = open_descriptors()
        for point in ("first", "second"):
            out, _ = durability_cut([sys.executable, "-I", "-c", PROBE_CHILD], SCRATCH, {}, grants, point)
            seen = [int(fd) for fd in out.split()]
            require(seen[:2] == [3, 4] and len(seen) == 4 and all(fd >= 40 for fd in seen[2:]),
                    f"control: the {point} child saw {seen}")
            require(open_descriptors() == before, f"control: the {point} point left descriptors")

        def refuse_after(real, allowed):
            calls = iter(range(allowed))

            def call(*args):
                if next(calls, None) is None:
                    raise OSError("refused")
                return real(*args)

            return call

        def no_child(*args, **options):
            require(False, "control: a child was started after a refusal")

        for name, real, count in (("pipe", os.pipe, 2), ("duplicate", fcntl.fcntl, 4)):
            for allowed in range(count):
                error = raised_by(lambda: durability_cut(["x"], SCRATCH, {}, grants, "refused", popen=no_child,
                                                         **{name: refuse_after(real, allowed)}))
                require(isinstance(error, OSError), f"control: {name} {allowed} gave {error}")
                require(open_descriptors() == before, f"control: {name} {allowed} left descriptors")


SELECT = "{ version { versionId revision documentJson } }"
QUERY = 'query { workflowDefinition(workflowName: "demo") %s }' % SELECT
INPUTS = {"updateWorkflowDefinitionPrompt": "UpdateWorkflowDefinitionPromptInput",
          "undoWorkflowDefinition": "WorkflowDefinitionMoveInput",
          "redoWorkflowDefinition": "WorkflowDefinitionMoveInput"}


def mutate(server, root, version, revision, n, select_text=SELECT, **extra):
    query = "mutation($input: %s!) { %s(input: $input) %s }" % (INPUTS[root], root, select_text)
    value = {"workflowName": "demo", "expectedVersionId": str(version), "expectedRevision": revision,
             "requestId": request_id(n), **extra}
    return server.post(query, {"input": value})


def version_of(reply, field):
    status, body = reply
    require(status == 200 and "errors" not in body, f"{field} failed: {status} {body.get('errors')}")
    v = body["data"][field]["version"]
    return int(v["versionId"]), v["revision"], (v["documentJson"] or "").encode()


def refused(reply, what):
    status, body = reply
    require(body.get("errors") and not body.get("data"), f"{what} was not refused: {status}")
    require(SENTINEL not in json.dumps(body), f"{what} echoed prompt text")


def scenario(binary, consumer, stack):
    f = Fixture(binary, consumer, stack)
    f.call("catalog", "init")
    a = document("demo", "a \"quoted\" é")
    b = document("demo", SENTINEL + " B\n")
    other = document("other", "x")
    f.import_workflow("demo", a)
    f.import_workflow("other", other)
    (f.job / "project" / "b.txt").write_bytes((SENTINEL + " B\n").encode())
    (f.job / "project" / "b.txt").chmod(0o600)
    (f.job / "project" / "link.txt").symlink_to(f.job / "project" / "b.txt")

    # Previews and rejected requests leave every durable row and the schema alone.
    before = f.state()
    fences = ("--expected-version", "1", "--expected-revision", "1")
    preview = json.loads(f.call("definition", "update-prompt", "demo", *fences, "--node", "n", "--text-file",
                                "b.txt", "--dry-run", "--output", "json"))
    require(preview == {"version": "2", "revision": 2, "dryRun": True}, f"preview {preview}")
    for verb in ("undo", "redo"):
        f.call("definition", verb, "demo", *fences, "--dry-run", expect=1)
    base = ("definition", "update-prompt", "demo", *fences, "--node", "n", "--text", SENTINEL)
    for extra in ((), ("--yes",), ("--request-id", request_id(9)),
                  ("--yes", "--request-id", request_id(9), "--history-retention", "1"),
                  ("--yes", "--request-id", request_id(9), "--yes"),
                  ("--yes", "--request-id", request_id(9), "--text-file", "b.txt"),
                  ("--yes", "--request-id", request_id(9), "surplus")):
        f.call(*base, *extra, expect=2)
    for extra in (("--text-file", "link.txt"), ("--text-file", "../cwd"), ("--text-file", "absent")):
        f.call("definition", "update-prompt", "demo", *fences, "--node", "n", *extra, "--dry-run", expect=1)
    f.call("definition", "update-prompt", "demo", *fences, "--text", SENTINEL, "--dry-run", expect=1)
    f.edit("update-prompt", "demo", 1, 1, 9, "--node", "absent", "--text", SENTINEL, expect=1)
    require(f.state() == before, "a preview or rejection wrote durable state")

    written = json.loads(f.edit("update-prompt", "demo", 1, 1, 10, "--node", "n", "--text-file", "b.txt"))
    require(written["version"] == "2" and written["revision"] == 2 and written["snapshot"].endswith("/demo/2"),
            f"update {written}")
    require(f.current("demo") == (2, 2, b), "B is not byte exact")
    require(f.current("other") == (1, 1, other), "another workflow changed")

    # Limited grants refuse before any write.
    durable = f.state()
    with Listener(f, "--read") as server:
        refused(server.post(QUERY), "document without source")
        refused(mutate(server, "undoWorkflowDefinition", 2, 2, 11, "{ version { versionId } }"), "no author")
    with Listener(f, "--read", "--author") as server:
        refused(mutate(server, "undoWorkflowDefinition", 2, 2, 11), "selected document without source")
        refused(mutate(server, "undoWorkflowDefinition", 2, 2, 11,
                       "{ ...F } } fragment F on DefinitionNavigationPayload { version { documentJson }"),
                "document through a fragment")
    with Listener(f, "--read", "--source", "--author") as server:
        refused(server.post(QUERY, token=secrets.token_hex(32)), "wrong bearer")
        # Aliases are admitted within one root. Two roots are refused.
        status, body = server.post('query { a: workflowDefinition(workflowName: "demo") { v: version { n: revision } } }')
        require(status == 200 and body["data"]["a"]["v"]["n"] == 2, "an alias was refused")
        refused(server.post("mutation { a: undoWorkflowDefinition(input: {workflowName: \"demo\", "
                            "expectedVersionId: \"2\", expectedRevision: 2, requestId: \"%s\"}) "
                            "{ version { versionId } } b: undoWorkflowDefinition(input: {workflowName: \"demo\", "
                            "expectedVersionId: \"2\", expectedRevision: 2}) { version { versionId } } }"
                            % request_id(11)), "two roots")
        refused(mutate(server, "updateWorkflowDefinitionPrompt", 2, 2, 11, nodeId="n", field="promptTemplate",
                       text=SENTINEL), "unknown field spelling")
        require(f.state() == durable, "a refused GraphQL request wrote durable state")
        require(version_of(server.post(QUERY), "workflowDefinition") == (2, 2, b), "inspect B")
        undone = version_of(mutate(server, "undoWorkflowDefinition", 2, 2, 12), "undoWorkflowDefinition")
        require(undone == (1, 3, a), f"undo to A: {undone[:2]}")

    # A new process redoes with durable readback.
    redone = json.loads(f.edit("redo", "demo", 1, 3, 13))
    require(redone["version"] == "2" and redone["revision"] == 4, f"redo {redone}")
    require(f.current("demo") == (2, 4, b), "redo readback")

    c = document("demo", "C")
    with Listener(f, "--read", "--source", "--author") as server:
        updated = version_of(mutate(server, "updateWorkflowDefinitionPrompt", 2, 4, 14, nodeId="n",
                                    field="prompt", text="C"), "updateWorkflowDefinitionPrompt")
        require(updated == (5, 5, c), f"GraphQL update {updated[:2]}")
        require(version_of(mutate(server, "undoWorkflowDefinition", 5, 5, 15), "undoWorkflowDefinition")
                == (2, 6, b), "GraphQL undo")
        require(version_of(mutate(server, "redoWorkflowDefinition", 2, 6, 16), "redoWorkflowDefinition")
                == (5, 7, c), "GraphQL redo")
        stale = f.state()
        refused(mutate(server, "undoWorkflowDefinition", 5, 5, 17), "stale caller")
        require(f.state() == stale, "a stale GraphQL request wrote")
    cli_undo = json.loads(f.edit("undo", "demo", 5, 7, 18))
    require(cli_undo["version"] == "2" and cli_undo["revision"] == 8, f"CLI undo {cli_undo}")

    durable = f.state()
    for verb, expect in (("undo", 0), ("redo", 0)):
        f.call("definition", verb, "demo", "--expected-version", "2", "--expected-revision", "8", "--dry-run",
               expect=expect)
    f.edit("undo", "demo", 2, 7, 19, expect=1)
    f.edit("undo", "demo", 5, 8, 19, expect=1)
    # Exact retry returns the original result, a changed payload conflicts.
    retry = json.loads(f.edit("redo", "demo", 1, 3, 13))
    require(retry == redone, f"retry {retry}")
    f.edit("redo", "demo", 1, 4, 13, expect=1)
    with Listener(f, "--read", "--source") as server:
        refused(mutate(server, "undoWorkflowDefinition", 2, 2, 12), "revoked retry")
    require(f.state() == durable, "preview, retry or refusal wrote durable state")

    # Both ends and a replaced redo branch. The abandoned content stays pinned.
    f.edit("undo", "demo", 2, 8, 20)
    f.edit("undo", "demo", 1, 9, 21, expect=1)
    f.edit("update-prompt", "demo", 1, 9, 22, "--node", "n", "--text", "D")
    f.edit("redo", "demo", 10, 10, 23, expect=1)
    require(f.current("demo")[:2] == (10, 10), "branch replacement")
    rows = f.state()[1]
    require(sum(1 for r in rows["content"] if r[0] == "demo") == 10, "history content was pruned")
    require(len(rows["definition_events"]) == 9 and len(rows["receipts"]) == 11, "receipt and audit counts")

    # Two writers at one fence commit exactly once.
    argv = [[f.binary, "workflow", "definition", "update-prompt", "demo", "--expected-version", "10",
             "--expected-revision", "10", "--node", "n", "--text", t, "--yes", "--request-id", request_id(n)]
            for n, t in ((30, "E"), (31, "F"))]
    codes = [code for code, _, _ in run_writers(argv, cwd=f.job / "cwd", env=f.env, pass_fds=f.fds)]
    require(sorted(codes) == [0, 1], f"concurrent writers {codes}")
    require(f.current("demo")[1] == 11, "concurrent writers moved twice")

    # Ordinary catalog reads keep working on the extended store.
    f.call("catalog", "inspect", "demo")
    listed = json.loads(f.call("catalog", "list"))
    require(any(e["id"] == "demo" for e in listed["entries"]), "list after edits")

    # A damaged extension fails closed.
    for damage in ("DELETE FROM definition_events WHERE seq=2 AND id='demo'",
                   "CREATE TRIGGER t AFTER INSERT ON receipts BEGIN SELECT 1; END",
                   "ALTER TABLE definition_events ADD COLUMN extra TEXT"):
        copy = Fixture(binary, consumer, stack)
        copy.call("catalog", "init")
        copy.import_workflow("demo", a)
        copy.edit("update-prompt", "demo", 1, 1, 1, "--node", "n", "--text", "z")
        with sqlite3.connect(copy.job / "store" / "catalog.sqlite") as con:
            con.execute(damage)
        con.close()
        copy.call("definition", "undo", "demo", "--expected-version", "2", "--expected-revision", "2",
                  "--dry-run", expect=1)


def interrupted(probe, binary, consumer, stack):
    """A cut before commit leaves nothing. A lost response replays once."""
    for point in ("apply-before-commit-v1", "apply-after-commit-v1"):
        f = Fixture(binary, consumer, stack)
        f.call("catalog", "init")
        f.import_workflow("demo", document("demo", "a"))
        before = f.state()
        args = ["workflow", "definition", "update-prompt", "demo", "--expected-version", "1",
                "--expected-revision", "1", "--node", "n", "--text", "b", "--yes", "--request-id", request_id(1)]
        durability_cut([probe, *args], f.job / "cwd", dict(f.env, NOKO_CATALOG_DURABILITY_TEST=point), f.fds, point)
        committed = point == "apply-after-commit-v1"
        require((f.state() != before) == committed, f"{point} durable state")
        f.edit("update-prompt", "demo", 1, 1, 1, "--node", "n", "--text", "b")
        require(f.current("demo")[:2] == (2, 2), f"{point} retry moved twice")
        require(len(f.state()[1]["definition_events"]) == 1, f"{point} audit count")


def processes():
    consumer = RUN / "consumer"
    for mode, flags in check_modes.select((("debug", ["-debug"]), ("speed", ["-o:speed"]))):
        binary = RUN / f"noko-{mode}"
        # Limit compiler workers after an intermittent SIGSEGV in the vetted debug build.
        thread_flags = ["-thread-count:1"] if mode == "debug" else []
        run(f"build-noko-{mode}", ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--",
                                   "odin", "build", "odin/cmd/noko", *thread_flags, "-vet",
                                   "-vet-packages:main,definitionapi,definitionedit", *flags, f"-out:{binary}"])
        run(f"build-consumer-{mode}", ["odin", "build", "tests/definition_edits/consumer", "-vet", *flags,
                                       f"-out:{consumer}-{mode}"])
        with ExitStack() as stack:
            scenario(str(binary), f"{consumer}-{mode}", stack)
        print(f"process scenario {mode}: ok", flush=True)
    probe = RUN / "noko-durability"
    run("build-probe", ["odin", "build", "odin/cmd/noko", *check_modes.plain(), "-define:NOKO_CATALOG_DURABILITY_PROBE=true",
                        f"-out:{probe}"])
    with ExitStack() as stack:
        interrupted(str(probe), str(RUN / f"noko-{check_modes.last('debug')}"), f"{consumer}-{check_modes.last('debug')}", stack)
    print("interrupted publication: ok", flush=True)


def main():
    os.chdir(ROOT)
    (RUN / "controls").mkdir()
    check_writers()
    check_listener()
    check_probe_isolation()
    check_launches()
    workflow_fixture.check_calls(lambda stack, checkout: Fixture("noko", None, stack, checkout), run,
                                 RUN / "controls" / "calls", require)
    boundaries()
    lean()
    unit()
    model()
    processes()
    print(f"definition edits gate ok, logs in {RUN}")


if __name__ == "__main__":
    main()
