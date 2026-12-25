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
WITNESSES = ("both_run", "stop_wait_run", "dial_fail_run", "retained_run", "late_release_run",
             "unreserve_miss_run")
DEFECTS = ("NO_GATE", "RELEASE_UNCHECKED", "KEEP_ON_LEAVE", "EARLY_LEAVE")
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
    answers each request. `first_delay` holds the first handshake back."""

    def __init__(self, leaf, script, first_delay=0.0):
        cert, key = leaf
        self.context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        self.context.load_cert_chain(cert, key)
        self.context.set_alpn_protocols(["http/1.1"])
        self.script, self.first_delay = script, first_delay
        self.connections = 0
        self.requests = []
        self.lock = threading.Lock()
        self.sockets = []
        self.listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.listener.bind(("127.0.0.1", 0))
        self.listener.listen(16)
        self.port = self.listener.getsockname()[1]
        self.threads = []
        threading.Thread(target=self.accept, daemon=True).start()

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.close()

    def accept(self):
        while True:
            try:
                raw, _ = self.listener.accept()
            except OSError:
                return
            with self.lock:
                self.connections += 1
                number = self.connections
                self.sockets.append(raw)
            worker = threading.Thread(target=self.serve, args=(raw, number), daemon=True)
            worker.start()
            self.threads.append(worker)

    def serve(self, raw, number):
        try:
            raw.settimeout(60)
            if number == 1 and self.first_delay:
                time.sleep(self.first_delay)
            conn = self.context.wrap_socket(raw, server_side=True)
            request = self.read_request(conn)
            if request is None:
                return
            with self.lock:
                self.requests.append(request)
                index = len(self.requests)
            self.script(self, conn, request, index)
            conn.close()
        except (OSError, ssl.SSLError):
            pass
        finally:
            raw.close()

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
        self.listener.close()
        for sock in self.sockets:
            try:
                sock.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
        for worker in self.threads:
            worker.join(10)


HTTP_TURNS = load(ROOT / "tests" / "http_turns" / "check.py", "noko_http_turns_check")


def response(status, body, extra=()):
    head = [f"HTTP/1.1 {status} X", f"Content-Length: {len(body)}", "Connection: close", "Content-Type: text/event-stream", *extra]
    return ("\r\n".join(head) + "\r\n\r\n").encode() + body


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

    def process(self, binary, args, *, key=KEY, port=None, stdin=b"", revoke=None, on_start=None):
        """Runs noko once. The key goes into a private pipe, `{fd}` and `{revoke}`
        in args name the descriptors. Returns a CompletedProcess with `.left`, the
        bytes nobody read from the key pipe."""
        rd, wr = os.pipe()
        os.write(wr, key.encode())
        os.close(wr)
        keep = [rd]
        revoke_fds = revoke or ()
        if revoke_fds:
            keep.append(revoke_fds[0])
        argv = [str(binary)] + [a.replace("{fd}", str(rd)).replace("{revoke}", str(revoke_fds[0]) if revoke_fds else "") for a in args]
        proc = None
        try:
            with RECORD.command(argv) as entry:
                proc = subprocess.Popen(argv, cwd=self.root, env=self.environment(port), stdin=subprocess.PIPE,
                                        stdout=subprocess.PIPE, stderr=subprocess.PIPE, pass_fds=keep)
                if on_start:
                    on_start(proc)
                out, err = proc.communicate(stdin, timeout=CASE_TIMEOUT)
                entry["exit"] = proc.returncode
            os.set_blocking(rd, False)
            left = os.read(rd, len(key) + 1) if key else b""
        finally:
            if proc is not None and proc.poll() is None:
                proc.kill()
                proc.wait()
            os.close(rd)
        done = subprocess.CompletedProcess(argv, proc.returncode, out, err)
        done.left = left
        self.no_leftovers(binary)
        self.no_key(args, done)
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
    def no_key(args, done):
        for secret in (KEY, base64.b64encode(KEY.encode()).decode(), base64.b64encode((KEY + ":").encode()).decode()):
            expect(secret.encode() not in done.stdout + done.stderr, f"the key appears in the output of {args[:6]}")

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


def check_ordinary(binary, env):
    """Commands that end before a dial, on the binary without any replacement."""
    base = "https://api.openai.com/v1"
    args = env.ai_args("openai")

    wrong = list(args)
    wrong[wrong.index("--grant-model") + 1] = "other"
    done = env.process(binary, wrong, stdin=b"x")
    expect(done.returncode == 2 and done.stdout == b"" and done.left == KEY.encode(), f"ordinary grant: exit {done.returncode} left {done.left!r}")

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
                       ("workflow-revoke", check_workflow_revoke)):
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
