"""Gate for Drone proposal approval and local Sub node mesh serving.

Package boundaries, Lean theorems, the new unit and native store tests with
fatal bad memory in debug and speed modes, the Quint model with named witnesses
and seeded traces, production replay, three source mutants in an isolated copy
and real debug and -o:speed noko processes. Run through `raven builds run` so
RAVEN_RUN_DIR names private scratch. Logs stay under .raven.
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
sys.path.append(str(Path(__file__).resolve().parents[1]))
import native_tests  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
TESTS = ROOT / "tests/mesh_drone_ops"
MODEL = ROOT / "odin/meshserve/model.qnt"
PROOF = ROOT / "odin/meshserve/proofs/MeshServe.lean"
THEOREMS = ["proposal_unknown_refused", "proposal_already_decided_refused", "proposal_expired_refused",
            "continuation_only_on_approval", "reject_never_enqueues", "serve_uninitialized_refused",
            "serve_main_role_refused", "serve_admitted_implies_sub"]
WITNESSES = ["approveOnceTest", "doubleApproveFailTest", "rejectNoContinuationTest", "unknownAndExpiredTest",
             "serveUninitializedAndMainFailTest", "serveSubLoopbackAndTailscaleTest"]
SEEDS = range(1, 21)
STEPS = 30
# package directory: (test package name, the tests this gate owns)
UNIT = {
    "odin/workboard": ("workboard", ["proposal_resolves_once_and_only_approval_continues",
                                     "proposal_expiry_is_inclusive_and_id_grammar_is_closed"]),
    "odin/workboard/store": ("store", ["stored_approval_resolves_once_with_one_token_and_intent",
                                       "stored_rejection_and_expiry_never_continue",
                                       "absent_and_unsafe_stores_refuse_without_writing"]),
    "odin/workcli": ("workcli", ["approve_grammar_takes_one_id_and_each_option_once",
                                 "approve_command_refuses_with_fixed_text_and_without_a_store",
                                 "every_proposal_error_has_one_closed_report"]),
    "odin/meshcli": ("meshcli", ["serve_without_a_private_root_is_refused_before_storage"]),
    "odin/meshserve": ("meshserve", ["each_serve_fact_alone_refuses_in_the_historical_order",
                                     "only_literal_loopback_binds_and_canonical_bounds_are_admitted",
                                     "request_heads_and_sub_task_bodies_are_bounded",
                                     "launch_runs_only_behind_the_injected_launcher"]),
}
# name: (source, old text, new text, witness that must diverge)
MUTANTS = {
    "double-approval": ("odin/workboard/delegation.odin",
                        "\tif record.status != .Pending {return {err = .Already_Decided, next_status = record.status}}\n",
                        "", "doubleApproveFailTest"),
    "reject-continuation": ("odin/workboard/delegation.odin",
                            "return {next_status = .Rejected, decided_at = now_sec}",
                            "return {next_status = .Rejected, enqueue_continuation = true, decided_at = now_sec}",
                            "rejectNoContinuationTest"),
    "main-role-serve": ("odin/meshserve/admit.odin",
                        "\tif f.role != .Sub {\n\t\treturn .Role_Not_Sub\n\t}\n", "",
                        "serveUninitializedAndMainFailTest"),
}
STAGED = ["odin/workboard", "odin/taskattempt", "odin/meshserve", "odin/meshstore", "odin/meshrules",
          "odin/sqlitefile", "odin/specialistcli", "vendor/raven/quint-odin", "tests/mesh_drone_ops/replay"]


def require(ok, detail):
    if not ok:
        raise ValueError(detail)


def main():
    faults = fault_controls.wanted("verify:mesh-drone-ops", [
        (name, ROOT / source, old) for name, (source, old, *_) in MUTANTS.items()
    ])
    os.chdir(ROOT)
    require(os.environ.get("RAVEN_RUN_DIR"), "run through .raven/raven builds run")
    scratch = Path(os.environ["RAVEN_RUN_DIR"]).resolve()
    raven = ROOT / ".raven/raven"
    archive = ROOT / "vendor/hako/lib/libhako_sqlite.a"
    for prerequisite in (raven, archive):
        require(prerequisite.exists(), f"missing prerequisite {prerequisite}")
    evidence = Path(tempfile.mkdtemp(prefix="mesh-drone-ops-check.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="mesh-drone-ops.", dir=scratch))
    (work / "tmp").mkdir(mode=0o700)
    env = dict(os.environ, RAVEN_RUN_DIR=str(work), TMPDIR=str(work / "tmp"), TMP=str(work / "tmp"),
               TEMP=str(work / "tmp"))
    print("evidence", evidence.relative_to(ROOT), flush=True)

    def run(name, argv, expect_fail=False):
        log = evidence / (name + ".log")
        with log.open("x") as output:
            result = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT, env=env,
                                    cwd=ROOT, stdin=subprocess.DEVNULL, timeout=3600)
        print(name, "exit", result.returncode, "log", log.relative_to(ROOT),
              "(expected failure)" if expect_fail else "", flush=True)
        text = log.read_text(errors="replace")
        require((result.returncode != 0) == expect_fail, f"{name}: exit {result.returncode}\n{text[-3000:]}")
        return text

    boundaries(run)

    code = "\n".join(line.split("--")[0] for line in PROOF.read_text().splitlines())
    require(not re.search(r"\b(sorry|admit|axiom|native_decide)\b", code), "proof has a hole or a new axiom")
    for theorem in THEOREMS:
        require(re.search(r"\btheorem " + theorem + r"\b", code), "missing theorem " + theorem)
    run("lean", [raven, "lean", "prove", PROOF])

    binaries = native_tests.Binaries(work, run)
    for mode in check_modes.select(("none", "speed")):
        for directory, (package, tests) in UNIT.items():
            binaries.select(f"unit-{directory.replace('/', '-')}-{mode}", ROOT / directory,
                            ["-vet", f"-o:{mode}", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                             "-define:ODIN_TEST_THREADS=1"], [f"{package}.{test}" for test in tests])

    run("quint-check", [raven, "quint", "check", MODEL])
    traces_dir = evidence / "traces"
    traces_dir.mkdir()
    run("quint-witnesses", ["quint", "test", MODEL, "--main=meshserve", "--match", "Test$", "--backend", "rust",
                            "--seed=12345", "--out-itf", f"{traces_dir}/{{test}}.itf.json"])
    witnesses = {p.name[: -len(".itf.json")]: p for p in traces_dir.glob("*.itf.json")}
    require(sorted(witnesses) == sorted(WITNESSES), f"witness traces {sorted(witnesses)}")
    traces = [witnesses[name] for name in WITNESSES]
    for seed in SEEDS:
        target = evidence / f"seed-{seed}.itf.json"
        run(f"quint-seed-{seed}", ["quint", "run", MODEL, "--main=meshserve", "--invariant=safe", "--backend", "rust",
                                   "--max-samples=1", f"--max-steps={STEPS}", f"--seed={seed}", "--out-itf", target])
        require(target.is_file(), f"missing trace for seed {seed}")
        traces.append(target)

    def replay(name, source, flags):
        binary = work / name
        run("build-" + name, ["odin", "build", source, "-vet", "-vet-packages:main,meshserve,workboard", *flags,
                              f"-out:{binary}"])
        return binary

    clean = f"Replayed {len(traces)} traces (meshserve) leaks=0 bad_frees=0"
    for mode, flags in check_modes.select((("debug", ["-debug"]), ("speed", ["-o:speed"]))):
        binary = replay(f"replay-{mode}", TESTS / "replay", flags)
        require(clean in run(f"replay-{mode}", [binary, *traces]).splitlines(), "incomplete replay")

    # Mutants change a private copy. The unmodified copy must pass first.
    stage = work / "stage"
    for relative in STAGED:
        (stage / relative).mkdir(parents=True)
        for source in (ROOT / relative).glob("*.odin"):
            if not source.name.endswith("_test.odin"):
                shutil.copyfile(source, stage / relative / source.name)
    (stage / "vendor/hako/lib").mkdir(parents=True)
    shutil.copyfile(archive, stage / "vendor/hako/lib/libhako_sqlite.a")
    baseline = replay("stage-baseline", stage / "tests/mesh_drone_ops/replay", check_modes.plain())
    run("stage-baseline", [baseline, *traces])
    for name, (source, old, new, witness) in MUTANTS.items() if faults else ():
        path = stage / source
        original = path.read_text()
        require(original.count(old) == 1, f"mutant {name} does not apply exactly once")
        path.write_text(original.replace(old, new))
        binary = replay("mutant-" + name, stage / "tests/mesh_drone_ops/replay", check_modes.plain())
        path.write_text(original)
        text = run("mutant-" + name, [binary, witnesses[witness]], expect_fail=True)
        require("kind STATE_MISMATCH" in text, f"mutant {name} failed for the wrong reason")
    restored = replay("stage-restored", stage / "tests/mesh_drone_ops/replay", check_modes.plain())
    require(clean in run("stage-restored", [restored, *traces]).splitlines(), "restored copy did not replay")

    for mode, flags in check_modes.select((("debug", ["-debug"]), ("speed", ["-o:speed"]))):
        noko = work / f"noko-{mode}"
        run(f"build-noko-{mode}", ["odin", "build", "odin/cmd/noko", "-vet",
                                   "-vet-packages:main,workcli,meshcli,meshserve,meshstore,meshrules", *flags,
                                   f"-out:{noko}"])
        seeder = work / f"seed-{mode}"
        run(f"build-seed-{mode}", ["odin", "build", TESTS / "seed", "-vet", *flags, f"-out:{seeder}"])
        private = work / f"cli-{mode}"
        private.mkdir(mode=0o700)
        text = run(f"cli-{mode}", [sys.executable, "-B", TESTS / "cli_check.py", noko, seeder, private])
        require("mesh drone CLI checks ok (4 groups)" in text, "CLI checks did not finish")
    print("mesh drone ops check passed", evidence.relative_to(ROOT))


def boundaries(run):
    deps = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
    hosts = ["odin/cmd", "odin/adapter", "odin/flowrun", "vendor/miko"]
    rules = {
        "odin/workboard": ([], ["odin/workboard/store", "odin/workcli", *hosts]),
        "odin/workboard/store": (["odin/workboard"], ["odin/workcli", *hosts]),
        "odin/workcli": (["odin/workboard/store"], hosts),
        "odin/meshcli": (["odin/meshserve"], hosts),
        "odin/meshserve": (["odin/meshstore", "odin/meshrules"], ["odin/meshcli", *hosts]),
    }
    for package, (needed, forbidden) in rules.items():
        argv = [sys.executable, "-B", deps, package]
        for path in needed:
            argv += ["--require", path]
        for path in forbidden:
            argv += ["--forbid", path]
        run("deps-" + package.replace("/", "-"), argv)
    for source in sorted((ROOT / "odin/meshcli").glob("*.odin")):
        if source.name.endswith("_test.odin"):
            continue
        text = source.read_text()
        for word in ("core:net", "core:os"):
            require(word not in text, f"{source.name} mentions {word}")


if __name__ == "__main__":
    try:
        main()
    except (ValueError, native_tests.Rejected) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
