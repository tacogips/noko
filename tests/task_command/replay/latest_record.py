"""Kill the mutant that selects the oldest applicable recorded gate."""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "scripts"))
import check_modes
import fault_controls

COLUMNS = ("state", "version", "expected", "fence", "superseded", "busy", "reserved", "evidence",
           "cancel", "handover", "schema", "writes", "reason")
SOURCE = Path("odin/taskcommand/completion.odin")
TRAVERSAL = b"#reverse for gate in ledger.gates {"


def require(condition, message):
    if not condition:
        raise SystemExit(f"latest gate mutation control: {message}")


def shown(value):
    if isinstance(value, bool):
        return str(int(value))
    return str(value["#bigint"] if isinstance(value, dict) else value)


def check(work):
    faults = fault_controls.wanted("verify:task-command-parity", [
        ("latest recorded gate", SOURCE, TRAVERSAL.decode()),
    ])
    replay = work / f"replay-{check_modes.last()}"
    require(replay.is_file(), f"missing healthy replay {replay}")
    evidence = Path(tempfile.mkdtemp(prefix="latest-gate-evidence.", dir=ROOT / ".raven")).resolve()
    print(f"Latest gate mutation logs: {evidence}", flush=True)
    original = (ROOT / SOURCE).read_bytes()
    require(original.count(TRAVERSAL) == 1, "latest-record traversal must match exactly once")
    with tempfile.TemporaryDirectory(prefix="latest-gate-mutant.", dir=work) as temp:
        scratch = Path(temp)
        home = scratch / "home"
        home.mkdir(mode=0o700)
        env = dict(os.environ, HOME=str(home), TMPDIR=temp, TMP=temp, TEMP=temp)

        def run(label, argv, *, operations=None):
            argv = [str(arg) for arg in argv]
            log = evidence / f"{label}.log"
            with log.open("w") as out:
                print(repr(argv), file=out)
                if operations:
                    print(operations, file=out)
                out.flush()
                done = subprocess.run(argv, cwd=ROOT, env=env, input=operations,
                                      capture_output=True, text=True, timeout=300)
                print(f"stdout:\n{done.stdout}\nstderr:\n{done.stderr}\nexit status: {done.returncode}", file=out)
            require(done.returncode == 0, f"{label} exited {done.returncode}, see {log}")
            return done

        run("witness", ["quint", "test", "tests/task_command/TaskCommand.qnt", "--backend", "rust",
                        "--match", "^latest_record_run$", "--seed", "12345",
                        "--out-itf", evidence / "{test}-{seq}.itf.json"])
        witnesses = list(evidence.glob("latest_record_run-*.itf.json"))
        require(len(witnesses) == 1, "expected exactly one latest-record witness")
        states = json.loads(witnesses[0].read_text())["states"]
        ops = [state["inp"]["op"] for state in states]
        require(ops == ["init", "appendRejected", "accept"], f"unexpected witness operations {ops}")
        expected = [[shown(state["w"][key]) for key in COLUMNS] for state in states]
        require([(r[0], r[1], r[7], r[11], r[12]) for r in expected] == [
            ("needsDecision", "3", "1", "0", "None"),
            ("needsDecision", "3", "0", "0", "None"),
            ("needsDecision", "3", "0", "0", "Completion_Unmet"),
        ], f"unexpected model states {expected}")

        def replay_rows(label, target):
            done = run(label, [target], operations="\n".join(ops) + "\n")
            require(not done.stderr, f"{label} reported an unexpected diagnostic")
            return [line.split() for line in done.stdout.splitlines()]

        require(replay_rows("healthy", replay) == expected, "healthy replay diverged from the model")
        if faults:
            for package in ("taskcommand", "datastep"):
                relative = Path("odin") / package
                shutil.copytree(ROOT / relative, scratch / relative, ignore=shutil.ignore_patterns("proofs", "*_test.odin"))
            runner = Path("tests/task_command/replay")
            shutil.copytree(ROOT / runner, scratch / runner)
            (scratch / SOURCE).write_bytes(original.replace(TRAVERSAL, b"for gate in ledger.gates {"))
            binary = scratch / "replay-mutant"
            run("build", ["odin", "build", scratch / runner, "-vet", check_modes.tool(), f"-out:{binary}"])

            mutant = [r.copy() for r in expected]
            mutant[1][7] = "1"
            mutant[2][0], mutant[2][1], mutant[2][7], mutant[2][11], mutant[2][12] = "succeeded", "4", "1", "1", "None"
            require(replay_rows("mutant", binary) == mutant, "mutant survived or diverged at an unexpected column or step")
    require((ROOT / SOURCE).read_bytes() == original, "the original production bytes changed")
    if faults:
        print("Latest gate mutant diverged at step 1 (clearance), then applied a forbidden decision at step 2.")
