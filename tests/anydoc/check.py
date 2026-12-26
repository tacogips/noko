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
sys.path.append(str(Path(__file__).resolve().parents[1] / "web_editor"))
from judgments import ANSI, diverged, one_summary, replayed, scripted_report  # noqa: E402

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
# The named runs of model.qnt, listed a second time.
WITNESSES = (
    "stop_run", "stop_after_ok_run", "continue_run", "continue_all_fail_run", "cancel_before_run",
    "cancel_before_stop_run", "cancel_after_progress_run", "cancel_after_failure_run",
    "complete_beats_cancel_run", "cancel_while_busy_ignored_run", "terminal_absorbs_run",
    "commit_without_item_run", "empty_run", "single_run", "last_failure_under_stop_run",
)
# mutant: the witness, row and action of the first difference, and the phase that
# the model expects there against the one of the seeded transition.
PHASE_CONTROLS = {
    "cancel_beats_done": ("empty_run", 1, "Poll", "Done", "Cancelled"),
    "ignore_cancel": ("cancel_before_run", 1, "Poll", "Cancelled", "Busy"),
    "no_stop": ("stop_run", 2, "Commit_Failed", "Stopped", "Idle"),
}
# A recorded input of stop_run that the model cannot produce:
# (label, row, action, field of `inp`, value).
INPUT_CONTROLS = (
    ("init-cancel", 0, "Init", "cancel", True),
    ("poll-policy", 1, "Poll", "policy", "Continue"),
    ("poll-total", 1, "Poll", "total", 2),
)
CONSUMER_OK = "anydoc consumer ok"
# The record of each seeded consumer, from tests/anydoc/consumer/main.odin.
GROUP_OK_RECORD = "FAIL: public.csv: failure None want Denied"
EARLY_LEAF_RECORD = "FAIL: reject case 0: 1 leaf stats"
GOLDEN_RECORD = ('FAIL: basic.csv: markdown "| name | value |\\n| --- | --- |\\n| alpha | 42 |"'
                 ' want "| name | value |\\n| --- | --- |\\n| `lpha | 42 |"')
FALSE_EXAMPLE = "example : Anydoc.charge 10 0 11 = some 11 := by decide"
ALLOWED_PURE_IMPORTS = {"base:runtime", "core:unicode/utf8"}
EPUB_VENDOR = "vendor/odin-epub"
EPUB_URL = "https://github.com/tacogips/odin-epub.git"
EPUB_PIN = "3771251e21abf2e8ad1adf0c0260ea1951fbcd30"


def require(ok, detail):
    if not ok:
        raise ValueError(detail)


# ---- judgments of one command each. `run(name, argv, env, expect)` judges the exit
# status and gives the output; no refusal repeats that output, its log has it. ----

def unit(run, label, argv, count):
    """One whole success of exactly `count` tests."""
    require(one_summary(run(label, argv), count), f"{label}: expected {count} tests to finish and pass")


def proof_controls(run, prover, source, directory):
    """Two private copies of the proof, each rejected for its own reason: a false
    example at its own line, and a use of the renamed theorem left unresolved."""
    original = source.read_text()

    def rejected(name, copy, text, lines, message):
        require(text != original, f"{name}: the private copy is unchanged")
        path = directory / copy
        path.write_text(text)
        out = run(name, [*prover, path], expect=(1,))
        found = re.finditer(rf"(?m)^(?:.*/)?{re.escape(copy)}:([0-9]+):[0-9]+: error(?:\([^)\n]*\))?: {message}", out)
        require(any(int(at[1]) in lines for at in found), f"{name}: rejected for another reason")

    false = original + "\n" + FALSE_EXAMPLE + "\n"
    rejected("lean-false-theorem", "AnydocFalse.lean", false,
             {number for number, line in enumerate(false.split("\n"), 1) if line == FALSE_EXAMPLE},
             r"Tactic `decide` proved that the proposition\n  Anydoc\.charge 10 0 11 = some 11\nis false$")
    require(original.count("theorem charge_some ") == 1, "the proof declares charge_some once")
    broken = original.replace("theorem charge_some ", "theorem charge_gone ")
    rejected("lean-broken-proof", "AnydocBroken.lean", broken,
             {number for number, line in enumerate(broken.split("\n"), 1)
              if re.search(r"\bcharge_some\b", line) and not line.lstrip().startswith("--")},
             r"[Uu]nknown identifier [`'](?:Anydoc\.)?charge_some[`']")


def consumer_clean(run, name, argv):
    """Exit 0, and the clean marker once as the last line, with no failure."""
    lines = run(name, argv).rstrip("\n").split("\n")
    require(lines[-1] == CONSUMER_OK and lines.count(CONSUMER_OK) == 1
            and not any(line.startswith(("FAIL: ", "anydoc consumer: ")) for line in lines),
            f"{name}: no clean completion")


def consumer_caught(run, name, argv, record):
    """Exit 1, the mapped failure among the records, and as the last line the one
    total that counts exactly those records."""
    lines = run(name, argv, expect=(1,)).rstrip("\n").split("\n")
    failed = sum(line.startswith("FAIL: ") for line in lines)
    require(record in lines and CONSUMER_OK not in lines and lines[-1] == f"anydoc consumer: {failed} failures"
            and sum(line.startswith("anydoc consumer: ") for line in lines) == 1,
            f"{name}: the mapped failure {record!r} did not end the run")


def witness_traces(model, directory):
    """The one trace of each named witness. The model declares exactly these runs
    and the directory holds exactly their files."""
    declared = re.findall(r"^  run (\w+) =", model.read_text(), re.M)
    require(sorted(declared) == sorted(WITNESSES), f"model.qnt declares other runs: {sorted(declared)}")
    emitted = sorted(path.name for path in directory.glob("*.itf.json"))
    require(emitted == sorted(f"{name}.itf.json" for name in WITNESSES), f"not one trace per witness: {emitted}")
    return [directory / f"{name}.itf.json" for name in WITNESSES]


def replay_clean(run, name, binary, traces, env=None):
    """Exit 0, the one Raven success and the runner's own record, both with the
    work that these traces hold: one Init row each, every other row a step."""
    text = ANSI.sub("", run(name, [binary, *traces], env=env))
    count = len(traces)
    steps = sum(len(json.loads(trace.read_text())["states"]) - 1 for trace in traces)
    local = [line for line in text.split("\n") if "anydoc replay ok" in line]
    require(replayed(text, "anydoc", count) and local == [f"anydoc replay ok: {count} traces, {steps} steps"],
            f"{name}: not one success for {count} traces and {steps} steps")


def replay_caught(run, name, binary, trace, step, action, kind, fields=(), env=None):
    """Exit 1 and the one intended Raven report."""
    text = run(name, [binary, trace], env=env, expect=(1,))
    require(diverged(text, binary, trace, step, action, kind, fields),
            f"{name}: not the {kind} at step {step} action {action}")


def input_controls(run, binary, source, directory, env=None):
    """Each single impossible input is rejected at its row; the original replays."""
    for label, row, action, field, value in INPUT_CONTROLS:
        doc = json.loads(source.read_text())
        inp = doc["states"][row]["inp"]
        old = inp[field]
        if isinstance(old, dict):
            value = {"#bigint": str(value)}
        require(inp["kind"] == action and old != value, f"{label}: row {row} of {source.name} is not as expected")
        inp[field] = value
        changed = directory / f"{label}.itf.json"
        changed.write_text(json.dumps(doc))
        replay_caught(run, "replay-input-" + label, binary, changed, row, action, "ACTION_REJECTED", env=env)
    replay_clean(run, "replay-input-original", binary, [source], env)


def changed_expectation(run, binary, source, directory, env=None):
    """Only the final completed count of continue_run changes, from 3 to 4."""
    doc = json.loads(source.read_text())
    states = doc["states"]
    last = states[-1]["st"]["completed"]
    require(len(states) == 7 and int_of(last) == 3, "continue_run no longer ends at completed 3 after six steps")
    states[-1]["st"]["completed"] = {"#bigint": "4"} if isinstance(last, dict) else 4
    changed = directory / "changed.itf.json"
    changed.write_text(json.dumps(doc))
    replay_caught(run, "replay-changed-expectation", binary, changed, 6, "Commit_Ok", "STATE_MISMATCH",
                  (("st.completed", 4, 3),), env)


class Scripted:
    """A runner that starts nothing. `answer(argv)` gives (exit status, output);
    a status outside `expect` is refused as `run` of main refuses it."""

    def __init__(self, answer):
        self.answer = answer

    def __call__(self, name, argv, env=None, expect=(0,)):
        code, text = self.answer([str(a) for a in argv])
        if code not in expect:
            raise RuntimeError(f"{name}: exit {code}")
        return text


def refused(action, what):
    try:
        action()
    except (RuntimeError, ValueError):
        return
    require(False, f"control of the controls: {what} was accepted")


def check_unit_judgments():
    for count in (seeded.test_count(PKG), seeded.test_count(LOCAL)):
        line = f"Finished {count} tests in 1ms. All tests were successful.\n"
        unit(Scripted(lambda argv: (0, "\x1b[32m" + line + "\x1b[0m")), "unit", [], count)
        for what, code, text in (
                ("silence", 0, ""),
                ("a smaller run", 0, line.replace(f" {count} ", f" {count - 1} ")),
                ("a cut second count", 0, line + "Finished 9 tests"),
                ("a failed verdict", 0, line.replace("All tests were successful.", "1 test failed.")),
                ("an unsuccessful exit", 1, line)):
            refused(lambda: unit(Scripted(lambda argv: (code, text)), "unit", [], count), what)


def check_proof_judgments(directory):
    source = directory / "Scripted.lean"
    source.write_text("theorem charge_some : True := trivial\nexample := charge_some\n")
    good = {"AnydocFalse.lean": "/p/AnydocFalse.lean:4:60: error: Tactic `decide` proved that the proposition\n"
                                "  Anydoc.charge 10 0 11 = some 11\nis false\n",
            "AnydocBroken.lean": "/p/AnydocBroken.lean:2:11: error(lean.unknownIdentifier): "
                                 "Unknown identifier `charge_some`\n"}

    def check(reports, code=1):
        proof_controls(Scripted(lambda argv: (code, reports[Path(argv[-1]).name])), ["prove"], source, directory)

    check(good)
    false, broken = good["AnydocFalse.lean"], good["AnydocBroken.lean"]
    refused(lambda: check(good, -9), "a proof run ended by a signal")
    for what, name, report in (
            ("a missing file", "AnydocFalse.lean", "no such file or directory: AnydocFalse.lean\n"),
            ("another error about charge", "AnydocFalse.lean", false.replace("is false", "about charge")),
            ("the false example elsewhere", "AnydocFalse.lean", false.replace(":4:", ":1:")),
            ("swapped reports", "AnydocFalse.lean", broken),
            ("swapped reports", "AnydocBroken.lean", false),
            ("another unresolved name", "AnydocBroken.lean", broken.replace("`charge_some`", "`charge`"))):
        refused(lambda: check({**good, name: report}), what)
    source.write_text("theorem other : True := trivial\nexample := other\n")
    refused(lambda: check(good), "a proof without the theorem")


def check_consumer_judgments():
    ok = CONSUMER_OK + "\n"
    consumer_clean(Scripted(lambda argv: (0, ok)), "clean", [])
    for what, code, text in (
            ("no marker", 0, ""), ("a quoted marker", 0, "saw " + ok), ("a marker twice", 0, ok + ok),
            ("a failure beside the marker", 0, "FAIL: x\n" + ok), ("an unsuccessful exit", 1, ok)):
        refused(lambda: consumer_clean(Scripted(lambda argv: (code, text)), "clean", []), what)
    for record in (GROUP_OK_RECORD, EARLY_LEAF_RECORD, GOLDEN_RECORD):
        total = "anydoc consumer: 2 failures\n"
        good = f"{record}\nFAIL: a secondary failure\n{total}"
        consumer_caught(Scripted(lambda argv: (1, good)), "caught", [], record)
        name = record.split(":")[1]
        for what, code, text in (
                ("an unrelated failure with the same name", 1, f"FAIL:{name}: read error\nanydoc consumer: 1 failures\n"),
                ("a signal", -11, good), ("a missing total", 1, f"{record}\n"),
                ("a wrong total", 1, f"{record}\n{total}"), ("mixed success", 1, ok + good),
                ("a zero exit", 0, good)):
            refused(lambda: consumer_caught(Scripted(lambda argv: (code, text)), "caught", [], record), what)


def check_witness_judgments(directory):
    traces = directory / "witnesses"
    traces.mkdir()
    model = directory / "scripted.qnt"
    model.write_text("".join(f"  run {name} =\n" for name in reversed(WITNESSES)))
    for name in WITNESSES:
        (traces / f"{name}.itf.json").write_text("{}")
    require(len(witness_traces(model, traces)) == 15, "the fifteen traces were refused")
    taken = traces / "terminal_absorbs_run.itf.json"
    other = traces / "single_run_copy.itf.json"
    taken.rename(other)
    refused(lambda: witness_traces(model, traces), "another name among fifteen traces")
    other.unlink()
    refused(lambda: witness_traces(model, traces), "a missing trace")
    taken.write_text("{}")
    other.write_text("{}")
    refused(lambda: witness_traces(model, traces), "an extra trace")
    other.unlink()
    model.write_text(model.read_text() + "  run extra_run =\n")
    refused(lambda: witness_traces(model, traces), "an undeclared witness in the list")


def check_replay_judgments(directory):
    traces = []
    for name, rows in (("short", 3), ("long", 5)):
        traces.append(directory / f"{name}.itf.json")
        traces[-1].write_text(json.dumps({"states": [{}] * rows}))
    raven = "Replayed 2 traces (anydoc) leaks=0 bad_frees=0\n"
    local = "anydoc replay ok: 2 traces, 6 steps\n"
    replay_clean(Scripted(lambda argv: (0, raven + local)), "clean", "/b", traces)
    for what, code, text in (
            ("no Raven record", 0, local), ("no local record", 0, raven),
            ("another trace count", 0, raven.replace(" 2 ", " 1 ") + local),
            ("another step count", 0, raven + local.replace("6 steps", "28 steps")),
            ("a duplicate", 0, raven + local + local), ("an unsuccessful exit", 1, raven + local)):
        refused(lambda: replay_clean(Scripted(lambda argv: (code, text)), "clean", "/b", traces), what)

    path = "/with space/stop_run.itf.json"
    fields = (("st.phase", "Stopped", "Idle"),)
    report = scripted_report("/b", path, 2, "Commit_Failed", "STATE_MISMATCH", fields)

    def caught(code, text):
        replay_caught(Scripted(lambda argv: (code, text)), "caught", "/b", path, 2, "Commit_Failed",
                      "STATE_MISMATCH", fields)

    caught(1, report)
    header = report.split("\n", 1)[0]
    for what, code, text in (
            ("another path", 1, report.replace(path, "/with space/other.itf.json")),
            ("swapped values", 1, report.replace("Stopped actual Idle", "Idle actual Stopped")),
            ("a quoted field", 1, report.replace("  field ", "  detail: field ")),
            ("another row", 1, report.replace("step 2 ", "step 1 ")),
            ("another kind", 1, report.replace("STATE_MISMATCH", "DECODE")),
            ("a quoted header", 1, "saw " + report),
            ("a second report", 1, report + header + "\n"),
            ("values of another report", 1, report.replace("  field st.phase: expected Stopped actual Idle\n", "")
             + "  field st.phase: expected Stopped actual Idle\n"),
            ("a memory report", 1, report + "memory error: 1 leaked allocations, 0 bad frees\n"),
            ("a memory exit", 3, report), ("a signal", -11, report), ("a success", 0, report)):
        refused(lambda: caught(code, text), what)


def check_judgments(directory):
    """Before any build: every judgment accepts its own intended result and
    refuses each single change."""
    check_unit_judgments()
    check_proof_judgments(directory)
    check_consumer_judgments()
    check_witness_judgments(directory)
    check_replay_judgments(directory)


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

    def run(name, argv, env=None, expect_fail=False, cwd=None, timeout=1800, expect=None):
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
            raise RuntimeError(f"{name} timed out (a timeout is never a passing negative control), log {log}")
        if expect is None:
            ok = (code != 0) if expect_fail else (code == 0)
        else:
            ok, expect_fail = code in expect, 0 not in expect
        summary["steps"].append({"name": name, "exit": code, "expected_failure": expect_fail,
                                 "log": str(log.relative_to(ROOT))})
        print(name, "exit", code, "(expected failure)" if expect_fail else "", flush=True)
        if not ok:
            raise RuntimeError(f"{name} failed (exit {code}), log {log}")
        return text

    def fresh_dir(label):
        d = work / label
        d.mkdir(mode=0o700)
        os.chmod(d, 0o700)
        return d

    check_judgments(fresh_dir("judgments"))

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
    proof_controls(run, [ROOT / ".raven/raven", "lean", "prove"], lean, fresh_dir("lean-false"))

    # ---- unit tests of the pure package, both modes, bad memory fatal ------------------------
    for mode in check_modes.select(("none", "speed")):
        unit(run, "pure-" + mode, ["odin", "test", PKG, "-vet", f"-o:{mode}",
                                   "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
                                   f"-out:{work}/pure-{mode}"], seeded.test_count(PKG))
    require(len(UNIT_CONTROLS) == 4, "four pure mutants")
    seeded.check_controls(work, PKG, "ANYDOC_MUTANT", "anydoc", UNIT_CONTROLS, UNIT_AUTHENTIC, UNIT_NEAR)
    seeded.controls(seeded.launcher(evidence, ROOT, summary["steps"]), work, PKG, "ANYDOC_MUTANT", "anydoc", UNIT_CONTROLS)

    # ---- in-package seams of the local adapter: page writer, bounded allocator, reader codes --------
    # (@(test) procedures in _test.odin files; the production closure above forbids them.)
    for mode in check_modes.select(("none", "speed")):
        unit(run, "local-" + mode, ["odin", "test", LOCAL, "-vet", "-vet-packages:anydoc,anydoc_local,local",
                                    f"-o:{mode}", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                                    "-define:ODIN_TEST_THREADS=1", f"-out:{work}/local-{mode}"],
             seeded.test_count(LOCAL))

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
        consumer_clean(run, "consumer-run-" + label, [binary, private, public, TESTS])
    # The same real files with the seeded permission defect must be caught by the consumer.
    mutant_bin = work / "consumer-mutant"
    run("consumer-build-group_ok", ["odin", "build", TESTS / "consumer", "-vet", "-vet-packages:main,anydoc,local",
                                    check_modes.tool(), "-define:ANYDOC_MUTANT=group_ok", f"-out:{mutant_bin}"])
    private, public = prepare(work, "mutant", fixtures)
    consumer_caught(run, "consumer-run-group_ok", [mutant_bin, private, public, TESTS], GROUP_OK_RECORD)

    # A stat of the first name before the batch is admitted changes neither the
    # rejection nor the empty batch; only the observer of a hook build sees it.
    early_bin = work / "consumer-early-leaf"
    run("consumer-build-early_leaf", ["odin", "build", TESTS / "consumer", "-vet", "-vet-packages:main,anydoc,local",
                                      check_modes.tool(), "-define:ANYDOC_HOOKS=true", "-define:ANYDOC_MUTANT=early_leaf",
                                      f"-out:{early_bin}"])
    private, public = prepare(work, "early-leaf", fixtures)
    consumer_caught(run, "consumer-run-early_leaf", [early_bin, private, public, TESTS], EARLY_LEAF_RECORD)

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
    consumer_caught(run, "consumer-run-golden-mutation",
                    [work / f"consumer-{check_modes.last()}", private, public, shadow], GOLDEN_RECORD)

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
    traces = witness_traces(model, evidence)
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
    env = {"RAVEN_RUN_DIR": str(work)}
    run("replay-build-clean", ["odin", "build", PKG / "replay", "-vet", check_modes.tool(), f"-out:{clean}"])
    replay_clean(run, "replay-clean", clean, traces, env)
    input_controls(run, clean, evidence / "stop_run.itf.json", work, env)
    for mutant, (witness, step, action, wanted, got) in PHASE_CONTROLS.items():
        binary = work / ("replay-" + mutant)
        run("replay-build-" + mutant, ["odin", "build", PKG / "replay", "-vet", check_modes.tool(),
                                         f"-define:ANYDOC_MUTANT={mutant}", f"-out:{binary}"])
        trace = evidence / f"{witness}.itf.json"
        replay_caught(run, "control-" + mutant, binary, trace, step, action, "STATE_MISMATCH",
                      (("st.phase", wanted, got),), env)
        replay_clean(run, "replay-control-" + mutant + "-clean", clean, [trace], env)
    # A changed expectation in a real trace is rejected by the clean build.
    changed_expectation(run, clean, evidence / "continue_run.itf.json", work, env)
    replay_clean(run, "replay-clean-final", clean, traces, env)

    # ---- pristine rerun of the proof and the unit tests after every control -----------------------------
    run("lean-final", [ROOT / ".raven/raven", "lean", "prove", lean])
    unit(run, "pure-final", ["odin", "test", PKG, "-vet", check_modes.tool(),
                             "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
                             f"-out:{work}/pure-final"], seeded.test_count(PKG))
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
