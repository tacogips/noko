#!/usr/bin/env python3
"""Gate for the durable inventory console (version two grant).

Run through `.raven/raven builds run -- python -B tests/graphql_console_inventory/check.py`
so RAVEN_RUN_DIR names private scratch. Stages: package boundaries, an external
consumer and a private name probe, Lean, Quint witnesses and simulation, replay
through production decisions with built mutants, native tests in both modes and
a journey over real executables with a private store and loopback sockets. The
journey is the trusted parent. No provider or external service is used.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import select
import socket
import struct
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
from noko_simulation import run_dir, simulation_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

# Hold the low descriptors so that 3 in a child is only ever the inventory pipe.
HELD = [os.open(os.devnull, os.O_RDONLY)]
while HELD[-1] < 16:
    HELD.append(os.open(os.devnull, os.O_RDONLY))

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)
RUN = Path(tempfile.mkdtemp(prefix="console-inventory.", dir=run_dir(ROOT))).resolve()
HERE = ROOT / "tests" / "graphql_console_inventory"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
SEED = "12345"
NAMED = ["hidden", "duplicate", "empty", "refresh", "retire", "alias", "stale"]
MUTANTS = {"drop_scope": "hidden", "take_one": "hidden", "page_before_filter": "hidden",
           "accept_duplicate": "duplicate", "stale_completion": "retire", "erase_alias": "alias"}

faults = fault_controls.wanted("verify:graphql-console-inventory", fault_controls.defines(
        "CI_MUTANT", MUTANTS, "tests/graphql_console_inventory/replay"))
HOST_TESTS = ["console_inventory_lists_only_granted_rows_from_the_durable_store",
              "console_inventory_overview_joins_real_runs_across_instances",
              "console_inventory_refuses_without_effect",
              "console_inventory_ignores_other_scopes_profiles_and_removed_rows",
              "console_inventory_overview_bounds_the_runs_of_one_instance",
              "console_inventory_refuses_bad_run_evidence_and_keeps_the_publication",
              "console_inventory_keeps_the_prior_publication_over_a_corrupt_store",
              "console_inventory_retirement_during_a_read_discards_the_load",
              "console_inventory_allocation_failure_publishes_nothing",
              "console_inventory_refuses_an_aliased_controller_and_a_missing_sample",
              "console_inventory_keeps_two_stores_and_deep_paths_apart"]
MARKER = "INVENTORY-PRIVATE-MARKER"
FAILURES = []
COUNTER = [0]
HOSTS = []


def run(label, cmd, expect=(0,), timeout=1800, env=None):
    COUNTER[0] += 1
    log = RUN / f"{COUNTER[0]:02d}-{label}.log"
    cmd = [str(c) for c in cmd]
    started = time.monotonic()
    try:
        p = subprocess.run(cmd, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                           timeout=timeout, env=env)
        code, out = p.returncode, p.stdout
    except subprocess.TimeoutExpired as e:
        code, out = -9, (e.stdout or b"") + b"\nTIMEOUT\n"
    log.write_bytes(b"$ " + " ".join(cmd).encode() + b"\n" + out + f"\n[exit {code}]\n".encode())
    ok = code in expect
    print(f"{'ok  ' if ok else 'FAIL'} {label}: exit {code} in {time.monotonic() - started:.1f}s log: {log}", flush=True)
    text = out.decode("utf-8", "replace")
    if not ok:
        FAILURES.append(f"{label}: exit {code}, log {log}")
        print(text[-6000:], flush=True)
    return ok, text


def require(cond, what):
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


# 1. Boundaries. The queries reach no store, controller or CLI package.
cmd = ["python", "-B", DEPS, "odin/consolegraphql", "--require", "odin/consoleview"]
for item in ("odin/cmd", "odin/consolehost", "odin/instances", "odin/flowplan", "odin/runhost", "odin/servingadmission"):
    cmd += ["--forbid", item]
run("deps-graphql", cmd)
run("deps-replay", ["python", "-B", DEPS, "tests/graphql_console_inventory/replay", "--require", "odin/consoleview",
                    "--forbid", "odin/cmd", "--forbid", "odin/instances", "--forbid", "odin/runhost"])
collection = f"-collection:noko={ROOT / 'odin'}"
ok, text = run("consumer", ["odin", "run", HERE / "consumer", *check_modes.plain(), "-vet", collection, f"-out:{RUN}/consumer"])
require(ok and "consumer ok" in text, "the external consumer did not pass")
probe = RUN / "private-probe"
probe.mkdir()
(probe / "main.odin").write_text('package main\nimport cgql "noko:consolegraphql"\nmain :: proc() {\n\t_ = cgql.obj\n}\n')
ok, text = run("private-probe", ["odin", "check", probe, collection], expect=(1,))
require(ok and re.search(r"not exported|undeclared|private", text, re.I) is not None, "the private name probe did not fail")

# 2. Lean, and no proof hole.
lean = ROOT / "odin" / "consoleview" / "proofs" / "ConsoleInventory.lean"
run("lean", [".raven/raven", "lean", "prove", lean])
for hole in ("sorry", "admit", "axiom", "native_decide", "unsafe", "implemented_by", "extern"):
    require(not re.search(rf"\b{hole}\b", re.sub(r"--[^\n]*", "", lean.read_text())), f"proof mentions {hole}")

# 3. Model and replay.
spec = "tests/graphql_console_inventory/inventory.qnt"
traces = RUN / "traces"
traces.mkdir()
run("quint-check", [".raven/raven", "quint", "check", spec])
run("quint-named", ["quint", "test", spec, "--match", "_run$", "--backend", "rust", f"--seed={SEED}",
                    "--out-itf", f"{traces}/{{test}}.itf.json"])
run("quint-invariant", ["quint", "run", spec, "--invariant=safe", "--max-samples=1000", "--max-steps=40",
                        f"--seed={SEED}", "--backend", "rust", "--verbosity=1"])
ok, text = run("quint-simulate", [".raven/raven", "quint", "simulate", spec, "safe", "100", "40", SEED])
simulated = None
if ok:
    try:
        simulated = simulation_dir(ROOT, text)
    except (ValueError, OSError) as exc:
        require(False, f"simulation validation: {exc}")


def build_replay(label, mutant=None):
    exe = RUN / f"replay-{label}"
    cmd = ["odin", "build", HERE / "replay", *check_modes.plain(), "-vet", "-vet-packages:main,consoleview", f"-out:{exe}"]
    if mutant:
        cmd.append(f"-define:CI_MUTANT={mutant}")
    built, _ = run(f"replay-build-{label}", cmd)
    return exe if built else None


exe = build_replay("production")
named = [traces / f"{n}_run.itf.json" for n in NAMED]
if exe and require(all(p.is_file() for p in named), "a named trace is missing"):
    run("replay-named", [exe, *named])
    if simulated:
        files = sorted(simulated.glob("*.itf.json"))
        require(len(files) == 100, f"expected 100 simulated traces, found {len(files)}")
        run("replay-simulated", [exe, *files])
    for mutant, witness in MUTANTS.items() if faults else ():
        mutated = build_replay(mutant, mutant)
        if mutated:
            trace = traces / f"{witness}_run.itf.json"
            ok, out = run(f"mutant-{mutant}", [mutated, trace], expect=(1,))
            require(ok and "STATE_MISMATCH" in out, f"mutant {mutant} did not diverge")

# 4. Native tests with exact names and counts.
names = ",".join(f"main.{name}" for name in HOST_TESTS)
for mode in check_modes.select(("none", "speed")):
    private = Path(tempfile.mkdtemp(prefix=f"native-{mode}.", dir=RUN))
    env = dict(os.environ, TMPDIR=str(private), TMP=str(private), TEMP=str(private))
    ok, text = run(f"native-{mode}", ["odin", "test", "odin/cmd/noko", "-vet", "-vet-packages:main", f"-o:{mode}",
                                      "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
                                      f"-define:ODIN_TEST_NAMES={names}", f"-out:{RUN}/native-{mode}-test"], env=env)
    require(ok and re.search(rf"Finished {len(HOST_TESTS)} tests", text), f"native-{mode}: wrong test count")


# 5. The real CLI and authenticated loopback journey.
def flow(identifier, node):
    return json.dumps({"format": "noko-local-v1", "id": identifier, "entryStepId": "s", "nodes": [node],
                       "steps": [{"id": "s", "nodeId": "n"}], "transitions": []})


DEFINITIONS = {"report": flow("report", {"id": "n", "kind": "literal", "text": MARKER}),
               "broken": flow("broken", {"id": "n", "kind": "fail"})}
OVERVIEW = ("{ opsOverview { revision instances { id name status active running queued generation scope workflowScope } "
            "workflows { sourceId workflowId scope entryStepId steps { id nodeId } nodes { id kind } } "
            "workflowsTruncated runs { instanceId sessionId workflowId status activeStepIds updatedAt } runsTruncated } }")
LIST = "{ consoleInstances { revision hasMore items { id status } } }"


def tree(root):
    seen = {}
    for base, dirs, files in os.walk(root):
        for name in sorted(dirs + files):
            path = Path(base) / name
            digest = hashlib.sha256(path.read_bytes()).hexdigest() if path.is_file() else ""
            seen[str(path.relative_to(root))] = (os.lstat(path).st_mode, digest)
    return seen


class Store:
    def __init__(self, binary, label):
        self.binary = binary
        self.base = Path(tempfile.mkdtemp(prefix=f"journey-{label}.", dir=RUN))
        self.root = self.base / "store"
        self.root.mkdir(mode=0o700)
        self.env = {"PATH": "/usr/bin:/bin", "HOME": str(self.base), "TMPDIR": str(self.base),
                    "TMP": str(self.base), "TEMP": str(self.base)}
        self.files, self.plans, self.causes = {}, {}, {}
        for name, text in DEFINITIONS.items():
            path = self.base / f"{name}.json"
            path.write_text(text)
            path.chmod(0o600)
            self.files[name] = path

    def cli(self, *args, status=0):
        p = subprocess.run([str(self.binary), *args], capture_output=True, env=self.env, cwd=self.base,
                           stdin=subprocess.DEVNULL, timeout=60)
        require(p.returncode == status, f"{args[:2]}: exit {p.returncode}")
        require(MARKER.encode() not in p.stdout + p.stderr, f"{args[:2]} printed private data")
        try:
            return json.loads(p.stdout)
        except ValueError:
            require(False, f"{args[:2]}: no JSON answer")
            return {}

    def instance(self, verb, identity, *rest, status=0):
        return self.cli("instance", verb, "--store", str(self.root), "--profile", "local", "--scope", "user",
                        "--identity", identity, *rest, status=status)

    def add(self, identity, workflow, exit_status=None):
        self.instance("create", identity, "--workflow", workflow, "--definition", str(self.files[workflow]),
                      "--display-name", identity, "--if-revision", "0")
        selected = self.instance("reload", identity, "--if-revision", "1", "--definition", str(self.files[workflow]))
        self.plans[identity] = (workflow, hashlib.sha256(self.files[workflow].read_bytes()).hexdigest(),
                                selected.get("planInstance", ""))
        if exit_status is not None:
            answer = self.instance("run", identity, "--if-revision", "1", "--wait", status=exit_status)
            session = answer.get("sessionId", "0")
            status = self.cli("session", "status", session, "--store", str(self.root / f"run-{session}"),
                              "--output", "json")
            self.causes[session] = status.get("session", {}).get("terminal", {}).get("cause", "")


class Host:
    def __init__(self, store, allow):
        self.secret = hashlib.sha256(os.urandom(32)).hexdigest()
        self.buf, self.port = b"", None
        read_end, self.inventory = os.pipe()
        self.proc = subprocess.Popen(
            [str(store.binary), "workflow", "serve", "--generation", "3", "--runtime", "7", "--store", str(store.root),
             "--console", "local"],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=store.env, cwd=store.base,
            pass_fds=(3,), preexec_fn=lambda: os.dup2(read_end, 3))
        os.close(read_end)
        HOSTS.append(self.proc)
        lines = ["noko-console-grant-v2", "scope\tconsole-read", "profile\tlocal", "generation\t3", "run\t7",
                 f"bearer\t{self.secret}", "target\tuser", "histories\t1", *[f"allow\t{key}" for key in allow]]
        os.write(self.proc.stdin.fileno(), frame("\n".join(lines) + "\n"))
        m = re.fullmatch(r"READY 3 (\d+)", self.line(20) or "")
        if require(m is not None, "journey: no READY"):
            self.port = int(m.group(1))

    def line(self, timeout=15):
        deadline = time.monotonic() + timeout
        while b"\n" not in self.buf:
            left = deadline - time.monotonic()
            if left <= 0 or not select.select([self.proc.stdout.fileno()], [], [], left)[0]:
                return None
            chunk = os.read(self.proc.stdout.fileno(), 4096)
            if not chunk:
                return None
            self.buf += chunk
        text, _, self.buf = self.buf.partition(b"\n")
        return text.decode("utf-8", "replace")

    def post(self, query, records=None, secret=None):
        """One POST. records answers the correlated request when one is expected."""
        body = json.dumps({"query": query}).encode()
        head = [b"POST /graphql HTTP/1.1", b"Host: 127.0.0.1:%d" % self.port, b"Content-Type: application/json",
                b"Content-Length: %d" % len(body), b"X-Noko-Generation: 3",
                f"Authorization: Bearer {secret or self.secret}".encode()]
        sock = socket.create_connection(("127.0.0.1", self.port), timeout=15)
        sock.sendall(b"\r\n".join(head) + b"\r\n\r\n")
        if secret is None:
            queued = re.fullmatch(r"QUEUED 3 (\d+)", self.line() or "")
            require(queued is not None, "journey: no QUEUED line")
        try:
            sock.sendall(body)
        except OSError:
            pass
        if records is not None:
            request = re.fullmatch(r"INVENTORY 3 (\d+) (list|detail|overview)", self.line() or "")
            if require(request is not None, "journey: no correlated request"):
                ordinal, operation = request.groups()
                reply = f"noko-console-inventory-v2\nrequest\tlocal\tuser\t3\t{ordinal}\t{operation}\n{records}"
                os.write(self.inventory, frame(reply))
        data = b""
        try:
            while chunk := sock.recv(65536):
                data += chunk
        except OSError:
            pass
        sock.close()
        require(MARKER.encode() not in data and str(RUN).encode() not in data, "journey: private data in a response")
        status, _, payload = data.partition(b"\r\n\r\n")
        try:
            return int(status.split()[1]), json.loads(payload)
        except (ValueError, IndexError):
            return None, {}

    def close(self):
        self.proc.stdin.close()
        try:
            code = self.proc.wait(timeout=20)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            code = self.proc.wait()
        output = self.proc.stdout.read() + self.proc.stderr.read()
        self.proc.stdout.close()
        self.proc.stderr.close()
        os.close(self.inventory)
        require(code == 0, f"journey: host exit {code}")
        require(self.secret.encode() not in output and MARKER.encode() not in output, "journey: private data in a stream")


def frame(text):
    data = text.encode()
    return struct.pack(">I", len(data)) + data


OWNERS = {"alpha": "self", "beta": "11", "delta": "12"}
SAMPLES = "sample\tbeta\t11\t0\t0\t0\t0\t0\nsample\tdelta\t12\t1\t1\t4\t2\t1\n"


def load(store, revision, rows=None):
    members, metas, controllers = [], [], []
    for key in sorted(OWNERS):
        workflow, digest, plan = store.plans[key]
        members.append(f"member\t{key}\t{(rows or {}).get(key, 1)}\tuser\t{digest}\t{plan}\n")
        metas.append(f"meta\t{key}\tsrc-{workflow}\tdirectory\t0\t1\n")
        controllers.append(f"controller\t{key}\t{key}\t{OWNERS[key]}\n")
    return f"publication\tload\t{revision}\n" + "".join(members + metas + controllers) + SAMPLES


def evidence(store):
    text = "".join(f"source\t{key}\t{store.plans[key][0]}\t\n" for key in sorted(OWNERS))
    for session, key in (("2", "beta"), ("1", "alpha")):
        text += f"run\t{key}\t{session}\t1\t{store.causes.get(session, '')}\t\t2026-12-01T00:00:0{session}Z\n"
    return text + "truncated\t0\t0\n"


def journey(binary, label):
    store = Store(binary, label)
    store.add("alpha", "report", 0)
    store.add("beta", "broken", 1)
    store.add("gamma", "report", 0)  # never granted, takes session 3
    store.add("delta", "report")
    history = {key: store.instance("executions", key) for key in OWNERS}
    require([r.get("status") for r in history["alpha"]] == ["completed"], f"{label}: alpha history differs")
    require([r.get("status") for r in history["beta"]] == ["failed"], f"{label}: beta history differs")
    require(history["delta"] == [], f"{label}: delta history is not empty")
    before = tree(store.root)

    host = Host(store, list(OWNERS))
    if host.port is None:
        host.close()
        return
    status, first = host.post(OVERVIEW, load(store, 1) + evidence(store))
    view = (first.get("data") or {}).get("opsOverview") or {}
    require(status == 200 and view.get("revision") == 1, f"{label}: overview refused")
    require([(i["id"], i["status"], i["running"], i["queued"]) for i in view.get("instances", [])] ==
            [("alpha", "running", 1, 0), ("beta", "stopped", 0, 0), ("delta", "running", 2, 1)],
            f"{label}: instances differ")
    require([w["workflowId"] for w in view.get("workflows", [])] == ["broken", "report"], f"{label}: workflows differ")
    require([(r["instanceId"], r["sessionId"], r["status"]) for r in view.get("runs", [])] ==
            [("beta", "2", store.causes.get("2")), ("alpha", "1", store.causes.get("1"))], f"{label}: runs differ")
    require(view.get("runsTruncated") is False and view.get("workflowsTruncated") is False, f"{label}: flags differ")

    reuse = "publication\treuse\t1\n" + SAMPLES
    query = "{ consoleInstance(identity: \"%s\") { revision item { id } } }"
    hidden = host.post(query % "gamma", reuse)
    require(hidden == host.post(query % "zzz", reuse) and hidden[1] == {"data": {"consoleInstance": {"revision": 1, "item": None}}},
            f"{label}: hidden and absent identities differ")
    status, page = host.post("{ consoleInstances(after: \"alpha\", limit: 1) { hasMore items { id } } }", reuse)
    require(page == {"data": {"consoleInstances": {"hasMore": True, "items": [{"id": "beta"}]}}}, f"{label}: page differs")
    status, body = host.post("{ consoleInstances(limit: 0) { revision } }")
    require(bool(body.get("errors")) and not body.get("data"), f"{label}: a bad limit was answered")
    status, body = host.post(LIST, secret="0" * 64)
    require(status in (400, 401, 403) and not body.get("data"), f"{label}: a foreign bearer was answered")
    require(tree(store.root) == before, f"{label}: reads changed the store")

    # Changing only a hidden row changes nothing but the chosen revision.
    store.instance("update", "gamma", "--display-name", "Changed", "--if-revision", "1")
    status, second = host.post(OVERVIEW, load(store, 2) + evidence(store))
    view["revision"] = 2
    require(second == {"data": {"opsOverview": view}}, f"{label}: a hidden edit was observable")
    old = host.secret
    host.close()

    reopened = Host(store, list(OWNERS))
    if reopened.port is not None:
        status, body = reopened.post(LIST, secret=old)
        require(status in (400, 401, 403) and not body.get("data"), f"{label}: the old bearer was accepted")
        status, third = reopened.post(OVERVIEW, load(store, 2) + evidence(store))
        require(third == second, f"{label}: the reopened view differs")
    reopened.close()

    empty = Host(store, [])
    if empty.port is not None:
        status, body = empty.post(OVERVIEW, "publication\tload\t1\ntruncated\t0\t0\n")
        view = (body.get("data") or {}).get("opsOverview") or {}
        require(view.get("instances") == [] and view.get("runs") == [] and view.get("workflows") == [],
                f"{label}: an empty grant saw data")
    empty.close()


binaries = []
for mode in check_modes.select(("none", "speed")):
    exe = RUN / f"noko-{mode}"
    ok, _ = run(f"build-{mode}", ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", "odin/cmd/noko", "-vet",
                                  "-vet-packages:main,consoleview,consolehost,consolegraphql,servingadmission",
                                  f"-o:{mode}", f"-out:{exe}"])
    if ok:
        binaries.append((mode, exe))
try:
    for mode, exe in binaries:
        journey(exe, mode)
finally:
    for proc in HOSTS:
        if proc.poll() is None:
            proc.kill()
            proc.wait()

require(len(binaries) == len(check_modes.select(("none", "speed"))), "every selected build is required")
if FAILURES:
    print("\nFAILED:\n" + "\n".join(f"  {f}" for f in FAILURES), flush=True)
    sys.exit(1)
print(f"graphql console inventory gate ok: {COUNTER[0]} commands, logs in {RUN}", flush=True)
