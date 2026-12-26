#!/usr/bin/env python3
"""Gate for workflow drafts from a description, run by `verify:workflow-draft`
(docs/migration/noko-workflow-draft.md).

Stages: the gate's own judgments, package boundaries, the counted public suite
and the listed webhost and webcli tests with fatal bad memory, the Quint model
with its witnesses, invariant and control, production replay of the witnesses,
source mutation controls, and the real noko serve with a fixture agent over
loopback. Independent stages run with at most two workers. Every child is a
foreground command with a complete log. Each test binary is built once and its
tests are selected at run time. TMPDIR must be private to the run.
"""
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
from types import SimpleNamespace

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "scripts"))
sys.path.append(str(ROOT / "tests"))
sys.path.append(str(ROOT / "tests/launch_profiles"))
import check_modes  # noqa: E402
from sources import scratch_tree  # noqa: E402
from workflow_process import (  # noqa: E402
    Checkout, NONZERO, Recorder, ScriptedChild, failures_of, memory_fault, source_line, test_build, test_launches,
    test_run)

TESTS = "tests/workflow_draft"
SUITE = f"{TESTS}/suite"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
MODEL = "odin/webeditor/drafts.qnt"
SEED = "12345"
WORKERS = 2
# The limit that WORKERS must keep, stated apart from the setting it bounds.
WORKER_CEILING = 2
SUITE_COUNT = 10
MEMORY = ["-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"]
RUNS = ["ready", "repair", "stale", "late", "failed", "full", "rejectedSave", "savedReuse"]
MODEL_CONTROL = ('val accepted = s.state == "running"', 'val accepted = s.state != "none"')
# package -> the tests of this slice that run by name, some also listed by the
# older gates
LISTED = {
    "odin/webhost": ["editor_publication_failures_keep_source_and_recover"],
    "odin/webcli": ["editor_options_need_an_explicit_root_and_profile"],
    "odin/cmd/noko": ["draft_folders_keep_what_they_did_not_make", "draft_folders_report_a_failed_removal",
                      "draft_probe_reports_a_retained_folder", "draft_turn_that_keeps_its_folder_never_answers"],
}
# name -> (file, production text, mutated text, witness, row and field of its first divergence)
REPLAY_MUTANTS = {
    "late_answer": ("odin/webeditor/drafts.odin", "if d.state != .Running {return false}",
                    "if d.state == .None {return false}", "late", 4, "out"),
    "stale_revision": ("odin/webeditor/drafts.odin", "if string(d.revision[:]) != expected {return .Conflict}",
                       "if len(expected) == 0 {return .Conflict}", "stale", 4, "out"),
    "extra_turn": ("odin/webeditor/drafts.odin", "!fits(live, 1, u64(s.turns))",
                   "!fits(live, 1, u64(s.turns) + 1)", "late", 3, "slot"),
    "rejected_saved": ("odin/webeditor/drafts.odin", "if d.state != .Ready {return .Unsupported}",
                       "if d.state == .None {return .Unsupported}", "rejectedSave", 3, "out"),
}
# A refusal that names a slot. One binary must fail both witnesses on it.
REFUSED_SLOT = ("odin/webeditor/drafts.odin", "return -1, .Unavailable}", "return 0, .Unavailable}")
REFUSED_ROWS = (("late", 3), ("full", 5))
# name -> (file, production text, mutated text); the listed webhost test must fail
TEST_MUTANTS = {
    "source_replaced": ("odin/webhost/drafts_darwin.odin", '&name, source, ""), DRAFT_RENAME_EXCL) == 0',
                        '&name, source, ""), 0) == 0'),
    "launch_before_check": ("odin/webhost/drafts_darwin.odin", "state != .Missing {return state}",
                            "state == .Corrupt {return state}"),
}
DRAFTS_TEST = "odin/webhost/drafts_test.odin"
# name -> (procedure, its statement that must fail, the message of that
# failure: the POST and the status it got instead of 409). The shared selected
# test runs both statements and unrelated ones, so its failing alone proves
# nothing.
DIAGNOSTICS = {
    "launch_before_check": ("check_refused_starts",
                            'reply := send(t, e, "POST", DRAFTS_URL, start_body, 409)',
                            "POST /api/v1/workflow-editor/drafts: 202 "),
    "source_replaced": ("check_saves", 'conflict := act(t, e, taken, "save", save_body(taken_revision), 409)',
                        "POST /api/v1/workflow-editor/drafts/[0-9a-f]{32}/save: 200 "),
}
# entry, required, forbidden
BOUNDARIES = [
    ("odin/webeditor", [], ["odin/webhost", "odin/webcli", "odin/cmd", "odin/flowrun", "odin/localweb", "vendor"]),
    ("odin/webhost", ["odin/webeditor", "odin/flowrun", "odin/flowplan"],
     ["odin/webcli", "odin/cmd", "odin/flowapi", "odin/runhost", "odin/delegate"]),
    ("odin/webcli", ["odin/webhost", "odin/webeditor"], ["odin/cmd", "odin/delegate"]),
    ("odin/cmd/noko", ["odin/webcli", "odin/webhost", "odin/webeditor", "odin/delegate"], []),
]


class Failed(Exception):
    pass


class Gate:
    def __init__(self, work, logs, popen=subprocess.Popen):
        self.work, self.logs = Path(work), Path(logs)
        self.checkout = Checkout(self.logs, ROOT, popen)

    def run(self, label, command, expect=(0,), popen=None):
        done = self.checkout(label, command, expect=expect, popen=popen)
        if not done.ok:
            raise Failed(f"{label}: {done.status}, log {done.log}")
        return done.text

    def folder(self, name):
        path = self.work / name
        path.mkdir(mode=0o700)
        return path

    def build_tests(self, label, source, flags):
        binary = self.work / f"tests-{label}"
        test_build(self.run, f"build-{label}", source, binary, ["-vet", *flags, *MEMORY])
        return binary

    def selected(self, label, binary, names, count, expect=(0,)):
        text, finished = test_run(self.run, label, binary, names, count, expect)
        if not finished:
            raise Failed(f"{label} did not finish {count} tests")
        return text


def qualified(path, names):
    package = "main" if path == "odin/cmd/noko" else path.rsplit("/", 1)[1]
    return [f"{package}.{name}" for name in names]


def boundaries(gate):
    for entry, require, forbid in BOUNDARIES:
        command = ["python", "-B", DEPS, entry]
        for path in require:
            command += ["--require", path]
        for path in forbid:
            command += ["--forbid", path]
        gate.run("deps-" + entry.replace("/", "-"), command)


def suite(gate, mode):
    declared = re.findall(r"^@\(test\)\n(\w+) ::", (ROOT / SUITE / "suite_test.odin").read_text(), re.M)
    if len(declared) != SUITE_COUNT:
        raise Failed(f"the suite declares {len(declared)} tests, expected {SUITE_COUNT}")
    binary = gate.build_tests(f"suite-{mode}", SUITE, [f"-o:{mode}"])
    gate.selected(f"suite-{mode}", binary, (), SUITE_COUNT)


def listed(gate, path, mode):
    package = path.rsplit("/", 1)[1]
    names = qualified(path, LISTED[path])
    flags = ["-vet-packages:main"] if path == "odin/cmd/noko" else []
    binary = gate.build_tests(f"{package}-{mode}", path, [f"-o:{mode}", *flags])
    gate.selected(f"{package}-{mode}", binary, names, len(names))


def host_tree(work, name):
    rel, old, new = TEST_MUTANTS[name]
    return scratch_tree(work / f"tree-{name}", [(rel, old, new)], extra=(TESTS,))


def diagnosed(name, text):
    """The mutant's own assertion failed at its source line, without a memory
    error."""
    procedure, statement, message = DIAGNOSTICS[name]
    line = source_line(ROOT / DRAFTS_TEST, procedure, statement)
    return not memory_fault(text) and any(
        file == Path(DRAFTS_TEST).name and at == line and re.match(message, said)
        for file, at, said in failures_of(text))


def test_mutant(gate, name, tree_of=host_tree):
    test = LISTED["odin/webhost"][0]
    tree = tree_of(gate.work, name)
    # A build failure is fatal here, never a rejection of the mutant.
    binary = gate.build_tests(name, tree / "odin/webhost", check_modes.plain())
    text = gate.selected(f"mutant-{name}", binary, qualified("odin/webhost", [test]), 1, expect=(1,))
    if test not in text or "failed." not in text:
        raise Failed(f"mutant {name} did not fail in {test}")
    if not diagnosed(name, text):
        raise Failed(f"mutant {name} did not fail its own assertion")


def replay_sources():
    """All that the replay compiles: the draft package and its driver."""
    package = [p for p in sorted((ROOT / "odin/webeditor").glob("*.odin")) if not p.name.endswith("_test.odin")]
    return [*package, ROOT / TESTS / "replay/main.odin"]


def replay_tree(dest, edit):
    """A private copy of the replay sources with one counted edit."""
    dest = Path(dest)
    dest.mkdir(parents=True)
    for source in replay_sources():
        target = dest / source.relative_to(ROOT)
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source, target)
    rel, old, new = edit
    target = dest / rel
    text = target.read_text()
    if text.count(old) != 1:
        raise Failed(f"replay edit target must occur once in {rel}: {old!r}")
    target.write_text(text.replace(old, new))
    return dest


def mismatch_line(trace, row, field):
    return f"MISMATCH {trace} row {row} field {field}"


def diverges(text, trace, row, field):
    """The first mismatch line is exactly the named one."""
    first = next((line for line in text.splitlines() if line.startswith("MISMATCH")), None)
    return first == mismatch_line(trace, row, field)


def build_replay(gate, name, edit):
    tree = replay_tree(gate.work / f"tree-{name}", edit)
    binary = gate.work / f"replay-{name}"
    gate.run(f"mutant-build-{name}", ["odin", "build", tree / TESTS / "replay", *check_modes.plain(), f"-out:{binary}"])
    return binary


def replay_mutant(gate, label, binary, trace, row, field):
    text = gate.run(label, [binary, trace], expect=(1,))
    if not diverges(text, trace, row, field):
        raise Failed(f"{label} did not first diverge at row {row} field {field}")


def model(gate):
    traces = gate.folder("traces")
    gate.run("quint-check", [".raven/raven", "quint", "check", MODEL])
    gate.run("quint-runs", ["quint", "test", MODEL, "--main=workflow_drafts", "--match=_run$", "--backend", "rust",
                            f"--seed={SEED}", "--out-itf", f"{traces}/{{test}}.itf.json"])
    explore = ["--main=workflow_drafts", "--invariant=safe", "--max-samples=20000", "--max-steps=30",
               f"--seed={SEED}", "--backend", "rust", "--verbosity=1"]
    gate.run("quint-invariant", ["quint", "run", MODEL, *explore])
    text = (ROOT / MODEL).read_text()
    old, new = MODEL_CONTROL
    if text.count(old) != 1:
        raise Failed("the model control no longer names one decision")
    control = gate.folder("model-control") / "drafts.qnt"
    control.write_text(text.replace(old, new))
    if "violation" not in gate.run("quint-control", ["quint", "run", control, *explore], expect=NONZERO).lower():
        raise Failed("the model control failed without a violation")
    witnesses = [traces / f"{name}_run.itf.json" for name in RUNS]
    if sorted(traces.glob("*.itf.json")) != sorted(witnesses):
        raise Failed("witness traces differ from the required set")
    replay = gate.work / "replay"
    gate.run("replay-build", ["odin", "build", f"{TESTS}/replay", *check_modes.plain(), "-vet", f"-out:{replay}"])
    if f"replayed {len(RUNS)} traces" not in gate.run("replay", [replay, *witnesses]):
        raise Failed("replay did not cover every witness")
    for name, (rel, old, new, witness, row, field) in REPLAY_MUTANTS.items():
        binary = build_replay(gate, name, (rel, old, new))
        replay_mutant(gate, f"mutant-{name}", binary, traces / f"{witness}_run.itf.json", row, field)
    binary = build_replay(gate, "refused_slot", REFUSED_SLOT)
    for witness, row in REFUSED_ROWS:
        replay_mutant(gate, f"mutant-refused-slot-{witness}", binary, traces / f"{witness}_run.itf.json", row, "slot")


def journey(gate, modes):
    binaries = []
    for mode in modes:
        binary = gate.work / f"noko-{mode}"
        gate.run(f"noko-build-{mode}", [
            "odin", "build", "odin/cmd/noko", "-vet", "-vet-packages:main,webcli,webhost,localweb,webeditor",
            f"-o:{mode}", f"-out:{binary}"])
        binaries.append(binary)
    gate.run("journey", ["python", "-B", f"{TESTS}/journey.py", gate.folder("journey"), *binaries])


def test_jobs(gate, modes, tree_of=host_tree):
    return [*[lambda mode=mode: suite(gate, mode) for mode in modes],
            *[lambda path=path, mode=mode: listed(gate, path, mode) for path in LISTED for mode in modes],
            *[lambda name=name: test_mutant(gate, name, tree_of) for name in TEST_MUTANTS]]


def pooled(jobs):
    """Runs every job, at most WORKERS at a time, joins them all and gives the failures."""
    failures = []
    with ThreadPoolExecutor(max_workers=WORKERS) as pool:
        for future in [pool.submit(job) for job in jobs]:
            try:
                future.result()
            except (Failed, SystemExit, OSError) as error:
                failures.append(str(error))
    return failures


# -- the gate's own judgments, before anything is compiled --------------------

def expect_failed(action, what):
    try:
        action()
    except Failed:
        return
    raise Failed(f"control: {what} was accepted")


def check(condition, what):
    if not condition:
        raise Failed(f"control: {what}")


def bounded(configured):
    return 0 < configured <= WORKER_CEILING


def joined_within(recorder, configured):
    """A pool of `configured` workers kept the ceiling and joined every child."""
    return (bounded(configured) and 0 < recorder.peak <= configured and recorder.active == 0
            and recorder.joined == len(recorder.commands))


def check_ceiling():
    """The worker judgment on given counts, before any pool is started."""
    check(bounded(WORKERS), f"{WORKERS} workers are configured, at most {WORKER_CEILING} may run")
    for configured, peak, accepted in ((2, 2, True), (3, 2, False), (2, 3, False), (3, 3, False)):
        counts = SimpleNamespace(peak=peak, active=0, joined=peak, commands=[None] * peak)
        check(joined_within(counts, configured) == accepted, f"{configured} workers with a peak of {peak}")


def footer_count(path):
    return len(re.findall(rb"(?m)^\[(?:exit -?\d+|incomplete)[^\n]*\]$", path.read_bytes()))


def check_evidence(gate):
    """A command keeps its late bytes and one terminal footer, and a timed out or
    interrupted one is never a pass or a rejection."""
    for name, waits, expect, raises, status in (
            ("late", (None, -9), (0,), Failed, "exit -9, timeout after 1800 s"),
            ("lost", (None, None, 1), (1,), Failed, "exit 1, timeout after 1800 s"),
            ("interrupted", (KeyboardInterrupt(), 1), (1,), KeyboardInterrupt, "exit 1, interrupted by KeyboardInterrupt"),
            ("clean", (0,), (0,), None, "exit 0"),
            ("refused", (1,), (1,), None, "exit 1")):
        child = ScriptedChild(b"early\n", waits, b"late\n")
        raised = None
        try:
            gate.run(f"control-{name}", ["scripted", name], expect=expect, popen=child)
        except (Failed, KeyboardInterrupt) as error:
            raised = error
        check(type(raised) is raises if raises else raised is None, f"evidence {name} raised {raised!r}")
        log = next(gate.logs.glob(f"*-control-{name}.log"))
        check(log.read_text() == f"$ scripted {name}\nearly\nlate\n\n[{status}]\n", f"evidence {name} log")
        check(footer_count(log) == 1, f"evidence {name} footers")
    children = {name: ScriptedChild(f"{name}\n".encode(), (0,), b"done\n") for name in ("first", "second")}
    with ThreadPoolExecutor(max_workers=WORKERS) as pool:
        for future in [pool.submit(gate.run, f"control-{name}", ["scripted", name], (0,), child)
                       for name, child in children.items()]:
            future.result()
    for name in children:
        log = next(gate.logs.glob(f"*-control-{name}.log"))
        check(log.read_text() == f"$ scripted {name}\n{name}\ndone\n\n[exit 0]\n", f"concurrent log {name}")


def check_divergences(gate):
    trace = Path("/t/late_run.itf.json")
    good = mismatch_line(trace, 3, "slot")
    check(diverges(f"noise\n{good}\n", trace, 3, "slot"), "the exact divergence was refused")
    for what, text in (("another path", mismatch_line("/t/full_run.itf.json", 3, "slot")),
                       ("another row", mismatch_line(trace, 4, "slot")),
                       ("another field", mismatch_line(trace, 3, "out")),
                       ("a marker alone", "MISMATCH\n"),
                       ("a later line", f"{mismatch_line(trace, 2, 'out')}\n{good}\n"),
                       ("a longer line", good + "x\n")):
        check(not diverges(text, trace, 3, "slot"), f"{what} counted as the divergence")
    for name, waits in (("usage", (2,)), ("signal", (-9,)), ("timeout", (None, 1))):
        child = ScriptedChild(good.encode() + b"\n", waits, b"")
        expect_failed(lambda: gate.run(f"control-diverge-{name}", ["scripted", name], expect=(1,), popen=child),
                      f"a divergence with a {name} exit")


def record(name, file=None, line=None, said=None):
    """One error record of the test runner, by default the mutant's genuine one."""
    procedure, statement, _ = DIAGNOSTICS[name]
    genuine = {"launch_before_check": 'POST /api/v1/workflow-editor/drafts: 202 {"state":"running"}',
               "source_replaced": f"POST /api/v1/workflow-editor/drafts/{'0' * 32}/save: 200 {{}}"}
    line = line or source_line(ROOT / DRAFTS_TEST, procedure, statement)
    return (f"[ERROR] --- [2026-01-01 00:00:00] [{file or Path(DRAFTS_TEST).name}:{line}:{procedure}()] "
            f"{said or genuine[name]}\n")


def check_diagnostics():
    """The mutant judgment on literal records, before anything is compiled."""
    swapped = {"launch_before_check": "source_replaced", "source_replaced": "launch_before_check"}
    summary = " - webhost.editor_publication_failures_keep_source_and_recover\nThe test failed.\n"
    for name, other in swapped.items():
        check(diagnosed(name, record(name) + summary), f"{name}: the genuine diagnostic was refused")
        refused = {
            "the swapped record": record(other),
            "a summary alone": summary,
            "a copy failure": record(name, file="editor_test.odin") + summary,
            "another line": record(name, line=1),
            "another status": record(name, said="POST /api/v1/workflow-editor/drafts: 500 {}"),
            "a memory error": record(name) + "Memory failure\n",
        }
        for what, text in refused.items():
            check(not diagnosed(name, text), f"{name}: {what} was accepted")


def scripted_tests(command, fault=None):
    """What a correct build or test binary would answer, without compiling."""
    command = [str(part) for part in command]
    if command[0] == "odin":
        return (1, b"Error: cannot build\n") if fault == "build" else (0, b"")
    names = [part.removeprefix("-tests:").split(",") for part in command[1:] if part.startswith("-tests:")]
    count = len(names[0]) if names else SUITE_COUNT
    if fault == "selection" and names:
        count = 0
    plural = "" if count == 1 else "s"
    for name in TEST_MUTANTS:
        if command[0].endswith(f"/tests-{name}"):
            return 1, f"{record(name)}Finished {count} test{plural} in 1ms. The test failed.\n - {names[0][0]}\n".encode()
    return 0, f"Finished {count} test{plural} in 1ms.\n".encode()


def check_launches(work, logs):
    """The test jobs build each binary once, select tests at run time, keep two
    workers and join every child, also when one of them fails."""
    modes = check_modes.select(("none", "speed"))
    trees = lambda base, name: base / f"tree-{name}"
    recorder = Recorder(scripted_tests, delay=0.05)
    gate = Gate(work / "planned", logs / "planned", popen=recorder)
    jobs = test_jobs(gate, modes, trees)
    failures = pooled(jobs)
    check(not failures, f"scripted test jobs failed: {failures}")
    check(joined_within(recorder, WORKERS), f"peak {recorder.peak}, {recorder.active} open, {recorder.joined} of {len(recorder.commands)} joined")
    expected = {}
    for mode in modes:
        expected[(SUITE, f"-o:{mode}")] = [()]
        for path, names in LISTED.items():
            expected[(path, f"-o:{mode}")] = [tuple(qualified(path, names))]
    host = tuple(qualified("odin/webhost", LISTED["odin/webhost"]))
    for name in TEST_MUTANTS:
        expected[(str(gate.work / f"tree-{name}" / "odin/webhost"), "".join(check_modes.plain()))] = [host]
    found = test_launches(recorder.commands)
    check(found == expected, f"test launches {found}")
    for fault in ("build", "selection"):
        recorder = Recorder(lambda command: scripted_tests(command, fault), delay=0.01)
        gate = Gate(work / fault, logs / fault, popen=recorder)
        check(pooled(test_jobs(gate, modes, trees)), f"a {fault} fault was accepted")
        check(joined_within(recorder, WORKERS), f"{fault}: peak {recorder.peak}, {recorder.active} open, "
              f"{recorder.joined} of {len(recorder.commands)} joined")
    # A name at build time, and a binary that is built and never run.
    unrun = ["odin", "build", "x", "-build-mode:test", "-o:none", "-out:b"]
    for extra in (["-define:ODIN_TEST_NAMES=a.b"], []):
        try:
            test_launches([[*unrun, *extra]])
        except ValueError:
            continue
        check(False, f"launches accepted a build with {extra} and no run")


def check_stage(work):
    """A replay copy holds the compiled sources and nothing else, and editing it
    changes neither the checkout nor a neighbouring copy."""
    sources = replay_sources()
    before = {path: path.read_bytes() for path in sources}
    first = replay_tree(work / "stage-first", REFUSED_SLOT)
    second = replay_tree(work / "stage-second", REPLAY_MUTANTS["extra_turn"][:3])
    expected = {str(path.relative_to(ROOT)) for path in sources}
    for tree, edit in ((first, REFUSED_SLOT), (second, REPLAY_MUTANTS["extra_turn"][:3])):
        files = {str(p.relative_to(tree)) for p in tree.rglob("*") if p.is_file() or p.is_symlink()}
        check(files == expected, f"{tree.name} holds {sorted(files ^ expected)}")
        check(all(name.startswith("odin/webeditor/") or name == f"{TESTS}/replay/main.odin" for name in files),
              f"{tree.name} holds an unrelated file")
        check(not any(p.is_symlink() for p in tree.rglob("*")), f"{tree.name} holds a link")
        rel, old, new = edit
        total = sum((tree / name).stat().st_size for name in files)
        check(total == sum(map(len, before.values())) + len(new) - len(old), f"{tree.name} holds {total} bytes")
        for path, data in before.items():
            name = str(path.relative_to(ROOT))
            wanted = data.replace(old.encode(), new.encode()) if name == rel else data
            check((tree / name).read_bytes() == wanted, f"{tree.name}/{name} differs")
    check(all(path.read_bytes() == data for path, data in before.items()), "the checkout changed")
    expect_failed(lambda: replay_tree(work / "stage-none", (REFUSED_SLOT[0], "no such text", "")), "a missing edit")


def check_controls(work, logs):
    check_ceiling()
    for name in ("planned", "build", "selection"):
        (work / name).mkdir(mode=0o700)
        (logs / name).mkdir(mode=0o700)
    gate = Gate(work, logs)
    check_evidence(gate)
    check_divergences(gate)
    check_diagnostics()
    check_launches(work, logs)
    check_stage(work)


def main():
    os.chdir(ROOT)
    work = Path(tempfile.mkdtemp(prefix="workflow-draft.")).resolve(strict=True)
    (ROOT / ".raven").mkdir(exist_ok=True)
    logs = Path(tempfile.mkdtemp(prefix="workflow-draft-logs.", dir=ROOT / ".raven"))
    print("logs", logs, flush=True)
    modes = check_modes.select(("none", "speed"))
    for path in (work / "controls", logs / "controls"):
        path.mkdir(mode=0o700)
    try:
        check_controls(work / "controls", logs / "controls")
    except Failed as error:
        sys.exit(f"workflow-draft gate failed: {error}")
    gate = Gate(work, logs)
    failures = pooled([lambda: boundaries(gate), lambda: model(gate), lambda: journey(gate, modes),
                       *test_jobs(gate, modes)])
    if failures:
        sys.exit("workflow-draft gate failed: " + "; ".join(failures))
    print(f"workflow-draft gate ok, {check_modes.describe(modes)}; logs {logs}", flush=True)


if __name__ == "__main__":
    main()
