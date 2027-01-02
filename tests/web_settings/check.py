#!/usr/bin/env python3
"""Gate for the local key settings, run by `verify:web-settings`.

Run through `.raven/raven builds run` so RAVEN_RUN_DIR names private scratch,
with TMPDIR set to a private run directory. Stages: package boundaries, Lean,
counted native tests in debug and speed, Quint witnesses and invariant,
production replay of directed and seeded traces over the real store with
negative controls and mutants, and real HTTP acceptance. Every stage is a
foreground command with a complete log.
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
sys.path.insert(0, str(ROOT / "tests"))
from private_scratch import private_scratch  # noqa: E402

DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
PACKAGE = "odin/websettings"
STORE = f"{PACKAGE}/local"
MODEL = f"{PACKAGE}/model.qnt"
PROOF = f"{PACKAGE}/proofs/Bound.lean"
REPLAY = "tests/web_settings/replay"
MODES = check_modes.select({"debug": "-debug", "speed": "-o:speed"})
SEED = 12345
SEEDED_TRACES = 20
# test directory -> (package name, exact test names)
SUITES = {
    PACKAGE: ("websettings", [
        "issue_bodies_are_exact", "other_bodies_are_exact", "revocation_is_terminal_and_repeatable",
        "capacity_and_collisions_refuse_without_change", "policy_moves_the_revision_only_on_change",
        "documents_are_exact_and_fit", "tokens_stay_in_the_ordinary_namespace",
    ]),
    STORE: ("websettings_local", [
        "only_the_digest_persists_and_revocation_survives_reopen", "faults_leave_the_store_unchanged",
        "contention_and_unsafe_files_are_refused", "a_corrupt_database_is_refused",
        "capacity_holds_in_the_database",
    ]),
    "tests/web_settings": ("web_settings_test", [
        "routes_match_exact_methods_and_targets", "authority_needs_every_check",
    ]),
}
RUNS = ["issue", "policy", "revoke", "repeat", "unknown", "capacity", "locked", "denial", "open"]
# name -> (production text in decide.odin, mutated text, witness that must diverge)
MUTANTS = {
    "repeat_overwrites": ("if !stored.has_revoked {", "if true {", "repeat"),
    "early_capacity": ("next.count >= MAX_KEYS {", "next.count >= MAX_KEYS - 1 {", "capacity"),
    "silent_policy": ("next.require_client_key = require\n\t\tnext.revision += 1",
                      "next.require_client_key = require", "policy"),
    "unknown_accepted": ("if !found {return next, {}, .Not_Found}", "if !found {return next, {}, .Ok}",
                         "unknown"),
}


def main():
    faults = fault_controls.wanted("verify:web-settings", [
        (name, ROOT / PACKAGE / "decide.odin", old) for name, (old, *_) in MUTANTS.items()
    ])
    if not os.environ.get("RAVEN_RUN_DIR"):
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    os.chdir(ROOT)
    run_dir = Path(os.environ["RAVEN_RUN_DIR"]).resolve(strict=True)
    work = Path(tempfile.mkdtemp(prefix="settings.", dir=run_dir))
    fixture_base = private_scratch(work)
    logs = Path(tempfile.mkdtemp(prefix="web-settings-logs.", dir=ROOT / ".raven"))
    traces = work / "traces"
    print("logs", logs, "seed", SEED, flush=True)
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
            if traces.is_dir():
                shutil.copytree(traces, logs / "traces")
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

    def private(name):
        path = fixture_base / name
        path.mkdir(mode=0o700)
        return path

    hosts = ["odin/webhost", "odin/webcli", "odin/cmd"]
    deps("websettings", PACKAGE, forbid=[*hosts, "odin/localweb", "odin/servicekeys", "vendor"])
    deps("store", STORE, require=[PACKAGE], forbid=[*hosts, "odin/localweb"])
    deps("webhost", "odin/webhost", require=[PACKAGE, STORE, "odin/localweb"], forbid=["odin/webcli", "odin/cmd"])
    deps("replay", REPLAY, require=[PACKAGE, STORE, "odin/localweb"], forbid=hosts)

    run("lean", [".raven/raven", "lean", "prove", PROOF])
    proof = re.sub(r"--[^\n]*", "", (ROOT / PROOF).read_text())
    for hole in ("sorry", "admit", "axiom", "native_decide", "unsafe", "implemented_by", "extern"):
        if re.search(rf"\b{hole}\b", proof):
            sys.exit(f"proof mentions {hole}")

    for directory, (package, names) in SUITES.items():
        sources = "".join(p.read_text() for p in (ROOT / directory).glob("*_test.odin"))
        declared = re.findall(r"^@\(test\)\n(\w+) ::", sources, re.M)
        if sorted(declared) != sorted(names):
            sys.exit(f"test list of {directory} differs from its sources")
        qualified = ",".join(f"{package}.{name}" for name in names)
        for mode, option in MODES.items():
            command = ["odin", "test", directory, "-vet", option, "-define:ODIN_TEST_THREADS=1",
                       "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", f"-define:ODIN_TEST_NAMES={qualified}",
                       f"-out:{work}/{package}-{mode}"]
            if directory == STORE:
                command.append(f"-define:WEBSETTINGS_TEST_ROOT={private('store-root-' + mode)}")
            text = run(f"test-{package}-{mode}", command)
            if not re.search(rf"Finished {len(names)} tests\b", text):
                sys.exit(f"{package} {mode} did not finish {len(names)} tests")

    traces.mkdir()
    (traces / "seeded").mkdir()
    run("quint-check", [".raven/raven", "quint", "check", MODEL])
    run("quint-runs", ["quint", "test", MODEL, "--main=settings", "--match=_run$", "--backend", "rust",
                       f"--seed={SEED}", "--out-itf", f"{traces}/{{test}}.itf.json"])
    run("quint-invariant", ["quint", "run", MODEL, "--main=settings", "--invariant=safe",
                            "--max-samples", str(SEEDED_TRACES), "--n-traces", str(SEEDED_TRACES),
                            "--max-steps=15", f"--seed={SEED}", "--backend", "rust", "--verbosity=1",
                            "--out-itf", f"{traces}/seeded/{{seq}}.itf.json"])
    witnesses = [traces / f"{name}_run.itf.json" for name in RUNS]
    if sorted(traces.glob("*.itf.json")) != sorted(witnesses):
        sys.exit("witness traces differ from the required set")
    seeded = sorted((traces / "seeded").glob("*.itf.json"))
    if not seeded:
        sys.exit("seeded traces are missing")

    replay = work / "replay"
    run("replay-build", ["odin", "build", REPLAY, *check_modes.plain(), "-vet", f"-out:{replay}"])
    run("replay-directed", [replay, private("stores-directed"), *witnesses])
    run("replay-seeded", [replay, private("stores-seeded"), *seeded])

    # Negative controls on a copy of one witness: a corrupted expectation and an
    # altered input must each diverge at exactly that row and field.
    original = json.loads((traces / "revoke_run.itf.json").read_text())
    states = original["states"]
    row = next(i for i, state in enumerate(states) if state["inp"]["op"] == "revoke")
    for label, record, field, value, reported in (
            ("corrupt-revision", "s", "revision", 99, "revision"),
            ("altered-time", "inp", "now", 201, "revoked")):
        changed = json.loads(json.dumps(original))
        changed["states"][row][record][field] = {"#bigint": str(value)}
        path = work / f"{label}.itf.json"
        path.write_text(json.dumps(changed))
        output = run(label, [replay, private("stores-" + label), path], fails=True)
        if f"row {row} field {reported}\n" not in output:
            sys.exit(f"{label} diverged somewhere else")

    for name, (old, new, witness) in MUTANTS.items() if faults else ():
        base = work / f"mutant-{name}"
        for package in (PACKAGE, STORE, "odin/localweb"):
            (base / package).mkdir(parents=True, exist_ok=True)
            for path in (ROOT / package).glob("*.odin"):
                if not path.name.endswith("_test.odin"):
                    shutil.copyfile(path, base / package / path.name)
        (base / REPLAY).mkdir(parents=True)
        shutil.copyfile(ROOT / REPLAY / "main.odin", base / REPLAY / "main.odin")
        # The store links the pinned archive by a path relative to its package.
        (base / "vendor").symlink_to(ROOT / "vendor")
        source = base / PACKAGE / "decide.odin"
        text = source.read_text()
        if text.count(old) != 1:
            sys.exit(f"mutant {name} no longer names one production decision")
        source.write_text(text.replace(old, new))
        exe = work / f"replay-{name}"
        run(f"mutant-build-{name}", ["odin", "build", base / REPLAY, *check_modes.plain(), f"-out:{exe}"])
        output = run(f"mutant-{name}", [exe, private("stores-" + name), traces / f"{witness}_run.itf.json"],
                     fails=True)
        if "MISMATCH" not in output:
            sys.exit(f"mutant {name} failed without a divergence")

    binaries = []
    for mode, option in MODES.items():
        (work / mode).mkdir()
        run(f"noko-{mode}", ["odin", "build", "odin/cmd/noko", "-vet",
                             "-vet-packages:main,webcli,webhost,localweb,websettings,websettings_local", option,
                             f"-out:{work}/{mode}/noko"])
        binaries.append(work / mode / "noko")
    fixtures = private("http")
    print(run("http", ["python", "-B", "tests/web_settings/journey.py", fixtures, *binaries]), end="")
    print("web-settings gate ok; logs", logs)


if __name__ == "__main__":
    main()
