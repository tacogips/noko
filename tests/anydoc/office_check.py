"""Gate for Office reading: package boundary, Lean range proof, package tests with fatal bad
memory, mutation controls, connector pins and `noko document` over private synthetic files.
Run through `.raven/raven builds run` so RAVEN_RUN_DIR is private scratch. Logs stay under
.raven. No network, account or user data."""
from concurrent.futures import ThreadPoolExecutor
from functools import partial
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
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


def require(ok, detail):
    if not ok:
        raise ValueError(detail)


def pure_count():
    return sum(len(re.findall(r"^@\(test\)", p.read_text(), re.M)) for p in PKG.glob("*_test.odin"))


def unit(run, work, label, package, mode, count):
    """One package and mode. `run` judges the exit status; the output holds one
    whole success of exactly `count` tests."""
    text = run(f"{label}-{mode}", ["odin", "test", package, "-vet", f"-o:{mode}",
                                   "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
                                   f"-out:{work}/{label}-{mode}"])
    require(one_summary(text, count), f"{label}: expected {count} tests to finish and pass")


def check_unit():
    """Before any build: only one whole success counts, for either package."""
    for label, package, count in (("office", OFFICE, OFFICE_TESTS), ("pure", PKG, pure_count())):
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
    require(len(found) == 24, f"expected 24 office cases, found {len(found)}")
    return found


def main():
    os.chdir(ROOT)
    scratch_root = os.environ.get("RAVEN_RUN_DIR")
    if not scratch_root:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    check_unit()
    (ROOT / ".raven").mkdir(exist_ok=True)
    evidence = Path(tempfile.mkdtemp(prefix="office-check.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="office-bin.", dir=scratch_root))
    print("evidence", evidence.relative_to(ROOT), flush=True)
    sys.path.insert(0, str(TESTS))
    sys.path.insert(0, str(ROOT / "tests/connectorhost"))

    def run(name, argv, expect_fail=False, env=None, cwd=None):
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
        print(name, "exit", code, "(expected failure)" if expect_fail else "", flush=True)
        if (code == 0) == expect_fail:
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
        copy = work / "OfficeFalse.lean"
        copy.write_text(proof.read_text() + "\nexample : Office.column 0 0 1 = 2 := by decide\n")
        text = run("lean-false", [ROOT / ".raven/raven", "lean", "prove", copy], expect_fail=True)
        require("error" in text.lower(), "the false statement was not rejected by the prover")

    # ---- package tests, then one build per seeded defect (seeded.py) ---------------------
    pure_tests = pure_count()

    jobs = [lean]
    for mode in check_modes.select(("none", "speed")):
        jobs.append(partial(unit, run, work, "office", OFFICE, mode, OFFICE_TESTS))
        jobs.append(partial(unit, run, work, "pure", PKG, mode, pure_tests))
    parallel(jobs)
    # The mutants run after the clean jobs, under the same bound of two.
    require(len(CONTROLS) == 7, "seven Office mutants")
    seeded.check_controls(work, OFFICE, "OFFICE_MUTANT", "anydoc_office", CONTROLS, AUTHENTIC, NEAR)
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
    long_document = office_fixtures.docx(office_fixtures.paragraph("あ" * 2000))
    for name, data in {**office_fixtures.files(), "long.docx": long_document}.items():
        path = dirs["fx"] / name
        path.write_bytes(data)
        os.chmod(path, 0o600)
    env = {"PATH": "/usr/bin:/bin", "HOME": str(dirs["home"]), "TMPDIR": str(dirs["tmp"])}
    directory = os.path.realpath(dirs["fx"])

    def document(verb, names, *options):
        argv = [str(binary), "document", verb, "--authorize-read", "--directory", directory]
        for name in names:
            argv += ["--file", name]
        process = subprocess.run([*argv, *options], stdin=subprocess.DEVNULL, capture_output=True,
                                 env=env, cwd=dirs["cwd"], timeout=LIMIT)
        require(process.returncode in (0, 1) and process.stderr == b"",
                f"{verb} {names}: exit {process.returncode} {process.stderr[:300]!r}")
        items = json.loads(process.stdout.decode("utf-8"))["items"]
        require(len(items) == len(names), f"{verb} {names}: {len(items)} items")
        failed = any("failure" in item for item in items)
        require(process.returncode == (1 if failed else 0), f"{verb} {names}: exit {process.returncode}")
        return items

    cases = rows()
    for start in range(0, len(cases), 10):
        chunk = cases[start:start + 10]
        names = [row[0] for row in chunk]
        detected = document("detect", names, "--policy", "continue")
        converted = document("convert", names, "--policy", "continue")
        for (name, fmt, failure, golden), seen, item in zip(chunk, detected, converted):
            size = (dirs["fx"] / name).stat().st_size
            if name in DETECT_FAILURES:
                require(seen.get("failure") == DETECT_FAILURES[name], f"detect {name}: {seen}")
            else:
                want = DETECT_FORMATS.get(name, fmt.lower())
                require(seen.get("format") == want and seen.get("input_bytes") == size, f"detect {name}: {seen}")
            if failure != "None":
                require(item.get("failure") == failure.lower(), f"convert {name}: {item}")
                continue
            markdown = (TESTS / "golden" / golden).read_bytes().decode("utf-8")
            require(item.get("format") == fmt.lower() and item.get("input_bytes") == size
                    and item.get("untrusted") is True and item.get("truncated") is False
                    and item.get("markdown") == markdown, f"convert {name}: {item}")
    # 2,000 three byte characters against 1,024 bytes: 341 whole characters.
    cut = document("convert", ["long.docx"], "--max-output-kib", "1")[0]
    require(cut.get("truncated") is True and cut.get("markdown") == "あ" * 341, f"long.docx: {str(cut)[:200]}")


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
