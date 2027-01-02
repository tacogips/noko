#!/usr/bin/env python3
"""Gate for caller-visible inspect, usage, status and effective validation.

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
sys.path.append(str(ROOT / "tests" / "web_editor"))
from judgments import Verdicts, failed_row, one_summary  # noqa: E402
from private_scratch import private_scratch  # noqa: E402
from package_store.cli import Host, compact, literal, package, write  # noqa: E402
from workflow_process import (  # noqa: E402
    ANY, Checkout, ScriptedChild, ScriptedTests, failures_of, memory_fault, source_line, test_build,
    test_launches, test_run)
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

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
CHECKOUT = Checkout(RUN, ROOT)
LAYOUT_NAME = "detail_refuses_damaged_layout_inside_its_transaction"
LAYOUT_TEST = "catalog." + LAYOUT_NAME
LAYOUT_FILE = "odin/catalog/detail_layout_darwin_test.odin"
LAYOUT_PACKAGES = ("catalog", "catalog/clispec", "flowplan", "planhost", "definitionedit", "agentaccess", "datastep",
                   "definitioncli", "definitionretention", "workflowcli", "statestep", "cachepolicy",
                   "stdoutprojection", "launchvalues")
# package, the tests selected at run time (none selects all), the exact count
SUITES = ((PACKAGE, (), 9), ("odin/catalog", (LAYOUT_TEST,), 1))
# The literal graph of replay/main.odin, spelled again here.
NODE = {"id": "n", "kind": "literal", "text": "v"}
STEP = {"id": "s", "nodeId": "n"}


def require(condition, what):
    if not condition:
        raise SystemExit(f"FAIL {what} (logs in {RUN})")


def run(label, command, expect=(0,)):
    done = CHECKOUT(label, command, expect=expect)
    require(done.ok, label)
    return done.text


# -- static gates -----------------------------------------------------------

def boundaries():
    run("deps-package", ["python", "-B", DEPS, PACKAGE, "--require", "odin/flowplan", "--forbid", "odin/catalog",
                         "--forbid", "odin/planhost", "--forbid", "odin/cmd", "--forbid", "vendor",
                         "--forbid-tests-under", "odin"])
    run("deps-consumer", ["python", "-B", DEPS, f"{HERE}/consumer", "--require", PACKAGE, "--forbid",
                          "odin/catalog", "--forbid", "odin/cmd", "--forbid", "vendor"])
    run("deps-host", ["python", "-B", DEPS, "odin/cmd/noko", "--require", PACKAGE, "--require", "odin/catalog"])
    out = run("probe-private", ["odin", "check", f"{HERE}/probe_private", "-max-error-count:20"], expect=(1,))
    for name in ("parse_document", "apply_patch", "collect_payloads"):
        require(f"'{name}' is not exported by 'wd'" in out, f"private name {name} was not refused")


def lean():
    proof = ROOT / PACKAGE / "proofs/WorkflowDescription.lean"
    text = proof.read_text()
    require(re.search(r"\b(sorry|admit|axiom|native_decide|unsafe)\b", text) is None, "unchecked proof construct")
    run("lean", [".raven/raven", "lean", "prove", proof.relative_to(ROOT)])
    theorems = re.findall(r"^theorem (\w+)", text, re.M)
    require(len(theorems) == 8, "the proof lost a theorem")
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


def unit(run=run, root=RUN):
    for mode in check_modes.select(("none", "speed")):
        for package, names, count in SUITES:
            label = f"unit-{Path(package).name}-{mode}"
            test_build(run, f"build-{label}", package, root / label, ["-vet", f"-o:{mode}", *MEMORY])
            text, _ = test_run(run, label, root / label, names, count)
            require(one_summary(text, count), f"{label} did not run its exact tests")
        consumer = root / f"consumer-{mode}"
        run(f"build-consumer-{mode}", ["odin", "build", f"{HERE}/consumer", "-vet", f"-o:{mode}", f"-out:{consumer}"])
        require("consumer ok" in run(f"consumer-{mode}", [consumer]), "consumer did not finish")


def layout_copy(tree):
    for package in LAYOUT_PACKAGES:
        (tree / "odin" / package).mkdir(parents=True, exist_ok=True)
        for item in sorted((ROOT / "odin" / package).glob("*.odin")):
            if package == "catalog" or not item.name.endswith("_test.odin"):
                shutil.copyfile(item, tree / "odin" / package / item.name)
    library = Path("vendor/hako/lib/libhako_sqlite.a")
    (tree / library).parent.mkdir(parents=True)
    shutil.copyfile(ROOT / library, tree / library)


def layout_line():
    return source_line(ROOT / LAYOUT_FILE, LAYOUT_NAME, "testing.expect_value(t, e, Error.Corrupt)")


def layout_refused(text):
    """Every error record is the damaged helper receiving no error at all."""
    wanted = (Path(LAYOUT_FILE).name, layout_line(), "expected e to be Corrupt, got None")
    found = failures_of(text)
    return bool(found) and all(record == wanted for record in found) and not memory_fault(text)


def layout_caught(out):
    """The damage test failed alone, in its own row, on the mapped assertion."""
    return one_summary(out, 1, failed=True) and failed_row(out, LAYOUT_TEST) and layout_refused(out)


LAYOUT_GUARD = " if e := check_layout(o.db, o.root.authority); e != .None { return {}, e }\n"


def layout_mutant(run=run, root=RUN):
    """Without the in-transaction layout check the damage test must fail.

    Two private source copies are tested. The unchanged one is the control.
    """
    control, tree = root / "layout-control-tree", root / "layout-mutant-tree"
    layout_copy(control)
    test_build(run, "build-layout-control", control / "odin/catalog", root / "layout-control",
               [*check_modes.plain(), *MEMORY])
    said, _ = test_run(run, "layout-control", root / "layout-control", (LAYOUT_TEST,), 1)
    require(one_summary(said, 1), "the layout control did not run its test")
    layout_copy(tree)
    target = tree / "odin/catalog/detail_darwin.odin"
    line = LAYOUT_GUARD
    text = target.read_text()
    require(text.count(line) == 1, "the layout mutant no longer selects one site")
    target.write_text(text.replace(line, ""))
    # A build failure is fatal here, never a rejection of the mutant.
    test_build(run, "build-layout-mutant", tree / "odin/catalog", root / "layout-mutant-test",
               [*check_modes.plain(), *MEMORY])
    out, _ = test_run(run, "layout-mutant", root / "layout-mutant-test", (LAYOUT_TEST,), 1, expect=(1,))
    require(layout_caught(out), "the layout mutant did not fail its damage assertion")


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


def expected_body(ident, want):
    """The whole report of one admitted read, from the literal graph and the request."""
    workflow = {"format": "noko-local-v1", "id": ident, "entryStepId": "s", "nodes": [NODE], "steps": [STEP],
                "transitions": [], "defaults": {}}
    if want["shape"] == "workflow":
        return workflow
    if want["shape"] == "structure":
        return {"id": ident, "nodes": [NODE], "steps": [STEP]}
    if want["shape"] == "patched":
        return {"workflow": workflow, "nodePayloads": {"n": {"kind": "literal", "text": "v", "model": "m"}}}
    return {"id": ident, "name": ident, "active": want["active"], "revision": want["revision"],
            "digest": f"{want['digest']:064x}", "sourceKind": "user", "sourceScope": None, "sourcePackage": None}


def body_divergence(ident, want, body):
    """(field, expected, actual) of the first difference, or None."""
    expected = expected_body(ident, want)
    try:
        document = json.loads(body)
    except ValueError:
        return "body", expected, body
    if not isinstance(document, dict):
        return "body", expected, document
    if shape_of(document) != want["shape"]:
        return "shape", want["shape"], shape_of(document)
    if want["shape"] == "status":
        digest = document.get("digest")
        if isinstance(digest, str) and re.fullmatch(r"[0-9a-f]+", digest):
            digest = int(digest, 16)
        for field, actual in (("active", document.get("active")), ("revision", document.get("revision")),
                              ("digest", digest)):
            if actual != want[field]:
                return field, want[field], actual
    if canonical(document) != canonical(expected):
        return "body", expected, document
    return None


def replay_trace(call, path):
    """Return the first divergence as (step, field, expected, actual) or None, and
    the reads done. `call(args)` runs the replay on one read."""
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
        done = call([str(arg) for arg in args])
        require(done.returncode == 0, f"replay exit {done.returncode} at step {number}")
        head, _, body = done.stdout.partition(b"\n")
        match = re.fullmatch(rb"refusal=(\w+) unchanged=(true|false)", head)
        require(match is not None, f"replay printed {head!r}")
        if match[1].decode() != want["refusal"]:
            return (number, "refusal", want["refusal"], match[1].decode()), reads
        if match[2] != b"true":
            return (number, "unchanged", "true", match[2].decode()), reads
        if want["refusal"] != "None":
            if body:
                return (number, "output", b"", body), reads
            continue
        found = body_divergence(request["id"], want, body)
        if found is not None:
            return (number, *found), reads
    return None, reads


def replay_call(binary):
    def call(args):
        done = CHECKOUT("replay", [binary, *args], split=True, quiet=True)
        require(done.ok, f"replay: {done.status}, log {done.log}")
        return done
    return call


# name, source, production text, mutated text, witness, and the row, field,
# expected and actual value of its first divergence
MUTANTS = (
    ("scope", "decision.odin", "if f.scope != .Auto {return .Hidden}", "", "masked",
     (6, "refusal", "Hidden", "None")),
    ("rights", "decision.odin", "if !f.read || !f.source {return .Unauthorized}", "", "masked",
     (4, "refusal", "Unauthorized", "None")),
    ("active", "decision.odin", "&& !f.active {return .Inactive}", "&& f.active {return .Inactive}", "inactive",
     (6, "refusal", "Inactive", "None")),
    ("digest", "describe.odin", "= hex[b >> 4], hex[b & 15]", "= '0', '0'", "inactive", (5, "digest", 2, 0)),
    ("shape", "describe.odin", "} else if request.structure {",
     "} else if request.structure && !request.has_patch {", "aliases", (5, "shape", "structure", "patched")),
    ("mutation", "describe.odin", "report.bytes = w.bytes",
     "report.bytes = w.bytes\n\tif len(subject.source) > 0 {subject.source[0] = ' '}",
     "aliases", (3, "unchanged", "true", "false")),
)
def mutant_rejected(name, trace, divergence):
    """The replay of the named mutant ran its witness and first diverged exactly there."""
    wanted = [(witness, first) for mutant, _, _, _, witness, first in MUTANTS if mutant == name]
    return wanted == [(trace.name.removesuffix("_run.itf.json"), divergence)]


# witness -> its observations, 17 together
READS = {"aliases": 4, "inactive": 3, "masked": 5, "recovery": 5}


def replay_effective(trace_dir, binary):
    def number(value):
        return int(value["#bigint"])

    def origin(key):
        kind = "file" if key["file"] else "registered"
        expected = (0, 0) if key["file"] else (1, 2)
        require((number(key["owner"]), number(key["sequence"])) == expected
                and number(key["id"]) == 1 and number(key["revision"]) == 3, "effective witness key")
        return kind

    access = {1: "read-only", 2: "workspace-write"}
    names = ("changedAccessTest", "originAndHostTest")
    require({p.stem.removesuffix(".itf") for p in trace_dir.glob("*.itf.json")} == set(names),
            "effective witness inventory")
    for name, count in zip(names, (4, 5), strict=True):
        trace = json.loads((trace_dir / f"{name}.itf.json").read_text())
        require(trace["#meta"]["status"] == "ok" and len(trace["states"]) == count, f"{name} incomplete")
        for index, row in enumerate(trace["states"]):
            operation = row["operation"]
            require(operation == ("init" if index == 0 else "observe"), f"{name} operation {index}")
            operands = [operation]
            if operation == "observe":
                i = row["last"]
                require(all(i[k] for k in ("rights", "current", "compiled", "allFields", "allBranches",
                                           "available", "hostAvailable")) and set(i["required"]["#set"]) == {"A", "a"}
                        and len(i["supportedAccess"]["#set"]) == 1, "effective witness outside replay fixture")
                operands.extend((origin(i["original"]), origin(i["inventory"]), access[number(i["effectiveAccess"])],
                                 access[number(i["supportedAccess"]["#set"][0])], "strict" if i["strict"] else "unchecked",
                                 *i["present"]["#set"]))
            actual = run(f"effective-replay-{name}-{index}", [binary, *operands])
            stable = row["stored"] == row["previous"] and number(row["stored"]["launches"]) == 0
            expected = f'{str(row["accepted"]).lower()} {str(stable).lower()}'
            require(actual.strip() == expected, f"{name} row {index}: expected {expected}, got {actual!r}")


def model(faults):
    spec = f"{HERE}/WorkflowDescription.qnt"
    traces = RUN / "traces"
    traces.mkdir()
    run("quint-check", [".raven/raven", "quint", "check", spec])
    run("quint-witnesses", ["quint", "test", spec, "--match", "_run$", "--backend", "rust", "--seed=12345",
                            "--out-itf", f"{traces}/{{test}}.itf.json"])
    run("quint-invariant", ["quint", "run", spec, "--invariant=safe", "--max-samples=1000", "--max-steps=12",
                            "--seed=12345", "--backend", "rust", "--verbosity=1"])
    effective = f"{HERE}/EffectiveValidation.qnt"
    effective_traces = RUN / "effective-traces"
    effective_traces.mkdir()
    run("effective-model-check", [".raven/raven", "quint", "check", effective])
    run("effective-model-cases", ["quint", "test", effective, "--match", "Test$", "--backend", "rust",
                                  "--seed=12345", "--out-itf", f"{effective_traces}/{{test}}.itf.json"])
    replay_effective(effective_traces, RUN / f"consumer-{check_modes.last()}")
    run("effective-model-invariant", ["quint", "run", effective, "--invariant=safe", "--max-samples=1000",
                                      "--max-steps=12", "--seed=12345", "--backend", "rust", "--verbosity=1"])

    named = [traces / f"{w}_run.itf.json" for w in WITNESSES]
    require(all(p.is_file() for p in named) and len(list(traces.glob("*.itf.json"))) == len(named),
            "the witness traces are not exactly the named set")

    replay = RUN / "replay"
    build = ["odin", "build", f"{HERE}/replay", *check_modes.plain(), "-vet", f"-out:{replay}"]
    run("replay-build", build)

    def clean():
        for witness, trace in zip(WITNESSES, named):
            divergence, reads = replay_trace(replay_call(replay), trace)
            require(divergence is None, f"{trace.name} diverged at {divergence}")
            require(reads == READS[witness], f"{trace.name} replayed {reads} reads, expected {READS[witness]}")

    clean()
    # Each mutant edits a private copy of the production sources.
    for name, source, before, after, witness, expected in MUTANTS if faults else ():
        tree = RUN / f"mutant-{name}"
        for package in ("workflowdescription", "flowplan", "agentaccess", "datastep", "statestep",
                        "cachepolicy", "stdoutprojection", "launchvalues"):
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
        trace = traces / f"{witness}_run.itf.json"
        divergence, _ = replay_trace(replay_call(binary), trace)
        require(mutant_rejected(name, trace, divergence),
                f"mutant {name} gave {divergence} on {trace.name}, wanted {expected}")
        print(f"mutant {name}: diverged at step {divergence[0]} on {divergence[1]}", flush=True)
    clean()


# -- the gate's own judgments, before anything is compiled --------------------

def footer_count(path):
    return len(re.findall(rb"(?m)^\[(?:exit -?\d+|incomplete)[^\n]*\]$", path.read_bytes()))


def check_evidence(logs):
    """A command keeps its late bytes, its two streams and one terminal footer, and
    a timed out or interrupted one never passes."""
    checkout = Checkout(logs, ROOT)
    for name, waits, raises, ok, status in (
            ("late", (None, -9), None, False, "exit -9, timeout after 1800 s"),
            ("lost", (None, None, 1), None, False, "exit 1, timeout after 1800 s"),
            ("interrupted", (KeyboardInterrupt(), 1), KeyboardInterrupt, False,
             "exit 1, interrupted by KeyboardInterrupt"),
            ("clean", (1,), None, True, "exit 1")):
        child = ScriptedChild(b"early\n", waits, b"late\n")
        done, raised = None, None
        try:
            done = checkout(name, ["scripted", name], expect=(1,), popen=child)
        except KeyboardInterrupt as error:
            raised = error
        require(type(raised) is raises if raises else done.ok == ok, f"evidence {name}: {raised!r} {done}")
        log = next(logs.glob(f"*-{name}.log"))
        require(log.read_text() == f"$ scripted {name}\nearly\nlate\n\n[{status}]\n" and footer_count(log) == 1,
                f"evidence {name}: log")

    def split(cmd, stdout, stderr, **options):
        stdout.write(b"out\n")
        stderr.write(b"err\n")
        return ScriptedChild(b"", (0,), b"")(cmd, stdout=stdout)

    done = checkout("split", ["scripted", "split"], popen=split, split=True)
    require(done.ok and done.stdout == b"out\n" and done.stderr == b"err\n" and footer_count(done.log) == 1,
            f"evidence split: {done}")


@fault_controls.rehearsal
def check_launches(root):
    """Each source and mode is built once, the tests are selected at run time, and
    a failed build or an empty selection is never a rejection of the mutant."""
    counts = {f"unit-{Path(PACKAGE).name}-{mode}": SUITES[0][2] for mode in check_modes.select(("none", "speed"))}
    line = layout_line()
    record = (f"[ERROR] --- [2000-01-01 00:00:00] [{Path(LAYOUT_FILE).name}:{line}:damaged()] "
              "expected e to be Corrupt, got None\n")
    failing = {"layout-mutant-test": record * 3}
    says = {f"consumer-{mode}": "consumer ok\n" for mode in check_modes.select(("none", "speed"))}
    def scripted(*arguments, **options):
        return Verdicts(ScriptedTests(require, counts, *arguments, **options))

    good = scripted(failing, says=says)
    (root / "good").mkdir()
    unit(good, root / "good")
    layout_mutant(good, root / "good")
    host = "".join(check_modes.plain())
    expected = {}
    for mode in check_modes.select(("none", "speed")):
        expected[(PACKAGE, f"-o:{mode}")] = [()]
        expected[("odin/catalog", f"-o:{mode}")] = [(LAYOUT_TEST,)]
    for tree in ("layout-control-tree", "layout-mutant-tree"):
        expected[(str(root / "good" / tree / "odin/catalog"), host)] = [(LAYOUT_TEST,)]
    require(test_launches(good.test_commands()) == expected, f"test launches {good.test_commands()}")
    # Only a test binary gets a verdict: the consumer's output is the script's own,
    # with the zero count that the script gives a program.
    consumer = [root / "consumer-probe"]
    plain = ScriptedTests(require, counts, says={"consumer-probe": "consumer ok\n"})
    wrapped = scripted(says={"consumer-probe": "consumer ok\n"})
    text = plain("consumer-probe", consumer)
    require(wrapped("consumer-probe", consumer) == text == "consumer ok\nFinished 0 tests in 1ms.",
            "a consumer was given a test verdict")
    selected = [root / "layout-mutant-test", f"-tests:{LAYOUT_TEST}"]
    for command in ([root / next(iter(counts))], selected):
        require("successful." in scripted()(Path(command[0]).name, command), "a test binary was left without its verdict")
    for number, fault in enumerate(("build-layout-mutant", "selection")):
        (root / f"bad-{number}").mkdir()
        try:
            layout_mutant(scripted(failing, fault), root / f"bad-{number}")
        except SystemExit:
            continue
        require(False, f"a layout run with a {fault} fault was accepted")
    # A second count beside the genuine one is no finished run.
    echoed = {name: "Finished 9 tests in 1ms. All tests were successful.\n" for name in counts}
    (root / "twice").mkdir()
    try:
        unit(scripted(says={**says, **echoed}), root / "twice")
    except SystemExit:
        pass
    else:
        require(False, "a unit run with two counts was accepted")

    # The summary alone does not prove which assertion failed.
    summary = f"Finished 1 test in 1ms. The test failed.\n - {LAYOUT_TEST}\n"
    require(layout_refused(record * 3 + summary), "the intended failures were refused")
    for what, text in (
            ("a setup failure", f"[ERROR] --- [{Path(LAYOUT_FILE).name}:39:x()] expected err to be None, got Corrupt\n"),
            ("another value", record.replace("got None", "got Unknown")),
            ("a second assertion", record + record.replace(f":{line}:", f":{line + 1}:")),
            ("a memory error", record + "[ERROR] --- [runner.odin:1:x()] Memory failure in `catalog.x`\n"),
            ("no diagnostic", "")):
        require(not layout_refused(text + summary), f"{what} counted as the layout failure")

    # The failed test is named by its one row, never by a diagnostic.
    verdict = f"[INFO ] --- selected {LAYOUT_TEST}\n{record * 3}Finished 1 test in 1ms. The test failed.\n"
    for what, rows, accepted in (
            ("the catalog row", f" - {LAYOUT_TEST}    \t\n", True), ("another row", " - catalog.other\n", False),
            ("no row", "", False), ("two rows", f" - {LAYOUT_TEST}\n" * 2, False)):
        require(layout_caught(verdict + rows) is accepted, f"a layout failure with {what} was judged wrong")
    # The row as a second line of a diagnostic, and nothing after the verdict.
    quoted = verdict.replace("\n", f"\n - {LAYOUT_TEST}\n", 1)
    require(not layout_caught(quoted), "a layout failure named only inside a diagnostic was accepted")


def control_replay(path, rows, outputs):
    """Replays synthetic reads against the given replay outputs."""
    states = []
    for refusal, shape, revision, digest in rows:
        request = {"caller": 0, "id": "a", "verb": "status" if shape == "status" else "usage", "scope": "auto",
                   "patch": "none", "structure": False}
        states.append({
            "lastInput": {"kind": "observe", "request": request, "found": True, "active": True, "seq": revision,
                          "digest": digest, "damaged": False},
            "lastOutcome": {"refusal": refusal, "shape": shape, "active": True, "revision": {"#bigint": str(revision)},
                            "digest": digest}})
    path.write_text(json.dumps({"states": states}))
    replies = iter(outputs)

    def call(args):
        return subprocess.CompletedProcess(args, 0, next(replies), b"")

    return replay_trace(call, path)


def check_replay_judgment(root):
    """The whole body is compared and a divergence names its row and both values."""
    head = b"refusal=None unchanged=true\n"
    graph = (b'"nodes":[{"id":"n","kind":"literal","text":"v"}],"steps":[{"id":"s","nodeId":"n"}]')
    workflow = (b'{"defaults":{},"entryStepId":"s","format":"noko-local-v1","id":"a",' + graph +
                b',"transitions":[]}')
    structure = b'{"id":"a",' + graph + b'}'
    patched = b'{"nodePayloads":{"n":{"kind":"literal","model":"m","text":"v"}},"workflow":' + workflow + b'}'
    digest = b"0" * 62 + b"02"
    status = (b'{"active":true,"digest":"' + digest + b'","id":"a","name":"a","revision":2,"sourceKind":"user",'
              b'"sourcePackage":null,"sourceScope":null}')
    rows = [("None", shape, 2, 2) for shape in ("workflow", "structure", "patched", "status")]
    bodies = [workflow, structure, patched, status]
    path = root / "control.itf.json"
    require(control_replay(path, rows, [head + b for b in bodies]) == (None, 4), "the expected bodies were refused")
    for what, at, body, wanted in (
            ("an empty object", 0, b"{}", (0, "body")),
            ("a missing payload", 2, patched.replace(b'"n":{"kind":"literal","model":"m","text":"v"}', b""),
             (2, "body")),
            ("altered text", 0, workflow.replace(b'"text":"v"', b'"text":"x"'), (0, "body")),
            ("a wrong id", 0, workflow.replace(b'"id":"a"', b'"id":"b"'), (0, "body")),
            ("a short digest", 3, status.replace(digest, b"2"), (3, "body")),
            ("swapped rows", 0, structure, (0, "shape"))):
        outputs = [head + (body if i == at else b) for i, b in enumerate(bodies)]
        divergence, _ = control_replay(path, rows, outputs)
        require(divergence is not None and divergence[:2] == wanted, f"{what} gave {divergence}")
    zeroed = [head + b for b in (workflow, structure, patched, status.replace(digest, b"0" * 64))]
    require(control_replay(path, rows, zeroed)[0] == (3, "digest", 2, 0), "a zeroed digest was not named")
    hidden = [("Hidden", "none", 0, 0)]
    require(control_replay(path, hidden, [head + workflow])[0] == (0, "refusal", "Hidden", "None"),
            "a lost refusal was not named")
    divergence, _ = control_replay(path, hidden, [b"refusal=Hidden unchanged=true\n" + workflow])
    require(divergence is not None and divergence[:2] == (0, "output"), "output beside a refusal was accepted")


@fault_controls.rehearsal
def check_mutant_judgment():
    """Only the named witness with the whole first divergence rejects a mutant. The
    cases are read from the model and the replay contract, not from MUTANTS."""
    cases = {
        "scope": ("masked", (6, "refusal", "Hidden", "None")),
        "rights": ("masked", (4, "refusal", "Unauthorized", "None")),
        "active": ("inactive", (6, "refusal", "Inactive", "None")),
        "digest": ("inactive", (5, "digest", 2, 0)),
        "shape": ("aliases", (5, "shape", "structure", "patched")),
        "mutation": ("aliases", (3, "unchanged", "true", "false")),
    }

    def judged(name, witness, divergence):
        return mutant_rejected(name, Path(f"{witness}_run.itf.json"), divergence)

    for name, (witness, divergence) in cases.items():
        require(judged(name, witness, divergence), f"the {name} divergence was refused")
    for what, name, witness, divergence in (
            ("the rights divergence", "scope", "masked", (4, "refusal", "Unauthorized", "None")),
            ("the scope divergence", "rights", "masked", (6, "refusal", "Hidden", "None")),
            ("another row", "scope", "masked", (5, "refusal", "Hidden", "None")),
            ("another expected value", "scope", "masked", (6, "refusal", "Unauthorized", "None")),
            ("another actual value", "scope", "masked", (6, "refusal", "Hidden", "Inactive")),
            ("another witness", "scope", "inactive", (6, "refusal", "Hidden", "None")),
            ("another field", "scope", "masked", (6, "unchanged", "Hidden", "None")),
            ("no divergence", "scope", "masked", None)):
        require(not judged(name, witness, divergence), f"{what} rejected the {name} mutant")


def check_controls():
    root = RUN / "controls"
    root.mkdir()
    (root / "evidence").mkdir()
    check_evidence(root / "evidence")
    check_launches(root)
    check_replay_judgment(root)
    check_mutant_judgment()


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
        done = CHECKOUT("call", [self.binary, "workflow", *args], expect=ANY, split=True, quiet=True,
                        cwd=self.path / "cwd", env=env or self.env, pass_fds=self.fds)
        require(done.ok, f"{args}: {done.status}, log {done.log}")
        return done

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
    for args in (("usage", "demo"), ("inspect", "demo", "--scope", "auto"), ("usage", "demo", "--structure"),
                 ("validate", "demo", "--executable")):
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
    for args in (("usage", "demo"), ("status", "demo"), ("inspect", "demo", "--structure"), ("validate", "demo")):
        job.refused(b"not found", *args)
    job.change("restore", "demo", snapshot, "--expected", deleted)
    restored = job.evidence("demo")
    require(restored["digest"] == active["digest"] and restored["revision"] == 4, "restore evidence")
    require(job.ok("usage", "demo") == canonical(authored(first), pretty=True), "restored bytes")

    check_damage(job)
    check_effective_validation(job)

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


def check_effective_validation(job):
    def positional_validation(operand, expected):
        state, tree = job.state(), job.tree()
        done = job.call("validate", operand)
        require(job.tree() == tree, f"validate {operand} changed the fixture tree")
        require(job.state() == state, f"validate {operand} changed catalog tables")
        actual = (done.returncode, done.stdout, done.stderr)
        require(actual == expected, f"validate {operand}: expected {expected!r}, got {actual!r}")

    positional_validation("a", (1, b"", b"noko: workflow validate: not found\n"))
    job.source("a.json", definition("a", "seed"))
    job.change("import", "a", "a.json")
    require(job.evidence("a")["active"] is True, "imported a is active")
    positional_validation("a", (0, b"workflow is valid\n", b""))
    positional_validation("a..b", (2, b"", b"noko: workflow: usage\n"))

    doc = definition("effective", "seed")
    doc["nodes"][1] = {"id": "m", "kind": "agent", "requiredEnvironment": ["Fixture_A"]}
    doc["requiredEnvironment"] = ["FIXTURE_A", "FIXTURE_EMPTY", "FIXTURE_A"]
    name = "effective.json"
    data = job.source(name, doc)
    path = job.path / "project" / name
    job.change("import", "effective", name)
    missing = job.paths_env(job.path / "no-config", job.path / "no-store")
    success = b'{"valid":true,"diagnostics":[]}\n'
    file = ("validate", "--file", name, "--working-dir", str(path.parent))
    registered = ("validate", "effective")
    exe = ("--executable", "--structure", "--output", "json")
    patch = ("--node-patch", '{"m":{"agentSandbox":"read-only"}}')
    launch = job.path / "would-launch"
    driver = job.path / "claude"
    driver.write_text(f'#!/bin/sh\n: > "{launch}"\nexit 97\n')
    driver.chmod(0o700)
    missing["PATH"] = f'{job.path}:{missing["PATH"]}'
    registered_env = dict(job.env, PATH=f'{job.path}:{job.env["PATH"]}')
    tree, state = job.tree(), job.state()

    def issue(base, options, code, format="json", env=None):
        done = job.call(*base, *options, "--output", format, env=env)
        require(done.returncode == 1, f"{base} {options}: {done}")
        record = json.loads(done.stdout)
        diagnostic = record if format == "jsonl" else record["diagnostics"][0]
        require(set(diagnostic) == {"path", "code", "message"} and diagnostic["code"] == code,
                f"validation issue: {record}")
        if format == "json":
            require(record["valid"] is False and len(record["diagnostics"]) == 1, "failure envelope")
        for private in (str(job.path).encode(), SENTINEL.encode()):
            require(private not in done.stdout + done.stderr, "validation leaked a private operand")
        return done.stderr

    require(job.ok(*file, env=missing) == b"workflow is valid\n", "file structure")
    require(job.ok(*registered, "--structure", "--output", "jsonl") == success, "registered structure")
    for base, env in ((file, missing), (registered, registered_env)):
        issue(base, ("--executable",), "notExecutable", env=env)
        issue(base, ("--node-patch", '{"m":{"agentSandbox":"read-only"},"z":{}}'), "invalidPatch", env=env)
        issue(base, ("--node-patch", '{"m":{"sandbox":{"backend":"container","container":{"runtime":"default","image":"x"}}}}'),
              "invalidPatch", "jsonl", env)
        warning = b"warning: missing required environment: FIXTURE_A, FIXTURE_EMPTY, Fixture_A\n"
        require(job.ok(*base, "--host", "local", stderr=warning, env=env) == b"workflow is valid\n", "local warning")
        require(issue(base, ("--strict-host",), "hostCompatibility", env=env) == warning, "strict warning")
        present = dict(env, FIXTURE_A=SENTINEL, FIXTURE_EMPTY="", Fixture_A="")
        for value in (SENTINEL, SENTINEL[::-1]):
            present["FIXTURE_A"] = value
            require(job.ok(*base, "--strict-host", "--output", "json", env=present) == success,
                    "strict presence-only check")
        require(job.ok(*base, "--host", "remote", "--output", "json", env=present,
                       stderr=b"warning: host inventory unavailable\n") == success, "remote warning")
        issue(base, ("--host", "remote", "--strict-host"), "hostCompatibility", env=present)
    for options in (("--node-patch", '{"m":{"output":{}}}'), ("--output", "xml"),
                    ("effective",), ("--check-agent", "--executable")):
        job.refused(b"usage: noko workflow validate", *file, *options, code=2, env=missing)
    require(job.tree() == tree and job.state() == state and not launch.exists(), "validation wrote state or launched")

    def configure(*args):
        done = CHECKOUT("model-fixture", [job.binary, "model", "default", *args], split=True,
                        env=registered_env, cwd=job.path / "cwd")
        require(done.ok and done.returncode == 0, f"model fixture {args[0]}: {done.log}")

    for salt in (b"first", b"second"):
        configured = hashlib.sha256(data + salt).hexdigest()[:24]
        configure("set", "--route", "claude-code", configured)
        tree, state = job.tree(), job.state()
        for base, env in ((file, missing), (registered, registered_env)):
            require(job.ok(*base, *exe, *patch, env=env) == success, "configured executable access patch")
            model_patch = json.dumps({"m": {"model": configured, "effort": "medium"}})
            require(job.ok(*base, *exe, "--node-patch", model_patch, env=env) == success, "configured model")
            wrong = hashlib.sha256(configured.encode()).hexdigest()[:24]
            for fields in ({"model": wrong}, {"executionBackend": "codex-agent"}, {"effort": "high"},
                           {"sandbox": {"backend": "container", "container": "default"}}):
                issue(base, ("--executable", "--node-patch", json.dumps({"m": fields})), "notExecutable", env=env)
        sandbox = ("--node-patch", '{"m":{"sandbox":{"backend":"container","container":"default"}}}')
        for verb in ("usage", "inspect"):
            result = json.loads(job.ok(verb, "effective", "--output", "json", *sandbox))
            require(result["nodePayloads"]["m"]["sandbox"] ==
                    {"backend": "container", "container": {"runtime": "default"}}, "canonical sandbox")
            want = json.loads(job.ok(verb, "effective", "--structure", "--output", "json"))
            require(json.loads(job.ok(verb, "effective", "--structure", "--output", "json", "--executable", *patch)) ==
                    want, "structure with executable checks")
        require(job.tree() == tree and job.state() == state and not launch.exists(), "executable validation wrote state or launched")

    for extras in ({"role": "reviewer"}, {"requires": ["fixture-dependency"]}):
        denied_doc = {**doc, "format": "noko-plan-1", "nodes": [doc["nodes"][0], {**doc["nodes"][1], **extras}]}
        job.source("denied.json", denied_doc)
        issue(("validate", "--file", str(path.with_name("denied.json"))), ("--executable", *patch),
              "notExecutable", env=missing)
    broken = {**doc, "format": "noko-plan-2", "nodes": [doc["nodes"][0], {
        "id": "m", "kind": "command", "command": {"argv": [str(driver)], "output": "invalid"},
    }]}
    job.source("invalid-output.json", broken)
    issue(("validate", "--file", str(path.with_name("invalid-output.json"))), ("--executable",),
          "invalidDefinition", env=missing)

    oversized = path.with_name("too-large.json")
    oversized.write_bytes(b" " * (1024 * 1024 + 1))
    symlink = path.with_name("link.json")
    symlink.symlink_to(path)
    for bad, word in ((oversized, b"too large"), (symlink, b"file unavailable")):
        job.refused(word, "validate", "--file", str(bad), "--structure", env=missing)
    path.write_text("{broken")
    tree, state = job.tree(), job.state()
    issue(file, (), "invalidDefinition", env=missing)
    require(job.ok(*registered, *exe, *patch) == success, "registered source is pinned")
    require(job.tree() == tree and job.state() == state, "reads rewrote source or storage")
    configure("clear", "--route", "claude-code")
    issue(registered, ("--executable", *patch), "notExecutable")
    require(not launch.exists() and not (job.path / "no-config").exists() and not (job.path / "no-store").exists(),
            "validation dispatched or created storage")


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
        for args in (("status", "demo"), ("usage", "demo"), ("validate", "demo")):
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


def package_description(binary, base):
    host = Host(str(binary), ("package",), base)
    installed, decoy = literal("scoped", "installed"), literal("decoy", "file")
    source = host.sources / "scoped"
    package(source, "scoped", installed)
    host.ok("install", str(source))
    host.route = ()
    elsewhere = base / "elsewhere"
    elsewhere.mkdir()
    write(elsewhere / "scoped", compact(decoy))
    write(elsewhere / "scoped.json", FILE_GRAPH)

    def read(verb, *args, code=0, error=None, cwd=elsewhere):
        result = host.run("workflow", verb, *args, cwd=cwd)
        require(result[0] == code, result)
        if error:
            require(result[1] == "" and error in result[2], result)
            return
        return json.loads(result[1])

    for working_dir in ("../project", str(host.project)):
        args = ("scoped", "--working-dir", working_dir, "--scope", "project", "--output", "json")
        require(read("inspect", *args) == dict(installed, defaults={}), "inspect working directory")
        require(read("usage", *args) == dict(installed, defaults={}), "usage working directory")
    read("inspect", "scoped", "--scope", "user", "--working-dir", "../project", code=1, error="catalog unavailable")
    read("usage", "scoped", "--scope", "project", code=1, error="catalog unavailable")
    read("usage", "scoped", "--working-dir", "missing", "--scope", "project",
         cwd=host.project, code=1, error="catalog unavailable")
    code, stdout, stderr = host.run("workflow", "inspect", "scoped.json", cwd=elsewhere)
    require((code, stdout.encode(), stderr) == (0, FILE_LINE, ""), "bare file inspect took the ID route")
    missing = str(base / "missing")
    result = host.run("workflow", "status", *args, cwd=elsewhere,
                      NOKO_CATALOG_CONFIG=missing, NOKO_CATALOG_STORE=missing)
    require(result[0] == 1 and result[1] == "" and "catalog unavailable" in result[2], result)
    unfinished = host.home / ".noko/nokoapp/catalog"
    for folder in (unfinished.parent, unfinished, unfinished / "store"):
        folder.mkdir(mode=0o700)
    write(unfinished / "store/catalog.sqlite", b"interrupted", 0o600)
    read("status", *args, code=1, error="incomplete")
    require(not (unfinished / "config").exists(), "a read repaired partial catalog state")
    (unfinished / "store/catalog.sqlite").unlink()
    with sqlite3.connect(host.database) as db:
        db.execute("UPDATE package_workflows SET active=0")
    digest = hashlib.sha256(compact(installed).encode()).hexdigest()
    status = read("status", *args)
    require(status == {"id": "scoped", "name": "scoped", "active": False, "revision": 1, "digest": digest,
                       "sourceKind": "package", "sourceScope": "project", "sourcePackage": "scoped"}, status)
    for verb in ("inspect", "usage"):
        read(verb, *args, code=1, error="inactive")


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
        package_description(binary, FIXTURES / f"packages-{mode}")
        print(f"process scenario {mode}: ok", flush=True)


def main():
    os.chdir(ROOT)
    check_controls()
    boundaries()
    lean()
    unit()
    faults = fault_controls.wanted("verify:workflow-description", [
        ("catalog layout", "odin/catalog/detail_darwin.odin", LAYOUT_GUARD),
        *((name, ROOT / PACKAGE / source, old) for name, source, old, *_ in MUTANTS),
    ])
    if faults:
        layout_mutant()
    model(faults)
    processes()
    print(f"workflow description gate ok, logs in {RUN}")


if __name__ == "__main__":
    main()
