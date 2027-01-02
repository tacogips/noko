#!/usr/bin/env python3
"""Gate for the loopback console reads, run by `verify:web-console-reads`.

Run through `.raven/raven builds run` so RAVEN_RUN_DIR names private scratch,
with TMPDIR set to a private run directory. Stages: package boundaries, private
import probe, Lean, counted native tests in debug and speed, Quint witnesses and
invariant, production replay with targeted mutants and a changed expectation,
and real CLI acceptance. Every stage is a foreground command with a complete log.
"""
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
import fault_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
MODEL = "odin/webreads/reads.qnt"
PROOF = "odin/webreads/proofs/Bound.lean"
REPLAY = "tests/web_reads/replay"
MODES = check_modes.select({"debug": "-debug", "speed": "-o:speed"})
# label -> (package path, package name, tests)
TESTS = {
    "webreads": ("odin/webreads", "webreads", [
        "bound_guard_covers_the_u64_extremes", "only_the_canonical_spelling_is_recognized",
        "refusals_follow_one_order", "grant_order_and_duplicates_are_enforced",
        "joins_select_only_granted_current_records", "projections_carry_only_defined_members",
        "an_empty_grant_answers_the_defaults_without_reads", "a_full_buffer_publishes_nothing_partial"]),
    "boundary": ("tests/web_reads/boundary", "boundary", [
        "console_grants_parse_exactly", "console_grant_errors_are_usage_errors",
        "identifier_syntax_matches_the_instance_store"]),
}
RUNS = ["sources", "definition", "definitionMissing", "executions", "executionsEmpty", "instanceMissing",
        "detail", "wrongOwner", "global", "globalUnknown", "environment", "environmentAbsent", "query", "body",
        "profile", "unknownPath", "postMethod", "changed", "removed", "failed", "unconfigured", "twoSlots",
        "disconnect"]
# name -> (production text, mutated text, witness that must diverge)
MUTANTS = {
    "swapped_detail": ("route, session, need_session = .Execution_Detail, parts[5], true",
                       "route, session, need_session = .Executions, parts[5], true", "detail"),
    "skipped_scope": ("if id_string(&run.identity) != id_string(&op.first) {continue}",
                      "if run.number == 0 {continue}", "wrongOwner"),
    "skipped_revision": ("return run.pin.revision == current.revision &&",
                         "return current.revision > 0 &&", "changed"),
    "early_dispatch": ("if syntax == .Invalid || body_bytes > 0 {return .Invalid}",
                       "if syntax == .Invalid {return .Invalid}", "body"),
    "skipped_profile": ("if !profile_matches {return .Conflict}",
                        "if !profile_matches && body_bytes > 0 {return .Conflict}", "profile"),
}


def main():
    faults = fault_controls.wanted("verify:web-console-reads", [
        (name, "odin/webreads/webreads.odin", old) for name, (old, *_) in MUTANTS.items()
    ])
    if not os.environ.get("RAVEN_RUN_DIR"):
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    os.chdir(ROOT)
    run_dir = Path(os.environ["RAVEN_RUN_DIR"]).resolve(strict=True)
    work = Path(tempfile.mkdtemp(prefix="webreads.", dir=run_dir))
    logs = Path(tempfile.mkdtemp(prefix="web-console-reads-logs.", dir=ROOT / ".raven"))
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

    outer = ["odin/webhost", "odin/webcli", "odin/cmd", "vendor"]
    deps("webreads", "odin/webreads", require=["odin/envlive"],
         forbid=[*outer, "odin/instances", "odin/runstore", "odin/flowplan", "odin/localweb"])
    deps("webhost", "odin/webhost", require=["odin/webreads", "odin/localweb"],
         forbid=["odin/webcli", "odin/cmd", "odin/flowapi", "odin/runhost"])
    deps("cmd", "odin/cmd/noko", require=["odin/webcli", "odin/webhost", "odin/webreads"])
    deps("replay", REPLAY, require=["odin/webreads"], forbid=outer)

    refused = run("private-probe", ["odin", "check", "tests/web_reads/probe_private", "-vet",
                                    "-max-error-count:20"], fails=True)
    for name, package in (("put", "webreads"), ("decimal", "webreads"), ("console_load", "webhost"),
                          ("observe_instance", "webhost"), ("load_source", "webhost")):
        if f"'{name}' is not exported by '{package}'" not in refused and \
                f"'{name}' is not exported by 'wr'" not in refused:
            sys.exit(f"private probe failed for another reason: {name}")

    run("lean", [".raven/raven", "lean", "prove", PROOF])
    proof = re.sub(r"/-.*?-/|--[^\n]*", "", (ROOT / PROOF).read_text(), flags=re.S)
    for hole in ("sorry", "admit", "axiom", "native_decide", "unsafe", "implemented_by", "extern"):
        if re.search(rf"\b{hole}\b", proof):
            sys.exit(f"proof mentions {hole}")

    for label, (package, prefix, names) in TESTS.items():
        sources = "".join(p.read_text() for p in (ROOT / package).glob("*_test.odin"))
        declared = re.findall(r"^@\(test\)\n(\w+) ::", sources, re.M)
        if sorted(declared) != sorted(names):
            sys.exit(f"test list of {label} differs from its sources")
        qualified = ",".join(f"{prefix}.{name}" for name in names)
        for mode, option in MODES.items():
            text = run(f"test-{label}-{mode}",
                       ["odin", "test", package, "-vet", option, "-define:ODIN_TEST_THREADS=1",
                        "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", f"-define:ODIN_TEST_NAMES={qualified}",
                        f"-out:{work}/{label}-{mode}"])
            if not re.search(rf"Finished {len(names)} tests\b", text):
                sys.exit(f"{label} {mode} did not finish {len(names)} tests")

    traces = work / "traces"
    traces.mkdir()
    run("quint-check", [".raven/raven", "quint", "check", MODEL])
    run("quint-runs", ["quint", "test", MODEL, "--main=reads", "--match=_run$", "--backend", "rust",
                       "--seed=12345", "--out-itf", f"{traces}/{{test}}.itf.json"])
    run("quint-invariant", ["quint", "run", MODEL, "--main=reads", "--invariant=safe", "--max-samples=1000",
                            "--max-steps=30", "--seed=12345", "--backend", "rust", "--verbosity=1"])
    witnesses = [traces / f"{name}_run.itf.json" for name in RUNS]
    if sorted(traces.glob("*.itf.json")) != sorted(witnesses):
        sys.exit("witness traces differ from the required set")

    replay = work / "replay"
    run("replay-build", ["odin", "build", REPLAY, *check_modes.plain(), "-vet", f"-out:{replay}"])
    run("replay", [replay, *witnesses])
    vectors = [",".join(row) for row in re.findall(r"^#guard fits (\d+) (\d+) (\d+) (\d+) == (true|false)$",
                                                  (ROOT / PROOF).read_text(), re.M)]
    if len(vectors) != 9:
        sys.exit("Lean decision vectors are missing")
    run("replay-vectors", [replay, "vectors", *vectors])

    for name, (old, new, witness) in MUTANTS.items() if faults else ():
        tree = work / f"mutant-{name}"
        for package in ("odin/webreads", "odin/envlive", REPLAY):
            (tree / package).mkdir(parents=True)
            for path in (ROOT / package).glob("*.odin"):
                if not path.name.endswith("_test.odin"):
                    shutil.copyfile(path, tree / package / path.name)
        source = tree / "odin/webreads/webreads.odin"
        text = source.read_text()
        if text.count(old) != 1:
            sys.exit(f"mutant {name} no longer names one production decision")
        source.write_text(text.replace(old, new))
        exe = work / f"replay-{name}"
        run(f"mutant-build-{name}", ["odin", "build", tree / REPLAY, *check_modes.plain(), f"-out:{exe}"])
        output = run(f"mutant-{name}", [exe, traces / f"{witness}_run.itf.json"], fails=True)
        if "MISMATCH" not in output:
            sys.exit(f"mutant {name} failed without a divergence")

    changed = json.loads((traces / "global_run.itf.json").read_text())
    final = changed["states"][-1]["s"]["a"]
    if final["code"] != "ok":
        sys.exit("the global witness no longer ends in success")
    final["code"] = "unavailable"
    altered = work / "altered.itf.json"
    altered.write_text(json.dumps(changed))
    if "MISMATCH" not in run("changed-expectation", [replay, altered], fails=True):
        sys.exit("a changed expectation was not detected")

    binaries = []
    for mode, option in MODES.items():
        (work / mode).mkdir()
        run(f"noko-{mode}", ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", "odin/cmd/noko", "-vet",
                             "-vet-packages:main,webcli,webhost,localweb,webreads,envlive,instances,instancedecision",
                             option, f"-out:{work}/{mode}/noko"])
        binaries.append(work / mode / "noko")
    fixtures = work / "cli"
    fixtures.mkdir()
    print(run("cli", ["python", "-B", "tests/web_reads/cli.py", fixtures, *binaries]), end="")
    print("web-console-reads gate ok; logs", logs)


if __name__ == "__main__":
    main()
