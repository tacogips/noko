"""Check that the durable plan Lean proof has no holes and no new axioms.

Usage: python -I -B tests/durable_plan/check_axioms.py LEAN SCRATCH_DIR

LEAN is the pinned lean 4.36.0 binary. SCRATCH_DIR must be a new or empty
private directory. The script rejects forbidden words in the proof source,
copies the proof into SCRATCH_DIR with one `#print axioms` line per
theorem, runs lean on the copy and requires every theorem to depend on
nothing or only on propext, Classical.choice and Quot.sound. The proof
source is never modified.
"""

import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PROOF = ROOT / "odin" / "runhost" / "proofs" / "DurablePlan.lean"
FORBIDDEN = re.compile(r"\b(sorry|admit|axiom|native_decide|unsafe|implemented_by|extern|opaque|partial)\b")
ALLOWED = {"propext", "Classical.choice", "Quot.sound"}
MIN_THEOREMS = 40
PINNED = "version 4.36.0"


def strip_comments(text):
    text = re.sub(r"/-.*?-/", "", text, flags=re.S)
    return re.sub(r"--[^\n]*", "", text)


def main():
    if len(sys.argv) != 3:
        print(__doc__)
        return 2
    lean = Path(sys.argv[1])
    scratch = Path(sys.argv[2])
    if not lean.is_file():
        print(f"missing lean binary {lean}")
        return 1
    ver = subprocess.run([str(lean), "--version"], capture_output=True, text=True, check=False)
    print(f"lean {lean}: {ver.stdout.strip()}")
    if ver.returncode != 0 or PINNED not in ver.stdout:
        print(f"{lean} is not the pinned lean {PINNED}, run through mise")
        return 1
    scratch.mkdir(parents=True, exist_ok=True)
    if any(scratch.iterdir()):
        print(f"{scratch} is not empty")
        return 1
    source = PROOF.read_text()
    code = strip_comments(source)
    hits = sorted(set(FORBIDDEN.findall(code)))
    if hits:
        print(f"forbidden words in proof: {hits}")
        return 1
    names = re.findall(r"^theorem\s+([A-Za-z0-9_']+)", code, flags=re.M)
    if len(names) < MIN_THEOREMS:
        print(f"only {len(names)} theorems found")
        return 1
    probe = scratch / "DurablePlanAxioms.lean"
    lines = [source.rstrip("\n"), ""]
    lines += [f"#print axioms DurablePlan.{n}" for n in names]
    probe.write_text("\n".join(lines) + "\n")
    log = scratch / "axioms.log"
    with open(log, "w") as out:
        r = subprocess.run([str(lean), str(probe)], stdout=out, stderr=subprocess.STDOUT,
                           cwd=scratch, check=False)
    text = log.read_text()
    print(f"lean -> {r.returncode} log {log}")
    if r.returncode != 0 or "error" in text:
        print(text)
        return 1
    seen = 0
    for n in names:
        m = re.search(rf"'DurablePlan\.{re.escape(n)}' (does not depend on any axioms|depends on axioms: \[([^\]]*)\])", text)
        if not m:
            print(f"no axiom report for {n}")
            return 1
        used = set(a.strip() for a in (m.group(2) or "").split(",") if a.strip())
        extra = used - ALLOWED
        if extra:
            print(f"{n} depends on {sorted(extra)}")
            return 1
        seen += 1
    print(f"ok {seen} theorems checked")
    return 0


if __name__ == "__main__":
    sys.exit(main())
