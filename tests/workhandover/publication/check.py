"""Gate for acceptance item 4 of the R5 task handover: interruption, corruption
and allocation failure on the managed schema, plus the negative Lean control for
item 1. Run through `.raven/raven builds run -- python -B
tests/workhandover/publication/check.py` so RAVEN_RUN_DIR is a private scratch
directory. Complete logs and a summary stay under .raven. Nothing here uses the
network, a provider or user state.

The consumer drives the public store and workboard API on real private
directories in checked and speed builds with a tracking allocator. The Lean
control removes one guard at a time from a scratch copy of the real proof,
requires a named declaration to stop verifying, and then proves that the
untouched original still verifies."""
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
sys.path.append(str(Path(__file__).resolve().parents[3] / "scripts"))
import check_modes  # noqa: E402

ROOT = Path(__file__).resolve().parents[3]
PKG = ROOT / "odin/workboard"
TESTS = ROOT / "tests/workhandover/publication"
LEAN = PKG / "proofs/WorkHandover.lean"

# Each control removes one guard from the real proof. `old` must occur exactly
# once. `named` must contain a declaration that then fails. `region` restricts
# the failing declarations to the named set when given.
LEAN_CONTROLS = [
    {
        "name": "accept-needs-pending",
        "old": "if actor = m.reviewer ∧ g = m.gen ∧ t = m.attempt ∧ m.phase = Phase.pending ∧ e = m.delivery ∧ ok = true then",
        "new": "if actor = m.reviewer ∧ g = m.gen ∧ t = m.attempt ∧ e = m.delivery ∧ ok = true then",
        "named": {"accept_requires"},
        "after_marker": None,
    },
    {
        "name": "relation-accept-needs-delivery",
        "old": "a = s.reviewer ∧ g = s.gen ∧ t = s.attempt ∧ s.phase = Phase.pending ∧ e = s.delivery ∧ ok = true",
        "new": "a = s.reviewer ∧ g = s.gen ∧ t = s.attempt ∧ s.phase = Phase.pending ∧ ok = true",
        "named": set(),
        "after_marker": "namespace Rel",
    },
]
DECL = re.compile(r"^\s*(?:private\s+)?(theorem|lemma|def|abbrev|example|instance|inductive|structure)\b\s*([^\s:({\[]*)")
ERROR = re.compile(r"^(.*?):(\d+):(\d+):\s*error", re.M)


def main():
    os.chdir(ROOT)
    scratch_root = os.environ.get("RAVEN_RUN_DIR")
    if not scratch_root:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    (ROOT / ".raven").mkdir(exist_ok=True)
    evidence = Path(tempfile.mkdtemp(prefix="work-handover-publication.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="work-handover-publication-bin.", dir=scratch_root))
    print("evidence", evidence.relative_to(ROOT), flush=True)
    summary = {"steps": [], "lean_controls": []}
    private_env = dict(os.environ, HOME=str(work), TMPDIR=str(work), TMP=str(work), TEMP=str(work))

    def run(name, argv, expect_fail=False, env=None):
        log = evidence / (name + ".log")
        with log.open("x") as output:
            result = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                    timeout=1800, env=env or dict(os.environ), cwd=ROOT)
        text = log.read_text(errors="replace")
        ok = (result.returncode != 0) if expect_fail else (result.returncode == 0)
        summary["steps"].append({"name": name, "exit": result.returncode,
                                 "expected_failure": expect_fail, "log": str(log.relative_to(ROOT))})
        print(name, "exit", result.returncode, "(expected failure)" if expect_fail else "", flush=True)
        if not ok:
            raise RuntimeError(name + " failed, complete log " + str(log.relative_to(ROOT)) + ":\n" + text[-2000:])
        return text

    def require(ok, detail):
        if not ok:
            raise ValueError(detail)

    # Package boundaries of the consumer, including everything it reaches.
    deps = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
    shared = ["--forbid", "odin/adapter", "--forbid", "vendor/miko", "--forbid", "odin/cmd",
              "--forbid", "odin/aicli", "--forbid", "odin/flowapi", "--forbid", "odin/runhost",
              "--forbid", "odin/runstore", "--forbid", "odin/runstate", "--forbid", "odin/tui",
              "--forbid", "odin/planhost", "--forbid", "vendor/raven"]
    run("deps-publication", [sys.executable, "-B", deps, TESTS, "--require", PKG / "store",
                             "--require", PKG, "--require", ROOT / "odin/workview", *shared])

    # The real publication path in checked and speed builds. The consumer holds
    # a tracking allocator over the whole run and fails on any leak or bad free.
    for mode, extra in check_modes.select((("none", ["-debug"]), ("speed", []))):
        binary = work / ("publication-" + mode)
        run("publication-build-" + mode, ["odin", "build", TESTS, "-vet", "-vet-packages:main",
                                          f"-o:{mode}", *extra, f"-out:{binary}"])
        private = work / ("publication-scratch-" + mode)
        private.mkdir(mode=0o700)
        os.chmod(private, 0o700)
        out = run("publication-run-" + mode, [binary, private], env=private_env)
        require("workhandover publication ok" in out, "publication consumer did not finish in " + mode)
        for line in out.splitlines():
            if line.startswith("open:"):
                summary.setdefault("open_items", []).append(mode + " " + line)

    # Negative Lean control. The real proof first, then each guard removal in a
    # scratch copy, then the real proof again.
    original = LEAN.read_bytes()
    digest = hashlib.sha256(original).hexdigest()
    text = original.decode()
    code = "\n".join(l for l in text.splitlines() if not l.lstrip().startswith("--"))
    for banned in ("sorry", "admit", "axiom", "native_decide"):
        require(re.search(r"\b" + banned + r"\b", code) is None, "proof uses " + banned)
    control = evidence / "lean-control"
    control.mkdir()

    def scratch(name, body):
        folder = control / name
        folder.mkdir()
        target = folder / LEAN.name
        target.write_text(body)
        return target

    run("lean-original", [ROOT / ".raven/raven", "lean", "prove", LEAN])
    run("lean-scratch-copy", [ROOT / ".raven/raven", "lean", "prove", scratch("copy", text)])
    for item in LEAN_CONTROLS:
        require(text.count(item["old"]) == 1, "lean control " + item["name"] + " no longer matches the proof")
        mutated = text.replace(item["old"], item["new"])
        require(mutated != text, "lean control " + item["name"] + " changed nothing")
        target = scratch(item["name"], mutated)
        log = run("lean-control-" + item["name"], [ROOT / ".raven/raven", "lean", "prove", target], expect_fail=True)
        lines = mutated.splitlines()
        marker = next((i + 1 for i, l in enumerate(lines) if item["after_marker"] and l.strip() == item["after_marker"]), 0)
        failing = set()
        for match in ERROR.finditer(log):
            if Path(match.group(1)).name != LEAN.name:
                continue
            number = int(match.group(2))
            require(number > marker, "control " + item["name"] + " failed outside its region at line " + str(number))
            for index in range(min(number, len(lines)) - 1, -1, -1):
                found = DECL.match(lines[index])
                if found:
                    failing.add(found.group(2) or found.group(1))
                    break
        if not failing:
            # Unknown error layout. Fall back to the declaration name in the log.
            failing = {n for n in item["named"] if n in log}
        require(failing, "control " + item["name"] + " names no failing declaration, see its log")
        require(item["named"] <= failing, "control " + item["name"] + " expected " + str(sorted(item["named"])) +
                " but " + str(sorted(failing)) + " failed")
        summary["lean_controls"].append({"name": item["name"], "failing": sorted(failing)})
        print("lean control", item["name"], "fails in", ", ".join(sorted(failing)), flush=True)
    require(LEAN.read_bytes() == original and hashlib.sha256(LEAN.read_bytes()).hexdigest() == digest,
            "the real proof changed during the control")
    run("lean-restored", [ROOT / ".raven/raven", "lean", "prove", LEAN])

    (evidence / "summary.json").write_text(json.dumps(summary, indent=2))
    print("work handover publication check passed", (evidence / "summary.json").relative_to(ROOT))


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, ValueError) as error:
        print(error, file=sys.stderr)
        sys.exit(1)
