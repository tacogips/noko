from pathlib import Path
import json
import os
import subprocess
import re
import sys
import uuid

# The CLI runs command nodes from the project root. Never read a prior verdict.
root = Path(__file__).resolve().parents[3]
os.chdir(root)
Path(".raven").mkdir(exist_ok=True)
metadata = json.load(sys.stdin)["input"]["_rielaInput"]
session = metadata["workflowExecutionId"]
if (not isinstance(session, str) or not re.fullmatch(r"[A-Za-z0-9._-]+", session)
        or metadata.get("stepId") != "verify"):
    raise ValueError("invalid verification identity")
log = Path(f".raven/noko-flowrun-verify-{session}-{uuid.uuid4().hex}.log")
commands = [['exec', '--', 'odin', 'test', 'odin/flowrun', '-vet', '-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true', '-custom-attribute:raven_checked,raven_wrap', '-out:.raven/noko-flowrun-native'], ['exec', '--', 'python', '-B', 'odin/flowrun/check.py', '--write-tests-md']]
# A direct verify entry cannot bypass the session approval. Check again
# after running package code so a rewrite during tests fails this attempt.
commands.append(["exec", "--", "sh", "scripts/verify-design.sh", "flowrun", "recheck"])
passed = False
packageFailed = False
proofFailed = False
with log.open("x") as out:
    try:
        for command in commands:
            print("$ mise", *command, file=out, flush=True)
            result = subprocess.run(["mise", *command], stdout=out, stderr=subprocess.STDOUT,
                                    env=dict(os.environ, MISE_JOBS="1"))
            print("exit", result.returncode, file=out, flush=True)
            if result.returncode and command is commands[-1]:
                print(json.dumps(dict(package="flowrun", workflowExecutionId=session, gate="verify",
                                      command=["mise", *command], exitCode=result.returncode)), file=out)
            if result.returncode:
                proofFailed = command is commands[-1]
                packageFailed = not proofFailed
                break
        else:
            passed = True
    except OSError as error:
        proofFailed = command is commands[-1]
        packageFailed = not proofFailed
        print(error, file=out)
        print("exit: launch error", file=out)
        if proofFailed:
            print(json.dumps(dict(package="flowrun", workflowExecutionId=session, gate="verify",
                                  command=["mise", *command], exitCode="launch error")), file=out)
print(json.dumps(dict(passed=passed, packageFailed=packageFailed, proofFailed=proofFailed, log=str(log), gate="verify")))
