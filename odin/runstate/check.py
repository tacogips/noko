"""Compare compiled recovery decisions and run source-level negative controls."""
import os
import json
from pathlib import Path
import shutil
import subprocess
import tempfile
import sys
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
CASES = {
    "fence": ("admission.odin", "entry.key == key && entry.phase",
              "entry.key.ticket == key.ticket && entry.phase", "takeover", 7, "dispatch"),
    "ambiguous": ("transition.odin", "case .Ambiguous: freeze(s, &r, .Ambiguous)",
                  "case .Ambiguous: freeze(s, &r, .Internal)", "takeover", 9, "recover"),
    "order": ("journal.odin", "for b in s.items[i][:size]", "for b in s.items[n-1-i][:size]",
              "reverse", 12, "success"),
}


MISMATCHES = {
    "fence": [
        "field status: expected Stale actual Prepared",
        "field cur.rev: expected 7 actual 8",
        "field cur.phase: expected [3, 1, 1, 0] actual [3, 2, 1, 0]",
        "field cur.dispatched: expected [1, 0, 0, 0] actual [1, 4, 0, 0]",
    ],
    "ambiguous": ["field cur.terminal: expected 7 actual 9"],
    "order": ["field cur.result: expected [1, 2, 3, 4] actual [1, 2, 3, 0]"],
}


def verify():
    faults = fault_controls.wanted("test:runstate", [
        (name, HERE / path, old) for name, (path, old, *_) in CASES.items()
    ])
    out = Path(tempfile.mkdtemp(prefix="runstate-kernel.", dir=ROOT / ".raven"))
    print(out, flush=True)

    def run(name, *args, code=0, env=None):
        result = subprocess.run(args, cwd=ROOT, env=env, timeout=240,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        (out / (name+".log")).write_bytes(result.stdout)
        if result.returncode != code:
            raise ValueError(f"{name} exit {result.returncode}: {result.stdout[-1200:]}")
        return result.stdout

    lean = Path(subprocess.check_output(["mise", "where", "github:leanprover/lean4"], cwd=ROOT, text=True).strip()) / "bin/lean"
    proof = HERE / "proofs/Runstate.lean"
    run("lean-build", lean, "-DwarningAsError=true", "-o", out/"Runstate.olean", proof.relative_to(ROOT))
    rows = run("lean", lean, "-DwarningAsError=true", "--run", HERE/"proofs/Vectors/Priority.lean",
               env=dict(os.environ, LEAN_PATH=str(out)))
    if len(rows.splitlines()) != 3200 or len(set(rows.splitlines())) != 3200:
        raise ValueError("incomplete priority grid")
    run("quint", "quint", "test", HERE/"model.qnt", "--match", "_run$", "--backend", "rust",
        "--seed", "12345", "--max-samples", "1", "--out-itf", out/"{test}.itf.json")
    traces = sorted(out.glob("*_run.itf.json"))
    required = {"forward", "reverse", "takeover", "duplicate", "cancel", "budget", "timeout", "stall",
                "lost", "progress", "sampled", "regression"}
    if not {case + "_run.itf.json" for case in required}.issubset(p.name for p in traces):
        raise ValueError("missing directed traces")

    stage = out/"odin/runstate"
    stage.mkdir(parents=True)
    (out/"vendor").symlink_to(ROOT/"vendor", target_is_directory=True)
    # Odin resolves flowplan's #load from the staged package path even
    # when the package is linked and the executable is not a test.
    fixture = Path("examples/workflows/fanout.json")
    (out/fixture).parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(ROOT/fixture, out/fixture)
    for p in (ROOT/"odin").iterdir():
        if p.is_dir() and p != HERE:
            (stage.parent/p.name).symlink_to(p, target_is_directory=True)
    for p in HERE.glob("*.odin"):
        shutil.copyfile(p, stage/p.name)
    shutil.copytree(HERE/"replay", stage/"replay")
    for mode in check_modes.select(("none", "speed")):
        def build(source, name):
            exe = out/(mode+"-"+name)
            run(exe.name+"-build", "odin", "build", source, "-vet", "-o:"+mode, "-out:"+str(exe))
            return exe

        vectors = build(HERE/"vectors", "vectors")
        if run(vectors.name, vectors) != rows:
            raise ValueError("priority mismatch "+mode)
        consumer = build(HERE/"consumer", "consumer")
        if run(consumer.name, consumer) != b"runstate consumer ok: 5 allocation sites, 196633 bytes\n":
            raise ValueError("consumer coverage changed "+mode)
        print(mode, "3200 priority decisions, 5 allocation failures and maximum fanout join passed", flush=True)

    def baseline(name, selected=None):
        exe = build(stage/"replay", name)
        cases = traces if selected is None else [selected]
        if run(name, exe, *cases) != f"Replayed {len(cases)} traces (runstate) leaks=0 bad_frees=0\n".encode():
            raise ValueError("incomplete replay "+name)

    baseline("optimized")
    mode = "none"
    baseline("clean")
    for label, expected in [
        ("empty", "kind BAD_TRACE"), ("extra", "Unexpected_Field"),
        ("missing", "action: Missing_Field: cancel"),
        ("bad_bool", "action: Type_Mismatch: expected bool"),
        ("bad_slot", "action: Type_Mismatch: input outside model"),
        ("short_phase", "state: Type_Mismatch: expected four tickets"),
        ("negative", "action: Overflow: -1"),
    ]:
        obj = json.loads((out/"forward_run.itf.json").read_bytes())
        row = obj["states"][1]
        action = row["inp"]
        if label == "empty":
            obj["states"] = []
        elif label == "extra":
            action["unknown"] = True
        elif label == "missing":
            del action["cancel"]
        elif label == "bad_bool":
            action["cancel"] = "false"
        elif label == "bad_slot":
            action["slot"] = {"#bigint": "4"}
        elif label == "short_phase":
            row["cur"]["phase"].pop()
        elif label == "negative":
            action["now"] = {"#bigint": "-1"}
        probe = out/(label+".json")
        probe.write_text(json.dumps(obj))
        if expected not in run(label, out/"none-clean", probe, code=1).decode():
            raise ValueError("wrong rejection "+label)
    for name, (path, old, new, case, step, op) in CASES.items() if faults else ():
        trace = out/(case+"_run.itf.json")
        baseline(name+"-pristine", trace)
        source = stage/path
        original = source.read_text()
        if original.count(old) != 1:
            raise ValueError("invalid mutation site "+name)
        source.write_text(original.replace(old, new))
        try:
            exe = build(stage/"replay", name)
            output = run(name, exe, trace, code=1).decode().splitlines()
            header = f"{trace} step {step} action {op} kind STATE_MISMATCH"
            if output[:1] != [header]:
                raise ValueError(f"unexpected {name} failure {output}")
            fields = [line.strip() for line in output if line.strip().startswith("field ")]
            if fields != MISMATCHES[name] or len(output) != 5 + len(fields):
                raise ValueError(f"unexpected {name} mismatches {output}")
            print(name, fields, flush=True)
        finally:
            source.write_text(original)
        if source.read_bytes() != (HERE/path).read_bytes():
            raise ValueError("source drift "+path)
        baseline(name+"-restored", trace)


if __name__ == "__main__":
    verify()
