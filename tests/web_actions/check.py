#!/usr/bin/env python3
"""Gate for the loopback instance writes, run by `verify:web-instance-actions`.

Run through `.raven/raven builds run` so RAVEN_RUN_DIR names private scratch.
Stages: package boundaries, private probe, Lean proof, counted native tests in
debug and speed, public consumer, Quint witnesses, seeded traces and invariant,
production replay with corrupted expectations and targeted mutants, and real
loopback acceptance with durable read-back. Every stage is a foreground command
with a complete log.
"""
import copy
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

ROOT = Path(__file__).resolve().parents[2]
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
MODEL = "odin/webactions/model.qnt"
PROOF = "odin/webactions/proofs/Bound.lean"
REPLAY = "tests/web_actions/replay"
MODES = check_modes.select({"debug": "-debug", "speed": "-o:speed"})
SEED = "12345"
TESTS = {
    "webactions": ["routes_match_only_the_six_shapes", "bodies_need_exact_string_members",
                   "transitions_reserve_one_session_and_replay_receipts",
                   "failed_effects_and_exhaustion_change_nothing", "replies_carry_only_public_values"],
    "webcli": ["host_options_take_separate_or_attached_values", "bad_arguments_are_usage_errors",
               "probes_and_help_are_exact", "store_selectors_are_paired",
               "session_allocation_failures_release_everything",
               "editor_options_need_an_explicit_root_and_profile",
               "configuration_grant_needs_one_absolute_root"],
}
RUNS = ["create", "action", "launch", "cancel", "cancelSession", "reload", "cancelFirst", "staleCompletion",
        "uncertain", "exhausted", "failedSwap", "isolation"]
# name -> (production text, mutated text, witness that must diverge)
MUTANTS = {
    "stale_generation": ("if c.generation != t.generation {return answer(t, .Stale)}",
                         "if c.generation > t.generation {return answer(t, .Stale)}", "launch"),
    "foreign_session": ("foreign_session := c.kind == .Cancel_Session && c.session != t.session",
                        "foreign_session := false", "cancelSession"),
    "unbounded_version": ("return change <= max(u64) - generation", "return change <= max(u64)", "exhausted"),
    "partial_publication": ("if !effected && d.effect != .None {", "if !effected && d.effect == .Signal {",
                            "failedSwap"),
    "late_completion": ("if !active(t.phase) || session != t.session {return t, false}",
                        "if !active(t.phase) {return t, false}", "staleCompletion"),
}


def main():
    if not os.environ.get("RAVEN_RUN_DIR"):
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    for tool in ("odin", "quint", "python"):
        if not shutil.which(tool):
            sys.exit(f"missing prerequisite: {tool}")
    if not (ROOT / ".raven/raven").is_file():
        sys.exit("missing prerequisite: .raven/raven")
    os.chdir(ROOT)
    run_dir = Path(os.environ["RAVEN_RUN_DIR"]).resolve(strict=True)
    work = Path(tempfile.mkdtemp(prefix="actions.", dir=run_dir))
    logs = Path(tempfile.mkdtemp(prefix="web-actions-logs.", dir=ROOT / ".raven"))
    print("logs", logs, flush=True)
    counter = [0]

    def run(label, command, fails=False, timeout=1800):
        counter[0] += 1
        log = logs / f"{counter[0]:02d}-{label}.log"
        with log.open("x") as output:
            result = subprocess.run([str(c) for c in command], stdout=output, stderr=subprocess.STDOUT,
                                    stdin=subprocess.DEVNULL, timeout=timeout, cwd=ROOT)
        text = log.read_text(errors="replace")
        good = (result.returncode != 0) if fails else (result.returncode == 0)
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

    deps("webactions", "odin/webactions",
         forbid=["odin/webhost", "odin/webcli", "odin/localweb", "odin/instances", "odin/runstore", "vendor"])
    deps("webhost", "odin/webhost", require=["odin/webactions"],
         forbid=["odin/webcli", "odin/cmd", "odin/flowapi", "odin/runhost", "odin/runstore"])
    deps("webcli", "odin/webcli", require=["odin/webactions", "odin/webhost", "odin/runstore", "odin/runstate"],
         forbid=["odin/cmd", "odin/flowapi", "odin/runhost"])
    deps("consumer", "tests/web_actions/consumer", require=["odin/webactions"], forbid=["odin/webhost", "vendor"])
    deps("replay", REPLAY, require=["odin/webactions"], forbid=["odin/webhost", "vendor"])

    refused = run("private-probe", ["odin", "build", "tests/web_actions/probe_private", *check_modes.plain(), "-vet",
                                    "-max-error-count:20", f"-out:{work}/probe-private"], fails=True)
    for name, package in (("take", "webactions"), ("read_string", "webactions"), ("accept", "webactions"),
                          ("select_write", "webhost"), ("dispatch_write", "webhost"),
                          ("publication_live", "webhost")):
        if f"'{name}' is not exported by '{package}'" not in refused:
            sys.exit(f"private probe failed for another reason: {name}")

    run("lean", [".raven/raven", "lean", "prove", PROOF])
    proof = re.sub(r"--[^\n]*", "", (ROOT / PROOF).read_text())
    for hole in ("sorry", "admit", "axiom", "native_decide", "unsafe", "implemented_by", "extern"):
        if re.search(rf"\b{hole}\b", proof):
            sys.exit(f"proof mentions {hole}")

    for package, names in TESTS.items():
        sources = "".join(p.read_text() for p in (ROOT / "odin" / package).glob("*_test.odin"))
        declared = re.findall(r"^@\(test\)\n(\w+) ::", sources, re.M)
        if sorted(declared) != sorted(names):
            sys.exit(f"test list of {package} differs from its sources")
        qualified = ",".join(f"{package}.{name}" for name in names)
        for mode, option in MODES.items():
            text = run(f"test-{package}-{mode}",
                       ["odin", "test", f"odin/{package}", "-vet", option, "-define:ODIN_TEST_THREADS=1",
                        "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", f"-define:ODIN_TEST_NAMES={qualified}",
                        f"-out:{work}/{package}-{mode}"])
            if not re.search(rf"Finished {len(names)} tests?\b", text):
                sys.exit(f"{package} {mode} did not finish {len(names)} tests")

    for mode, option in MODES.items():
        run(f"consumer-build-{mode}", ["odin", "build", "tests/web_actions/consumer", "-vet", option,
                                       f"-out:{work}/consumer-{mode}"])
        run(f"consumer-{mode}", [f"{work}/consumer-{mode}"])

    traces, seeded = work / "traces", work / "seeded"
    traces.mkdir()
    seeded.mkdir()
    run("quint-check", [".raven/raven", "quint", "check", MODEL])
    run("quint-runs", ["quint", "test", MODEL, "--main=actions", "--match=_run$", "--backend", "rust",
                       f"--seed={SEED}", "--out-itf", f"{traces}/{{test}}.itf.json"])
    run("quint-seeded", ["quint", "run", MODEL, "--main=actions", "--invariant=safe", "--max-samples=2000",
                         "--max-steps=40", f"--seed={SEED}", "--backend", "rust", "--n-traces=20",
                         "--out-itf", f"{seeded}/seeded{{seq}}.itf.json", "--verbosity=1"])
    witnesses = [traces / f"{name}_run.itf.json" for name in RUNS]
    if sorted(traces.glob("*.itf.json")) != sorted(witnesses):
        sys.exit("witness traces differ from the required set")
    samples = sorted(seeded.glob("*.itf.json"))
    if not samples:
        sys.exit("seeded traces are missing")

    replay = work / "replay"
    run("replay-build", ["odin", "build", REPLAY, *check_modes.plain(), "-vet", f"-out:{replay}"])
    run("replay", [replay, *witnesses, *samples])
    vectors = [",".join(row) for row in re.findall(r"^#guard versionFits (\d+) (\d+) == (true|false)$",
                                                  (ROOT / PROOF).read_text(), re.M)]
    if len(vectors) != 5:
        sys.exit("Lean decision vectors are missing")
    run("replay-vectors", [replay, "vectors", *vectors])

    # Each corrupted expectation must be reported as its own mismatch.
    original = json.loads((traces / "launch_run.itf.json").read_text())

    def corrupt(label, expected, change):
        trace = copy.deepcopy(original)
        change(trace["states"][-1])
        path = work / f"corrupt-{label}.itf.json"
        path.write_text(json.dumps(trace))
        if expected not in run(f"corrupt-{label}", [replay, path], fails=True):
            sys.exit(f"corrupted {label} was not reported as {expected}")

    def row(state, name, key="a:x"):
        return next(pair for pair in state[name]["#map"] if pair[0] == key)

    corrupt("target", "MISMATCH target", lambda s: row(s, "targets")[1].update(phase="stopped"))
    corrupt("effects", "MISMATCH effects", lambda s: row(s, "launches").__setitem__(1, {"#bigint": "9"}))
    corrupt("generation", "MISMATCH generation", lambda s: row(s, "targets")[1].update(gen={"#bigint": "9"}))

    for name, (old, new, witness) in MUTANTS.items():
        tree = work / f"mutant-{name}"
        package = tree / "odin/webactions"
        package.mkdir(parents=True)
        (tree / REPLAY).mkdir(parents=True)
        for path in (ROOT / "odin/webactions").glob("*.odin"):
            if not path.name.endswith("_test.odin"):
                shutil.copyfile(path, package / path.name)
        shutil.copyfile(ROOT / REPLAY / "main.odin", tree / REPLAY / "main.odin")
        source = (package / "transition.odin").read_text()
        if source.count(old) != 1:
            sys.exit(f"mutant {name} no longer names one production decision")
        (package / "transition.odin").write_text(source.replace(old, new))
        binary = work / f"replay-{name}"
        run(f"mutant-build-{name}", ["odin", "build", tree / REPLAY, *check_modes.plain(), f"-out:{binary}"])
        if "MISMATCH" not in run(f"mutant-{name}", [binary, traces / f"{witness}_run.itf.json"], fails=True):
            sys.exit(f"mutant {name} failed without a divergence")

    oracle = work / "oracle"
    run("oracle-build", ["odin", "build", "tests/web_actions/oracle", *check_modes.plain(), "-vet", f"-out:{oracle}"])
    binaries = []
    for mode, option in MODES.items():
        (work / mode).mkdir()
        run(f"noko-{mode}", ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", "odin/cmd/noko", "-vet",
                             "-vet-packages:main,webcli,webhost,localweb,webactions", option,
                             f"-out:{work}/{mode}/noko"])
        binaries.append(work / mode / "noko")
    fixtures = work / "http"
    fixtures.mkdir()
    print(run("http", ["python", "-B", "tests/web_actions/http.py", fixtures, oracle, *binaries]), end="")
    print("web-instance-actions gate ok; logs", logs)


if __name__ == "__main__":
    main()
