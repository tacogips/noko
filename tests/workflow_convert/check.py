#!/usr/bin/env python3
"""Gate for `noko workflow convert`.

Run by `mise run verify:workflow-convert` with the check binary as the argument.
It reuses the run directory, process and fixture helpers of the definition edit
gate. Expected values are written here, never taken from a second run of the
product. No network, private HOME, synthetic folders.
"""
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
from functools import partial
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import threading
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[1]))
from workflow_fixture import DEPS, MEMORY, ROOT, Fixture, check_calls  # noqa: E402
from workflow_process import ANY, Checkout, failures_of, memory_fault, source_line  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[1] / "web_editor"))
from judgments import failed_row, one_summary  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR") or not os.environ.get("TMPDIR"):
    sys.exit("run through mise run verify:workflow-convert")
RUN = Path(tempfile.mkdtemp(prefix="workflow-convert.", dir=os.environ["RAVEN_RUN_DIR"]))
SCRATCH = Path(os.environ["TMPDIR"])
CHECKOUT = Checkout(RUN, ROOT)


def require(cond, what):
    if not cond:
        raise SystemExit(f"FAIL {what} (logs in {RUN})")


def run(label, cmd, expect=(0,), checkout=None):
    done = (checkout or CHECKOUT)(label, cmd, expect=expect)
    require(done.ok, label)
    return done.text


PACKAGE = "odin/workflowconvert"
FIXTURES = ROOT / "tests" / "workflow_convert" / "fixtures"
LIMIT = 1800
SENTINEL = "SENTINEL-OUTSIDE-9b1c"
ID = "worker-only-single-step"

GOLDEN = """{
  "entryStepId": "input",
  "format": "noko-plan-1",
  "id": "worker-only-single-step",
  "nodes": [
    {
      "id": "input",
      "kind": "literal",
      "text": {
        "param": "workflowInput"
      }
    },
    {
      "agentSandbox": "read-only",
      "id": "main-worker",
      "kind": "agent"
    }
  ],
  "parameters": [
    {
      "default": "{}",
      "name": "workflowInput",
      "type": "text"
    }
  ],
  "steps": [
    {
      "id": "input",
      "nodeId": "input"
    },
    {
      "id": "main-worker",
      "input": {
        "kind": "prefix",
        "value": "Work only on the current node responsibility and return concise business JSON.\\n\\nComplete the assigned workflow step for worker-only-single-step.\\n\\nSummarize the completion result as business JSON only.\\n\\nInput:\\n"
      },
      "nodeId": "main-worker"
    }
  ],
  "transitions": [
    {
      "fromStepId": "input",
      "target": {
        "kind": "local",
        "toStepId": "main-worker"
      }
    }
  ]
}
"""

NOTES = (
    ("description-not-kept", "workflow", "description"),
    ("limit-not-kept", "workflow", "defaults.maxLoopIterations"),
    ("limit-not-kept", "workflow", "defaults.nodeTimeoutMs"),
    ("system-prompt-joined", "workflow", "prompts.workerSystemPromptTemplate"),
    ("model-not-kept", "node main-worker", "executionBackend"),
    ("model-not-kept", "node main-worker", "model"),
    ("result-limit", "workflow", ""),
)


# -- static and unit gates ---------------------------------------------------

def boundaries():
    run("deps-convert", ["python", "-B", DEPS, PACKAGE, "--require", "odin/flowplan", "--require",
                         "odin/workflowcli", "--forbid", "odin/catalog", "--forbid", "odin/cmd", "--forbid",
                         "odin/runhost", "--forbid", "vendor"])
    run("deps-workflowcli", ["python", "-B", DEPS, "odin/workflowcli", "--forbid", "odin/catalog",
                             "--forbid", "odin/cmd", "--forbid", "odin/flowplan", "--forbid", "vendor"])
    run("deps-host", ["python", "-B", DEPS, "odin/cmd/noko", "--require", PACKAGE])


# The packages a private copy needs beside the package under test.
DEPENDENCIES = ("odin/workflowcli", "odin/flowplan", "odin/datastep", "odin/agentaccess",
                "odin/statestep", "odin/cachepolicy", "odin/stdoutprojection", "odin/launchvalues")
IMPORT = re.compile(r'^import\s+(?:\w+\s+)?"(\.{1,2}/[^"]+)"', re.M)
WORKERS = 2


def stage(tree):
    """A private copy of the package and of the production sources it imports."""
    shutil.copytree(ROOT / PACKAGE, tree / PACKAGE)
    for part in DEPENDENCIES:
        shutil.copytree(ROOT / part, tree / part, ignore=shutil.ignore_patterns("proofs", "*_test.odin"))


def missing_imports(tree):
    """Relative imports of the staged packages that lead to no source."""
    tree = Path(os.path.normpath(tree))
    missing, queue, seen = [], [tree / PACKAGE], set()
    while queue:
        folder = queue.pop()
        if folder in seen:
            continue
        seen.add(folder)
        for source in sorted(folder.glob("*.odin")):
            for relative in IMPORT.findall(source.read_text()):
                target = Path(os.path.normpath(folder / relative))
                if any(target.glob("*.odin")):
                    queue.append(target)
                else:
                    missing.append(f"{source.relative_to(tree)}: {relative}")
    return missing


def unit_count():
    return sum(len(re.findall(r"^@\(test\)$", path.read_text(), re.M))
               for path in (ROOT / PACKAGE).glob("*_test.odin"))


def unit(launch=run, root=RUN):
    count = unit_count()
    require(count >= 24, f"only {count} unit tests")
    clean = root / "clean"
    stage(clean)
    require(not missing_imports(clean), f"the private copy misses {missing_imports(clean)}")
    for mode in check_modes.select(("none", "speed")):
        binary = root / f"unit-{mode}"
        launch(f"build-unit-{mode}", ["odin", "build", clean / PACKAGE, "-build-mode:test", "-vet", f"-o:{mode}",
                                      *MEMORY, f"-out:{binary}"])
        out = launch(f"unit-{mode}", [binary])
        require(one_summary(out, count), f"unit-{mode} did not pass exactly {count} tests")


MUTANTS = (
    ("branch", "judge.odin", 'refuse(j, .Branch, where_, "transitions")', "", "each_refusal_has_its_name"),
    ("order", "derive.odin", "return len(a.source) > len(b.source)", "return len(a.source) < len(b.source)",
     "replacements_run_longest_first"),
    ("text", "types.odin", "MAX_TEXT         :: 4096", "MAX_TEXT         :: 4097", "prompt_limits"),
    ("placeholder", "prompt.odin", "refuse(j, .Prompt_Placeholder, where_, field, name[:min(len(name), MAX_NAME)])",
     "", "unknown_placeholder_is_refused_by_name"),
    ("failed", "emit.odin", "if watched.failed do return nil, false", "", "allocation_failure_publishes_nothing"),
)

# mutant -> the test file and the assertions of it that the edit must break, each
# as (statement, message). Other assertions may break with them.
ASSERTIONS = {
    # The one case that expects `branch` at `transitions` stops being refused.
    "branch": ("refusal_test.odin", ((
        'testing.expectf(t, has(results[0].refusals, c.code, c.where_, c.field), "%s %s", code_name(c.code), c.field)',
        r"branch transitions"),)),
    # Shortest first turns the expected `cc` into `bc`.
    "order": ("inherit_test.odin", (
        ('testing.expect(t, contains(results[0].bytes, `"value": "cc\\n\\nInput:\\n"`))',
         re.escape('expected contains(results[0].bytes, `"value": "cc\\n\\nInput:\\n"`) to be true')),)),
    # 4088 bytes and the 9 of the input suffix pass the 4096 byte boundary.
    "text": ("prompt_test.odin", (
        ("testing.expect_value(t, has_code(result.refusals, .Prompt_Too_Long), !c.fits)",
         re.escape("expected has_code(result.refusals, .Prompt_Too_Long) to be true, got false")),)),
    # The refusal of workflowInput.topic is gone.
    "placeholder": ("prompt_test.odin", (
        ("testing.expect_value(t, len(result.refusals), 1)",
         re.escape("expected len(result.refusals) to be 1, got 0")),)),
    # The first refused allocation that is ignored is reported as a conversion with no result.
    "failed": ("convert_test.odin", (
        ("testing.expect_value(t, len(results), 1)", re.escape("expected len(results) to be 1, got 0")),)),
}


def assertion_broke(name, test, text):
    """One of the named assertions of this mutant failed, with its values."""
    file, expected = ASSERTIONS[name]
    records = failures_of(text)
    for statement, message in expected:
        line = source_line(ROOT / PACKAGE / file, test, statement)
        if any(at == file and number == line and re.fullmatch(message, found, re.S)
               for at, number, found in records):
            return True
    return False


def caught(name, test, out):
    """The one selected test failed, in its own row, on a mapped assertion."""
    require(one_summary(out, 1, failed=True) and failed_row(out, f"workflowconvert.{test}"),
            f"mutant {name} did not fail {test}")
    require(assertion_broke(name, test, out) and not memory_fault(out),
            f"mutant {name} failed {test} somewhere else")


def mutant(case, launch, root):
    """Each mutant edits a private copy, so the checkout source never changes."""
    name, file, clean, broken, test = case
    copy = root / f"mutant-{name}"
    stage(copy)
    # A copy that cannot compile would fail for the wrong reason.
    require(not missing_imports(copy), f"mutant {name} misses {missing_imports(copy)}")
    target = copy / PACKAGE / file
    text = target.read_text()
    require(text.count(clean) == 1, f"mutant {name} does not select exactly one site")
    target.write_text(text.replace(clean, broken))
    binary = root / f"test-{name}"
    launch(f"build-{name}", ["odin", "build", copy / PACKAGE, "-build-mode:test", *check_modes.plain(), *MEMORY,
                             f"-out:{binary}"])
    qualified = f"workflowconvert.{test}"
    out = launch(f"mutant-{name}", [binary, f"-tests:{qualified}"], expect=(1,))
    caught(name, test, out)


def mutants(launch=run, root=RUN):
    with ThreadPoolExecutor(max_workers=WORKERS) as pool:
        list(pool.map(partial(mutant, launch=launch, root=root), MUTANTS))


# What a correct mutant prints for its broken assertion, spelled a second time.
SAMPLES = {
    "branch": "branch transitions",
    "order": 'expected contains(results[0].bytes, `"value": "cc\\n\\nInput:\\n"`) to be true',
    "text": "expected has_code(result.refusals, .Prompt_Too_Long) to be true, got false",
    "placeholder": "expected len(result.refusals) to be 1, got 0",
    "failed": "expected len(results) to be 1, got 0",
}


class Recorder:
    """A launcher that compiles nothing. It records each command and answers as
    correct mutants would, except for the one fault it is given, or for `other`:
    (mutant, statement or None, message), the one record that mutant prints."""

    def __init__(self, cases, fault=None, other=None, rows=None, quoted=False):
        self.cases = cases
        self.fault, self.other, self.commands, self.started, self.ended = fault, other, [], 0, 0
        # With `rows`, the failure rows, after a diagnostic that names the test.
        self.rows = rows
        # With `quoted`, that diagnostic continues with a line shaped as the row.
        self.quoted = quoted
        self.lock = threading.Lock()

    def __call__(self, label, cmd, expect=(0,)):
        cmd = [str(c) for c in cmd]
        with self.lock:
            self.commands.append(cmd)
            self.started += 1
        try:
            code, out = self.answer(cmd)
            require(code in expect, label)
            return out
        finally:
            with self.lock:
                self.ended += 1

    def answer(self, cmd):
        if cmd[0] == "odin":
            return (1, "Error: cannot import") if self.fault == "compile" else (0, "")
        if self.fault == "timeout":
            raise subprocess.TimeoutExpired(cmd, LIMIT)
        echo = "Finished 9 tests in 1ms. All tests were successful.\n" if self.fault == "echo" else ""
        if len(cmd) == 1:
            return 0, f"{echo}Finished {unit_count()} tests in 1ms. All tests were successful.\n"
        name = cmd[1].removeprefix("-tests:")
        case = next(case for case in self.cases if name == f"workflowconvert.{case[4]}")
        file, expected = ASSERTIONS[case[0]]
        statement, message = expected[0][0], SAMPLES[case[0]]
        if self.other and self.other[0] == case[0]:
            statement, message = self.other[1] or statement, self.other[2]
        line = source_line(ROOT / PACKAGE / file, case[4], statement)
        if self.fault == "name":
            name = "workflowconvert.other"
        if self.fault == "assertion":
            line += 1
        if self.fault == "values":
            message += " and something else"
        record = f"[ERROR] --- [2000-01-01 00:00:00] [{file}:{line}:{case[4]}()] {message}\n"
        if self.fault == "summary":
            record = ""
        if self.fault == "memory":
            record += f"[ERROR] --- [runner.odin:1:x()] Memory failure in `{name}` with 1 leak and 0 bad frees.\n"
        count = 2 if self.fault == "count" else 1
        summary = f"Finished {count} test{'s' if count > 1 else ''} in 1ms. The test failed.\n"
        if self.rows is None:
            return 1, f"{record}{echo}{summary} - {name}\n"
        note = f"[INFO ] --- selected {name}\n"
        if self.quoted:
            note += f" - {name}\n"
        rows = "".join(f" - {row.format(name=name)}    \t\n" for row in self.rows)
        return 1, f"{note}{record}{echo}{summary}{rows}"


def check_import():
    """The shared modules are imported without creating or starting anything."""
    effects = []

    def effect(*args, **options):
        effects.append(args)
        raise OSError("an import had an effect")

    real = os.mkdir, os.open, subprocess.Popen
    os.mkdir = os.open = subprocess.Popen = effect
    try:
        for name in ("workflow_process", "workflow_fixture"):
            spec = importlib.util.spec_from_file_location(f"fresh_{name}", ROOT / "tests" / f"{name}.py")
            spec.loader.exec_module(importlib.util.module_from_spec(spec))
    finally:
        os.mkdir, os.open, subprocess.Popen = real
    require(not effects, f"importing the shared modules had effects {effects}")


@fault_controls.rehearsal
def check_controls():
    """The mutation gate refuses what it must, before anything is compiled."""
    check_import()
    (RUN / "controls").mkdir()
    check_calls(lambda stack, checkout: job("noko", stack, checkout), run, RUN / "controls" / "calls", require)
    broken = RUN / "controls" / "broken"
    stage(broken)
    shutil.rmtree(broken / "odin" / "datastep")
    expected = [f"odin/flowplan/{name}.odin: ../datastep" for name in ("data", "dynamic", "git", "mixed", "plugin")]
    mismatch = "missing import inventory mismatch"

    def require_inventory(observed):
        require(observed == expected, f"{mismatch}: expected {expected}, got {observed}")

    observed = missing_imports(broken)
    require_inventory(observed)
    for label, witness in (
            ("omitted dynamic import", observed[:1] + observed[2:]),
            ("wrong dynamic target", observed[:1] + ["odin/flowplan/dynamic.odin: ../statestep"] + observed[2:]),
            ("omitted mixed import", observed[:3] + observed[4:]),
            ("unrelated source in place of mixed", observed[:3] + ["odin/flowplan/other.odin: ../datastep"] + observed[4:]),
            ("duplicate dynamic import", observed + [observed[1]])):
        try:
            require_inventory(witness)
        except SystemExit as error:
            require(str(error).startswith(f"FAIL {mismatch}:"), f"{label} was refused for another reason: {error}")
        else:
            require(False, f"the inventory accepted a witness with {label}")

    good = Recorder(MUTANTS)
    mutants(good, RUN / "controls" / "good")
    builds = [c for c in good.commands if c[0] == "odin"]
    runs = [c for c in good.commands if c[0] != "odin"]
    require(len(builds) == len({c[2] for c in builds}) == len(MUTANTS) == 5, f"not five distinct builds: {builds}")
    require(sorted(c[1:] for c in runs) == sorted([f"-tests:workflowconvert.{case[4]}"] for case in MUTANTS),
            f"not one selected test for each mutant: {runs}")
    require(good.started == good.ended == 10, "a worker was not joined")
    check_other_records()
    check_failed_rows()
    # A clean run exits 0 and holds one count; a second count is refused.
    unit(Recorder(MUTANTS), RUN / "controls" / "unit")
    try:
        unit(Recorder(MUTANTS, "echo"), RUN / "controls" / "unit-echo")
    except SystemExit as error:
        require("did not pass exactly" in str(error), f"a clean run was refused for another reason: {error}")
    else:
        require(False, "a clean run with two counts was accepted")
    for fault in ("count", "name", "compile", "timeout", "summary", "assertion", "memory", "values", "echo"):
        bad = Recorder(MUTANTS, fault)
        try:
            mutants(bad, RUN / "controls" / fault)
        except (SystemExit, subprocess.TimeoutExpired):
            require(bad.started == bad.ended and bad.started > 0, f"a worker was not joined after {fault}")
        else:
            require(False, f"a mutant run with a {fault} fault was accepted")


# Records at the right test, file and summary that are not what their mutant breaks.
OTHER_RECORDS = (
    ("branch", None, "branch label"),
    ("branch", None, "branch condition"),
    ("branch", None, "branch"),
    ("failed", None, "expected len(results) to be 1, got 2"),
    ("failed", "testing.expect_value(t, string(results[0].bytes), GOLDEN_OUTPUT)",
     'expected string(results[0].bytes) to be bogus, got ""'),
)


@fault_controls.rehearsal
def check_other_records():
    """One mutant prints another record while the rest answer correctly."""
    for number, other in enumerate(OTHER_RECORDS):
        bad = Recorder(MUTANTS, other=other)
        try:
            mutants(bad, RUN / "controls" / f"other-{number}")
        except SystemExit as error:
            require(f"mutant {other[0]} failed " in str(error), f"{other} was refused for another reason: {error}")
            require(bad.started == bad.ended and bad.started > 0, f"a worker was not joined after {other}")
        else:
            require(False, f"mutant {other[0]} got credit for {other[2]!r}")


@fault_controls.rehearsal
def check_failed_rows():
    """Exactly one failure row names the test; the name in a diagnostic is none."""
    for case in MUTANTS:
        name, test = case[0], case[4]
        command = [str(RUN / f"test-{name}"), f"-tests:workflowconvert.{test}"]
        for what, rows, quoted, accepted in (
                ("its row", ("{name}",), False, True), ("another row", ("workflowconvert.other",), False, False),
                ("no row", (), False, False), ("two rows", ("{name}", "{name}"), False, False),
                ("its name only inside a diagnostic", (), True, False)):
            code, out = Recorder(MUTANTS, rows=rows, quoted=quoted).answer(command)
            require(code == 1, f"mutant {name} with {what} did not fail")
            try:
                caught(name, test, out)
            except SystemExit:
                require(not accepted, f"mutant {name} with {what} was refused")
            else:
                require(accepted, f"mutant {name} got credit with {what}")


# -- processes ---------------------------------------------------------------

def convert(f, *args, expect=0):
    p = f.launch("convert", [f.binary, "workflow", "convert", *args])
    require(p.returncode == expect, f"{args} exit {p.returncode} want {expect}: {p.stdout[:600]!r} {p.stderr[:600]!r}")
    require(SENTINEL.encode() not in p.stdout + p.stderr, f"{args} printed outside content")
    return p.stdout.decode(), p.stderr.decode()


def tree(path):
    """Names, types, modes, contents and link targets below path."""
    digest = hashlib.sha256()
    for entry in sorted(path.rglob("*")):
        info = os.lstat(entry)
        digest.update(f"{entry.relative_to(path)}\0{info.st_mode}\0".encode())
        if stat.S_ISLNK(info.st_mode):
            digest.update(os.readlink(entry).encode())
        elif stat.S_ISREG(info.st_mode):
            digest.update(entry.read_bytes())
        digest.update(b"\0")
    return digest.hexdigest()


def put(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(data)
    return path


def place(f, fixture, target):
    shutil.copytree(FIXTURES / fixture, f.job / "cwd" / target)
    return f.job / "cwd" / target


def job(binary, stack, checkout=None):
    return Fixture(binary, None, stack, SCRATCH, checkout or CHECKOUT, require, SENTINEL)


def staged(path):
    return [name for name in os.listdir(path) if name.startswith(".noko-convert-")]


def report_and_publish(binary, stack):
    f = job(binary, stack)
    cwd = f.job / "cwd"
    source = place(f, "worker", "src/worker")
    before = tree(cwd / "src")

    out, _ = convert(f, "src/worker", "--output", "json")
    notes = [{"code": c, "detail": "", "field": k, "where": w} for c, w, k in NOTES]
    expected = {"converted": [{"file": None, "id": ID, "notes": notes, "source": str(source)}], "refused": []}
    require(out == json.dumps(expected, separators=(",", ":"), sort_keys=True) + "\n", f"json report {out!r}")
    require(sorted(os.listdir(cwd)) == ["src"] and not os.listdir(f.job / "home"), "a report wrote a file")

    out, _ = convert(f, "src/worker", "--dir", "out")
    target = cwd / "out" / f"{ID}.json"
    lines = "".join(f"  note {c}: {w}{', ' + k if k else ''}\n" for c, w, k in NOTES)
    require(out == f"converted {ID} -> {target}\n{lines}", f"text report {out!r}")
    require(stat.S_IMODE(os.lstat(cwd / "out").st_mode) == 0o700, "directory mode")
    require(stat.S_IMODE(os.lstat(target).st_mode) == 0o600, "file mode")
    require(target.read_bytes() == GOLDEN.encode(), "published bytes")
    require(not staged(cwd / "out"), "a staged file was left behind")

    # The product accepts its own result through validate, import and show.
    p = f.launch("validate", [binary, "workflow", "validate", "--check-agent", "--file", f"out/{ID}.json"])
    require(p.returncode == 0, f"validate exit {p.returncode}: {p.stderr[:600]!r}")
    f.call("catalog", "init")
    require(f.call("import", "out") == f"{ID}\n".encode(), "import reply")
    require(json.loads(f.call("show", ID)) == json.loads(GOLDEN), "stored definition")

    stamp = os.lstat(target).st_mtime_ns
    out, _ = convert(f, "src/worker", "--dir", "out", expect=1)
    require(f"  refused output-exists: document: {ID}.json\n" in out, f"second run {out!r}")
    require(target.read_bytes() == GOLDEN.encode() and os.lstat(target).st_mtime_ns == stamp,
            "an existing file was replaced")
    require(not staged(cwd / "out"), "a staged file was left behind")

    (cwd / "sealed").mkdir(mode=0o500)
    out, _ = convert(f, "src/worker", "--dir", "sealed", expect=1)
    require("  refused write-failed: document" in out, f"read-only directory {out!r}")
    (cwd / "sealed").chmod(0o700)
    require(not os.listdir(cwd / "sealed"), "a read-only directory got a file")

    for inside in ("src/worker", "src/worker/out"):
        _, err = convert(f, "src/worker", "--dir", inside, expect=2)
        require(err == "workflow convert: --dir must be outside every source folder\n", f"inside {err!r}")

    reader, writer = os.pipe()
    os.close(reader)
    try:
        p = subprocess.run([binary, "workflow", "convert", "src/worker"], cwd=cwd, env=f.env, pass_fds=f.fds,
                           stdin=subprocess.DEVNULL, stdout=writer, stderr=subprocess.PIPE, timeout=LIMIT)
    finally:
        os.close(writer)
    require(p.returncode == 1, f"closed stdout exit {p.returncode}")
    require(tree(cwd / "src") == before, "a source folder changed")


def refusals(binary, stack):
    f = job(binary, stack)
    cwd = f.job / "cwd"
    place(f, "worker", "mixed/a-good")
    bad = place(f, "branching", "mixed/b-branch")
    before = tree(cwd / "mixed")
    out, _ = convert(f, "mixed", "--dir", "out", expect=1)
    require(os.listdir(cwd / "out") == [f"{ID}.json"], "one refusal stopped the others")
    require(f"refused review-loop ({bad})\n  note full-access: node n, agentSandbox\n"
            "  refused branch: step review, label\n" in out, f"branch report {out!r}")
    require(tree(cwd / "mixed") == before, "a source folder changed")

    put(cwd / "formats" / "w.yaml", "id: a\n")
    put(cwd / "formats" / "t" / "workflow.toml", "id = 'b'\n")
    out, _ = convert(f, "formats", expect=1)
    require(out.count("  refused yaml-or-toml: document\n") == 2, f"formats {out!r}")


def parents(binary, stack):
    f = job(binary, stack)
    cwd = f.job / "cwd"
    place(f, "child", "child")
    place(f, "base", "base")
    before = tree(cwd)
    out, _ = convert(f, "child", "--base", "base", "--output", "json")
    report = json.loads(out)
    require([r["id"] for r in report["converted"]] == ["child"] and not report["refused"], f"base {out!r}")
    require(tree(cwd) == before, "a source folder changed")


def links(binary, stack):
    f = job(binary, stack)
    cwd = f.job / "cwd"
    outside = f.job / "home"
    put(outside / "prompt.md", SENTINEL)
    put(outside / "nodes" / "node-main-worker.json", json.dumps({"prompt": SENTINEL}))
    put(cwd / "secret.json", json.dumps({"prompt": SENTINEL}))

    prompt = place(f, "worker", "linked-prompt")
    (prompt / "prompts" / "main-worker.md").unlink()
    (prompt / "prompts" / "main-worker.md").symlink_to(outside / "prompt.md")
    folder = place(f, "worker", "linked-folder")
    shutil.rmtree(folder / "nodes")
    (folder / "nodes").symlink_to(outside / "nodes")
    parent = place(f, "worker", "parent-path")
    text = (parent / "workflow.json").read_text()
    require(text.count("nodes/node-main-worker.json") == 1, "fixture changed")
    (parent / "workflow.json").write_text(text.replace("nodes/node-main-worker.json", "../secret.json"))
    before = tree(cwd)
    for name, field in (("linked-prompt", "promptTemplateFile"), ("linked-folder", "nodeFile"),
                        ("parent-path", "nodeFile")):
        out, _ = convert(f, name, "--dir", f"out-{name}", expect=1)
        require(f"  refused file-unreadable: node main-worker, {field}\n" in out, f"{name} {out!r}")
        require(not os.listdir(cwd / f"out-{name}"), f"{name} wrote a file")
        (cwd / f"out-{name}").rmdir()

    place(f, "worker", "real")
    (cwd / "link").symlink_to(cwd / "real")
    put(cwd / "scan" / "ok.json", '{"id":"ok","nodes":[{"id":"n","kind":"agent","prompt":"P"}]}')
    (cwd / "scan" / "z.json").symlink_to(cwd / "secret.json")
    before = tree(cwd)
    for name, message in (("link", f"convert path must not be a symlink: {cwd}/link\n"),
                          ("scan", f"convert directory contains symlink: {cwd}/scan/z.json\n")):
        out, err = convert(f, name, "--dir", "none", expect=1)
        require(out == "" and err == message, f"{name} {err!r}")
        require(not (cwd / "none").exists(), f"{name} created the directory")
    require(tree(cwd) == before, "a source folder changed")


def destinations(binary, stack):
    """A destination that cannot be verified gets no directory and no file."""
    f = job(binary, stack)
    cwd = f.job / "cwd"
    place(f, "worker", "src/worker")
    prefixes = [cwd / "d1", cwd / "d1" / "d2", cwd / "d1" / "d2" / "d3"]
    prefixes[-1].mkdir(parents=True)
    for prefix in prefixes:
        mode = stat.S_IMODE(os.lstat(prefix).st_mode)
        prefix.chmod(0o000)
        try:
            out, err = convert(f, "src/worker", "--dir", "d1/d2/d3/out", expect=1)
        finally:
            prefix.chmod(mode)
        require(out == "" and err == f"cannot create directory '{prefixes[-1] / 'out'}'\n", f"{prefix.name} {err!r}")
        require(not (prefixes[-1] / "out").exists(), f"{prefix.name}: the directory was made")
    # A missing leaf outside every source is still made, private.
    convert(f, "src/worker", "--dir", "d1/d2/d3/out")
    require(stat.S_IMODE(os.lstat(prefixes[-1] / "out").st_mode) == 0o700, "directory mode")

    # A closed standard output leaves the committed file.
    reader, writer = os.pipe()
    os.close(reader)
    try:
        p = subprocess.run([binary, "workflow", "convert", "src/worker", "--dir", "kept"], cwd=cwd, env=f.env,
                           pass_fds=f.fds, stdin=subprocess.DEVNULL, stdout=writer, stderr=subprocess.PIPE,
                           timeout=LIMIT)
    finally:
        os.close(writer)
    require(p.returncode == 1, f"closed stdout exit {p.returncode}")
    require((cwd / "kept" / f"{ID}.json").read_bytes() == GOLDEN.encode(), "the committed file changed")
    require(not staged(cwd / "kept"), "a staged file was left behind")


def usage(binary, stack):
    f = job(binary, stack)
    _, err = convert(f, expect=2)
    require(err == "workflow convert: at least one PATH is required\n", f"usage {err!r}")
    out, _ = convert(f, "--help")
    require(out.startswith("usage: noko workflow convert PATH..."), f"help {out!r}")
    require(not os.listdir(f.job / "cwd") and not os.listdir(f.job / "home"), "usage wrote a file")


def processes(binary):
    with ExitStack() as stack:
        for case in (report_and_publish, refusals, parents, links, destinations, usage):
            case(binary, stack)
            print(f"{case.__name__}: ok", flush=True)


def main():
    faults = fault_controls.wanted("verify:workflow-convert", [
        (name, ROOT / PACKAGE / file, old) for name, file, old, *_ in MUTANTS
    ])
    require(len(sys.argv) == 2, "usage: check.py <noko binary>")
    binary = str(Path(sys.argv[1]).resolve(strict=True))
    os.chdir(ROOT)
    boundaries()
    check_controls()
    unit()
    if faults:
        mutants()
    processes(binary)
    print(f"workflow convert gate ok, logs in {RUN}")


if __name__ == "__main__":
    main()
