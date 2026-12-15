from pathlib import Path
import json
import os
import subprocess

# The CLI runs command nodes from the project root. Never read a prior verdict.
root = Path(__file__).resolve().parents[3]
os.chdir(root)
Path(".raven").mkdir(exist_ok=True)
log = Path(".raven/noko-flowrun-check.log")
commands = [['exec', '--', 'odin', 'test', 'odin/flowrun', '-vet', '-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true', '-custom-attribute:raven_checked,raven_wrap', '-out:.raven/noko-flowrun-native'], ['exec', '--', 'python', '-B', 'odin/flowrun/check.py', '--write-tests-md']]
# A direct verify entry cannot bypass the session approval. Check again
# after running package code so a rewrite during tests fails this attempt.
commands.append(["exec", "--", "sh", "scripts/verify-design.sh", "flowrun", "recheck"])
passed = False
with log.open("w") as out:
    try:
        for command in commands:
            print("$ mise", *command, file=out, flush=True)
            result = subprocess.run(["mise", *command], stdout=out, stderr=subprocess.STDOUT,
                                    env=dict(os.environ, MISE_JOBS="1"))
            print("exit", result.returncode, file=out, flush=True)
            if result.returncode:
                break
        else:
            passed = True
    except OSError as error:
        print(error, file=out)
print(json.dumps(dict(passed=passed, log=str(log))))
