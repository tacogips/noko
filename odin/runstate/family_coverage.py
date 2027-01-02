"""Replay seeded random family traces through the public production decisions and
count what they reached. Only a successful Rust/Raven replay is counted.

The replay itself compares every state after every step. This script adds the
witness floor, so a seed that stops reaching a cut, a refusal or a stop cause
fails instead of passing quietly.
"""
from collections import Counter
import json
import os
from pathlib import Path
import re
import subprocess

SAMPLES = 400
STEPS = 60
SEED = 12345


def decode(obj):
    return int(obj["#bigint"]) if obj.keys() == {"#bigint"} else obj


def coverage(directory):
    counts = Counter()
    for i in range(SAMPLES):
        states = json.loads((directory / f"{i}.itf.json").read_bytes(), object_hook=decode)["states"]
        if len(states) != STEPS + 1:
            raise ValueError(f"trace {i} has {len(states)} states")
        counts[f"limit.{states[0]['cur']['limit']}"] += 1
        counts[states[0]["status"]] += 1  # the initial state is the only Created witness
        final = states[-1]["cur"]
        counts[f"term.{final['term']}"] += 1
        counts[f"link.{final['link']}"] += 1
        for state in states[1:]:
            counts[state["status"]] += 1
            before, after, cmd = state["prev"], state["cur"], state["inp"]
            if state["status"] != "Prepared":
                if state["status"] == "Stale":
                    counts["stale_key" if cmd["key"] == "stale" else "stale_order"] += 1
                continue
            op = cmd["op"]
            counts["op." + op] += 1
            if after["link"] > before["link"]:
                counts[f"cut.{after['link']}"] += 1
            if after["term"] != before["term"]:
                counts[f"stop.{after['term']}.link{before['link']}"] += 1
            if op == "c_complete" and after["link"] == 3:
                counts["settled_success"] += 1
            if op == "c_fail":
                counts["settled_failure"] += 1
    required = {
        "Created", "Prepared", "Stale", "Idle", "Frozen", "Rejected_Identity", "Rejected_Revision",
        "stale_key", "stale_order", "settled_success", "settled_failure",
        "cut.1", "cut.2", "cut.3", "cut.4",
        "term.1", "term.2", "term.3", "term.4", "term.5",
        "limit.2", "limit.5", "limit.6",
        "stop.5.link2", "stop.3.link1", "stop.3.link2",
    }
    required.update("op." + op for op in (
        "p_reserve", "p_dispatch", "p_complete", "call", "start", "c_reserve", "c_dispatch",
        "c_complete", "publish"))
    print("family replay coverage", json.dumps(counts, sort_keys=True), flush=True)
    if missing := required.difference(counts):
        raise ValueError(f"no witnesses for {sorted(missing)}")


def main():
    root = Path(".raven")
    existing = set(root.glob("traces.*"))
    model = "odin/runstate/family_model.qnt"
    run = subprocess.run([".raven/raven", "quint", "test", model, "safe", str(SAMPLES), str(STEPS), str(SEED)],
                         text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                         env=dict(os.environ, RAVEN_RUNNER="odin/runstate/family_replay", RAVEN_QUINT_KEEP_ALL="1"))
    print(run.stdout, end="", flush=True)
    run.check_returncode()
    paths = re.findall(r"^ITF directory (\.raven/traces\.[0-9]+) \(seed 12345\)$", run.stdout, re.M)
    if len(paths) != 1 or Path(paths[0]) in existing or Path(paths[0]).is_symlink():
        raise ValueError("expected one fresh replay directory")
    if f"Replayed {SAMPLES} traces (runstate-family) leaks=0 bad_frees=0" not in run.stdout.splitlines():
        raise ValueError("incomplete production replay")
    directory = Path(paths[0])
    identity = directory.stat()
    coverage(directory)
    # Successful coverage is the final consumer. A failed check keeps its witnesses.
    if os.environ.get("RAVEN_QUINT_KEEP_ALL") != "1":
        expected = {f"{i}.itf.json" for i in range(SAMPLES)}
        if (not os.path.samestat(identity, directory.lstat()) or set(os.listdir(directory)) != expected
                or any(entry.is_symlink() or not entry.is_file() for entry in directory.iterdir())):
            raise ValueError("the successful trace set changed during coverage")
        for name in expected:
            (directory / name).unlink()
        directory.rmdir()


if __name__ == "__main__":
    main()
