"""Gate for the topic and Needs You screens of `noko tui` (verify:tui-topics).

Package boundaries, public consumer tests, Quint check, witnesses and seeded
traces replayed through the production decisions, targeted mutants and the real
CLI on headless PTYs with fixture agents. Run through `.raven/raven builds run`
so RAVEN_RUN_DIR is private scratch. Independent parts run at most two at
once. Complete logs and traces stay under .raven. No network or user data.
"""
from concurrent.futures import ThreadPoolExecutor
import importlib.util
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import threading
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
sys.path.append(str(ROOT / "tests"))
import native_tests  # noqa: E402

HERE = ROOT / "tests/tui_topics"
PKG = ROOT / "odin/tuicontrol"
DEPS = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
MODEL = PKG / "desk.qnt"
CONSUMER_TESTS = tuple("consumer." + n for n in (
    "late_escape_tail_is_no_key", "late_paste_stays_a_paste", "every_split_is_equal", "draft_keys",
    "expiry_boundaries", "subject_limits", "desk_confirms_only_the_shown_subject", "desk_sends_once",
    "desk_restores_the_terminal", "timeline_reads", "proposals_listed", "proposals_absent_and_unsafe"))
WITNESSES = 7
SEEDS = range(8)
PTY_CASES = 11
DESK_TESTS = ("tui.desk_refresh_fences_live_answers", "tui.an_answer_is_sent_only_when_its_child_ends_well")
OWNER_TESTS = ("main.desk_questions_leave_the_owner_to_a_local_answer",)
OWNER_FIXTURE_GUARD = "desk owner fixture must match private HOME"
OWNER_FIXTURE_COMPLETE = "desk owner fixture assertions completed"
LIMIT = 900  # seconds for one build or tool
TEST_LIMIT = 120  # seconds for one built test binary, which takes well below one
PRINT = threading.Lock()

# name, file below odin/, production text, replacement, witness, differing
# field, first differing trace step (init is zero) and its action
MODEL_MUTANTS = [
    ("confirm-unseen", "tuicontrol/desk.odin", "if d.phase != .Ready {return}", "if d.phase == .Idle {return}",
     "confirmBeforeDrawn_run", "fired", 2, "confirm"),
    ("answer-twice", "tuicontrol/desk.odin", "child.subject == subject {d.notice = .In_Progress}",
     "child.subject == subject {}", "sameAnswerTwice_run", "phase", 4, "arm"),
]
# name, file below odin/, production text, replacement, the test that rejects it
TEST_MUTANTS = [
    ("not-alone", "tuicontrol/desk.odin", "case !alone: d.notice = .Repeat_Key",
     "case false: d.notice = .Repeat_Key", "desk_sends_once"),
    ("escape-tail", "terminalinput/desk.odin", "if b == '[' || b == 'O' {d.marker_used = 1}",
     "if b == 'O' {d.marker_used = 1}", "late_escape_tail_is_no_key"),
    ("expired-listed", "workboard/store/proposal_list_darwin.odin", "created_at>?1", "created_at>=?1",
     "proposals_listed"),
]


def require(ok, detail):
    if not ok:
        raise ValueError(f"tui topics: {detail}")


def load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def main():
    faults = fault_controls.wanted("verify:tui-topics", [
        (name, ROOT / "odin" / file, old) for name, file, old, *_ in [*MODEL_MUTANTS, *TEST_MUTANTS]
    ])
    os.chdir(ROOT)
    scratch = os.environ.get("RAVEN_RUN_DIR")
    require(scratch, "run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    require(sys.platform == "darwin", "the PTY checks need Darwin")
    for tool in ("odin", "quint"):
        require(shutil.which(tool), f"missing pinned tool {tool}")
    evidence = Path(tempfile.mkdtemp(prefix="tui-topics.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="tui-topics-bin.", dir=scratch))
    print("evidence", evidence.relative_to(ROOT), "initial load", os.getloadavg(), flush=True)

    def execute(name, argv, cwd, limit=LIMIT, env=None):
        log = evidence / (name + ".log")
        started = time.monotonic()
        with log.open("x") as output:
            code = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                  timeout=limit, cwd=cwd, env=env).returncode
        text = log.read_text(errors="replace")
        with PRINT:
            print(name, "exit", code, f"in {time.monotonic() - started:.2f}s", log.relative_to(ROOT), flush=True)
        return code, text

    def run(name, argv, expect_fail=False, cwd=ROOT):
        code, text = execute(name, argv, cwd)
        require((code != 0) == expect_fail, f"{name} exit {code}\n{text[-4000:]}")
        return text

    def judged(name, verdict, subject, code, text):
        try:
            verdict(subject, code, text)
        except native_tests.Rejected as error:
            require(False, f"{name}: {error}")

    def deps(name, entry, require_dirs=(), forbid=()):
        argv = [sys.executable, "-B", DEPS, entry]
        for directory in require_dirs:
            argv += ["--require", directory]
        for directory in forbid:
            argv += ["--forbid", directory]
        run("deps-" + name, argv)

    deps("decisions", PKG, forbid=["odin/tui", "odin/runhome", "odin/runhost", "odin/delegate", "odin/workboard",
                                   "odin/cmd", "vendor"])
    deps("tui", "odin/tui", require_dirs=["odin/tuicontrol", "odin/terminalinput"],
         forbid=["odin/cmd", "odin/delegate", "odin/workboard/store", "odin/topics", "tests"])
    deps("main", "odin/cmd/noko", require_dirs=["odin/tui", "odin/delegate/store", "odin/workboard/store"])

    def copy_tree(name, test_dir, file, old, new):
        tree = work / ("mutant-" + name)
        tree.mkdir()
        shutil.copytree(ROOT / "odin", tree / "odin", ignore=shutil.ignore_patterns(".raven", "*.bin"), symlinks=True)
        (tree / "vendor").symlink_to(ROOT / "vendor")
        # Test builds load the fixtures of imported packages.
        (tree / "examples").symlink_to(ROOT / "examples")
        shutil.copytree(HERE / test_dir, tree / "tests/tui_topics" / test_dir)
        source = tree / "odin" / file
        production = source.read_text()
        require(production.count(old) == 1, f"mutant {name} must match one place")
        source.write_text(production.replace(old, new))
        return tree

    @fault_controls.rehearsal
    def check_consumer_verdicts():
        native_tests.clean_controls(CONSUMER_TESTS)
        for *_, test in TEST_MUTANTS:
            native_tests.failed_controls("consumer." + test)

    def consumer():
        for mode in check_modes.select(("-o:none", "-o:speed")):
            label = mode.replace(":", "-")
            code, text = execute("consumer" + label, [
                "odin", "test", HERE / "consumer", "-vet", mode, "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                "-define:ODIN_TEST_THREADS=1", native_tests.STATE_LOG, f"-out:{work}/consumer{label}"], ROOT)
            judged("consumer" + label, native_tests.clean, CONSUMER_TESTS, code, text)
        for name, file, old, new, test in TEST_MUTANTS if faults else ():
            tree = copy_tree(name, "consumer", file, old, new)
            binary = work / ("test-" + name)
            run("mutant-build-" + name, [
                "odin", "build", tree / "tests/tui_topics/consumer", "-build-mode:test", check_modes.tool(),
                "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1", native_tests.STATE_LOG,
                f"-out:{binary}"], cwd=tree)
            code, text = execute("mutant-" + name, [binary, f"-tests:consumer.{test}"], ROOT, TEST_LIMIT)
            judged("mutant " + name, native_tests.failed_only, "consumer." + test, code, text)

    def model():
        run("quint-check", [ROOT / ".raven/raven", "quint", "check", MODEL])
        keep = evidence / "traces"
        keep.mkdir()
        run("quint-witnesses", ["quint", "test", MODEL, "--backend", "rust", "--match=_run$", "--seed=12345",
                                "--out-itf", keep / "{test}.itf.json"])
        witnesses = sorted(keep.glob("*_run*.itf.json"))
        require(len(witnesses) == WITNESSES, f"expected {WITNESSES} witness traces, found {len(witnesses)}")
        run("quint-safe", ["quint", "run", MODEL, "--backend", "rust", "--invariant=safe", "--max-samples=1000",
                           "--max-steps=20", "--seed=12345", "--verbosity=1"])
        # One process writes every seeded trace: {seq} counts from zero.
        run("quint-seeds", ["quint", "run", MODEL, "--backend", "rust", "--invariant=safe",
                            f"--max-samples={len(SEEDS)}", f"--n-traces={len(SEEDS)}", "--max-steps=20", "--seed=1",
                            "--verbosity=1", "--out-itf", keep / "seed-{seq}.itf.json"])
        seeded = sorted(keep.glob("seed-*.itf.json"))
        require(len(seeded) == len(SEEDS), "a seeded trace is missing")
        runs = [json.loads(p.read_text())["states"] for p in seeded]
        require(all(len(states) == 21 for states in runs), "a seeded trace is short")
        states = {json.dumps(states, sort_keys=True) for states in runs}
        require(len(states) == len(SEEDS), "two seeded traces are equal")
        clean = work / "replay-clean"
        run("replay-build", ["odin", "build", HERE / "replay", "-vet", "-vet-packages:main,tuicontrol",
                             check_modes.tool(), f"-out:{clean}"])
        text = run("replay-clean", [clean, *witnesses, *seeded])
        require(f"Replayed {len(witnesses) + len(seeded)} traces" in text, "replay count changed")
        for name, file, old, new, witness, field, step, action in MODEL_MUTANTS if faults else ():
            tree = copy_tree(name, "replay", file, old, new)
            binary = work / ("replay-" + name)
            run("mutant-build-" + name, ["odin", "build", tree / "tests/tui_topics/replay", check_modes.tool(),
                                         f"-out:{binary}"], cwd=tree)
            trace = [p for p in witnesses if p.name.startswith(witness)]
            require(len(trace) == 1, f"witness {witness} is missing")
            text = run("mutant-" + name, [binary, *trace], expect_fail=True)
            require(f"step {step} action {action} kind STATE_MISMATCH" in text and f"field {field}:" in text,
                    f"mutant {name} must first differ at step {step} in {field}\n{text}")

    def cli():
        # The CLI refuses stores below folders that others can write.
        private = load("run_defaults_check", ROOT / "tests/run_defaults/check.py").private_scratch(work)
        vet = "-vet-packages:main,tui,tuicontrol,terminalinput"
        native_flags = ["-build-mode:test", check_modes.tool(), "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                        "-define:ODIN_TEST_THREADS=1", native_tests.STATE_LOG]
        for tests in (DESK_TESTS, OWNER_TESTS):
            native_tests.clean_controls(tests)
        desk_test = work / "desk-test"
        owner_test = work / "owner-test"
        run("desk-test-build", ["odin", "build", "odin/tui", "-vet", "-vet-packages:tui",
                                *native_flags, f"-out:{desk_test}"])
        run("owner-test-build", ["odin", "build", "odin/cmd/noko", "-vet", vet,
                                 *native_flags, "-define:NOKO_TUI_OWNER_TEST=true", f"-out:{owner_test}"])
        home = private / "desk-home"
        home.mkdir(mode=0o700)
        env = {"HOME": str(home), "TMPDIR": str(private), "PATH": "/usr/bin:/bin"}
        native_tests.failed_controls(OWNER_TESTS[0])
        wrong_home = private / "wrong-owner-home"
        wrong_home.mkdir(mode=0o700)
        for name, fixture_env in (
            ("owner-fixture-missing", env),
            ("owner-fixture-mismatch", dict(env, NOKO_TUI_OWNER_FIXTURE=str(wrong_home))),
        ):
            code, text = execute(name, [owner_test, f"-tests:{OWNER_TESTS[0]}"], ROOT, TEST_LIMIT, env=fixture_env)
            judged(name, native_tests.failed_only, OWNER_TESTS[0], code, text)
            require(OWNER_FIXTURE_GUARD in text and OWNER_FIXTURE_COMPLETE not in text.splitlines(),
                    f"{name}: expected the fixture guard refusal before completion")

        code, text = execute("desk-test", [desk_test, "-tests:" + ",".join(DESK_TESTS)], ROOT, TEST_LIMIT, env=env)
        judged("desk-test", native_tests.clean, DESK_TESTS, code, text)
        for mode in check_modes.select(("-debug", "-o:speed")):
            label = mode.replace(":", "-")
            binary = work / ("noko" + label)
            run("cli-build" + label, ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--",
                                      "odin", "build", "odin/cmd/noko", "-vet", vet, mode, f"-out:{binary}"])
            seed = work / ("seed" + label)
            run("seed-build" + label, ["odin", "build", HERE / "seed", "-vet", "-vet-packages:main", mode,
                                       f"-out:{seed}"])
            if mode == "-debug":
                owner_directory = private / "owner"
                owner_directory.mkdir(mode=0o700)
                code, text = execute("cli-owner", [sys.executable, "-B", HERE / "pty_check.py", binary,
                                                   owner_directory, seed, "--owner-check", owner_test], ROOT)
                judged("cli-owner", native_tests.clean, OWNER_TESTS, code, text)
                require(text.splitlines().count(OWNER_FIXTURE_COMPLETE) == 1,
                        "cli-owner: expected exactly one fixture completion line")
            directory = private / ("pty" + label)
            directory.mkdir(mode=0o700)
            text = run("cli-pty" + label, [sys.executable, "-B", HERE / "pty_check.py", binary, directory, seed])
            require(f"tui topics PTY cases passed: {PTY_CASES}\n" in text, "PTY case count changed")

    check_consumer_verdicts()
    with ThreadPoolExecutor(max_workers=2) as pool:
        parts = [pool.submit(part) for part in (consumer, model, cli)]
        for part in parts:
            part.result()
    if faults:
        print(f"tui topics: {len(CONSUMER_TESTS)} consumer tests per mode, {WITNESSES} witnesses, {len(SEEDS)} seeded "
              f"traces, {len(MODEL_MUTANTS) + len(TEST_MUTANTS)} mutants rejected, {PTY_CASES} PTY cases per mode")
    else:
        print(f"tui topics: {len(CONSUMER_TESTS)} consumer tests per mode, {WITNESSES} witnesses, {len(SEEDS)} seeded "
              f"traces, {PTY_CASES} PTY cases per mode")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, subprocess.TimeoutExpired) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
