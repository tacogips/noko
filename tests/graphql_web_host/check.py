#!/usr/bin/env python3
"""Gate for POST /graphql and `noko serve graphql`, run by `verify:graphql-web-host`.

Run through `.raven/raven builds run` so RAVEN_RUN_DIR names private scratch,
with TMPDIR set to a private run directory. Stages: package boundaries, Lean,
counted native tests in debug and speed, Quint witnesses and invariant,
production replay with a targeted mutant, and process acceptance against debug
and speed noko binaries. Every stage is a foreground command with a complete log.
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
import fault_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
MODEL = "tests/graphql_web_host/graphql.qnt"
PROOF = "odin/localweb/proofs/Graphql.lean"
REPLAY = "tests/graphql_web_host/replay"
MODES = check_modes.select({"debug": "-debug", "speed": "-o:speed"})
# package path -> (package name, tests)
TESTS = {
    "odin/localweb": ("localweb", ["graphql_needs_json_the_served_profile_and_the_exact_bearer",
                                   "graphql_attempt_reads_once_and_stays_refused",
                                   "probe_record_needs_one_literal_token"]),
    "odin/webgraphql": ("webgraphql", ["probe_accepts_only_the_exact_envelope"]),
    "odin/webcli": ("webcli", ["bad_arguments_are_usage_errors", "probes_and_help_are_exact"]),
    "odin/cmd/noko": ("main", ["web_graphql_without_a_grant_enters_no_store",
                               "web_graphql_grant_enters_the_store_once_per_attempt",
                               "web_graphql_refusals_and_failures_publish_no_data"]),
}
VET_PACKAGES = "-vet-packages:main,webcli,webhost,localweb,webgraphql"
RUNS = ["granted", "ungranted", "capEqual", "capOver", "fragmentOver", "badOrigin", "escapedTarget",
        "wrongBearer", "staleToken", "replaced", "incomplete", "probe", "remoteRecord", "wrongReply"]
# A mutant that lets any well formed bearer dispatch must diverge when it does.
MUTANT_SOURCE = "odin/localweb/graphql.odin"
MUTANT_OLD = "!same_secret(authorization[BEARER_PREFIX_BYTES:], bearer)"
MUTANT_NEW = "len(bearer) == 0"
MUTANT_WITNESS, MUTANT_ROW = "wrongBearer", 1


def main():
    faults = fault_controls.wanted("verify:graphql-web-host", [
        ("production replay", MUTANT_SOURCE, MUTANT_OLD),
    ])
    if not os.environ.get("RAVEN_RUN_DIR"):
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    os.chdir(ROOT)
    run_dir = Path(os.environ["RAVEN_RUN_DIR"]).resolve(strict=True)
    work = Path(tempfile.mkdtemp(prefix="graphqlweb.", dir=run_dir))
    logs = Path(tempfile.mkdtemp(prefix="graphql-web-host-logs.", dir=ROOT / ".raven"))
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

    outer = ["odin/webhost", "odin/webcli", "odin/cmd", "odin/flowapi"]
    deps("localweb", "odin/localweb", forbid=[*outer, "odin/webgraphql", "vendor"])
    deps("webgraphql", "odin/webgraphql", require=["odin/instances"], forbid=[*outer, "odin/localweb"])
    deps("webhost", "odin/webhost", require=["odin/webgraphql", "odin/localweb"],
         forbid=["odin/webcli", "odin/cmd", "odin/flowapi", "odin/runhost"])
    deps("cmd", "odin/cmd/noko", require=["odin/webcli", "odin/webhost", "odin/webgraphql"])

    run("lean", [".raven/raven", "lean", "prove", PROOF])
    proof = re.sub(r"/-.*?-/|--[^\n]*", "", (ROOT / PROOF).read_text(), flags=re.S)
    for hole in ("sorry", "admit", "axiom", "native_decide", "unsafe", "implemented_by", "extern"):
        if re.search(rf"\b{hole}\b", proof):
            sys.exit(f"proof mentions {hole}")

    for path, (package, names) in TESTS.items():
        sources = "".join(p.read_text() for p in (ROOT / path).glob("*_test.odin"))
        declared = set(re.findall(r"^@\(test\)\n(\w+) ::", sources, re.M))
        if set(names) - declared:
            sys.exit(f"test list of {package} differs from its sources: {set(names) - declared}")
        if package in ("webgraphql", "main"):
            own = {name for name in declared if package == "webgraphql" or name.startswith("web_graphql_")}
            if own != set(names):
                sys.exit(f"uncounted tests in {package}: {own - set(names)}")
        qualified = ",".join(f"{package}.{name}" for name in names)
        for mode, option in MODES.items():
            text = run(f"test-{package}-{mode}",
                       ["odin", "test", path, "-vet", VET_PACKAGES, option, "-define:ODIN_TEST_THREADS=1",
                        "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", f"-define:ODIN_TEST_NAMES={qualified}",
                        f"-out:{work}/{package}-{mode}"])
            if not re.search(rf"Finished {len(names)} tests?\b", text):
                sys.exit(f"{package} {mode} did not finish {len(names)} tests")

    traces = work / "traces"
    traces.mkdir()
    run("quint-check", [".raven/raven", "quint", "check", MODEL])
    run("quint-runs", ["quint", "test", MODEL, "--main=graphql", "--match=_run$", "--backend", "rust",
                       "--seed=12345", "--out-itf", f"{traces}/{{test}}.itf.json"])
    run("quint-invariant", ["quint", "run", MODEL, "--main=graphql", "--invariant=safe", "--max-samples=1000",
                            "--max-steps=30", "--seed=12345", "--backend", "rust", "--verbosity=1"])
    witnesses = [traces / f"{name}_run.itf.json" for name in RUNS]
    if sorted(traces.glob("*.itf.json")) != sorted(witnesses):
        sys.exit("witness traces differ from the required set")

    replay = work / "replay"
    run("replay-build", ["odin", "build", REPLAY, *check_modes.plain(), "-vet", f"-out:{replay}"])
    run("replay", [replay, *witnesses])

    if faults:
        tree = work / "mutant"
        shutil.copytree(ROOT / "odin", tree / "odin", ignore=shutil.ignore_patterns("*_test.odin", "__pycache__"))
        shutil.copytree(ROOT / REPLAY, tree / REPLAY)
        (tree / "vendor").symlink_to(ROOT / "vendor")
        source = tree / MUTANT_SOURCE
        text = source.read_text()
        if text.count(MUTANT_OLD) != 1:
            sys.exit("the mutant no longer names one production decision")
        source.write_text(text.replace(MUTANT_OLD, MUTANT_NEW))
        exe = work / "replay-mutant"
        run("mutant-build", ["odin", "build", tree / REPLAY, *check_modes.plain(), f"-out:{exe}"])
        trace = traces / f"{MUTANT_WITNESS}_run.itf.json"
        output = run("mutant", [exe, trace], fails=True)
        if f"MISMATCH {trace} row {MUTANT_ROW}:" not in output:
            sys.exit("the wrong bearer mutant did not diverge at its dispatch row")

    binaries = []
    for mode, option in MODES.items():
        (work / mode).mkdir()
        run(f"noko-{mode}", ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", "odin/cmd/noko", "-vet", VET_PACKAGES, option,
                             f"-out:{work}/{mode}/noko"])
        binaries.append(work / mode / "noko")
    fixtures = work / "cli"
    fixtures.mkdir()
    print(run("cli", ["python", "-B", "tests/graphql_web_host/cli.py", fixtures, *binaries]), end="")
    print("graphql-web-host gate ok; logs", logs)


if __name__ == "__main__":
    main()
