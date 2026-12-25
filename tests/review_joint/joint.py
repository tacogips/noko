"""Cross-feature acceptance: typed review targets together with Pause and Skip.

    python -B tests/review_joint/joint.py NOKO_DEBUG NOKO_SPEED HARNESS_DEBUG HARNESS_SPEED SCRATCH

NOKO_* are production binaries with the trusted hooks. HARNESS_* are the private
offline harness of odin/planhost/tests/persist and serve only the controlled
kills. The workers are the synthetic controllers of the two earlier suites.
Their effect logs, the verifier log, the journal bytes and the receipt bytes are
the independent sources. No provider, network or user file is used. SCRATCH is
a private run directory. Both modes must observe the same results.
"""
import json
import os
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "odin" / "planhost" / "tests"))
sys.path.insert(0, str(ROOT / "tests" / "review_skip"))
from process import FRAME, KILLED, PAUSE, full_pipe, journal, skip_flags, state  # noqa: E402
from review_persist import BARRIERS  # noqa: E402
from review_persist_cli import KEYS  # noqa: E402
from review_persist_fixture import Case, gone  # noqa: E402
from review_persist_prod import Prod  # noqa: E402
from review_targets import TYPED_KEYS, Barrier, Typed  # noqa: E402
from review_targets_fixture import rejection  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

D, I = "design", "implementation"
OTHER = {D: I, I: D}
# Wire values that this suite reads back from the journal on its own.
SEAL = 80
OP_AT = 110
OP_CLAIM, OP_SKIP = 0, 9
GATE_BYTE = {None: 0, D: 1, I: 2}
ACTION_KEYS = {None: KEYS | {"action", "replan", "head"}, D: TYPED_KEYS | {"action", "head"}}
ACTION_KEYS[I] = ACTION_KEYS[D]
DRIVE_KEYS = {None: KEYS, D: TYPED_KEYS, I: TYPED_KEYS}

A = "r1 src/a.txt medium first"
B = "r2 src/b.txt high second"
C = "r3 src/c.txt low third"
# The canonical tuples of A and B as the repair worker decodes them.
TUPLES_AB = [["r1", "src/a.txt", 2, "first"], ["r2", "src/b.txt", 3, "second"]]
LEGACY_A = "r1|src/a.txt|2|first\nr2|src/b.txt|3|second"
LEGACY_A_AGAIN = "r2|src/b.txt|3|second\nr1|src/a.txt|2|first\nr2|src/b.txt|3|second"


def unique(pairs):
    keys = [k for k, _ in pairs]
    assert len(set(keys)) == len(keys), ("duplicate JSON keys", keys)
    return dict(pairs)


class Run:
    """One run of one case. target None is the legacy contract."""

    def __init__(self, mode, case, target, *, binary=None):
        self.mode, self.case, self.target = mode, case, target
        self.binary = binary or mode.noko
        self.id = mode.run_id()

    def env(self, kill=None):
        env = {"PATH": "/usr/bin:/bin", "HOME": str(self.case.home),
               "NOKO_TEST_TREE": str(self.case.tree), "NOKO_TEST_VERIFIER": str(self.case.verifier)}
        if kill:
            env["NOKO_TEST_KILL_TREE"] = str(kill)
        return env

    def argv(self, flags=(), *, resume=False, **kw):
        argv = [str(a) for a in self.case.argv(self.binary, self.id, resume=resume, **kw)]
        at = argv.index("--verify")
        return argv[:at] + list(flags) + argv[at:]

    def go(self, flags=(), *, resume=True, kill=None, **kw):
        p = subprocess.run(self.argv(flags, resume=resume, **kw), env=self.env(kill),
                           capture_output=True, timeout=90)
        return p.returncode, p.stdout, p.stderr

    def report(self, out, keys):
        report = json.loads(out, object_pairs_hook=unique)
        assert set(report) == keys and report["runId"] == self.id, report
        return report

    def image(self):
        return journal(self.case, self.id).read_bytes()

    def selected(self):
        """Revision and chain digest of the journal seal, read without production code."""
        seal = self.image()[-SEAL:]
        assert seal[:8] == (b"NOKORVE1" if self.target is None else b"NOKORVE2"), seal[:8]
        return struct.unpack_from("<Q", seal, 8)[0], seal[16:48].hex()

    def facts(self):
        """Everything a refusal or a Skip may not touch outside the journal."""
        runs = self.case.runs() if isinstance(self.case, Prod) else []
        return self.case.effect_lines(), runs

    def act(self, flags, action, *, resume=True, **kw):
        code, out, err = self.go(flags, resume=resume, **kw)
        assert code == 1 and not err, (flags, code, out, err)
        report = self.report(out, ACTION_KEYS[self.target])
        assert report["action"] == action and not report["accepted"] and not report["approved"], report
        revision, digest = self.selected()
        assert report["revision"] == revision, report
        if action in ("paused", "skipped"):
            assert report["pending"] == "review" and report["stop"] == "none" and report["cause"] == "none", report
            assert report["verified"] and not report["replan"] and report["head"] == digest, report
        else:
            assert report["head"] is None and report["pending"] is None, report
        if action == "cap":
            assert report["replan"] and report["stop"] == "cap" and report["cause"] == "failed", report
        self.mode.record(report)
        return report

    def pause(self, **kw):
        return self.act(PAUSE, "paused", **kw)

    def skip(self, before, action="skipped"):
        """Exactly one claim and one Skip of the active gate, and no process."""
        facts, size = self.facts(), len(self.image())
        report = self.act(skip_flags(before["head"]), action)
        image = self.image()
        assert len(image) == size + 2 * FRAME and self.facts() == facts, report
        assert report["claim"] == before["claim"] + 1 and report["revision"] == before["revision"] + 2, report
        assert (report["used"], report["content"]) == (before["used"], before["content"]), report
        assert report["visits"] == before["visits"] + 1 and report["streak"] == before["streak"], report
        frames = [image[-SEAL - 2 * FRAME:-SEAL - FRAME], image[-SEAL - FRAME:-SEAL]]
        assert [f[OP_AT] for f in frames] == [OP_CLAIM, OP_SKIP], report
        magic = b"NOKORVR1" if self.target is None else b"NOKORVR2"
        active = report.get("target")
        assert all(f[:8] == magic and f[12] == GATE_BYTE[active] for f in frames), (active, report)
        if self.target is not None:
            assert active == before["target"] and report[OTHER[active]] == before[OTHER[active]], report
            assert report[active] == [report["visits"], report["streak"]], report
        return report

    def drive(self, code=1, **kw):
        got, out, err = self.go(**kw)
        assert got == code and not err, (got, out, err)
        report = self.report(out, DRIVE_KEYS[self.target])
        assert report["accepted"] == (code == 0), report
        self.mode.record(report)
        return report

    def refused(self, flags=(), *, code=1, contains=b"", **kw):
        before, facts = state(self.case, self.id), self.facts()
        got, out, err = self.go(flags, **kw)
        assert got == code and not out and contains in err, (flags, got, out, err)
        assert state(self.case, self.id) == before and self.facts() == facts, (flags, err)

    def observe(self, code):
        """A terminal reopen reproduces the output and changes no byte."""
        before, facts = state(self.case, self.id), self.facts()
        first = self.go()
        assert first[0] == code and self.go() == first, first
        assert state(self.case, self.id) == before and self.facts() == facts
        return self.report(first[1], DRIVE_KEYS[self.target])

    def launched(self, roles, gates=None):
        log = self.case.effect_lines()
        assert [e[0] for e in log] == roles, log
        assert [e[1] for e in log] == list(range(1, len(log) + 1)), log
        if gates is not None:
            assert [e[6] for e in log] == gates, log
        # Verifier commands are reaped as well as the role workers.
        runs = self.case.runs() if isinstance(self.case, Prod) else []
        gone([e[4] for e in log] + [int(pid) for pid in runs])
        return log


class Mode:
    def __init__(self, name, noko, harness, root):
        self.name, self.noko, self.harness, self.root = name, noko, harness, root
        self.next_run, self.current, self.seen = 500, "", {}

    def run_id(self):
        self.next_run += 1
        return self.next_run

    def record(self, report):
        key = f"{self.current}-{len(self.seen)}"
        self.seen[key] = {k: v for k, v in report.items() if k != "head"}

    def production(self, name, target, script=None, **kw):
        """The shipped binary with its trusted hooks."""
        self.current = name
        tag = f"{self.name}-{name}"
        case = Prod(self.root, tag, script) if target is None else Typed(self.root, tag, script, target)
        return Run(self, case, target, **kw)

    def cuttable(self, name, target, script=None):
        """The private harness, which alone can kill at a clean boundary."""
        self.current = name
        tag = f"{self.name}-{name}"
        case = Case(self.root, tag, script) if target is None else Barrier(self.root, tag, script, target)
        return Run(self, case, target, binary=self.harness)


def boundary_cases(mode):
    for target in (D, I, None):
        run = mode.production(f"four-{target}", target)
        first = run.pause(resume=False)
        assert (first["used"], first["visits"], first["streak"], first["claim"]) == (1, 0, 0, 1), first
        if target:
            assert first["target"] == target and first[D] == [0, 0] and first[I] == [0, 0], first
        skipped = run.skip(first)
        again = run.pause()
        assert (again["claim"], again["revision"], again["visits"]) == \
               (skipped["claim"] + 1, skipped["revision"] + 1, 1), again
        run.refused(skip_flags(first["head"]), contains=b"stale")
        run.refused(skip_flags(skipped["head"]), contains=b"stale")
        report = again
        for _ in range(2):
            report = run.skip(report)
        capped = run.skip(report, "cap")
        assert (capped["visits"], capped["streak"], capped["used"]) == (4, 0, 1), capped
        run.refused(skip_flags(report["head"]), contains=b"stale")
        run.refused(skip_flags(run.selected()[1]), contains=b"denied")
        run.refused(PAUSE, contains=b"denied")
        final = run.observe(1)
        assert final["stop"] == "cap" and final["visits"] == 4 and not final["accepted"], final
        if target:
            assert final["replan"] and final[target] == [4, 0] and final[OTHER[target]] == [0, 0], final
            # A terminal observation still needs exactly the sealed initial gate.
            for wrong in (OTHER[target], None):
                run.case.target = wrong
                run.refused(contains=b"identity_mismatch")
            run.case.target = target
        run.launched([0])
        assert run.case.runs(), "the verified boundary ran no verifier"

    # Two owners race with one head. At most one Skip commits.
    run = mode.production("race", D)
    head = run.pause(resume=False)["head"]
    size = len(run.image())
    procs = [subprocess.Popen(run.argv(skip_flags(head), resume=True), env=run.env(),
                              stdout=subprocess.PIPE, stderr=subprocess.PIPE) for _ in range(2)]
    results = [(p.communicate(timeout=90), p.returncode) for p in procs]
    winners = [out for (out, _), code in results if out]
    assert len(winners) == 1 and all(code == 1 for _, code in results), results
    won = run.report(winners[0], ACTION_KEYS[D])
    assert won["action"] == "skipped" and won[D] == [1, 0], won
    assert len(run.image()) == size + 2 * FRAME
    run.launched([0])


def redirected(mode, name, initial, reviews, **script):
    """Reject A and B from the initial gate to the other, repair, verify and pause."""
    to = OTHER[initial]
    run = mode.cuttable(f"{name}-{initial}", initial, {"reviews": reviews, **script})
    code, out, _ = run.go(resume=False, kill=BARRIERS["after-rejection"])
    assert code == KILLED and not out, (code, out)
    run.launched([0, 1], [initial, initial])
    report = run.pause()
    assert (report["target"], report["visits"], report["streak"], report["content"]) == (to, 1, 1, 1), report
    assert report[to] == [1, 1] and report[initial] == [0, 0], report
    log = run.launched([0, 1, 2, 0], [initial, initial, to, to])
    repaired = [e[7] for e in log if e[0] == 2]
    assert len(repaired) == 1, log
    return run, report, repaired[0]


def history_cases(mode):
    for initial in (D, I):
        to = OTHER[initial]
        head = [initial, initial, to, to]

        # The same set reordered with a duplicate extends the streak across the Skip.
        run, report, repaired = redirected(
            mode, "repeat", initial, [rejection(to, A, B), rejection(to, B, A, A)])
        assert repaired == TUPLES_AB, repaired
        # The current gate is never a substitute for the sealed initial gate.
        for wrong in (to, None):
            run.case.target = wrong
            run.refused(PAUSE, contains=b"identity_mismatch")
            run.refused(skip_flags(report["head"]), contains=b"identity_mismatch")
            run.refused(contains=b"identity_mismatch")
        run.case.target = initial
        skipped = run.skip(report)
        assert skipped[to] == [2, 1], skipped
        final = run.drive()
        assert (final["stop"], final[to], final[initial]) == ("repeat", [3, 2], [0, 0]), final
        assert final["replan"], final
        run.launched([0, 1, 2, 0, 1], head + [to])
        run.observe(1)

        # One changed tuple restarts the streak. The dead Repair exposes the counts.
        run, report, _ = redirected(
            mode, "changed", initial, [rejection(to, A, B), rejection(to, A, C)], kill_parent=6)
        run.skip(report)
        code, out, _ = run.go()
        assert code == KILLED and not out, (code, out)
        run.launched([0, 1, 2, 0, 1, 2], head + [to, to])
        stopped = run.act(PAUSE, "stopped")
        assert (stopped[to], stopped["cause"], stopped["replan"]) == ([3, 1], "ambiguous", False), stopped

        # A rejection back to the initial gate has a history of its own.
        run, report, _ = redirected(
            mode, "interleave", initial,
            [rejection(to, A, B), rejection(initial, A, B), rejection(to, B, A, A)])
        run.skip(report)
        final = run.drive()
        assert (final["stop"], final["target"]) == ("repeat", to), final
        assert (final[to], final[initial]) == ([3, 2], [1, 1]), final
        run.launched([0, 1, 2, 0, 1, 2, 0, 1], head + [to, initial, initial, initial])

        # Cap and repeat meet on the fourth visit and only the cap is reported.
        run, report, _ = redirected(
            mode, "cap", initial, [rejection(to, A), rejection(to, B), rejection(to, B)])
        run.skip(report)
        final = run.drive()
        assert (final["stop"], final[to], final["replan"]) == ("cap", [4, 2], True), final
        run.launched([0, 1, 2, 0, 1, 2, 0, 1], head + [to] * 4)

        # A pass after the Skip clears the streak and needs one genuine Accept.
        run, report, _ = redirected(mode, "pass", initial, [rejection(to, A)])
        run.skip(report)
        final = run.drive(0)
        assert (final[to], final[initial], final["cause"]) == ([2, 0], [0, 0], "succeeded"), final
        run.launched([0, 1, 2, 0, 1, 3], head + [to, to])
        assert run.observe(0) == final

    # The legacy contract keeps its single history over the same continuation.
    run = mode.cuttable("legacy", None, {"reviews": [LEGACY_A, LEGACY_A_AGAIN]})
    code, _, _ = run.go(resume=False, kill=BARRIERS["after-rejection"])
    assert code == KILLED
    report = run.pause()
    assert (report["visits"], report["streak"]) == (1, 1), report
    added = run.argv(skip_flags(report["head"]), resume=True)
    at = added.index("--verifier-contract") + 2
    added[at:at] = ["--review-target", D]
    before, effects = state(run.case, run.id), run.case.effect_lines()
    p = subprocess.run(added, env=run.env(), capture_output=True, timeout=90)
    assert p.returncode == 1 and not p.stdout and b"identity_mismatch" in p.stderr, (p.stdout, p.stderr)
    assert state(run.case, run.id) == before and run.case.effect_lines() == effects
    skipped = run.skip(report)
    assert (skipped["visits"], skipped["streak"]) == (2, 1), skipped
    final = run.drive()
    assert (final["stop"], final["visits"], final["streak"]) == ("repeat", 3, 2), final
    run.launched([0, 1, 2, 0, 1])


def refusal_cases(mode):
    run = mode.production("guards", D)
    head = run.pause(resume=False)["head"]
    other = mode.production("guards-foreign", D)
    foreign = other.pause(resume=False)["head"]
    wrong = ("1" if head[0] != "1" else "2") + head[1:]
    for value in (wrong, foreign):
        run.refused(skip_flags(value), contains=b"stale")

    # Usage is refused before any effect.
    pick = ["--review-target", D]
    for flags in (["--skip"], ["--skip-review"], skip_flags(head[:-1]), skip_flags("A" * 64),
                  skip_flags("0" * 64), PAUSE + PAUSE, PAUSE + skip_flags(head), skip_flags(head) + PAUSE,
                  skip_flags(head) + skip_flags(head), PAUSE + pick, skip_flags(head) + pick, ["--resume"],
                  # A missing target value, limits on a resume and input pins.
                  ["--review-target"], ["--max-steps", "60"], ["--deadline-ms", "20000"],
                  ["--param", "name=value"]):
        run.refused(flags, code=2)
    run.refused(skip_flags(head), code=2, resume=False)
    unauthorized = [a for a in run.argv(skip_flags(head), resume=True) if a != "--authorize-launch"]
    swapped = run.argv(skip_flags(head), resume=True)
    verify, review = swapped.index("--verify") + 1, swapped.index("--review") + 1
    swapped[verify], swapped[review] = swapped[review], swapped[verify]
    for command, want in ((unauthorized, 2), (swapped, 1)):
        before, facts = state(run.case, run.id), run.facts()
        p = subprocess.run(command, env=run.env(), capture_output=True, timeout=90)
        assert p.returncode == want and not p.stdout, (command, p.returncode, p.stdout, p.stderr)
        assert state(run.case, run.id) == before and run.facts() == facts, command

    # A substituted target, contract, plan or workspace is another run.
    for target in (I, None):
        run.case.target = target
        run.refused(skip_flags(head), contains=b"identity_mismatch")
    run.case.target = D
    contract = run.case.dir / "other-contract"
    run.case.write_contract([str(run.case.check), "other"], path=contract)
    run.refused(skip_flags(head), contract=contract)
    original = run.case.plan_file.read_text()
    run.case.plan_file.write_text(json.dumps({**json.loads(original), "maxIssues": 59}))
    run.refused(skip_flags(head))
    run.case.plan_file.write_text(original)
    os.chmod(run.case.work, 0o755)
    run.refused(skip_flags(head))
    os.chmod(run.case.work, 0o700)
    run.skip(run.pause())
    run.launched([0])

    # An edit is a committed invalidation without a visit, not a preflight denial.
    for target in (D, None):
        run = mode.production(f"edited-{target}", target)
        head = run.pause(resume=False)["head"]
        size = len(run.image())
        (run.case.work / "work.txt").write_text("changed\n")
        stopped = run.act(skip_flags(head), "stopped")
        assert (stopped["stop"], stopped["visits"], stopped["verified"]) == ("tree_changed", 0, False), stopped
        assert len(run.image()) == size + 2 * FRAME
        run.launched([0])

    # A bad reply after a Skip is a charged failure without another visit.
    echo = "noko-target-2 design\n"
    bad = {
        "wrong-echo": "noko-target-2 implementation\nfinding design " + A + "\n",
        "mixed-targets": echo + "finding design " + A + "\nfinding implementation " + B + "\n",
        "legacy-set": echo + "noko-findings-1 00\nfinding design " + A + "\n",
        "no-findings": echo + "rejected without evidence\n",
    }
    for name, raw in bad.items():
        run = mode.production(f"bad-{name}", D, {"reviews": [{"raw": raw}]})
        run.skip(run.pause(resume=False))
        final = run.drive()
        assert (final["cause"], final["used"], final[D], final[I]) == ("failed", 2, [1, 0], [0, 0]), final
        run.launched([0, 1], [D, D])
        run.observe(1)

    # An active Review and a pending Accept refuse both actions before the claim.
    run = mode.cuttable("active-review", I, {"kill_parent": 2})
    code, _, _ = run.go(resume=False)
    assert code == KILLED
    run.launched([0, 1], [I, I])
    run.case.script({})
    run.refused(PAUSE, contains=b"denied")
    run.refused(skip_flags(run.selected()[1]), contains=b"denied")
    run = mode.cuttable("pending-accept", I)
    code, _, _ = run.go(resume=False, kill=BARRIERS["after-rejection"])
    assert code == KILLED
    run.launched([0, 1], [I, I])
    run.refused(PAUSE, contains=b"denied")
    run.refused(skip_flags(run.selected()[1]), contains=b"denied")

    # A damaged stored set fails closed before the claim.
    run, report, _ = redirected(mode, "damaged", I, [rejection(D, A)])
    tagged = bytes([GATE_BYTE[D]]) + struct.pack("<I", 1)
    sets = [p for p in run.case.store.rglob("*") if p.is_file() and p.read_bytes()[:5] == tagged]
    assert len(sets) == 1, sets
    data, permissions = sets[0].read_bytes(), sets[0].stat().st_mode & 0o777
    sets[0].chmod(0o600)
    sets[0].write_bytes(data[:-1] + bytes([data[-1] ^ 1]))
    sets[0].chmod(permissions)
    for flags in (skip_flags(report["head"]), PAUSE, []):
        run.refused(flags)


def crash_cases(mode):
    # Killed after the claim and before the Skip is selected. No visit.
    run, report, _ = redirected(mode, "crash-claim", D, [rejection(I, A)])
    size = len(run.image())
    code, out, _ = run.go(skip_flags(report["head"]), kill=1)
    assert code == KILLED and not out and len(run.image()) == size + FRAME, (code, out)
    run.refused(skip_flags(report["head"]), contains=b"stale")
    fresh = run.pause()
    assert (fresh["target"], fresh[I], fresh[D]) == (I, [1, 1], [0, 0]), fresh
    assert run.skip(fresh)[I] == [2, 1]

    # Killed after the durable selection while the output is blocked. One visit.
    run, report, _ = redirected(mode, "crash-selected", I, [rejection(D, A)])
    size, facts = len(run.image()), run.facts()
    read, write = full_pipe()
    proc = subprocess.Popen(run.argv(skip_flags(report["head"]), resume=True), env=run.env(),
                            stdout=write, stderr=subprocess.DEVNULL)
    try:
        end = time.monotonic() + 30
        while len(run.image()) != size + 2 * FRAME:
            assert proc.poll() is None and time.monotonic() < end, "no durable Skip"
            time.sleep(0.01)
    finally:
        proc.kill()
        proc.wait()
        os.close(read)
        os.close(write)
    assert proc.returncode == KILLED and run.facts() == facts
    run.refused(skip_flags(report["head"]), contains=b"stale")
    after = run.pause()
    assert (after["target"], after[D], after[I]) == (D, [2, 1], [0, 0]), after

    # An uncommitted driver effect is never sent again, however often it reopens.
    run = mode.production("uncommitted", D, {"kill_parent": 2})
    run.skip(run.pause(resume=False))
    code, out, _ = run.go()
    assert code == KILLED and not out, (code, out)
    run.launched([0, 1], [D, D])
    first = run.drive()
    assert (first["cause"], first[D]) == ("ambiguous", [1, 0]), first
    assert run.observe(1) == first
    run.refused(PAUSE, contains=b"denied")
    run.launched([0, 1], [D, D])


def main(noko_debug, noko_speed, harness_debug, harness_speed, scratch):
    results = {}
    for name, noko, harness in check_modes.given((("debug", noko_debug, harness_debug), ("speed", noko_speed, harness_speed))):
        root = scratch / name
        root.mkdir(mode=0o700)
        mode = Mode(name, noko, harness, root)
        for cases in (boundary_cases, history_cases, refusal_cases, crash_cases):
            cases(mode)
            print(f"review-joint process: {name} {cases.__name__} ok", flush=True)
        results[name] = mode.seen
    if len(results) > 1:
        assert results["debug"].keys() == results["speed"].keys()
        for key, value in results["debug"].items():
            assert value == results["speed"][key], (key, value, results["speed"][key])
    print(f"review-joint process: {check_modes.describe(results)} agree on {len(results['debug'])} observations")


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("Assertions are required")
    assert len(sys.argv) == 6, __doc__
    paths = [Path(p).resolve(strict=True) if p else "" for p in sys.argv[1:6]]
    with tempfile.TemporaryDirectory(dir=paths[4], prefix="review-joint.") as td:
        os.chmod(td, 0o700)
        main(*paths[:4], Path(td))
