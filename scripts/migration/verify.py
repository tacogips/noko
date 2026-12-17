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

os.chdir(Path(__file__).resolve().parents[2])
pkg = sys.argv[1]
if not any(pkg in lane for lane in LANES.values()):
    raise SystemExit("unknown package")
path = f"odin/{pkg}"
model = path + "/model.qnt"
evidence = Path(tempfile.mkdtemp(prefix=pkg + ".", dir=".raven"))
log = Path(f".raven/noko-{pkg}-check.log")
audit = ["sh", "scripts/verify-design.sh", pkg, "recheck"]
commands = [audit]
if pkg == "runstate":
    deps = ["python", "-B", ".agents/skills/odin-package-design/scripts/deps.py"]
    commands.extend([
        deps + [path, "--require", "odin/flowrun", "--forbid", "odin/flowapi",
                "--forbid", "odin/cmd", "--forbid", "vendor/raven"],
        deps + [path + "/replay", "--require", path, "--require", "vendor/raven/quint-odin"],
    ])
for mode in ("none", "speed"):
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
        print(command, file=out, flush=True)
        result = subprocess.run(["mise", "exec", "--", *command], stdout=out,
                                stderr=subprocess.STDOUT, env=dict(os.environ, MISE_JOBS="1",
                                RAVEN_RUNNER=path + "/replay"))
        print("exit", result.returncode, file=out, flush=True)
        current = snapshot()
        if current != inputs:
            for name in sorted(inputs.keys() | current.keys()):
                if inputs.get(name) != current.get(name):
                    print("verification input changed", name, file=out)
            return False
        if result.returncode:
            return False
    return True


with log.open("w") as out:
    try:
        ok = verify(out)
    except OSError as error:
        print(error, file=out)
        ok = False
print(json.dumps({"passed": ok}))
