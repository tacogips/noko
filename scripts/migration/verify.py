"""Riela's independent verification node for the durable execution packages."""
from durable import LANES
import hashlib
import json
import stat
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import re

os.chdir(Path(__file__).resolve().parents[2])
pkg = sys.argv[1]
if not any(pkg in lane for lane in LANES.values()):
    raise SystemExit("unknown package")
path = f"odin/{pkg}"
model = path + "/model.qnt"
session = os.environ.get("RIELA_WORKFLOW_EXECUTION_ID", "")
if not re.fullmatch(r"[A-Za-z0-9._-]+", session):
    raise SystemExit("invalid workflow session")
try:
    metadata = json.load(sys.stdin)["input"]["_rielaInput"]
    if metadata["workflowExecutionId"] != session or metadata["stepId"] != "verify":
        raise ValueError("verification execution identity mismatch")
except (ValueError, KeyError, TypeError) as error:
    raise SystemExit(f"invalid verification input: {error}")
evidence = Path(tempfile.mkdtemp(prefix=pkg + ".", dir=".raven"))
log = Path(f".raven/noko-{pkg}-verify-{session}-{evidence.name.rsplit(chr(46), 1)[-1]}.log")
audit = ["sh", "scripts/verify-design.sh", pkg, "recheck"]
commands = [audit]
if pkg == "runstate":
    deps = ["python", "-B", ".agents/skills/odin-package-design/scripts/deps.py"]
    commands.extend([
        deps + [path, "--require", "odin/flowcore", "--forbid", "odin/flowrun",
                "--forbid", "odin/adapter", "--forbid", "odin/flowapi",
                "--forbid", "odin/cmd", "--forbid", "vendor/raven"],
        deps + [path + "/replay", "--require", path, "--require", "vendor/raven/quint-odin"],
    ])
sys.path.insert(0, str(Path("scripts").resolve()))
import check_modes
for mode in check_modes.select(("none", "speed")):
    commands.append(["odin", "test", path, "-vet", "-o:" + mode,
                     "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
                     "-out:" + str(evidence / mode)])
commands.extend([
    [".raven/raven", "quint", "check", model],
    ["quint", "test", model, "--backend", "rust", "--match", "_run$"],
    ["python", "-B", path + "/trace_coverage.py"] if pkg == "runstate" else
    [".raven/raven", "quint", "test", model, "safe", "1000", "60", "12345"],
    ["python", "-B", path + "/check.py"],
    ["mise", "run", "build:noko"],
    audit,
])


def snapshot():
    # Include new, untracked fixtures as well as committed sources. Only
    # generated Python bytecode may live inside the package during a gate.
    files = {}

    def visit(folder):
        for item in folder.iterdir():
            mode = item.lstat().st_mode
            if stat.S_ISDIR(mode):
                visit(item)
            elif not stat.S_ISREG(mode):
                raise OSError(f"unsupported verification input {item}")
            elif item.parent.name != "__pycache__" or item.suffix != ".pyc":
                files[str(item)] = [mode, hashlib.sha256(item.read_bytes()).hexdigest()]

    visit(Path(path))
    return files


def verify(out):
    inputs = snapshot()
    (evidence / "inputs.json").write_text(json.dumps(inputs, sort_keys=True))
    print("inputs", evidence / "inputs.json", file=out, flush=True)
    for command in commands:
        is_audit = command is audit
        print(command, file=out, flush=True)
        try:
            prefix = (["python", "-B", "scripts/migration/formal.py"]
                      if command[:2] == [".raven/raven", "quint"] or command[0] == "quint" else [])
            result = subprocess.run(["mise", "exec", "--", *prefix, *command], stdout=out,
                                    stderr=subprocess.STDOUT, env=dict(os.environ, MISE_JOBS="1",
                                    RAVEN_RUNNER=path + "/replay"))
            status = result.returncode
        except OSError as error:
            print(error, file=out, flush=True)
            status = 1
        print("exit", status, file=out, flush=True)
        if status:
            print(json.dumps({"package": pkg, "workflowExecutionId": session,
                              "gate": "verify", "command": ["mise", "exec", "--", *command],
                              "exitCode": status, "audit": is_audit}), file=out, flush=True)
        if status and is_audit:
            return "proof"
        current = snapshot()
        if current != inputs:
            for name in sorted(inputs.keys() | current.keys()):
                if inputs.get(name) != current.get(name):
                    print("verification input changed", name, file=out)
            return "package"
        if status:
            return "package"
    return "passed"


with log.open("x") as out:
    try:
        outcome = verify(out)
    except OSError as error:
        print(error, file=out)
        outcome = "package"
    print("verification result:", outcome, file=out, flush=True)
print(json.dumps({"passed": outcome == "passed", "packageFailed": outcome == "package",
                  "proofFailed": outcome == "proof", "log": str(log), "gate": "verify",
                  "workflowExecutionId": session}))
