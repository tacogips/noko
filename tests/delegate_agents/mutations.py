#!/usr/bin/env python3
"""Mutation controls of docs/migration/noko-delegate-agents.md section 12.

Argument: an absent or empty scratch directory. For each mutant odin/ is copied
there, vendor/ is linked, and each anchor, which must occur exactly once, is
replaced. A mutant must still compile and must fail with its label. The
checkout is never edited. At most two mutants run at once.
"""
import os
import shutil
import subprocess
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.append(str(ROOT / "scripts"))
import check_modes  # noqa: E402
WORK = Path(sys.argv[1]).resolve()
CHECK = ROOT / "tests" / "delegate_agents" / "check.py"
CMD = "odin/cmd/noko/delegate_darwin.odin"


def unit(package, test):
    return ("unit", package, test)


def cli(case):
    return ("cli", case)


# name, label, [(file, anchor, replacement)], controls
MUTANTS = [
    ("M1 the row is written after the turn", "FAIL: D4",
     [(CMD, "shared, inserted := dstore.insert(s, record, l, .Starting)",
       "shared: []string\n\tinserted := dstore.Status.Ok"),
      (CMD, "\tr, got := dstore.get(s, id)\n\tif got != .Ok || !delegate.terminal(r.state) {",
       "\t_, _ = dstore.insert(s, record, l, .Starting)\n\tr, got := dstore.get(s, id)\n"
       "\tif got != .Ok || !delegate.terminal(r.state) {")],
     [cli("D4")]),
    ("M2 a lost drone is queued again", "",
     [("odin/delegate/delegate.odin", "if s == .Starting || s == .Running {return .Unknown, true}",
       "if s == .Starting || s == .Running {return .Queued, true}")],
     [(cli("D8"), "FAIL: D8"), (unit("delegate", "test_state_event_table"), "M2 a step into Queued")]),
    ("M3 the length is ignored", "FAIL: D7",
     [("odin/delegate/delegate.odin", "return f.answer_bytes <= MAX_ANSWER_BYTES ? .Completed : .Truncated",
       "return .Completed")],
     [cli("D7")]),
    ("M4 settle has no state condition", "M4 a second settle",
     [("odin/delegate/store/store_darwin.odin",
       "\tstatus := apply(\n\t\ts,\n\t\tid,\n\t\t.Settle,\n\t\tresult,\n"
       "\t\t\"UPDATE drones SET state=?,reason=?,detail=?,usage=?,answer=?,answer_total=?,updated_at=\" + NOW +\n"
       "\t\t\" WHERE id=? AND state=?\",\n\t\t{reason, detail, usage, transmute([]u8)answer, total},\n\t)",
       "\t_, status := execute(\n\t\ts.db,\n"
       "\t\t\"UPDATE drones SET state=?,reason=?,detail=?,usage=?,answer=?,answer_total=?,updated_at=\" + NOW +\n"
       "\t\t\" WHERE id=?\",\n\t\ti64(result), reason, detail, usage, transmute([]u8)answer, total, id,\n\t)")],
     [unit("delegate/store", "test_settle_once_and_not_from_queued")]),
    ("M5 the cancel flag does not reach the adapter", "FAIL: D9",
     [("odin/delegate/agent/agent_darwin.odin", "return intrinsics.atomic_load(&t.stop)",
       "return false && intrinsics.atomic_load(&t.stop)")],
     [cli("D9")]),
    ("M6 only equal folders are shared", "FAIL: D12",
     [("odin/delegate/delegate.odin", "return a == b || inside(a, b) || inside(b, a)",
       "return a == b || (false && (inside(a, b) || inside(b, a)))")],
     [cli("D12")]),
    ("M7 a probe takes the exclusive lock", "M7 a shared holder",
     [("odin/delegate/store/lock_darwin.odin", "got, busy := flock_retry(fd, LOCK_SH | LOCK_NB)",
       "got, busy := flock_retry(fd, LOCK_EX | LOCK_NB)")],
     [unit("delegate/store", "test_lock_probing")]),
]

PACKAGE_NAMES = {"delegate": "delegate", "delegate/store": "delegatestore"}


def run(argv, cwd, env=None):
    done = subprocess.run(argv, cwd=cwd, capture_output=True, text=True, timeout=1800,
                          env={**os.environ, **(env or {})})
    return done.returncode, done.stdout + done.stderr


def test_argv(package, test, out):
    return ["odin", "test", f"odin/{package}", *check_modes.plain(), f"-define:ODIN_TEST_NAMES={PACKAGE_NAMES[package]}.{test}",
            "-define:ODIN_TEST_THREADS=1", f"-out:{out}"]


def one(mutant):
    name, label, edits, controls = mutant
    base = WORK / name.split()[0]
    tree = base / "tree"
    tree.mkdir(parents=True)
    shutil.copytree(ROOT / "odin", tree / "odin", symlinks=True)
    (tree / "vendor").symlink_to(ROOT / "vendor")
    for file, anchor, replacement in edits:
        path = tree / file
        text = path.read_text()
        assert text.count(anchor) == 1, f"{name}: anchor occurs {text.count(anchor)} times in {file}"
        path.write_text(text.replace(anchor, replacement))
    binary = None
    for i, control in enumerate(controls):
        want = label
        if isinstance(control[0], tuple):
            control, want = control
        if control[0] == "unit":
            code, output = run(test_argv(control[1], control[2], base / f"test-{i}"), tree)
        else:
            if binary is None:
                binary = base / "noko"
                code, output = run(["odin", "build", "odin/cmd/noko", "-o:none", f"-out:{binary}"], tree)
                assert code == 0, f"{name} does not compile:\n{output[-3000:]}"
            code, output = run([sys.executable, "-B", str(CHECK), str(base / f"cli-{i}"), str(binary)], ROOT,
                               {"NOKO_DELEGATE_CASES": control[1]})
        # A label printed by a run proves that the mutant compiled.
        assert code != 0 and want in output, f"{name} survived or did not compile ({code}):\n{output[-3000:]}"
    print(f"killed {name}", flush=True)


def main():
    WORK.mkdir(parents=True, exist_ok=True)
    assert not any(WORK.iterdir()), f"scratch is not empty: {WORK}"
    # The unmutated tests pass first; the unmutated CLI cases ran in check.py.
    for package, test in (("delegate", "test_state_event_table"),
                          ("delegate/store", "test_settle_once_and_not_from_queued"),
                          ("delegate/store", "test_lock_probing")):
        code, output = run(test_argv(package, test, WORK / "control"), ROOT)
        assert code == 0 and "Finished 1 test" in output, f"unmutated {test} fails:\n{output[-3000:]}"
    (WORK / "control").unlink(missing_ok=True)
    with ThreadPoolExecutor(max_workers=2) as pool:
        list(pool.map(one, MUTANTS))
    print(f"delegate_agents mutations: {len(MUTANTS)} killed")


main()
