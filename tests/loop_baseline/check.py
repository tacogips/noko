"""Gate for the local loop baseline commands (verify:loop-baseline).

Run through `.raven/raven builds run -- python -B tests/loop_baseline/check.py`
so RAVEN_RUN_DIR names private scratch. Stages run in the foreground and stop
at the first failure with the complete log path. No network and no account.
"""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
HERE = ROOT / "tests/loop_baseline"
PKG = ROOT / "odin/loopbaseline"
MODEL = PKG / "baseline.qnt"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"
SEEDS = range(1, 9)
WITNESSES = 9
MUTANTS = [
    ("stale-revision", "if stored.id != live.id || stored.revision != live.revision {", "if stored.id != live.id {"),
    ("bypass-force", "if row.present && !force {", "if row.present && !force && row.generation == 0 {"),
    ("deny-force", "if row.present && !force {", "if row.present && (!force || force) {"),
    ("ignore-contract", "if stored.contract != live.contract {", "if false && stored.contract != live.contract {"),
    ("ignore-compare-contract", "if baseline.contract != candidate.contract {", "if false && baseline.contract != candidate.contract {"),
    ("first-old-gate", "#reverse for old in", "for old in"),
    ("reversed-order", "if after > before {", "if after < before {"),
    ("zero-matches", "if result.compared == 0 {", "if result.compared < 0 {"),
    ("publish-failed", "if !confirmed {", "if !confirmed && changed_rows != 1 {"),
]
# The finding publication model, its own consumer and its mutants.
FINDING_MODEL = PKG / "findings.qnt"
FINDING_WITNESSES = 5
FINDING_MUTANTS = [
    ("missing-as-empty", "if next >= len(groups) { return 0, .Missing_Set }", "if next >= len(groups) { continue }"),
    ("ignore-binding", "if group.step != gate.step || group.execution != gate.execution {", "if group.step != gate.step {"),
    ("ignore-extra", "if next != len(groups) {", "if next > len(groups) {"),
    ("accept-lists", "if filter.gate == .Accept {", "if false && filter.gate == .Accept {"),
    ("ignore-severity", "if filter.severity != .Invalid && row.severity != filter.severity {",
     "if false && row.severity != filter.severity {"),
    ("publish-lost-fence", "if !confirmed { return .Not_Confirmed }", "if false && !confirmed { return .Not_Confirmed }"),
]
# Packages a private mutant copy needs besides its consumer.
PURE = ("odin/loopbaseline", "odin/loopviews", "odin/reviewpersist")

if not os.environ.get("RAVEN_RUN_DIR"):
    sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
if not __debug__:
    sys.exit("assertions are required")
os.chdir(ROOT)
RUN = Path(tempfile.mkdtemp(prefix="loop-baseline.", dir=Path(os.environ["RAVEN_RUN_DIR"]).resolve()))
(RUN / "tmp").mkdir()
for key in ("TMPDIR", "TMP", "TEMP"):
    os.environ[key] = str(RUN / "tmp")


def run(label, argv, cwd=ROOT, expect=0, timeout=1800):
    log = RUN / f"{label}.log"
    argv = [str(a) for a in argv]
    done = subprocess.run(argv, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                          stdin=subprocess.DEVNULL, timeout=timeout)
    log.write_bytes(done.stdout + f"\n[exit {done.returncode}]\n".encode())
    ok = done.returncode == 0 if expect == 0 else done.returncode != 0
    print(f"{'ok  ' if ok else 'FAIL'} {label}: exit {done.returncode} log: {log}", flush=True)
    text = done.stdout.decode("utf-8", "replace")
    if not ok:
        sys.exit(f"{label} failed, complete log {log}\n{text[-4000:]}")
    return text


def boundaries():
    run("deps-policy", ["python", "-B", DEPS, "odin/loopbaseline", "--require", "odin/loopviews", "--forbid", "odin/runhost",
                        "--forbid", "odin/runstore", "--forbid", "odin/flowrun", "--forbid", "odin/cmd", "--forbid", "vendor"])
    run("deps-store", ["python", "-B", DEPS, "odin/loopbaseline/store", "--require", "odin/loopbaseline",
                       "--forbid", "odin/runhost", "--forbid", "odin/runstore", "--forbid", "odin/cmd"])
    run("deps-cli", ["python", "-B", DEPS, "odin/loopbaselinecli", "--require", "odin/loopbaseline",
                     "--require", "odin/loopbaseline/store", "--require", "odin/runhost", "--require", "odin/loopviews",
                     "--forbid", "odin/cmd", "--forbid", "odin/flowapi"])
    run("deps-consumer", ["python", "-B", DEPS, "tests/loop_baseline/replay", "--require", "odin/loopbaseline",
                          "--forbid", "odin/runhost", "--forbid", "odin/loopbaseline/store"])
    run("deps-findings-consumer", ["python", "-B", DEPS, "tests/loop_baseline/findings_replay", "--require",
                                   "odin/loopbaseline", "--require", "odin/reviewpersist", "--forbid", "odin/runhost",
                                   "--forbid", "odin/runstore", "--forbid", "odin/loopbaseline/store"])
    text = run("private-probe", ["odin", "check", HERE / "probe_private", "-vet", "-max-error-count:20"], expect=1)
    for name, owner in (("connect", "loopbaselinestore"), ("build_file", "loopbaselinestore"),
                        ("row_digest", "loopbaselinestore"), ("encode_payload", "loopbaselinestore"),
                        ("execute", "loopbaselinecli"), ("commit_change", "loopbaselinecli")):
        assert f"'{name}' is not exported by '{owner}'" in text, (name, text)
    # The main hook only adds lines, so every earlier route keeps its order.
    old = subprocess.check_output(["git", "show", "HEAD:odin/cmd/noko/main.odin"], text=True).splitlines()
    new = iter(Path("odin/cmd/noko/main.odin").read_text().splitlines())
    assert all(line in new for line in old), "a prior route line changed or moved"
    for folder in (PKG, PKG / "store", ROOT / "odin/loopbaselinecli"):
        for source in sorted(folder.iterdir()):
            if source.suffix == ".odin" and not source.name.endswith("_test.odin"):
                text = source.read_text()
                assert "core:testing" not in text and "#config" not in text, source


def native():
    for mode in check_modes.select(("none", "speed")):
        flags = ["-vet", f"-o:{mode}", "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true"]
        text = run(f"unit-{mode}", ["odin", "test", "odin/loopbaseline", *flags, f"-out:{RUN}/unit-{mode}"])
        assert "Finished 6 tests" in text, text
        root = RUN / f"store-{mode}"
        root.mkdir(mode=0o700)
        text = run(f"store-{mode}", ["odin", "test", "odin/loopbaseline/store", *flags, f"-define:LB_ROOT={root}",
                                     f"-out:{RUN}/store-test-{mode}"])
        assert "Finished 3 tests" in text, text
        # The opt-in replay collector, with canonical, missing and memory refusals.
        text = run(f"collector-{mode}", ["odin", "test", "odin/runstore", *flags,
                                         "-define:ODIN_TEST_NAMES=runstore.target_replay_collects_only_validated_finding_sets",
                                         f"-out:{RUN}/collector-{mode}"])
        assert "Finished 1 test" in text, text


def integer(value):
    return int(value["#bigint"]) if isinstance(value, dict) else int(value)


def evidence(value):
    gates = "/".join(f"{integer(g['step'])}.{g['dec']}" for g in value["gates"])
    return f"{integer(value['id'])}:{integer(value['rev'])}:{integer(value['contract'])}:{gates}"


def steps_of(trace):
    states = json.loads(trace.read_text())["states"]
    assert len(states) >= 2 and states[0]["inp"]["op"] == "init", trace
    inputs, expected = [], []
    for state in states:
        inp, row = state["inp"], state["row"]
        inputs.append(";".join([
            inp["op"], str(integer(inp["writer"])), str(int(inp["force"])), str(integer(inp["note"])),
            str(int(inp["confirmed"])), "+".join(str(integer(g)) for g in inp["granted"]),
            evidence(inp["live"]), evidence(inp["proposed"])]))
        expected.append(",".join([
            str(row["present"]).lower(), str(integer(row["gen"])), str(integer(row["ev"]["id"])),
            str(integer(row["ev"]["rev"])), str(integer(row["ev"]["contract"])), str(integer(row["note"])),
            state["reason"], str(integer(state["compared"])), str(state["regressed"]).lower(),
            str(integer(state["code"]))]))
    return inputs, expected


def finding_steps_of(trace):
    states = json.loads(trace.read_text())["states"]
    assert len(states) >= 2 and states[0]["inp"]["op"] == "init", trace
    inputs, expected = [], []
    for state in states:
        inp, rows = state["inp"], state["rows"]
        gates = "/".join(f"{integer(g['step'])}.{integer(g['exec'])}.{g['dec']}" for g in inp["gates"])
        sets = "/".join(f"{integer(s['step'])}.{integer(s['exec'])}." + "+".join(str(integer(v)) for v in s["sevs"])
                        for s in inp["sets"])
        inputs.append(";".join([inp["op"], gates, sets, inp["gate"], str(integer(inp["severity"])),
                                str(int(inp["confirmed"]))]))
        identities = "+".join(f"{integer(r['visit'])}.{integer(r['row'])}" for r in rows)
        expected.append(f"{state['reason']},{len(rows)},{identities}")
    return inputs, expected


def diverges(binary, traces, decode=steps_of):
    """The first trace and step where production differs, or None."""
    for trace in traces:
        inputs, expected = decode(trace)
        done = subprocess.run([str(binary), *inputs], capture_output=True, text=True, timeout=60)
        assert done.returncode == 0, (trace.name, done.returncode, done.stderr)
        actual = done.stdout.splitlines()
        assert len(actual) == len(expected), (trace.name, actual)
        for index, (want, got) in enumerate(zip(expected, actual, strict=True)):
            if want != got:
                return trace.name, index, want, got
    return None


faults = fault_controls.wanted("verify:loop-baseline", [
    *((name, "odin/loopbaseline/loopbaseline.odin", old) for name, old, _ in MUTANTS),
    *((name, "odin/loopbaseline/findings.odin", old) for name, old, _ in FINDING_MUTANTS),
])


def proofs_and_model():
    run("lean", [".raven/raven", "lean", "prove", "odin/loopbaseline/proofs/Baseline.lean"])
    run("quint-check", [".raven/raven", "quint", "check", "odin/loopbaseline/baseline.qnt"])
    traces = RUN / "traces"
    traces.mkdir()
    run("quint-run", ["quint", "run", MODEL, "--main=loop_baseline", "--invariant=inv", "--max-samples=1000",
                      "--max-steps=12", "--seed=12345", "--backend", "rust", "--verbosity=1"], cwd=RUN)
    run("quint-test", ["quint", "test", MODEL, "--main=loop_baseline", "--match=Test$", "--backend", "rust",
                       "--seed=12345", "--out-itf", traces / "{test}.itf.json"], cwd=RUN)
    witnesses = sorted(traces.iterdir())
    assert len(witnesses) == WITNESSES, witnesses
    for seed in SEEDS:
        run(f"quint-seed-{seed}", ["quint", "run", MODEL, "--main=loop_baseline", "--invariant=inv", "--max-samples=1",
                                   "--max-steps=16", f"--seed={seed}", "--backend", "rust",
                                   "--out-itf", traces / f"seed-{seed}.itf.json"], cwd=RUN)
    every = sorted(traces.iterdir())
    assert len(every) == WITNESSES + len(SEEDS), every
    clean = RUN / "replay"
    run("replay-build", ["odin", "build", HERE / "replay", "-vet", check_modes.tool(), f"-out:{clean}"])
    mismatch = diverges(clean, every)
    assert mismatch is None, f"production diverged from the model: {mismatch}"
    for name, old, new in MUTANTS if faults else ():
        binary = mutant(name, "replay", "loopbaseline.odin", old, new)
        assert diverges(binary, witnesses) is not None, f"mutant {name} survived the witnesses"
        print(f"ok   mutant {name} rejected", flush=True)


def mutant(name, consumer, source_name, old, new):
    """Build one consumer against a private copy with exactly one changed line."""
    tree = RUN / f"mutant-{name}"
    for folder in (*PURE, f"tests/loop_baseline/{consumer}"):
        (tree / folder).mkdir(parents=True)
        for source in sorted((ROOT / folder).iterdir()):
            if source.suffix == ".odin" and not source.name.endswith("_test.odin"):
                shutil.copyfile(source, tree / folder / source.name)
    target = tree / "odin/loopbaseline" / source_name
    text = target.read_text()
    assert text.count(old) == 1, f"mutant {name} must match exactly once"
    target.write_text(text.replace(old, new))
    binary = RUN / f"replay-{name}"
    run(f"mutant-{name}", ["odin", "build", tree / "tests/loop_baseline" / consumer, check_modes.tool(), f"-out:{binary}"], cwd=tree)
    return binary


def finding_proof_and_model():
    run("lean-findings", [".raven/raven", "lean", "prove", "odin/loopbaseline/proofs/Findings.lean"])
    run("quint-check-findings", [".raven/raven", "quint", "check", "odin/loopbaseline/findings.qnt"])
    traces = RUN / "finding-traces"
    traces.mkdir()
    run("quint-run-findings", ["quint", "run", FINDING_MODEL, "--main=loop_findings", "--invariant=inv",
                               "--max-samples=1000", "--max-steps=8", "--seed=12345", "--backend", "rust",
                               "--verbosity=1"], cwd=RUN)
    run("quint-test-findings", ["quint", "test", FINDING_MODEL, "--main=loop_findings", "--match=Test$", "--backend",
                                "rust", "--seed=12345", "--out-itf", traces / "{test}.itf.json"], cwd=RUN)
    witnesses = sorted(traces.iterdir())
    assert len(witnesses) == FINDING_WITNESSES, witnesses
    for seed in SEEDS:
        run(f"quint-findings-seed-{seed}", ["quint", "run", FINDING_MODEL, "--main=loop_findings", "--invariant=inv",
                                            "--max-samples=1", "--max-steps=16", f"--seed={seed}", "--backend", "rust",
                                            "--out-itf", traces / f"seed-{seed}.itf.json"], cwd=RUN)
    every = sorted(traces.iterdir())
    assert len(every) == FINDING_WITNESSES + len(SEEDS), every
    clean = RUN / "findings-replay"
    run("findings-replay-build", ["odin", "build", HERE / "findings_replay", "-vet", check_modes.tool(), f"-out:{clean}"])
    mismatch = diverges(clean, every, finding_steps_of)
    assert mismatch is None, f"production diverged from the finding model: {mismatch}"
    for name, old, new in FINDING_MUTANTS if faults else ():
        binary = mutant(name, "findings_replay", "findings.odin", old, new)
        caught = diverges(binary, witnesses, finding_steps_of)
        assert caught is not None, f"mutant {name} survived the finding witnesses"
        if name == "missing-as-empty":
            # The observable is a published result where the model has none.
            _, _, want, got = caught
            assert want.startswith("Missing_Set,0,") and got.startswith("None,"), caught
        print(f"ok   mutant {name} rejected", flush=True)


def command_line():
    binaries = {}
    for mode in check_modes.select(("none", "speed")):
        binary = RUN / f"noko-{mode}"
        run(f"build-{mode}", ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", "odin/cmd/noko", "-vet",
                              "-vet-packages:main,aicli,pdfcli,flowgraph,flowapi,flowrun,operator,loopbaseline,loopbaselinecli",
                              f"-o:{mode}", f"-out:{binary}"])
        run(f"link-{mode}", ["python", "-B", "odin/catalog/check_link.py", binary])
        binaries[mode] = binary
    sys.path.insert(0, str(HERE))
    import cli
    work = RUN / "cases"
    work.mkdir(mode=0o700)
    cli.run(binaries["none"], check_modes.path(binaries, "speed"), work)


boundaries()
native()
proofs_and_model()
finding_proof_and_model()
command_line()
print(f"verify:loop-baseline passed. Logs under {RUN}")
