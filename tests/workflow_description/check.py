#!/usr/bin/env python3
"""Gate for caller-visible inspect, usage and status.

Run by `mise run verify:workflow-description`. RAVEN_RUN_DIR holds builds,
traces, logs and synthetic fixtures. All children are bounded foreground
processes. No network, provider, credential or real home is used.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import sqlite3
import subprocess
import sys
import tempfile
from contextlib import ExitStack

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "odin" / "catalog"))
from fixture_fds import fixture_fds, fd_env  # noqa: E402
sys.path.insert(0, str(ROOT / "tests"))
from private_scratch import private_scratch  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR") or not os.environ.get("TMPDIR"):
    sys.exit("run through mise run verify:workflow-description")
RUN = Path(tempfile.mkdtemp(prefix="workflow-description.", dir=os.environ["RAVEN_RUN_DIR"])).resolve()
# The catalog refuses a root below a directory that others can write.
FIXTURES = private_scratch(RUN)
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
PACKAGE = "odin/workflowdescription"
HERE = "tests/workflow_description"
MEMORY = ["-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"]
SENTINEL = "SENTINEL-DEFINITION-4d1c"
WITNESSES = ("aliases", "inactive", "masked", "recovery")
USAGE = b"usage: noko workflow (inspect|usage|status) ID"
COUNTER = [0]


def require(condition, what):
    if not condition:
        raise SystemExit(f"FAIL {what} (logs in {RUN})")


def run(label, command, expect=0):
    COUNTER[0] += 1
    log = RUN / f"{COUNTER[0]:02d}-{label}.log"
    command = [str(part) for part in command]
    # An optimised build of noko can take over 900 s on a loaded machine.
    limit = 1800 if "build" in command else 900
    done = subprocess.run(command, cwd=ROOT, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT, timeout=limit)
    log.write_bytes(("$ " + " ".join(command) + "\n").encode() + done.stdout + f"\n[exit {done.returncode}]\n".encode())
    text = done.stdout.decode("utf-8", "replace")
    print(f"{label}: exit {done.returncode} log {log}", flush=True)
    if done.returncode != expect:
        print(text[-8000:])
        require(False, label)
    return text


# -- static gates -----------------------------------------------------------

def boundaries():
    run("deps-package", ["python", "-B", DEPS, PACKAGE, "--require", "odin/flowplan", "--forbid", "odin/catalog",
                         "--forbid", "odin/planhost", "--forbid", "odin/cmd", "--forbid", "vendor",
                         "--forbid-tests-under", "odin"])
    run("deps-consumer", ["python", "-B", DEPS, f"{HERE}/consumer", "--require", PACKAGE, "--forbid",
                          "odin/catalog", "--forbid", "odin/cmd", "--forbid", "vendor"])
    run("deps-host", ["python", "-B", DEPS, "odin/cmd/noko", "--require", PACKAGE, "--require", "odin/catalog"])
    out = run("probe-private", ["odin", "build", f"{HERE}/probe_private", *check_modes.plain(), "-max-error-count:20",
                                f"-out:{RUN}/probe-private"], expect=1)
    for name in ("parse_document", "apply_patch", "collect_payloads"):
        require(f"'{name}' is not exported by 'wd'" in out, f"private name {name} was not refused")


def lean():
    proof = ROOT / PACKAGE / "proofs/WorkflowDescription.lean"
    text = proof.read_text()
    require(re.search(r"\b(sorry|admit|axiom|native_decide|unsafe)\b", text) is None, "unchecked proof construct")
    run("lean", [".raven/raven", "lean", "prove", proof.relative_to(ROOT)])
    theorems = re.findall(r"^theorem (\w+)", text, re.M)
    require(len(theorems) == 5, "the proof lost a theorem")
    audit = RUN / "Axioms.lean"
    audit.write_text(text + "".join(f"#print axioms WorkflowDescription.{t}\n" for t in theorems))
    where = run("lean-where", ["mise", "where", "github:leanprover/lean4"]).strip().splitlines()
    install = Path(where[-1] if where else "")
    require(install.is_absolute() and install.is_dir(), "missing pinned lean install")
    binary = next((p for p in (install / ".mise-bins" / "lean", install / "bin" / "lean") if p.is_file()), None)
    require(binary is not None, "missing pinned lean executable")
    require("version 4.36.0" in run("lean-version", [binary, "--version"]), "lean is not the pinned 4.36.0")
    out = run("lean-axioms", [binary, "-DwarningAsError=true", audit])
    found = set()
    for group in re.findall(r"depends on axioms: \[([^\]]*)\]", out):
        found |= {a.strip() for a in group.split(",") if a.strip()}
    require(found <= {"propext", "Classical.choice", "Quot.sound"}, f"unexpected axioms {found}")
    require(all(f"WorkflowDescription.{t}" in out for t in theorems), "a theorem has no axiom report")


def unit():
    suites = ((PACKAGE, "", r"Finished 7 tests"),
              ("odin/catalog", "catalog.detail_refuses_damaged_layout_inside_its_transaction",
               r"Finished 1 tests?\b"))
    for mode in check_modes.select(("none", "speed")):
        for package, names, finished in suites:
            label = f"unit-{Path(package).name}-{mode}"
            command = ["odin", "test", package, "-vet", f"-o:{mode}", *MEMORY, f"-out:{RUN}/{label}"]
            if names:
                command.append(f"-define:ODIN_TEST_NAMES={names}")
            require(re.search(finished, run(label, command)), f"{label} did not run its exact tests")
        consumer = RUN / f"consumer-{mode}"
        run(f"build-consumer-{mode}", ["odin", "build", f"{HERE}/consumer", "-vet", f"-o:{mode}", f"-out:{consumer}"])
        require("consumer ok" in run(f"consumer-{mode}", [consumer]), "consumer did not finish")


def layout_mutant():
    """Without the in-transaction layout check the damage test must fail.

    A private source copy is tested twice. The unchanged copy is the control.
    """
    test = "catalog.detail_refuses_damaged_layout_inside_its_transaction"
    tree = RUN / "layout-mutant"
    for package in ("catalog", "catalog/clispec", "flowplan", "planhost", "definitionedit", "agentaccess", "datastep",
                    "definitioncli", "definitionretention", "workflowcli"):
        (tree / "odin" / package).mkdir(parents=True, exist_ok=True)
        for item in sorted((ROOT / "odin" / package).glob("*.odin")):
            if package == "catalog" or not item.name.endswith("_test.odin"):
                shutil.copyfile(item, tree / "odin" / package / item.name)
    library = Path("vendor/hako/.raven/libhako_sqlite.a")
    (tree / library).parent.mkdir(parents=True)
    shutil.copyfile(ROOT / library, tree / library)
    command = ["odin", "test", tree / "odin/catalog", *check_modes.plain(), *MEMORY, f"-define:ODIN_TEST_NAMES={test}"]
    out = run("layout-control", [*command, f"-out:{RUN}/layout-control"])
    require(re.search(r"Finished 1 tests?\b", out), "the layout control did not run its test")
    target = tree / "odin/catalog/detail_darwin.odin"
    line = " if e := check_layout(o.db, o.root.authority); e != .None { return {}, e }\n"
    text = target.read_text()
    require(text.count(line) == 1, "the layout mutant no longer selects one site")
    target.write_text(text.replace(line, ""))
    out = run("layout-mutant", [*command, f"-out:{RUN}/layout-mutant-test"], expect=1)
    require(re.search(r"Finished 1 tests?\b", out) and test.split(".")[1] in out,
            "the layout mutant did not fail its damage test")


# -- model and replay -------------------------------------------------------

def decode(value):
    if isinstance(value, dict):
        if "#bigint" in value:
            return int(value["#bigint"])
        return {k: decode(v) for k, v in value.items()}
    return value


def shape_of(body):
    if "revision" in body:
        return "status"
    if "nodePayloads" in body:
        return "patched"
    if set(body) == {"id", "nodes", "steps"}:
        return "structure"
    return "workflow"


def replay_trace(binary, path):
    """Return the first divergence as (step, field) or None, and the reads done."""
    reads = 0
    for number, state in enumerate(json.loads(path.read_text())["states"]):
        read, want = decode(state["lastInput"]), decode(state["lastOutcome"])
        if read["kind"] != "observe":
            continue
        reads += 1
        request = read["request"]
        args = [request["caller"], request["id"], request["verb"], request["scope"], request["patch"],
                str(request["structure"]).lower(), str(read["found"]).lower(), str(read["active"]).lower(),
                read["seq"], read["digest"], str(read["damaged"]).lower()]
        done = subprocess.run([str(binary), *map(str, args)], capture_output=True, timeout=60)
        require(done.returncode == 0, f"replay exit {done.returncode} at step {number}")
        head, _, body = done.stdout.partition(b"\n")
        match = re.fullmatch(rb"refusal=(\w+) unchanged=(true|false)", head)
        require(match is not None, f"replay printed {head!r}")
        if match[1].decode() != want["refusal"]:
            return (number, "refusal"), reads
        if match[2] != b"true":
            return (number, "unchanged"), reads
        if want["refusal"] != "None":
            if body:
                return (number, "output"), reads
            continue
        document = json.loads(body)
        if shape_of(document) != want["shape"]:
            return (number, "shape"), reads
        if want["shape"] == "status":
            for field, actual in (("active", document["active"]), ("revision", document["revision"]),
                                  ("digest", int(document["digest"], 16))):
                if actual != want[field]:
                    return (number, field), reads
    return None, reads


def model():
    spec = f"{HERE}/WorkflowDescription.qnt"
    traces = RUN / "traces"
    traces.mkdir()
    run("quint-check", [".raven/raven", "quint", "check", spec])
    run("quint-witnesses", ["quint", "test", spec, "--match", "_run$", "--backend", "rust", "--seed=12345",
                            "--out-itf", f"{traces}/{{test}}.itf.json"])
    run("quint-invariant", ["quint", "run", spec, "--invariant=safe", "--max-samples=1000", "--max-steps=12",
                            "--seed=12345", "--backend", "rust", "--verbosity=1"])
    named = [traces / f"{w}_run.itf.json" for w in WITNESSES]
    require(all(p.is_file() for p in named) and len(list(traces.glob("*.itf.json"))) == len(named),
            "the witness traces are not exactly the named set")

    replay = RUN / "replay"
    build = ["odin", "build", f"{HERE}/replay", *check_modes.plain(), "-vet", f"-out:{replay}"]
    run("replay-build", build)

    def clean():
        total = 0
        for trace in named:
            divergence, reads = replay_trace(replay, trace)
            require(divergence is None, f"{trace.name} diverged at {divergence}")
            total += reads
        require(total == 17, f"replayed {total} reads, expected 17")

    clean()
    # Each mutant edits a private copy of the production sources.
    mutants = (
        ("scope", "decision.odin", "if f.scope != .Auto {return .Hidden}", "", "masked", "refusal"),
        ("rights", "decision.odin", "if !f.read || !f.source {return .Unauthorized}", "", "masked", "refusal"),
        ("active", "decision.odin", "&& !f.active {return .Inactive}", "&& f.active {return .Inactive}",
         "inactive", "refusal"),
        ("digest", "describe.odin", "= hex[b >> 4], hex[b & 15]", "= '0', '0'", "inactive", "digest"),
        ("shape", "describe.odin", "} else if request.structure {",
         "} else if request.structure && !request.has_patch {", "aliases", "shape"),
        ("mutation", "describe.odin", "report.bytes = w.bytes",
         "report.bytes = w.bytes\n\tif len(subject.source) > 0 {subject.source[0] = ' '}",
         "aliases", "unchanged"),
    )
    for name, source, before, after, witness, field in mutants:
        tree = RUN / f"mutant-{name}"
        for package in ("workflowdescription", "flowplan", "agentaccess", "datastep"):
            (tree / "odin" / package).mkdir(parents=True)
            for item in sorted((ROOT / "odin" / package).glob("*.odin")):
                if not item.name.endswith("_test.odin"):
                    shutil.copyfile(item, tree / "odin" / package / item.name)
        (tree / HERE / "replay").mkdir(parents=True)
        shutil.copyfile(ROOT / HERE / "replay/main.odin", tree / HERE / "replay/main.odin")
        target = tree / PACKAGE / source
        text = target.read_text()
        require(text.count(before) == 1, f"mutant {name} no longer selects one site")
        target.write_text(text.replace(before, after))
        binary = RUN / f"replay-{name}"
        run(f"build-mutant-{name}", ["odin", "build", tree / HERE / "replay", *check_modes.plain(), f"-out:{binary}"])
        divergence, _ = replay_trace(binary, traces / f"{witness}_run.itf.json")
        require(divergence is not None and divergence[1] == field, f"mutant {name} gave {divergence}, wanted {field}")
        print(f"mutant {name}: diverged at step {divergence[0]} on {field}", flush=True)
    clean()


# -- processes --------------------------------------------------------------

def definition(ident, first, second="tail", extra=False):
    """Authored bytes with deliberately unsorted keys and nested escapes."""
    nodes = [{"text": first, "kind": "literal", "id": "n"}, {"text": second, "kind": "literal", "id": "m"}]
    steps = [{"nodeId": "n", "id": "s"}, {"nodeId": "m", "id": "t"}]
    edges = [{"target": {"toStepId": "t", "kind": "local"}, "fromStepId": "s"}]
    if extra:
        nodes.append({"text": "third", "kind": "literal", "id": "o"})
        steps.append({"nodeId": "o", "id": "u"})
        edges.append({"target": {"toStepId": "u", "kind": "local"}, "fromStepId": "t"})
    return {"steps": steps, "nodes": nodes, "format": "noko-local-v1", "id": ident,
            "transitions": edges, "entryStepId": "s"}


def authored(document):
    return {**document, "defaults": {}}


def canonical(value, pretty=False):
    if pretty:
        text = json.dumps(value, sort_keys=True, indent=2, ensure_ascii=False)
    else:
        text = json.dumps(value, sort_keys=True, separators=(",", ":"), ensure_ascii=False)
    return (text + "\n").encode()


def payloads(document):
    return {node["id"]: {k: v for k, v in node.items() if k != "id"} for node in document["nodes"]}


class Job:
    def __init__(self, stack, binary):
        self.binary = str(binary)
        self.path = Path(tempfile.mkdtemp(prefix="job.", dir=FIXTURES))
        for name in ("config", "store", "project", "cwd", "home", "empty-config", "empty-store", "runs"):
            (self.path / name).mkdir(mode=0o700)
        self.fds = stack.enter_context(fixture_fds(self.path))
        self.base = {"PATH": "/usr/bin:/bin", "HOME": str(self.path / "home"),
                     "XDG_CONFIG_HOME": str(self.path / "home" / ".config"), "TMPDIR": os.environ["TMPDIR"]}
        self.env = dict(self.base)
        fd_env(self.env, self.fds)
        self.db = self.path / "store" / "catalog.sqlite"
        self.requests = 0

    def paths_env(self, config, store):
        return dict(self.base, NOKO_CATALOG_CONFIG=str(config), NOKO_CATALOG_STORE=str(store))

    def call(self, *args, env=None):
        return subprocess.run([self.binary, "workflow", *args], cwd=self.path / "cwd", env=env or self.env,
                              pass_fds=self.fds, capture_output=True, timeout=60)

    def ok(self, *args, env=None, stderr=b""):
        done = self.call(*args, env=env)
        require(done.returncode == 0 and done.stderr == stderr,
                f"{args} exit {done.returncode}: {done.stderr[:400]!r}")
        return done.stdout

    def refused(self, word, *args, code=1, env=None):
        done = self.call(*args, env=env)
        require(done.returncode == code and done.stdout == b"" and word in done.stderr,
                f"{args} exit {done.returncode} want {code}: {done.stderr[:400]!r} {done.stdout[:100]!r}")
        for private in (SENTINEL.encode(), str(self.path).encode(), b"SELECT"):
            require(private not in done.stderr, f"{args} leaked {private!r}")
        return done.stderr

    def tree(self):
        return {str(p.relative_to(self.path)): hashlib.sha256(p.read_bytes()).hexdigest() if p.is_file() else ""
                for p in sorted(self.path.rglob("*"))}

    def state(self):
        con = sqlite3.connect(self.db.as_uri() + "?mode=ro", uri=True)
        try:
            names = [n for (n,) in con.execute("SELECT name FROM sqlite_master WHERE type='table' ORDER BY name")]
            return {n: sorted(con.execute(f'SELECT * FROM "{n}"').fetchall(), key=repr) for n in names}
        finally:
            con.close()

    def sql(self, statement, values=()):
        con = sqlite3.connect(self.db)
        try:
            rows = con.execute(statement, values).fetchall()
            con.commit()
            return rows
        finally:
            con.close()

    def change(self, verb, ident, *operands):
        self.requests += 1
        receipt = json.loads(self.ok("catalog", verb, ident, *operands, "--request", f"{self.requests:032x}",
                                     "--reason", "seed"))
        return receipt["snapshots"][0]

    def source(self, name, document):
        data = json.dumps(document, ensure_ascii=False, indent=1).encode() + b"\n"
        path = self.path / "project" / name
        path.write_bytes(data)
        path.chmod(0o600)
        return data

    def show(self, ident):
        return json.loads(self.ok("catalog", "show", ident))

    def status(self, ident):
        return json.loads(self.ok("status", ident, "--output", "json"))

    def evidence(self, ident):
        """status must agree with independent head, history and show evidence."""
        status, shown = self.status(ident), self.show(ident)
        sequence = int(shown["snapshot"].rsplit("/", 1)[1])
        head = [row for row in self.state()["heads"] if row[0] == ident]
        versions = json.loads(self.ok("catalog", "versions", ident))["entries"]
        require(head[0][1] == sequence and max(int(e["sequence"]) for e in versions) == sequence,
                "head and history disagree with show")
        require(status == {"id": ident, "name": ident, "active": shown["activationState"] == "ACTIVE",
                           "revision": sequence, "digest": shown["revision"], "sourceKind": "user",
                           "sourceScope": None, "sourcePackage": None}, f"status evidence {status}")
        return status


def durable_and_syntax(job):
    """Before initialization. A catalog open would create lock files."""
    empty = job.paths_env(job.path / "empty-config", job.path / "empty-store")

    def untouched(what):
        require(not list((job.path / "empty-config").iterdir()) and not list((job.path / "empty-store").iterdir()),
                f"{what} opened the catalog")

    absent = job.paths_env(job.path / "no-config", job.path / "no-store")
    job.refused(b"catalog unavailable", "usage", "demo", env=absent)
    require(not (job.path / "no-config").exists() and not (job.path / "no-store").exists(), "absent storage appeared")
    for args in (("usage",), ("usage", "../x"), ("usage", "demo", "--bogus"), ("status", "--bogus"),
                 ("status", "demo", "--structure"), ("status", "demo", "--help"),
                 ("inspect", "demo", "--scope", "bad"), ("inspect", "--structure"),
                 ("usage", "demo", "--node-patch", "[]"), ("usage", "demo", "--output", "yaml")):
        job.refused(USAGE, *args, code=2, env=empty)
        untouched(args)
    for args in (("status",), ("status", "--store"), ("status", "--run-id", "7"), ("status", "demo", "--store", "x"),
                 ("status", "--run-id=7", "demo"), ("status", "--store=x"), ("status", "demo", "--run-id")):
        stderr = job.refused(b"usage", *args, code=2, env=empty)
        require(b"workflow description" not in stderr and USAGE not in stderr, f"{args} left the durable route")
        untouched(args)
    help_text = job.ok("status", "--help", env=empty)
    require(help_text.startswith(b"usage: noko workflow status --store ROOT --run-id ID\n"), "durable help")
    untouched("durable help")

    flow = job.path / "cwd" / "flow.json"
    flow.write_text(json.dumps(definition("flow", "durable output")))
    runs = str(job.path / "runs")
    started = job.call("run", "--store", runs, "--run-id", "7", str(flow), env=job.base)
    require(started.returncode == 0, f"durable run: {started.stderr[:400]!r}")
    durable = job.ok("status", "--store", runs, "--run-id", "7", env=absent)
    # odin/runhost/design.md fixes the durable prefix order. The reversed form still belongs to that reader.
    reversed_form = job.refused(b"usage", "status", "--run-id", "7", "--store", runs, code=2, env=empty)
    require(reversed_form == b"noko: workflow status: usage\n", f"reversed durable form left its route: {reversed_form!r}")
    untouched("durable status")
    return runs, durable


FILE_GRAPH = ('{"id":"simple","nodes":[{"id":"one","kind":"agent"},{"id":"two","kind":"agent"}],'
              '"steps":[{"id":"one","nodeId":"one"},{"id":"two","nodeId":"two"}],'
              '"transitions":[{"fromStepId":"one","target":{"kind":"local","toStepId":"two"}}]}')
FILE_LINE = b'{"entry":"one","steps":2,"transitions":1,"unreachable":[],"cyclic":[]}\n'
# The unversioned graph has no format, so both strict forms refuse it here.
STRICT_REFUSAL = b"noko: workflow: Schema Missing_Field None $.format@226\n"
# The hand-authored fan-out document and summary of odin/flowgraph/flowgraph_test.odin,
# kept in a file that shares the name of a catalog entry.
VERSIONED_GRAPH = ('{"format":"noko-local-v1","id":"demo","entryStepId":"start","nodes":[{"id":"seed","kind":"literal",'
                   '"text":"go"},{"id":"copy","kind":"pass"}],"steps":[{"id":"start","nodeId":"seed"},{"id":"each",'
                   '"nodeId":"copy"},{"id":"end","nodeId":"copy"}],"transitions":[{"fromStepId":"start","target":'
                   '{"kind":"fanout","targetStepId":"each","joinStepId":"end","fanoutDecl":{"items":["left","right"],'
                   '"concurrency":2}}}]}')
VERSIONED_LINE = (b'{"revision":"92adcf60b69a683b5297e90afec2a1f282a84e9e194e731266ea1086b939ef45",'
                  b'"instance":"0500ce6108b734086e9afc10c29f0fee91d881beb0781371c84644bbdab0608b","maxIssues":256,'
                  b'"entryStep":0,"nodeCount":2,"stepCount":3,"dependencyCount":2,"diagnosticCount":0}\n')
# Every form has its own expected result, so two equal failures cannot agree
# their way through the gate.
FILE_FORMS = (
    (("inspect", "linear.json"), 0, FILE_LINE, b""),
    (("inspect", "--file", "linear.json"), 1, b"", STRICT_REFUSAL),
    (("inspect", "--check-agent", "--file", "linear.json"), 1, b"", STRICT_REFUSAL),
    (("inspect", "--file", "demo"), 0, VERSIONED_LINE, b""),
    (("inspect", "--check-agent", "--file", "demo"), 0, VERSIONED_LINE, b""),
)


def file_results(job, env):
    for args, code, out, error in FILE_FORMS:
        done = job.call(*args, env=env)
        require(done.returncode == code and done.stdout == out and done.stderr == error, f"file form {args}: {done}")


def flowgraph_routes(job):
    empty = job.paths_env(job.path / "empty-config", job.path / "empty-store")
    (job.path / "cwd" / "linear.json").write_text(FILE_GRAPH)
    (job.path / "cwd" / "demo").write_text(VERSIONED_GRAPH)
    file_results(job, empty)
    usage = (("inspect",), ("inspect", "-x"), ("inspect", "--", "x"), ("inspect", "a", "b"),
             ("inspect", "--help"), ("inspect", "--file", "linear.json", "--output", "json"))
    cases = [(("inspect", "missing.json"), 1, b"noko: workflow: io\n")]
    cases += [(args, 2, b"noko: workflow: usage\n") for args in usage]
    for args, code, error in cases:
        done = job.call(*args, env=empty)
        require(done.returncode == code and done.stdout == b"" and done.stderr == error, f"{args}: {done}")
    require(not list((job.path / "empty-config").iterdir()) and not list((job.path / "empty-store").iterdir()),
            "a file route opened the catalog")
    # Positive control: a claimed read does open, and initializes nothing.
    job.refused(b"", "usage", "linear.json", env=empty)
    require(list((job.path / "empty-config").iterdir()), "the open detector sees no open")
    require(not (job.path / "empty-store" / "catalog.sqlite").exists() and
            not (job.path / "empty-config" / "catalog.authority").exists(), "a read initialized storage")


def lifecycle(job, runs, durable):
    first = definition("demo", "h\u00e9 \u2603 \"quoted\" \\ \n\t\u0001 " + SENTINEL)
    job.ok("catalog", "init")
    job.source("demo.json", first)
    job.source("other.json", definition("other", "second identity"))
    job.source("linear-src.json", definition("linear.json", "catalog topology", extra=True))
    # Flowplan admits no agent as the entry step, so a literal feeds it.
    job.source("bot.json", {"format": "noko-local-v1", "id": "bot", "entryStepId": "s",
                            "nodes": [{"id": "l", "kind": "literal", "text": "x"}, {"id": "n", "kind": "agent"}],
                            "steps": [{"id": "s", "nodeId": "l"}, {"id": "t", "nodeId": "n"}],
                            "transitions": [{"fromStepId": "s", "target": {"kind": "local", "toStepId": "t"}}]})
    snapshot = job.change("import", "demo", "demo.json")
    for ident, name in (("other", "other.json"), ("linear.json", "linear-src.json"), ("bot", "bot.json")):
        job.change("import", ident, name)

    # Coexistence with a file and a catalog entry of one name.
    # The same expected results as without a catalog.
    file_results(job, job.env)
    shared = job.ok("usage", "linear.json")
    require(job.ok("inspect", "linear.json", "--scope", "auto") == shared, "aliases differ")
    require(shared == canonical(authored(definition("linear.json", "catalog topology", extra=True)), pretty=True),
            "shared name did not read the catalog")

    tree, state = job.tree(), job.state()
    check_reads(job, first)
    require(job.tree() == tree and job.state() == state, "reads changed storage")

    # Stored content does not follow file edits.
    before = job.ok("usage", "demo")
    job.source("demo.json", definition("demo", "edited file"))
    require(job.ok("usage", "demo") == before, "a file edit changed the stored definition")

    # Toggle without revision or digest drift.
    active = job.evidence("demo")
    require(job.call("deactivate", "demo").returncode == 0, "deactivate")
    inactive = job.evidence("demo")
    require(inactive == dict(active, active=False), "toggle drifted")
    for args in (("usage", "demo"), ("inspect", "demo", "--scope", "auto"), ("usage", "demo", "--structure")):
        job.refused(b"inactive", *args)
    job.refused(b"not found", "usage", "demo", "--scope", "user")
    require(job.call("activate", "demo").returncode == 0 and job.evidence("demo") == active, "reactivation")

    # Update, delete and restore.
    updated = definition("demo", "updated " + SENTINEL, "tail two")
    job.source("next.json", updated)
    newer = job.change("update", "demo", "next.json", "--expected", snapshot)
    changed = job.evidence("demo")
    require(changed["revision"] == 2 and changed["digest"] != active["digest"], "update evidence")
    require(job.ok("usage", "demo", "--output", "json") == canonical(authored(updated)), "updated bytes")
    deleted = job.change("delete", "demo", "--expected", newer)
    for args in (("usage", "demo"), ("status", "demo"), ("inspect", "demo", "--structure")):
        job.refused(b"not found", *args)
    job.change("restore", "demo", snapshot, "--expected", deleted)
    restored = job.evidence("demo")
    require(restored["digest"] == active["digest"] and restored["revision"] == 4, "restore evidence")
    require(job.ok("usage", "demo") == canonical(authored(first), pretty=True), "restored bytes")

    check_damage(job)

    # Durable status needs no catalog and ignores a valid catalog decoy.
    absent = job.paths_env(job.path / "no-config", job.path / "no-store")
    require(job.ok("status", "--store", runs, "--run-id", "7", env=absent) == durable, "durable status")
    require(job.ok("status", "--store", runs, "--run-id", "7") == durable, "durable status with a catalog")
    # Reversed, truncated, attached, mixed and invalid durable forms beside a
    # valid catalog entry. None of them may reach the definition reader.
    reversed_form = job.refused(b"usage", "status", "--run-id", "7", "--store", runs, code=2)
    require(reversed_form == b"noko: workflow status: usage\n", f"reversed durable form left its route: {reversed_form!r}")
    tree, state = job.tree(), job.state()
    for args in (("demo", "--store", runs, "--run-id", "7"), ("--store", runs, "--run-id", "7", "demo"),
                 ("demo", "--store"), ("demo", "--run-id"), ("demo", f"--store={runs}"),
                 ("demo", "--run-id=7"), ("--store", runs), ("--run-id", "7", "--scope", "auto"),
                 ("demo", "--output", "json", "--store", runs)):
        done = job.call("status", *args)
        require(done.returncode == 2 and done.stdout == b"" and b"usage" in done.stderr
                and USAGE not in done.stderr and b"workflow description" not in done.stderr,
                f"durable form {args}: {done}")
    require(job.tree() == tree and job.state() == state, "durable forms touched the catalog")


def check_reads(job, first):
    want = authored(first)
    for alias in (("usage", "demo"), ("inspect", "demo", "--scope", "auto")):
        require(job.ok(*alias) == canonical(want, pretty=True), "text output")
        for form in ("json", "jsonl"):
            require(job.ok(*alias, "--output", form) == canonical(want), "compact output")
        require(job.ok(*alias, "--output=text", "--working-dir", "sub") == canonical(want, pretty=True), "relative dir")
        require(job.ok(*alias, "--working-dir", str(job.path / "home")) == canonical(want, pretty=True),
                "absolute dir")
    structure = {"id": "demo", "nodes": first["nodes"], "steps": first["steps"]}
    require(job.ok("usage", "demo", "--structure", "--output", "json") == canonical(structure), "structure")
    require(job.ok("usage", "demo", "--structure", "--node-patch", "{}", "--output", "json") == canonical(structure),
            "structure wins over a patch")
    empty = {"workflow": want, "nodePayloads": payloads(first)}
    require(job.ok("usage", "demo", "--node-patch", "{}", "--output", "json") == canonical(empty), "empty patch")
    expected = payloads(first)
    expected["n"].update(model="x", effort="high", executionBackend="codex-agent")
    expected["m"].update(agentSandbox="read-only")
    patch = json.dumps({"n": {"model": " x ", "effort": "high", "executionBackend": "codex-agent"},
                        "m": {"agentSandbox": "read-only"}})
    require(job.ok("usage", "demo", "--node-patch", patch) ==
            canonical({"workflow": want, "nodePayloads": expected}, pretty=True), "multi-node patch")
    require(job.ok("usage", "demo", "--output", "json") == canonical(want), "the patch persisted")

    for extra in (("--executable",), ("--host", "local", "--strict-host"), ("--host", "localhost"),
                  ("--strict-host",)):
        require(job.ok("usage", "demo", *extra, "--output", "json") == canonical(want), f"accepted {extra}")
    warning = b"warning: host inventory unavailable\n"
    require(job.ok("usage", "demo", "--host", "remote", "--output", "json", stderr=warning) == canonical(want),
            "remote warning")
    job.refused(b"host inventory unavailable", "usage", "demo", "--host", "remote", "--strict-host")
    job.refused(b"host inventory unavailable", "status", "demo", "--host", "remote", "--strict-host")
    job.refused(b"not executable offline", "usage", "bot", "--executable")
    job.refused(b"executable validation of a patch", "usage", "demo", "--executable", "--node-patch", patch)
    job.refused(b"sandbox patches are unsupported", "usage", "demo", "--node-patch", '{"n":{"sandbox":{}}}')
    job.refused(b"unknown node", "usage", "demo", "--node-patch", '{"n":{"model":"m"},"zz":{}}')
    for bad in ('{"n":{"model":null}}', '{"n":{"unknown":1}}', "{", '{"n":{"effort":"max"}}'):
        job.refused(USAGE, "usage", "demo", "--node-patch", bad, code=2)

    first_status, other = job.evidence("demo"), job.evidence("other")
    require(first_status["digest"] != other["digest"], "digests must differ by content")
    keys = {"active", "digest", "id", "name", "revision", "sourceKind", "sourcePackage", "sourceScope"}
    require(set(first_status) == keys, "status fields")
    require(job.ok("status", "demo") == canonical(first_status, pretty=True), "status text")
    for form in ("json", "jsonl"):
        require(job.ok("status", "demo", "--output", form) == canonical(first_status), f"status {form}")
    for scope in ("user", "project"):
        for verb in ("usage", "status"):
            job.refused(b"not found", verb, "demo", "--scope", scope)
        job.refused(b"not found", "inspect", "demo", "--scope", scope)
    job.refused(b"not found", "usage", "absent")


def check_damage(job):
    """Every damaged fixture is refused unchanged and succeeds once restored."""
    require(job.call("deactivate", "demo").returncode == 0, "deactivate before damage")
    good = job.ok("status", "demo")
    (ddl,), = job.sql("SELECT sql FROM sqlite_master WHERE name='activation_format'")
    (authority,), = job.sql("SELECT authority FROM activation_format")
    insert = "INSERT INTO activation_format(singleton,format,authority) VALUES(1,1,?)"
    sequence = job.status("demo")["revision"]
    where = " WHERE id='demo' AND seq=?"
    (content,), = job.sql("SELECT bytes FROM content" + where, (sequence,))
    (digest,), = job.sql("SELECT digest FROM history" + where, (sequence,))
    damages = (
        ((("DROP TABLE activation_format", ()),), ((ddl, ()), (insert, (authority,)))),
        ((("DELETE FROM activation_format", ()),), ((insert, (authority,)),)),
        ((("UPDATE activation_format SET authority=?", (b"\xff" * 16,)),),
         (("UPDATE activation_format SET authority=?", (authority,)),)),
        ((("UPDATE content SET bytes=?" + where, (b"{", sequence)),),
         (("UPDATE content SET bytes=?" + where, (content, sequence)),)),
        ((("UPDATE history SET digest=?" + where, (bytes(64), sequence)),),
         (("UPDATE history SET digest=?" + where, (digest, sequence)),)),
    )
    for break_it, mend_it in damages:
        for statement, values in break_it:
            job.sql(statement, values)
        tree = job.tree()
        for args in (("status", "demo"), ("usage", "demo")):
            job.refused(b"", *args)
        require(job.tree() == tree, f"a refused read changed damaged storage: {break_it}")
        for statement, values in mend_it:
            job.sql(statement, values)
        require(job.ok("status", "demo") == good, f"restored fixture still fails: {break_it}")
    require(job.call("activate", "demo").returncode == 0, "activate after damage")


def authorities(binary, stack):
    """Two private authorities with the same ID never read each other."""
    jobs = [Job(stack, binary), Job(stack, binary)]
    for job, text in zip(jobs, ("authority one", "authority two")):
        job.ok("catalog", "init")
        job.source("demo.json", definition("demo", text))
        job.change("import", "demo", "demo.json")
    one, two = jobs
    require(one.status("demo")["digest"] != two.status("demo")["digest"], "digests across authorities")
    for job, foreign in ((one, two), (two, one)):
        env = job.paths_env(foreign.path / "config", job.path / "store")
        done = job.call("usage", "demo", env=env)
        require(done.returncode == 1 and done.stdout == b"", f"foreign authority was read: {done}")


def processes():
    for mode, flags in check_modes.select((("debug", ["-debug"]), ("speed", ["-o:speed"]))):
        binary = RUN / f"noko-{mode}"
        run(f"build-noko-{mode}", ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", "odin/cmd/noko", "-vet",
                                   "-vet-packages:main,workflowdescription", *flags, f"-out:{binary}"])
        run(f"link-{mode}", ["python", "-B", "odin/catalog/check_link.py", binary])
        with ExitStack() as stack:
            job = Job(stack, binary)
            runs, durable = durable_and_syntax(job)
            flowgraph_routes(job)
            lifecycle(job, runs, durable)
            authorities(binary, stack)
        print(f"process scenario {mode}: ok", flush=True)


def main():
    os.chdir(ROOT)
    boundaries()
    lean()
    unit()
    layout_mutant()
    model()
    processes()
    print(f"workflow description gate ok, logs in {RUN}")


if __name__ == "__main__":
    main()
