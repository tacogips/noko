#!/usr/bin/env python3
"""Gate for the loopback instance writes, run by `verify:web-instance-actions`.

Run through `.raven/raven builds run` so RAVEN_RUN_DIR names private scratch.
Stages: package boundaries, private probe, Lean proof, counted native tests,
public consumer, Quint witnesses, seeded traces and invariant, (in debug, and in
speed with ODIN_CHECK_RELEASE=1)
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
MODES = check_modes.select({"debug": ["-debug", "-o:none"], "speed": ["-o:speed"]})
SEED = "12345"
SAMPLES = 20
# The cases tests/web_actions/http.py reports for each binary, in its order.
HTTP_CASES = ["startup", "disabled", "granted", "gates", "lifecycle", "shutdown", "reload", "faults"]
MAX_VERSION = 2 ** 64 - 1
# The #guard rows the proof must hold: only the last addition leaves u64.
VECTORS = [(0, 0, "true"), (0, 1, "true"), (MAX_VERSION - 1, 1, "true"), (MAX_VERSION, 0, "true"),
           (MAX_VERSION, 1, "false")]
TESTS = {
    "webactions": ["routes_match_only_the_six_shapes", "bodies_need_exact_string_members",
                   "transitions_reserve_one_session_and_replay_receipts",
                   "failed_effects_and_exhaustion_change_nothing", "replies_carry_only_public_values"],
    "webcli": ["host_options_take_separate_or_attached_values", "bad_arguments_are_usage_errors",
               "probes_and_help_are_exact", "store_selectors_are_paired",
               "session_allocation_failures_release_everything",
               "editor_options_need_an_explicit_root_and_profile",
               "configuration_grant_needs_one_absolute_root",
               "webcli_catalog_registry_flags_need_the_catalog_and_pair_the_project"],
}
RUNS = ["create", "action", "launch", "cancel", "cancelSession", "reload", "cancelFirst", "staleCompletion",
        "uncertain", "exhausted", "failedSwap", "isolation"]
# name -> (production text, mutated text, witness, the field and state that must diverge first)
MUTANTS = {
    "stale_generation": ("if c.generation != t.generation {return answer(t, .Stale)}",
                         "if c.generation > t.generation {return answer(t, .Stale)}", "launch", "receipt", 5),
    "foreign_session": ("foreign_session := c.kind == .Cancel_Session && c.session != t.session",
                        "foreign_session := false", "cancelSession", "receipt", 4),
    "unbounded_version": ("return change <= max(u64) - generation", "return change <= max(u64)",
                          "exhausted", "receipt", 3),
    "partial_publication": ("if !effected && d.effect != .None {", "if !effected && d.effect == .Signal {",
                            "failedSwap", "receipt", 2),
    "late_completion": ("if !active(t.phase) || session != t.session {return t, false}",
                        "if !active(t.phase) {return t, false}", "staleCompletion", "target", 4),
}
# The last state of launch, where each damaged expectation must first differ.
LAUNCH_LAST = 9


def suite_problems(declared, names):
    """The declared tests and the listed ones, compared name by name."""
    if sorted(declared) == sorted(names):
        return []
    return [f"missing {sorted(set(names) - set(declared))}, unlisted {sorted(set(declared) - set(names))}"]


def finished_problems(text, count):
    """One whole runner summary that says every one of count tests passed."""
    text = re.sub(r"\x1b\[[0-9;?]*[A-Za-z]", "", text)
    verdict = "The test was successful." if count == 1 else "All tests were successful."
    summaries = re.findall(r"^Finished (\d+) tests? in [^\n]*?\. ([^\n]*)$", text, re.M)
    if summaries == [(str(count), verdict)] and "No test found for the name" not in text:
        return []
    return [f"no summary of {count} passed tests: {summaries}"]


def replay_problems(text, traces):
    """traces is (basename, states) in the order they were given to the replay."""
    wanted = "".join(f"replayed {states} states {name}\n" for name, states in traces)
    return [] if text == wanted else [f"replay report differs: {text[-2000:]!r}"]


def count_problems(witnesses, samples):
    found = []
    if witnesses != len(RUNS):
        found.append(f"{witnesses} witness traces, not {len(RUNS)}")
    if samples != SAMPLES:
        found.append(f"{samples} seeded traces, not {SAMPLES}")
    return found


def divergence_problems(text, field, state):
    wanted = f"MISMATCH {field} state {state}\n"
    return [] if text == wanted else [f"not only {wanted!r}: {text[-2000:]!r}"]


def vector_problems(rows):
    wanted = [(str(generation), str(change), fits) for generation, change, fits in VECTORS]
    return [] if sorted(rows) == sorted(wanted) else [f"Lean decision vectors differ: {rows}"]


def vectors_report_problems(text):
    return [] if text == f"vectors {len(VECTORS)}\n" else [f"vector report differs: {text[-2000:]!r}"]


def completion_problems(text, modes):
    """Every case of every binary reports once, in order, and nothing else does."""
    wanted = "".join(f"ok {mode} {case}\n" for mode in modes for case in HTTP_CASES)
    return [] if text == wanted else [f"HTTP journey report differs: {text[-2000:]!r}"]


def require_clean(problems):
    if problems:
        sys.exit("\n".join(problems))


def self_test():
    """Each verdict accepts the honest report and refuses each damaged one."""
    def expect(label, honest, damaged):
        if honest:
            sys.exit(f"control {label}: the honest input was refused: {honest}")
        accepted = [name for name, problems in damaged.items() if not problems]
        if accepted:
            sys.exit(f"control {label}: accepted {accepted}")

    names = ["a", "b", "c"]
    expect("tests", suite_problems(["c", "a", "b"], names),
           {"omission": suite_problems(["a", "b"], names), "substitution": suite_problems(["a", "b", "d"], names)})
    done = "Finished 8 tests in 1.5ms. All tests were successful.\n"
    expect("summary", finished_problems(done, 8),
           {"cut": finished_problems("Finished 8 tests in 1.5ms.", 8), "silence": finished_problems("", 8),
            "seven": finished_problems(done.replace("8", "7"), 8),
            "unknown name": finished_problems('No test found for the name: "x"\n' + done, 8)})
    traces = [("a.itf.json", 3), ("b.itf.json", 4)]
    first, second = "replayed 3 states a.itf.json\n", "replayed 4 states b.itf.json\n"
    expect("replay", replay_problems(first + second, traces),
           {"silence": replay_problems("", traces), "duplicate": replay_problems(first + first + second, traces),
            "missing": replay_problems(first, traces), "order": replay_problems(second + first, traces),
            "name": replay_problems(first + second.replace("b.", "c."), traces),
            "count": replay_problems(first.replace("3", "2") + second, traces)})
    expect("trace counts", count_problems(len(RUNS), SAMPLES),
           {"19 samples": count_problems(len(RUNS), 19), "11 witnesses": count_problems(11, SAMPLES)})
    line = "MISMATCH target state 9\n"
    expect("divergence", divergence_problems(line, "target", 9),
           {name: divergence_problems(text, "target", 9) for name, text in {
               "field": "MISMATCH effects state 9\n", "step": "MISMATCH target state 8\n",
               "extra": line + "more\n", "no newline": line[:-1], "silence": "",
               "crash": "Segmentation fault\n", "decode": "DECODE state x\n"}.items()})
    rows = [(str(generation), str(change), fits) for generation, change, fits in VECTORS]
    expect("vectors", vector_problems(rows),
           {"duplicate": vector_problems(rows[:4] + rows[:1]),
            "inverted": vector_problems(rows[:4] + [(*rows[4][:2], "true")])})
    expect("vector report", vectors_report_problems("vectors 5\n"),
           {"silence": vectors_report_problems(""), "four": vectors_report_problems("vectors 4\n")})
    report = "".join(f"ok debug {case}\n" for case in HTTP_CASES)
    expect("completions", completion_problems(report, ["debug"]),
           {"silence": completion_problems("", ["debug"]),
            "missing": completion_problems(report.replace("ok debug faults\n", ""), ["debug"])})


def main():
    self_test()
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

    def run(label, command, fails=False, timeout=1800, code=0):
        counter[0] += 1
        log = logs / f"{counter[0]:02d}-{label}.log"
        with log.open("x") as output:
            result = subprocess.run([str(c) for c in command], stdout=output, stderr=subprocess.STDOUT,
                                    stdin=subprocess.DEVNULL, timeout=timeout, cwd=ROOT)
        text = log.read_bytes().decode(errors="replace")
        good = (result.returncode != 0) if fails else (result.returncode == code)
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
        require_clean(suite_problems(re.findall(r"^@\(test\)\n(\w+) ::", sources, re.M), names))
        qualified = ",".join(f"{package}.{name}" for name in names)
        for mode, option in MODES.items():
            binary = work / f"{package}-{mode}"
            run(f"test-build-{package}-{mode}",
                ["odin", "build", f"odin/{package}", "-build-mode:test", "-vet", *option,
                 "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", f"-out:{binary}"])
            text = run(f"test-{package}-{mode}", [binary, f"-tests:{qualified}"])
            require_clean(finished_problems(text, len(names)))

    for mode, option in MODES.items():
        run(f"consumer-build-{mode}", ["odin", "build", "tests/web_actions/consumer", "-vet", *option,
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
    require_clean(count_problems(len(witnesses), len(samples)))

    replay = work / "replay"
    run("replay-build", ["odin", "build", REPLAY, *check_modes.plain(), "-vet", f"-out:{replay}"])
    # Each trace is decoded once here; launch is kept for the damaged copies.
    original, counts = None, []
    for path in [*witnesses, *samples]:
        document = json.loads(path.read_text())
        counts.append((path.name, len(document["states"])))
        if path.name == "launch_run.itf.json":
            original = document
    require_clean(replay_problems(run("replay", [replay, *witnesses, *samples]), counts))
    rows = re.findall(r"^#guard versionFits (\d+) (\d+) == (true|false)$", (ROOT / PROOF).read_text(), re.M)
    require_clean(vector_problems(rows))
    require_clean(vectors_report_problems(run("replay-vectors", [replay, "vectors", *(",".join(r) for r in rows)])))

    # Each corrupted expectation must be reported as its own mismatch.
    def corrupt(field, change):
        trace = copy.deepcopy(original)
        change(trace["states"][-1])
        path = work / f"corrupt-{field}.itf.json"
        path.write_text(json.dumps(trace))
        require_clean(divergence_problems(run(f"corrupt-{field}", [replay, path], code=1), field, LAUNCH_LAST))

    def row(state, name, key="a:x"):
        return next(pair for pair in state[name]["#map"] if pair[0] == key)

    corrupt("target", lambda s: row(s, "targets")[1].update(phase="stopped"))
    corrupt("effects", lambda s: row(s, "launches").__setitem__(1, {"#bigint": "9"}))
    corrupt("generation", lambda s: row(s, "targets")[1].update(gen={"#bigint": "9"}))

    for name, (old, new, witness, field, state) in MUTANTS.items():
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
        text = run(f"mutant-{name}", [binary, traces / f"{witness}_run.itf.json"], code=1)
        require_clean(divergence_problems(text, field, state))

    oracle = work / "oracle"
    run("oracle-build", ["odin", "build", "tests/web_actions/oracle", *check_modes.plain(), "-vet", f"-out:{oracle}"])
    binaries = []
    for mode, option in MODES.items():
        (work / mode).mkdir()
        run(f"noko-{mode}", ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build",
                             "odin/cmd/noko", "-vet",
                             "-vet-packages:main,webcli,webhost,localweb,webactions", *option,
                             f"-out:{work}/{mode}/noko"])
        binaries.append(work / mode / "noko")
    fixtures = work / "http"
    fixtures.mkdir()
    # -I keeps this directory off the module path, where http.py would hide the standard http package.
    report = run("http", ["python", "-IB", "tests/web_actions/http.py", fixtures, oracle, *binaries])
    require_clean(completion_problems(report, list(MODES)))
    print(report, end="")
    print("web-instance-actions gate ok; logs", logs)


if __name__ == "__main__":
    main()
