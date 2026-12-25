#!/usr/bin/env python3
"""Gate for workflow drafts from a description, run by `verify:workflow-draft`
(docs/migration/noko-workflow-draft.md).

Stages: package boundaries, the counted public suite and the listed webhost and
webcli tests with fatal bad memory, the Quint model with its witnesses,
invariant and control, production replay of the witnesses, six source mutation
controls, and the real noko serve with a fixture agent over loopback.
Independent stages run with at most three workers. Every child is a foreground
command with a complete log. TMPDIR must be private to the run.
"""
from concurrent.futures import ThreadPoolExecutor
import itertools
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "scripts"))
sys.path.append(str(ROOT / "tests/launch_profiles"))
import check_modes  # noqa: E402
from sources import scratch_tree  # noqa: E402

TESTS = "tests/workflow_draft"
SUITE = f"{TESTS}/suite"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
MODEL = "odin/webeditor/drafts.qnt"
SEED = "12345"
TIMEOUT = 1800
WORKERS = 3
SUITE_COUNT = 10
RUNS = ["ready", "repair", "stale", "late", "failed", "full", "rejectedSave", "savedReuse"]
MODEL_CONTROL = ('val accepted = s.state == "running"', 'val accepted = s.state != "none"')
# package -> the tests of this slice that the older gates also list by name
LISTED = {
    "odin/webhost": ["editor_publication_failures_keep_source_and_recover"],
    "odin/webcli": ["editor_options_need_an_explicit_root_and_profile"],
}
# name -> (file, production text, mutated text, witness that must diverge)
REPLAY_MUTANTS = {
    "late_answer": ("odin/webeditor/drafts.odin", "if d.state != .Running {return false}",
                    "if d.state == .None {return false}", "late"),
    "stale_revision": ("odin/webeditor/drafts.odin", "if string(d.revision[:]) != expected {return .Conflict}",
                       "if len(expected) == 0 {return .Conflict}", "stale"),
    "extra_turn": ("odin/webeditor/drafts.odin", "!fits(live, 1, u64(s.turns))",
                   "!fits(live, 1, u64(s.turns) + 1)", "late"),
    "rejected_saved": ("odin/webeditor/drafts.odin", "if d.state != .Ready {return .Unsupported}",
                       "if d.state == .None {return .Unsupported}", "rejectedSave"),
}
# name -> (file, production text, mutated text); the listed webhost test must fail
TEST_MUTANTS = {
    "source_replaced": ("odin/webhost/drafts_darwin.odin", '&name, source, ""), DRAFT_RENAME_EXCL) == 0',
                        '&name, source, ""), 0) == 0'),
    "launch_before_check": ("odin/webhost/drafts_darwin.odin", "state != .Missing {return state}",
                            "state == .Corrupt {return state}"),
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


def main():
    os.chdir(ROOT)
    work = Path(tempfile.mkdtemp(prefix="workflow-draft.")).resolve(strict=True)
    (ROOT / ".raven").mkdir(exist_ok=True)
    logs = Path(tempfile.mkdtemp(prefix="workflow-draft-logs.", dir=ROOT / ".raven"))
    print("logs", logs, flush=True)
    counter = itertools.count(1)
    modes = check_modes.select(("none", "speed"))

    def run(label, command, fails=False):
        log = logs / f"{next(counter):02d}-{label}.log"
        with log.open("x") as output:
            result = subprocess.run([str(c) for c in command], stdout=output, stderr=subprocess.STDOUT,
                                    stdin=subprocess.DEVNULL, timeout=TIMEOUT, cwd=ROOT)
        text = log.read_text(errors="replace")
        good = (result.returncode != 0) if fails else (result.returncode == 0)
        print(f"{'ok  ' if good else 'FAIL'} {label}: exit {result.returncode} log {log}", flush=True)
        if not good:
            print(text[-6000:], flush=True)
            raise Failed(label)
        return text

    def folder(name):
        path = work / name
        path.mkdir(mode=0o700)
        return path

    def boundaries():
        for entry, require, forbid in BOUNDARIES:
            command = ["python", "-B", DEPS, entry]
            for path in require:
                command += ["--require", path]
            for path in forbid:
                command += ["--forbid", path]
            run("deps-" + entry.replace("/", "-"), command)

    def build_tests(label, source, flags, names=()):
        binary = work / f"tests-{label}"
        command = ["odin", "build", source, "-build-mode:test", "-vet", *flags, "-define:ODIN_TEST_THREADS=1",
                   "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", f"-out:{binary}"]
        if names:
            command.append("-define:ODIN_TEST_NAMES=" + ",".join(names))
        run(f"build-{label}", command)
        return binary

    def finished(text, count, label):
        if not re.search(rf"Finished {count} tests?\b", text):
            raise Failed(f"{label} did not finish {count} tests")

    def suite(mode):
        declared = re.findall(r"^@\(test\)\n(\w+) ::", (ROOT / SUITE / "suite_test.odin").read_text(), re.M)
        if len(declared) != SUITE_COUNT:
            raise Failed(f"the suite declares {len(declared)} tests, expected {SUITE_COUNT}")
        binary = build_tests(f"suite-{mode}", SUITE, [f"-o:{mode}"])
        finished(run(f"suite-{mode}", [binary]), SUITE_COUNT, f"the {mode} suite")

    def listed(path, mode):
        package = path.rsplit("/", 1)[1]
        names = [f"{package}.{name}" for name in LISTED[path]]
        binary = build_tests(f"{package}-{mode}", path, [f"-o:{mode}"], names)
        finished(run(f"{package}-{mode}", [binary]), len(names), f"{package} {mode}")

    def tree_of(name, rel, old, new):
        return scratch_tree(work / f"tree-{name}", [(rel, old, new)], extra=(TESTS,))

    def test_mutant(name):
        rel, old, new = TEST_MUTANTS[name]
        test = LISTED["odin/webhost"][0]
        tree = tree_of(name, rel, old, new)
        # A build failure is fatal here, never a rejection of the mutant.
        binary = build_tests(name, tree / "odin/webhost", check_modes.plain(), [f"webhost.{test}"])
        text = run(f"mutant-{name}", [binary], fails=True)
        if not re.search(r"Finished 1 test\b", text) or test not in text:
            raise Failed(f"mutant {name} did not fail in {test}")

    def model():
        traces = folder("traces")
        run("quint-check", [".raven/raven", "quint", "check", MODEL])
        run("quint-runs", ["quint", "test", MODEL, "--main=workflow_drafts", "--match=_run$", "--backend", "rust",
                           f"--seed={SEED}", "--out-itf", f"{traces}/{{test}}.itf.json"])
        explore = ["--main=workflow_drafts", "--invariant=safe", "--max-samples=20000", "--max-steps=30",
                   f"--seed={SEED}", "--backend", "rust", "--verbosity=1"]
        run("quint-invariant", ["quint", "run", MODEL, *explore])
        text = (ROOT / MODEL).read_text()
        old, new = MODEL_CONTROL
        if text.count(old) != 1:
            raise Failed("the model control no longer names one decision")
        control = folder("model-control") / "drafts.qnt"
        control.write_text(text.replace(old, new))
        if "violation" not in run("quint-control", ["quint", "run", control, *explore], fails=True).lower():
            raise Failed("the model control failed without a violation")
        witnesses = [traces / f"{name}_run.itf.json" for name in RUNS]
        if sorted(traces.glob("*.itf.json")) != sorted(witnesses):
            raise Failed("witness traces differ from the required set")
        replay = work / "replay"
        run("replay-build", ["odin", "build", f"{TESTS}/replay", *check_modes.plain(), "-vet", f"-out:{replay}"])
        if f"replayed {len(RUNS)} traces" not in run("replay", [replay, *witnesses]):
            raise Failed("replay did not cover every witness")
        for name, (rel, old, new, witness) in REPLAY_MUTANTS.items():
            tree = tree_of(name, rel, old, new)
            mutated = work / f"replay-{name}"
            run(f"mutant-build-{name}",
                ["odin", "build", tree / TESTS / "replay", *check_modes.plain(), f"-out:{mutated}"])
            if "MISMATCH" not in run(f"mutant-{name}", [mutated, traces / f"{witness}_run.itf.json"], fails=True):
                raise Failed(f"mutant {name} failed without a divergence")

    def journey():
        binaries = []
        for mode in modes:
            binary = work / f"noko-{mode}"
            run(f"noko-build-{mode}", [
                "odin", "build", "odin/cmd/noko", "-vet", "-vet-packages:main,webcli,webhost,localweb,webeditor",
                f"-o:{mode}", f"-out:{binary}"])
            binaries.append(binary)
        run("journey", ["python", "-B", f"{TESTS}/journey.py", folder("journey"), *binaries])

    jobs = [boundaries, model, journey,
            *[lambda mode=mode: suite(mode) for mode in modes],
            *[lambda path=path, mode=mode: listed(path, mode) for path in LISTED for mode in modes],
            *[lambda name=name: test_mutant(name) for name in TEST_MUTANTS]]
    failures = []
    with ThreadPoolExecutor(max_workers=WORKERS) as pool:
        for future in [pool.submit(job) for job in jobs]:
            try:
                future.result()
            except (Failed, SystemExit, OSError, subprocess.TimeoutExpired) as error:
                failures.append(str(error))
    if failures:
        sys.exit("workflow-draft gate failed: " + "; ".join(failures))
    print(f"workflow-draft gate ok, {check_modes.describe(modes)}; logs {logs}", flush=True)


if __name__ == "__main__":
    main()
