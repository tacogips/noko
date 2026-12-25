#!/usr/bin/env python3
"""Gate for the local workflow editor, run by `verify:web-editor`.

Run through `.raven/raven builds run` so RAVEN_RUN_DIR names private scratch,
with TMPDIR set to a private run directory. Stages: package boundaries, private
access probe, public consumer, Lean, native tests with exact counts in debug and
speed, Quint witnesses and invariant, production replay with targeted mutants,
and real CLI journeys. Every stage is a foreground command with a complete log.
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

ROOT = Path(__file__).resolve().parents[2]
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
MODEL = "odin/webeditor/model.qnt"
PROOF = "odin/webeditor/proofs/Bound.lean"
MODES = check_modes.select({"debug": "-debug", "speed": "-o:speed"})
# package path -> (package name, tests run here)
TESTS = {
    "odin/webeditor": ("webeditor", [
        "routes_match_only_the_exact_method_and_path", "requests_are_strict_flat_objects",
        "bounds_and_changes_refuse_before_effects", "tokens_are_replaced_and_restored_byte_for_byte",
        "records_round_trip_and_reject_damage", "jobs_are_bounded_owned_and_frozen"]),
    "odin/webhost": ("webhost", [
        "editor_publication_failures_keep_source_and_recover",
        "editor_jobs_interleave_and_cancel_only_their_target"]),
}
RUNS = ["create", "change", "stale", "staleAsset", "profile", "denied", "interrupt", "capacity",
        "evidence", "failure", "cancel", "isolation", "owner"]
# name -> (source file, production text, mutated text, witness that must diverge)
MUTANTS = {
    "omitted_profile": ("types.odin", "if profile != grant.profile {return .Conflict}",
                        'if profile == "" && grant.profile == "" {return .Conflict}', "profile"),
    "stale_asset": ("settings.odin", "if expected_asset != asset {return .Conflict}",
                    'if expected_asset == "" && asset != "" {return .Conflict}', "staleAsset"),
    "capacity_off_by_one": ("registry.odin", "!fits(u64(r.count), 1, u64(r.capacity))",
                            "!fits(u64(r.count), 1, u64(r.capacity) + 1)", "capacity"),
    "cross_job_cancel": ("registry.odin", "if s.session != session {continue}",
                         "if len(session) == 0 {continue}", "cancel"),
    "fabricated_step": ("registry.odin", "e.step = small(step)", "e.step = small(node if len(step) > 0 else step)",
                        "evidence"),
}


def main():
    if not os.environ.get("RAVEN_RUN_DIR"):
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    os.chdir(ROOT)
    run_dir = Path(os.environ["RAVEN_RUN_DIR"]).resolve(strict=True)
    work = Path(tempfile.mkdtemp(prefix="editor.", dir=run_dir))
    logs = Path(tempfile.mkdtemp(prefix="web-editor-logs.", dir=ROOT / ".raven"))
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

    outer = ["odin/webhost", "odin/webcli", "odin/cmd", "odin/flowrun", "odin/adapter", "vendor"]
    deps("webeditor", "odin/webeditor", forbid=[*outer, "odin/localweb"])
    deps("webhost", "odin/webhost", require=["odin/webeditor", "odin/localweb", "odin/flowrun"],
         forbid=["odin/webcli", "odin/cmd", "odin/flowapi", "odin/runhost"])
    deps("webcli", "odin/webcli", require=["odin/webhost", "odin/webeditor"], forbid=["odin/cmd"])
    deps("cmd", "odin/cmd/noko", require=["odin/webcli", "odin/webhost", "odin/webeditor"])
    deps("consumer", "tests/web_editor/consumer", require=["odin/webeditor"], forbid=outer)
    deps("replay", "tests/web_editor/replay", require=["odin/webeditor"], forbid=outer)

    refused = run("private-probe", ["odin", "build", "tests/web_editor/probe_private", *check_modes.plain(), "-vet", "-max-error-count:20",
                                    f"-out:{work}/probe-private"], fails=True)
    for name, package in (("digest", "webeditor"), ("splice", "webeditor"), ("token_used", "webeditor"),
                          ("editor_open", "webhost"), ("editor_cancel", "webhost"), ("publish_copy", "webhost")):
        alias = "we" if package == "webeditor" else package
        if (f"'{name}' is not exported by '{package}'" not in refused
                and f"'{name}' is not exported by '{alias}'" not in refused):
            sys.exit(f"private probe failed for another reason: {name}")

    run("lean", [".raven/raven", "lean", "prove", PROOF])
    proof = re.sub(r"--[^\n]*", "", (ROOT / PROOF).read_text())
    for hole in ("sorry", "admit", "axiom", "native_decide", "unsafe", "implemented_by", "extern"):
        if re.search(rf"\b{hole}\b", proof):
            sys.exit(f"proof mentions {hole}")

    for path, (package, names) in TESTS.items():
        sources = "".join(p.read_text() for p in (ROOT / path).glob("*_test.odin"))
        declared = re.findall(r"^@\(test\)\n(\w+) ::", sources, re.M)
        missing = set(names) - set(declared)
        # The host package also holds the listener tests counted by verify:web-bootstrap.
        extra = set(declared) - set(names)
        if package == "webhost":
            extra = {name for name in extra if name.startswith("editor_")}
        if missing or extra:
            sys.exit(f"test list of {package} differs from its sources: {missing} {extra}")
        qualified = ",".join(f"{package}.{name}" for name in names)
        for mode, option in MODES.items():
            text = run(f"test-{package}-{mode}",
                       ["odin", "test", path, "-vet", option, "-define:ODIN_TEST_THREADS=1",
                        "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", f"-define:ODIN_TEST_NAMES={qualified}",
                        f"-out:{work}/{package}-{mode}"])
            if not re.search(rf"Finished {len(names)} tests\b", text):
                sys.exit(f"{package} {mode} did not finish {len(names)} tests")

    for mode, option in MODES.items():
        run(f"consumer-build-{mode}", ["odin", "build", "tests/web_editor/consumer", "-vet", option,
                                       f"-out:{work}/consumer-{mode}"])
        run(f"consumer-{mode}", [f"{work}/consumer-{mode}"])

    traces = work / "traces"
    traces.mkdir()
    run("quint-check", [".raven/raven", "quint", "check", MODEL])
    run("quint-runs", ["quint", "test", MODEL, "--main=editor", "--match=_run$", "--backend", "rust",
                       "--seed=12345", "--out-itf", f"{traces}/{{test}}.itf.json"])
    witnesses = [traces / f"{name}_run.itf.json" for name in RUNS]
    if sorted(traces.glob("*.itf.json")) != sorted(witnesses):
        sys.exit("witness traces differ from the required set")
    seeded = []
    for seed in ("12345", "271828", "31337"):
        trace = traces / f"seed-{seed}.itf.json"
        run(f"quint-seed-{seed}", ["quint", "run", MODEL, "--main=editor", "--invariant=safe", "--max-samples=1000",
                                   "--max-steps=40", f"--seed={seed}", "--backend", "rust", "--verbosity=1",
                                   "--out-itf", trace])
        seeded.append(trace)

    replay = work / "replay"
    run("replay-build", ["odin", "build", "tests/web_editor/replay", *check_modes.plain(), "-vet", f"-out:{replay}"])
    run("replay", [replay, *witnesses, *seeded])
    vectors = [",".join(row) for row in re.findall(r"^#guard fits (\d+) (\d+) (\d+) == (true|false)$",
                                                  (ROOT / PROOF).read_text(), re.M)]
    if len(vectors) != 8:
        sys.exit("Lean decision vectors are missing")
    run("replay-vectors", [replay, "vectors", *vectors])

    for name, (source, old, new, witness) in MUTANTS.items():
        tree = work / f"mutant-{name}"
        package = tree / "odin/webeditor"
        package.mkdir(parents=True)
        for path in (ROOT / "odin/webeditor").glob("*.odin"):
            if not path.name.endswith("_test.odin"):
                shutil.copyfile(path, package / path.name)
        consumer = tree / "tests/web_editor/replay"
        consumer.mkdir(parents=True)
        shutil.copyfile(ROOT / "tests/web_editor/replay/main.odin", consumer / "main.odin")
        text = (package / source).read_text()
        if text.count(old) != 1:
            sys.exit(f"mutant {name} no longer names one production decision")
        (package / source).write_text(text.replace(old, new))
        exe = work / f"replay-{name}"
        run(f"mutant-build-{name}", ["odin", "build", consumer, *check_modes.plain(), f"-out:{exe}"])
        output = run(f"mutant-{name}", [exe, traces / f"{witness}_run.itf.json"], fails=True)
        if "MISMATCH" not in output:
            sys.exit(f"mutant {name} failed without a divergence")

    binaries = []
    for mode, option in MODES.items():
        (work / mode).mkdir()
        run(f"noko-{mode}", ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", "odin/cmd/noko", "-vet",
                             "-vet-packages:main,webcli,webhost,localweb,webeditor", option,
                             f"-out:{work}/{mode}/noko"])
        binaries.append(work / mode / "noko")
    fixtures = work / "cli"
    fixtures.mkdir()
    print(run("cli", ["python", "-B", "tests/web_editor/cli.py", fixtures, *binaries]), end="")
    print("web-editor gate ok; logs", logs)


if __name__ == "__main__":
    main()
