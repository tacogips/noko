#!/usr/bin/env python3
"""HTTP model turns over the provider transport (docs/migration/noko-http-models.md).

usage: check.py model|mutants|e2e WORK_DIR

model    the launch gate witnesses of Gate.qnt, its four defect switches, and the
         replay of the witnesses through the production gate_try and gate_release
mutants  one exact edit per control; the named evidence must fail on the edit and
         pass without it
e2e      the real noko against a TLS server on 127.0.0.1. In a private copy of the
         sources only name lookup, connect target, peer lookup and the trust
         anchor are replaced. Every other step stays production code.

Nothing contacts a provider or the public network, and every key is synthetic.
A binary without the loopback replacement is only given commands that end before
a dial.
"""

from __future__ import annotations

import base64
import concurrent.futures
import importlib.util
import json
import os
import re
import select
import shutil
import signal
import socket
import ssl
import subprocess
import sys
import threading
import time
from pathlib import Path

sys.dont_write_bytecode = True

ROOT = Path(__file__).resolve().parents[2]
SUITE = ROOT / "tests" / "http_models"
LOOPBACK = ROOT / "tests" / "provider_transport" / "loopback_tls"
sys.path.insert(0, str(ROOT / "scripts"))
sys.path.insert(0, str(LOOPBACK))
sys.path.append(str(ROOT / "tests"))
import check_modes  # noqa: E402
import job_record  # noqa: E402
from pki import Pki  # noqa: E402

RAVEN = ROOT / ".raven" / "raven"
SEED = 12345
WORKERS = 2
BUILD_TIMEOUT = 3600
STEP_TIMEOUT = 1800
CASE_TIMEOUT = 1800
CLOSE_SECONDS = 10  # every thread of one server, together
REAP_SECONDS = 60  # a killed noko
WITNESSES = ("both_run", "stop_wait_run", "stop_free_run", "dial_fail_run", "retained_run", "late_release_run",
             "unreserve_miss_run")
DEFECTS = ("NO_GATE", "RELEASE_UNCHECKED", "KEEP_ON_LEAVE", "EARLY_LEAVE", "TRY_AFTER_STOP")
BAD_MEMORY = "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"
ONE_THREAD = "-define:ODIN_TEST_THREADS=1"
NOKO_VET = "-vet-packages:main,flowrun,flowgraph,aicli,pdfcli,flowapi"
MARKER = b"NOKO_HM_PORT"
KEY = "sk-e2e-Key-0123456789abcdef"
MODEL = "m-1"
PROMPT = 'quote " back\\slash é ☃ prompt'

# provider -> (authority, base path, request target, authentication header)
PROVIDERS = {
    "openai": ("api.openai.com", "/v1", "/v1/responses", "authorization"),
    "anthropic": ("api.anthropic.com", "/v1", "/v1/messages", "x-api-key"),
    "gemini": ("generativelanguage.googleapis.com", "/v1beta",
               "/v1beta/models/" + MODEL + ":streamGenerateContent?alt=sse", "x-goog-api-key"),
    "openrouter": ("openrouter.ai", "/api/v1", "/api/v1/chat/completions", "authorization"),
    "cursor-api": ("api.cursor.com", "/v0", "/v0/agents", "authorization"),
}

FAILURES: list[str] = []
_LOCK = threading.Lock()
# The jobs and commands of this invocation, set by main.
RECORD: job_record.Record


def fail(message):
    with _LOCK:
        FAILURES.append(message)
        print("FAIL:", message, file=sys.stderr, flush=True)


def expect(cond, message):
    if not cond:
        fail(message)
    return bool(cond)


def load(path, name):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def run(argv, *, cwd=ROOT, timeout=STEP_TIMEOUT, log=None, tests=()):
    with RECORD.command(argv, tests) as entry:
        done = subprocess.run([str(a) for a in argv], cwd=cwd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, timeout=timeout, check=False)
        entry["exit"] = done.returncode
    text = done.stdout.decode("utf-8", "replace")
    if log is not None:
        Path(log).write_text(text)
    return done.returncode, text


def must(argv, *, cwd=ROOT, timeout=STEP_TIMEOUT, log=None):
    code, text = run(argv, cwd=cwd, timeout=timeout, log=log)
    if code != 0:
        raise SystemExit(f"step failed (exit {code}): {' '.join(map(str, argv))}\n{text[-4000:]}")
    return text


def fresh(path):
    shutil.rmtree(path, ignore_errors=True)
    path.mkdir(parents=True)
    return path


# ---- source trees ------------------------------------------------------------

def private_tree(dest):
    """A copy of odin/ with links to every other top level entry. Single packages
    are never linked, because an import through a link could resolve back."""
    dest.mkdir(parents=True)
    shutil.copytree(ROOT / "odin", dest / "odin", symlinks=True)
    for entry in ROOT.iterdir():
        if entry.name not in ("odin", ".git"):
            (dest / entry.name).symlink_to(entry)
    return dest


def edit(path, old, new):
    """One exact-once edit."""
    text = path.read_text()
    if text.count(old) != 1:
        raise SystemExit(f"anchor is not a single match in {path.name}: {old!r} ({text.count(old)})")
    path.write_text(text.replace(old, new))


def patch_loopback(tree):
    """S1 to S4 and S6 of the loopback TLS check, plus the model harness."""
    loop = load(LOOPBACK / "check.py", "noko_loopback_tls_check")
    pkg = tree / "odin" / "providertransport"
    resolve = pkg / "resolve_darwin.odin"
    text = resolve.read_text()
    start, end = loop.span_of_s1(text)
    resolve.write_text(text[:start] + loop.S1_NEW + text[end:])
    for _ident, file_name, old, new in loop.LINE_SUBS:
        edit(pkg / file_name, old, new)
    for path in pkg.glob("*_test.odin"):
        path.unlink()
    shutil.copyfile(SUITE / "harness_models.odin.in", pkg / "harness_models.odin")
    shutil.copyfile(LOOPBACK / "templates" / "harness_anchor.odin", pkg / "harness_anchor.odin")


def build_noko(tree, out):
    argv = ["odin", "build", "odin/cmd/noko", "-vet", NOKO_VET, *check_modes.plain(), f"-out:{out}"]
    must(argv, cwd=tree, timeout=BUILD_TIMEOUT, log=str(out) + ".build.log")
    return out


def staged_noko(work, mutate=None):
    """The patched noko. It must carry the harness marker, or nothing may run it."""
    tree = private_tree(work / "tree")
    patch_loopback(tree)
    if mutate:
        mutate(tree)
    binary = build_noko(tree, work / "noko-loopback")
    if MARKER not in binary.read_bytes():
        raise SystemExit("the staged binary lacks the loopback marker, so it could reach the network")
    return binary


# ---- model ---------------------------------------------------------------------

def witness_traces(model, traces):
    traces.mkdir(parents=True, exist_ok=True)
    must(["quint", "test", model, "--backend", "rust", "--match", "_run$", f"--seed={SEED}",
          "--out-itf", str(traces / "{test}.itf.json")])
    for name in WITNESSES:
        if not (traces / f"{name}.itf.json").is_file():
            raise SystemExit(f"quint wrote no witness {name}")
    return traces


def test_binary(tree, package, out, *defines):
    argv = ["odin", "build", f"odin/{package}", "-build-mode:test", "-vet", *check_modes.plain(), ONE_THREAD, BAD_MEMORY,
            *defines, f"-out:{out}"]
    must(argv, cwd=tree, timeout=BUILD_TIMEOUT, log=str(out) + ".build.log")
    return out


def run_tests(binary, names):
    code, text = run([binary, "-tests:" + ",".join(names)], cwd=binary.parent, tests=names)
    ran = re.search(r"Finished (\d+) tests?", text)
    return code, text, int(ran.group(1)) if ran else 0


def model(work):
    fresh(work)
    spec = SUITE / "Gate.qnt"
    must([RAVEN, "quint", "simulate", spec, "safe", "2000", "12", str(SEED)])
    traces = witness_traces(spec, work / "traces")
    text = spec.read_text()
    for defect in DEFECTS:
        line = f"pure val {defect} = false"
        expect(text.count(line) == 1, f"switch {defect} is not declared exactly once")
        copy = fresh(work / defect) / spec.name
        copy.write_text(text.replace(line, f"pure val {defect} = true"))
        with RECORD.job(defect, "edited"):
            code, out = run([RAVEN, "quint", "simulate", copy, "safe", "2000", "12", str(SEED)])
        expect(code != 0 and "safe" in out, f"model defect {defect} did not break the invariant (exit {code})")
    binary = test_binary(ROOT, "publicturns", work / "replay", f"-define:GATE_TRACE_DIR={traces}")
    code, out, ran = run_tests(binary, ["publicturns.gate_witnesses_replay_through_production"])
    expect(code == 0 and ran == 1, f"witness replay failed (exit {code}, {ran} tests):\n{out[-2000:]}")


# ---- mutation controls ----------------------------------------------------------

# name -> (package, file, old, new, tests that must fail)
MUTANTS = {
    "drop-unclean": (
        "httpturns", "public.odin",
        "if fail.err == .None && !end.clean {", "if false && fail.err == .None && !end.clean {",
        ["httpturns.an_unclean_end_turns_a_complete_response_into_a_failure"]),
    "no-gate": (
        "publicturns", "gate.odin",
        "_, won := sync.atomic_compare_exchange_strong(&g.holder, 0, id)\n\treturn won",
        "_, won := sync.atomic_compare_exchange_strong(&g.holder, 0, id)\n\treturn won || true",
        ["publicturns.two_turns_never_share_the_trust_slot", "publicturns.gate_witnesses_replay_through_production"]),
    "early-leave": (
        "publicturns", "publicturns.odin",
        "if err == .None {\n\t\tturn_leave(t)", "if err == .None || err != .None {\n\t\tturn_leave(t)",
        ["publicturns.a_failed_dial_keeps_the_gate_until_release_and_supervise"]),
    "no-unreserve": (
        "publicturns", "publicturns.odin",
        "if reserved == .Ok && !turn.dialed {", "if false && reserved == .Ok && !turn.dialed {",
        ["publicturns.a_reservation_never_dialed_is_dropped_before_inspect"]),
    "free-foreign": (
        "publicturns", "gate.odin",
        "_, won := sync.atomic_compare_exchange_strong(&g.holder, id, 0)\n\treturn won",
        "sync.atomic_store(&g.holder, 0)\n\treturn true",
        ["publicturns.only_the_holder_releases_the_gate", "publicturns.gate_witnesses_replay_through_production"]),
    "any-run": (
        "workflowhttp", "broker.odin",
        "|| id.run != RUN_ID ", "",
        ["workflowhttp.the_broker_attests_only_this_run"]),
}


def defines_of(package, traces):
    return (f"-define:GATE_TRACE_DIR={traces}",) if package == "publicturns" else ()


def baselines(work, tree, traces, pool, build=test_binary, execute=run_tests, label="clean"):
    """Builds each unedited package once and runs every test that a control of it
    names. Returns the packages that passed and what was wrong with the others.
    A build that fails raises: it is never a detection."""
    wanted = {}
    for package, _, _, _, tests in MUTANTS.values():
        names = wanted.setdefault(package, [])
        names += [test for test in tests if test not in names]

    def one(package):
        with RECORD.job(package, label, wanted[package]):
            binary = build(tree, package, work / f"clean-{package}", *defines_of(package, traces))
            code, out, ran = execute(binary, wanted[package])
        if code == 0 and ran == len(wanted[package]):
            return package, None
        return package, (f"{package}: the unedited copy must pass {len(wanted[package])} tests "
                         f"(exit {code}, {ran} ran)\n{out[-2000:]}")

    results = list(pool.map(one, wanted))
    return {p for p, wrong in results if wrong is None}, [wrong for _, wrong in results if wrong is not None]


def baselines_are_shared(work, traces, pool):
    """Stand-in builds and runs: one build per package, every name selected, and
    a missing test, a failed run and a failed build are each refused."""
    built = []

    def build(tree, package, out, *defines):
        built.append((package, defines))
        return package

    selected = {}

    def execute(binary, names):
        selected[binary] = list(names)
        return 0, "", len(names)

    passed, wrong = baselines(work, None, traces, pool, build, execute, label="double")
    packages = sorted({row[0] for row in MUTANTS.values()})
    expect(sorted(p for p, _ in built) == packages and passed == set(packages) and not wrong,
           f"baselines: built {built}, passed {passed}")
    expect(all(dict(built).get(p) == defines_of(p, traces) for p in packages), "baselines: wrong defines")
    for package, _, _, _, tests in MUTANTS.values():
        expect(set(tests) <= set(selected.get(package, [])), f"baselines: {package} did not select {tests}")
    for code, short in ((0, 1), (1, 0)):
        passed, wrong = baselines(work, None, traces, pool, build,
                                  lambda binary, names, c=code, s=short: (c, "", len(names) - s), label="double")
        expect(not passed and len(wrong) == len(packages), f"baselines: exit {code}, {short} missing was accepted")

    def broken(tree, package, out, *defines):
        raise SystemExit("stand-in build failure")

    try:
        baselines(work, None, traces, pool, broken, execute, label="double")
    except SystemExit:
        return
    expect(False, "baselines: a failed build was accepted")


def mutant(work, name, traces):
    package, file, old, new, tests = MUTANTS[name]
    with RECORD.job(name, "edited", tests):
        kill(work, name, package, file, old, new, tests, traces)


def kill(work, name, package, file, old, new, tests, traces):
    base = fresh(work / name)
    tree = private_tree(base / "tree")
    defines = defines_of(package, traces)
    edit(tree / "odin" / package / file, old, new)
    # A mutant that does not compile is a failure of the control, not a kill.
    edited = test_binary(tree, package, base / "edited", *defines)
    # Each named test must fail by itself, so that one cannot stand in for another.
    # A timeout raises, and a test whose setup failed proves nothing.
    for test in tests:
        code, out, ran = run_tests(edited, [test])
        expect(code != 0 and ran == 1, f"{name}: survived {test} (exit {code}, {ran} tests)\n{out[-2000:]}")
        expect("setup:" not in out, f"{name}: {test} failed in its setup\n{out[-2000:]}")


def no_enter(work):
    """Without publicturns.enter in main the success case is a policy block."""
    with RECORD.job("no-enter", "edited"):
        no_enter_case(work)


def no_enter_case(work):
    base = fresh(work / "no-enter")

    def mutate(tree):
        edit(tree / "odin" / "cmd" / "noko" / "main.odin",
             "if handled, code := publicturns.enter(); handled { os.exit(code) }\n", "_ = publicturns.enter\n")

    binary = staged_noko(base, mutate)
    env = Env(base / "env")
    with env.server("openai", answering("openai", "ANSWER")) as server:
        done = env.ai_run(binary, "openai", server)
    expect(done.returncode == 3 and server.connections == 0, f"no-enter: exit {done.returncode}, {server.connections} connections")


def mutants(work):
    fresh(work)
    job_record.self_test(work)
    traces = witness_traces(SUITE / "Gate.qnt", work / "traces")
    with concurrent.futures.ThreadPoolExecutor(WORKERS) as pool:
        baselines_are_shared(work, traces, pool)
        tree = private_tree(fresh(work / "clean") / "tree")
        passed, wrong = baselines(work / "clean", tree, traces, pool)
        for message in wrong:
            fail(message)
        jobs = [pool.submit(mutant, work, name, traces) for name, row in MUTANTS.items() if row[0] in passed]
        jobs.append(pool.submit(no_enter, work))
        for job in concurrent.futures.as_completed(jobs):
            job.result()


# ---- TLS server and process runner -----------------------------------------------

class Server:
    """TLS on 127.0.0.1 with one certificate. `script(server, conn, request)`
    answers each request. `first_delay` holds the first handshake back.

    The server owns its accept thread, one worker per connection and every
    socket. `close` stops admission, interrupts them and joins all of them under
    one deadline, and reports what survived. `at(stage)` and `thread` are for the
    controls of exactly that."""

    def __init__(self, leaf, script, first_delay=0.0, *, at=lambda stage: None, thread=threading.Thread, report=fail):
        cert, key = leaf
        self.context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        self.context.load_cert_chain(cert, key)
        self.context.set_alpn_protocols(["http/1.1"])
        self.script, self.first_delay = script, first_delay
        self.at, self.thread, self.report = at, thread, report
        self.connections = 0
        self.requests = []
        self.lock = threading.Lock()
        self.stopping = threading.Event()
        self.sockets = set()  # open ones, each in the form that now owns its descriptor
        self.threads = []
        self.listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            self.listener.bind(("127.0.0.1", 0))
            self.listener.listen(16)
            self.listener.settimeout(0.05)  # the acceptor sees a stop within this
            self.port = self.listener.getsockname()[1]
            self.acceptor = thread(target=self.accept, daemon=True)
            self.acceptor.start()
        except BaseException:
            self.listener.close()
            raise

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()

    def accept(self):
        while not self.stopping.is_set():
            try:
                raw, _ = self.listener.accept()
            except TimeoutError:
                continue
            except OSError:
                return
            self.at("accepted")
            with self.lock:
                if self.stopping.is_set():  # it raced the stop: never served
                    raw.close()
                    return
                self.connections += 1
                self.sockets.add(raw)
                try:
                    worker = self.thread(target=self.serve, args=(raw, self.connections), daemon=True)
                    worker.start()
                except RuntimeError:
                    self.sockets.discard(raw)
                    raw.close()
                    self.report("server: a connection worker did not start")
                    continue
                self.threads.append(worker)

    def serve(self, raw, number):
        current = raw
        try:
            raw.settimeout(60)
            if number == 1 and self.first_delay:
                self.stopping.wait(self.first_delay)
            with self.lock:
                if self.stopping.is_set():
                    return
                # Wrapping moves the descriptor, so the tracked socket moves with it.
                current = self.context.wrap_socket(raw, server_side=True, do_handshake_on_connect=False)
                self.sockets.discard(raw)
                self.sockets.add(current)
            self.at("handshake")
            current.do_handshake()
            self.at("head")
            request = self.read_request(current)
            if request is None:
                return
            with self.lock:
                self.requests.append(request)
                index = len(self.requests)
            self.script(self, current, request, index)
        except (OSError, ssl.SSLError):
            pass
        finally:
            with self.lock:  # untracked first, so close never touches a closed descriptor
                self.sockets.discard(current)
            current.close()

    @staticmethod
    def read_request(conn):
        data = b""
        while b"\r\n\r\n" not in data:
            part = conn.recv(65536)
            if not part:
                return None
            data += part
        head, body = data.split(b"\r\n\r\n", 1)
        lines = head.decode("latin-1").split("\r\n")
        headers = {}
        for line in lines[1:]:
            name, _, value = line.partition(":")
            headers[name.strip().lower()] = value.strip()
        length = int(headers.get("content-length", "0"))
        while len(body) < length:
            part = conn.recv(65536)
            if not part:
                return None
            body += part
        method, target, _ = lines[0].split(" ", 2)
        return {"method": method, "target": target, "headers": headers, "body": body}

    def close(self):
        deadline = time.monotonic() + CLOSE_SECONDS

        def left():
            return max(0.0, deadline - time.monotonic())

        self.stopping.set()
        self.acceptor.join(left())
        self.listener.close()
        with self.lock:
            workers = list(self.threads)
            for sock in self.sockets:
                try:
                    # The plain call: SSLSocket.shutdown would drop the TLS object
                    # under a worker that is about to use it.
                    socket.socket.shutdown(sock, socket.SHUT_RDWR)
                except OSError:
                    pass
        for worker in workers:
            worker.join(left())
        alive = [t.name for t in (self.acceptor, *workers) if t.is_alive()]
        with self.lock:
            open_sockets = len(self.sockets)
        if alive or open_sockets:
            self.report(f"server: close left threads {alive} and {open_sockets} sockets")


HTTP_TURNS = load(ROOT / "tests" / "http_turns" / "check.py", "noko_http_turns_check")


def response(status, body, extra=()):
    head = [f"HTTP/1.1 {status} X", f"Content-Length: {len(body)}", "Connection: close", "Content-Type: text/event-stream", *extra]
    return ("\r\n".join(head) + "\r\n\r\n").encode() + body


def unused_script(server, conn, request, index):
    fail("server control: a request was answered")


class RefusedThread(threading.Thread):
    def start(self):
        raise RuntimeError("no thread")


def closed_cleanly(server, reports, name):
    start = time.monotonic()
    server.close()
    expect(time.monotonic() - start < CLOSE_SECONDS, f"server control {name}: close ran into its deadline")
    alive = [t for t in (server.acceptor, *server.threads) if t.is_alive()]
    expect(not alive and not server.sockets and not reports, f"server control {name}: {alive} {server.sockets} {reports}")


def stalled_control(leaf, client, stage, made, connect=socket.create_connection, after_accept=lambda: None):
    """The server stops while its peer stalls at `stage`. The peer stays open, so
    only the server can end the stall. `made` receives (server, reports)."""
    name = f"stalled {stage}"
    reached, reports = threading.Event(), []
    # Every way out closes the peer first and then the server, whose second close
    # after a successful check is harmless.
    with Server(leaf, unused_script, at=lambda seen: seen == stage and reached.set(), report=reports.append) as server:
        made.append((server, reports))
        peer = connect(("127.0.0.1", server.port), 30)
        try:
            if stage == "head":
                peer = client.wrap_socket(peer)  # takes the descriptor over, also when it raises
                peer.sendall(b"POST / HTTP/1.1\r\n")  # and never the rest of the head
            expect(reached.wait(60), f"server control {name}: never reached")
            after_accept()
            closed_cleanly(server, reports, name)
        finally:
            peer.close()


def race_control(leaf, made, closers, connect=socket.create_connection, after_accept=lambda: None,
                 closer_thread=threading.Thread):
    """An arrival that meets the stop. The acceptor waits at a barrier, which is
    released before anything joins it, and the server has one closer at a time."""
    accepted, release, reports = threading.Event(), threading.Event(), []

    def hold(stage):
        if stage == "accepted":
            accepted.set()
            release.wait(60)

    server = Server(leaf, unused_script, at=hold, report=reports.append)
    made.append((server, reports))
    started = None
    try:
        with connect(("127.0.0.1", server.port), 30) as peer:
            expect(accepted.wait(60), "server control accept race: never accepted")
            after_accept()
            closer = closer_thread(target=server.close)
            closer.start()
            started = closer
            closers.append(closer)
            expect(server.stopping.wait(60), "server control accept race: close did not start")
            release.set()
            closer.join(CLOSE_SECONDS + 10)
            peer.settimeout(30)
            expect(not closer.is_alive() and peer.recv(1) == b"", "server control accept race: the arrival stayed open")
    finally:
        release.set()
        if started is None:
            server.close()
        else:
            started.join(CLOSE_SECONDS + 10)
    expect(not server.acceptor.is_alive() and not server.threads and not server.sockets and server.connections == 0 and not reports,
           f"server control accept race: {server.connections} served, {reports}")


def server_controls(env):
    """The server's own lifetime: each way a case can end while it is busy."""
    pki = env.pki(PROVIDERS["openai"][0])
    leaf = pki.leaves["good"]
    client = ssl.create_default_context(cafile=str(pki.ca_pem))
    client.check_hostname = False

    for stage in ("handshake", "head"):
        stalled_control(leaf, client, stage, [])
    race_control(leaf, [], [])

    built = []

    def no_acceptor(**kwargs):
        built.append(kwargs["target"].__self__)
        return RefusedThread(**kwargs)

    try:
        with Server(leaf, unused_script, thread=no_acceptor):
            fail("server control: a refused accept thread was not raised")
    except RuntimeError:
        expect(built[0].listener.fileno() == -1, "server control: a refused accept thread left the listener open")

    refused, reports = threading.Event(), []

    def no_worker(**kwargs):
        return RefusedThread(**kwargs) if kwargs["target"].__name__ == "serve" else threading.Thread(**kwargs)

    with Server(leaf, unused_script, thread=no_worker, report=lambda text: (reports.append(text), refused.set())) as server:
        with socket.create_connection(("127.0.0.1", server.port), 30) as peer:
            expect(refused.wait(60), "server control: a refused worker was not reported")
            peer.settimeout(30)
            expect(peer.recv(1) == b"" and not server.sockets, "server control: a refused worker left its socket open")
    expect(len(reports) == 1 and not server.threads and not server.acceptor.is_alive(), f"server control: refused worker {reports}")

    failed_setup_controls(leaf, client)


def failed_setup_controls(leaf, client):
    """A control whose own setup fails still tears its server down."""
    def no_connect(*_):
        raise ConnectionError("injected before the connection")

    def broken():
        raise ConnectionError("injected after the accept")

    before, after = "injected before the connection", "injected after the accept"
    rows = []
    for stage in ("handshake", "head"):
        rows.append((f"{stage}, no connection", before,
                     lambda made, closers, stage=stage: stalled_control(leaf, client, stage, made, connect=no_connect)))
        rows.append((f"{stage}, after the accept", after,
                     lambda made, closers, stage=stage: stalled_control(leaf, client, stage, made, after_accept=broken)))
    rows.append(("race, no connection", before,
                 lambda made, closers: race_control(leaf, made, closers, connect=no_connect)))
    rows.append(("race, after the accept", after,
                 lambda made, closers: race_control(leaf, made, closers, after_accept=broken)))
    rows.append(("race, no closer thread", "no thread",
                 lambda made, closers: race_control(leaf, made, closers, closer_thread=RefusedThread)))
    for name, said, drive in rows:
        made, closers = [], []
        try:
            drive(made, closers)
            fail(f"server control {name}: the injected failure was lost")
        except (ConnectionError, RuntimeError) as exc:
            expect(str(exc) == said, f"server control {name}: raised {exc}")
        server, reports = made[0]
        alive = [t for t in (server.acceptor, *server.threads, *closers) if t.is_alive()]
        expect(server.listener.fileno() == -1 and not server.sockets and not alive and not reports,
               f"server control {name}: {server.listener.fileno()} {server.sockets} {alive} {reports}")


def answering(provider, *texts):
    """The n-th request gets the n-th answer, the last one repeats."""
    def script(server, conn, request, index):
        text = texts[min(index, len(texts)) - 1]
        conn.sendall(response(200, HTTP_TURNS.stream(provider, text)))
    return script


def partial_body(conn):
    """A chunked stream head and one delta, without the end."""
    frame = HTTP_TURNS.sse(("response.output_text.delta", {"type": "response.output_text.delta", "delta": "PART"}))
    conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\n\r\n"
                 + b"%x\r\n" % len(frame) + frame + b"\r\n")


def wait_for_close(conn):
    try:
        while conn.recv(4096):
            pass
    except (OSError, ssl.SSLError):
        pass


class KeyShown(Exception):
    pass


def settle(proc, trouble, report):
    """Kills a live child, waits for it within a bound and closes its streams.
    Returns the confirmed exit status, None and a report without one."""
    try:
        if proc.poll() is None:
            try:
                proc.kill()
            except OSError as exc:
                trouble.append(exc)
            proc.wait(timeout=REAP_SECONDS)
    except (subprocess.TimeoutExpired, OSError):
        pass  # the missing status says so
    for stream in (proc.stdin, proc.stdout, proc.stderr):
        try:
            if stream is not None:
                stream.close()
        except BrokenPipeError:
            pass
        except OSError as exc:
            trouble.append(exc)
    if proc.returncode is None:
        report("a noko process has no confirmed exit")
    return proc.returncode


class DoubleStream:
    closed = 0

    def close(self):
        self.closed += 1


class DoubleChild:
    """A child that only records. `stalled` never ends, so every wait times out."""

    def __init__(self, code=0, out=b"", err=b"", stalled=False):
        self.code, self.out, self.err, self.stalled = code, out, err, stalled
        self.returncode, self.calls = None, []
        self.stdin, self.stdout, self.stderr = DoubleStream(), DoubleStream(), DoubleStream()

    def communicate(self, stdin=None, timeout=None):
        self.calls.append(("communicate", timeout))
        if self.stalled:
            raise subprocess.TimeoutExpired("noko", timeout)
        self.returncode = self.code
        return self.out, self.err

    def poll(self):
        return self.returncode

    def kill(self):
        self.calls.append(("kill", None))

    def wait(self, timeout=None):
        self.calls.append(("wait", timeout))
        raise subprocess.TimeoutExpired("noko", timeout)


def process_controls(env):
    """Env.process over doubles: what it owns is closed once on every path, its
    waits are bounded and a key on a stream is refused without being shown."""
    def drive(child, key=KEY, write=os.write, spawn=None, failing_close=False):
        made, closed, reports = [], [], []

        def pipe():
            made.extend(os.pipe())
            return made[-2], made[-1]

        def close(fd):
            closed.append(fd)
            os.close(fd)
            if failing_close and len(closed) == 1:
                raise OSError("injected close")

        raised = None
        try:
            env.process("/nonexistent/noko", ["ai", "run"], key=key, pipe=pipe, write=write, close=close,
                        spawn=spawn or (lambda argv, **_: child), report=reports.append)
        except (OSError, subprocess.TimeoutExpired, KeyShown) as exc:
            raised = exc
        expect(len(made) == 2 and sorted(closed) == sorted(made), f"process control: made {made}, closed {closed}")
        if child is not None and child.calls:
            expect(all(timeout is not None for what, timeout in child.calls if what != "kill"),
                   f"process control: an unbounded wait {child.calls}")
            expect(child.stdin.closed and child.stdout.closed and child.stderr.closed, "process control: an open stream")
        return raised, reports

    def refused(*_, **__):
        raise FileNotFoundError("injected spawn")

    def broken_write(*_):
        raise OSError("injected write")

    for name, kwargs, want in [("short write", dict(write=lambda fd, data: len(data) - 1), "whole"),
                               ("failed write", dict(write=broken_write), "injected write"),
                               ("refused spawn", dict(spawn=refused), "injected spawn"),
                               ("failed close", dict(failing_close=True), "injected close")]:
        raised, reports = drive(DoubleChild(), **kwargs)
        expect(raised is not None and want in str(raised) and not reports, f"process control {name}: {raised!r} {reports}")
    raised, reports = drive(DoubleChild(stalled=True))
    expect(isinstance(raised, subprocess.TimeoutExpired) and len(reports) == 1,
           f"process control stalled reap: {raised!r} {reports}")
    raised, reports = drive(DoubleChild(), key="")
    expect(raised is None and not reports, f"process control empty key: {raised!r}")
    for supplied in (KEY, "sk-part"):
        for secret in (KEY, supplied):
            raw = secret.encode()
            for form in (raw, base64.b64encode(raw), base64.b64encode(raw + b":")):
                for streams in (dict(out=b"a " + form), dict(err=b"a " + form)):
                    raised, _ = drive(DoubleChild(code=130, **streams), key=supplied)
                    expect(isinstance(raised, KeyShown) and form.decode() not in str(raised),
                           "process control: a key on a stream was not refused safely")
                for cut in (1, len(form) // 2, len(form) - 1):
                    raised, _ = drive(DoubleChild(code=130, out=b"a " + form[:cut], err=form[cut:] + b" z"),
                                      key=supplied)
                    expect(isinstance(raised, KeyShown) and form.decode() not in str(raised),
                           f"process control: a key split at {cut} was not refused safely")
    for code, left, passes in ((2, KEY.encode(), True), (0, KEY.encode(), False), (2, b"x" * len(KEY), False)):
        done = subprocess.CompletedProcess([], code, b"", b"")
        done.left, failures = left, []
        expect_unread_key(done, "unread control", lambda ok, message: ok or failures.append(message))
        expect(len(failures) == (0 if passes else 1)
               and all(f"exit {code}, {len(left)} unread bytes" in m and KEY not in m for m in failures),
               f"process control: the unread key report, exit {code}")


class Env:
    """One private directory: HOME, TMPDIR, the case certificates and the anchor."""

    _pkis: dict = {}
    _pki_lock = threading.Lock()

    def __init__(self, root):
        self.root = fresh(Path(root).resolve())
        for name in ("home", "tmp"):
            (self.root / name).mkdir(mode=0o700)

    def pki(self, authority):
        with self._pki_lock:
            if authority not in self._pkis:
                parent = self.root / ("pki-" + authority)
                parent.mkdir(mode=0o700)
                self._pkis[authority] = Pki.generate(parent, domain=authority)
            return self._pkis[authority]

    def server(self, provider, script, leaf="good", first_delay=0.0):
        """A server for the provider, and the anchor file the trust helper reads."""
        pki = self.pki(PROVIDERS[provider][0])
        (self.root / "anchor.der").write_bytes(ssl.PEM_cert_to_DER_cert(pki.ca_pem.read_text()))
        return Server(pki.leaves[leaf], script, first_delay)

    def environment(self, port):
        env = {"HOME": str(self.root / "home"), "TMPDIR": str(self.root / "tmp"), "PATH": "/usr/bin:/bin"}
        if port is not None:
            env["NOKO_HM_PORT"] = str(port)
        return env

    def process(self, binary, args, *, key=KEY, port=None, stdin=b"", revoke=None, on_start=None, hold_key=False,
                on_held=None, spawn=subprocess.Popen, pipe=os.pipe, write=os.write, close=os.close, report=fail):
        """Runs noko once. The key goes into a private pipe, `{fd}` and `{revoke}`
        in args name the descriptors. Returns a CompletedProcess with `.left`, the
        bytes nobody read from the key pipe. `hold_key` keeps the key writer open
        until noko ended, and `on_held(proc, key_reader)` then acts on it. The
        revoke descriptors stay the caller's. The last five arguments are replaced
        by the controls."""
        ends, trouble = [], []  # pipe ends still to close, failures of cleanup

        def drop(fd):
            ends.remove(fd)  # detached first: a failed close is not repeated
            try:
                close(fd)
            except OSError as exc:
                trouble.append(exc)

        proc = None
        try:
            rd, wr = pipe()
            ends += [rd, wr]
            data = key.encode()
            if write(wr, data) != len(data):
                raise OSError("the key was not written whole")
            if not hold_key:
                drop(wr)
            keep = [rd]
            revoke_fds = revoke or ()
            if revoke_fds:
                keep.append(revoke_fds[0])
            argv = [str(binary)] + [a.replace("{fd}", str(rd)).replace("{revoke}", str(revoke_fds[0]) if revoke_fds else "") for a in args]
            with RECORD.command(argv) as entry:
                try:
                    proc = spawn(argv, cwd=self.root, env=self.environment(port), stdin=subprocess.PIPE,
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE, pass_fds=keep)
                    if on_start:
                        on_start(proc)
                    if on_held:
                        on_held(proc, rd)
                    out, err = proc.communicate(stdin, timeout=CASE_TIMEOUT)
                finally:
                    if proc is not None:
                        entry["exit"] = settle(proc, trouble, report)
            os.set_blocking(rd, False)
            try:
                left = os.read(rd, len(data) + 1) if data else b""
            except BlockingIOError:  # a held writer and nothing unread
                left = b""
        finally:
            for fd in list(ends):
                drop(fd)
        if trouble:  # only reached when nothing else failed
            raise trouble[0]
        done = subprocess.CompletedProcess(argv, proc.returncode, out, err)
        done.left = left
        self.no_key(args, done, key)  # before anything may show a stream
        self.no_leftovers(binary)
        return done

    @staticmethod
    def no_leftovers(binary):
        # Other cases run the same binary at once, so only orphans count: a child
        # whose noko parent is gone has parent 1.
        argv = ["/bin/ps", "-axo", "ppid=,command="]
        with RECORD.command(argv) as entry:
            done = subprocess.run(argv, stdout=subprocess.PIPE, timeout=60)
            entry["exit"] = done.returncode
        table = done.stdout.decode("utf-8", "replace")
        orphans = [line for line in table.splitlines() if str(binary) in line and line.split(None, 1)[0] == "1"]
        expect(not orphans, f"a child process was left behind: {orphans}")

    @staticmethod
    def no_key(args, done, supplied=""):
        """Raises, so that no later diagnostic shows a stream that holds a key."""
        patterns = set()
        for key in (KEY, supplied):
            if key:
                raw = key.encode()
                patterns |= {raw, base64.b64encode(raw), base64.b64encode(raw + b":")}
        # Each stream alone, and the bytes around the end of stdout and the start
        # of stderr, long enough for a key split between the two.
        overlap = max(map(len, patterns), default=0) - 1
        seam = done.stdout[-overlap:] + done.stderr[:overlap] if overlap > 0 else b""
        for stream in (done.stdout, done.stderr, seam):
            if any(pattern in stream for pattern in patterns):
                raise KeyShown(f"the key appears in the output of {args[:6]}")

    def ai_args(self, provider, extra=()):
        base = f"https://{PROVIDERS[provider][0]}{PROVIDERS[provider][1]}"
        return ["ai", "run", "--authorize-launch", "--http", provider, "--grant-provider", provider,
                "--model", MODEL, "--grant-model", MODEL, "--endpoint", base, "--grant-endpoint", base,
                "--credential-fd", "{fd}", *extra, "--prompt-stdin"]

    def ai_run(self, binary, provider, server, extra=(), prompt=PROMPT, **kw):
        return self.process(binary, self.ai_args(provider, extra), port=server.port, stdin=prompt.encode(), **kw)

    def workflow_args(self, plan, extra=()):
        base = "https://api.openai.com/v1"
        path = self.root / "flow.json"
        path.write_text(plan)
        return ["workflow", "run", "--authorize-launch", "--http", "openai", "--grant-provider", "openai",
                "--model", MODEL, "--grant-model", MODEL, "--endpoint", base, "--grant-endpoint", base,
                "--credential-fd", "{fd}", *extra, str(path)]

    def workflow(self, binary, server, plan, extra=(), **kw):
        return self.process(binary, self.workflow_args(plan, extra), port=server.port, **kw)


def chain_plan(agent_steps):
    """A literal step and then agent steps that all use the one agent node."""
    steps = [{"id": "s0", "nodeId": "lit"}] + [{"id": f"s{i}", "nodeId": "ag"} for i in range(1, agent_steps + 1)]
    moves = [{"fromStepId": f"s{i}", "target": {"kind": "local", "toStepId": f"s{i + 1}"}} for i in range(agent_steps)]
    return json.dumps({"format": "noko-local-v1", "id": "c", "entryStepId": "s0",
                       "nodes": [{"id": "lit", "kind": "literal", "text": "go"}, {"id": "ag", "kind": "agent"}],
                       "steps": steps, "transitions": moves})


FANOUT_PLAN = json.dumps({
    "format": "noko-local-v1", "id": "w", "entryStepId": "start",
    "nodes": [{"id": "seed", "kind": "literal", "text": "go"}, {"id": "ag", "kind": "agent"}, {"id": "cp", "kind": "pass"}],
    "steps": [{"id": "start", "nodeId": "seed"}, {"id": "each", "nodeId": "ag"}, {"id": "end", "nodeId": "cp"}],
    "transitions": [{"fromStepId": "start", "target": {"kind": "fanout", "targetStepId": "each", "joinStepId": "end",
                                                       "fanoutDecl": {"items": ["x", "y"], "concurrency": 2}}}],
})


def check_provider(binary, env, provider, usage):
    authority, _, target, header = PROVIDERS[provider]
    with env.server(provider, answering(provider, "ANSWER")) as server:
        done = env.ai_run(binary, provider, server, ["--usage"] if usage else [])
    tag = f"{provider} usage={usage}"
    err = done.stderr.decode("utf-8", "replace")
    expect(done.returncode == 0 and done.stdout == b"ANSWER\n", f"{tag}: exit {done.returncode} {done.stdout!r} {err[-600:]}")
    expect(server.connections == 1 and len(server.requests) == 1, f"{tag}: {server.connections} connections")
    expect("dials=1 " in err, f"{tag}: status line {err[-600:]}")
    if usage:
        counts = "input=? output=?" if provider == "cursor-api" else "input=3 output=2"
        expect(counts in err, f"{tag}: usage line {err[-600:]}")
    if not server.requests:
        return
    request = server.requests[0]
    headers = request["headers"]
    expect(request["method"] == "POST" and request["target"] == target, f"{tag}: {request['method']} {request['target']}")
    expect(headers.get("host") == authority, f"{tag}: host {headers.get('host')}")
    if provider == "cursor-api":
        value = "Basic " + base64.b64encode((KEY + ":").encode()).decode()
    else:
        value = f"Bearer {KEY}" if header == "authorization" else KEY
    expect(headers.get(header) == value, f"{tag}: authentication header")
    expect(PROMPT in HTTP_TURNS.strings_of(json.loads(request["body"])), f"{tag}: the prompt is not in the body")


def check_certificate(binary, env, leaf):
    with env.server("openai", answering("openai", "ANSWER"), leaf=leaf) as server:
        done = env.ai_run(binary, "openai", server)
    err = done.stderr.decode("utf-8", "replace")
    expect(done.returncode != 0 and done.stdout == b"", f"{leaf}: exit {done.returncode} {done.stdout!r}")
    expect(server.requests == [], f"{leaf}: a request was sent")
    expect("writes=0 " in err and "possible_write=false" in err, f"{leaf}: facts {err[-600:]}")


def check_status(binary, env, status):
    def script(server, conn, request, index):
        extra = ["Location: https://api.openai.com/v1/elsewhere"] if status == 302 else []
        conn.sendall(response(status, b"no", extra))

    with env.server("openai", script) as server:
        done = env.ai_run(binary, "openai", server)
    expect(done.returncode not in (0, 124) and done.stdout == b"", f"{status}: exit {done.returncode} {done.stdout!r}")
    expect(server.connections == 1 and len(server.requests) == 1, f"{status}: {server.connections} connections")


def check_cut(binary, env):
    def script(server, conn, request, index):
        partial_body(conn)
        conn.shutdown(socket.SHUT_RDWR)  # no close_notify and no last chunk

    with env.server("openai", script) as server:
        done = env.ai_run(binary, "openai", server)
    expect(done.returncode != 0 and done.stdout == b"", f"cut: exit {done.returncode} {done.stdout!r}")
    expect(b"unknown_outcome=true" in done.stderr, f"cut: {done.stderr[-600:]!r}")


def check_no_head(binary, env):
    def script(server, conn, request, index):
        wait_for_close(conn)

    with env.server("openai", script) as server:
        began = time.monotonic()
        done = env.ai_run(binary, "openai", server, ["--deadline-ms", "1500"])
        took = time.monotonic() - began
    expect(done.returncode == 124, f"no head: exit {done.returncode} {done.stderr[-600:]!r}")
    # The bound of the design is 5 s. The machine is loaded, so allow process start.
    expect(took < 30, f"no head: {took:.1f} s")


def check_revoke(binary, env):
    rd, wr = os.pipe()

    def script(server, conn, request, index):
        partial_body(conn)
        os.write(wr, b"x")
        wait_for_close(conn)

    try:
        with env.server("openai", script) as server:
            done = env.ai_run(binary, "openai", server, ["--revoke-fd", "{revoke}"], revoke=(rd,))
    finally:
        os.close(rd)
        os.close(wr)
    expect(done.returncode == 3 and done.stdout == b"", f"revoke: exit {done.returncode} {done.stdout!r} {done.stderr[-600:]!r}")
    expect(server.connections == 1, f"revoke: {server.connections} connections")


def check_chain(binary, env):
    with env.server("openai", answering("openai", "FIRST-ANSWER", "SECOND-ANSWER")) as server:
        done = env.workflow(binary, server, chain_plan(2))
    expect(done.returncode == 0 and done.stdout == b"SECOND-ANSWER\n", f"chain: exit {done.returncode} {done.stdout!r} {done.stderr[-600:]!r}")
    expect(len(server.requests) == 2, f"chain: {len(server.requests)} requests")
    if len(server.requests) == 2:
        texts = HTTP_TURNS.strings_of(json.loads(server.requests[1]["body"]))
        expect(any("FIRST-ANSWER" in t for t in texts), "chain: the second prompt lacks the first answer")


def check_fanout(binary, env):
    # The first handshake is slow, so the second turn asks while the first dials.
    with env.server("openai", answering("openai", "ANSWER"), first_delay=0.5) as server:
        done = env.workflow(binary, server, FANOUT_PLAN)
    expect(done.returncode == 0, f"fanout: exit {done.returncode} {done.stderr[-600:]!r}")
    expect(len(server.requests) == 2, f"fanout: {len(server.requests)} requests")


def check_attempt_limit(binary, env):
    with env.server("openai", answering("openai", "A")) as server:
        done = env.workflow(binary, server, chain_plan(65))
    expect(done.returncode != 0 and done.stdout == b"", f"limit: exit {done.returncode} {done.stdout!r}")
    expect(len(server.requests) == 64, f"limit: {len(server.requests)} requests")


def check_workflow_signal(binary, env):
    holder = []

    def script(server, conn, request, index):
        partial_body(conn)
        holder[0].send_signal(signal.SIGINT)
        wait_for_close(conn)

    with env.server("openai", script) as server:
        done = env.workflow(binary, server, chain_plan(1), on_start=holder.append)
    expect(done.returncode == 130 and done.stdout == b"", f"sigint: exit {done.returncode} {done.stdout!r} {done.stderr[-600:]!r}")


def check_workflow_revoke(binary, env):
    rd, wr = os.pipe()

    def script(server, conn, request, index):
        partial_body(conn)
        os.write(wr, b"x")
        wait_for_close(conn)

    try:
        with env.server("openai", script) as server:
            done = env.workflow(binary, server, chain_plan(1), ["--revoke-fd", "{revoke}"], revoke=(rd,))
    finally:
        os.close(rd)
        os.close(wr)
    expect(done.returncode != 0 and done.stdout == b"", f"workflow revoke: exit {done.returncode} {done.stdout!r}")
    expect(server.connections == 1, f"workflow revoke: {server.connections} connections")


def check_key_revoke(binary, env, by_eof):
    """The key writer stays open after a partial key, so only the revocation, by
    a byte or by the end of its pipe, can finish the read before the deadline."""
    rrd, rwr = os.pipe()
    writers = [rwr]

    def revoke(proc, key_reader):
        end = time.monotonic() + 60
        while proc.poll() is None and time.monotonic() < end and select.select([key_reader], [], [], 0)[0]:
            time.sleep(0.01)
        if by_eof:
            os.close(writers.pop())
        else:
            os.write(writers[0], b"x")

    try:
        with env.server("openai", answering("openai", "A")) as server:
            start = time.monotonic()
            done = env.workflow(binary, server, chain_plan(1), ["--revoke-fd", "{revoke}", "--deadline-ms", "240000"],
                                revoke=(rrd,), key="sk-part", hold_key=True, on_held=revoke)
            took = time.monotonic() - start
    finally:
        os.close(rrd)
        for fd in writers:
            os.close(fd)
    name = "key revoke by " + ("end" if by_eof else "byte")
    expect(done.returncode == 130 and done.stdout == b"", f"{name}: exit {done.returncode} {done.stderr[-600:]!r}")
    expect(server.connections == 0, f"{name}: {server.connections} connections")
    # Far inside the 240 s deadline, with room for process start on a loaded machine.
    expect(took < 120, f"{name}: {took:.1f} s")


def expect_unread_key(done, what, report=expect):
    """Refused before the key was read: exit 2, no output and the whole key still
    in its pipe. The report holds no byte of it."""
    report(done.returncode == 2 and done.stdout == b"" and done.left == KEY.encode(),
           f"{what}: exit {done.returncode}, {len(done.left)} unread bytes")


def check_ordinary(binary, env):
    """Commands that end before a dial, on the binary without any replacement."""
    base = "https://api.openai.com/v1"
    args = env.ai_args("openai")

    wrong = list(args)
    wrong[wrong.index("--grant-model") + 1] = "other"
    done = env.process(binary, wrong, stdin=b"x")
    expect_unread_key(done, "ordinary grant")

    unknown = args[:-1] + ["--nope", "--prompt-stdin"]
    done = env.process(binary, unknown, stdin=b"x")
    expect(done.returncode == 2 and done.left == KEY.encode(), f"ordinary unknown option: exit {done.returncode}")

    done = env.process(binary, args, key="", stdin=b"x")
    expect(done.returncode == 2 and done.stdout == b"", f"ordinary empty key: exit {done.returncode} {done.stderr[-600:]!r}")
    # The host dispatched the turn, so the status line is there, without a dial.
    expect(b"sends=0 dials=0 writes=0 " in done.stderr, f"ordinary empty key: {done.stderr[-600:]!r}")

    plan = chain_plan(1)
    done = env.process(binary, env.workflow_args(plan), key="")
    expect(done.returncode == 2 and done.stdout == b"", f"ordinary workflow empty key: exit {done.returncode} {done.stderr[-600:]!r}")
    workflow_wrong = env.workflow_args(plan)
    workflow_wrong[workflow_wrong.index("--grant-endpoint") + 1] = base + "/"
    done = env.process(binary, workflow_wrong)
    expect(done.returncode == 2 and done.left == KEY.encode(), f"ordinary workflow grant: exit {done.returncode}")

    # Started by hand there is no private socket, so the helper's own inventory
    # refuses (3). With any other argument the invocation is malformed (2).
    for extra, code in (([], 3), (["x"], 2)):
        done = env.process(binary, ["--noko-trust-helper-v1", *extra], key="")
        expect(done.returncode == code and done.stdout == b"", f"helper argument {extra}: exit {done.returncode}")


def e2e(work):
    fresh(work)
    ordinary = build_noko(ROOT, work / "noko-ordinary")
    expect(MARKER not in ordinary.read_bytes(), "an ordinary build carries the loopback marker")
    binary = staged_noko(work)
    with RECORD.job("server-controls"):
        server_controls(Env(work / "server-controls"))
    with RECORD.job("process-controls"):
        process_controls(Env(work / "process-controls"))

    cases = []
    for provider in PROVIDERS:
        cases.append((f"ai-{provider}", lambda env, p=provider: check_provider(binary, env, p, False)))
        cases.append((f"usage-{provider}", lambda env, p=provider: check_provider(binary, env, p, True)))
    for leaf in ("wrong_san", "expired", "unknown_ca"):
        cases.append((leaf, lambda env, name=leaf: check_certificate(binary, env, name)))
    for status in (302, 429):
        cases.append((f"status-{status}", lambda env, s=status: check_status(binary, env, s)))
    for name, func in (("cut", check_cut), ("no-head", check_no_head), ("revoke", check_revoke), ("chain", check_chain),
                       ("fanout", check_fanout), ("limit", check_attempt_limit), ("sigint", check_workflow_signal),
                       ("workflow-revoke", check_workflow_revoke),
                       ("key-revoke-byte", lambda binary, env: check_key_revoke(binary, env, False)),
                       ("key-revoke-end", lambda binary, env: check_key_revoke(binary, env, True))):
        cases.append((name, lambda env, f=func: f(binary, env)))
    cases.append(("ordinary", lambda env: check_ordinary(ordinary, env)))

    def one(name, func):
        with RECORD.job(name):
            func(Env(work / "cases" / name))

    # A case writes its own anchor, so each one has its own directory.
    with concurrent.futures.ThreadPoolExecutor(WORKERS) as pool:
        jobs = {pool.submit(one, name, func): name for name, func in cases}
        for job in concurrent.futures.as_completed(jobs):
            try:
                job.result()
            except Exception as exc:  # a broken case is a failed case
                fail(f"{jobs[job]}: {type(exc).__name__}: {exc}")
    print(f"ran {len(cases)} process cases")


def main():
    if len(sys.argv) != 3 or sys.argv[1] not in ("model", "mutants", "e2e"):
        raise SystemExit(__doc__)
    global RECORD
    mode, work = sys.argv[1], Path(sys.argv[2]).resolve()
    # Written beside the work directory's contents, which each mode empties first.
    with job_record.recording(mode, work / "jobs.json") as RECORD:
        {"model": model, "mutants": mutants, "e2e": e2e}[mode](work)
    if FAILURES:
        raise SystemExit(f"{len(FAILURES)} HTTP model checks failed")
    print(f"HTTP model checks passed: {sys.argv[1]}")


if __name__ == "__main__":
    main()
