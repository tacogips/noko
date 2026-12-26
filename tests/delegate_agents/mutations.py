#!/usr/bin/env python3
"""Mutation controls of docs/migration/noko-delegate-agents.md section 12.

usage: mutations.py EMPTY_DIR CLEAN_SUITE

CLEAN_SUITE holds the test binaries that the task built from the unchanged
sources, built with the flags of tests/clean_tests.py. For each mutant odin/ is
copied to EMPTY_DIR, vendor/ is linked, and each anchor, which must occur
exactly once, is replaced. The mutant must build. A native control must end with
exactly its test Failed and its diagnostic; a CLI control runs one case of
check.py, which must complete as a valid run and fail its named check with the
observed behaviour of that mutation. The checkout is never edited. At most two mutants run at once. Every verdict is a call, so -O removes
none; tests/adapters_test.py is the control of the verdicts.
"""
import json
import shutil
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "scripts"))
sys.path.append(str(ROOT / "tests"))
import clean_tests  # noqa: E402
import mutant_tests  # noqa: E402
import verdicts  # noqa: E402

CHECK = ROOT / "tests" / "delegate_agents" / "check.py"
CMD = "odin/cmd/noko/delegate_darwin.odin"
# The final line of check.py.
RECORD = "delegate_agents: record "
# The longest answer that is stored, and the stored states of a drone row.
LIMIT = 1048576
COMPLETED = 3


def unit(package, test, diagnostic):
    """test is package.name; diagnostic is the message of its failed assertion."""
    return ("unit", package, test, diagnostic)


def cli(case, diagnostic, witness):
    """diagnostic is the name of the check of that case that must fail; witness
    judges what that check saw."""
    return ("cli", case, diagnostic, witness)


# What each CLI control must have seen. A lookup that failed, an absent row and
# a command that only failed are none of these.
def wrote_late(seen):
    """The agent ran and its one query of an announced drone found no row."""
    return bool(seen.get("drone")) and seen.get("launches") == 1 and seen.get("seen") == [[]]


def queued_again(seen):
    return seen.get("code") == 0 and seen.get("state") == "Queued" and seen.get("reason") == "owner_lost"


def completed_over_length(seen):
    rows = seen.get("rows") or []
    return len(rows) == 1 and rows[0].get("state") == COMPLETED and rows[0].get("length") == LIMIT


def still_running(seen):
    """The cancel command gave up after its bounded wait."""
    return seen.get("code") == 1 and seen.get("stdout") == "Status: Running\n"


def unwarned(seen):
    return seen.get("code") == 0 and seen.get("warned") is False


# name, [(file, anchor, replacement)], controls
MUTANTS = [
    ("M1 the row is written after the turn",
     [(CMD, "shared, inserted := dstore.insert(s, record, l, .Starting)",
       "shared: []string\n\tinserted := dstore.Status.Ok"),
      (CMD, "\tr, got := dstore.get(s, id)\n\tif got != .Ok || !delegate.terminal(r.state) {",
       "\t_, _ = dstore.insert(s, record, l, .Starting)\n\tr, got := dstore.get(s, id)\n"
       "\tif got != .Ok || !delegate.terminal(r.state) {")],
     [cli("D4", "D4 the row is Starting when the agent starts", wrote_late)]),
    ("M2 a lost drone is queued again",
     [("odin/delegate/delegate.odin", "if s == .Starting || s == .Running {return .Unknown, true}",
       "if s == .Starting || s == .Running {return .Queued, true}")],
     [cli("D8", "D8 owner lost", queued_again),
      unit("delegate", "delegate.test_state_event_table", "M2 a step into Queued")]),
    ("M3 the length is ignored",
     [("odin/delegate/delegate.odin", "return f.answer_bytes <= MAX_ANSWER_BYTES ? .Completed : .Truncated",
       "return .Completed")],
     [cli("D7", "D7 over row", completed_over_length)]),
    ("M4 settle has no state condition",
     [("odin/delegate/store/store_darwin.odin",
       "\tstatus := apply(\n\t\ts,\n\t\tid,\n\t\t.Settle,\n\t\tresult,\n"
       "\t\t\"UPDATE drones SET state=?,reason=?,detail=?,usage=?,answer=?,answer_total=?,updated_at=\" + NOW +\n"
       "\t\t\" WHERE id=? AND state=?\",\n\t\t{reason, detail, usage, transmute([]u8)answer, total},\n\t)",
       "\t_, status := execute(\n\t\ts.db,\n"
       "\t\t\"UPDATE drones SET state=?,reason=?,detail=?,usage=?,answer=?,answer_total=?,updated_at=\" + NOW +\n"
       "\t\t\" WHERE id=?\",\n\t\ti64(result), reason, detail, usage, transmute([]u8)answer, total, id,\n\t)")],
     [unit("delegate/store", "delegatestore.test_settle_once_and_not_from_queued", "M4 a second settle")]),
    ("M5 the cancel flag does not reach the adapter",
     [("odin/delegate/agent/agent_darwin.odin", "return intrinsics.atomic_load(&t.stop)",
       "return false && intrinsics.atomic_load(&t.stop)")],
     [cli("D9", "D9 cancel command", still_running)]),
    ("M6 only equal folders are shared",
     [("odin/delegate/delegate.odin", "return a == b || inside(a, b) || inside(b, a)",
       "return a == b || (false && (inside(a, b) || inside(b, a)))")],
     [cli("D12", "D12 nested", unwarned)]),
    ("M7 a probe takes the exclusive lock",
     [("odin/delegate/store/lock_darwin.odin", "got, busy := flock_retry(fd, LOCK_SH | LOCK_NB)",
       "got, busy := flock_retry(fd, LOCK_EX | LOCK_NB)")],
     [unit("delegate/store", "delegatestore.test_lock_probing", "M7 a shared holder")]),
]

# The unmutated native controls; the unmutated CLI cases ran in check.py.
CLEAN = {
    "delegate": ["delegate.test_state_event_table"],
    "delegate/store": ["delegatestore.test_settle_once_and_not_from_queued", "delegatestore.test_lock_probing"],
}


def run(argv, cwd):
    done = subprocess.run(argv, cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                          text=True, errors="replace", timeout=1800)
    return done.returncode, done.stdout


def cli_killed(name, case, diagnostic, witness, code, output):
    """The targeted run must have exited 1 and end with its one record: a valid
    run of this case alone for one binary, in which this check failed with what
    the mutation does. Text of a diagnostic proves nothing."""
    lines = output.splitlines()
    records = [line for line in lines if line.startswith(RECORD)]
    killed = False
    if code == 1 and len(records) == 1 and lines[-1] == records[0]:
        try:
            found = json.loads(records[0][len(RECORD):])
            job = [[case, "b0"]]
            killed = (found["binaries"] == 1 and found["jobs"] == job and found["completed"] == job
                      and found["invalid"] == [] and found["checks"] >= len(found["failed"])
                      and any(failed["check"] == diagnostic and isinstance(failed["observed"], dict)
                              and witness(failed["observed"]) for failed in found["failed"]))
        except (ValueError, KeyError, TypeError, AttributeError):
            pass
    if not killed:
        raise verdicts.Rejected(f"{name} did not fail with {diagnostic!r} ({code}):\n{output[-6000:]}")


def unit_killed(mutants, name, tree, package, test, diagnostic, out):
    output = mutants.kill(name, tree, package, test, out)
    if diagnostic not in output:
        raise verdicts.Rejected(f"{name}: {test} failed without {diagnostic!r}:\n{output[-6000:]}")


def one(mutant, work, mutants, run=run):
    name, edits, controls = mutant
    base = work / name.split()[0]
    tree = base / "tree"
    tree.mkdir(parents=True)
    shutil.copytree(ROOT / "odin", tree / "odin", symlinks=True)
    (tree / "vendor").symlink_to(ROOT / "vendor")
    for file, anchor, replacement in edits:
        verdicts.replace_once(tree / file, anchor, replacement, name)
    binary = None
    for i, control in enumerate(controls):
        if control[0] == "unit":
            _, package, test, diagnostic = control
            unit_killed(mutants, name, tree, package, test, diagnostic, base / f"test-{i}")
            continue
        _, case, diagnostic, witness = control
        if binary is None:
            binary = base / "noko"
            verdicts.succeeded(f"{name} build", *run(["odin", "build", "odin/cmd/noko", "-o:none",
                                                      f"-out:{binary}"], tree))
        code, output = run([sys.executable, "-B", str(CHECK), "--cases", case, str(base / f"cli-{i}"), str(binary)],
                           ROOT)
        cli_killed(name, case, diagnostic, witness, code, output)
    print(f"killed {name}", flush=True)


def main(argv):
    if len(argv) != 2:
        sys.exit("usage: mutations.py EMPTY_DIR CLEAN_SUITE")
    work, suite = Path(argv[0]).resolve(), Path(argv[1]).resolve(strict=True)
    work.mkdir(parents=True, exist_ok=True)
    if any(work.iterdir()):
        sys.exit(f"scratch is not empty: {work}")
    clean = clean_tests.CleanTests(ROOT, work, run, suite)
    for package, tests in CLEAN.items():
        for test in tests:
            clean.single(package, test)
    clean.expect(CLEAN)
    mutants = mutant_tests.Mutants(run)
    with ThreadPoolExecutor(max_workers=2) as pool:
        list(pool.map(lambda mutant: one(mutant, work, mutants), MUTANTS))
    print(f"delegate_agents mutations: {len(MUTANTS)} killed")


if __name__ == "__main__":
    main(sys.argv[1:])
