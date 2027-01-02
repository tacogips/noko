#!/usr/bin/env python3
"""Gate for live instance environment control, run by `verify:environment-live`.

Run through `.raven/raven builds run` so RAVEN_RUN_DIR names private scratch,
with TMPDIR set to a private run directory. Stages: package boundaries, private
access probe, public consumer, Lean, native tests with exact counts in debug and
speed, Quint witnesses and invariant, production replay with targeted mutants,
and real CLI acceptance. Every stage is a foreground command with a complete log.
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
MODEL = "odin/envlive/model.qnt"
PROOF = "odin/envlive/proofs/EnvLive.lean"
MODES = check_modes.select({"debug": "-debug", "speed": "-o:speed"})
# label -> (package path, package name, tests)
TESTS = {
    "envlive": ("odin/envlive", "envlive", [
        "first_reads_and_status_stability", "refusals_leave_every_slot_unchanged",
        "reload_is_checked_at_the_u64_maximum", "allocation_failure_publishes_nothing",
        "capacity_and_identity_bounds"]),
    "projection": ("odin/instances", "instances", ["names_projection_is_locked_and_value_free"]),
    "wire": ("odin/webhost", "webhost", [
        "control_requests_need_an_exact_frame", "control_replies_round_trip_names_only"]),
    "command": ("odin/cmd/noko", "main", [
        "environment_live_parse_keeps_authorities_apart",
        "environment_live_render_shows_names_and_unsigned_generation"]),
}
RUNS = ["first", "reloadFirst", "recovery", "stale", "conflict", "rebinding", "denial", "exhaustion",
        "restart", "isolation"]
# name -> (production text, mutated text, witness that must diverge)
MUTANTS = {
    "refresh_on_status": ("if verb == .Status {published = slot.published}",
                          "if verb == .Status {published = row.names}", "first"),
    "missed_increment": ("if verb == .Reload {generation = slot.generation + 1}",
                         "if verb == .Reload {generation = slot.generation}", "reloadFirst"),
    "double_increment": ("if verb == .Reload {generation = slot.generation + 1}",
                         "if verb == .Reload {generation = slot.generation + 2}", "reloadFirst"),
    "wrap": ("slot.generation >= state.ceiling", "slot.generation > state.ceiling", "exhaustion"),
    "stale_accept": ("if row.revision < slot.seen {", "if row.revision < slot.seen && len(identity) == 0 {", "stale"),
    "mutate_on_denial": ("{return {reason = .Conflict}}",
                         "{slot.generation += 1; return {reason = .Conflict}}", "conflict"),
    "key_alias": ("if string(slot.identity[:slot.length]) == identity {return slot}",
                  "if len(identity) > 0 {return slot}", "isolation"),
}


def main():
    faults = fault_controls.wanted("verify:environment-live", [
        (name, "odin/envlive/envlive.odin", old) for name, (old, *_) in MUTANTS.items()
    ])
    if not os.environ.get("RAVEN_RUN_DIR"):
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    os.chdir(ROOT)
    run_dir = Path(os.environ["RAVEN_RUN_DIR"]).resolve(strict=True)
    work = Path(tempfile.mkdtemp(prefix="envlive.", dir=run_dir))
    logs = Path(tempfile.mkdtemp(prefix="environment-live-logs.", dir=ROOT / ".raven"))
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
    deps("envlive", "odin/envlive", forbid=[*outer, "odin/instances", "odin/localweb"])
    deps("instances", "odin/instances", forbid=["odin/envlive", "odin/webhost", "odin/cmd"])
    deps("webhost", "odin/webhost", require=["odin/envlive", "odin/instances"], forbid=["odin/webcli", "odin/cmd"])
    deps("consumer", "tests/environment_live/consumer", require=["odin/envlive"], forbid=outer)
    deps("replay", "odin/envlive/replay", require=["odin/envlive"], forbid=outer)

    refused = run("private-probe", ["odin", "check", "tests/environment_live/probe_private", "-vet",
                                    "-max-error-count:20"], fails=True)
    for name in ("Slot", "State", "find"):
        if f"'{name}' is not exported by 'live'" not in refused and f"'{name}' is not exported by 'envlive'" not in refused:
            sys.exit(f"private probe failed for another reason: {name}")

    run("lean", [".raven/raven", "lean", "prove", PROOF])
    proof = re.sub(r"--[^\n]*", "", (ROOT / PROOF).read_text())
    for hole in ("sorry", "admit", "axiom", "native_decide", "unsafe", "implemented_by", "extern"):
        if re.search(rf"\b{hole}\b", proof):
            sys.exit(f"proof mentions {hole}")

    for label, (package, prefix, names) in TESTS.items():
        qualified = ",".join(f"{prefix}.{name}" for name in names)
        for mode, option in MODES.items():
            text = run(f"test-{label}-{mode}",
                       ["odin", "test", package, "-vet", option, "-define:ODIN_TEST_THREADS=1",
                        "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", f"-define:ODIN_TEST_NAMES={qualified}",
                        f"-out:{work}/{label}-{mode}"])
            if not re.search(rf"Finished {len(names)} tests?\b", text):
                sys.exit(f"{label} {mode} did not finish {len(names)} tests")

    for mode, option in MODES.items():
        run(f"consumer-build-{mode}", ["odin", "build", "tests/environment_live/consumer", "-vet", option,
                                       f"-out:{work}/consumer-{mode}"])
        run(f"consumer-{mode}", [f"{work}/consumer-{mode}"])

    traces = work / "traces"
    traces.mkdir()
    run("quint-check", [".raven/raven", "quint", "check", MODEL])
    run("quint-runs", ["quint", "test", MODEL, "--main=envlive", "--match=_run$", "--backend", "rust",
                       "--seed=12345", "--out-itf", f"{traces}/{{test}}.itf.json"])
    run("quint-invariant", ["quint", "run", MODEL, "--main=envlive", "--invariant=safe", "--max-samples=1000",
                            "--max-steps=30", "--seed=12345", "--backend", "rust", "--verbosity=1"])
    witnesses = [traces / f"{name}_run.itf.json" for name in RUNS]
    if sorted(traces.glob("*.itf.json")) != sorted(witnesses):
        sys.exit("witness traces differ from the required set")

    replay = work / "replay"
    run("replay-build", ["odin", "build", "odin/envlive/replay", *check_modes.plain(), "-vet", f"-out:{replay}"])
    run("replay", [replay, *witnesses])

    for name, (old, new, witness) in MUTANTS.items() if faults else ():
        package = work / f"mutant-{name}" / "envlive"
        (package / "replay").mkdir(parents=True)
        shutil.copyfile(ROOT / "odin/envlive/envlive.odin", package / "envlive.odin")
        shutil.copyfile(ROOT / "odin/envlive/replay/main.odin", package / "replay/main.odin")
        text = (package / "envlive.odin").read_text()
        if text.count(old) != 1:
            sys.exit(f"mutant {name} no longer names one production decision")
        (package / "envlive.odin").write_text(text.replace(old, new))
        exe = work / f"replay-{name}"
        run(f"mutant-build-{name}", ["odin", "build", package / "replay", *check_modes.plain(), f"-out:{exe}"])
        output = run(f"mutant-{name}", [exe, traces / f"{witness}_run.itf.json"], fails=True)
        if "MISMATCH" not in output:
            sys.exit(f"mutant {name} failed without a divergence")

    binaries = []
    for mode, option in MODES.items():
        (work / mode).mkdir()
        run(f"noko-{mode}", ["odin", "build", "odin/cmd/noko", "-vet",
                             "-vet-packages:main,webcli,webhost,localweb,envlive,instances,instancedecision",
                             option, f"-out:{work}/{mode}/noko"])
        binaries.append(work / mode / "noko")
    fixtures = work / "cli"
    fixtures.mkdir()
    print(run("cli", ["python", "-B", "tests/environment_live/cli.py", fixtures, *binaries]), end="")
    print("environment-live gate ok; logs", logs)


if __name__ == "__main__":
    main()
