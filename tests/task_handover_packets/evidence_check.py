"""Native tests of the durable task evidence, with two mutation controls.

Usage: python -B tests/task_handover_packets/evidence_check.py WORK MODE
WORK is private scratch below RAVEN_RUN_DIR. The two tests must pass on the
production source. Each control copies the source, restores one earlier fault
and must fail exactly the test that names it."""
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "scripts"))
import fault_controls  # noqa: E402

SOURCE = "odin/runhost/task_evidence_darwin.odin"
HEADER = "runhost.task_observe_skips_the_header_revision"
BUDGET = "runhost.task_time_is_a_budget_from_the_start"
LIMIT = 600  # seconds for one build and its two tests
# name, production text, earlier fault, the test that must fail
CONTROLS = (
    ("nil-record", "if o == nil || record == nil {return}", "if o == nil {return}", HEADER),
    ("absolute-deadline", "\t_, in_time := fr.remaining_ms(header.start_ms, now, header.deadline_ms)\n\treturn in_time\n",
     "\treturn now < header.deadline_ms\n", BUDGET),
)


def run(tree, scratch, mode, log):
    (scratch / ".raven").mkdir()
    argv = ["odin", "test", str(tree / "odin/runhost"), "-vet", f"-o:{mode}", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
            "-define:ODIN_TEST_THREADS=1", f"-define:ODIN_TEST_NAMES={HEADER},{BUDGET}", f"-out:{scratch / 'evidence-tests'}"]
    home = scratch / "home"
    home.mkdir(mode=0o700)
    with log.open("wb") as output:
        done = subprocess.run(argv, cwd=scratch, env={**os.environ, "HOME": str(home)},
                              stdout=output, stderr=subprocess.STDOUT, timeout=LIMIT)
    return done.returncode, log.read_text(errors="replace")


def judge(name, code, text, failed):
    """failed is None for the production source, else the one test that must fail."""
    summary = re.findall(r"Finished (\d+) tests? in [^.\n]*(?:\.\d+)?[^.\n]*\. (.*)", text)
    if failed is None:
        ok = code == 0 and len(summary) == 1 and summary[0][0] == "2" and "successful" in summary[0][1]
    else:
        named = set(re.findall(r"^ - (runhost\.\w+)", text, re.M))
        ok = code == 1 and len(summary) == 1 and summary[0] == ("2", "1 test failed.") and named == {failed}
        if failed == HEADER:
            ok = ok and re.search(rf"Caught signal to stop test #\d+ {re.escape(HEADER)} for: Segmentation_Fault\.", text)
        else:
            ok = ok and "Caught signal" not in text and re.search(r"\bat 915279093\b", text)
    if not ok:
        raise SystemExit(f"{text}\ntask evidence {name}: unexpected result, exit {code}, summary {summary}")
    print(f"task evidence {name}: {'passed' if failed is None else 'rejected by ' + failed}", flush=True)


def main():
    faults = fault_controls.wanted("verify:task-handover-packets", [
        (name, SOURCE, old) for name, old, _, _ in CONTROLS
    ])
    work, mode = Path(sys.argv[1]).resolve(), sys.argv[2]
    base = Path(tempfile.mkdtemp(prefix=f"task-evidence-{mode}.", dir=work))
    evidence = Path(tempfile.mkdtemp(prefix=f"task-evidence-{mode}.", dir=ROOT / ".raven"))

    def mutant_tree(scratch, name, old, new):
        tree = scratch / "tree"
        tree.mkdir()
        shutil.copytree(ROOT / "odin", tree / "odin", ignore=shutil.ignore_patterns(".raven", "*.bin"), symlinks=True)
        for linked in ("vendor", "examples"):
            (tree / linked).symlink_to(ROOT / linked)
        source = tree / SOURCE
        text = source.read_text()
        if text.count(old) != 1:
            raise SystemExit(f"task evidence {name}: the control must match one place")
        source.write_text(text.replace(old, new))
        return tree

    def part(name, old, new, failed):
        scratch = base / name
        scratch.mkdir()
        tree = mutant_tree(scratch, name, old, new) if faults and failed is not None else ROOT
        log = evidence / f"{name}.log"
        code, output = run(tree, scratch, mode, log)
        print(f"task evidence {name} exit {code} log {log.resolve()}", flush=True)
        judge(name, code, output, failed)

    parts = (("production", "", "", None), *(CONTROLS if faults else ()))
    with ThreadPoolExecutor(max_workers=3) as pool:
        for future in [pool.submit(part, *p) for p in parts]:
            future.result()


if __name__ == "__main__":
    main()
