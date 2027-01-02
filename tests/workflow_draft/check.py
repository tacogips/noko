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
import json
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
sys.path.append(str(ROOT / "tests/web_editor"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
from judgments import failed_row, launch_controls, one_summary  # noqa: E402
from sources import scratch_tree  # noqa: E402
from workflow_process import (  # noqa: E402
    Checkout, Recorder, ScriptedChild, failures_of, memory_fault, source_line, test_build, test_launches,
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
# The package of the suite and its tests, which run by these names.
SUITE_PACKAGE = "workflow_draft_suite"
# The one Odin source of the suite's package.
SUITE_SOURCE = "suite_test.odin"
SUITE_TESTS = ("routes_are_exact", "requests_are_strict", "limits_are_exact", "one_document_is_extracted",
               "replies_are_exact", "a_full_reply_fits", "the_states_follow_the_table",
               "slots_are_bounded_and_reused_oldest_first", "failed_allocation_keeps_the_draft",
               "the_example_is_a_workflow")
MEMORY = ["-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"]
RUNS = ["ready", "repair", "stale", "late", "failed", "full", "rejectedSave", "savedReuse"]
MODEL_CONTROL = ('val accepted = s.state == "running"', 'val accepted = s.state != "none"')
# `safe` is the one invariant that the model run and its control select.
EXPLORE = ("--main=workflow_drafts", "--invariant=safe", "--max-samples=20000", "--max-steps=30",
           f"--seed={SEED}", "--backend", "rust", "--verbosity=1")
# Quint 0.35's `run` report of a violated invariant.
VIOLATION = re.compile(r"\[violation\] Found an issue \([0-9]+ms(?: at (?:[0-9]+|Infinity) traces/second)?\)\.")
ANSI = re.compile(r"\x1b\[[0-9;]*m")
# What journey.py completes for each binary, in order.
SCENARIOS = ("describe_and_launch", "answers", "refusals", "discard_and_shutdown", "abandoned", "retained",
             "deadline", "without_grants", "bad_options")
# package -> the tests of this slice that run by name, some also listed by the
# older gates
DRAFT_RECOVERY = ("webhost.editor_draft_launch_recovery", "webhost.editor_draft_save_recovery")
LISTED = {
    "odin/webhost": ["editor_publication_failures_keep_source_and_recover",
                     "editor_draft_launch_recovery", "editor_draft_save_recovery"],
    "odin/webcli": ["editor_options_need_an_explicit_root_and_profile"],
    "odin/cmd/noko": ["draft_folders_keep_what_they_did_not_make", "draft_folders_report_a_failed_removal",
                      "draft_probe_reports_a_retained_folder", "draft_turn_that_keeps_its_folder_never_answers",
                      "draft_base_publishes_only_after_both_releases", "draft_base_releases_what_it_opened"],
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
    # The driver itself: an expected revision or an id built in temporary storage.
    "cloned_revision": (f"{TESTS}/replay/main.odin", "expected = string(seen[wanted][:])",
                        'expected = fmt.tprintf("%s", string(seen[wanted][:]))', "stale", 3, "temporary"),
    "formatted_id": (f"{TESTS}/replay/main.odin", "id = draft_id(drafts)",
                     'copy(id[:], fmt.tprintf("%032d", drafts))', "ready", 1, "temporary"),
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
        text, _ = test_run(self.run, label, binary, names, count, expect)
        if not one_summary(text, count, failed=expect == (1,)):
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


def suite_inventory(folder):
    """The package in `folder` declares exactly the pinned tests, in any order.
    Its only Odin source is SUITE_SOURCE, and each `@` there begins a line of one
    of two exact layouts, so no test can be declared out of this count."""
    sources = sorted(path.name for path in Path(folder).iterdir() if path.name.endswith(".odin"))
    if sources != [SUITE_SOURCE]:
        raise Failed(f"the suite's sources are {sources}, expected {SUITE_SOURCE} alone")
    text = (Path(folder) / SUITE_SOURCE).read_text()
    declared = re.findall(r"^@\(test\)\n(\w+) ::", text, re.M)
    private = re.findall(r'^@\(private = "file"\)$', text, re.M)
    if text.count("@") != len(declared) + len(private):
        raise Failed("the suite has an attribute in an unsupported layout")
    if sorted(declared) != sorted(SUITE_TESTS):
        differing = sorted(set(declared) ^ set(SUITE_TESTS))
        raise Failed(f"the suite declares {len(declared)} tests, expected {SUITE_COUNT}; differing: {differing}")


def suite_selection():
    return [f"{SUITE_PACKAGE}.{name}" for name in SUITE_TESTS]


def suite(gate, mode, source=SUITE):
    suite_inventory(ROOT / source)
    binary = gate.build_tests(f"suite-{mode}", source, [f"-o:{mode}"])
    gate.selected(f"suite-{mode}", binary, suite_selection(), SUITE_COUNT)


def listed(gate, path, mode):
    package = path.rsplit("/", 1)[1]
    names = qualified(path, LISTED[path])
    flags = ["-vet-packages:main"] if path == "odin/cmd/noko" else []
    binary = gate.build_tests(f"{package}-{mode}", path, [f"-o:{mode}", *flags])
    gate.selected(f"{package}-{mode}", binary, names, len(names))
    if package == "webhost":
        for selected in DRAFT_RECOVERY:
            gate.selected(f"{selected}-{mode}", binary, [selected], 1)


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


MUTANT_TARGET = {
    "launch_before_check": "webhost.editor_draft_launch_recovery",
    "source_replaced": "webhost.editor_draft_save_recovery",
}
COMBINED = "webhost.editor_publication_failures_keep_source_and_recover"


def test_mutant(gate, name, tree_of):
    tree = tree_of(gate.work, name)
    # A build failure is fatal here, never a rejection of the mutant.
    binary = gate.build_tests(name, tree / "odin/webhost", check_modes.plain())
    target = MUTANT_TARGET[name]
    for select in (COMBINED, *DRAFT_RECOVERY):
        fails = select in (COMBINED, target)
        text = gate.selected(f"mutant-{name}-{select}", binary, [select], 1, expect=(1 if fails else 0,))
        if fails and (not failed_row(text, select) or not diagnosed(name, text)):
            raise Failed(f"mutant {name} did not fail its own assertion in {select}")
        if memory_fault(text):
            raise Failed(f"mutant {name}: bad memory in {select}")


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


def replay_record(count):
    """The whole output of a replay that compared every row of `count` traces."""
    return f"replayed {count} traces\n"


def changed_init(trace, target):
    """`trace` with another `out` in the model's init, written to `target`."""
    data = json.loads(Path(trace).read_text())
    if data["states"][0]["out"] != "ok":
        raise Failed("the witness does not start with an accepted init")
    data["states"][0]["out"] = "conflict"
    target.write_text(json.dumps(data))
    return target


def changed_serial(trace, target, row, slot, was):
    """`trace` with one age raised by one, written to `target`: the store's at
    `row`, or that of the slot `slot` there."""
    data = json.loads(Path(trace).read_text())
    holder = data["states"][row] if slot is None else data["states"][row]["slots"][slot]
    if holder["serial"] != {"#bigint": str(was)}:
        raise Failed("the witness does not hold the expected age")
    holder["serial"] = {"#bigint": str(was + 1)}
    target.write_text(json.dumps(data))
    return target


# (label, row, slot or None for the store, age there, field) of each changed age
# of the `ready` witness
CHANGED_SERIALS = (("init-serial", 0, None, 0, "store_serial"), ("slot-serial", 1, 0, 1, "serial"))


def violation_report(text):
    """Whether `text` reports exactly one violation and nothing that contradicts
    it. A named invariant must be `safe`; the report may leave the name out."""
    lines = [ANSI.sub("", line).rstrip() for line in text.splitlines()]
    verdicts = [line for line in lines if line.startswith("[")]
    names = [line.strip() for line in lines if "❌" in line]
    errors = [line for line in lines if line.startswith("error")]
    return (len(verdicts) == 1 and VIOLATION.fullmatch(verdicts[0]) is not None
            and names in ([], ["❌ safe"]) and errors in ([], ["error: Invariant violated"]))


def itf_number(value):
    """The integer of one ITF number; anything else raises."""
    if set(value) != {"#bigint"} or not re.fullmatch(r"-?[0-9]{1,18}", value["#bigint"]):
        raise ValueError("not an ITF number")
    return int(value["#bigint"])


def only_late_change(state, late):
    """Every clause of `safe` in drafts.qnt over one ITF row of two slots, where
    the clause `not(lateChange)` alone holds `late` in place of False."""
    slots, live = state["slots"], 0
    if len(slots) != 2:
        return False
    for slot in slots:
        name, turn, revision = slot["state"], slot["live"], itf_number(slot["rev"])
        if not isinstance(turn, bool):
            return False
        live += turn
        if (turn and name not in ("running", "discarded")) or (name in ("ready", "rejected") and revision <= 0) \
                or (name in ("running", "failed", "discarded") and revision != 0):
            return False
    return live <= 1 and state["savedGood"] is True and state["lateChange"] is late


def late_answer_violation(data):
    """Whether the last step of the ITF trace `data` is the answer that the
    edited guard lets through: a live discarded slot at revision 0 takes it,
    gets the next revision and breaks `safe` for the first time, by its late
    change alone."""
    try:
        states = json.loads(data)["states"]
        before, after = states[-2], states[-1]
        index = itf_number(after["inSlot"])
        if not 0 <= index < len(before["slots"]) or len(after["slots"]) != len(before["slots"]):
            return False
        was, now = before["slots"][index], after["slots"][index]
        good, revision = after["inGood"], itf_number(before["nextRev"])
        return (all(only_late_change(state, False) for state in states[:-1]) and only_late_change(after, True)
                and after["op"] == "answer" and after["out"] == "taken" and isinstance(good, bool)
                and was["state"] == "discarded" and was["live"] is True and itf_number(was["rev"]) == 0
                and now["state"] == ("ready" if good else "rejected") and now["live"] is False
                and now["good"] is good and revision > 0 and itf_number(now["rev"]) == revision)
    except (ValueError, KeyError, TypeError, IndexError, RecursionError):
        return False


def model_control(gate, control, explore, witness, popen=None):
    """The edited model must violate `safe`, its one selected invariant, through
    its one edited guard and write that run to `witness`, which no earlier run
    made."""
    if [option for option in explore if option.startswith("--invariant")] != ["--invariant=safe"]:
        raise Failed("the model control must select `safe` alone")
    if witness.exists():
        raise Failed(f"the control trace {witness.name} exists before its run")
    text = gate.run("quint-control", ["quint", "run", control, *explore, "--out-itf", witness], expect=(1,),
                    popen=popen)
    if not violation_report(text):
        raise Failed("the model control did not report a violation of `safe`")
    if not witness.is_file() or not late_answer_violation(witness.read_bytes()):
        raise Failed("the model control did not show a late answer that changed a discarded draft")


def build_replay(gate, name, edit):
    tree = replay_tree(gate.work / f"tree-{name}", edit)
    binary = gate.work / f"replay-{name}"
    gate.run(f"mutant-build-{name}", ["odin", "build", tree / TESTS / "replay", *check_modes.plain(), f"-out:{binary}"])
    return binary


def replay_mutant(gate, label, binary, trace, row, field):
    text = gate.run(label, [binary, trace], expect=(1,))
    if not diverges(text, trace, row, field):
        raise Failed(f"{label} did not first diverge at row {row} field {field}")


def model(gate, faults):
    traces = gate.folder("traces")
    gate.run("quint-check", [".raven/raven", "quint", "check", MODEL])
    gate.run("quint-runs", ["quint", "test", MODEL, "--main=workflow_drafts", "--match=_run$", "--backend", "rust",
                            f"--seed={SEED}", "--out-itf", f"{traces}/{{test}}.itf.json"])
    gate.run("quint-invariant", ["quint", "run", MODEL, *EXPLORE])
    if faults:
        text = (ROOT / MODEL).read_text()
        old, new = MODEL_CONTROL
        if text.count(old) != 1:
            raise Failed("the model control no longer names one decision")
        folder = gate.folder("model-control")
        (folder / "drafts.qnt").write_text(text.replace(old, new))
        model_control(gate, folder / "drafts.qnt", EXPLORE, folder / "violation.itf.json")
    witnesses = [traces / f"{name}_run.itf.json" for name in RUNS]
    if sorted(traces.glob("*.itf.json")) != sorted(witnesses):
        raise Failed("witness traces differ from the required set")
    replay = gate.work / "replay"
    gate.run("replay-build", ["odin", "build", f"{TESTS}/replay", *check_modes.plain(), "-vet", f"-out:{replay}"])
    if gate.run("replay", [replay, *witnesses]) != replay_record(len(RUNS)):
        raise Failed("replay did not cover every witness")
    # Repeated ready and stale traces: the same ids again, and no temporary request.
    repeated = [traces / f"{name}_run.itf.json" for name in ("ready", "stale", "ready", "stale")]
    if gate.run("replay-repeated", [replay, *repeated]) != replay_record(len(repeated)):
        raise Failed("replay did not cover every repeated witness")
    # The same binary and inputs with one comparison left out count one trace less.
    if gate.run("replay-omitted", [replay, "omit-one", *witnesses]) != replay_record(len(RUNS) - 1):
        raise Failed("replay counted a trace with an omitted comparison")
    changed = changed_init(witnesses[0], gate.folder("init-out") / witnesses[0].name)
    replay_mutant(gate, "replay-init-out", replay, changed, 0, "out")
    ready = witnesses[RUNS.index("ready")]
    for label, row, slot, was, field in CHANGED_SERIALS:
        copy = changed_serial(ready, gate.folder(label) / ready.name, row, slot, was)
        replay_mutant(gate, f"replay-{label}", replay, copy, row, field)
    if faults:
        for name, (rel, old, new, witness, row, field) in REPLAY_MUTANTS.items():
            binary = build_replay(gate, name, (rel, old, new))
            replay_mutant(gate, f"mutant-{name}", binary, traces / f"{witness}_run.itf.json", row, field)
        binary = build_replay(gate, "refused_slot", REFUSED_SLOT)
        for witness, row in REFUSED_ROWS:
            replay_mutant(gate, f"mutant-refused-slot-{witness}", binary, traces / f"{witness}_run.itf.json", row, "slot")


CUSTODY_CONTROLS = "fixture custody controls rejected missing closure, a held lock and a replaced lock"
CUSTODY_CASES = ("fixture custody: stall_with_child host reaped and unobserved holder released",
                 "fixture custody: die_before_note host reaped and unobserved holder released")


def journey_record(binaries):
    """The whole output of journey.py over `binaries` executables."""
    lines = [CUSTODY_CONTROLS, "ok journey controls"]
    for index in range(binaries):
        for name in SCENARIOS:
            if name == "abandoned":
                lines.extend(CUSTODY_CASES)
            lines.append(f"ok binary {index} {name}")
    lines.append(f"workflow draft journey ok with {binaries} noko build(s)")
    return "".join(f"{line}\n" for line in lines)


def journey_run(gate, label, command, binaries, popen=None):
    """Exit zero and every scenario of every binary, in order, and nothing else."""
    if gate.run(label, command, popen=popen) != journey_record(binaries):
        raise Failed(f"{label} did not complete every scenario of {binaries} builds")


def journey(gate, modes):
    binaries = []
    for mode in modes:
        binary = gate.work / f"noko-{mode}"
        gate.run(f"noko-build-{mode}", [
            "odin", "build", "odin/cmd/noko", "-vet", "-vet-packages:main,webcli,webhost,localweb,webeditor",
            f"-o:{mode}", f"-out:{binary}"])
        binaries.append(binary)
    journey_run(gate, "journey", ["python", "-B", f"{TESTS}/journey.py", gate.folder("journey"), *binaries],
                len(binaries))


def test_jobs(gate, modes, faults, tree_of):
    return [*[lambda mode=mode: suite(gate, mode) for mode in modes],
            *[lambda path=path, mode=mode: listed(gate, path, mode) for path in LISTED for mode in modes],
            *([lambda name=name: test_mutant(gate, name, tree_of) for name in TEST_MUTANTS] if faults else [])]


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


def check_transcripts(gate):
    """The journey verdict over real logs of scripted commands."""
    def run(said, binaries, status=0):
        journey_run(gate, "control-journey", ["scripted", "journey"], binaries,
                    popen=ScriptedChild(said.encode(), (status,), b""))

    for binaries in (1, 2):
        clean = journey_record(binaries)
        lines = clean.splitlines(keepends=True)
        run(clean, binaries)
        refused = {
            "silence": "",
            "the summary alone": lines[-1],
            "a skipped scenario": "".join(lines[:2] + lines[3:]),
            "a repeated scenario": "".join(lines[:3] + lines[2:]),
            "swapped scenarios": "".join([*lines[:2], lines[3], lines[2], *lines[4:]]),
            "a missing build": "".join([*lines[:2 + (len(SCENARIOS) + len(CUSTODY_CASES)) * (binaries - 1)],
                                         lines[-1]]),
            "an omitted custody control": "".join(lines[1:]),
            "an omitted forced death": clean.replace(f"{CUSTODY_CASES[0]}\n", "", 1),
            "an omitted early parent death": clean.replace(f"{CUSTODY_CASES[1]}\n", "", 1),
            "CRLF endings": clean.replace("\n", "\r\n"),
            "a CR ending": clean.replace("\n", "\r", 1),
        }
        for what, said in refused.items():
            expect_failed(lambda said=said: run(said, binaries), f"a journey with {what}")
        expect_failed(lambda: run(clean, binaries, status=1), "a complete journey with exit 1")


def check_serials(work):
    """A changed age is one field of one row, and only of the witness that
    holds it."""
    number = lambda value: {"#bigint": str(value)}
    states = [{"serial": number(0), "slots": [{"serial": number(0)}]},
              {"serial": number(1), "slots": [{"serial": number(1)}]}]
    trace = work / "serial-witness.json"
    trace.write_text(json.dumps({"states": states}))
    for label, row, slot, was, _ in CHANGED_SERIALS:
        target = changed_serial(trace, work / f"changed-{label}.json", row, slot, was)
        expected = json.loads(json.dumps(states))
        holder = expected[row] if slot is None else expected[row]["slots"][slot]
        holder["serial"] = number(was + 1)
        check(json.loads(target.read_text()) == {"states": expected}, f"{label} changed another field")
        expect_failed(lambda: changed_serial(trace, work / "refused.json", row, slot, was + 5),
                      f"{label} of another age")


def check_counts():
    """The replay count is the whole output."""
    check(replay_record(8) == "replayed 8 traces\n", "the replay record")
    for text in ("replayed 7 traces\n", "replayed 18 traces\n", "x replayed 8 traces\n", "replayed 8 traces",
                 "replayed 8 traces\nreplayed 8 traces\n"):
        check(text != replay_record(8), f"{text!r} counted as a full replay")


def control_trace(good=True, between=False, late=True, change=None, **answer):
    """A begin, a discard of the live turn and its answer through the edited
    guard, as ITF. `between` adds a second discard before the answer. `answer`
    replaces fields of the last state; `was` and `now` replace fields of the
    answered slot before and after it. `change` edits the list of states."""
    def number(value):
        return {"#bigint": str(value)}

    def slot(state, live, rev=0, kept=False):
        return {"state": state, "live": live, "rev": number(rev), "good": kept}

    def state(op, index, first, nextrev=1, out="ok", g=False, changed=False):
        return {"op": op, "inSlot": number(index), "inGood": g, "out": out, "nextRev": number(nextrev),
                "slots": [first, slot("none", False)], "savedGood": True, "lateChange": changed}

    dead = slot("discarded", True)
    was = answer.pop("was", {})
    now = {**slot("ready" if good else "rejected", False, 1, good), **answer.pop("now", {})}
    steps = [state("init", -1, slot("none", False)), state("begin", 0, slot("running", True)),
             state("discard", 0, dead, out="cancel")]
    if between:
        steps.append(state("discard", 0, dead, out="cancel"))
    steps[-1]["slots"][0] = {**dead, **was}
    last = state("answer", 0, now, nextrev=2, out="taken", g=good, changed=late)
    states = [*steps, {**last, **answer}]
    if change is not None:
        change(states, slot)
    return json.dumps({"states": states}).encode()


@fault_controls.rehearsal
def check_model_control(gate, work):
    """The control verdict on scripted runs of the edited model: first the trace
    under one good report, then the report over one good trace."""
    record = "[violation] Found an issue (5ms).\n"
    named = record + "  ❌ safe\nerror: Invariant violated\n"

    def run(name, data, said=named, waits=(1,), existing=False, explore=EXPLORE):
        witness = work / f"{name}.itf.json"
        child = ScriptedChild(said.encode(), waits, b"")
        commands = []

        def popen(cmd, stdout, **options):
            commands.append(cmd)
            if data is not None:
                witness.write_bytes(data)
            return child(cmd, stdout, **options)

        if existing:
            witness.write_bytes(data)
        model_control(gate, work / "drafts.qnt", explore, witness, popen=popen)
        check([part for part in commands[0] if part.startswith("--invariant")] == ["--invariant=safe"],
              "the control command selects another invariant")

    run("late", control_trace())
    run("late-rejected", control_trace(good=False))
    run("late-after-steps", control_trace(between=True))
    for name, data in {
            "no-violation": control_trace(late=False),
            "running-at-zero": control_trace(now={"state": "running", "rev": {"#bigint": "0"}}),
            "kept-at-zero": control_trace(now={"rev": {"#bigint": "0"}}),
            "still-live": control_trace(now={"live": True}),
            "ignored": control_trace(out="ignored"),
            "other-result": control_trace(now={"state": "rejected"}),
            "other-good": control_trace(now={"good": False}),
            "other-revision": control_trace(now={"rev": {"#bigint": "2"}}),
            "unchanged-slot": control_trace(now={"state": "discarded", "live": False, "rev": {"#bigint": "0"}}),
            "not-discarded": control_trace(was={"state": "running"}),
            "not-live": control_trace(was={"live": False}),
            "old-revision": control_trace(was={"rev": {"#bigint": "1"}}),
            "not-an-answer": control_trace(op="fail"),
            "no-slot": control_trace(inSlot={"#bigint": "-1"}),
            "past-the-slots": control_trace(inSlot={"#bigint": "2"}),
            "plain-number": control_trace(inSlot=0),
            # Another clause of `safe` broken, before the last row or in it.
            "earlier-bad-save": control_trace(change=lambda states, _: states[1].__setitem__("savedGood", False)),
            "earlier-second-live": control_trace(change=lambda states, slot: states[1]["slots"].__setitem__(
                1, slot("running", True))),
            "earlier-kept-at-zero": control_trace(change=lambda states, slot: states[1]["slots"].__setitem__(
                1, slot("ready", False))),
            "earlier-running-revision": control_trace(change=lambda states, slot: states[1]["slots"].__setitem__(
                1, slot("failed", False, 1))),
            "earlier-live-kept": control_trace(change=lambda states, slot: states[0]["slots"].__setitem__(
                1, slot("saved", True))),
            "last-bad-save": control_trace(savedGood=False),
            "last-second-live": control_trace(change=lambda states, slot: states[-1]["slots"].__setitem__(
                1, slot("saved", True))),
            "last-kept-at-zero": control_trace(change=lambda states, slot: states[-1]["slots"].__setitem__(
                1, slot("rejected", False))),
            "one-slot": control_trace(change=lambda states, _: states[1]["slots"].pop()),
            "malformed": b"{", "empty": b'{"states": []}', "missing": None}.items():
        expect_failed(lambda: run(name, data), f"a control trace: {name}")

    run("unnamed", control_trace(), said=record)
    run("timed", control_trace(), said="[violation] Found an issue (5ms at 200 traces/second).\n  ❌ safe\n")
    for name, said in {
            "negative": "[ok] No violation found (5ms).\n",
            "another-invariant": record + "  ❌ other\n",
            "a-second-invariant": named + "  ❌ other\n",
            "mixed": "[ok] No violation found (5ms).\n" + named,
            "repeated": record + named,
            "malformed-record": "[violation] Found an issue\n",
            "another-error": named + "error: Runtime error\n",
            "diagnostic-alone": "error: Invariant violated\n",
            "a-word-alone": "no violation found\n"}.items():
        expect_failed(lambda: run(f"report-{name}", control_trace(), said=said), f"a control report: {name}")

    for name, waits in (("usage", (2,)), ("signal", (-9,)), ("timeout", (None, 1)), ("passed", (0,))):
        expect_failed(lambda: run(name, control_trace(), waits=waits), f"a control run: {name}")
    expect_failed(lambda: run("stale", control_trace(), existing=True), "a control trace from an earlier run")
    expect_failed(lambda: run("wide", control_trace(), explore=[*EXPLORE, "--invariants=other"]),
                  "a control with a second invariant")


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


@fault_controls.rehearsal
def check_mutant_rows(work, logs):
    """A seeded test gets credit for its own failure row, not for its name in a
    diagnostic or for the same test name of another package."""
    test = qualified("odin/webhost", LISTED["odin/webhost"])[0]
    for name in TEST_MUTANTS:
        # The last case prints the row only as a second line of a diagnostic.
        for number, (row, quoted, accepted) in enumerate((
                (test, False, True), ("webcli." + LISTED["odin/webhost"][0], False, False), (test, True, False))):
            def answer(command, name=name, row=row, quoted=quoted):
                if command[0] == "odin":
                    return 0, b""
                selected = command[-1].removeprefix("-tests:")
                if selected not in (test, MUTANT_TARGET[name]):
                    return 0, b"Finished 1 test in 1ms. The test was successful.\n"
                if selected != test:
                    return scripted_tests(command, targets=MUTANT_TARGET)
                note = f"[INFO ] --- selected {test}\n" + (f" - {row}\n" if quoted else "")
                listed = "" if quoted else f" - {row}\n"
                return 1, (f"{note}{record(name)}"
                           f"Finished 1 test in 1ms. The test failed.\n{listed}").encode()

            for root in (work, logs):
                (root / f"row-{name}-{number}").mkdir(mode=0o700)
            gate = Gate(work / f"row-{name}-{number}", logs / f"row-{name}-{number}",
                        popen=Recorder(lambda command: answer([str(part) for part in command])))
            try:
                test_mutant(gate, name, lambda root, seed: root / f"tree-{seed}")
                credited = True
            except Failed:
                credited = False
            check(credited is accepted, f"{name}: the row {row}, quoted {quoted}, gave credit {credited}")


def scripted_tests(command, fault=None, targets=None):
    """What a correct build or test binary would answer, without compiling."""
    command = [str(part) for part in command]
    if command[0] == "odin":
        return (1, b"Error: cannot build\n") if fault == "build" else (0, b"")
    names = [part.removeprefix("-tests:").split(",") for part in command[1:] if part.startswith("-tests:")]
    count = len(names[0]) if names else SUITE_COUNT
    if fault == "selection" and names:
        count = 0
    # A selection with another package finds nothing in the suite.
    if names and Path(command[0]).name.startswith("tests-suite-"):
        count = sum(name in suite_selection() for name in names[0])
        if fault == "selection":
            count = 0
    plural = "" if count == 1 else "s"
    for name, target in (targets or {}).items():
        if command[0].endswith(f"/tests-{name}") and names[0][0] in (COMBINED, target):
            return 1, f"{record(name)}Finished {count} test{plural} in 1ms. The test failed.\n - {names[0][0]}\n".encode()
    verdict = "The test was successful." if count == 1 else "All tests were successful."
    return 0, f"Finished {count} test{plural} in 1ms. {verdict}\n".encode()


def check_inventory(work, logs):
    """The pinned names, not their number, make the suite, and all of them run."""
    check(len(set(SUITE_TESTS)) == SUITE_COUNT, "the pinned suite names")
    declared = lambda names: "".join(f"@(test)\n{name} :: proc(t: ^testing.T) {{\n}}\n" for name in names)
    header = "#+test\npackage workflow_draft_suite\n\n"
    extra = "another :: proc(t: ^testing.T) {\n}\n"

    def folder(label, text):
        path = work / f"suite-{label}"
        path.mkdir(mode=0o700)
        (path / SUITE_SOURCE).write_text(header + text)
        return path

    def refused(path, what):
        """The run that `suite` makes of `path` fails before any command."""
        recorder = Recorder(scripted_tests)
        gate = Gate(work, logs, popen=recorder)
        expect_failed(lambda: suite(gate, "none", path), what)
        check(recorder.commands == [], f"{what}: a command ran")

    suite_inventory(folder("declared", declared(SUITE_TESTS)))
    second = folder("second-source", declared(reversed(SUITE_TESTS)))
    suite_inventory(second)
    (second / "extra_test.odin").write_text(f"{header}@(test)\n{extra}")
    refused(second, "a suite with a test in a second source")
    for label, names in (
            ("replaced", [n if n != "failed_allocation_keeps_the_draft" else "another" for n in SUITE_TESTS]),
            ("duplicate", [*SUITE_TESTS[:-1], SUITE_TESTS[0]]),
            ("repeated", [*SUITE_TESTS, SUITE_TESTS[0]]),
            ("omission", SUITE_TESTS[1:]),
            ("extra", [*SUITE_TESTS, "another"])):
        refused(folder(label, declared(names)), f"a suite with the {label} case")
    for label, attribute in (("indented", "\t@(test)\n"), ("bare", "@test\n"), ("valued", "@(test=true)\n"),
                             ("listed", '@(private, test)\n'), ("spaced", "@ (test)\n"),
                             ("same-line", "@(test) ")):
        refused(folder(label, declared(SUITE_TESTS) + attribute + extra), f"a suite with a {label} test attribute")
    wrong = [f"-tests:{','.join(f'suite.{name}' for name in SUITE_TESTS)}"]
    check(scripted_tests(["/t/tests-suite-none", *wrong])[1].startswith(b"Finished 0 tests "), "a wrong selector")

    def short(command):
        said = b"Finished 9 tests in 1ms. All tests were successful.\n"
        return (0, b"") if str(command[0]) == "odin" else (0, said)

    gate = Gate(work, logs, popen=Recorder(short))
    expect_failed(lambda: suite(gate, "none"), "a short suite")

    def twice(command):
        said = "".join(f"Finished {count} tests in 1ms. All tests were successful.\n" for count in (SUITE_COUNT, 9))
        return (0, b"") if str(command[0]) == "odin" else (0, said.encode())

    for path in (work / "twice", logs / "twice"):
        path.mkdir(mode=0o700)
    gate = Gate(work / "twice", logs / "twice", popen=Recorder(twice))
    expect_failed(lambda: suite(gate, "none"), "a suite with a second count")


@fault_controls.rehearsal
def check_launches(work, logs):
    """The test jobs build each binary once, select tests at run time, keep two
    workers and join every child, also when one of them fails."""
    modes = check_modes.select(("none", "speed"))
    trees = lambda base, name: base / f"tree-{name}"
    recorder = Recorder(lambda command: scripted_tests(command, targets=MUTANT_TARGET), delay=0.05)
    gate = Gate(work / "planned", logs / "planned", popen=recorder)
    jobs = test_jobs(gate, modes, True, trees)
    failures = pooled(jobs)
    check(not failures, f"scripted test jobs failed: {failures}")
    check(joined_within(recorder, WORKERS), f"peak {recorder.peak}, {recorder.active} open, {recorder.joined} of {len(recorder.commands)} joined")
    expected = {}
    for mode in modes:
        expected[(SUITE, f"-o:{mode}")] = [tuple(suite_selection())]
        for path, names in LISTED.items():
            expected[(path, f"-o:{mode}")] = [tuple(qualified(path, names))]
        expected[("odin/webhost", f"-o:{mode}")] += [
            ("webhost.editor_draft_launch_recovery",), ("webhost.editor_draft_save_recovery",)]
        expected[("odin/webhost", f"-o:{mode}")].sort()
    host = sorted([(COMBINED,), ("webhost.editor_draft_launch_recovery",), ("webhost.editor_draft_save_recovery",)])
    for name in TEST_MUTANTS:
        expected[(str(gate.work / f"tree-{name}" / "odin/webhost"), "".join(check_modes.plain()))] = host
    found = test_launches(recorder.commands)
    check(found == expected, f"test launches {found}")
    clean_recorder = Recorder(scripted_tests)
    clean_gate = Gate(work / "ordinary", logs / "ordinary", popen=clean_recorder)
    (logs / "ordinary").mkdir(mode=0o700)
    check(not pooled(test_jobs(clean_gate, modes, False, trees)), "ordinary scripted jobs failed")
    clean = {key: launches for key, launches in expected.items() if key[0] in (SUITE, *LISTED)}
    check(test_launches(clean_recorder.commands) == clean, "ordinary plan included a fault or missed a clean launch")
    clean_host = ("odin/webhost", f"-o:{next(iter(modes))}")
    recovery_launch = ("webhost.editor_draft_launch_recovery",)
    recovery_save = ("webhost.editor_draft_save_recovery",)
    for bad in ([item for item in found[clean_host] if item not in (recovery_launch, recovery_save)],
                [item for item in found[clean_host] if item != recovery_launch],
                sorted(recovery_save if item == recovery_launch else item for item in found[clean_host]),
                sorted((COMBINED,) if item == recovery_launch else item for item in found[clean_host])):
        check({**found, clean_host: bad} != expected, "a substituted or omitted recovery selection passed")

    for name in TEST_MUTANTS:
        target = MUTANT_TARGET[name]
        wrong = next(select for select in DRAFT_RECOVERY if select != target)

        def cross_failure(command):
            return scripted_tests([part.replace("-tests:" + target, "-tests:" + wrong)
                                    if part == "-tests:" + target else part
                                    for part in map(str, command)], targets=MUTANT_TARGET)

        (logs / f"cross-{name}").mkdir(mode=0o700)
        gate = Gate(work / f"cross-{name}", logs / f"cross-{name}", popen=Recorder(cross_failure))
        try:
            test_mutant(gate, name, trees)
        except Failed:
            pass
        else:
            check(False, f"{name}: a swapped mutant target passed")
    for fault in ("build", "selection"):
        recorder = Recorder(lambda command: scripted_tests(command, fault, MUTANT_TARGET), delay=0.01)
        gate = Gate(work / fault, logs / fault, popen=recorder)
        check(pooled(test_jobs(gate, modes, True, trees)), f"a {fault} fault was accepted")
        check(joined_within(recorder, WORKERS), f"{fault}: peak {recorder.peak}, {recorder.active} open, "
              f"{recorder.joined} of {len(recorder.commands)} joined")
    launch_controls(check, test_launches, ["odin", "build", "x", "-build-mode:test", "-o:none", "-out:b"])


@fault_controls.rehearsal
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
    for name in ("planned", "build", "selection", "inventory"):
        (work / name).mkdir(mode=0o700)
        (logs / name).mkdir(mode=0o700)
    gate = Gate(work, logs)
    check_evidence(gate)
    check_divergences(gate)
    check_diagnostics()
    check_mutant_rows(work, logs)
    check_transcripts(gate)
    check_counts()
    check_serials(work)
    check_model_control(gate, work)
    check_inventory(work / "inventory", logs / "inventory")
    check_launches(work, logs)
    check_stage(work)


def main():
    faults = fault_controls.wanted("verify:workflow-draft", [
        ("model invariant", MODEL, MODEL_CONTROL[0]),
        ("refused slot", REFUSED_SLOT[0], REFUSED_SLOT[1]),
        *((name, file, old) for name, (file, old, *_) in REPLAY_MUTANTS.items()),
        *((name, file, old) for name, (file, old, *_) in TEST_MUTANTS.items()),
    ])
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
    failures = pooled([lambda: boundaries(gate), lambda: model(gate, faults), lambda: journey(gate, modes),
                       *test_jobs(gate, modes, faults, host_tree if faults else None)])
    if failures:
        sys.exit("workflow-draft gate failed: " + "; ".join(failures))
    print(f"workflow-draft gate ok, {check_modes.describe(modes)}; logs {logs}", flush=True)


if __name__ == "__main__":
    main()
