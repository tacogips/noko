#!/usr/bin/env python3
"""Gate for the RC4 single-shot ownership transfer in odin/eventstore.

Run through `.raven/raven builds run -- python -B tests/claim_transfer/check.py`
so RAVEN_RUN_DIR names private scratch. Stages: package boundaries and public
import probes, Lean proof, checked and speed native tests, Quint check, named
witnesses, invariant and seeded simulation, production decision replay with six
targeted mutants, then real client, fault client and noko binaries in debug and
speed with the pinned SQLite link check. Standard library only.
"""
import atexit
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
TESTS = ROOT / "tests" / "claim_transfer"
PKG = ROOT / "odin" / "eventstore"
POLICY = PKG / "policy"
sys.path.insert(0, str(ROOT / "scripts"))
sys.path.insert(0, str(ROOT / "odin" / "catalog"))
from noko_simulation import run_dir, simulation_dir  # noqa: E402
import check_link  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
os.chdir(ROOT)


def private_run_dir():
    """A private 0700 run directory whose ancestors no other user can write."""
    user_tmp = subprocess.run(["getconf", "DARWIN_USER_TEMP_DIR"], check=True, stdout=subprocess.PIPE,
                              stdin=subprocess.DEVNULL, timeout=30).stdout.decode().strip()
    env = dict(os.environ, ODIN_BUILD_ROOT=os.path.join(os.path.realpath(user_tmp), "odin"))
    root = subprocess.run(["python3", "-B", str(ROOT / "scripts" / "odin_paths.py")], check=True, env=env, cwd=ROOT,
                          stdout=subprocess.PIPE, stdin=subprocess.DEVNULL, timeout=60).stdout.decode().strip()
    path = Path(tempfile.mkdtemp(prefix="run.", dir=root)).resolve()
    os.chmod(path, 0o700)
    atexit.register(shutil.rmtree, path, True)
    return path


RUN = run_dir(ROOT) / "claim-transfer-check"
RUN.mkdir()
PRIVATE = private_run_dir()
CHILD_ENV = dict(os.environ, TMPDIR=str(PRIVATE), TMP=str(PRIVATE), TEMP=str(PRIVATE))
# Only the built binaries get a private HOME. The pinned tools keep theirs.
(PRIVATE / "home").mkdir(mode=0o700)
ATTR = "-custom-attribute:raven_checked,raven_wrap"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
FAILURES = []
COUNTER = [0]


def run(label, cmd, expect=(0,), timeout=1800):
    COUNTER[0] += 1
    log = RUN / f"{COUNTER[0]:02d}-{label}.log"
    cmd = [str(c) for c in cmd]
    started = time.monotonic()
    try:
        p = subprocess.run(cmd, cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                           timeout=timeout, env=CHILD_ENV)
        code, out = p.returncode, p.stdout
    except subprocess.TimeoutExpired as e:
        code, out = -9, (e.stdout or b"") + b"\nTIMEOUT\n"
    log.write_bytes(b"$ " + " ".join(cmd).encode() + b"\n" + out + f"\n[exit {code}]\n".encode())
    ok = code in expect
    text = out.decode("utf-8", "replace")
    print(f"{'ok  ' if ok else 'FAIL'} {label}: exit {code} in {time.monotonic() - started:.1f}s log: {log}", flush=True)
    if not ok:
        print(text[-4000:], flush=True)
        FAILURES.append(f"{label}: exit {code}, log {log}")
    return ok, text


def require(cond, what):
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return cond


# 1. Boundaries. The policy package reaches no storage, provider, UI or network.
run("deps-policy", ["python", "-B", DEPS, "odin/eventstore/policy", "--forbid", "odin/cmd",
                    "--forbid", "odin/runhost", "--forbid", "odin/runstore", "--forbid", "odin/tui", "--forbid", "vendor"])
run("deps-store", ["python", "-B", DEPS, "odin/eventstore", "--require", "odin/eventstore/policy", "--forbid", "odin/cmd",
                   "--forbid", "odin/runhost", "--forbid", "odin/runstore", "--forbid", "odin/adapter",
                   "--forbid", "odin/tui", "--forbid", "vendor/miko"])
run("deps-client", ["python", "-B", DEPS, "tests/claim_transfer/client", "--require", "odin/eventstore",
                    "--forbid", "odin/runhost", "--forbid", "odin/runstore", "--forbid", "odin/cmd", "--forbid", "vendor/miko"])
IMPORT = re.compile(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', re.M)
for source in sorted(POLICY.glob("*.odin")):
    for imp in IMPORT.findall(source.read_text()):
        require(imp.startswith(("base:", "core:")) and not imp.startswith(("core:os", "core:sys", "core:net")),
                f"policy/{source.name} imports {imp}")

probe = RUN / "probe"
probe.mkdir()
HEAD = f'package main\nimport es "{os.path.relpath(PKG, probe / "x")}"\n'
(probe / "good").mkdir()
PUBLIC = ("claim_store_init", "claim_initialize", "claim_enqueue", "claim_transfer", "claim_dispatch",
          "claim_inspect", "claim_receipt_destroy", "claim_view_destroy")
(probe / "good" / "main.odin").write_text(HEAD + "main :: proc() {\n" + "".join(f"\t_ = es.{n}\n" for n in PUBLIC) + "}\n")
run("probe-public", ["odin", "check", probe / "good", "-vet", "-no-entry-point"])
for name in ("claim_open", "claim_attach", "claim_fault", "claim_write", "Claim_Txn", "CLAIM_SCHEMA", "sql_write"):
    d = probe / f"bad_{name}"
    d.mkdir()
    (d / "main.odin").write_text(HEAD + f"main :: proc() {{\n\t_ = es.{name}\n}}\n")
    ok, text = run(f"probe-private-{name}", ["odin", "check", d, "-no-entry-point"], expect=(1,))
    require(not ok or name in text, f"probe for {name} failed for another reason")

# 2. Proof.
proof = POLICY / "proofs" / "ClaimTransfer.lean"
run("lean", [".raven/raven", "lean", "prove", "odin/eventstore/policy/proofs/ClaimTransfer.lean"])
for banned in ("sorry", "axiom", "native_decide", "admit"):
    require(re.search(rf"\b{banned}\b", proof.read_text()) is None, f"ClaimTransfer.lean uses {banned}")

# 3. Native tests in both modes. The whole package runs, so event tests stay covered.
for mode in check_modes.select(("none", "speed")):
    store_root = PRIVATE / f"store-{mode}"
    store_root.mkdir(mode=0o700)
    os.chmod(store_root, 0o700)
    ok, text = run(f"unit-{mode}", ["odin", "test", "odin/eventstore", "-vet", f"-o:{mode}", ATTR,
                                    "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                                    f"-define:EVENTSTORE_TEST_ROOT={store_root}", f"-out:{RUN}/unit-{mode}"])

# 4. Model.
spec = "odin/eventstore/policy/claim.qnt"
traces = RUN / "traces"
traces.mkdir()
run("raven-quint-check", [".raven/raven", "quint", "check", spec])
run("quint-named-runs", ["quint", "test", spec, "--match", "_run$", "--backend", "rust", "--seed=12345",
                         "--out-itf", f"{traces}/{{test}}.itf.json"])
run("quint-invariant", ["quint", "run", spec, "--invariant=safe", "--max-samples=1000", "--max-steps=20",
                        "--seed=12345", "--backend", "rust", "--verbosity=1"])
ok, text = run("raven-simulate", [".raven/raven", "quint", "simulate", spec, "safe", "100", "20", "12345"])
simulated = None
if ok:
    try:
        simulated = simulation_dir(ROOT, text)
    except (ValueError, OSError) as exc:
        require(False, f"simulation validation: {exc}")

# 5. Production decision replay and targeted mutants.
NAMED = ["superseded", "reverse", "delayed", "expiry", "lost", "winner", "overflow", "remote", "refusal"]
MUTANTS = ["drop_fence", "key_by_revision", "retry_lost_ack", "accept_equality", "hide_loser", "local_fallback"]

faults = fault_controls.wanted("verify:claim-transfer", fault_controls.defines(
        "CLAIM_MUTANT", MUTANTS, "tests/claim_transfer/replay"))
VET = ["-vet", "-vet-packages:main,eventstore_policy", ATTR]
run("deps-replay", ["python", "-B", DEPS, "tests/claim_transfer/replay", "--require", "odin/eventstore/policy",
                    "--require", "vendor/raven/quint-odin", "--forbid", "odin/cmd", "--forbid", "odin/runhost"])
exe = RUN / "replay"
built, _ = run("replay-build", ["odin", "build", "tests/claim_transfer/replay", *check_modes.plain(), *VET, f"-out:{exe}"])
if built:
    named = [traces / f"{n}_run.itf.json" for n in NAMED]
    if require(all(p.is_file() for p in named), "a named trace is missing"):
        run("replay-named", [exe, *named])
        for m in MUTANTS if faults else ():
            mexe = RUN / f"replay-{m}"
            mb, _ = run(f"mutant-build-{m}", ["odin", "build", "tests/claim_transfer/replay", *check_modes.plain(), *VET,
                                              f"-define:CLAIM_MUTANT={m}", f"-out:{mexe}"])
            if mb:
                run(f"mutant-rejected-{m}", [mexe, *named], expect=(1,))
        if faults:
            run("replay-named-again", [exe, *named])
    if simulated:
        files = sorted(simulated.glob("*.itf.json"))
        require(len(files) == 100, f"expected 100 simulated traces, found {len(files)}")
        run("replay-simulated", [exe, *files])
    else:
        require(False, "no simulated traces were replayed")

# 6. Real processes: public client, fault client and noko, debug and speed.
for mode, flags in check_modes.select((("debug", ["-debug", "-o:none"]), ("speed", ["-o:speed"]))):
    client = RUN / f"client-{mode}"
    fault = RUN / f"fault-client-{mode}"
    noko = RUN / f"noko-{mode}"
    vet = ["-vet", "-vet-packages:main,eventstore,eventstore_policy"]
    built_all = all([
        run(f"build-client-{mode}", ["odin", "build", "tests/claim_transfer/client", *vet, *flags, f"-out:{client}"])[0],
        run(f"build-fault-client-{mode}", ["odin", "build", "tests/claim_transfer/client", *vet, *flags,
                                           "-define:EVENTSTORE_FAULTS=true", f"-out:{fault}"])[0],
        run(f"build-noko-{mode}", ["odin", "build", "odin/cmd/noko", "-vet", "-vet-packages:main,operator,eventstore",
                                   *flags, ATTR, f"-out:{noko}"])[0],
    ])
    if not require(built_all, f"a {mode} binary failed to build"):
        continue
    for binary in (client, fault, noko):
        try:
            check_link.check(binary, ROOT)
            print(f"ok   link {binary.name}: pinned SQLite, no system library", flush=True)
        except AssertionError as exc:
            require(False, f"link {binary.name}: {exc}")
    run(f"process-{mode}", ["env", f"HOME={PRIVATE / 'home'}", sys.executable, "-B", TESTS / "process.py", client, fault, noko])

if FAILURES:
    print("\nFAILED:", *FAILURES, sep="\n  ")
    sys.exit(1)
print("claim transfer gate ok")
