"""Proof, replay, memory checks, and targeted negative controls for source policy."""
import json
import re
import shutil
import sys

import check_modes
import fault_controls
import verdicts
from policy_cases import MARKER

WITNESSES = (
    "firstAnswer", "droneAdmission", "nextAnswer", "uncited", "followup", "aba", "optionalAbsent",
    "optionalPaused", "dropped", "alias", "threeAnswers", "replaced", "wrongOwner", "missing", "busy", "cancelled",
)

NATIVE = (
    "source_ownership_is_exact_at_each_allocation", "a_zero_byte_cut_adds_no_topic",
    "a_revoked_capture_cannot_launch_the_first_answer", "partial_policy_and_a_mismatched_descriptor_cannot_admit",
)

AGENT = "odin/researchcli/agent_darwin.odin"
POLICY = "odin/research/source_policy.odin"
ANSWER_GUARD = 'if !policy_admit(b, topic) {return {}, "", "research topic is not available"}'
REPLAY_NAME = "source_policy"


def mirror(root, tree):
    tree.mkdir(parents=True)
    shutil.copytree(root / "odin", tree / "odin", symlinks=True)
    (tree / "vendor").symlink_to(root / "vendor")
    (tree / "examples").symlink_to(root / "examples")


def run_logged(run, log, argv, cwd, env=None):
    code, output = run(argv, cwd, env)
    evidence = f"{argv!r}\n{output}\nexit {code}\n"
    log.write_text(evidence)
    print(evidence, end="", flush=True)
    return code, output


def build_replay(run, root, source, work):
    binary = work / "policy-replay"
    argv = ["odin", "build", str(source), *check_modes.plain(), "-vet", f"-out:{binary}"]
    verdicts.succeeded("source policy replay builds", *run_logged(run, work / "build-replay.log", argv, root))
    return binary


def proof_and_replay(root, work, run):
    proof = root / "odin/research/proofs/SourcePolicy.lean"
    if re.search(r"\b(sorry|admit|native_decide|axiom)\b", proof.read_text()):
        raise verdicts.Rejected("SourcePolicy.lean contains a proof hole or new axiom")
    raven = str(root / ".raven/raven")
    model = str(root / "tests/research_mesh/source_policy.qnt")
    traces = work / "traces"
    traces.mkdir()
    for label, argv in (
        ("prove", [raven, "lean", "prove", str(proof)]),
        ("typecheck", [raven, "quint", "check", model]),
        ("simulate", ["quint", "run", model, "--main=source_policy", "--invariant=safe",
                      "--max-samples=5000", "--max-steps=16", "--seed=12345", "--backend", "rust", "--verbosity=1"]),
        ("witnesses", ["quint", "test", model, "--main=source_policy", "--match=Test$", "--backend", "rust",
                       "--seed=12345", "--out-itf", str(traces / "{test}.itf.json")]),
    ):
        verdicts.succeeded(label, *run_logged(run, work / f"{label}.log", argv, root))
    replay = build_replay(run, root, root / "tests/research_mesh/policy_replay", work)
    for name in WITNESSES:
        trace = traces / f"{name}Test.itf.json"
        if not trace.is_file() or not trace.stat().st_size:
            raise verdicts.Rejected(f"missing source policy witness {name}")
        verdicts.succeeded(name, *run_logged(run, work / f"replay-{name}.log", [str(replay), str(trace)], root))
    regression = root / "tests/research_mesh/regressions/contributing-general.itf.json"
    verdicts.succeeded("contributing general regression", *run_logged(
        run, work / "regression.log", [str(replay), str(regression)], root))
    rejected = work / "stale-policy.itf.json"
    witness = traces / "uncitedTest.itf.json"
    data = json.loads(witness.read_text())
    assert data["states"][-1]["ask"]["published"] is False
    data["states"][-1]["ask"]["published"] = True
    rejected.write_text(json.dumps(data))
    code, output = run_logged(run, work / "reject-corrupted.log", [str(replay), str(rejected)], root)
    verdicts.replay_rejected(code, output, rejected, "published")
    return witness


def native_checks(root, work, run, env):
    flags = ["-vet-nil-deref", "-vet-uninitialized", "-vet-atomic-access", "-no-entry-point", "-vet-packages:research,researchcli"]
    for package in ("research", "researchcli"):
        argv = ["odin", "check", f"odin/{package}", *flags]
        verdicts.succeeded(package, *run_logged(run, work / f"check-{package}.log", argv, root, env))
    tree = work / "sanitizers"
    mirror(root, tree)
    link = root / ".agents/odin-safety/examples/asan_darwin.odin"
    target = tree / "odin/researchcli/asan_darwin.odin"
    shutil.copyfile(link, target)
    source = link.read_text()
    fault_controls.adapt(target, source, re.sub(r"(?m)^package \w+$", "package researchcli", source))
    for mode in ("address", "thread"):
        binary = work / f"researchcli-{mode}"
        argv = ["odin", "build", "odin/researchcli", "-build-mode:test", *check_modes.plain(), "-debug",
                f"-sanitize:{mode}", "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                "-define:ODIN_TEST_LOG_STATE_CHANGES=true", f"-out:{binary}"]
        verdicts.succeeded(mode, *run_logged(run, work / f"build-{mode}.log", argv, tree, env))
        for name in NATIVE:
            full = f"researchcli.{name}"
            code, output = run_logged(run, work / f"{mode}-{name}.log", [str(binary), f"-tests:{full}"], tree,
                                      dict(env, ASAN_OPTIONS="detect_stack_use_after_return=1"))
            verdicts.single_test(full, code, output)


POLICY_MUTANTS = (
    ("X7", POLICY, "if c.kept_general {", "if c.kept_general && c.general.revision == 0 {", "P1", "refusal"),
    ("X8", AGENT, ANSWER_GUARD, ANSWER_GUARD.replace("if !", "if round == 0 && !"), "P3", "launch prefix"),
)


def policy_mutations(root, work, run, seed, check, witness, env):
    for name, file, anchor, replacement, case, assertion in POLICY_MUTANTS:
        base = work / name
        tree = base / "tree"
        mirror(root, tree)
        path = tree / file
        original = path.read_bytes()
        binary = base / "noko"
        build = ["odin", "build", "odin/cmd/noko", *check_modes.plain(), f"-out:{binary}"]
        verdicts.succeeded(f"{name} clean build", *run_logged(run, base / "build-clean.log", build, tree, env))
        replay_source = tree / "tests/research_mesh/policy_replay"
        if name == "X7":
            shutil.copytree(root / "tests/research_mesh/policy_replay", replay_source)
        try:
            verdicts.replace_once(path, anchor, replacement, name)
            verdicts.succeeded(f"{name} mutant build", *run_logged(run, base / "build-mutant.log", build, tree, env))
            argv = [sys.executable, "-B", str(check), str(base / "mutant-cli"), str(seed), str(binary)]
            selection = dict(env, NOKO_RESEARCH_MESH_CASES=case)
            status, output = run_logged(run, base / "mutant-cli.log", argv, root, selection)
            target = f"FAIL: {case} b0 {assertion}"
            verdicts.killed(name, status, output, target)
            failures = [line for line in output.splitlines() if line.startswith("FAIL: ")]
            expected_failure = (target + " (0, " if name == "X7" else
                                target + " expected [0, 1], got [0, 1, 2]")
            if status != 1 or not any(line.startswith(expected_failure) and
                                     (name != "X7" or MARKER in line) for line in failures):
                raise verdicts.Rejected(f"{name} did not reproduce the expected policy violation")
            observed = [line.split(" b0 ", 1)[-1] for line in failures]
            allowed = ({"refusal", "domain unchanged", "failed receipt"} if name == "X7" else {"launch prefix"})
            if any(not any(line == item or line.startswith(item + " ") for item in allowed) for line in observed):
                raise verdicts.Rejected(f"{name} unrelated case failure: {observed}")
            if name == "X7":
                replay = build_replay(run, tree, replay_source, base)
                code, output = run_logged(run, base / "mutant-replay.log", [str(replay), str(witness)], tree, env)
                verdicts.replay_rejected(code, output, witness, "published")
        finally:
            path.write_bytes(original)
        if path.read_bytes() != original:
            raise verdicts.Rejected(f"{name} source was not restored")
        verdicts.succeeded(f"{name} restored build", *run_logged(run, base / "build-restored.log", build, tree, env))
        argv[3] = str(base / "restored-cli")
        verdicts.succeeded(f"{name} restored CLI", *run_logged(run, base / "restored-cli.log", argv, root, selection))
        if name == "X7":
            restored = base / "restored"
            restored.mkdir()
            replay = build_replay(run, tree, replay_source, restored)
            verdicts.succeeded(f"{name} restored replay", *run_logged(
                run, base / "restored-replay.log", [str(replay), str(witness)], tree, env))
        print(f"killed and restored {name}", flush=True)
