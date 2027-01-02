"""The scoped gate of `noko storage container` and `noko setup container`.

Boundaries, Lean, checked and speed native tests, Quint witnesses with
production replay, targeted source mutants and real debug and speed CLIs.
Everything it writes stays below RAVEN_RUN_DIR and TMPDIR.
"""
import json
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

ROOT = pathlib.Path(__file__).resolve().parents[2]
PACKAGE = ROOT / "odin" / "containerops"
MODEL = PACKAGE / "model.qnt"
PROOF = PACKAGE / "proofs" / "ContainerOps.lean"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
WORK = pathlib.Path(tempfile.mkdtemp(prefix="container-ops.", dir=os.environ["RAVEN_RUN_DIR"])).resolve()
PURE_TESTS = 8
HOST_TESTS = ["container_setup_opener_runs_only_for_open_installer",
              "container_setup_reports_opener_failure_and_refusals",
              "container_runner_bounds_deadline_output_and_exit"]
CLI_CASES = 10
TRACES = {"storage_ok_run", "storage_low_run", "storage_unknown_run", "unreachable_run", "no_runtime_run",
          "apple_run", "no_budget_run", "unsupported_run", "recovery_run", "still_low_run", "setup_default_run",
          "setup_dry_run", "setup_print_run", "setup_yes_run", "setup_open_run", "setup_conflict_run"}
# name: (file in the package, production text, defective text, witness that must fail)
MUTANTS = {
    "read-only": ("decide.odin", "if !requested {return .Skip_Read_Only}",
                  "if !requested && engine != .Admitted {return .Skip_Read_Only}", "storage_ok_run"),
    "help-probe": ("decide.odin", "if probe == .Unsupported {return .Unsupported}",
                   "if probe == .Unsupported && !requested {return .Unsupported}", "unsupported_run"),
    "yes": ("setup.odin", "if .Yes in modes {return .Refuse_No_Pinned_Installer}",
            "if .Yes in modes {return .Render_Plan}", "setup_yes_run"),
    "conflict": ("setup.odin", "if card(modes) > 1 {return .Conflict}",
                 "if card(modes) > 4 {return .Conflict}", "setup_conflict_run"),
}
THEOREMS = ["read_only_safe", "prune_iff", "below_threshold_is_low", "low_is_never_downgraded",
            "any_low_volume_forces_low", "low_exits_three", "failed_reclaim_is_nonzero",
            "valid_setup_has_one_mode", "yes_alone_refuses", "only_open_installer_launches"]


def check(condition, detail):
    if not condition:
        raise SystemExit(f"FAIL: {detail}")


def run(*args, expect=0):
    res = subprocess.run([str(a) for a in args], cwd=ROOT, capture_output=True, text=True, timeout=900)
    out = res.stdout + res.stderr
    if expect is not None and res.returncode != expect:
        print(out)
        raise SystemExit(f"FAIL: exit {res.returncode}: {' '.join(str(a) for a in args)}")
    return res.returncode, out


def boundaries():
    others = ["odin/cmd", "odin/storagecli", "odin/containercli", "odin/containerregistry/store", "odin/aicli",
              "odin/adapter", "odin/runhost"]
    rules = [
        ("odin/containerops", ["odin/containerregistry"], [*others, "vendor"]),
        ("odin/containerops/replay", ["odin/containerops", "vendor/raven/quint-odin"],
         [*others, "vendor/miko", "vendor/soko"]),
        ("odin/cmd/noko", ["odin/containerops", "odin/containercli"], []),
    ]
    for entry, required, forbidden in rules:
        flags = [x for p in required for x in ("--require", p)] + [x for p in forbidden for x in ("--forbid", p)]
        run(sys.executable, "-B", DEPS, entry, *flags)
    # deps.py names repository directories only, so core imports are inspected here.
    for path in [*PACKAGE.glob("*.odin"), *(PACKAGE / "replay").glob("*.odin")]:
        forbidden = r"(sys|c)\b" if path.parent.name == "replay" else r"(os|sys|c)\b"
        check(not re.search(r'import[^\n]*"core:' + forbidden, path.read_text()), f"IO import in {path.name}")


def proof():
    source = PROOF.read_text()
    check(not re.search(r"\b(sorry|admit|axiom|native_decide|unsafe)\b", source), "placeholder or axiom in the proof")
    for theorem in THEOREMS:
        check(f"theorem {theorem}" in source, f"missing theorem {theorem}")
    _, log = run(".raven/raven", "lean", "prove", PROOF.relative_to(ROOT))
    check("warning:" not in log, f"Lean warnings:\n{log}")


def native():
    names = ",".join(f"main.{name}" for name in HOST_TESTS)
    suites = [("odin/containerops", PURE_TESTS, ["-vet"]),
              ("odin/cmd/noko", len(HOST_TESTS), ["-vet", "-vet-packages:main", f"-define:ODIN_TEST_NAMES={names}"])]
    for mode in check_modes.select(["none", "speed"]):
        for index, (package, count, extra) in enumerate(suites):
            _, log = run("odin", "test", package, f"-o:{mode}", *extra, "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                         "-define:ODIN_TEST_THREADS=1", f"-out:{WORK / f'test-{index}-{mode}'}")
            check(re.search(rf"Finished {count} tests?\b", log) is not None, f"{package} {mode} count:\n{log}")


def build_replay(tree, out):
    run("odin", "build", tree / "odin" / "containerops" / "replay", "-vet", *check_modes.plain(), f"-out:{out}")


def model():
    faults = fault_controls.wanted("verify:container-ops", [
        (label, ROOT / "odin/containerops" / file, old) for label, (file, old, *_) in MUTANTS.items()
    ])
    run(".raven/raven", "quint", "check", MODEL.relative_to(ROOT))
    run("quint", "run", MODEL, "--invariant=safe", "--max-samples=2000", "--max-steps=8", "--seed=12345",
        "--backend", "rust", "--verbosity=1")
    itf = WORK / "itf"
    itf.mkdir()
    run("quint", "test", MODEL, "--match", "_run$", "--backend", "rust", "--seed=12345",
        "--out-itf", f"{itf}/{{test}}.itf.json")
    traces = {p.name.removesuffix(".itf.json"): p for p in itf.glob("*_run.itf.json")}
    check(set(traces) == TRACES, f"directed witnesses {sorted(traces)}")

    pristine = WORK / "replay"
    build_replay(ROOT, pristine)

    def all_clean():
        for name in sorted(traces):
            code, log = run(pristine, traces[name], expect=None)
            check(code == 0 and "leaks=0 bad_frees=0" in log, f"replay {name}:\n{log}")

    all_clean()
    for label, trace, edit, want in [
        ("status", "storage_low_run", lambda d: d["states"][1]["s"].update(status="ok"), "field status"),
        ("surplus", "setup_yes_run", lambda d: d["states"][1]["inp"].update(surplus=True), "surplus"),
        ("unknown", "setup_yes_run", lambda d: d["states"][1]["inp"].update(op="frobnicate"), "unknown op"),
    ]:
        doc = json.loads(traces[trace].read_text())
        edit(doc)
        path = itf / f"control-{label}.itf.json"
        path.write_text(json.dumps(doc))
        code, log = run(pristine, path, expect=None)
        check(code == 1 and want in log, f"negative control {label}:\n{log}")

    if faults:
        for label, (file, before, after, witness) in MUTANTS.items():
            tree = WORK / f"mutant-{label}"
            for part in ["odin/containerops", "odin/containerregistry", "vendor/raven/quint-odin"]:
                shutil.copytree(ROOT / part, tree / part, ignore=lambda d, names: [
                    n for n in names if not (pathlib.Path(d, n).is_dir() or n.endswith(".odin"))
                    or n.endswith("_test.odin")])
            target = tree / "odin" / "containerops" / file
            text = target.read_text()
            check(text.count(before) == 1, f"mutant {label} does not apply exactly once")
            target.write_text(text.replace(before, after))
            binary = WORK / f"replay-{label}"
            build_replay(tree, binary)
            code, log = run(binary, traces[witness], expect=None)
            check(code == 1 and "STATE_MISMATCH" in log, f"mutant {label} survived:\n{log}")
            shutil.rmtree(tree)
            print(f"ok: mutant {label} rejected")
        all_clean()


def cli():
    for mode in check_modes.select(["-debug", "-o:speed"]):
        tag = mode.lstrip("-").replace(":", "-")
        noko = WORK / f"noko-{tag}"
        run("odin", "build", "odin/cmd/noko", "-vet",
            "-vet-packages:main,containerops,containerregistry,containerregistry_store,containercli", mode,
            f"-out:{noko}")
        cases = WORK / f"cli-{tag}"
        cases.mkdir()
        _, log = run(sys.executable, "-B", "tests/container_ops/cli.py", noko, cases)
        print(log, end="")
        check(log.count("ok: ") == CLI_CASES, "not every CLI case ran")


for step in (boundaries, proof, native, model, cli):
    step()
    print(f"ok: {step.__name__}", flush=True)
