"""Count only transitions from the current successful Rust/Raven replay."""
from collections import Counter
import json
import os
from pathlib import Path
import re
import subprocess


def decode(obj):
    return int(obj["#bigint"]) if obj.keys() == {"#bigint"} else obj


def coverage(directory):
    counts = Counter()
    for i in range(1000):
        states = json.loads((directory / f"{i}.itf.json").read_bytes(), object_hook=decode)["states"]
        if len(states) != 61:
            raise ValueError(f"trace {i} has {len(states)} states")
        initial = states[0]["cur"]
        counts[f"id.{initial['id']}"] += 1
        counts[f"budget.{initial['budget']}"] += 1
        counts[f"terminal.{states[-1]['cur']['terminal']}"] += 1
        for state in states[1:]:
            status = state["status"]
            counts[status] += 1
            if status != "Prepared":
                continue
            before, after, cmd = state["prev"], state["cur"], state["inp"]
            op = cmd["op"]
            if after["joins"] > before["joins"]:
                counts["forward_join" if cmd["slot"] == 2 else "reverse_join"] += 1
            if op == "recover" and after["high"] > before["high"]:
                counts["replacement"] += 1
            if op == "progress" and after["terminal"] == 0:
                counts["progress"] += 1
            if op == "lost" and after["terminal"] == 7:
                counts["lost"] += 1
            if cmd["cancel"] and op == "success" and after["terminal"] == 5:
                counts["cancel_success"] += 1
            if cmd["now"] < before["clock"] and after["terminal"] == 4:
                counts["clock_regress"] += 1
    required = {"id.1", "id.2", "budget.2", "budget.3", "budget.4",
                "forward_join", "reverse_join", "replacement", "progress", "lost",
                "cancel_success", "clock_regress", "Prepared", "Stale", "Idle",
                "Rejected_Revision", "Rejected_Identity", "Frozen"}
    required.update(f"terminal.{i}" for i in range(1, 8))
    print("replay coverage", json.dumps(counts, sort_keys=True), flush=True)
    if missing := required.difference(counts):
        raise ValueError(f"no witnesses for {sorted(missing)}")


def main():
    root = Path(".raven")
    existing = set(root.glob("traces.*"))
    run = subprocess.run([".raven/raven", "quint", "test", "odin/runstate/model.qnt",
                          "safe", "1000", "60", "12345"], text=True, stdout=subprocess.PIPE,
                         stderr=subprocess.STDOUT,
                         env=dict(os.environ, RAVEN_RUNNER="odin/runstate/replay", RAVEN_QUINT_KEEP_ALL="1"))
    print(run.stdout, end="", flush=True)
    run.check_returncode()
    paths = re.findall(r"^ITF directory (\.raven/traces\.[0-9]+) \(seed 12345\)$", run.stdout, re.M)
    if len(paths) != 1 or Path(paths[0]) in existing or Path(paths[0]).is_symlink():
        raise ValueError("expected one fresh replay directory")
    if "Replayed 1000 traces (runstate) leaks=0 bad_frees=0" not in run.stdout.splitlines():
        raise ValueError("incomplete production replay")
    directory = Path(paths[0])
    identity = directory.stat()
    coverage(directory)
    # Successful coverage is the final consumer. A failed check keeps its witnesses.
    if os.environ.get("RAVEN_QUINT_KEEP_ALL") != "1":
        expected = {f"{i}.itf.json" for i in range(1000)}
        if (not os.path.samestat(identity, directory.lstat()) or set(os.listdir(directory)) != expected
                or any(entry.is_symlink() or not entry.is_file() for entry in directory.iterdir())):
            raise ValueError("the successful trace set changed during coverage")
        for name in expected:
            (directory / name).unlink()
        directory.rmdir()


if __name__ == "__main__":
    main()
