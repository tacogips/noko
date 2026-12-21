#!/usr/bin/env python3
"""Small fail closed helpers for the verify:service-manifest task.

    python -I -B tests/service_manifest/gate.py axioms LEAN SCRATCH
    python -I -B tests/service_manifest/gate.py count LOG NAME TESTS

axioms copies the Lean proof into the new, empty SCRATCH directory, appends one
`#print axioms` line per theorem and requires every theorem to depend on nothing or
only on propext, Classical.choice and Quot.sound. The proof source is never changed.

count reads the combined output of one `odin test` run and requires exactly TESTS
finished tests, all successful, with no failure, bad memory or leak report. A
renamed, filtered or skipped test changes the count and fails the gate.
"""
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
PROOF = ROOT / "odin" / "servicemanifest" / "proofs" / "ServiceManifest.lean"
FORBIDDEN = re.compile(r"\b(sorry|admit|axiom|native_decide|unsafe|implemented_by|extern|opaque|partial)\b")
ALLOWED = {"propext", "Classical.choice", "Quot.sound"}
MIN_THEOREMS = 7
PINNED = "version 4.36.0"
BAD_WORDS = ("[ERROR]", "Failed", "bad free", "+++ leak", "Memory_Leak", "Bad_Free")


def strip_comments(text):
    text = re.sub(r"/-.*?-/", "", text, flags=re.S)
    return re.sub(r"--[^\n]*", "", text)


def axioms(lean, scratch):
    lean, scratch = Path(lean), Path(scratch)
    if not lean.is_file():
        print(f"missing lean binary {lean}")
        return 1
    ver = subprocess.run([str(lean), "--version"], capture_output=True, text=True, check=False)
    print(f"lean {lean}: {ver.stdout.strip()}")
    if ver.returncode != 0 or PINNED not in ver.stdout:
        print(f"{lean} is not the pinned lean {PINNED}")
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
    probe = scratch / "ServiceManifestAxioms.lean"
    lines = [source.rstrip("\n"), ""] + [f"#print axioms ServiceManifest.{n}" for n in names]
    probe.write_text("\n".join(lines) + "\n")
    log = scratch / "axioms.log"
    with open(log, "w") as out:
        r = subprocess.run([str(lean), str(probe)], stdout=out, stderr=subprocess.STDOUT,
                           cwd=scratch, check=False)
    text = log.read_text()
    print(f"lean exit {r.returncode} log {log}")
    if r.returncode != 0 or "error" in text:
        print(text)
        return 1
    for n in names:
        m = re.search(rf"'ServiceManifest\.{re.escape(n)}' (does not depend on any axioms|depends on axioms: \[([^\]]*)\])", text)
        if not m:
            print(f"no axiom report for {n}")
            return 1
        used = {a.strip() for a in (m.group(2) or "").split(",") if a.strip()}
        if used - ALLOWED:
            print(f"{n} depends on {sorted(used - ALLOWED)}")
            return 1
    print(f"ok {len(names)} theorems checked")
    return 0


def count(log, name, tests):
    text = Path(log).read_text()
    want = int(tests)
    if want <= 0:
        print(f"{name}: the expected count must be nonzero")
        return 1
    m = re.search(r"Finished (\d+) tests? in .*?All tests were successful", text, flags=re.S)
    if not m or int(m.group(1)) != want:
        print(f"{name}: expected exactly {want} successful tests, found {m.group(1) if m else 'none'}")
        return 1
    for word in BAD_WORDS:
        if word in text:
            print(f"{name}: output reports {word!r}")
            return 1
    print(f"{name}: {want} tests passed")
    return 0


def main(argv):
    if len(argv) == 3 and argv[0] == "axioms":
        return axioms(argv[1], argv[2])
    if len(argv) == 4 and argv[0] == "count":
        return count(argv[1], argv[2], argv[3])
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
