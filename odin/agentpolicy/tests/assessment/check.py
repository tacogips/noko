"""Compare all assessment keys and observable decisions in two native builds."""
from itertools import product
import os
from pathlib import Path
import subprocess
import sys
sys.path.append(str(Path(__file__).resolve().parents[4] / "scripts"))
import check_modes  # noqa: E402

PACKAGE = Path("odin/agentpolicy")
HERE = PACKAGE / "tests/assessment"
ASSESS = list(product(range(6), range(4), range(9), (99, 109, 110, 119, 120)))
FINISH = [("finish", str(k), *flags)
          for flags in product(("false", "true"), repeat=3) for k in range(20)]
KEYS = [tuple(map(str, key)) for key in ASSESS] + FINISH


def read_rows(path):
    rows = path.read_text().splitlines()
    if len(rows) != len(KEYS):
        raise ValueError(f"{path.name}: expected {len(KEYS)} rows, got {len(rows)}")
    for key, line in zip(KEYS, rows):
        fields = line.split()
        if len(fields) != len(key) + 6 or tuple(fields[:len(key)]) != key:
            raise ValueError(f"{path.name}: missing or malformed decision for {key}: {line}")
    return rows


def check(directory):
    directory.mkdir()
    env = dict(os.environ, LEAN_PATH=str(directory))

    def run(name, args):
        args[0] = subprocess.check_output(["mise", "which", args[0]], text=True).strip()
        target = directory / name
        print(args, flush=True)
        with target.open("x") as out:
            subprocess.run(args, stdout=out, env=env, check=True, timeout=600)
        return target

    proofs = PACKAGE / "proofs"
    run("compile.log", ["lean", "-R", proofs, "-o", directory / "Agentpolicy.olean",
                        proofs / "Agentpolicy.lean"])
    expected = read_rows(run("lean.txt", ["lean", "--run", proofs / "Vectors/Assessment.lean"]))
    for mode in check_modes.select(("none", "speed")):
        actual = read_rows(run(mode + ".txt", ["odin", "run", HERE, "-vet", "-o:" + mode,
                                               "-out:" + str(directory / mode)]))
        for index, (left, right) in enumerate(zip(expected, actual)):
            if left != right:
                raise ValueError(f"{mode} row {index}: Lean {left!r}, Odin {right!r}")
        print(f"{mode}: matched {len(ASSESS)} assessments and {len(FINISH)} settlements")


if __name__ == "__main__":
    check(Path(sys.argv[1]).resolve())
