"""Process acceptance for `review-run --store` Pause and Skip.

    python -B tests/review_skip/process.py NOKO_DEBUG NOKO_SPEED HARNESS_DEBUG HARNESS_SPEED

NOKO_* are production binaries. HARNESS_* are the private offline harness of
odin/planhost/tests/persist. Every case uses real processes, a real private
journal and the effect log of the synthetic child. No provider, network or user
file is used. Both modes must observe the same results.
"""
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "odin" / "planhost" / "tests"))
from review_persist_cli import KEYS, legacy_refused  # noqa: E402
from review_persist_fixture import Case, gone, plan  # noqa: E402
from review_persist_prod import Prod  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

ACTION_KEYS = KEYS | {"action", "replan", "head"}
FRAME = 1095
KILLED = -int(signal.SIGKILL)
# Tree call ordinals of clean boundaries in a drive from the start.
AFTER_REJECTION = 5
PAUSE = ["--pause-at-review"]

A = "r1|src/a.txt|2|first\nr2|src/b.txt|3|second"
A_AGAIN = "r2|src/b.txt|3|second\nr1|src/a.txt|2|first\nr2|src/b.txt|3|second"
B = "r1|src/a.txt|2|first\nr3|src/c.txt|3|third"
B_AGAIN = "r3|src/c.txt|3|third\nr1|src/a.txt|2|first"


def skip_flags(head):
    return ["--skip-review", head]


class Mode:
    def __init__(self, name, noko, harness, root):
        self.name, self.noko, self.harness, self.root = name, noko, harness, root
        self.next_run = 100
        self.seen = {}

    def case(self, name, script=None, limit=60):
        return Case(self.root, f"{self.name}-{name}", script, limit)

    def run_id(self):
        self.next_run += 1
        return self.next_run

    def env(self, case, kill=None):
        env = {"PATH": "/usr/bin:/bin", "HOME": str(case.home),
               "NOKO_TEST_TREE": str(case.tree), "NOKO_TEST_VERIFIER": str(case.verifier)}
        if kill:
            env["NOKO_TEST_KILL_TREE"] = str(kill)
        return env

    def argv(self, case, run_id, flags=(), *, resume=False, **kw):
        argv = [str(a) for a in case.argv(self.harness, run_id, resume=resume, **kw)]
        at = argv.index("--verify")
        return argv[:at] + list(flags) + argv[at:]

    def go(self, case, run_id, flags=(), *, resume=False, kill=None, **kw):
        p = subprocess.run(self.argv(case, run_id, flags, resume=resume, **kw),
                           env=self.env(case, kill), capture_output=True, timeout=90)
        return p.returncode, p.stdout, p.stderr

    def record(self, name, report):
        self.seen[name] = {k: v for k, v in report.items() if k not in ("head", "runId")}


def journal(case, run_id):
    return case.store / f"{run_id:016x}" / "journal"


def state(case, run_id):
    """Journal and receipt bytes, the only facts a refusal may not change."""
    receipt = case.store / f"h-{run_id:016x}" / "receipt"
    return journal(case, run_id).read_bytes(), receipt.read_bytes()


def parse(out, keys=ACTION_KEYS):
    report = json.loads(out)
    assert set(report) == keys, report
    return report


def acted(code, out, err, action):
    assert code == 1 and not err, (code, out, err)
    report = parse(out)
    assert report["action"] == action and not report["accepted"] and not report["approved"], report
    if action in ("paused", "skipped"):
        assert report["pending"] == "review" and report["stop"] == "none" and report["cause"] == "none", report
        assert re.fullmatch("[0-9a-f]{64}", report["head"]) and not report["replan"], report
    else:
        assert report["head"] is None and report["pending"] is None, report
        assert report["replan"] == (action == "cap"), report
    return report


def refused(mode, case, run_id, flags, *, contains=b"", **kw):
    before, effects = state(case, run_id), case.effect_lines()
    code, out, err = mode.go(case, run_id, flags, resume=True, **kw)
    assert code == 1 and not out and contains in err, (flags, code, out, err)
    assert state(case, run_id) == before and case.effect_lines() == effects, flags


def paused(mode, case, run_id, **kw):
    report = acted(*mode.go(case, run_id, PAUSE, **kw), "paused")
    return report


def skipped(mode, case, run_id, head, action="skipped"):
    effects = case.effect_lines()
    size = journal(case, run_id).stat().st_size
    report = acted(*mode.go(case, run_id, skip_flags(head), resume=True), action)
    # One claim and one Skip. No child ran.
    assert journal(case, run_id).stat().st_size == size + 2 * FRAME, report
    assert case.effect_lines() == effects, report
    return report


def count_cases(mode):
    case = mode.case("four")
    run_id = mode.run_id()
    first = paused(mode, case, run_id)
    assert (first["used"], first["visits"], first["streak"], first["verified"]) == (1, 0, 0, True), first
    assert case.roles() == [0]
    mode.record("pause", first)
    head, report = first["head"], first
    for visit in range(1, 4):
        previous, report = report, skipped(mode, case, run_id, head)
        assert (report["visits"], report["streak"], report["used"]) == (visit, 0, 1), report
        assert report["claim"] == previous["claim"] + 1 and report["revision"] == previous["revision"] + 2, report
        refused(mode, case, run_id, skip_flags(head), contains=b"stale")
        head = report["head"]
        mode.record(f"skip-{visit}", report)
    capped = skipped(mode, case, run_id, head, "cap")
    assert (capped["visits"], capped["used"], capped["cause"], capped["stop"]) == (4, 1, "failed", "cap"), capped
    mode.record("skip-4", capped)
    refused(mode, case, run_id, skip_flags(head))
    refused(mode, case, run_id, PAUSE, contains=b"denied")
    code, out, _ = mode.go(case, run_id, resume=True)
    report = parse(out, KEYS)
    assert code == 1 and report["stop"] == "cap" and not report["accepted"] and case.roles() == [0], report
    legacy_refused(mode.noko, case, run_id, case.effect_lines())

    # Two owners race with one head. At most one Skip commits.
    case = mode.case("race")
    run_id = mode.run_id()
    head = paused(mode, case, run_id)["head"]
    argv = mode.argv(case, run_id, skip_flags(head), resume=True)
    size = journal(case, run_id).stat().st_size
    procs = [subprocess.Popen(argv, env=mode.env(case), stdout=subprocess.PIPE, stderr=subprocess.PIPE) for _ in range(2)]
    results = [(p.communicate(timeout=90), p.returncode) for p in procs]
    winners = [out for (out, _), code in results if out]
    assert len(winners) == 1 and all(code == 1 for _, code in results), results
    assert parse(winners[0])["action"] == "skipped"
    assert journal(case, run_id).stat().st_size == size + 2 * FRAME and case.roles() == [0]


def refusal_cases(mode):
    finding = [A]
    # An accepted run, an active Review and a pending Accept cannot pause.
    case = mode.case("accepted")
    run_id = mode.run_id()
    code, out, err = mode.go(case, run_id)
    assert code == 0 and parse(out, KEYS)["accepted"], (out, err)
    refused(mode, case, run_id, PAUSE, contains=b"denied")
    refused(mode, case, run_id, skip_flags("1" * 64), contains=b"stale")

    case = mode.case("active-review", {"kill_parent": 2})
    run_id = mode.run_id()
    code, _, _ = mode.go(case, run_id)
    assert code == KILLED and case.roles() == [0, 1]
    gone([e[4] for e in case.effect_lines()])
    case.script({})
    refused(mode, case, run_id, PAUSE, contains=b"denied")

    # Accept is pending after a committed pass.
    case = mode.case("pending-accept")
    run_id = mode.run_id()
    code, _, _ = mode.go(case, run_id, kill=5)
    assert code == KILLED and case.roles() == [0, 1], (code, case.roles())
    refused(mode, case, run_id, PAUSE, contains=b"denied")

    # Wrong head, contract, plan and definition leave the head untouched.
    case = mode.case("guards", {"reviews": finding})
    run_id = mode.run_id()
    head = paused(mode, case, run_id)["head"]
    wrong = ("1" if head[0] != "1" else "2") + head[1:]
    refused(mode, case, run_id, skip_flags(wrong), contains=b"stale")
    other = case.dir / "other-contract"
    other.write_text("noko-review-contract-1\ncmd 1:62\n")
    refused(mode, case, run_id, skip_flags(head), contract=other)
    original = case.plan_file.read_text()
    case.plan_file.write_text(json.dumps({**json.loads(original), "maxIssues": 59}))
    refused(mode, case, run_id, skip_flags(head))
    case.plan_file.write_text(original)
    os.chmod(case.work, 0o755)
    refused(mode, case, run_id, skip_flags(head))
    os.chmod(case.work, 0o700)

    # Usage is refused before any effect.
    before = state(case, run_id)
    upper = "A" * 64
    bad = [["--skip"], ["--skip-review"], skip_flags(head[:-1]), skip_flags(upper), skip_flags("0" * 64),
           PAUSE + PAUSE, PAUSE + skip_flags(head), skip_flags(head) + PAUSE, skip_flags(head) + skip_flags(head)]
    for flags in bad:
        code, out, err = mode.go(case, run_id, flags, resume=True)
        assert code == 2 and not out, (flags, code, out, err)
    code, out, err = mode.go(case, run_id, skip_flags(head))
    assert code == 2 and not out, (code, out, err)
    assert state(case, run_id) == before

    # Missing launch authority and swapped roles leave the head untouched.
    argv = mode.argv(case, run_id, skip_flags(head), resume=True)
    unauthorized = [a for a in argv if a != "--authorize-launch"]
    swapped = list(argv)
    v, r = swapped.index("--verify") + 1, swapped.index("--review") + 1
    swapped[v], swapped[r] = swapped[r], swapped[v]
    effects = case.effect_lines()
    for name, command, want in (("unauthorized", unauthorized, 2), ("swapped", swapped, 1)):
        p = subprocess.run(command, env=mode.env(case), capture_output=True, timeout=90)
        assert p.returncode == want and not p.stdout, (name, p.returncode, p.stdout, p.stderr)
        assert state(case, run_id) == before and case.effect_lines() == effects, name
    assert skipped(mode, case, run_id, head)["visits"] == 1

    # A failed Verify never reaches a boundary that can be paused or skipped.
    case = mode.case("failed-verify", {"fail_role": 0})
    run_id = mode.run_id()
    report = acted(*mode.go(case, run_id, PAUSE), "stopped")
    assert report["visits"] == 0 and case.roles() == [0], report
    refused(mode, case, run_id, PAUSE, contains=b"denied")
    refused(mode, case, run_id, skip_flags("1" * 64), contains=b"stale")
    mode.record("failed-verify", report)


def edit_cases(mode):
    # An edit after the pause invalidates the proof before any debit.
    case = mode.case("edit-pause")
    run_id = mode.run_id()
    head = paused(mode, case, run_id)["head"]
    (case.tree / "work.txt").write_text("changed\n")
    report = acted(*mode.go(case, run_id, skip_flags(head), resume=True), "stopped")
    assert (report["stop"], report["visits"], report["verified"]) == ("tree_changed", 0, False), report
    assert case.roles() == [0]
    mode.record("edit-pause", report)
    # An edit after the Skip invalidates before the Review launches.
    case = mode.case("edit-skip")
    run_id = mode.run_id()
    skipped(mode, case, run_id, paused(mode, case, run_id)["head"])
    (case.tree / "work.txt").write_text("changed\n")
    code, out, _ = mode.go(case, run_id, resume=True)
    report = parse(out, KEYS)
    assert code == 1 and report["stop"] == "tree_changed" and report["visits"] == 1 and case.roles() == [0], report
    mode.record("edit-skip", report)


def rejected_then_paused(mode, name, reviews, **script):
    """Reject set zero, repair, verify again and pause before the next Review."""
    case = mode.case(name, {"reviews": reviews, **script})
    run_id = mode.run_id()
    code, _, _ = mode.go(case, run_id, kill=AFTER_REJECTION)
    assert code == KILLED and case.roles() == [0, 1], (code, case.roles())
    report = paused(mode, case, run_id, resume=True)
    assert (report["visits"], report["streak"], report["content"]) == (1, 1, 1), report
    after = skipped(mode, case, run_id, report["head"])
    assert (after["visits"], after["streak"]) == (2, 1), after
    return case, run_id


def convergence_cases(mode):
    route = [0, 1, 2, 0]
    # The same set reordered with a duplicate extends the streak across the Skip.
    case, run_id = rejected_then_paused(mode, "repeat", [A, A_AGAIN])
    code, out, _ = mode.go(case, run_id, resume=True)
    report = parse(out, KEYS)
    assert code == 1 and (report["visits"], report["streak"], report["stop"]) == (3, 2, "repeat"), report
    assert case.roles() == route + [1]
    mode.record("repeat", report)
    # One changed tuple restarts the streak. The dead Repair exposes the counts.
    case, run_id = rejected_then_paused(mode, "changed", [A, B], kill_parent=6)
    code, _, _ = mode.go(case, run_id, resume=True)
    assert code == KILLED and case.roles() == route + [1, 2], (code, case.roles())
    gone([e[4] for e in case.effect_lines()])
    report = acted(*mode.go(case, run_id, PAUSE, resume=True), "stopped")
    assert (report["visits"], report["streak"], report["cause"]) == (3, 1, "ambiguous"), report
    mode.record("changed", report)
    # Cap and repeat meet on the fourth visit and only the cap is reported.
    case, run_id = rejected_then_paused(mode, "cap", [A, B, B_AGAIN])
    code, out, _ = mode.go(case, run_id, resume=True)
    report = parse(out, KEYS)
    assert code == 1 and (report["visits"], report["streak"], report["stop"]) == (4, 2, "cap"), report
    mode.record("cap", report)
    # A pass after the Skip clears the streak and still needs one Accept.
    case, run_id = rejected_then_paused(mode, "pass", [A])
    code, _, _ = mode.go(case, run_id, resume=True, kill=3)
    assert code == KILLED and case.roles() == route + [1], (code, case.roles())
    refused(mode, case, run_id, PAUSE, contains=b"denied")
    code, out, _ = mode.go(case, run_id, resume=True)
    report = parse(out, KEYS)
    assert code == 0 and report["accepted"] and (report["visits"], report["streak"]) == (2, 0), report
    assert case.roles() == route + [1, 3], case.roles()
    mode.record("pass", report)
    # An edit after the approval invalidates before any Accept.
    case, run_id = rejected_then_paused(mode, "edit-approved", [A])
    code, _, _ = mode.go(case, run_id, resume=True, kill=3)
    assert code == KILLED and case.roles() == route + [1], (code, case.roles())
    (case.tree / "work.txt").write_text("changed\n")
    code, out, _ = mode.go(case, run_id, resume=True)
    report = parse(out, KEYS)
    assert code == 1 and report["stop"] == "tree_changed" and report["visits"] == 2, report
    assert not report["accepted"] and not report["approved"] and case.roles() == route + [1], report
    mode.record("edit-approved", report)


def budget_cases(mode):
    # A Skip debits no step. The next real Review still needs one.
    case = mode.case("budget")
    run_id = mode.run_id()
    report = paused(mode, case, run_id, steps=1)
    after = skipped(mode, case, run_id, report["head"])
    assert after["used"] == 1 and after["visits"] == 1, after
    code, out, _ = mode.go(case, run_id, resume=True)
    final = parse(out, KEYS)
    assert code == 1 and final["cause"] == "step_limit" and case.roles() == [0], final
    mode.record("budget", final)
    # A passed deadline wins over the Skip.
    case = mode.case("deadline")
    run_id = mode.run_id()
    report = paused(mode, case, run_id, deadline=3000)
    time.sleep(3.2)
    late = acted(*mode.go(case, run_id, skip_flags(report["head"]), resume=True), "stopped")
    assert late["cause"] == "timeout" and late["visits"] == 0, late
    mode.record("deadline", late)


def full_pipe():
    read, write = os.pipe()
    os.set_blocking(write, False)
    try:
        while True:
            os.write(write, b"x" * 4096)
    except BlockingIOError:
        pass
    try:
        while True:
            os.write(write, b"x")
    except BlockingIOError:
        pass
    os.set_blocking(write, True)
    return read, write


def crash_cases(mode):
    # Killed after the claim and before the Skip is selected. No visit.
    case = mode.case("crash-claim")
    run_id = mode.run_id()
    head = paused(mode, case, run_id)["head"]
    size = journal(case, run_id).stat().st_size
    code, out, _ = mode.go(case, run_id, skip_flags(head), resume=True, kill=1)
    assert code == KILLED and not out, (code, out)
    assert journal(case, run_id).stat().st_size == size + FRAME
    refused(mode, case, run_id, skip_flags(head), contains=b"stale")
    fresh = paused(mode, case, run_id, resume=True)
    assert fresh["visits"] == 0 and case.roles() == [0], fresh
    assert skipped(mode, case, run_id, fresh["head"])["visits"] == 1

    # Killed after the durable selection while the output is blocked. One visit.
    for name, prior in (("crash-selected", 0), ("crash-cap", 3)):
        case = mode.case(name)
        run_id = mode.run_id()
        head = paused(mode, case, run_id)["head"]
        for _ in range(prior):
            head = skipped(mode, case, run_id, head)["head"]
        size = journal(case, run_id).stat().st_size
        read, write = full_pipe()
        proc = subprocess.Popen(mode.argv(case, run_id, skip_flags(head), resume=True),
                                env=mode.env(case), stdout=write, stderr=subprocess.DEVNULL)
        try:
            end = time.monotonic() + 30
            while journal(case, run_id).stat().st_size != size + 2 * FRAME:
                assert proc.poll() is None and time.monotonic() < end, "no durable Skip"
                time.sleep(0.01)
        finally:
            proc.kill()
            proc.wait()
            os.close(read)
            os.close(write)
        assert proc.returncode == KILLED
        if prior:
            code, out, _ = mode.go(case, run_id, resume=True)
            report = parse(out, KEYS)
            assert code == 1 and report["visits"] == 4 and report["stop"] == "cap", report
        else:
            report = paused(mode, case, run_id, resume=True)
            assert report["visits"] == 1, report
        assert case.roles() == [0]
        mode.record(name, report)

    # A lost output never rolls the commit back.
    case = mode.case("output-loss")
    run_id = mode.run_id()
    head = paused(mode, case, run_id)["head"]
    read, write = os.pipe()
    os.close(read)
    proc = subprocess.run(mode.argv(case, run_id, skip_flags(head), resume=True),
                          env=mode.env(case), stdout=write, stderr=subprocess.DEVNULL, timeout=90)
    os.close(write)
    assert proc.returncode == 1, proc.returncode
    assert paused(mode, case, run_id, resume=True)["visits"] == 1


def production_cases(mode):
    """The shipped binary with its trusted hooks runs no verifier on a Skip."""
    case = Prod(mode.root, f"{mode.name}-prod")
    run_id = mode.run_id()
    env = {"PATH": "/usr/bin:/bin", "HOME": str(case.home)}

    def go(flags, resume):
        argv = [str(a) for a in case.argv(mode.noko, run_id, resume=resume)]
        at = argv.index("--verify")
        p = subprocess.run(argv[:at] + flags + argv[at:], env=env, capture_output=True, timeout=90)
        return p.returncode, p.stdout, p.stderr

    first = acted(*go(PAUSE, False), "paused")
    runs, effects = case.runs(), case.effect_lines()
    assert len(runs) >= 1 and case.roles() == [0], (runs, case.roles())
    report = acted(*go(skip_flags(first["head"]), True), "skipped")
    assert report["visits"] == 1 and case.runs() == runs and case.effect_lines() == effects, report
    mode.record("production", report)


def main(noko_debug, noko_speed, harness_debug, harness_speed, scratch):
    assert plan(60)["maxIssues"] == 60
    results = {}
    for name, noko, harness in check_modes.given((("debug", noko_debug, harness_debug), ("speed", noko_speed, harness_speed))):
        mode = Mode(name, noko, harness, scratch)
        for cases in (count_cases, refusal_cases, edit_cases, convergence_cases, budget_cases, crash_cases,
                      production_cases):
            cases(mode)
            print(f"review-skip process: {name} {cases.__name__} ok", flush=True)
        results[name] = mode.seen
    if len(results) > 1:
        assert results["debug"].keys() == results["speed"].keys()
        for key, value in results["debug"].items():
            assert value == results["speed"][key], (key, value, results["speed"][key])
    print(f"review-skip process: {check_modes.describe(results)} agree on {len(results['debug'])} observations")


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("Assertions are required")
    assert len(sys.argv) == 5, __doc__
    paths = [Path(p).resolve(strict=True) if p else "" for p in sys.argv[1:5]]
    Path(".raven").mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=Path(".raven").resolve(), prefix="review-skip.") as td:
        os.chmod(td, 0o700)
        main(*paths, Path(td))
