#!/usr/bin/env python3
"""Gate for the local workflow editor, run by `verify:web-editor`.

Run through `.raven/raven builds run` so RAVEN_RUN_DIR names private scratch,
with TMPDIR set to a private run directory. Stages: package boundaries, private
access probe, public consumer, Lean, native tests with exact counts in debug and
speed, Quint witnesses and invariant, production replay with targeted mutants,
and real CLI journeys. Every stage is a foreground command with a complete log.
"""
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
MODEL = "odin/webeditor/model.qnt"
PROOF = "odin/webeditor/proofs/Bound.lean"
MODES = check_modes.select({"debug": "-debug", "speed": "-o:speed"})
# package path -> (package name, tests run here)
TESTS = {
    "odin/webeditor": ("webeditor", [
        "routes_match_only_the_exact_method_and_path", "requests_are_strict_flat_objects",
        "bounds_and_changes_refuse_before_effects", "tokens_are_replaced_and_restored_byte_for_byte",
        "records_round_trip_and_reject_damage", "jobs_are_bounded_owned_and_frozen"]),
    "odin/webhost": ("webhost", [
        "editor_publication_failures_keep_source_and_recover",
        "editor_jobs_interleave_and_cancel_only_their_target"]),
}
RUNS = ["create", "change", "stale", "staleAsset", "profile", "denied", "interrupt", "capacity",
        "evidence", "failure", "cancel", "isolation", "owner"]
SEEDS = ["12345", "271828", "31337"]
# The Lean #guard rows of `fits` in order: used, incoming, cap, answer. Each is
# worked out here from used <= cap and incoming <= cap - used.
FITS_VECTORS = [
    "0,0,0,true", "10,0,10,true", "9,1,10,true", "10,1,10,false", "11,0,10,false",
    "18446744073709551614,1,18446744073709551615,true",
    "18446744073709551615,1,18446744073709551615,false",
    "1,18446744073709551615,18446744073709551615,false",
]
VECTORS = len(FITS_VECTORS)
# The cases of tests/web_editor/cli.py, in the order it runs them for each binary.
CLI_CASES = ["journey", "read_only_and_default", "refusals", "capacity"]
CONSUMER_RECORD = "consumer ok"
# tests/web_editor/consumer under `refuse-allocation`.
REFUSED_EXIT = 3
REFUSED_RECORD = "consumer refused: registry allocation"
# name -> (source file, production text, mutated text, witness, and the row,
# field, expected and actual value of its first divergence)
MUTANTS = {
    "omitted_profile": ("types.odin", "if profile != grant.profile {return .Conflict}",
                        'if profile == "" && grant.profile == "" {return .Conflict}', "profile",
                        (1, "status", "conflict", "ok")),
    "stale_asset": ("settings.odin", "if expected_asset != asset {return .Conflict}",
                    'if expected_asset == "" && asset != "" {return .Conflict}', "staleAsset",
                    (2, "status", "conflict", "ok")),
    "capacity_off_by_one": ("registry.odin", "!fits(u64(r.count), 1, u64(r.capacity))",
                            "!fits(u64(r.count), 1, u64(r.capacity) + 1)", "capacity",
                            (4, "status", "unavailable", "accepted")),
    "cross_job_cancel": ("registry.odin", "if s.session != session {continue}",
                         "if len(session) == 0 {continue}", "cancel",
                         (7, "ctx0.job0.state", "running", "cancelled")),
    "fabricated_step": ("registry.odin", "e.step = small(step)", "e.step = small(node if len(step) > 0 else step)",
                        "evidence", (3, "ctx0.job0.step0", "s0", "n0")),
}


PRIVATE_PROBE = "tests/web_editor/probe_private/main.odin"
# line of the probe -> the private declaration it names, its package and the
# name by which the probe imports it
PRIVATE_SITES = {
    9: ("digest", "webeditor", "we"), 10: ("splice", "webeditor", "we"), 11: ("token_used", "webeditor", "we"),
    12: ("editor_open", "webhost", "webhost"), 13: ("editor_cancel", "webhost", "webhost"),
    14: ("publish_copy", "webhost", "webhost"),
}
# The compiler prints each error as PATH(LINE:COLUMN) Error: TEXT with an
# absolute path. Source excerpts below it are indented.
DIAGNOSTIC = re.compile(r"(?m)^(\S[^\n]*\.odin)\((\d+):\d+\) ([^\n]*)$")


def private_refusal(code, text, path):
    """Exit 1 and exactly one private-name error for each site of the probe: no
    other file, line, name or error, and none twice."""
    found = [(match[1], int(match[2]), match[3].rstrip()) for match in DIAGNOSTIC.finditer(text)]
    if code != 1 or len(found) != len(PRIVATE_SITES) or text.count("Error:") != len(PRIVATE_SITES):
        return False
    for file, line, said in found:
        if file != path or line not in PRIVATE_SITES:
            return False
        name, package, alias = PRIVATE_SITES[line]
        if said not in {f"Error: '{name}' is not exported by '{by}'" for by in (package, alias)}:
            return False
    return len({line for _, line, _ in found}) == len(PRIVATE_SITES)


def check_private_refusal():
    """The probe judgment on literal transcripts."""
    path = "/r/tests/web_editor/probe_private/main.odin"
    for named in (1, 2):
        errors = [f"{path}({line}:6) Error: '{site[0]}' is not exported by '{site[named]}'\n"
                  f"\t_ = {site[2]}.{site[0]}\n\t    ^~~^\n" for line, site in PRIVATE_SITES.items()]
        valid = "".join(errors)
        if not (private_refusal(1, valid, path) and private_refusal(1, "".join(reversed(errors)), path)):
            sys.exit("the gate refused a valid private probe transcript")
        refused = [(code, valid) for code in (0, 2, -9, -11)]
        refused += [(1, text) for text in (
            valid.replace(path, "/r/other/main.odin"),
            valid.replace("(9:6)", "(8:6)"),
            valid.replace("(9:6)", "(0:6)").replace("(10:6)", "(9:6)").replace("(0:6)", "(10:6)"),
            "".join(f"echo: {error}" for error in errors),
            " ".join(f"'{site[0]}' is not exported by '{site[named]}'" for site in PRIVATE_SITES.values()),
            "".join(errors[1:]),
            "".join([*errors[1:], errors[1]]),
            valid + errors[0],
            valid + f"{path}(1:1) Error: Undeclared name: x\n",
            valid + "Error: out of memory\n")]
        if any(private_refusal(code, text, path) for code, text in refused):
            sys.exit("the gate accepted a wrong private probe transcript")


def mismatch_line(trace, row, field, want, got):
    return f"MISMATCH {trace} row {row} field {field} want {want} got {got}"


def diverged(code, text, line):
    """A mutant is rejected by exit 1 whose first mismatch line is exactly `line`."""
    first = next((item for item in text.splitlines() if item.startswith("MISMATCH")), None)
    return code == 1 and first == line


def completed(code, text, record):
    """A clean run prints its whole success record once and nothing else."""
    return code == 0 and text == record + "\n"


def cli_record(binaries):
    """The whole output of cli.py over `binaries` executables."""
    return "\n".join(f"ok binary {index} {case}" for index in range(binaries) for case in CLI_CASES)


def refused_allocation(code, text):
    """The consumer without memory: its own exit and line, and no success line."""
    return code == REFUSED_EXIT and text == REFUSED_RECORD + "\n"


def fits_rows(proof):
    return [",".join(row) for row in re.findall(r"^#guard fits (\d+) (\d+) (\d+) == (true|false)$", proof, re.M)]


def read_log(path):
    """A log as it was written: CR and CRLF are not read as LF."""
    with path.open("r", encoding="utf-8", errors="replace", newline="") as log:
        return log.read()


def check_transcripts(work):
    """The record verdicts over bytes in a file, read as `run` reads a log."""
    cases = []
    for binaries in (1, 2):
        record = cli_record(binaries)
        lines = record.split("\n")
        clean = "".join(f"{line}\n" for line in lines)
        cases.append((record, 0, clean, len(lines) == 4 * binaries))
        refused = ["", "".join(clean.splitlines(keepends=True)[1:]), clean[:-1], clean + "x\n",
                   clean + f"{lines[-1]}\n", "\n".join([lines[1], lines[0], *lines[2:], ""]),
                   clean.replace("\n", "\r\n"), clean.replace("\n", "\r", 1)]
        cases += [(record, 0, text, False) for text in refused]
        cases.append((record, 1, clean, False))
    cases += [(CONSUMER_RECORD, 0, CONSUMER_RECORD + "\n", True), (CONSUMER_RECORD, 0, "", False),
              (CONSUMER_RECORD, 0, CONSUMER_RECORD + "\r\n", False), (CONSUMER_RECORD, 0, CONSUMER_RECORD, False),
              (CONSUMER_RECORD, 1, CONSUMER_RECORD + "\n", False)]
    path = work / "transcript.log"
    for number, (record, code, text, good) in enumerate(cases):
        path.write_bytes(text.encode())
        if completed(code, read_log(path), record) != good:
            sys.exit(f"the gate's transcript control {number} failed")


def check_judgments():
    """Both judgments on literal outputs, before anything is compiled."""
    check_private_refusal()
    trace = Path("/t/evidence_run.itf.json")
    good = mismatch_line(trace, 3, "ctx0.job0.step0", "s0", "n0")
    accepted = [diverged(1, f"noise\n{good}\n", good)]
    refused = [diverged(code, text, good) for code, text in (
        (0, good + "\n"), (-9, good + "\n"), (2, good + "\n"), (1, ""), (1, "MISMATCH\n"), (1, "DECODE json\n"),
        (1, mismatch_line("/t/cancel_run.itf.json", 3, "ctx0.job0.step0", "s0", "n0")),
        (1, mismatch_line(trace, 4, "ctx0.job0.step0", "s0", "n0")),
        (1, mismatch_line(trace, 3, "ctx0.job0.step1", "s0", "n0")),
        (1, mismatch_line(trace, 3, "ctx0.job0.step0", "s1", "n0")),
        (1, mismatch_line(trace, 3, "ctx0.job0.step0", "s0", "n1")),
        (1, f"{mismatch_line(trace, 2, 'status', 'ok', 'conflict')}\n{good}\n"))]
    accepted += [completed(0, "replayed 16\n", "replayed 16"), completed(0, "vectors 8\n", "vectors 8")]
    refused += [completed(code, text, record) for code, text, record in (
        (0, "", "replayed 16"), (0, "vectors 8\n", "replayed 16"), (0, "replayed 16\n", "vectors 8"),
        (0, "replayed 15\n", "replayed 16"), (0, "vectors 7\n", "vectors 8"),
        (0, "replayed 16\nreplayed 16\n", "replayed 16"), (0, "replayed 160\n", "replayed 16"),
        (1, "replayed 16\n", "replayed 16"))]
    accepted.append(refused_allocation(3, "consumer refused: registry allocation\n"))
    refused += [refused_allocation(code, text) for code, text in (
        (0, "consumer refused: registry allocation\n"), (1, "consumer refused: registry allocation\n"),
        (-11, ""), (3, ""), (3, "consumer ok\n"),
        (3, "consumer refused: registry allocation\nconsumer failed: invalid release\n"))]
    # An equal count with a repeated row, a changed operand, two swapped rows or
    # a changed answer is not the pinned list.
    guards = ["#guard fits %s %s %s == %s" % tuple(row.split(",")) for row in FITS_VECTORS]
    accepted.append(fits_rows("\n".join(guards)) == FITS_VECTORS)
    for changed in ([*guards[:-1], guards[0]],
                    [*guards[:-1], guards[-1].replace("18446744073709551615 ==", "18446744073709551614 ==")],
                    [guards[1], guards[0], *guards[2:]],
                    [guards[0].replace("true", "false"), *guards[1:]]):
        refused.append(len(changed) != VECTORS or fits_rows("\n".join(changed)) == FITS_VECTORS)
    if not all(accepted) or any(refused):
        sys.exit(f"the gate's own judgments failed: {accepted} {refused}")


def main():
    check_judgments()
    if not os.environ.get("RAVEN_RUN_DIR"):
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    os.chdir(ROOT)
    run_dir = Path(os.environ["RAVEN_RUN_DIR"]).resolve(strict=True)
    work = Path(tempfile.mkdtemp(prefix="editor.", dir=run_dir))
    logs = Path(tempfile.mkdtemp(prefix="web-editor-logs.", dir=ROOT / ".raven"))
    print("logs", logs, flush=True)
    check_transcripts(work)
    counter = [0]

    def run(label, command, expect=0, record=None, divergence=None, timeout=1800, judged=None):
        counter[0] += 1
        log = logs / f"{counter[0]:02d}-{label}.log"
        with log.open("x") as output:
            result = subprocess.run([str(c) for c in command], stdout=output, stderr=subprocess.STDOUT,
                                    stdin=subprocess.DEVNULL, timeout=timeout, cwd=ROOT)
        text = read_log(log)
        if judged is not None:
            good = judged(result.returncode, text)
        elif divergence is not None:
            good = diverged(result.returncode, text, divergence)
        elif record is not None:
            good = completed(result.returncode, text, record)
        else:
            good = result.returncode == expect
        print(f"{'ok  ' if good else 'FAIL'} {label}: exit {result.returncode} log {log}", flush=True)
        if not good:
            print(text[-6000:])
            sys.exit(1)
        return text

    def deps(label, entry, require=(), forbid=()):
        command = ["python", "-B", DEPS, entry]
        for path in require:
            command += ["--require", path]
        for path in forbid:
            command += ["--forbid", path]
        run("deps-" + label, command)

    outer = ["odin/webhost", "odin/webcli", "odin/cmd", "odin/flowrun", "odin/adapter", "vendor"]
    deps("webeditor", "odin/webeditor", forbid=[*outer, "odin/localweb"])
    deps("webhost", "odin/webhost", require=["odin/webeditor", "odin/localweb", "odin/flowrun"],
         forbid=["odin/webcli", "odin/cmd", "odin/flowapi", "odin/runhost"])
    deps("webcli", "odin/webcli", require=["odin/webhost", "odin/webeditor"], forbid=["odin/cmd"])
    deps("cmd", "odin/cmd/noko", require=["odin/webcli", "odin/webhost", "odin/webeditor"])
    deps("consumer", "tests/web_editor/consumer", require=["odin/webeditor"], forbid=outer)
    deps("replay", "tests/web_editor/replay", require=["odin/webeditor"], forbid=outer)

    run("private-probe", ["odin", "build", str(Path(PRIVATE_PROBE).parent), *check_modes.plain(), "-vet",
                          "-max-error-count:20", f"-out:{work}/probe-private"],
        judged=lambda code, text: private_refusal(code, text, str(ROOT / PRIVATE_PROBE)))

    run("lean", [".raven/raven", "lean", "prove", PROOF])
    proof = re.sub(r"--[^\n]*", "", (ROOT / PROOF).read_text())
    for hole in ("sorry", "admit", "axiom", "native_decide", "unsafe", "implemented_by", "extern"):
        if re.search(rf"\b{hole}\b", proof):
            sys.exit(f"proof mentions {hole}")

    for path, (package, names) in TESTS.items():
        sources = "".join(p.read_text() for p in (ROOT / path).glob("*_test.odin"))
        declared = re.findall(r"^@\(test\)\n(\w+) ::", sources, re.M)
        missing = set(names) - set(declared)
        # The host package also holds the listener tests counted by verify:web-bootstrap.
        extra = set(declared) - set(names)
        if package == "webhost":
            extra = {name for name in extra if name.startswith("editor_")}
        if missing or extra:
            sys.exit(f"test list of {package} differs from its sources: {missing} {extra}")
        qualified = ",".join(f"{package}.{name}" for name in names)
        for mode, option in MODES.items():
            text = run(f"test-{package}-{mode}",
                       ["odin", "test", path, "-vet", option, "-define:ODIN_TEST_THREADS=1",
                        "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", f"-define:ODIN_TEST_NAMES={qualified}",
                        f"-out:{work}/{package}-{mode}"])
            if not re.search(rf"Finished {len(names)} tests\b", text):
                sys.exit(f"{package} {mode} did not finish {len(names)} tests")

    for mode, option in MODES.items():
        run(f"consumer-build-{mode}", ["odin", "build", "tests/web_editor/consumer", "-vet", option,
                                       f"-out:{work}/consumer-{mode}"])
        run(f"consumer-{mode}", [f"{work}/consumer-{mode}"], record=CONSUMER_RECORD)
        text = run(f"consumer-refused-{mode}", [f"{work}/consumer-{mode}", "refuse-allocation"], expect=REFUSED_EXIT)
        if not refused_allocation(REFUSED_EXIT, text):
            sys.exit(f"the consumer without memory did not refuse as expected in {mode}")

    traces = work / "traces"
    traces.mkdir()
    run("quint-check", [".raven/raven", "quint", "check", MODEL])
    run("quint-runs", ["quint", "test", MODEL, "--main=editor", "--match=_run$", "--backend", "rust",
                       "--seed=12345", "--out-itf", f"{traces}/{{test}}.itf.json"])
    witnesses = [traces / f"{name}_run.itf.json" for name in RUNS]
    if sorted(traces.glob("*.itf.json")) != sorted(witnesses):
        sys.exit("witness traces differ from the required set")
    seeded = []
    for seed in SEEDS:
        trace = traces / f"seed-{seed}.itf.json"
        run(f"quint-seed-{seed}", ["quint", "run", MODEL, "--main=editor", "--invariant=safe", "--max-samples=1000",
                                   "--max-steps=40", f"--seed={seed}", "--backend", "rust", "--verbosity=1",
                                   "--out-itf", trace])
        seeded.append(trace)

    text = run("replay-unit", ["odin", "test", "tests/web_editor/replay", "-vet", *check_modes.plain(),
                               "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                               f"-out:{work}/replay-unit"])
    if not re.search(r"Finished 3 tests\b", text):
        sys.exit("the replay driver tests did not finish")

    replay = work / "replay"
    run("replay-build", ["odin", "build", "tests/web_editor/replay", *check_modes.plain(), "-vet", f"-out:{replay}"])
    run("replay", [replay, *witnesses, *seeded], record=f"replayed {len(RUNS) + len(SEEDS)}")
    vectors = fits_rows((ROOT / PROOF).read_text())
    if vectors != FITS_VECTORS:
        sys.exit("the Lean decision vectors differ from the pinned rows")
    run("replay-vectors", [replay, "vectors", *vectors], record=f"vectors {VECTORS}")
    # The same binary and inputs with one comparison left out: a short record
    # with exit 0, which the full verdict refuses.
    traces_all = [*witnesses, *seeded]
    for label, arguments, noun, count in (("replay-omitted-row", traces_all, "replayed", len(traces_all)),
                                          ("replay-omitted-vector", ["vectors", *vectors], "vectors", VECTORS)):
        text = run(label, [replay, "omit-one", *arguments], record=f"{noun} {count - 1}")
        if completed(0, text, f"{noun} {count}"):
            sys.exit(f"the full verdict accepts an omitted comparison: {label}")

    for name, (source, old, new, witness, divergence) in MUTANTS.items():
        tree = work / f"mutant-{name}"
        package = tree / "odin/webeditor"
        package.mkdir(parents=True)
        for path in (ROOT / "odin/webeditor").glob("*.odin"):
            if not path.name.endswith("_test.odin"):
                shutil.copyfile(path, package / path.name)
        consumer = tree / "tests/web_editor/replay"
        consumer.mkdir(parents=True)
        shutil.copyfile(ROOT / "tests/web_editor/replay/main.odin", consumer / "main.odin")
        text = (package / source).read_text()
        if text.count(old) != 1:
            sys.exit(f"mutant {name} no longer names one production decision")
        (package / source).write_text(text.replace(old, new))
        exe = work / f"replay-{name}"
        run(f"mutant-build-{name}", ["odin", "build", consumer, *check_modes.plain(), f"-out:{exe}"])
        trace = traces / f"{witness}_run.itf.json"
        run(f"mutant-{name}", [exe, trace], divergence=mismatch_line(trace, *divergence))

    binaries = []
    for mode, option in MODES.items():
        (work / mode).mkdir()
        run(f"noko-{mode}", ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", "odin/cmd/noko", "-vet",
                             "-vet-packages:main,webcli,webhost,localweb,webeditor", option,
                             f"-out:{work}/{mode}/noko"])
        binaries.append(work / mode / "noko")
    fixtures = work / "cli"
    fixtures.mkdir()
    print(run("cli", ["python", "-B", "tests/web_editor/cli.py", fixtures, *binaries],
              record=cli_record(len(binaries))), end="")
    print("web-editor gate ok; logs", logs)


if __name__ == "__main__":
    main()
