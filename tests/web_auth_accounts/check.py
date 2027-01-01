#!/usr/bin/env python3
"""Gate for passkey account routes and credential revocation
(docs/migration/noko-legacy-web-auth-accounts.md), run by
`verify:web-auth-accounts`.

Run through `.raven/raven builds run` so RAVEN_RUN_DIR names private scratch.
Stages: package boundaries, Lean proof, counted native tests in debug and
speed, Quint witnesses and invariant, production replay with built mutants,
and the real debug and speed noko over owned loopback. Standard library only.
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
TESTS = "tests/web_auth_accounts"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
MODEL = "odin/webauth/model.qnt"
PROOF = "odin/webauth/proofs/AccountAuth.lean"
MODES = check_modes.select(("none", "speed"))
SEED = "12345"
SUITES = {
    "odin/webauth": ["ceremonies_are_single_use_and_expire_at_the_boundary",
                     "starts_and_pending_ceremonies_are_bounded",
                     "decisions_and_error_statuses_are_exact",
                     "encodings_are_canonical_and_cbor_is_bounded"],
    "odin/webauth/local": ["lifecycle_persists_expires_and_honors_revocation"],
    f"{TESTS}/ceremony": ["synthetic_registration_and_assertion_verify_for_both_algorithms"],
    f"{TESTS}/routes": ["account_routes_need_method_origin_and_json", "session_cookies_are_strict"],
}
RUNS = ["replayedCeremony", "expiryBoundary", "revokedCredential", "disabledUser", "sessionCapacity",
        "counterStall", "startRate", "pendingCapacity"]
# name -> (production text, mutated text, witness that must diverge)
MUTANTS = {
    "reusable_ceremony": ("\t\tunordered_remove(&runtime.pending, i)\n\t\tif now >= found.expires_at",
                          "\t\tif now >= found.expires_at", "replayedCeremony"),
    "inclusive_expiry": ("if now >= found.expires_at {return {}, .Expired}",
                         "if now > found.expires_at {return {}, .Expired}", "expiryBoundary"),
    "revoked_admitted": ("cred_exists && !cred_revoked {return .None}",
                         "cred_exists && (cred_revoked || !cred_revoked) {return .None}", "revokedCredential"),
}


def main():
    faults = fault_controls.wanted("verify:web-auth-accounts", [
        (name, "odin/webauth/policy.odin", old) for name, (old, *_) in MUTANTS.items()
    ])
    if not os.environ.get("RAVEN_RUN_DIR"):
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    os.chdir(ROOT)
    run_dir = Path(os.environ["RAVEN_RUN_DIR"]).resolve(strict=True)
    work = Path(tempfile.mkdtemp(prefix="web-auth.", dir=run_dir))
    tmp = work / "tmp"
    tmp.mkdir(mode=0o700)
    os.environ.update(TMPDIR=str(tmp), TMP=str(tmp), TEMP=str(tmp))
    logs = Path(tempfile.mkdtemp(prefix="web-auth-accounts-logs.", dir=ROOT / ".raven"))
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

    deps("webauth", "odin/webauth", require=["odin/authusers"],
         forbid=["odin/webauth/local", "odin/authusers/local", "odin/webhost", "odin/webcli", "odin/cmd", "vendor"])
    deps("webauth-local", "odin/webauth/local", require=["odin/webauth", "odin/authusers/local"],
         forbid=["odin/webhost", "odin/webcli", "odin/cmd"])
    deps("localweb", "odin/localweb", forbid=["odin/webauth", "odin/authusers", "odin/webhost", "vendor"])
    deps("webhost", "odin/webhost", require=["odin/webauth", "odin/webauth/local"], forbid=["odin/webcli", "odin/cmd"])
    deps("webcli", "odin/webcli", require=["odin/webhost"], forbid=["odin/cmd"])
    deps("cmd", "odin/cmd/noko", require=["odin/webcli", "odin/webauth/local", "odin/authcli"])
    deps("replay", "odin/webauth/replay", require=["odin/webauth"], forbid=["odin/webauth/local", "vendor"])

    run("lean", [".raven/raven", "lean", "prove", PROOF])
    proof = re.sub(r"/-.*?-/", "", (ROOT / PROOF).read_text(), flags=re.S)
    proof = re.sub(r"--[^\n]*", "", proof)
    for hole in ("sorry", "admit", "axiom", "native_decide", "unsafe", "implemented_by", "extern"):
        if re.search(rf"\b{hole}\b", proof):
            sys.exit(f"proof mentions {hole}")

    for package, names in SUITES.items():
        sources = "".join(p.read_text() for p in (ROOT / package).glob("*_test.odin"))
        declared = re.findall(r"^@\(test\)\n(\w+) ::", sources, re.M)
        if sorted(declared) != sorted(names):
            sys.exit(f"test list of {package} differs from its sources")
        for mode in MODES:
            label = package.replace("/", "-")
            flags = ["-vet", f"-o:{mode}", "-define:ODIN_TEST_THREADS=1",
                     "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", f"-out:{work}/{label}-{mode}"]
            if package == "odin/webauth/local":
                fixtures = work / f"fixtures-{mode}"
                fixtures.mkdir(mode=0o700)
                flags.append(f"-define:WEB_AUTH_TEST_ROOT={fixtures}")
            text = run(f"test-{label}-{mode}", ["odin", "test", package, *flags])
            if not re.search(rf"Finished {len(names)} tests?\b", text):
                sys.exit(f"{package} {mode} did not finish {len(names)} tests")

    traces = work / "traces"
    traces.mkdir()
    run("quint-check", [".raven/raven", "quint", "check", MODEL])
    run("quint-runs", ["quint", "test", MODEL, "--main=model", "--match=_run$", "--backend", "rust",
                       f"--seed={SEED}", "--out-itf", f"{traces}/{{test}}.itf.json"])
    run("quint-invariant", ["quint", "run", MODEL, "--main=model", "--invariant=safe", "--max-samples=2000",
                            "--max-steps=30", f"--seed={SEED}", "--backend", "rust", "--verbosity=1"])
    witnesses = [traces / f"{name}_run.itf.json" for name in RUNS]
    if sorted(traces.glob("*.itf.json")) != sorted(witnesses):
        sys.exit("witness traces differ from the required set")
    replay = work / "replay"
    run("replay-build", ["odin", "build", "odin/webauth/replay", *check_modes.plain(), "-vet", f"-out:{replay}"])
    run("replay", [replay, *witnesses])

    for name, (old, new, witness) in MUTANTS.items() if faults else ():
        tree = work / f"mutant-{name}" / "odin"
        shutil.copytree(ROOT / "odin/authusers", tree / "authusers",
                        ignore=shutil.ignore_patterns("*_test.odin", "local", "replay", "proofs"))
        shutil.copytree(ROOT / "odin/webauth", tree / "webauth",
                        ignore=shutil.ignore_patterns("*_test.odin", "local", "proofs"))
        source = tree / "webauth" / "policy.odin"
        text = source.read_text()
        if text.count(old) != 1:
            sys.exit(f"mutant {name} no longer names one production decision")
        source.write_text(text.replace(old, new))
        exe = work / f"replay-{name}"
        run(f"mutant-build-{name}", ["odin", "build", tree / "webauth/replay", *check_modes.plain(), f"-out:{exe}"])
        output = run(f"mutant-{name}", [exe, traces / f"{witness}_run.itf.json"], fails=True)
        if "MISMATCH" not in output:
            sys.exit(f"mutant {name} failed without a divergence")
    run("replay-restored", [replay, *witnesses])

    signer = work / "signer"
    run("signer-build", ["odin", "build", f"{TESTS}/signer", *check_modes.plain(), "-vet", f"-out:{signer}"])
    binaries = []
    for mode in MODES:
        binary = work / f"noko-{mode}"
        run(f"noko-build-{mode}", ["odin", "build", "odin/cmd/noko", "-vet",
                                   "-vet-packages:main,authcli,authusers,authlocal,strictjson,webauth,weblocal",
                                   f"-o:{mode}", f"-out:{binary}"])
        binaries.append(binary)
    cases = work / "e2e"
    cases.mkdir(mode=0o700)
    run("e2e", ["python", "-B", f"{TESTS}/e2e.py", cases, signer, *binaries])
    print(f"web auth accounts gate ok, {counter[0]} stages", flush=True)


if __name__ == "__main__":
    main()
