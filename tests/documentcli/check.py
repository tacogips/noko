"""Gate for the document operator: connector catalog, operator projection, `noko document`.

Package boundaries (transitive), Raven Lean, unit tests in checked and optimized builds,
an independent catalog consumer, private-symbol compile controls, Quint exploration with
ITF replay through production resolve, execute and advance, the shipped CLI run from an
isolated working directory and HOME against exact oracles in both compile modes (and the
build:noko binary), and targeted negative controls between pristine passes. Each clean test
package is built once per mode and its binary reused for the final run. A seeded unit
defect counts only for its one mapped expectation (tests/anydoc/seeded.py) and a replay
control only for its one field and values. At most two jobs run at once. Run through
`.raven/raven builds run` so RAVEN_RUN_DIR is private scratch. Complete logs and a summary
stay under .raven. No shell, no network, no account, no desktop."""
import functools
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import threading
from concurrent.futures import ThreadPoolExecutor
from unittest import mock
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "tests/parallel"))
import pool  # noqa: E402
sys.path.append(str(ROOT / "tests/anydoc"))
import seeded  # noqa: E402  (read only helper: one mapped expectation per mutant)
CATALOG = ROOT / "odin/connectors/catalog"
CLI = ROOT / "odin/documentcli"
OPERATOR = ROOT / "odin/operator"
TESTS = ROOT / "tests/documentcli"
SEEDS = 20
STEPS = 14
# The bound on one command of this gate.
PROCESS_LIMIT = 1800
VET = "-vet-packages:main,aicli,pdfcli,flowgraph,flowapi,flowrun,operator,documentcli,connector_catalog"

UNIT_CONTROLS = {
    # define: (package, test name prefix, {mutant: the one expectation that must fail})
    "CATALOG_MUTANT": (CATALOG, "connector_catalog", {
        "grant_bypass": seeded.Expect(
            "refusals_have_distinct_causes", None,
            "testing.expect_value(t, r.refusal, Refusal.No_Grant)",
            r"expected r\.refusal to be No_Grant, got None[ \t]*$",
            "expected r.refusal to be No_Grant, got None"),
        "kib_off_by_one": seeded.Expect(
            "boundary_vectors", None,
            'if r.refusal != .None {testing.expectf(t, r.refusal == .Bad_Value, "vector %q refused as %v", l, r.refusal)}',
            r'vector "kib (input 250001|output 7813) false" refused as Rejected[ \t]*$',
            'vector "kib input 250001 false" refused as Rejected'),
    }),
    "DOCUMENTCLI_MUTANT": (CLI, "documentcli", {
        # `untouched` reports at its caller's line.
        "touch_on_refusal": seeded.Expect(
            "catalog_refusals_touch_nothing", None, 'untouched(t, f, "refusal")',
            r"refusal touched the host: 1 0 0 1[ \t]*$", "refusal touched the host: 1 0 0 1"),
        "failure_exit_zero": seeded.Expect(
            "exact_json_and_exit_codes", None, "testing.expect_value(t, code, 1)",
            r"expected code to be 1, got 0[ \t]*$", "expected code to be 1, got 0"),
        "bypass_mount": seeded.Expect(
            "nonlocal_before_open", None, 'testing.expectf(t, refused_before_open, "nonlocal root reached open")',
            r"nonlocal root reached open[ \t]*$", "nonlocal root reached open"),
    }),
}
REPLAY_CONTROLS = {
    # mutant define: (field, expected by the model, actual) at step 1 of refuse_grant_run
    "DOCUMENTCLI_MUTANT=touch_on_refusal": ("admission.reached_host", "0", "1"),
    "CATALOG_MUTANT=grant_bypass": ("st.refusal", "no_grant", "none"),
}
# Named witnesses that keep a refusal across absorbing actions. The clean replay runs
# them together and repeatedly, under the driver's tracked allocator.
REFUSAL_WITNESSES = ("refused_absorbs_run", "root_open_run")
# Allocators and calls that would put replay storage outside the driver's tracker.
UNTRACKED = ("heap_allocator", "default_allocator", "context.allocator =")
# The private compile controls: (line of the offending expression, its whole diagnostic).
NEGATIVES = {
    "private_table": (7, r"'TABLE' is not exported by 'catalog'"),
    "private_hex": (13, r"'HEX' is not exported by 'documentcli'"),
    "private_resolve": (8, r"'resolve_table' is not exported by 'catalog'"),
    "bad_tag": (8, r"""Cannot convert untyped value '"convert"' to 'Request_Tag' from 'untyped string'"""),
}
# A control that is not a single file of negative/: its source and the define that
# selects the private access. Without the define the same source must compile.
ESCAPE_PROBE = ("escape_probe/private_hex.odin", "-define:DOCUMENTCLI_PRIVATE_PROBE=true")
NO_GRANT = "noko: document: refused: no_grant"
# The same verdict for the clean binary on a trace whose refusal was changed.
CHANGED_EXPECTATION = ("st.refusal", "bad_value", "no_grant")
CLI_CONTROLS = {
    # mutant define: (sections, verdict over the failures and observed cases)
    "CATALOG_MUTANT=grant_bypass": (("refusals",), "grant_bypass_refusal"),
    "DOCUMENTCLI_MUTANT=failure_exit_zero": (("policy", "convert"), "exit_zero_refusal"),
}


def grant_bypass_refusal(fails, seen):
    """Why the run does not prove the bypass, or None. Without the grant check every
    ungranted call reaches the missing directory and is refused by the root."""
    rows = [s for s in seen if s.want == NO_GRANT]
    if not rows:
        return "no ungranted case ran"
    for row in rows:
        got = (row.returncode, row.stdout, row.stderr)
        if got != (1, b"", b"noko: document: root: open\n"):
            return f"{row.what}: {got!r}"
    return None if fails else "the oracle accepted the bypass"


def exit_zero_refusal(fails, seen):
    """The stopped batch must still be reported exactly, with exit status 0."""
    rows = [s for s in seen if s.what == "stop policy"]
    if len(rows) != 1:
        return f"{len(rows)} stop policy cases ran"
    row = rows[0]
    if row.returncode != 0 or row.stderr != b"":
        return f"stop policy: exit {row.returncode}, stderr {row.stderr[:120]!r}"
    if row.stdout != row.want or b'"reason":"stopped"' not in row.stdout:
        return f"stop policy: not the stopped response {row.stdout[:200]!r}"
    return None if fails else "the oracle accepted exit status 0"


def golden_refusal(fails, seen, label):
    """Only the basic.csv batch may fail, and only by the changed golden word."""
    what = "convert basic.csv.."
    if len(fails) != 1 or not fails[0].startswith(f"{label}: {what}: stdout differs"):
        return f"not the one basic.csv difference: {fails[:3]}"
    rows = [s for s in seen if s.what == what]
    if len(rows) != 1:
        return f"{len(rows)} basic.csv batches ran"
    row = rows[0]
    if row.returncode != 1 or row.stderr != b"" or row.want is None:
        return f"{what}: exit {row.returncode}, stderr {row.stderr[:120]!r}"
    if row.want.count(b"alphb") != 1 or row.stdout != row.want.replace(b"alphb", b"alpha"):
        return f"{what}: another difference than alpha to alphb"
    return None


def check_cli_verdicts(require, seen_type):
    """Before any build: each command verdict accepts its case and nothing like it."""
    root = b"noko: document: root: open\n"

    def grant(code=1, out=b"", err=root):
        return [seen_type("refusal a", code, out, err, NO_GRANT)]

    require(grant_bypass_refusal(["x"], grant()) is None, "the genuine bypass was refused")
    for what, fails, seen in (("crash naming no_grant", ["x"], grant(-11, err=b"no_grant")),
                              ("exit", ["x"], grant(2)), ("stdout", ["x"], grant(out=b"{}")),
                              ("stderr", ["x"], grant(err=b"noko: document: refused: no_grant\n")),
                              ("timeout", ["x"], grant(None)), ("no case", ["x"], []), ("no failure", [], grant())):
        require(grant_bypass_refusal(fails, seen) is not None, f"grant bypass: {what} was accepted")
    stopped = b'{"reason":"stopped"}\n'

    def stop(code=0, out=stopped, err=b""):
        return [seen_type("stop policy", code, out, err, stopped)]

    require(exit_zero_refusal(["x"], stop()) is None, "the genuine exit 0 was refused")
    for what, seen in (("exit 1", stop(1)), ("wrong output at exit 0", stop(out=b'{"reason":"complete"}\n')),
                       ("stderr", stop(err=b"x")), ("no case", [])):
        require(exit_zero_refusal(["x"], seen) is not None, f"failure exit zero: {what} was accepted")
    want = b'{"markdown":"| alphb |"}\n'
    fails = ["g: convert basic.csv..: stdout differs\n got\n want"]

    def basic(out=want.replace(b"alphb", b"alpha"), code=1):
        return [seen_type("convert basic.csv..", code, out, b"", want)]

    require(golden_refusal(fails, basic(), "g") is None, "the genuine golden difference was refused")
    for what, bad, seen in (("an unrelated CSV failure", ["g: convert quoted.csv..: stdout differs"], basic()),
                            ("a second failure", fails * 2, basic()),
                            ("a wrong changed byte", fails, basic(want.replace(b"alphb", b"alphc"))),
                            ("another difference", fails, basic(want.replace(b"alphb", b"alpha") + b" ")),
                            ("a crash", fails, basic(code=-11))):
        require(golden_refusal(bad, seen, "g") is not None, f"golden: {what} was accepted")


def negative_verdict(name, code, text):
    """True only for exit 1 with the mapped diagnostic at its line. A source echo is
    indented, so only a line that starts with the path counts."""
    line, message = NEGATIVES[name]
    pattern = rf"^/[^\n]*/{re.escape(name)}\.odin\({line}:\d+\) Error: {message}[ \t]*$"
    return code == 1 and re.search(pattern, text, re.M) is not None


def check_negative_verdicts(require):
    """Before any check runs: only the mapped diagnostic proves a private control."""
    for name, (line, message) in NEGATIVES.items():
        plain = {"private_table": "'TABLE' is not exported by 'catalog'",
                 "private_hex": "'HEX' is not exported by 'documentcli'",
                 "private_resolve": "'resolve_table' is not exported by 'catalog'",
                 "bad_tag": """Cannot convert untyped value '"convert"' to 'Request_Tag' from 'untyped string'"""}[name]
        head = f"/a b/negative/{name}.odin({line}:6) Error: {plain} "
        genuine = f"{head}\n\t_ = x \n\t    ^~^ \n"
        require(negative_verdict(name, 1, genuine), f"{name}: the genuine diagnostic was refused")
        require(negative_verdict(name, 1, f"context\n{genuine}more\n"), f"{name}: context was refused")
        for what, code, text in (
                ("a source echo", 1, f"\t{head}\n"),
                ("another string error", 1, genuine.replace(plain, "Cannot convert string to 'int'")),
                ("another line", 1, genuine.replace(f"({line}:", f"({line + 1}:")),
                ("another name", 1, genuine.replace(f"{name}.odin", "public_ok.odin")),
                ("a signal", -11, genuine), ("exit 2", 2, genuine), ("a timeout", None, genuine)):
            require(not negative_verdict(name, code, text), f"{name}: {what} was accepted")


def untracked_uses(source):
    """The untracked allocator spellings in the code of an Odin source."""
    code = "\n".join(line.split("//")[0] for line in source.splitlines())
    return [word for word in UNTRACKED if word in code]


def check_replay_allocator(require, sources):
    """The replay driver only counts allocations made with context.allocator."""
    require(untracked_uses("x := strings.clone(s, runtime.heap_allocator())") == ["heap_allocator"],
            "the allocator guard misses a bypass")
    require(sources, "no replay source")
    for source in sources:
        words = untracked_uses(source.read_text())
        require(not words, f"{source.name} bypasses the tracked allocator: {words}")


def prev_refusal_verdict(code, text):
    """True only when the replay finished its accounting and failed on the changed
    previous refusal. The driver prints a mismatch before it counts allocations, so
    only exit 1 shows the count ran and was clean; `code` is None without a status."""
    return (code == 1 and "memory error" not in text
            and "  field prev.refusal: expected bad_value actual no_grant" in text.splitlines())


def check_refusal_replay(run, require, clean, traces, work, steps):
    """The refusal witnesses together and twice: exact refusals in st and prev with no
    live allocation, and the same on a mismatch in a previous row."""
    found = [next((t for t in traces if t.name.startswith(name)), None) for name in REFUSAL_WITNESSES]
    require(all(found), f"missing a refusal witness: {REFUSAL_WITNESSES}")
    env = {"RAVEN_RUN_DIR": str(work)}
    text = run("replay-refusals", [clean, *found, *found], env=env)
    require("Replayed 4 traces (documentcli) leaks=0 bad_frees=0" in text, f"refusal witnesses: {text[-800:]}")
    doc = json.loads(found[0].read_text())
    doc["states"][-1]["prev"]["refusal"] = "bad_value"
    changed = work / "changed-prev.itf.json"
    changed.write_text(json.dumps(doc))
    text = run("replay-refusals-mismatch", [clean, *found, changed], env=env, expect_fail=True)
    code = steps[-1]["exit"]
    require(prev_refusal_verdict(code, text), f"changed previous refusal: exit {code}\n{text[-800:]}")


def noko_builds(work):
    """The four builds of the shipped command, in summary order: (step name, argument vector)."""
    builds = []
    for label, mode, extra in check_modes.select((("none", "none", ["-debug"]), ("speed", "speed", []))):
        builds.append(("noko-build-" + label, ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", ROOT / "odin/cmd/noko", "-vet", VET, f"-o:{mode}", *extra, f"-out:{work / ('noko-' + label)}"]))
    for define in CLI_CONTROLS if check_modes.controls() else ():
        slug = define.split("=")[1]
        builds.append(("noko-build-" + slug, ["odin", "build", ROOT / "odin/cmd/noko", "-vet", VET, check_modes.tool(), f"-define:{define}", f"-out:{work / ('noko-' + slug)}"]))
    return builds


def bounded_workers():
    """At most two jobs; NOKO_CHECK_WORKERS=1 keeps one."""
    return min(2, pool.worker_count())


def build_together(builds, run, logs, summary):
    """Run the builds at most bounded_workers() at a time. Summary steps keep plan order."""
    first = len(summary["steps"])

    errors = []

    def job(name, argv):
        def body():
            try:
                run(name, argv)
            except (RuntimeError, ValueError) as error:
                errors.append(error)
                return 1
            return 0

        return pool.Job(name, body)

    with pool.Control() as control:
        result = pool.run_jobs(
            [job(name, argv) for name, argv in builds],
            bounded_workers(), control, logs=logs, emit=pool.line,
        )
        if control.received:
            sys.exit(128 + control.received[0])
    order = {name: at for at, (name, _) in enumerate(builds)}
    summary["steps"][first:] = sorted(summary["steps"][first:], key=lambda step: order[step["name"]])
    if errors:
        raise errors[0]
    if result.status:
        raise RuntimeError(f"builds did not pass: {result.outcomes}")


CLEAN_PACKAGES = (("catalog", CATALOG), ("cli", CLI))


def unit_binary(work, label, mode):
    return work / f"unit-{label}-{mode}"


def clean_unit(run, work, label, package, mode):
    binary = unit_binary(work, label, mode)
    run(f"unit-{label}-{mode}-build", ["odin", "build", package, "-build-mode:test", "-vet", f"-o:{mode}",
                                       "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                                       "-define:ODIN_TEST_THREADS=1", f"-out:{binary}"])
    run(f"unit-{label}-{mode}", [binary])


def unit_jobs(run, launch, work, faults):
    """One job per clean binary and one per seeded defect."""
    jobs = [functools.partial(clean_unit, run, work, label, package, mode)
            for mode in check_modes.select(("none", "speed")) for label, package in CLEAN_PACKAGES]
    for define, (package, prefix, table) in UNIT_CONTROLS.items() if faults else ():
        for mutant, expect in table.items():
            place = seeded.resolve(package, prefix, expect)
            jobs.append(functools.partial(seeded.control, launch, work, package, define, mutant, place))
    return jobs


def unit_final(run, work):
    """The clean binaries of the last mode again, after every control. Nothing is rebuilt."""
    for label, _ in CLEAN_PACKAGES:
        run(f"unit-{label}-final", [unit_binary(work, label, check_modes.last())])


def run_bounded(workers, jobs):
    """Runs every job, at most `workers` at once, then raises the failures together."""
    failures = []
    with ThreadPoolExecutor(max_workers=workers) as executor:
        for job in [executor.submit(job) for job in jobs]:
            try:
                job.result()
            except (RuntimeError, ValueError, OSError) as error:
                failures.append(str(error))
    if failures:
        raise RuntimeError("\n".join(failures))


@fault_controls.rehearsal
def check_unit_plan(require, work):
    """Before any build: the launches for one and two configured workers."""
    places = {mutant: seeded.resolve(package, prefix, expect)
              for package, prefix, table in UNIT_CONTROLS.values() for mutant, expect in table.items()}
    for release, clean_builds in (("", 2), ("1", 4)):
        for setting, workers in (("1", 1), ("2", 2)):
            with mock.patch.dict(os.environ, {"ODIN_CHECK_RELEASE": release, pool.WORKERS_VARIABLE: setting}):
                launches, lock, gauge = [], threading.Lock(), {"now": 0, "peak": 0}
                mutants = seeded.Recorder(places)

                def counted(action, *args):
                    with lock:
                        gauge["now"] += 1
                        gauge["peak"] = max(gauge["peak"], gauge["now"])
                    try:
                        return action(*args)
                    finally:
                        with lock:
                            gauge["now"] -= 1

                def fake_run(name, argv):
                    with lock:
                        launches.append([str(a) for a in argv])

                require(bounded_workers() == workers, f"{setting} workers gave {bounded_workers()}")
                jobs = [functools.partial(counted, job) for job in unit_jobs(fake_run, mutants, work, True)]
                run_bounded(bounded_workers(), jobs)
                built = [a for a in launches if a[0] == "odin"]
                require(len(built) == clean_builds, f"{len(built)} clean builds, want {clean_builds}")
                require(len({a[-1] for a in built}) == clean_builds, "a clean binary was built twice")
                defines = sorted(d for a in mutants.commands if a[0] == "odin" for d in a if "_MUTANT=" in d)
                require(len(defines) == len(set(defines)) == len(places), f"not one build per mutant: {defines}")
                require(1 <= gauge["peak"] <= workers, f"{gauge['peak']} jobs at once for {workers} workers")
                launches.clear()
                unit_final(fake_run, work)
                require(launches == [[str(unit_binary(work, label, check_modes.last()))] for label, _ in CLEAN_PACKAGES],
                        f"the final runs are not the clean binaries: {launches}")

                launches.clear()
                clean_recorder = seeded.Recorder(places)
                run_bounded(bounded_workers(), unit_jobs(fake_run, clean_recorder, work, False))
                require([a for a in launches if a[0] == "odin"] == built or
                        sorted(a for a in launches if a[0] == "odin") == sorted(built),
                        "the ordinary unit plan changed the clean builds")
                require(len(launches) == clean_builds * 2 and not clean_recorder.commands,
                        "the ordinary unit plan did work beyond its clean builds and runs")

                def broken_run(name, argv):
                    if name == "unit-cli-none-build":
                        raise RuntimeError("broken build")

                try:
                    run_bounded(bounded_workers(), unit_jobs(broken_run, seeded.Recorder(places), work, True))
                except RuntimeError as error:
                    require("broken build" in str(error), f"another failure: {error}")
                else:
                    require(False, "a failed clean build was not reported")


@fault_controls.rehearsal
def check_seeded_judgments(work):
    for define, (package, prefix, table) in UNIT_CONTROLS.items():
        seeded.check_controls(work, package, define, prefix, table)


@fault_controls.rehearsal
def check_vector_verdict(require):
    """Before any build: only the two vectors one KiB past a ceiling prove kib_off_by_one."""
    package, prefix, table = UNIT_CONTROLS["CATALOG_MUTANT"]
    place = seeded.resolve(package, prefix, table["kib_off_by_one"])
    for vector, accepted in (("input 250001", True), ("output 7813", True),
                             ("input 250000", False), ("output 7812", False)):
        line = seeded.diagnostic(place).replace(place.sample, f'vector "kib {vector} false" refused as Rejected')
        text = f"{line}Finished 1 test in 1ms. The test failed.\n - {place.test}\tfailed\n"
        try:
            seeded.judge("kib_off_by_one", place, 1, text)
            judged = True
        except RuntimeError:
            judged = False
        require(judged == accepted, f"the verdict for vector {vector} is {judged}")


def replay_verdict(code, text, field, expected, actual):
    """True only for a step 1 Admit STATE_MISMATCH with exactly this field line. Other
    genuine field lines may stand beside it. `code` is None for a timeout."""
    lines = text.splitlines()
    return (code == 1
            and any(re.fullmatch(r".+ step 1 action Admit kind STATE_MISMATCH", line) for line in lines)
            and f"  field {field}: expected {expected} actual {actual}" in lines)


def observe_replay(name, binary, trace, want, *, evidence, work, steps, require, launch=subprocess.run):
    """One replay control: its log and exit are recorded, then judged. A timeout is
    refused even when the log already holds the expected mismatch."""
    log = evidence / (name + ".log")
    with log.open("x") as output:
        try:
            code = launch([str(binary), str(trace)], stdout=output, stderr=subprocess.STDOUT,
                          env=dict(os.environ, RAVEN_RUN_DIR=str(work)), timeout=PROCESS_LIMIT).returncode
        except subprocess.TimeoutExpired:
            code = None
    steps.append({"name": name, "exit": code, "expected_failure": True, "log": os.path.relpath(log, ROOT)})
    text = log.read_text(errors="replace")
    require(replay_verdict(code, text, *want),
            f"{name}: exit {code}, not the step 1 {want[0]} mismatch:\n{text[-1500:]}")


@fault_controls.rehearsal
def check_diagnostic_delimits(require):
    """Before any build: each mapped message ends where the compared value ends."""
    longer = {"grant_bypass": (("got None", "got Scope_Mismatch"), ("got None", "got NoneExtra")),
              "kib_off_by_one": (("as Rejected", "as RejectedExtra"),),
              "touch_on_refusal": (("1 0 0 1", "1 0 0 10"),),
              "failure_exit_zero": (("got 0", "got 01"),),
              "bypass_mount": (("reached open", "reached open again"),)}
    seen = set()
    for package, prefix, table in UNIT_CONTROLS.values():
        for mutant, expect in table.items():
            place = seeded.resolve(package, prefix, expect)
            genuine = f"{seeded.diagnostic(place)}Finished 1 test in 1ms. The test failed.\n - {place.test}\tfailed\n"
            seeded.judge(mutant, place, 1, genuine)
            for old, new in longer[mutant]:
                require(old in genuine, f"{mutant}: {old!r} is not in the sample")
                try:
                    seeded.judge(mutant, place, 1, genuine.replace(old, new, 1))
                    require(False, f"{mutant}: {new!r} was accepted")
                except RuntimeError:
                    pass
            seen.add(mutant)
    require(seen == set(longer), f"mapped mutants {sorted(seen)}")


@fault_controls.rehearsal
def check_replay_launch(require, work):
    """Before any build: the launch of both mutants and the changed trace, with a
    fake process. The 1800 s floor is written out, not read from PROCESS_LIMIT."""
    evidence = Path(tempfile.mkdtemp(prefix="replay-launch.", dir=work))
    rows = [*REPLAY_CONTROLS.values(), CHANGED_EXPECTATION]
    for index, (field, expected, actual) in enumerate(rows):
        for expires in (False, True):
            limits, steps = [], []

            def launch(argv, stdout, stderr, env, timeout):
                limits.append(timeout)
                stdout.write("/t.itf.json step 1 action Admit kind STATE_MISMATCH\n"
                             f"  field {field}: expected {expected} actual {actual}\n")
                stdout.flush()
                if expires:
                    raise subprocess.TimeoutExpired(argv, timeout)
                return subprocess.CompletedProcess(argv, 1)

            try:
                observe_replay(f"row{index}-{expires}", "replay", "t.itf.json", (field, expected, actual),
                               evidence=evidence, work=work, steps=steps, require=require, launch=launch)
                accepted = True
            except ValueError:
                accepted = False
            require(len(limits) == 1 and limits[0] is not None and limits[0] >= 1800, f"replay bound {limits}")
            require(accepted != expires, f"{field}: timeout={expires} accepted={accepted}")
            require([step["exit"] for step in steps] == [None if expires else 1], f"replay record {steps}")


@fault_controls.rehearsal
def check_replay_verdicts(require):
    """Before any build: each verdict accepts its mismatch and nothing that only resembles it."""
    field = "  field prev.refusal: expected bad_value actual no_grant\n"
    genuine = f"/t/changed-prev.itf.json step 7 action Admit kind STATE_MISMATCH\n{field}"
    for code in (1, -9, 3, 0, None):
        require(prev_refusal_verdict(code, genuine) == (code == 1), f"previous refusal: exit {code} judged wrongly")
    for what, text in (
            ("memory report", genuine + "memory error: 1 leaked allocations, 0 bad frees\n"),
            ("field", genuine.replace("prev.refusal", "st.refusal")),
            ("value", genuine.replace("actual no_grant", "actual no_grantx"))):
        require(not prev_refusal_verdict(1, text), f"previous refusal: wrong {what} was accepted")
    for field, expected, actual in (*REPLAY_CONTROLS.values(), CHANGED_EXPECTATION):
        head = "/r u n/t.itf.json step 1 action Admit kind STATE_MISMATCH"
        diff = f"  field {field}: expected {expected} actual {actual}"
        genuine = f"{head}\n  detail: differs\n  field eff: expected a actual b\n{diff}\n"
        require(replay_verdict(1, genuine, field, expected, actual), f"{field}: the genuine log was refused")
        path_only = f"/{field}: expected {expected} actual {actual}/t step 1 action Admit kind STATE_MISMATCH\n"
        for what, code, text in (
                ("a path", 1, path_only),
                ("step", 1, genuine.replace(" step 1 ", " step 2 ")),
                ("kind", 1, genuine.replace("STATE_MISMATCH", "DECODE")),
                ("value", 1, genuine.replace(f"actual {actual}\n", f"actual {actual}x\n")),
                ("field", 1, genuine.replace(f"field {field}:", f"field prev.{field}:")),
                ("exit 3", 3, genuine), ("signal", -9, genuine), ("timeout", None, genuine)):
            require(not replay_verdict(code, text, field, expected, actual), f"{field}: wrong {what} was accepted")


def main():
    faults = fault_controls.wanted("verify:document-operator", [
        ("false theorem", "odin/connectors/catalog/proofs/Document.lean", "end Document"),
        ("broken theorem", "odin/connectors/catalog/proofs/Document.lean", "theorem kib_exact"),
        ("broken theorem reference", "odin/connectors/catalog/proofs/Document.lean", "kib_within_ceiling c n h"),
        *(row for switch, (package, _, table) in UNIT_CONTROLS.items()
          for row in fault_controls.defines(switch, dict.fromkeys([
              *table, *(define.split("=")[1] for define in (*REPLAY_CONTROLS, *CLI_CONTROLS)
                        if define.startswith(switch + "="))
          ]), package)),
    ])
    os.chdir(ROOT)
    scratch_root = os.environ.get("RAVEN_RUN_DIR")
    if not scratch_root:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    (ROOT / ".raven").mkdir(exist_ok=True)
    evidence = Path(tempfile.mkdtemp(prefix="documentcli-check.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="documentcli-bin.", dir=scratch_root))
    print("evidence", evidence.relative_to(ROOT), flush=True)
    summary = {"steps": [], "cli": {}}
    sys.path.insert(0, str(TESTS))
    import cli_oracle

    def run(name, argv, env=None, expect_fail=False):
        log = evidence / (name + ".log")
        merged = dict(os.environ, **(env or {}))
        with log.open("x") as output:
            try:
                code = pool.call([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                 timeout=PROCESS_LIMIT, env=merged, cwd=ROOT)
            except subprocess.TimeoutExpired:
                code = None
        text = log.read_text(errors="replace")
        if code is None:
            raise RuntimeError(name + " timed out (a timeout is never a passing negative control)\n" + text[-1500:])
        ok = (code != 0) if expect_fail else (code == 0)
        summary["steps"].append({"name": name, "exit": code, "expected_failure": expect_fail,
                                 "log": str(log.relative_to(ROOT))})
        pool.say(f"{name} exit {code} {'(expected failure)' if expect_fail else ''}")
        if not ok:
            raise RuntimeError(name + " failed:\n" + text[-2500:])
        return text

    def require(ok, detail):
        if not ok:
            raise ValueError(detail)

    def fresh_dir(label):
        d = work / label
        d.mkdir(mode=0o700)
        return d

    # The oracle's cancellation child is killed and reaped on every exceptional exit.
    reaping = cli_oracle.check_interrupted()
    require(not reaping, "the cancellation child is not owned: " + "; ".join(reaping))
    codes = cli_oracle.check_stderr_codes()
    require(not codes, "the oracle's host codes are wrong: " + "; ".join(codes))

    # ---- the check's own judgments, before anything is built ------------------------------------------
    check_seeded_judgments(work)
    check_vector_verdict(require)
    check_diagnostic_delimits(require)
    check_cli_verdicts(require, cli_oracle.Seen)
    check_negative_verdicts(require)
    check_replay_allocator(require, sorted((CLI / "replay").glob("*.odin")))
    check_unit_plan(require, work)
    check_replay_verdicts(require)
    check_replay_launch(require, work)

    # ---- the pinned EPUB reader, checked by the one shared gate ---------------------------------------
    gate_spec = importlib.util.spec_from_file_location("anydoc_gate", ROOT / "tests/anydoc/check.py")
    gate = importlib.util.module_from_spec(gate_spec)
    gate_spec.loader.exec_module(gate)
    gate.check_epub_pin(run, require)

    # ---- package boundaries, everything reachable transitively --------------------------------------
    deps =ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
    host_side = ["--forbid", "odin/anydoc/local", "--forbid", "odin/documentcli", "--forbid", "odin/cmd",
                 "--forbid", "odin/adapter", "--forbid", "vendor", "--forbid", "odin/aicli", "--forbid", "odin/pdfcli",
                 "--forbid", "odin/flowapi", "--forbid", "odin/flowrun", "--forbid", "odin/runhost",
                 "--forbid", "odin/runstore", "--forbid", "odin/planhost", "--forbid", "odin/tui"]
    run("deps-catalog", [sys.executable, "-B", deps, CATALOG, "--require", "odin/anydoc", "--forbid", "odin/operator",
                         "--forbid-tests-under", CATALOG, *host_side])
    run("deps-operator", [sys.executable, "-B", deps, OPERATOR, "--require", CATALOG, "--require", "odin/anydoc",
                          "--forbid", "odin/anydoc/local", "--forbid", "odin/documentcli", "--forbid", "vendor",
                          "--forbid", "odin/pdfcli", "--forbid", "odin/aicli", "--forbid", "odin/flowapi",
                          "--forbid", "odin/runhost", "--forbid", "odin/tui"])
    run("deps-documentcli", [sys.executable, "-B", deps, CLI, "--require", CATALOG, "--require", OPERATOR,
                             "--require", "odin/anydoc/local", "--require", "vendor/odin-pdf",
                             "--require", "vendor/odin-epub", "--forbid", "vendor/raven", "--forbid", "odin/adapter", "--forbid", "vendor/miko",
                             "--forbid", "odin/aicli", "--forbid", "odin/flowapi", "--forbid", "odin/runhost",
                             "--forbid", "odin/runstore", "--forbid", "odin/planhost", "--forbid", "odin/tui",
                             "--forbid", "odin/pdfcli", "--forbid-tests-under", CLI])
    run("deps-consumer", [sys.executable, "-B", deps, TESTS / "consumer", "--require", CATALOG, "--require", "odin/anydoc",
                          "--forbid", "odin/anydoc/local", "--forbid", "odin/documentcli", "--forbid", "odin/operator",
                          "--forbid", "vendor", "--forbid-tests-under", CATALOG])
    run("deps-replay", [sys.executable, "-B", deps, CLI / "replay", "--require", CLI, "--require", CATALOG,
                        "--require", "odin/anydoc", "--require", "vendor/raven/quint-odin"])
    run("deps-noko", [sys.executable, "-B", deps, ROOT / "odin/cmd/noko", "--require", CLI, "--require", OPERATOR,
                      "--require", "vendor/odin-epub"])

    # ---- source rules: no foreign code in the pure packages, a narrow host surface ----------------------------
    pure_allowed = {CATALOG: {"../../anydoc"}, OPERATOR: {"../connectors/catalog", "../catalog/clispec"}}
    for package, allowed in pure_allowed.items():
        for source in sorted(package.glob("*.odin")):
            if source.name.endswith("_test.odin"):
                continue
            text = source.read_text()
            require(re.search(r"^\s*foreign\s+(import|\w+\s*\{)", text, re.M) is None, f"{source.name} imports foreign code")
            for imported in re.findall(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', text, re.M):
                require(imported in allowed, f"{source.name} imports {imported}")
    cli_pure = {"base:runtime", "core:unicode/utf8", "../anydoc", "../connectors/catalog", "../operator"}
    cli_host = cli_pure | {"base:intrinsics", "core:c", "core:sys/posix", "../anydoc/local"}
    banned = ("posix.system", "posix.exec", "posix.fork", "posix.popen", "getenv", "unlink", "rmdir", "rename", "mkdir",
              "ftruncate", "truncate(", "chmod", "chown", "posix.write", "posix.creat", ".CREAT", ".WRONLY", ".RDWR", ".TRUNC", ".APPEND",
              "execv", "posix_spawn", "system(")
    for source in sorted(CLI.glob("*.odin")):
        if source.name.endswith("_test.odin"):
            continue
        text = source.read_text()
        code = "\n".join(line.split("//")[0] for line in text.splitlines())
        host = source.name.endswith("_darwin.odin")
        if not host:
            require(re.search(r"^\s*foreign\s+(import|\w+\s*\{)", text, re.M) is None, f"{source.name} imports foreign code")
        for imported in re.findall(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', text, re.M):
            require(imported in (cli_host if host else cli_pure), f"{source.name} imports {imported}")
        for word in banned:
            require(word not in code, f"{source.name} uses {word}")
        if host:
            require(re.search(r"\bcore:(os|c/libc)\b", code) is None, f"{source.name} uses a wider host surface")

    # ---- independent evaluation of the shared KiB vectors ------------------------------------------------------------
    check_vectors(CATALOG / "proofs/vectors.txt", require)

    # ---- Lean: no holes, no axioms, a false theorem and a broken proof are rejected, pristine rerun -------------------
    lean = CATALOG / "proofs/Document.lean"
    source = "\n".join(line for line in lean.read_text().splitlines() if not line.lstrip().startswith("--"))
    for word in ("sorry", "admit", "axiom", "native_decide", "partial", "unsafe"):
        require(re.search(r"\b" + word + r"\b", source) is None, "proof uses " + word)
    run("lean", [ROOT / ".raven/raven", "lean", "prove", lean])
    if faults:
        false_dir = fresh_dir("lean-false")
        false_copy = false_dir / "DocumentFalse.lean"
        false_copy.write_text(lean.read_text().replace("end Document", "example : Document.kibOk 256000000 250001 = true := by decide\n\nend Document"))
        text = run("lean-false-theorem", [ROOT / ".raven/raven", "lean", "prove", false_copy], expect_fail=True)
        require("error" in text.lower() and "kibOk" in text, "false theorem was not rejected by the prover")
        broken = false_dir / "DocumentBroken.lean"
        broken.write_text(lean.read_text().replace("theorem kib_exact", "theorem kib_gone", 1).replace("kib_within_ceiling c n h", "kib_exact c n h", 1))
        text = run("lean-broken-proof", [ROOT / ".raven/raven", "lean", "prove", broken], expect_fail=True)
        require("error" in text.lower(), "a broken proof was accepted")

    # ---- unit tests, both modes, bad memory fatal; seeded defects must fail their one expectation -----------------------------
    launch = seeded.launcher(evidence, ROOT, summary["steps"])
    run_bounded(bounded_workers(), unit_jobs(run, launch, work, faults))

    # ---- independent consumer, checked and optimized, plus private-symbol compile controls ---------------------------------
    for label, extra, mode in check_modes.select((("none", ["-debug"], "none"), ("speed", [], "speed"))):
        binary = work / ("consumer-" + label)
        run("consumer-build-" + label, ["odin", "build", TESTS / "consumer", "-vet", "-vet-packages:main,catalog",
                                        f"-o:{mode}", *extra, f"-out:{binary}"])
        out = run("consumer-run-" + label, [binary])
        require("catalog consumer ok" in out, "consumer did not finish")
    for name in NEGATIVES:
        source, *defines = ESCAPE_PROBE if name == "private_hex" else (f"negative/{name}.odin",)
        text = run("negative-" + name, ["odin", "check", TESTS / source, "-file", "-vet", *defines], expect_fail=True)
        require(negative_verdict(name, summary["steps"][-1]["exit"], text), f"{name} failed for the wrong reason:\n{text[-800:]}")
    run("negative-public-ok", ["odin", "check", TESTS / "negative/public_ok.odin", "-file", "-vet"])
    run("escape-public-ok", ["odin", "check", TESTS / ESCAPE_PROBE[0], "-file", "-vet"])
    run("operator-consumer", ["odin", "check", ROOT / "tests/operator_consumer", "-vet", "-vet-packages:main,operator,catalog"])

    # ---- Quint: model check, named witnesses, coverage, counterexamples ----------------------------------------------------------
    model = CLI / "model.qnt"
    run("quint-check", [ROOT / ".raven/raven", "quint", "check", model])
    witnesses = run("quint-witnesses", ["quint", "test", model, "--backend", "rust", "--match", "_run$",
                                         "--out-itf", str(evidence / "{test}.itf.json")])
    require("passing" in witnesses and "failing" not in witnesses, "witness runs did not all pass")
    traces = sorted(evidence.glob("*_run*.itf.json"))
    require(len(traces) >= 40, f"expected a trace per named witness, found {len(traces)}")
    witness_count = len(traces)
    for seed in range(1, SEEDS + 1):
        target = evidence / f"seed-{seed}.itf.json"
        run(f"quint-seed-{seed}", ["quint", "run", model, "--backend", "rust", "--invariant", "safe",
                                    "--max-steps", str(STEPS), "--max-samples", "1", "--seed", str(seed),
                                    "--out-itf", str(target)])
        traces.append(target)
    coverage(traces, require)
    for bad in ("neverRefused", "neverRootFailed", "neverCancelled", "neverDispatched"):
        text = run("quint-false-" + bad, ["quint", "run", model, "--backend", "rust", "--invariant", bad,
                                           "--max-steps", "12", "--max-samples", "2000", "--seed", "7"],
                   expect_fail=True)
        low = text.lower()
        require("violat" in low and re.search(r"QNT\d+", text) is None and "syntax" not in low,
                f"{bad}: expected a real counterexample, got:\n{text[-800:]}")

    # ---- replay through production resolve, execute and advance; every control fails on its field ------------------------------------
    clean = work / "replay-clean"
    run("replay-build-clean", ["odin", "build", CLI / "replay", "-vet", check_modes.tool(), f"-out:{clean}"])
    run("replay-clean", [clean, *traces], env={"RAVEN_RUN_DIR": str(work)})
    check_refusal_replay(run, require, clean, traces, work, summary["steps"])
    source_trace = next(t for t in traces if t.name.startswith("refuse_grant_run"))
    replay_context = dict(evidence=evidence, work=work, steps=summary["steps"], require=require)

    if faults:
        for define, want in REPLAY_CONTROLS.items():
            slug = define.split("=")[1]
            binary = work / ("replay-" + slug)
            run("replay-build-" + slug, ["odin", "build", CLI / "replay", "-vet", check_modes.tool(), f"-define:{define}", f"-out:{binary}"])
            observe_replay("replay-control-" + slug, binary, source_trace, want, **replay_context)
            run("replay-control-" + slug + "-clean", [clean, source_trace], env={"RAVEN_RUN_DIR": str(work)})

    changed = work / "changed.itf.json"
    doc = json.loads(source_trace.read_text())
    doc["states"][-1]["st"]["refusal"] = "bad_value"
    changed.write_text(json.dumps(doc))
    observe_replay("replay-changed-expectation", clean, changed, CHANGED_EXPECTATION, **replay_context)
    if faults:
        run("replay-clean-final", [clean, *traces], env={"RAVEN_RUN_DIR": str(work)})

    # ---- the shipped command, from an isolated cwd and HOME: three binaries ----------------------------------------------------------------
    build_logs = fresh_dir("build-logs")
    build_together(noko_builds(work), run, build_logs, summary)
    binaries = {label: work / ("noko-" + label) for label in check_modes.select(("none", "speed"))}
    shipped = check_modes.noko()
    require(shipped.exists(), f"build:noko-check has not produced {shipped.relative_to(ROOT)}")
    binaries["shipped"] = shipped
    for label, binary in binaries.items():
        # The cancellation run writes about 190 MB of synthetic input: once, on the last built mode.
        sections = None if label == check_modes.last() else tuple(s for s in cli_oracle.SECTIONS if s != "cancel")
        with (evidence / f"cli-{label}.log").open("x") as log:
            fails = cli_oracle.suite(binary, work, label, only=sections, log=log)
        summary["cli"][label] = fails
        print("cli", label, "failures", len(fails), flush=True)
        require(not fails, f"{label} CLI suite failed:\n" + "\n".join(fails[:12]))

    # ---- seeded defects must break the shipped command for the stated reason ------------------------------------------------------------------
    if faults:
        verdicts = {"grant_bypass_refusal": grant_bypass_refusal, "exit_zero_refusal": exit_zero_refusal}
        for define, (sections, verdict) in CLI_CONTROLS.items():
            slug = define.split("=")[1]
            binary = work / ("noko-" + slug)
            seen = []
            with (evidence / f"cli-control-{slug}.log").open("x") as log:
                fails = cli_oracle.suite(binary, work, "ctl-" + slug, only=sections, log=log, observed=seen)
            reason = verdicts[verdict](fails, seen)
            require(reason is None, f"control {define}: {reason}")

    # A changed golden byte must fail the oracle.
    shadow = work / "golden-shadow"
    shutil.copytree(ROOT / "tests/anydoc/golden", shadow)
    (shadow / "basic.out").write_bytes((shadow / "basic.out").read_bytes().replace(b"alpha", b"alphb"))
    original = cli_oracle.ANYDOC
    cli_oracle.ANYDOC = shadow.parent / "anydoc-shadow"
    (cli_oracle.ANYDOC).mkdir()
    shutil.copytree(shadow, cli_oracle.ANYDOC / "golden")
    shutil.copy(original / "cases.txt", cli_oracle.ANYDOC / "cases.txt")
    seen = []
    try:
        with (evidence / "cli-control-golden.log").open("x") as log:
            fails = cli_oracle.suite(binaries[check_modes.last()], work, "ctl-golden", only=("convert",), log=log, observed=seen)
    finally:
        cli_oracle.ANYDOC = original
    reason = golden_refusal(fails, seen, "ctl-golden")
    require(reason is None, f"changed golden was not rejected as intended: {reason}")

    # ---- pristine reruns after every control ------------------------------------------------------------------------------------------------------
    if faults:
        run("lean-final", [ROOT / ".raven/raven", "lean", "prove", lean])
        unit_final(run, work)
        with (evidence / "cli-final.log").open("x") as log:
            fails = cli_oracle.suite(binaries[check_modes.last()], work, "final", only=("help", "refusals", "convert", "policy", "kib"), log=log)
        require(not fails, "pristine CLI rerun failed:\n" + "\n".join(fails[:12]))

    summary["coverage"] = {"witnesses": witness_count, "seeds": SEEDS, "steps_per_seed": STEPS}
    (evidence / "summary.json").write_text(json.dumps(summary, indent=2))
    print("document operator check passed", (evidence / "summary.json").relative_to(ROOT))


def int_of(value):
    return int(value["#bigint"]) if isinstance(value, dict) else int(value)


def coverage(traces, require):
    scenarios, roots, phases, policies, ops, totals = set(), set(), set(), set(), set(), set()
    cancelled_at = set()
    for trace in traces:
        for state in json.loads(trace.read_text())["states"]:
            st = state["st"]
            scenarios.add(st["scenario"])
            roots.add(st["root"])
            phases.add(st["phase"])
            policies.add(st["policy"])
            ops.add(st["op"])
            totals.add(int_of(st["total"]))
            if st["phase"] == "Cancelled":
                cancelled_at.add(int_of(st["completed"]) > 0)
    want_scenarios = {"ok", "id", "version", "tags", "platform", "scope", "grant", "unknown", "duplicate", "override",
                      "wrong_op", "value", "length", "count", "name", "dup_name", "directory", "usage"}
    require(scenarios >= want_scenarios, f"scenarios not witnessed: {sorted(want_scenarios - scenarios)}")
    want_roots = {"ok", "open", "alias", "not_local", "acl", "indeterminate", "child_alias", "child_acl"}
    require(roots >= want_roots, f"root outcomes not witnessed: {sorted(want_roots - roots)}")
    want_phases = {"Start", "Refused", "Admitted", "Root_Failed", "Idle", "Busy", "Done", "Stopped", "Cancelled"}
    require(phases >= want_phases, f"phases reached: {sorted(phases)}")
    require(policies == {"Stop", "Continue"} and ops == {"Detect", "Convert"}, "both policies and both routes are required")
    require(totals >= {1, 2, 3}, f"batch sizes reached: {sorted(totals)}")
    require(cancelled_at == {True, False}, "cancellation was not witnessed both before and after progress")


def check_vectors(path, require):
    """Python evaluation of the vector file with its own arithmetic, never the Odin code."""
    ceilings = {"input": 256_000_000, "output": 8_000_000}
    count = 0
    for raw in path.read_text().splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        f = line.split()
        require(len(f) == 4 and f[0] == "kib" and f[1] in ceilings, "unknown vector " + line)
        n = int(f[2])
        accepted = 1 <= n <= ceilings[f[1]] // 1024
        require(accepted == (f[3] == "true"), "vector " + line)
        if accepted:
            require(n * 1024 <= ceilings[f[1]] < 2 ** 64, "overflow in " + line)
        count += 1
    require(count >= 14, "too few vectors")


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
