"""The scoped gate of the local container profile registry.

Boundaries, private access refusal, the Lean theorem, native tests, an
independent consumer, real debug and speed noko executables, Quint witnesses,
production replay and targeted source mutants. Everything it writes stays below
RAVEN_RUN_DIR.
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
PACKAGE = ROOT / "odin" / "containerregistry"
MODEL = PACKAGE / "model.qnt"
PROOF = PACKAGE / "proofs" / "Removal.lean"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
WORK = pathlib.Path(tempfile.mkdtemp(prefix="containers.", dir=os.environ["RAVEN_RUN_DIR"])).resolve()
os.environ["TMPDIR"] = os.environ["TMP"] = os.environ["TEMP"] = str(WORK)
FAULTS = "-define:CONTAINERREGISTRY_FAULTS=true"
TRACES = {"register_run", "default_run", "remove_run", "unrelated_default_run", "capacity_run",
          "failure_run", "resolve_run"}
# name: (file below odin/, production text, defective text)
MUTANTS = {
    "duplicate": ("containerregistry/registry.odin",
                  "return .Ok if replace else .Exists", "return .Ok if replace || !replace else .Exists"),
    "force": ("containerregistry/registry.odin",
              "return member && (!selected || force)", "return member && (!selected || force || true)"),
    "unrelated-default": ("containerregistry/registry.odin",
                          "if selected {default_destroy(", "if selected || true {default_destroy("),
    "stored-availability": ("containercli/engine_darwin.odin",
                            "if !probe(args[:n]) {", "if !probe(args[:n]) && n < 0 {"),
    "explicit-selection": ("containerregistry/resolve.odin",
                           "if named {", "if named && !overrides.has_profile {"),
}


def check(condition, detail):
    if not condition:
        raise SystemExit(f"FAIL: {detail}")


def run(*args, expect=0, **kw):
    res = subprocess.run([str(a) for a in args], cwd=ROOT, capture_output=True, text=True, timeout=900, **kw)
    out = res.stdout + res.stderr
    if expect is not None and res.returncode != expect:
        print(out)
        raise SystemExit(f"FAIL: exit {res.returncode}: {' '.join(str(a) for a in args)}")
    return res.returncode, out


def boundaries():
    others = ["odin/cmd", "odin/aicli", "odin/adapter", "odin/runhost", "odin/runstore", "vendor"]
    rules = [
        ("odin/containerregistry", [], ["odin/containerregistry/store", "odin/containercli", *others]),
        ("odin/containerregistry/store", ["odin/containerregistry"], ["odin/containercli", *others]),
        ("odin/containercli", ["odin/containerregistry", "odin/containerregistry/store"], others),
        ("tests/containerregistry/consumer", ["odin/containerregistry"],
         ["odin/containerregistry/store", "odin/containercli", *others]),
        ("odin/cmd/noko", ["odin/containercli"], []),
    ]
    for entry, required, forbidden in rules:
        flags = [x for p in required for x in ("--require", p)] + [x for p in forbidden for x in ("--forbid", p)]
        run(sys.executable, "-B", DEPS, entry, *flags)
    for path in PACKAGE.glob("*.odin"):
        if not path.name.endswith("_test.odin"):
            check(not re.search(r'import[^\n]*"core:(os|sys|c)\b', path.read_text()), f"IO import in {path.name}")
    _, log = run("odin", "check", "tests/containerregistry/probe_private", "-vet", "-max-error-count:20", expect=1)
    for name in ["publish", "lock_registry", "open_root", "parse_document", "render_document"]:
        check(f"'{name}' is not exported by 'containerregistry_store'" in log, f"private name {name}:\n{log}")


def proof():
    source = PROOF.read_text()
    check(not re.search(r"\b(sorry|admit|axiom|native_decide)\b", source), "placeholder or axiom in the proof")
    for theorem in ["accept_iff", "refusal_is_identity", "success_erases_only_name",
                    "success_clears_exactly_the_reference", "references_stay_live"]:
        check(f"theorem {theorem}" in source, f"missing theorem {theorem}")
    check("def removalAllowed (member selected force : Bool) : Bool :=\n  member && (!selected || force)" in source
          and "return member && (!selected || force)" in (PACKAGE / "registry.odin").read_text(),
          "the proof and production comparisons differ")
    _, log = run(".raven/raven", "lean", "prove", PROOF.relative_to(ROOT))
    check("warning:" not in log, f"Lean warnings:\n{log}")


def native():
    suites = [("odin/containerregistry", 6, []), ("odin/containerregistry/store", 6, [FAULTS]),
              ("odin/containercli", 11, [])]
    binaries = {}
    for mode in check_modes.select(["-debug", "-o:speed"]):
        tag = mode.lstrip("-").replace(":", "-")
        for index, (package, count, extra) in enumerate(suites):
            _, log = run("odin", "test", package, "-vet", mode, *extra, "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                         "-define:ODIN_TEST_THREADS=1", f"-out:{WORK / f'test-{index}-{tag}'}")
            check(re.search(rf"Finished {count} tests\b", log) is not None, f"{package} {mode} count:\n{log}")
        run("odin", "build", "tests/containerregistry/consumer", "-vet", mode, f"-out:{WORK / f'consumer-{tag}'}")
        run(WORK / f"consumer-{tag}")
        for label, extra in [("noko", []), ("crash", ["-define:CONTAINERREGISTRY_CRASH_BEFORE_RENAME=true"])]:
            out = WORK / f"{label}-{tag}"
            run("python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", "odin/cmd/noko", "-vet",
                "-vet-packages:main,containerregistry,containerregistry_store,containercli", mode, *extra,
                f"-out:{out}")
            binaries[label, tag] = out
        cases = WORK / f"cli-{tag}"
        cases.mkdir()
        _, log = run(sys.executable, "-B", "tests/containerregistry/cli.py", binaries["noko", tag],
                     binaries["crash", tag], cases)
        print(log, end="")
        check(log.count("ok: ") == 6, "not every CLI case ran")


def double(path, fixture):
    path.parent.mkdir(exist_ok=True)
    path.write_text(f"#!/bin/sh\nprintf '%s\\n' \"$0\" >> '{fixture}/probe.log'\n[ -e '{fixture}/available' ]\n")
    path.chmod(0o755)


def replay(binary, trace):
    fixture = pathlib.Path(tempfile.mkdtemp(prefix="replay.", dir=WORK))
    for name in ["bin/podman", "bin/docker", "custom/podman"]:
        double(fixture / name, fixture)
    env = {"HOME": str(fixture), "PATH": str(fixture / "bin"), "CR_FIXTURE": str(fixture)}
    return run(binary, trace, expect=None, env=env)


def build_replay(tree, out):
    run("odin", "build", tree / "odin" / "containerregistry" / "replay", "-vet", *check_modes.plain(), FAULTS, f"-out:{out}")


def model():
    faults = fault_controls.wanted("verify:container-registry", [
        (label, ROOT / "odin" / file, old) for label, (file, old, *_) in MUTANTS.items()
    ])
    run(".raven/raven", "quint", "check", MODEL.relative_to(ROOT))
    run("quint", "run", MODEL, "--invariant=safe", "--max-samples=1000", "--max-steps=12", "--seed=12345",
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
            code, log = replay(pristine, traces[name])
            check(code == 0 and "leaks=0 bad_frees=0" in log, f"replay {name}:\n{log}")

    all_clean()
    for label, trace, edit, want in [
        ("status", "register_run", lambda d: d["states"][2]["s"].update(status="ok"), "field status"),
        ("probe", "resolve_run", lambda d: d["states"][-1]["s"].update(probes={"#bigint": "0"}), "field probes"),
        ("surplus", "register_run", lambda d: d["states"][1]["inp"].update(surplus=True), "surplus"),
        ("unknown", "register_run", lambda d: d["states"][1]["inp"].update(op="frobnicate"), "unknown op"),
    ]:
        doc = json.loads(traces[trace].read_text())
        edit(doc)
        path = itf / f"control-{label}.itf.json"
        path.write_text(json.dumps(doc))
        code, log = replay(pristine, path)
        check(code == 1 and want in log, f"negative control {label}:\n{log}")

    if faults:
        for label, (file, before, after) in MUTANTS.items():
            tree = WORK / f"mutant-{label}"
            for part in ["odin/containerregistry", "odin/containercli", "odin/childfds", "vendor/raven/quint-odin"]:
                shutil.copytree(ROOT / part, tree / part, ignore=lambda d, names: [
                    n for n in names if not (pathlib.Path(d, n).is_dir() or n.endswith(".odin"))
                    or n.endswith("_test.odin")])
            target = tree / "odin" / file
            text = target.read_text()
            check(text.count(before) == 1, f"mutant {label} does not apply exactly once")
            target.write_text(text.replace(before, after))
            binary = WORK / f"replay-{label}"
            build_replay(tree, binary)
            results = [replay(binary, traces[name]) for name in sorted(traces)]
            check(any(code == 1 and "STATE_MISMATCH" in log for code, log in results), f"mutant {label} survived")
            check(all(code in (0, 1) for code, _ in results), f"mutant {label} crashed")
            print(f"ok: mutant {label} rejected")
        all_clean()


for step in (boundaries, proof, native, model):
    step()
    print(f"ok: {step.__name__}", flush=True)
