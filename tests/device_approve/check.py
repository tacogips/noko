#!/usr/bin/env python3
"""Gate for administrator approval of waiting devices, run by
`verify:device-approve` (docs/migration/noko-device-approve.md).

Stages: package boundaries, counted native tests with fatal bad memory, the
Quint model with its witnesses, invariant and control, production replay of the
witnesses, five source mutation controls, and the real noko serve and noko auth
over loopback. Independent stages run with at most three workers. Every child is
a foreground command with a complete log. TMPDIR must be private to the run.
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
import fault_controls  # noqa: E402
from sources import scratch_tree  # noqa: E402

TESTS = "tests/device_approve"
SUITE = f"{TESTS}/suite"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
MODEL = "odin/webdevice/session.qnt"
SEED = "12345"
TIMEOUT = 1800
WORKERS = 3
TEST_COUNT = 12
RUNS = ["signIn", "refused", "revokedEarly", "revokedLate", "disabledEarly", "disabledLate", "lost", "lostUnseen"]
MODEL_CONTROL = ('(device == "approved" or device == "used")', '(device == "approved")')
# name -> (file, production text, mutated text, test that must fail)
MUTANTS = {
    "capacity_uses_up": (
        "odin/webdevice/webdevice.odin",
        "case .Capacity: return .Authorized, false",
        "case .Capacity: return .Consumed, false",
        "a_full_session_table_keeps_the_approval"),
    "used_stays_signed_in": (
        "odin/webdevice/webdevice.odin",
        "return .Consumed, true, .None",
        "return .Consumed, false, .None",
        "withdrawal_works_in_every_state"),
    "poll_ignores_user": (
        "odin/webauth/local/device_darwin.odin",
        "case .Missing, .Disabled: return .Unauthorized",
        "case .Disabled: case .Missing: return .Unauthorized",
        "a_disabled_user_cannot_finish"),
    "session_ignores_device": (
        "odin/webauth/local/service_darwin.odin",
        "if current {found, active",
        "if current || !current {found, active",
        "withdrawal_works_in_every_state"),
    "sessions_pile_up": (
        "odin/webauth/local/device_darwin.odin",
        "DELETE FROM web_auth_sessions WHERE cred_id=?1",
        "DELETE FROM web_auth_sessions WHERE cred_id=?1 AND expires_at<0",
        "a_lost_exchange_can_be_repeated"),
    "missing_device_buffer": (
        "odin/webdevice/local/admin_darwin.odin",
        "if alloc_err != nil || len(buffer) != limit",
        "if alloc_err != nil",
        "failed_allocations_leave_no_transaction"),
    "missing_auth_arena": (
        "odin/authusers/local/store_darwin.odin",
        "if err != nil || len(buffer) != ARENA_BYTES",
        "if err != nil",
        "failed_allocations_leave_no_transaction"),
}
# entry, required, forbidden
BOUNDARIES = [
    ("odin/webdevice", [], ["odin/webdevice/local", "odin/authusers", "odin/webhost", "odin/cmd", "vendor"]),
    ("odin/webdevice/local", ["odin/webdevice"], ["odin/webauth", "odin/authusers", "odin/webhost", "odin/cmd"]),
    ("odin/webauth/local", ["odin/webauth", "odin/authusers/local"], ["odin/webdevice", "odin/webhost", "odin/cmd"]),
    ("odin/authcli", ["odin/webdevice", "odin/webdevice/local", "odin/authusers/local"],
     ["odin/webauth", "odin/webhost", "odin/webcli", "odin/cmd"]),
    ("odin/webhost", ["odin/webdevice/local", "odin/webauth/local"], ["odin/webcli", "odin/cmd"]),
    ("odin/cmd/noko", ["odin/authcli", "odin/webhost"], []),
]


from poll_trace import EDITS as POLL_TRACE_EDITS


class Failed(Exception):
    pass


def main():
    faults = fault_controls.wanted("verify:device-approve", [
        ("model violation", MODEL, MODEL_CONTROL[0]),
        *((name, file, old) for name, (file, old, *_) in MUTANTS.items()),
    ])
    os.chdir(ROOT)
    work = Path(tempfile.mkdtemp(prefix="device-approve.")).resolve(strict=True)
    (ROOT / ".raven").mkdir(exist_ok=True)
    logs = Path(tempfile.mkdtemp(prefix="device-approve-logs.", dir=ROOT / ".raven"))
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

    def build_suite(label, source, flags):
        fixtures = folder(f"fixtures-{label}")
        binary = work / f"suite-{label}"
        run(f"suite-build-{label}", [
            "odin", "build", source, "-build-mode:test", "-vet", *flags,
            f"-define:DEVICE_APPROVE_TEST_ROOT={fixtures}", "-define:ODIN_TEST_THREADS=1",
            "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", f"-out:{binary}"])
        return binary

    def suite(mode, label=None):
        declared = re.findall(r"^@\(test\)\n(\w+) ::", (ROOT / SUITE / "suite_test.odin").read_text(), re.M)
        if len(declared) != TEST_COUNT:
            raise Failed(f"the suite declares {len(declared)} tests, expected {TEST_COUNT}")
        label = label or mode
        binary = build_suite(label, SUITE, [f"-o:{mode}"])
        text = run(f"suite-{label}", [binary])
        if not re.search(rf"Finished {TEST_COUNT} tests\b", text):
            raise Failed(f"the {label} suite did not finish {TEST_COUNT} tests")

    def mutant(name):
        rel, old, new, test = MUTANTS[name]
        tree = scratch_tree(work / f"tree-{name}", [(rel, old, new)], extra=(TESTS,))
        # A build failure is fatal here, never a rejection of the mutant.
        binary = build_suite(name, tree / SUITE, check_modes.plain())
        text = run(f"mutant-{name}", [binary, f"-tests:{test}"], fails=True)
        if not re.search(r"Finished 1 test\b", text) or test not in text:
            raise Failed(f"mutant {name} did not fail in {test}")
        if name == "missing_auth_arena" and re.search(
                r"files_darwin\.odin:\d+:read_store\(\)\] panic: Allocation on uninitialized Arena allocator\.", text):
            return
        allocation_assertions = {
            "missing_device_buffer": "device list allocation must return Store_Unavailable",
            "missing_auth_arena": "session allocation must return Unavailable",
        }
        if name in allocation_assertions and allocation_assertions[name] not in text:
            raise Failed(f"mutant {name} missed its allocation assertion")

    def model():
        traces = folder("traces")
        run("quint-check", [".raven/raven", "quint", "check", MODEL])
        run("quint-runs", ["quint", "test", MODEL, "--main=device_session", "--match=_run$", "--backend", "rust",
                           f"--seed={SEED}", "--out-itf", f"{traces}/{{test}}.itf.json"])
        explore = ["--main=device_session", "--invariant=safe", "--max-samples=20000", "--max-steps=30",
                   f"--seed={SEED}", "--backend", "rust", "--verbosity=1"]
        run("quint-invariant", ["quint", "run", MODEL, *explore])
        if faults:
            text = (ROOT / MODEL).read_text()
            old, new = MODEL_CONTROL
            if text.count(old) != 1:
                raise Failed("the model control no longer names one decision")
            control = folder("model-control") / "session.qnt"
            control.write_text(text.replace(old, new))
            if "violation" not in run("quint-control", ["quint", "run", control, *explore], fails=True).lower():
                raise Failed("the model control failed without a violation")
        witnesses = [traces / f"{name}_run.itf.json" for name in RUNS]
        if sorted(traces.glob("*.itf.json")) != sorted(witnesses):
            raise Failed("witness traces differ from the required set")
        replay = work / "replay"
        run("replay-build", ["odin", "build", f"{TESTS}/replay", *check_modes.plain(), "-vet", f"-out:{replay}"])
        text = run("replay", [replay, folder("replay-stores"), *witnesses])
        if f"replayed {len(RUNS)} traces" not in text:
            raise Failed("replay did not cover every witness")

    def journey():
        binaries = []
        for mode in modes:
            binary = work / f"noko-{mode}"
            run(f"noko-build-{mode}", [
                "odin", "build", "odin/cmd/noko", "-vet",
                "-vet-packages:main,authcli,authlocal,webhost,webdevice,devicelocal,weblocal",
                f"-o:{mode}", f"-out:{binary}"])
            binaries.append(binary)
        traced = work / "noko-traced"
        tree = scratch_tree(work / "poll-listener", POLL_TRACE_EDITS)
        run("listener-build", ["odin", "build", tree / "odin/cmd/noko", "-vet",
                               *check_modes.plain(), f"-out:{traced}"])
        run("journey", ["python", "-B", f"{TESTS}/journey.py", folder("journey"), traced, logs, *binaries])

    jobs = [boundaries, model, *[lambda mode=mode: suite(mode) for mode in modes],
            *([lambda name=name: mutant(name) for name in MUTANTS] if faults else []), journey]
    failures = []
    with ThreadPoolExecutor(max_workers=WORKERS) as pool:
        for future in [pool.submit(job) for job in jobs]:
            try:
                future.result()
            except (Failed, SystemExit, OSError, subprocess.TimeoutExpired) as error:
                failures.append(str(error))
    for mode in modes:
        try:
            suite(mode, f"restored-{mode}")
        except (Failed, SystemExit, OSError, subprocess.TimeoutExpired) as error:
            failures.append(str(error))
    if failures:
        sys.exit("device-approve gate failed: " + "; ".join(failures))
    print(f"device-approve gate ok, {check_modes.describe(modes)}; logs {logs}", flush=True)


if __name__ == "__main__":
    main()
