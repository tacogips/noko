"""Bad ACP transitions must fail the replay against the production adapter.

The interrupted-turn trace is mutated three ways. Each mutant keeps the recorded
inputs and changes only what the model claims happened, so the replay (which
reads actual values only from the production procedures) must report a state
mismatch and exit 1:
  retry   a retry after the interruption: a second open on a finished run
  advice  the interrupted turn is advertised as retry safe
  publish the interrupted turn is published
"""
import copy
import json
from pathlib import Path
import subprocess
import sys

work = Path(sys.argv[1])
replay = work / "acpreplay"
trace = json.loads((work / "acp-traces" / "interrupt_run.itf.json").read_text())
rows = trace["states"]
done = [i for i, row in enumerate(rows) if row["phase"] == "Done" and row["unknown"] is True]
if not done:
    sys.exit("The interruption trace must contain an uncertain finished turn")
last = done[0]


def reject(name, mutated, *expected):
    path = work / f"mutated-{name}.itf.json"
    path.write_text(json.dumps(mutated))
    result = subprocess.run([replay, path], text=True, capture_output=True, timeout=20)
    output = result.stdout + result.stderr
    if result.returncode != 1 or any(text not in output for text in expected):
        sys.exit(f"Expected rejection of {path.name} with {expected} (exit {result.returncode})")
    print(f"Replay rejected {path.name}")


# A retry after the interruption: the model claims a second open, production refuses.
retry = copy.deepcopy(trace)
retry["states"] = retry["states"][: last + 1]
again = copy.deepcopy(retry["states"][last])
again["inp"]["op"] = "openStart"
again["phase"] = "Opening"
again["opens"] = {"#bigint": "2"}
retry["states"].append(again)
reject("retry", retry, "STATE_MISMATCH", "field phase: expected")

advice = copy.deepcopy(trace)
advice["states"][last]["retrySafe"] = True
reject("advice", advice, "STATE_MISMATCH", "field retrySafe: expected")

publish = copy.deepcopy(trace)
publish["states"][last]["published"] = True
reject("publish", publish, "STATE_MISMATCH", "field published: expected")

# The uncertain flag itself cannot be dropped.
known = copy.deepcopy(trace)
known["states"][last]["unknown"] = False
reject("known", known, "STATE_MISMATCH", "field unknown: expected")
