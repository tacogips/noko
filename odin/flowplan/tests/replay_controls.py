"""Run isolated corruption checks against actual Raven-generated ITF prefixes."""
from pathlib import Path
import json
import re
import subprocess
import sys
import tempfile
sys.path.append(str(Path(__file__).resolve().parents[3] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

SOURCE = Path(__file__).resolve().parents[1]
ROOT = SOURCE.parents[1]


def run(command, log):
    result = subprocess.run(command, cwd=ROOT, capture_output=True, text=True, timeout=180)
    output = result.stdout + result.stderr
    log.write_text(f"{command!r}\nexit={result.returncode}\n" + output)
    return result.returncode, output


def require(ok, message):
    if not ok:
        raise ValueError(message)


def witnesses(directory):
    chosen = {}
    for file in sorted(directory.glob("*.itf.json")):
        trace = json.loads(file.read_text())
        require(trace["#meta"]["source"] == "odin/flowplan/model.qnt", "wrong model")
        routed = False
        for index, row in enumerate(trace["states"]):
            # A flipped arm diverges on the first route. A later matching
            # output in that trace cannot isolate its own expected mismatch.
            if row["op"] == "route":
                if routed:
                    continue
                routed = True
            case = (row["result"], row["arg"])
            if case not in chosen:
                chosen[case] = dict(trace, states=trace["states"][:index+1])
    return chosen


def main(directory):
    cases = [
        ("arm", ("local", "yes"), "inspect.odin", ".equals) != output", ".equals) == output",
         "target", "1", "2"),
        ("same-size", ("local", "yet"), "inspect.odin",
         "material(b.pool,b.graph.edges[index].equals) != output",
         "len(material(b.pool,b.graph.edges[index].equals)) != len(output)", "target", "2", "1"),
        ("requirement", ("denyDependency", "noDependency"), "plan.odin",
         "if !found {return {code=.Denied,denial=.Dependency",
         "if !found && b.n_deps == 0 {return {code=.Denied,denial=.Dependency",
         "result", "denyDependency", "admitted"),
        ("precedence", ("syntax", "badTail"), "../launchvalues/tape.odin",
         "if s.depth == 0 {return}", "if s.depth == 0 {s.code = .None; return}",
         "result", "syntax", "missingParent"),
    ]
    faults = fault_controls.wanted("test:flowplan", [
        (name, SOURCE / rel, old) for name, _, rel, old, *_ in cases
    ])
    traces = witnesses(directory)
    work = Path(tempfile.mkdtemp(dir=ROOT / ".raven", prefix="flowplan-controls."))
    print("evidence", work, flush=True)
    base = work / "odin/flowplan"
    (base / "replay").mkdir(parents=True)
    (work / "vendor").symlink_to(ROOT / "vendor", target_is_directory=True)
    # flowplan's local imports, staged outside `originals`.
    for package in ("odin/agentaccess", "odin/datastep", "odin/statestep", "odin/cachepolicy",
                    "odin/stdoutprojection", "odin/launchvalues"):
        (work / package).mkdir(parents=True)
        for source in (ROOT / package).glob("*.odin"):
            if not source.name.endswith("_test.odin"):
                (work / package / source.name).write_bytes(source.read_bytes())
    files = [*SOURCE.glob("*.odin"), *SOURCE.glob("replay/*.odin")]
    originals = {p.relative_to(SOURCE): p.read_bytes() for p in files if not p.name.endswith("_test.odin")}
    tape = Path("../launchvalues/tape.odin")
    originals[tape] = (SOURCE / tape).read_bytes()
    for rel, payload in originals.items():
        (base / rel).write_bytes(payload)
    pristine_runner = work / "clean"
    code, _ = run(["odin", "build", str(base / "replay"), *check_modes.plain(), "-vet", f"-out:{pristine_runner}"],
                  work / "clean.build.log")
    require(code == 0, "flowplan baseline did not build")
    for name, key, rel, old, new, field, expected, actual in cases:
        trace = traces[key]
        witness = work / (name + ".itf.json")
        witness.write_text(json.dumps(trace))
        index = len(trace["states"]) - 1
        action = trace["states"][-1]["op"]
        path = base / rel
        original = originals[Path(rel)].decode()
        require(original.count(old) == 1, f"changed mutation anchor {name}")
        for stage in ("original", "mutant", "restored") if faults else ("original",):
            if faults and stage == "mutant":
                path.write_text(original.replace(old, new))
            else:
                path.write_text(original)
            prefix = name + "-" + stage
            runner = pristine_runner
            if stage != "original":
                runner = work / prefix
                code, _ = run(["odin", "build", str(base / "replay"), *check_modes.plain(), "-vet", "-out:" + str(runner)],
                              work / (prefix + ".build.log"))
                require(code == 0, "build failed " + prefix)
            code, output = run([str(runner), str(witness)], work / (prefix + ".log"))
            if stage == "mutant":
                marker = f"step {index} action {action} kind STATE_MISMATCH"
                fields = [f"field {field}: expected {expected} actual {actual}"]
                if name == "requirement":
                    fields.append("field allowed: expected false actual true")
                require(code == 1 and output.count("STATE_MISMATCH") == 1
                        and output.splitlines()[0] == f"{witness} {marker}"
                        and [line.strip() for line in output.splitlines()
                             if line.strip().startswith("field ")] == fields
                        and not re.search(r"(?i)panic|signal|bad.free|leak|assertion", output), prefix)
            else:
                require(code == 0 and output.strip() == "Replayed 1 traces (flowplan) leaks=0 bad_frees=0", prefix)
        require(path.read_bytes() == originals[Path(rel)], "failed restoration")
        print("verified", name, field, index, flush=True)
    for rel, payload in originals.items():
        require((SOURCE / rel).read_bytes() == payload, "production source changed during controls")


if __name__ == "__main__":
    main(Path(sys.argv[1]))
