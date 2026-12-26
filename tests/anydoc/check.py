"""Gate for the local Anydoc connector: package boundary, Lean proofs, unit tests in both
compile modes, a clean compiled consumer on real private files (checked, optimized and a
race-injection build), allocator faults, Quint exploration and ITF replay against the
production state machine, and negative controls that must each fail for the stated reason.
Run through `.raven/raven builds run` so RAVEN_RUN_DIR is private scratch. Complete logs
and a summary stay under .raven."""
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parent))
import seeded  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "odin/anydoc"
LOCAL = PKG / "local"
TESTS = ROOT / "tests/anydoc"
SEEDS = 20
STEPS = 14
UNIT_CONTROLS = {
    # mutant: the expectation that must fail
    "group_ok": seeded.Expect(
        "boundary_vectors", None,
        'testing.expectf(t, fmt.tprint(got) == f[11], "vector %q got %v", text, got)',
        r'vector "read 0o100(?:644|660|604) 501 501 1 7 7 100 1000 5000 0 Not_Private" got Ok',
        'vector "read 0o100644 501 501 1 7 7 100 1000 5000 0 Not_Private" got Ok'),
    "cancel_beats_done": seeded.Expect(
        "advance_policies", "// Completion beats cancel even when nothing was ever admitted.",
        "testing.expect_value(t, s.phase, Phase.Done)",
        r"expected s\.phase to be Done, got Cancelled", "expected s.phase to be Done, got Cancelled"),
    "ignore_cancel": seeded.Expect(
        "advance_policies", "// Pre-cancel: nothing starts.",
        "testing.expect_value(t, s.phase, Phase.Cancelled)",
        r"expected s\.phase to be Cancelled, got Busy", "expected s.phase to be Cancelled, got Busy"),
    "no_stop": seeded.Expect(
        "advance_policies", "// Stop commits the first error and ends.",
        "testing.expect_value(t, s.phase, Phase.Stopped)",
        r"expected s\.phase to be Stopped, got Idle", "expected s.phase to be Stopped, got Idle"),
}
# The other two vector rows that the group_ok mutant breaks, and wrong rows.
UNIT_AUTHENTIC = {"group_ok": tuple(
    f'vector "read {mode} 501 501 1 7 7 100 1000 5000 0 Not_Private" got Ok' for mode in ("0o100660", "0o100604"))}
UNIT_NEAR = {"group_ok": tuple(
    f'vector "read 0o100644 {row}" got {got}' for row, got in (
        ("501 501 1 7 7 100 1000 5000 1 Not_Private", "Ok"),
        ("501 501 1 7 7 100 1000 5000 0 Not_Private", "Linked")))}
REPLAY_CONTROLS = {
    # mutant: trace field that must differ
    "cancel_beats_done": "st.phase",
    "ignore_cancel": "st.phase",
    "no_stop": "st.phase",
}
ALLOWED_PURE_IMPORTS = {"base:runtime", "core:unicode/utf8"}
EPUB_VENDOR = "vendor/odin-epub"
EPUB_URL = "https://github.com/tacogips/odin-epub.git"
EPUB_PIN = "3771251e21abf2e8ad1adf0c0260ea1951fbcd30"


def check_epub_pin(run, require):
    """The reader is a declared submodule at one gitlink whose checkout is that exact, clean commit."""
    modules = (ROOT / ".gitmodules").read_text()
    section = re.search(r'\[submodule "%s"\]\s+path = %s\s+url = (\S+)' % (re.escape(EPUB_VENDOR), re.escape(EPUB_VENDOR)), modules)
    require(section is not None and section.group(1) == EPUB_URL, "vendor/odin-epub is not declared with the pinned URL")
    link = run("epub-gitlink", ["git", "ls-files", "-s", "--", EPUB_VENDOR])
    require(link.split()[:2] == ["160000", EPUB_PIN], "gitlink is not the pinned commit: " + link.strip())
    head = run("epub-checkout", ["git", "-C", EPUB_VENDOR, "rev-parse", "HEAD"])
    require(head.strip() == EPUB_PIN, "checkout is not the pinned commit: " + head.strip())
    dirty = run("epub-clean", ["git", "-C", EPUB_VENDOR, "status", "--porcelain", "--ignored=no"])
    require(dirty.strip() == "", "pinned checkout has local changes:\n" + dirty)


def main():
    os.chdir(ROOT)
    scratch_root = os.environ.get("RAVEN_RUN_DIR")
    if not scratch_root:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    (ROOT / ".raven").mkdir(exist_ok=True)
    evidence = Path(tempfile.mkdtemp(prefix="anydoc-check.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="anydoc-bin.", dir=scratch_root))
    print("evidence", evidence.relative_to(ROOT), flush=True)
    summary = {"steps": []}
    sys.path.insert(0, str(TESTS))
    import fixtures

    def run(name, argv, env=None, expect_fail=False, cwd=None, timeout=1800):
        log = evidence / (name + ".log")
        merged = dict(os.environ, **(env or {}))
        with log.open("x") as output:
            try:
                result = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                        timeout=timeout, env=merged, cwd=cwd or ROOT)
                code = result.returncode
            except subprocess.TimeoutExpired:
                code = None
        text = log.read_text(errors="replace")
        if code is None:
            raise RuntimeError(name + " timed out (a timeout is never a passing negative control)\n" + text[-1500:])
        ok = (code != 0) if expect_fail else (code == 0)
        summary["steps"].append({"name": name, "exit": code, "expected_failure": expect_fail,
                                 "log": str(log.relative_to(ROOT))})
        print(name, "exit", code, "(expected failure)" if expect_fail else "", flush=True)
        if not ok:
            raise RuntimeError(name + " failed:\n" + text[-2500:])
        return text

    def require(ok, detail):
        if not ok:
            raise ValueError(detail)

    def fresh_dir(label):
        d = work / label
        d.mkdir(mode=0o700)
        os.chmod(d, 0o700)
        return d

    # ---- the pinned EPUB reader: declared submodule, exact gitlink, matching checkout --------
    check_epub_pin(run, require)

    # ---- package boundary, including everything reachable transitively -------------------
    deps =ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
    shared = ["--forbid", "odin/adapter", "--forbid", "vendor/miko", "--forbid", "odin/cmd",
              "--forbid", "odin/aicli", "--forbid", "odin/flowapi", "--forbid", "odin/runhost",
              "--forbid", "odin/runstore", "--forbid", "odin/runstate", "--forbid", "odin/tui",
              "--forbid", "odin/planhost", "--forbid", "odin/pdfcli", "--forbid", "odin/workboard"]
    run("deps-pure", [sys.executable, "-B", deps, PKG, "--forbid", LOCAL, "--forbid", "vendor",
                     "--forbid-tests-under", PKG, *shared])
    run("deps-local", [sys.executable, "-B", deps, LOCAL, "--require", PKG, "--require", "vendor/odin-pdf",
                       "--require", EPUB_VENDOR, "--forbid", "vendor/raven", "--forbid-tests-under", LOCAL, *shared])
    run("deps-consumer", [sys.executable, "-B", deps, TESTS / "consumer", "--require", LOCAL, "--require", PKG,
                          "--require", EPUB_VENDOR, "--forbid", "vendor/raven",
                          "--forbid-tests-under", PKG, "--forbid-tests-under", LOCAL, *shared])
    run("deps-replay", [sys.executable, "-B", deps, PKG / "replay", "--require", PKG,
                        "--require", "vendor/raven/quint-odin", "--forbid", LOCAL, "--forbid", "vendor/odin-pdf",
                        "--forbid", EPUB_VENDOR])
    for source in sorted(PKG.glob("*.odin")):
        if source.name.endswith("_test.odin"):
            continue
        text = source.read_text()
        require(re.search(r"^\s*foreign\s+(import|\w+\s*\{)", text, re.M) is None, f"{source.name} imports foreign code")
        for imported in re.findall(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', text, re.M):
            require(imported in ALLOWED_PURE_IMPORTS, f"{source.name} imports {imported}")
    for source in sorted(LOCAL.glob("*.odin")):
        text = source.read_text()
        require(re.search(r"\bcore:(os|c/libc)\b|\bcore:sys/(?!posix)", text) is None, f"{source.name} uses a wider host surface")
        for banned in ("posix.system", "posix.exec", "posix.fork", "posix.popen", "libc.system", "getenv"):
            require(banned not in text, f"{source.name} uses {banned}")

    # ---- independent evaluation of the shared boundary vectors ----------------------------
    check_vectors(PKG / "proofs/vectors.txt", require)

    # ---- Lean: no holes, no axioms, false theorem rejected, pristine rerun -------------------
    lean = PKG / "proofs/Anydoc.lean"
    code = "\n".join(line for line in lean.read_text().splitlines() if not line.lstrip().startswith("--"))
    for banned in ("sorry", "admit", "axiom", "native_decide", "partial"):
        require(re.search(r"\b" + banned + r"\b", code) is None, "proof uses " + banned)
    run("lean", [ROOT / ".raven/raven", "lean", "prove", lean])
    false_dir = fresh_dir("lean-false")
    false_copy = false_dir / "AnydocFalse.lean"
    false_copy.write_text(lean.read_text() + "\nexample : Anydoc.charge 10 0 11 = some 11 := by decide\n")
    text = run("lean-false-theorem", [ROOT / ".raven/raven", "lean", "prove", false_copy], expect_fail=True)
    require("error" in text.lower() and "charge" in text, "false theorem was not rejected by the prover")
    false_copy.write_text(lean.read_text().replace("charge_some", "charge_gone", 1) + "\n")
    run("lean-broken-proof", [ROOT / ".raven/raven", "lean", "prove", false_copy], expect_fail=True)

    # ---- unit tests of the pure package, both modes, bad memory fatal ------------------------
    for mode in check_modes.select(("none", "speed")):
        run("pure-" + mode, ["odin", "test", PKG, "-vet", f"-o:{mode}",
                             "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
                             f"-out:{work}/pure-{mode}"])
    require(len(UNIT_CONTROLS) == 4, "four pure mutants")
    seeded.check_controls(work, PKG, "ANYDOC_MUTANT", "anydoc", UNIT_CONTROLS, UNIT_AUTHENTIC, UNIT_NEAR)
    seeded.controls(seeded.launcher(evidence, ROOT, summary["steps"]), work, PKG, "ANYDOC_MUTANT", "anydoc", UNIT_CONTROLS)

    # ---- in-package seams of the local adapter: page writer, bounded allocator, reader codes --------
    # (@(test) procedures in _test.odin files; the production closure above forbids them.)
    for mode in check_modes.select(("none", "speed")):
        run("local-" + mode, ["odin", "test", LOCAL, "-vet", "-vet-packages:anydoc,anydoc_local,local", f"-o:{mode}",
                              "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
                              f"-out:{work}/local-{mode}"])

    # ---- compiled consumer on real private files -----------------------------------------------
    flavors = check_modes.select((("none", ["-debug"], []), ("speed", [], []),
               ("hooks", [], ["-define:ANYDOC_HOOKS=true"])))
    for label, extra, defines in flavors:
        mode = label if label == "none" else check_modes.last()
        binary = work / ("consumer-" + label)
        run("consumer-build-" + label, ["odin", "build", TESTS / "consumer", "-vet",
                                        "-vet-packages:main,anydoc,local", f"-o:{mode}", *extra, *defines,
                                        f"-out:{binary}"])
        private, public = prepare(work, label, fixtures)
        out = run("consumer-run-" + label, [binary, private, public, TESTS])
        require("anydoc consumer ok" in out, "consumer did not finish")
    # The same real files with the seeded permission defect must be caught by the consumer.
    mutant_bin = work / "consumer-mutant"
    run("consumer-build-group_ok", ["odin", "build", TESTS / "consumer", "-vet", "-vet-packages:main,anydoc,local",
                                    check_modes.tool(), "-define:ANYDOC_MUTANT=group_ok", f"-out:{mutant_bin}"])
    private, public = prepare(work, "mutant", fixtures)
    text = run("consumer-run-group_ok", [mutant_bin, private, public, TESTS], expect_fail=True)
    require("public.csv" in text, "the permission defect was not caught on public.csv")

    # A stat of the first name before the batch is admitted changes neither the
    # rejection nor the empty batch; only the observer of a hook build sees it.
    early_bin = work / "consumer-early-leaf"
    run("consumer-build-early_leaf", ["odin", "build", TESTS / "consumer", "-vet", "-vet-packages:main,anydoc,local",
                                      check_modes.tool(), "-define:ANYDOC_HOOKS=true", "-define:ANYDOC_MUTANT=early_leaf",
                                      f"-out:{early_bin}"])
    private, public = prepare(work, "early-leaf", fixtures)
    text = run("consumer-run-early_leaf", [early_bin, private, public, TESTS], expect_fail=True)
    require("leaf stats" in text, "an early leaf stat was not caught")

    # A changed golden byte must fail the driver.
    shadow = work / "tests-shadow"
    shutil.copytree(TESTS / "golden", shadow / "golden")
    shutil.copy(TESTS / "cases.txt", shadow / "cases.txt")
    shutil.copy(TESTS / "stress_cases.txt", shadow / "stress_cases.txt")
    shutil.copy(TESTS / "office_cases.txt", shadow / "office_cases.txt")
    golden = shadow / "golden/basic.out"
    data = bytearray(golden.read_bytes())
    data[data.index(b"alpha")] ^= 0x01
    golden.write_bytes(bytes(data))
    private, public = prepare(work, "golden", fixtures)
    text = run("consumer-run-golden-mutation", [work / f"consumer-{check_modes.last()}", private, public, shadow], expect_fail=True)
    require("basic.csv" in text, "golden mutation failed for the wrong reason")

    # ---- negative compile controls: private symbols and closed tags -----------------------------
    cases = {"private_parser": ("rtf_convert",), "private_meta": ("fd_meta",), "bad_mode": ("Operation", "string")}
    for name, tokens in cases.items():
        text = run("negative-" + name, ["odin", "check", TESTS / "negative" / (name + ".odin"), "-file", "-vet"],
                   expect_fail=True)
        require(any(token in text for token in tokens), f"{name} failed for the wrong reason")
    run("negative-public-ok", ["odin", "check", TESTS / "negative/public_ok.odin", "-file", "-vet"])

    # ---- Quint: model check, named witnesses, coverage, counterexamples ---------------------------
    model = PKG / "model.qnt"
    run("quint-check", [ROOT / ".raven/raven", "quint", "check", model])
    witnesses = run("quint-witnesses", ["quint", "test", model, "--backend", "rust", "--match", "_run$",
                                         "--out-itf", str(evidence / "{test}.itf.json")])
    require("passing" in witnesses and "failing" not in witnesses, "witness runs did not all pass")
    traces = sorted(evidence.glob("*_run*.itf.json"))
    require(len(traces) >= 15, f"expected a trace per named witness, found {len(traces)}")
    witness_count = len(traces)
    for seed in range(1, SEEDS + 1):
        target = evidence / f"seed-{seed}.itf.json"
        run(f"quint-seed-{seed}", ["quint", "run", model, "--backend", "rust", "--invariant", "safe",
                                    "--max-steps", str(STEPS), "--max-samples", "1", "--seed", str(seed),
                                    "--out-itf", str(target)])
        traces.append(target)
    coverage(traces, require)
    for bad in ("neverCancelled", "neverStopped", "failuresNeverCommit"):
        text = run("quint-false-" + bad, ["quint", "run", model, "--backend", "rust", "--invariant", bad,
                                           "--max-steps", "12", "--max-samples", "2000", "--seed", "7"],
                   expect_fail=True, timeout=1800)
        low = text.lower()
        require("violat" in low and re.search(r"QNT\d+", text) is None and "syntax" not in low,
                f"{bad}: expected a real counterexample, got:\n{text[-800:]}")

    # ---- replay through production advance; every control must fail on its field --------------------
    clean = work / "replay-clean"
    run("replay-build-clean", ["odin", "build", PKG / "replay", "-vet", check_modes.tool(), f"-out:{clean}"])
    run("replay-clean", [clean, *traces], env={"RAVEN_RUN_DIR": str(work)})
    for mutant, field in REPLAY_CONTROLS.items():
        binary = work / ("replay-" + mutant)
        run("replay-build-" + mutant, ["odin", "build", PKG / "replay", "-vet", check_modes.tool(),
                                         f"-define:ANYDOC_MUTANT={mutant}", f"-out:{binary}"])
        failing = None
        for trace in traces[:witness_count]:
            log = evidence / f"control-{mutant}-{trace.stem}.log"
            with log.open("x") as output:
                result = subprocess.run([str(binary), str(trace)], stdout=output, stderr=subprocess.STDOUT,
                                        env=dict(os.environ, RAVEN_RUN_DIR=str(work)), timeout=1800)
            text = log.read_text(errors="replace")
            if result.returncode == 1 and "kind STATE_MISMATCH" in text and f"field {field}:" in text:
                failing = trace
                break
        require(failing is not None, f"replay control {mutant} never failed the {field} comparison")
        run("replay-control-" + mutant + "-clean", [clean, failing], env={"RAVEN_RUN_DIR": str(work)})
    # A changed expectation in a real trace is rejected by the clean build.
    changed = work / "changed.itf.json"
    source = next(t for t in traces if t.name.startswith("continue_run"))
    doc = json.loads(source.read_text())
    last = doc["states"][-1]["st"]["completed"]
    doc["states"][-1]["st"]["completed"] = (
        {"#bigint": str(int(last["#bigint"]) + 1)} if isinstance(last, dict) else last + 1)
    changed.write_text(json.dumps(doc))
    text = run("replay-changed-expectation", [clean, changed], expect_fail=True, env={"RAVEN_RUN_DIR": str(work)})
    require("st.completed" in text, "changed expectation failed for the wrong reason")
    run("replay-clean-final", [clean, *traces], env={"RAVEN_RUN_DIR": str(work)})

    # ---- pristine rerun of the proof and the unit tests after every control -----------------------------
    run("lean-final", [ROOT / ".raven/raven", "lean", "prove", lean])
    run("pure-final", ["odin", "test", PKG, "-vet", check_modes.tool(), "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                       "-define:ODIN_TEST_THREADS=1", f"-out:{work}/pure-final"])
    summary["coverage"] = {"witnesses": witness_count, "seeds": SEEDS, "steps_per_seed": STEPS}
    # The witnesses replay the unchanged batch state machine only. EPUB parsing, native
    # allocation, Unicode and the admission prices are held by the consumer, the in-package
    # tests and the Lean arithmetic above, never by Quint.
    require("epub" not in model.read_text().lower(), "the batch model must stay independent of EPUB")
    summary["quint_scope"] = "batch phase, policy, cancellation and counts; no format, parser or pricing"
    (evidence / "summary.json").write_text(json.dumps(summary, indent=2))
    print("anydoc check passed", (evidence / "summary.json").relative_to(ROOT))


def prepare(work, label, fixtures):
    private = work / ("fx-" + label)
    private.mkdir(mode=0o700)
    fixtures.build(private)
    public = work / ("pub-" + label)
    public.mkdir()
    os.chmod(public, 0o755)
    return private, public


def int_of(value):
    return int(value["#bigint"]) if isinstance(value, dict) else int(value)


def coverage(traces, require):
    totals, phases, policies = set(), set(), set()
    cancelled_at = set()
    for trace in traces:
        for state in json.loads(trace.read_text())["states"]:
            st = state["st"]
            totals.add(int_of(st["total"]))
            phases.add(st["phase"])
            policies.add(st["policy"])
            if st["phase"] == "Cancelled":
                cancelled_at.add(int_of(st["completed"]) > 0)
    require(totals >= {0, 1, 2, 3}, f"traces do not cover 0 to 3 items: {sorted(totals)}")
    require(phases >= {"Idle", "Busy", "Done", "Stopped", "Cancelled"}, f"phases reached: {sorted(phases)}")
    require(policies == {"Stop", "Continue"}, f"policies reached: {sorted(policies)}")
    require(cancelled_at == {True, False}, "cancellation was not witnessed both before and after progress")


def check_vectors(path, require):
    """Python evaluation of the vector file with its own bit logic, never the Odin code."""
    count = 0
    for raw in path.read_text().splitlines():
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        f = line.split()
        if f[0] == "charge":
            cap, used, n = int(f[1]), int(f[2]), int(f[3])
            ok = used <= cap and n <= cap - used
            require(ok == (f[4] == "true") and (used + n if ok else used) == int(f[5]), "vector " + line)
        elif f[0] == "read":
            mode, uid, euid, links, dev, ddev = (int(f[1], 0), int(f[2]), int(f[3]), int(f[4]), int(f[5]), int(f[6]))
            size, item_cap, batch_cap, used = int(f[7]), int(f[8]), int(f[9]), int(f[10])
            kind = mode & 0o170000
            if kind != 0o100000: verdict = "Not_Regular"
            elif uid != euid: verdict = "Wrong_Owner"
            elif mode & 0o077 or not mode & 0o400: verdict = "Not_Private"
            elif links != 1: verdict = "Linked"
            elif dev != ddev: verdict = "Other_Device"
            elif size < 0: verdict = "Bad_Size"
            elif size > item_cap: verdict = "Too_Large"
            elif used > batch_cap or size > batch_cap - used: verdict = "Batch_Input"
            else: verdict = "Ok"
            require(verdict == f[11], "vector " + line + " -> " + verdict)
        elif f[0] == "epub_open":
            size = int(f[1])
            require(4 * size + min(48 * 2**20, 32 * size) == int(f[2]), "vector " + line)
        elif f[0] == "epub_import":
            size, occ = int(f[1]), int(f[2])
            require(min(128 * 2**20, 32 * size + 4096 * occ) == int(f[3]), "vector " + line)
        else:
            require(False, "unknown vector " + line)
        count += 1
    require(count >= 30, "too few vectors")


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
