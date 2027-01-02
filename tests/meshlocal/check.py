"""Gate for local mesh administration (odin/meshrules, meshstore, meshcli).

Package and dispatch boundaries, Lean theorems, checked unit and native store
tests with fatal bad memory in debug and speed modes, real debug and -o:speed
noko children, an external consumer, a private access probe, the Quint model
with named witnesses and seeded traces, production replay and six source
mutants in an isolated copy. Run through `raven builds run` so RAVEN_RUN_DIR
names private scratch. Logs stay under .raven. A missing tool, witness, test
count or proof is a failure. No network, provider or user data.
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
TESTS = ROOT / "tests/meshlocal"
MODEL = TESTS / "model.qnt"
PROOF = ROOT / "odin/meshrules/proofs/MeshRules.lean"
WITNESSES = ["initRefusalTest", "missingStoreTest", "conflictTest", "sameEnvTest", "scopedRemoveTest",
             "thresholdTest", "faultTest", "resetTest", "isolationTest"]
SEEDS = range(1, 21)
STEPS = 40
# Test procedure counts. The store adds FAULT_TESTS when faults are compiled in.
UNIT = {"meshrules": 6, "meshstore": 19}
FAULT_TESTS = 4
# name: (source, old text, new text, witness that must diverge)
MUTANTS = {
    "reset-bypass": ("odin/meshrules/meshrules.odin",
                     "\t\tif !f.same_env {\n\t\t\treturn {refusal = .Env_Change}\n\t\t}\n", "", "initRefusalTest"),
    "alias-acceptance": ("odin/meshrules/meshrules.odin",
                         "\tcase f.peer_id_taken:\n\t\treturn {refusal = .Peer_Id_Conflict}\n", "", "conflictTest"),
    "extra-deletion": ("odin/meshstore/store_darwin.odin",
                       "\"DELETE FROM telemetry_cache WHERE env=?1\",",
                       "\"DELETE FROM telemetry_cache WHERE env=?1 OR 1=1\",", "scopedRemoveTest"),
    "partial-commit": ("odin/meshstore/store_darwin.odin",
                       "\t\tfor sql in statements {\n\t\t\tchange(c.db, sql) or_return\n\t\t}\n",
                       "\t\tfor sql in statements {\n\t\t\tchange(c.db, sql) or_return\n\t\t}\n"
                       "\t\texec(c.db, \"COMMIT\") or_return\n\t\texec(c.db, \"BEGIN IMMEDIATE\") or_return\n",
                       "faultTest"),
    "history-kept": ("odin/meshstore/store_darwin.odin",
                     "\t\tretire_tasks(c.db) or_return\n", "", "isolationTest"),
    "inclusive-threshold": ("odin/meshrules/meshrules.odin", "if age < ONLINE_BELOW_MS {",
                            "if age <= ONLINE_BELOW_MS {", "thresholdTest"),
}


def require(ok, detail):
    if not ok:
        raise ValueError(detail)


def main():
    faults = fault_controls.wanted("verify:mesh-local", [
        (name, ROOT / source, old) for name, (source, old, *_) in MUTANTS.items()
    ])
    os.chdir(ROOT)
    require(os.environ.get("RAVEN_RUN_DIR"), "run through .raven/raven builds run")
    scratch = Path(os.environ["RAVEN_RUN_DIR"]).resolve()
    raven = ROOT / ".raven/raven"
    archive = ROOT / "vendor/hako/lib/libhako_sqlite.a"
    for prerequisite in (raven, archive):
        require(prerequisite.exists(), f"missing prerequisite {prerequisite}")
    evidence = Path(tempfile.mkdtemp(prefix="meshlocal-check.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="meshlocal.", dir=scratch))
    (work / "tmp").mkdir(mode=0o700)
    env = dict(os.environ, RAVEN_RUN_DIR=str(work), TMPDIR=str(work / "tmp"), TMP=str(work / "tmp"),
               TEMP=str(work / "tmp"))
    print("evidence", evidence.relative_to(ROOT), flush=True)

    def run(name, argv, expect_fail=False, cwd=ROOT):
        log = evidence / (name + ".log")
        with log.open("x") as output:
            result = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT, env=env,
                                    cwd=cwd, stdin=subprocess.DEVNULL, timeout=3600)
        print(name, "exit", result.returncode, "log", log.relative_to(ROOT),
              "(expected failure)" if expect_fail else "", flush=True)
        text = log.read_text(errors="replace")
        require((result.returncode != 0) == expect_fail, f"{name}: exit {result.returncode}\n{text[-3000:]}")
        return text

    boundaries(run)

    code = "\n".join(line.split("--")[0] for line in PROOF.read_text().splitlines())
    require(not re.search(r"\b(sorry|admit|axiom|native_decide)\b", code), "proof has a hole or a new axiom")
    for theorem in ("age_exact", "online_iff", "suspected_iff", "offline_iff", "changed_identity_refuses",
                    "refusal_preserves", "replacement_idempotent",
                    "active_work_refuses_reset"):
        require("theorem " + theorem in code, "missing theorem " + theorem)
    run("lean", [raven, "lean", "prove", PROOF])

    for mode in check_modes.select(("none", "speed")):
        for package, count in UNIT.items():
            variants = [("", count, [])]
            if package == "meshstore":
                variants.append(("-faults", count + FAULT_TESTS, ["-define:MESH_FAULTS=true"]))
            for suffix, expected, extra in variants:
                name = f"unit-{package}-{mode}{suffix}"
                text = run(name, ["odin", "test", ROOT / "odin" / package, "-vet", f"-o:{mode}",
                                  "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
                                  *extra, f"-out:{work / name}"])
                found = re.search(r"Finished (\d+) tests?", text)
                require(found and int(found.group(1)) == expected, f"{name}: expected {expected} tests")

    # Real executables, then an external consumer of the public readers.
    for mode, flags in check_modes.select((("debug", ["-debug"]), ("speed", ["-o:speed"]))):
        noko = work / f"noko-{mode}"
        run(f"build-noko-{mode}", ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", "odin/cmd/noko", "-vet",
                                   "-vet-packages:main,meshcli,meshstore,meshrules", *flags, f"-out:{noko}"])
        consumer = work / f"consumer-{mode}"
        run(f"build-consumer-{mode}", ["odin", "build", TESTS / "consumer", "-vet", *flags, f"-out:{consumer}"])
        cli = work / f"cli-{mode}"
        cli.mkdir(mode=0o700)
        text = run(f"cli-{mode}", [sys.executable, "-B", TESTS / "cli_check.py", noko, consumer, cli])
        require("mesh CLI checks ok (5 groups)" in text, "CLI checks did not finish")

    text = run("negative-private-open", ["odin", "check", TESTS / "negative/private_open.odin", "-file"],
               expect_fail=True)
    require("open_conn" in text, "private access failed for the wrong reason")

    run("quint-check", [raven, "quint", "check", MODEL])
    traces_dir = evidence / "traces"
    traces_dir.mkdir()
    run("quint-witnesses", ["quint", "test", MODEL, "--main=meshlocal", "--match", "Test$", "--backend", "rust",
                            "--seed=12345", "--out-itf", f"{traces_dir}/{{test}}.itf.json"])
    witnesses = {p.name[: -len(".itf.json")]: p for p in traces_dir.glob("*.itf.json")}
    require(sorted(witnesses) == sorted(WITNESSES), f"witness traces {sorted(witnesses)}")
    traces = [witnesses[name] for name in WITNESSES]
    for seed in SEEDS:
        target = evidence / f"seed-{seed}.itf.json"
        run(f"quint-seed-{seed}", ["quint", "run", MODEL, "--main=meshlocal", "--invariant=safe", "--backend", "rust",
                                   "--max-samples=1", f"--max-steps={STEPS}", f"--seed={seed}", "--out-itf", target])
        require(target.is_file(), f"missing trace for seed {seed}")
        traces.append(target)

    def replay(name, source, flags):
        binary = work / name
        run("build-" + name, ["odin", "build", source, "-vet", "-vet-packages:main,meshstore,meshrules",
                              "-define:MESH_FAULTS=true", *flags, f"-out:{binary}"])
        return binary

    clean = f"Replayed {len(traces)} traces (meshlocal) leaks=0 bad_frees=0"
    for mode, flags in check_modes.select((("debug", ["-debug"]), ("speed", ["-o:speed"]))):
        binary = replay(f"replay-{mode}", TESTS / "replay", flags)
        require(clean in run(f"replay-{mode}", [binary, *traces]).splitlines(), "incomplete replay")

    # Mutants change a private copy. The unmodified copy must pass first.
    stage = work / "stage"
    for relative in ("odin/meshrules", "odin/meshstore", "odin/sqlitefile", "tests/meshlocal/replay", "vendor/raven/quint-odin"):
        (stage / relative).mkdir(parents=True)
        for source in (ROOT / relative).glob("*.odin"):
            if not source.name.endswith("_test.odin"):
                shutil.copyfile(source, stage / relative / source.name)
    (stage / "vendor/hako/lib").mkdir(parents=True)
    shutil.copyfile(archive, stage / "vendor/hako/lib/libhako_sqlite.a")
    baseline = replay("stage-baseline", stage / "tests/meshlocal/replay", check_modes.plain())
    run("stage-baseline", [baseline, *traces])
    for name, (source, old, new, witness) in MUTANTS.items() if faults else ():
        path = stage / source
        original = path.read_text()
        require(original.count(old) == 1, f"mutant {name} does not apply exactly once")
        path.write_text(original.replace(old, new))
        binary = replay("mutant-" + name, stage / "tests/meshlocal/replay", check_modes.plain())
        path.write_text(original)
        text = run("mutant-" + name, [binary, witnesses[witness]], expect_fail=True)
        require("kind STATE_MISMATCH" in text, f"mutant {name} failed for the wrong reason")
    restored = replay("stage-restored", stage / "tests/meshlocal/replay", check_modes.plain())
    require(clean in run("stage-restored", [restored, *traces]).splitlines(), "restored copy did not replay")
    print("mesh local check passed", evidence.relative_to(ROOT))


def boundaries(run):
    deps = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
    outside = ["odin/cmd", "odin/aicli", "odin/adapter", "odin/operator", "odin/flowapi", "odin/flowrun",
               "odin/runhost", "odin/workerhost", "odin/httpturns", "vendor/miko", "vendor/odin-http-client"]

    def forbid(*paths):
        return [a for p in paths for a in ("--forbid", p)]

    run("deps-rules", [sys.executable, "-B", deps, "odin/meshrules",
                       *forbid("odin/meshstore", "odin/meshcli", "vendor/hako", "tests", *outside)])
    run("deps-store", [sys.executable, "-B", deps, "odin/meshstore", "--require", "odin/meshrules",
                       *forbid("odin/meshcli", "tests", *outside)])
    run("deps-cli", [sys.executable, "-B", deps, "odin/meshcli", "--require", "odin/meshstore",
                     "--require", "odin/meshrules", *forbid("tests", *outside)])
    run("deps-consumer", [sys.executable, "-B", deps, "tests/meshlocal/consumer", "--require", "odin/meshstore",
                          *forbid("odin/meshcli", *outside)])

    for package in ("meshrules", "meshstore", "meshcli"):
        for source in sorted((ROOT / "odin" / package).glob("*.odin")):
            if source.name.endswith("_test.odin"):
                continue
            text = source.read_text()
            for word in ("core:net", "core:os", "nodekey:", "peer-test", "synthetic", "/tmp", "/Users", "/Volumes"):
                require(word not in text, f"{source.name} mentions {word}")
            if package == "meshrules":
                for word in ("foreign", "core:time", "core:sys"):
                    require(word not in text, f"{source.name} mentions {word}")

    main_path = "odin/cmd/noko/main.odin"
    current = (ROOT / main_path).read_text().splitlines()
    before = subprocess.run(["git", "show", "HEAD:" + main_path], cwd=ROOT, capture_output=True, text=True,
                            check=True).stdout.splitlines()
    remaining = iter(current)
    require(all(line in remaining for line in before), "an earlier dispatch line changed or moved")
    text = "\n".join(current)
    require(text.count('args[1] == "mesh"') == 1 and text.count("meshcli.process_main(args[2:])") == 1,
            "exactly one exact mesh route")
    require(text.index("meshcli.process_main") < text.index("aicli.process_main(args)"), "mesh must precede the fallback")


if __name__ == "__main__":
    try:
        main()
    except ValueError as error:
        print(error, file=sys.stderr)
        sys.exit(1)
