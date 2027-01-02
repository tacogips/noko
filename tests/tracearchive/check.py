"""Replay the six excluded ITFs on the reviewed, pinned native controls."""

from copy import deepcopy
from pathlib import Path
import hashlib
import os
import re
import signal
import sys

from archive import decode, Failure, integer, inventory, RECORDINGS, regular, require, U16, U32, validate
from diagnostics import HEADER, Mismatch, mismatch, strict_fit_refusal
from native import (BINDINGS, EXTRACTED, GATE, GATE_FILES, HELPER, PROOF, RATE, RATE_FILES,
                    ROOT, Run, digest, write_json)

sys.path.insert(0, str(ROOT / "scripts"))
import check_modes  # noqa: E402
from odin_paths import build_dir  # noqa: E402


ATTR = "-custom-attribute:raven_checked,raven_wrap"
VET = ["-vet", "-vet-nil-deref", "-vet-uninitialized", "-vet-atomic-access"]
GATE_REPLAY = f"{GATE}/replay"
# Exact Stage 7 replacements. Each source tree starts from the authenticated blob.
GATE_MUTATIONS = {
    "gate.arming_overflow": ("return min(ticks + 1, ARM_TICKS)", "return min(ticks + 255, ARM_TICKS)"),
    "gate.no_fault_latch": ("        if ev == .Reset {", "        if ev == .Reset || ev == .Tick {"),
    "gate.open_above_threshold": (
        "if s.arm_ticks >= ARM_TICKS && safe_to_open(s.pressure, s.threshold) {",
        "if s.arm_ticks >= ARM_TICKS {"),
}
ODIN_QUINT = "ODIN != QUINT"
LEAN_QUINT = "LEAN != QUINT"
ODIN_LEAN = "ODIN != LEAN"
MISMATCHES = {
    "gate.arming_overflow": Mismatch(6, "Update", "STATE_MISMATCH", (("", "st.arm_ticks", "1", "3"),)),
    "gate.no_fault_latch": Mismatch(6, "Update", "STATE_MISMATCH",
                                   (("", "st.mode", "Fault", "Closed"),
                                    ("", "result", "Accepted(false)", "Accepted(true)"))),
    "gate.open_above_threshold": Mismatch(4, "Update", "STATE_MISMATCH", (("", "st.mode", "Arming", "Open"),)),
    "rate_limiter.odin": Mismatch(13, "Consume", "CONTRACT_DIVERGENCE",
                                 ((ODIN_QUINT, "rejected", "0", "1"), (ODIN_LEAN, "rejected", "0", "1")),
                                 (ODIN_QUINT, ODIN_LEAN)),
    "rate_limiter.lean": Mismatch(13, "Consume", "CONTRACT_DIVERGENCE",
                                 ((LEAN_QUINT, "rejected", "0", "1"), (ODIN_LEAN, "rejected", "1", "0")),
                                 (LEAN_QUINT, ODIN_LEAN)),
    "rate_limiter.quint": Mismatch(1, "Consume", "CONTRACT_DIVERGENCE",
                                  ((ODIN_QUINT, "consumed", "1", "0"), (LEAN_QUINT, "consumed", "1", "0")),
                                  (ODIN_QUINT, LEAN_QUINT)),
}


def plain_mode():
    return f"-o:{check_modes.select(('none', 'speed'))[0]}"


def codegen(run, label, cwd, package):
    return run.recorded(f"{label}-codegen",
                        [run.raven, "quint", "check-codegen", f"{package}/raven.model.json"], cwd,
                        kind="codegen", inputs=run.staged[cwd])


def gate_build(run, label, cwd):
    binary = cwd / "out/replay"
    binary.parent.mkdir()
    run.command(f"{label}-check", [run.odin, "check", GATE_REPLAY, *VET, ATTR], cwd)
    run.command(f"{label}-build", [run.odin, "build", GATE_REPLAY, f"-out:{binary}", plain_mode(), ATTR], cwd)
    require(binary.is_file() and os.access(binary, os.X_OK), f"{label}: missing native runner")
    return binary


def clean_replay(run, label, binary, *traces):
    shrink_inputs(run, binary)
    result = run.command(label, [binary, *traces], binary.parent)
    require(not any(HEADER.fullmatch(line) for line in result.text().splitlines()),
            f"{label}: success contains a failure; logs at {result.directory}")


def native_mismatch(run, label, binary, trace, expected):
    shrink_inputs(run, binary)
    result = run.command(label, [binary, trace], binary.parent, expect=1)
    try:
        mismatch(result.status, result.stdout.decode(), result.stderr.decode(), trace, expected)
    except Failure as error:
        raise Failure(f"{error}; logs at {result.directory}") from error
    return result.directory


def replace_once(path, old, new):
    before = regular(path)
    old, new = old.encode(), new.encode()
    require(before.count(old) == 1 and new not in before and old != new, f"mutation does not apply exactly once: {path}")
    after = before.replace(old, new, 1)
    path.write_bytes(after)
    require(regular(path) == after and after.replace(new, old, 1) == before,
            f"mutation altered unrelated bytes: {path}")
    return hashlib.sha256(after).hexdigest()


def lean_build(run, label, cwd, proof, init):
    out = cwd / "out"
    out.mkdir()
    binary = out / "verify"
    names = ("libraven_rl.dylib", "libraven_rl.so")
    selected = names[0] if sys.platform == "darwin" else names[1]
    library = out / selected

    def check_products(result):
        require(binary.is_file() and binary.resolve(strict=True) == binary and os.access(binary, os.X_OK),
                f"{label}: missing linked verify executable; logs at {result.directory}")
        libraries = [out / name for name in names if os.path.lexists(out / name)]
        require(libraries == [library] and library.resolve(strict=True) == library and library.is_file(),
                f"{label}: expected one local compiled raven_rl library; logs at {result.directory}")
        library_probe(run, label, binary, init, library)

    run.recorded(f"{label}-build", [run.raven, "lean", "build", proof, RATE], cwd,
                 kind="lean-build", inputs=(*run.staged[cwd], cwd / proof),
                 outputs={"verify": binary, selected: library}, validate=check_products, extra={
                     "RAVEN_LEAN_OUT": "out", "RAVEN_LEAN_LIB": "raven_rl", "RAVEN_LEAN_PACKAGE": "main",
                     "RAVEN_LEAN_BINDINGS": BINDINGS, "RAVEN_LEAN_BIN": "out/verify",
                     "RAVEN_LEAN_OLEAN": str(out / "olean"),
                 })
    return binary, library


def library_probe(run, label, binary, trace, library):
    # Observe the library actually initialized by the OS loader during a
    # successful call through each binary, including the Odin-only mutant.
    if sys.platform == "darwin":
        extra = {"DYLD_PRINT_LIBRARIES": "1"}
        pattern = r"^dyld\[\d+\]:\s+(?:<[^>]+>\s+)?(.*/libraven_rl\.dylib)$"
    elif sys.platform.startswith("linux"):
        extra = {"LD_DEBUG": "libs"}
        pattern = r"^\s*\d+:\s+calling init:\s+(.*/libraven_rl\.so)\s*$"
    else:
        raise Failure(f"unsupported dynamic loader for {sys.platform}")
    before = (run.inputs.file(binary), run.inputs.file(library))
    result = run.command(f"{label}-loader", [binary, trace], binary.parent, extra)
    loaded = re.findall(pattern, result.stderr.decode(), re.M)
    require(len(loaded) == 1 and Path(loaded[0]).resolve() == library,
            f"{label}: loaded a different raven_rl library; logs at {result.directory}")
    require(before == (run.inputs.file(binary), run.inputs.file(library)),
            f"{label}: runner or library changed during loader probe; logs at {result.directory}")
    run.libraries[binary] = library, before
    write_json(result.directory / "library.json",
               {"path": str(library), "sha256": digest(library), "runner_sha256": digest(binary)})


def shrink_inputs(run, binary):
    if binary not in run.libraries:
        return (binary,)
    library, inspected = run.libraries[binary]
    require(inspected == (run.inputs.file(binary), run.inputs.file(library)),
            f"runner or library changed after loader probe: {binary}")
    return binary, library


def same_json(left, right):
    """Comparison preserving JSON value types (including booleans vs integers)."""
    if type(left) is not type(right):
        return False
    if type(left) is dict:
        return left.keys() == right.keys() and all(same_json(left[k], right[k]) for k in left)
    if type(left) is list:
        return len(left) == len(right) and all(same_json(a, b) for a, b in zip(left, right))
    return left == right


def prefix(doc, count):
    return dict(doc, states=doc["states"][:count])


def witness(run, target, binary, clean, doc, traces):
    trace = ROOT / RECORDINGS[target].path
    expected = MISMATCHES[target]
    require(len(doc["states"]) == expected.step + 1, f"{target}: recorded mismatch must be the last row")
    original_log = native_mismatch(run, f"{target}-original", binary, trace, expected)
    for count in range(1, expected.step + 1):
        shorter = traces / f"{target}.prefix-{count}.itf.json"
        write_json(shorter, prefix(doc, count))
        clean_replay(run, f"{target}-prefix-{count}", binary, shorter)
    short = traces / f"{target}.shrunk.itf.json"
    # Stable command paths preserve path-sensitive shrink output and logs.
    # Replay the byte-checked result using this invocation's retained witness.
    destination = run.work / short.name

    def check_prefix(result):
        reduced = decode(regular(destination))
        validate(reduced, RECORDINGS[target])
        require(same_json(reduced, prefix(doc, expected.step + 1)),
                f"{target}: shrink changed the minimal original prefix; logs at {result.directory}")

    shrink = shrink_command(run, f"{target}-shrink", trace, destination, binary, check_prefix)
    with short.open("xb") as output:
        output.write(regular(destination))
    replay_log = native_mismatch(run, f"{target}-witness", binary, short, expected)
    if target != "rate_limiter.quint":
        clean_replay(run, f"{target}-clean-witness", clean, short)
    run.verdicts.append({
        "id": target, "recording": RECORDINGS[target].path, "step": expected.step,
        "action": expected.action, "kind": expected.kind, "fields": expected.fields,
        "pairs": expected.pairs, "original_log": str(original_log), "shrink_log": str(shrink.directory),
        "witness_log": str(replay_log), "witness": str(short), "witness_sha256": digest(short),
    })


def gate_inputs(documents):
    for target, pressure in (("gate.arming_overflow", 101), ("gate.no_fault_latch", 0),
                             ("gate.open_above_threshold", 101)):
        rows = documents[target]["states"]
        action = rows[MISMATCHES[target].step]["last"]
        require(action["tag"] == "Update" and action["value"]["ev"]["tag"] == "Event_Tick"
                and integer(action["value"]["pressure"], 0, U16, "witness pressure") == pressure,
                f"{target}: unexpected witness input")
    stuck = documents["gate.no_fault_latch"]["states"]
    require(any(row["last"]["tag"] == "Sense" and integer(row["last"]["value"], 0, U16, "Sense") == 65000
                for row in stuck[:-1]), "Fault witness lacks Sense(65000)")
    arming = documents["gate.arming_overflow"]["states"]
    require(sum(row["last"]["tag"] == "Init" for row in arming) == 2, "arming witness lost its second Init")
    opened = documents["gate.open_above_threshold"]["states"][-1]
    require(integer(opened["st"]["threshold"], 0, U16, "opening threshold") == 100,
            "open-above-threshold witness lost its threshold")


def gate_matrix(run, documents, traces):
    gate_inputs(documents)
    label = "gate-clean"
    cwd = run.tree(label, GATE_FILES)
    codegen(run, label, cwd, GATE_REPLAY)
    clean = gate_build(run, label, cwd)
    inputs = [ROOT / RECORDINGS[target].path for target in GATE_MUTATIONS]
    for trace in inputs:
        clean_replay(run, f"{label}-{trace.stem}", clean, trace)
    clean_replay(run, f"{label}-batch", clean, *sorted(inputs))
    for target, (old, new) in GATE_MUTATIONS.items():
        cwd = run.tree(target, GATE_FILES)
        source = cwd / GATE / "gate_controller.odin"
        changed = replace_once(source, old, new)
        write_json(run.evidence / f"{target}-mutation.json", {
            "path": str(source.relative_to(cwd)), "old": old, "new": new,
            "mutant_sha256": changed, "model_sha256": digest(cwd / EXTRACTED),
        })
        binary = gate_build(run, target, cwd)
        witness(run, target, binary, clean, documents[target], traces)
    return clean


def limiter_matrix(run, documents, traces):
    source_doc = documents["rate_limiter.odin"]
    require(same_json(source_doc, documents["rate_limiter.lean"]), "long limiter recordings disagree")
    good_prefix = prefix(source_doc, 2)
    corrupted = deepcopy(good_prefix)
    changed = corrupted["states"][1]
    require(changed["consumed"] == {"#bigint": "0"}
            and integer(changed["rejected"], 0, U32, "Consume(1) rejected") == 1, "unexpected intact limiter prefix")
    changed["consumed"] = 1
    require(same_json(corrupted, documents["rate_limiter.quint"]), "saved Quint perturbation is not the single field edit")
    for target in ("rate_limiter.odin", "rate_limiter.lean", "rate_limiter.quint"):
        row = documents[target]["states"][MISMATCHES[target].step]
        cost = 1 if target.endswith(".quint") else 0
        require(row["last"]["tag"] == "Consume" and integer(row["last"]["value"], 0, U32, "witness cost") == cost,
                f"{target}: expected Consume({cost}) witness")
    intact = traces / "rate_limiter.intact.itf.json"
    write_json(intact, good_prefix)
    init = traces / "rate_limiter.init.itf.json"
    write_json(init, prefix(source_doc, 1))

    cwd = run.tree("rate-clean", RATE_FILES)
    codegen(run, "rate-clean", cwd, RATE)
    clean_cwd = cwd
    clean, clean_lib = lean_build(run, "rate-clean", cwd, PROOF, init)
    inputs = [ROOT / RECORDINGS[key].path for key in ("rate_limiter.odin", "rate_limiter.lean")]
    for trace in inputs:
        clean_replay(run, f"rate-clean-{trace.stem}", clean, trace)
    clean_replay(run, "rate-clean-batch", clean, *sorted(inputs))
    clean_replay(run, "rate-quint-intact-prefix", clean, intact)

    odin_cwd = run.tree("rate-odin", RATE_FILES)
    binary = odin_cwd / "out/verify"
    binary.parent.mkdir()
    run.command("rate-odin-build", [run.odin, "build", RATE, plain_mode(), f"-out:{binary}",
                                    "-define:RAVEN_RL_MUTANT=true",
                                    f'-extra-linker-flags:-L"{clean_lib.parent}" -Wl,-rpath,"{clean_lib.parent}"'], odin_cwd)
    library_probe(run, "rate-odin", binary, init, clean_lib)
    witness(run, "rate_limiter.odin", binary, clean, source_doc, traces)

    lean_cwd = run.tree("rate-lean", RATE_FILES)
    (lean_cwd / "rl").mkdir()
    mutant = "rl/MutantSemantics.lean"
    run.command("rate-lean-mutate", [run.python, "-B", HELPER, "lean-semantics", mutant], lean_cwd)
    proof = regular(lean_cwd / PROOF).decode()
    head, marker, _ = proof.partition("\n-- PROOFS\n")
    old, new = "if cost ≤ s.tokens then", "if cost < s.tokens then"
    require(marker and head.count(old) == 1 and new not in head, "Lean semantic edit anchor differs")
    want = head.replace(old, new, 1) + "\ntheorem mutant_placeholder : True := trivial\n"
    require(regular(lean_cwd / mutant) == want.encode(), "Lean semantics-only control differs from Stage 5")
    proof_control(run, clean_cwd, proof, old, new)
    mutated, mutant_lib = lean_build(run, "rate-lean", lean_cwd, mutant, init)
    require(digest(clean_lib) != digest(mutant_lib), "compiled Lean mutant library did not change")
    witness(run, "rate_limiter.lean", mutated, clean, documents["rate_limiter.lean"], traces)
    witness(run, "rate_limiter.quint", clean, clean, documents["rate_limiter.quint"], traces)
    return clean


def proof_control(run, clean_cwd, proof, old, new):
    # This mutant keeps all the original proofs and never enters the executable build.
    relative = "rl/MutantFull.lean"
    cwd = run.tree("rate-lean-proof", RATE_FILES)
    (cwd / "rl").mkdir()
    run.command("rate-lean-proof-mutate", [run.python, "-B", HELPER, "lean-full", relative], cwd)
    mutated = regular(cwd / relative)
    require(mutated == proof.replace(old, new, 1).encode(), "Lean full mutant changed more than the fit condition")
    captured = run.evidence / "proofs"
    captured.mkdir()
    (captured / "RateLimiter.lean").write_bytes(proof.encode())
    (captured / "MutantFull.lean").write_bytes(mutated)
    write_json(captured / "inputs.json", {path.name: digest(path) for path in captured.glob("*.lean")})
    clean = clean_cwd / PROOF
    require(regular(clean) == proof.encode(), "clean proof differs from the authenticated mutation input")

    def refuse(result):
        strict_fit_refusal(result, cwd, relative, mutated.decode())

    for label, tree, source, expect, judge in (
        ("rate-lean-proof-clean", clean_cwd, PROOF, 0, None),
        ("rate-lean-proof-mutant", cwd, relative, 1, refuse),
    ):
        path = tree / source
        run.recorded(label, [run.raven, "lean", "prove", source], tree, kind="lean-proof",
                     inputs=(path, *run.staged[tree]), expect=expect, validate=judge, extra={
                         "RAVEN_LEAN_SRC": str(path.parent),
                         "RAVEN_LEAN_OLEAN": str(tree / "proof-olean"),
                     })


def malformed_controls(run, gate_clean, rate_clean, docs, traces):
    gate_target = "gate.no_fault_latch"
    base = prefix(docs[gate_target], 2)
    malformed = {
        "duplicate": (b'{"states":[{"a":1,"a":2}]}\n', "kind PARSE"),
        "empty": (b'{"states":[]}\n', "missing states"),
        "truncated": (b'{"states":[', "kind PARSE"),
    }
    for label, (data, diagnostic) in malformed.items():
        path = traces / f"bad-{label}.itf.json"
        path.write_bytes(data)
        for runner_label, binary in (("gate", gate_clean), ("rate", rate_clean)):
            rejected(run, f"{runner_label}-{label}", binary, path, diagnostic)
    for label, value, diagnostic in (
        ("tag", {"tag": "Unknown", "value": {"#tup": []}}, "kind DECODE"),
        ("range", {"tag": "Sense", "value": {"#bigint": "65536"}}, "kind ACTION_REJECTED"),
    ):
        bad = deepcopy(base)
        bad["states"][1]["last"] = value
        path = traces / f"bad-{label}.itf.json"
        write_json(path, bad)
        rejected(run, f"gate-{label}", gate_clean, path, diagnostic, step=1)
    bad = deepcopy(base)
    bad["states"][1]["prev_faults"] = {"#bigint": "1"}
    path = traces / "bad-gate-prev-faults.itf.json"
    write_json(path, bad)
    native_mismatch(run, "gate-auxiliary", gate_clean, path,
                    Mismatch(1, "Step", "STATE_MISMATCH", (("", "prev_faults", "1", "0"),)))


def shrink_command(run, label, source, output, runner, validate, *, refusal=False, missing=False):
    inputs = (source,) if missing else (source, *shrink_inputs(run, runner))
    return run.recorded(label, [run.raven, "quint", "shrink", source, output, "--runner", runner], run.work,
                        kind="shrink", inputs=inputs, missing_inputs=(runner,) if missing else (),
                        outputs={} if refusal else {"witness.itf.json": output},
                        absent=(output,) if refusal else (), expect=None if refusal else 0,
                        validate=validate)


def shrink_refusals(run, clean):
    source = ROOT / RECORDINGS["gate.open_above_threshold"].path
    crash = run.work / "exit7"
    crash.write_text("#!/bin/sh\nexit 7\n")
    crash.chmod(0o700)
    for label, runner, diagnostic in (
        ("passing", clean, "Trace passes replay"),
        ("exit7", crash, "crashed or failed without a step diagnostic"),
        ("missing", run.work / "missing-runner", None),
    ):
        output = run.work / f"refused-{label}.itf.json"

        def check_refusal(result):
            require(result.status > 0, f"shrink {label} runner was not refused; logs at {result.directory}")
            require(result.text().strip() and (diagnostic is None or diagnostic in result.text()),
                    f"shrink {label} refusal lacks its diagnostic; logs at {result.directory}")

        shrink_command(run, f"shrink-refuses-{label}", source, output, runner, check_refusal,
                       refusal=True, missing=label == "missing")


def rejected(run, label, binary, trace, diagnostic, step=None):
    shrink_inputs(run, binary)
    result = run.command(label, [binary, trace], binary.parent, expect=1)
    output = result.text()
    require(diagnostic in output and "STATE_MISMATCH" not in output and "CONTRACT_DIVERGENCE" not in output,
            f"{label}: unexpected malformed-input diagnostic; logs at {result.directory}")
    if step is not None:
        headers = [line for line in output.splitlines() if HEADER.fullmatch(line)]
        require(len(headers) == 1 and headers[0].startswith(f"{trace} step {step} action ")
                and headers[0].endswith(diagnostic), f"{label}: wrong step diagnostic; logs at {result.directory}")


def main():
    status = 1
    problem = None
    run = None
    try:
        run = Run(build_dir(ROOT))
        run.prepare()
        documents = inventory(ROOT)
        run.configure()
        checkout = run.command("noko-head", [run.git, "rev-parse", "HEAD"], ROOT)
        write_json(run.evidence / "inputs.json", {
            "noko_commit": checkout.stdout.decode().strip(),
            "reviewed_design_commit": "5a7adcccbda91bfa58efef292180a97db8fad231",
            "archive": {target: {"path": item.path, "blob": item.object_id, "rows": item.rows}
                        for target, item in RECORDINGS.items()},
            "manifest_sha256": digest(ROOT / "raven.json"),
            "check_sha256": {path.name: digest(path) for path in sorted(Path(__file__).parent.glob("*.py"))},
        })
        run.pinned_sources()
        traces = run.evidence / "traces"
        traces.mkdir()
        gate_clean = gate_matrix(run, documents, traces)
        rate_clean = limiter_matrix(run, documents, traces)
        malformed_controls(run, gate_clean, rate_clean, documents, traces)
        shrink_refusals(run, gate_clean)
        require([item["id"] for item in run.verdicts] == list(MISMATCHES), "incomplete or repeated archive verdict")
        status = 0
    except (Failure, OSError, ValueError) as error:
        problem = str(error)
        print(f"tracearchive: {problem}", file=sys.stderr)
    finally:
        if run is not None:
            status = run.finish(status, problem)
    if status == 0:
        for verdict in run.verdicts:
            print(f"{verdict['id']}: verified replay divergence and shrink")
    return status


if __name__ == "__main__":
    def interrupted(number, _frame):
        raise Failure(f"interrupted by signal {number}")

    signal.signal(signal.SIGTERM, interrupted)
    signal.signal(signal.SIGHUP, interrupted)
    raise SystemExit(main())
