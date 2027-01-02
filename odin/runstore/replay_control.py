"""Check replay compares production observations with the trace, including restoration.

Usage: python -B odin/runstore/replay_control.py RUNNER FINISH_TRACE OUTPUT_DIR
Generated mutated traces stay in the supplied evidence directory.
"""
import copy
import json
from pathlib import Path
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "odin/runhost"))
sys.path.insert(0, str(Path(__file__).resolve().parent))
from scratch import fixture_cwd
from replay_records import failed, passed

# One single-member change of the final observation per name.
MUTATIONS = (("head", {"#bigint": "3"}), ("phase", "Ready"),
             ("receipt", "Absent"), ("launches", {"#bigint": "0"}))
NAMES = ("clean-before", *(name for name, _ in MUTATIONS), "clean-after")
# Stated apart from MUTATIONS, to judge what was really submitted: the member of
# the final cur, its value in the pristine trace and the one that replaces it.
EDITS = {"head": ({"#bigint": "4"}, {"#bigint": "3"}), "phase": ("Failed", "Ready"),
         "receipt": ("Failure", "Absent"), "launches": ({"#bigint": "1"}, {"#bigint": "0"})}


def inventory(mutations):
    """Whether `mutations` names each member of EDITS exactly once."""
    return sorted(name for name, _ in mutations) == sorted(EDITS)


def isolated(pristine, submitted, name):
    """Whether `submitted` is `pristine` with the one edit of `name` and no other
    difference anywhere in the document."""
    before, after = EDITS[name]
    restored = copy.deepcopy(submitted)
    try:
        found = pristine["states"][-1]["cur"][name], restored["states"][-1]["cur"][name]
    except (KeyError, IndexError, TypeError):
        return False
    if found != (before, after) or before == after:
        return False
    restored["states"][-1]["cur"][name] = before
    return restored == pristine


def controls():
    """The input judges accept the four edits and refuse any other submission."""
    cur = {name: before for name, (before, _) in EDITS.items()}
    pristine = {"states": [{"cur": dict(cur)}, {"cur": dict(cur)}]}

    def edited(name, value, state=-1):
        document = copy.deepcopy(pristine)
        document["states"][state]["cur"][name] = value
        return document

    if not inventory(MUTATIONS) or not all(isolated(pristine, edited(name, value), name) for name, value in MUTATIONS):
        raise ValueError("the replay input judge refuses the real edits")
    for name, (_, after) in EDITS.items():
        other = "phase" if name != "phase" else "head"
        sibling = edited(name, after)
        sibling["states"][-1]["cur"][other] = EDITS[other][1]
        earlier = edited(name, after)
        earlier["states"][0]["cur"][other] = EDITS[other][1]
        for bad in (pristine, edited(other, EDITS[other][1]), edited(name, after, 0), sibling, earlier):
            if isolated(pristine, bad, name):
                raise ValueError(f"the replay input judge credits {bad!r} for {name}")
    if inventory((MUTATIONS[0], MUTATIONS[0], *MUTATIONS[2:])) or inventory(MUTATIONS[:3]):
        raise ValueError("the replay input judge credits a short inventory")


def main(runner, source, output):
    if not inventory(MUTATIONS):
        raise SystemExit("the mutations do not name the four members once each")
    output.mkdir(parents=True, exist_ok=True)
    original = source.read_bytes()
    trace = json.loads(original)
    row = trace["states"][-1]
    if len(trace["states"]) != 11 or row["inp"]["op"] != "inspect" or row["cur"]["head"] != {"#bigint": "4"}:
        raise SystemExit("unexpected finish trace")

    def run(name, path):
        command = [str(runner.resolve()), str(path.resolve())]
        result = subprocess.run(command, capture_output=True, text=True, timeout=30, cwd=fixture_cwd())
        text = result.stdout + result.stderr
        if name.startswith("clean"):
            good = passed(result.returncode, text, 1)
        else:
            good = failed(result.returncode, text, *command, 10, "inspect", "STATE_MISMATCH", "cur")
        if not good:
            raise SystemExit(f"{name}: {path} exit {result.returncode}:\n{text}")
        print(f"control {name} ok")

    run("clean-before", source)
    for field, value in MUTATIONS:
        changed = copy.deepcopy(trace)
        changed["states"][-1]["cur"][field] = value
        path = output / f"mutated-{field}.itf.json"
        path.write_text(json.dumps(changed))
        if not isolated(trace, json.loads(path.read_text()), field):
            raise SystemExit(f"{path} is not the one edit of {field}")
        run(field, path)
    if source.read_bytes() != original:
        raise SystemExit("original trace changed")
    run("clean-after", source)


if __name__ == "__main__":
    if len(sys.argv) != 4:
        raise SystemExit(__doc__)
    main(*map(Path, sys.argv[1:]))
