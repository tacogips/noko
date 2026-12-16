"""Riela's independent verification node for the durable execution packages."""
from durable import LANES
import json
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
ok = False
with log.open("w") as out:
    for command in commands:
        print(command, file=out, flush=True)
        result = subprocess.run(["mise", "exec", "--", *command], stdout=out,
                                stderr=subprocess.STDOUT, env=dict(os.environ, MISE_JOBS="1",
                                RAVEN_RUNNER=path + "/replay"))
        print("exit", result.returncode, file=out, flush=True)
        if result.returncode:
            break
    else:
        ok = True
print(json.dumps({"passed": ok}))
