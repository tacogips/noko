#!/usr/bin/env python3
"""Gate for the device authorization routes, run by `verify:web-auth-device`.

Run through `.raven/raven builds run` so RAVEN_RUN_DIR names private scratch.
Stages: package boundaries, private import probe, Lean proof, counted native
tests and a public consumer in debug and speed, Quint witnesses and invariant,
production replay with targeted mutants, and loopback acceptance with both real
noko builds. Every stage is a foreground command with a complete log.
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
TESTS = "tests/web_auth_device"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
PACKAGE = "odin/webdevice"
STORE = "odin/webdevice/local"
MODEL = "odin/webdevice/model.qnt"
PROOF = "odin/webdevice/proofs/DeviceAuth.lean"
MODES = check_modes.select({"debug": "-debug", "speed": "-o:speed"})
# package directory -> counted tests
COUNTS = {PACKAGE: 7, STORE: 11, f"{TESTS}/routes": 3}
RUNS = ["lifecycle", "wrongSecret", "doublePoll", "cancelled", "expiry", "approvedInfo", "rollback",
        "capacity", "rate", "revoked"]
# name -> (production text, mutated text, witness, first divergent row)
MUTANTS = {
    "accept_any_secret": ("return crypto.compare_constant_time(stored[:], presented[:]) == 1",
                          "return crypto.compare_constant_time(stored[:], presented[:]) >= 0", "wrongSecret", 3),
    "reusable_poll": ("return .Consumed, .Authorized, .None", "return .Authorized, .Authorized, .None",
                      "doublePoll", 3),
    "inclusive_expiry": ("return now < expires_at", "return now <= expires_at", "expiry", 3),
}
PRIVATE = ("observe", "begin", "new_token", "device_open")
HAKO = "../../../vendor/hako/lib/libhako_sqlite.a"


def main():
    faults = fault_controls.wanted("verify:web-auth-device", [
        (name, ROOT / PACKAGE / "webdevice.odin", old) for name, (old, *_) in MUTANTS.items()
    ])
    if not os.environ.get("RAVEN_RUN_DIR"):
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    os.chdir(ROOT)
    run_dir = Path(os.environ["RAVEN_RUN_DIR"]).resolve(strict=True)
    work = Path(tempfile.mkdtemp(prefix="device.", dir=run_dir))
    logs = Path(tempfile.mkdtemp(prefix="web-auth-device-logs.", dir=ROOT / ".raven"))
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

    deps("webdevice", PACKAGE, forbid=[STORE, "odin/localweb", "odin/webhost", "odin/webcli", "odin/cmd", "vendor"])
    deps("store", STORE, require=[PACKAGE], forbid=["odin/localweb", "odin/webhost", "odin/webcli", "odin/cmd"])
    deps("localweb", "odin/localweb", forbid=["odin/webhost", "odin/webcli", "odin/webconfig", "odin/localconfig",
                                              "odin/cmd", "vendor"])
    deps("webhost", "odin/webhost", require=[PACKAGE, STORE, "odin/localweb"], forbid=["odin/webcli", "odin/cmd"])
    deps("cmd", "odin/cmd/noko", require=["odin/webcli", "odin/webhost", STORE])
    deps("consumer", f"{TESTS}/consumer", require=[STORE, "odin/localweb"], forbid=["odin/webhost"])
    deps("replay", f"{TESTS}/replay", require=[PACKAGE], forbid=[STORE, "odin/webhost", "vendor"])
    # The store links the pinned Hako archive and no system SQLite.
    links = [line for path in sorted((ROOT / STORE).glob("*.odin"))
             for line in re.findall(r'^foreign import .*$', path.read_text(), re.M)]
    if links != [f'foreign import sqlite "{HAKO}"']:
        sys.exit(f"the store links something else: {links}")

    refused = run("private-probe", ["odin", "check", f"{TESTS}/probe_private", "-vet", "-max-error-count:20"], fails=True)
    for name in PRIVATE:
        if f"'{name}' is not exported by" not in refused:
            sys.exit(f"private probe failed for another reason: {name}")

    run("lean", [".raven/raven", "lean", "prove", PROOF])
    proof = re.sub(r"/-.*?-/", "", (ROOT / PROOF).read_text(), flags=re.S)
    proof = re.sub(r"--[^\n]*", "", proof)
    for hole in ("sorry", "admit", "axiom", "native_decide", "unsafe", "implemented_by", "extern"):
        if re.search(rf"\b{hole}\b", proof):
            sys.exit(f"proof mentions {hole}")

    for mode, option in MODES.items():
        fixtures = work / f"fixtures-{mode}"
        fixtures.mkdir(mode=0o700)
        for package, count in COUNTS.items():
            declared = [name for path in (ROOT / package).glob("*_test.odin")
                        for name in re.findall(r"^@\(test\)\n(\w+) ::", path.read_text(), re.M)]
            if len(declared) != count:
                sys.exit(f"{package} declares {len(declared)} tests, expected {count}")
            label = f"test-{package.replace('/', '-')}-{mode}"
            command = ["odin", "test", package, "-vet", option, "-define:ODIN_TEST_THREADS=1",
                       "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", f"-out:{work}/{label}"]
            if package == STORE:
                command.append(f"-define:WEBDEVICE_TEST_ROOT={fixtures}")
            text = run(label, command)
            if not re.search(rf"Finished {count} tests\b", text):
                sys.exit(f"{label} did not finish {count} tests")

        consumer = work / f"consumer-{mode}"
        run(f"consumer-build-{mode}", ["odin", "build", f"{TESTS}/consumer", "-vet", option, f"-out:{consumer}"])
        store = work / f"consumer-store-{mode}"
        store.mkdir(mode=0o700)
        text = run(f"consumer-{mode}", [consumer, store])
        if text != "Pending None None Authorized None kim Expired Poll true\n":
            sys.exit(f"consumer {mode} result differs")

    traces = work / "traces"
    traces.mkdir()
    run("quint-check", [".raven/raven", "quint", "check", MODEL])
    run("quint-runs", ["quint", "test", MODEL, "--main=device_auth", "--match=_run$", "--backend", "rust",
                       "--seed=12345", "--out-itf", f"{traces}/{{test}}.itf.json"])
    run("quint-invariant", ["quint", "run", MODEL, "--main=device_auth", "--invariant=safe", "--max-samples=5000",
                            "--max-steps=30", "--seed=12345", "--backend", "rust", "--verbosity=1"])
    witnesses = [traces / f"{name}_run.itf.json" for name in RUNS]
    if sorted(traces.glob("*.itf.json")) != sorted(witnesses):
        sys.exit("witness traces differ from the required set")

    replay = work / "replay"
    run("replay-build", ["odin", "build", f"{TESTS}/replay", *check_modes.plain(), "-vet", f"-out:{replay}"])
    run("replay", [replay, *witnesses])

    for name, (old, new, witness, row) in MUTANTS.items() if faults else ():
        tree = work / f"mutant-{name}"
        (tree / PACKAGE).mkdir(parents=True)
        (tree / TESTS / "replay").mkdir(parents=True)
        for path in (ROOT / PACKAGE).glob("*.odin"):
            if not path.name.endswith("_test.odin"):
                shutil.copyfile(path, tree / PACKAGE / path.name)
        shutil.copyfile(ROOT / TESTS / "replay/main.odin", tree / TESTS / "replay/main.odin")
        source = tree / PACKAGE / "webdevice.odin"
        text = source.read_text()
        if text.count(old) != 1:
            sys.exit(f"mutant {name} no longer names one production decision")
        source.write_text(text.replace(old, new))
        exe = work / f"replay-{name}"
        run(f"mutant-build-{name}", ["odin", "build", tree / TESTS / "replay", *check_modes.plain(), f"-out:{exe}"])
        trace = traces / f"{witness}_run.itf.json"
        output = run(f"mutant-{name}", [exe, trace], fails=True)
        if f"MISMATCH {trace} row {row} field " not in output:
            sys.exit(f"mutant {name} did not diverge at row {row}")

    approve = work / "approve"
    run("approve-build", ["odin", "build", f"{TESTS}/approve", *check_modes.plain(), "-vet", f"-out:{approve}"])
    binaries = []
    for mode, option in MODES.items():
        (work / mode).mkdir()
        run(f"noko-{mode}", ["odin", "build", "odin/cmd/noko", "-vet",
                             "-vet-packages:main,webcli,webhost,localweb,webdevice,devicelocal", option,
                             f"-out:{work}/{mode}/noko"])
        binaries.append(work / mode / "noko")
    if len(binaries) != len(MODES):
        sys.exit("every selected build is required")
    fixtures = work / "http"
    fixtures.mkdir(mode=0o700)
    print(run("loopback", ["python", "-B", f"{TESTS}/check.py", fixtures, approve, *binaries]), end="")
    print("web-auth-device gate ok; logs", logs)


if __name__ == "__main__":
    main()
