"""Gate for Office reading: package boundary, Lean range proof, package tests with fatal bad
memory, mutation controls, connector pins and `noko document` over private synthetic files.
Run through `.raven/raven builds run` so RAVEN_RUN_DIR is private scratch. Logs stay under
.raven. No network, account or user data."""
from concurrent.futures import ThreadPoolExecutor
from functools import partial
import importlib.util
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parent))
import seeded  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[1] / "web_editor"))
from judgments import one_summary  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "odin/anydoc"
OFFICE = PKG / "office"
LOCAL = PKG / "local"
TESTS = ROOT / "tests/anydoc"
LIMIT = 1800
WORKERS = seeded.WORKERS
OFFICE_TESTS = 24
OFFICE_CASES = 24
IMPORTS = {"base:runtime", "core:compress", "core:compress/deflate", "core:hash", "core:io",
           "core:slice", "core:unicode/utf8", ".."}


def _said(message):
    """An Expect's pattern and sample from one whole message of its expectation."""
    return re.escape(message), message


# The whole messages, derived by hand from office_test.odin and each seeded branch.
_TRAILING = "testing.expect_value(t, r.text, c.want)"
# A lexical order of the four names is slide1, slide10, slide11, slide2.
_LEXICAL = "expected r.text to be one\n\ntwo\n\nten\n\neleven, got one\n\nten\n\neleven\n\ntwo"
# Text outside `t` is kept: the deleted run, the field code and the drawing offset.
_DELETED = "expected r.text to be A\tB\nC-D\nbox\n\u6771\u4eac, got A\tB\nC-D\ngone PAGE 12345box\n\u6771\u4eac"
# A full sink that stays full drops the later section: slides and cells, then PowerPoint.
_FULL = ("expected r.text to be ab\n\nc, got ab", "expected r.text to be a\tb, got a",
         "expected r.text to be ab\nc, got ab")
CONTROLS = {
    # OFFICE_MUTANT: the expectation that must fail
    "slide_order": seeded.Expect(
        "slides_in_number_order", None,
        r'expect_text(t, .Pptx, input, "one\n\ntwo\n\nten\n\neleven")', *_said(_LEXICAL)),
    "skip_crc": seeded.Expect(
        "zip_refuses_damage", None, "expect_failure(t, .Docx, changed, .Malformed)",
        *_said("expected r.res.failure to be Malformed, got None")),
    "no_total": seeded.Expect(
        "zip_total_limit", None, "testing.expect_value(t, r.res.failure, anydoc.Failure.Limit)",
        *_said("expected r.res.failure to be Limit, got Malformed")),
    "next_string": seeded.Expect(
        "sheet_cells", None, r'expect_text(t, .Excel, book(shared), "zero\t\ttwo")',
        *_said("expected r.res.failure to be None, got Malformed")),
    "free_strings": seeded.Expect(
        "shared_strings_are_charged", None, "testing.expect_value(t, r.res.failure, anydoc.Failure.Limit)",
        *_said("expected r.res.failure to be Limit, got None")),
    "keep_deleted": seeded.Expect(
        "word_text_rules", None, r'expect_text(t, .Docx, docx(body), "A\tB\nC-D\nbox\n東京")',
        *_said(_DELETED)),
    "stay_full": seeded.Expect(
        "trailing_space_reopens", None, _TRAILING,
        "|".join(re.escape(message) for message in _FULL), _FULL[0]),
}
AUTHENTIC = {"stay_full": _FULL[1:]}
# Wrong values that begin as a right message does.
NEAR = {
    "slide_order": ("expected r.text to be one\n\ntwo\n\nten\n\neleven, got one\n\ntwo\n\nten\n\neleven",
                    "expected r.text to be one\n\ntwo\n\nten\n\neleven, got eleven\n\none\n\nten\n\ntwo"),
    "keep_deleted": ("expected r.text to be A\tB\nC-D\nbox\n\u6771\u4eac, got A\tB\nC-D\ngone box\n\u6771\u4eac",),
    # The last three differ from a right message only in trailing whitespace.
    "stay_full": ("expected r.text to be a\tb, got ab", "expected r.text to be ab\n\nc, got abc",
                  _FULL[1] + "\t", _FULL[0] + " ", _FULL[0] + "\n"),
}
# `detect` of the rows of office_cases.txt that do not convert: the format named by head and
# suffix, or the failure word.
DETECT_FORMATS = {"locked.docx": "docx", "flag1.docx": "docx", "old.xls": "excel",
                  "badcrc.docx": "docx", "doctype.docx": "docx", "nopart.docx": "docx", "bomb.docx": "docx"}
DETECT_FAILURES = {"renamed.docx": "unsupported", "book.xlsb": "unsupported"}
# `Office.column 0 0 1` is 1 by its definition.
FALSE_PROPOSITION = "Office.column 0 0 1 = 2"


def require(ok, detail):
    if not ok:
        raise ValueError(detail)


def unit(run, work, label, package, mode, count):
    """One package and mode. `run` judges the exit status; the output holds one
    whole success of exactly `count` tests."""
    text = run(f"{label}-{mode}", ["odin", "test", package, "-vet", f"-o:{mode}",
                                   "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
                                   f"-out:{work}/{label}-{mode}"])
    require(one_summary(text, count), f"{label}: expected {count} tests to finish and pass")


def check_unit():
    """Before any build: only one whole success counts, for either package."""
    for label, package, count in (("office", OFFICE, OFFICE_TESTS), ("pure", PKG, seeded.test_count(PKG))):
        line = f"Finished {count} tests in 1ms. All tests were successful.\n"
        unit(lambda name, argv: line, Path("/t"), label, package, "none", count)
        for what, text in (
                ("a lone duration", f"Finished {count} tests in 1ms."),
                ("a cut second count", line + "Finished 9 tests"),
                ("a duplicate report", line + line),
                ("another count", line.replace(f" {count} ", f" {count + 1} "))):
            try:
                unit(lambda name, argv, text=text: text, Path("/t"), label, package, "none", count)
            except ValueError:
                continue
            require(False, f"{label}: {what} was accepted")


def rows():
    found = []
    for raw in (TESTS / "office_cases.txt").read_text().splitlines():
        line = raw.strip()
        if line and not line.startswith("#"):
            found.append(line.split())
    require(len(found) == OFFICE_CASES, f"expected {OFFICE_CASES} office cases, found {len(found)}")
    return found


def check_inventory(cases, files):
    """Each fixture of `files` has exactly one row of `cases`. long.docx is the
    name of the truncation fixture, so none of them may take it."""
    names = [row[0] for row in cases]
    require("long.docx" not in files, "long.docx is reserved for the truncation fixture")
    require(len(files) == OFFICE_CASES and sorted(names) == sorted(files), "the rows do not cover the fixtures once")


def result_oracle():
    """The independent encoder of `noko document`, under its own module name: the
    connector's oracle is imported as `cli_oracle`."""
    spec = importlib.util.spec_from_file_location("document_cli_oracle", ROOT / "tests/documentcli/cli_oracle.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def office_item(verb, row, size):
    """The encoder's item of one row of office_cases.txt under `detect` or `convert`."""
    name, fmt, failure, golden = row
    if verb == "detect":
        if name in DETECT_FAILURES:
            return ("fail", DETECT_FAILURES[name])
        return ("ok", DETECT_FORMATS.get(name, fmt.lower()), size)
    if failure != "None":
        return ("fail", failure.lower())
    return ("md", fmt.lower(), size, (TESTS / "golden" / golden).read_bytes(), False)


def judge_document(oracle, verb, items, code, stdout, stderr):
    """The exit that the expected failures give, a silent stderr and exactly the
    one complete result with `items` in row order. Only the values of the five
    usage counters are the run's own."""
    failed = any(item[0] == "fail" for item in items)
    require(code == (1 if failed else 0) and stderr == b"", f"{verb}: exit {code} {stderr[:300]!r}")
    usage = oracle.usage_of(stdout)
    require(usage is not None and stdout == oracle.expected_result(verb, items, "complete", usage),
            f"{verb}: not the expected result: {stdout[:300]!r}")


def check_judgments(directory):
    """Before any build: the proof, inventory and result judgments accept their
    own intended case and refuse each single change."""
    def refused(action, what):
        try:
            action()
        except (RuntimeError, ValueError):
            return
        require(False, f"control of the controls: {what} was accepted")

    original = "def column := 1\n"
    report = ("/p/OfficeFalse.lean:3:45: error: Tactic `decide` proved that the proposition\n"
              f"  {FALSE_PROPOSITION}\nis false\n")

    def proof(text, code=1):
        def run(name, argv, expect=(0,)):
            if code not in expect:
                raise RuntimeError(f"{name}: exit {code}")
            return text
        seeded.false_example(run, ["prove"], directory, original, "lean-false", "OfficeFalse.lean",
                             FALSE_PROPOSITION)

    proof(report)
    for what, text, code in (
            ("a missing file", "no such file or directory: OfficeFalse.lean\n", 1),
            ("another location", report.replace(":3:", ":1:"), 1),
            ("the Anydoc report", report.replace("Office", "Anydoc"), 1),
            ("a signal", report, -9), ("a success", report, 0)):
        refused(lambda: proof(text, code), what)
    refused(lambda: seeded.rejected_proof(lambda name, argv, expect: report, ["prove"], directory, original,
                                          "lean-false", "OfficeFalse.lean", original, {3}, "Tactic"),
            "an unchanged private copy")

    cases = rows()
    files = dict.fromkeys(row[0] for row in cases)
    rust = next(row for row in cases if row[0] == "rust.docx")
    for ordered in (cases, cases[::-1]):
        check_inventory(ordered, files)
        repeated = [rust if row[0] == "bomb.docx" else row for row in ordered]
        require(len(repeated) == OFFICE_CASES and sum(new != old for new, old in zip(repeated, ordered)) == 1,
                "control of the controls: a repeated row for another changed nothing")
        refused(lambda: check_inventory(repeated, files), "a repeated row for another")
    # One row and its fixture renamed together: the names still match each other.
    reserved = [["long.docx", *row[1:]] if row is rust else row for row in cases]
    refused(lambda: check_inventory(reserved, dict.fromkeys(row[0] for row in reserved)), "a fixture named long.docx")
    for what, changed in (
            ("a missing row", cases[:-1]),
            ("an extra row", [*cases, ["other.docx", *cases[0][1:]]]),
            ("another name", [["other.docx", *cases[0][1:]], *cases[1:]])):
        refused(lambda: check_inventory(changed, files), what)

    oracle = result_oracle()
    items = [("md", "docx", 9, b"text", True), ("fail", "encrypted")]
    good = oracle.expected_result("convert", items, "complete", [1, 2, 3, 4, 0])
    judge_document(oracle, "convert", items, 1, good, b"")
    for what, old, new in (
            ("no metadata", good[:good.index(b'"items"')], b"{"),
            ("a repeated key", b'"version":1,', b'"version":1,"version":1,'),
            ("another version", b'"version":1,', b'"version":2,'),
            ("another reason", b'"complete"', b'"stopped"'),
            ("another counter", b'"failed":1', b'"failed":0'),
            ("a Boolean usage", b'"input":1,', b'"input":true,'),
            ("a negative usage", b'"reads":4', b'"reads":-4'),
            ("another index", b'"index":1', b'"index":2'),
            ("content on a refusal", b'"failure":"encrypted"', b'"failure":"encrypted","markdown":""'),
            ("no trust warning", b'"untrusted":true,', b""),
            ("a second result", good, good + good)):
        require(good.count(old) == 1, f"control of the controls: {what} changed nothing")
        refused(lambda: judge_document(oracle, "convert", items, 1, good.replace(old, new), b""), what)
    refused(lambda: judge_document(oracle, "convert", items, 0, good, b""), "another exit")
    refused(lambda: judge_document(oracle, "convert", items, 1, good, b"note\n"), "a line on stderr")
    detected = [("ok", "docx", 9)]
    plain = oracle.expected_result("detect", detected, "complete", [1, 0, 3, 4, 0])
    judge_document(oracle, "detect", detected, 0, plain, b"")
    refused(lambda: judge_document(oracle, "detect", detected, 0,
                                   plain.replace(b'"input_bytes":9', b'"input_bytes":9,"markdown":"x"'), b""),
            "Markdown from detect")


@fault_controls.rehearsal
def check_seeded_judgments(work):
    require(len(CONTROLS) == 7, "seven Office mutants")
    seeded.check_controls(work, OFFICE, "OFFICE_MUTANT", "anydoc_office", CONTROLS, AUTHENTIC, NEAR)


def main():
    faults = fault_controls.wanted("verify:office-read", [
        *fault_controls.defines("OFFICE_MUTANT", CONTROLS, OFFICE),
        ("Lean false example", OFFICE / "proofs/Office.lean", "end Office"),
    ])
    os.chdir(ROOT)
    scratch_root = os.environ.get("RAVEN_RUN_DIR")
    if not scratch_root:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    check_unit()
    (ROOT / ".raven").mkdir(exist_ok=True)
    evidence = Path(tempfile.mkdtemp(prefix="office-check.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="office-bin.", dir=scratch_root))
    print("evidence", evidence.relative_to(ROOT), flush=True)
    judgments = work / "judgments"
    judgments.mkdir(mode=0o700)
    check_judgments(judgments)
    sys.path.insert(0, str(TESTS))
    sys.path.insert(0, str(ROOT / "tests/connectorhost"))

    def run(name, argv, env=None, cwd=None, expect=(0,)):
        log = evidence / (name + ".log")
        with log.open("x") as output:
            try:
                code = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                      timeout=LIMIT, env=env, cwd=cwd or ROOT).returncode
            except subprocess.TimeoutExpired:
                code = None
        text = log.read_text(errors="replace")
        if code is None:
            raise RuntimeError(name + " timed out (a timeout is never a passing negative control)")
        print(name, "exit", code, "(expected failure)" if 0 not in expect else "", flush=True)
        if code not in expect:
            raise RuntimeError(name + " failed:\n" + text[-2500:])
        return text

    def parallel(jobs):
        with ThreadPoolExecutor(WORKERS) as pool:
            for future in [pool.submit(job) for job in jobs]:
                future.result()

    # ---- package boundary and source rules ----------------------------------------------
    deps = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
    run("deps-office", [sys.executable, "-B", deps, OFFICE, "--require", PKG, "--forbid", LOCAL, "--forbid", "vendor",
                        "--forbid", "odin/cmd", "--forbid", "odin/connectors", "--forbid-tests-under", OFFICE])
    run("deps-local-office", [sys.executable, "-B", deps, LOCAL, "--require", OFFICE])
    for source in sorted(OFFICE.glob("*.odin")):
        if source.name.endswith("_test.odin"):
            continue
        text = source.read_text()
        require(re.search(r"^\s*foreign\s+(import|\w+\s*\{)", text, re.M) is None, f"{source.name} imports foreign code")
        require("#no_bounds_check" not in text, f"{source.name} disables bounds checks")
        for imported in re.findall(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', text, re.M):
            require(imported in IMPORTS, f"{source.name} imports {imported}")

    # ---- Lean: no holes, no axioms, a false statement is rejected ------------------------
    def lean():
        proof = OFFICE / "proofs/Office.lean"
        code = "\n".join(line for line in proof.read_text().splitlines() if not line.lstrip().startswith("--"))
        for banned in ("sorry", "admit", "axiom", "native_decide", "partial"):
            require(re.search(r"\b" + banned + r"\b", code) is None, "proof uses " + banned)
        run("lean", [ROOT / ".raven/raven", "lean", "prove", proof])
        if faults:
            seeded.false_example(run, [ROOT / ".raven/raven", "lean", "prove"], work, proof.read_text(),
                                 "lean-false", "OfficeFalse.lean", FALSE_PROPOSITION)

    # ---- package tests, then one build per seeded defect (seeded.py) ---------------------
    pure_tests = seeded.test_count(PKG)

    jobs = [lean]
    for mode in check_modes.select(("none", "speed")):
        jobs.append(partial(unit, run, work, "office", OFFICE, mode, OFFICE_TESTS))
        jobs.append(partial(unit, run, work, "pure", PKG, mode, pure_tests))
    parallel(jobs)
    # The mutants run after the clean jobs, under the same bound of two.
    check_seeded_judgments(work)
    if faults:
        seeded.controls(seeded.launcher(evidence, ROOT), work, OFFICE, "OFFICE_MUTANT", "anydoc_office", CONTROLS)

    # ---- connector pins cover the changed pure files -------------------------------------
    import cli_oracle
    vendor = subprocess.check_output(["git", "rev-parse", "HEAD:vendor/odin-pdf"], text=True, timeout=LIMIT).strip()
    lock = [line.strip() for line in (ROOT / "odin/connectors/host/pins.lock").read_text().splitlines()
            if line.strip() and not line.startswith("#")]
    require(lock == cli_oracle.expected_lock(vendor), "pins.lock differs from the independent oracle")

    document_cli(work)
    print("office check passed", evidence.relative_to(ROOT))


def document_cli(work):
    import office_fixtures
    binary = check_modes.noko()
    require(binary.is_file(), f"missing {binary}: run the task, which builds it")
    base = work / "cli"
    base.mkdir(mode=0o700)
    dirs = {}
    for name in ("fx", "home", "cwd", "tmp"):
        dirs[name] = base / name
        dirs[name].mkdir(mode=0o700)
        os.chmod(dirs[name], 0o700)
    fixtures = office_fixtures.files()
    cases = rows()
    check_inventory(cases, fixtures)
    long_document = office_fixtures.docx(office_fixtures.paragraph("あ" * 2000))
    for name, data in {**fixtures, "long.docx": long_document}.items():
        path = dirs["fx"] / name
        path.write_bytes(data)
        os.chmod(path, 0o600)
    env = {"PATH": "/usr/bin:/bin", "HOME": str(dirs["home"]), "TMPDIR": str(dirs["tmp"])}
    directory = os.path.realpath(dirs["fx"])
    oracle = result_oracle()

    def document(verb, names, items, *options):
        argv = [str(binary), "document", verb, "--authorize-read", "--directory", directory]
        for name in names:
            argv += ["--file", name]
        process = subprocess.run([*argv, *options], stdin=subprocess.DEVNULL, capture_output=True,
                                 env=env, cwd=dirs["cwd"], timeout=LIMIT)
        judge_document(oracle, verb, items, process.returncode, process.stdout, process.stderr)

    for start in range(0, len(cases), 10):
        chunk = cases[start:start + 10]
        names = [row[0] for row in chunk]
        sizes = [(dirs["fx"] / name).stat().st_size for name in names]
        for verb in ("detect", "convert"):
            items = [office_item(verb, row, size) for row, size in zip(chunk, sizes)]
            document(verb, names, items, "--policy", "continue")
    # 2,000 three byte characters against 1,024 bytes: 341 whole characters.
    cut = ("md", "docx", (dirs["fx"] / "long.docx").stat().st_size, ("あ" * 341).encode(), True)
    document("convert", ["long.docx"], [cut], "--max-output-kib", "1")


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
