"""End to end acceptance of durable `review-run --store` on the shipped binary.

    python -B odin/planhost/tests/review_persist_prod.py NOKO_DEBUG NOKO_SPEED

Both binaries are production builds with the trusted hooks. The scoped tree is
the granted work directory. The verifier is a private script that the contract
names by absolute path, and the worker is the synthetic NRW1 controller of the
shared fixture. Neither a flag nor an environment variable can select other
evidence, and every run sets decoy NOKO_TEST_* variables to prove it. The
independent effect log written by the worker and the verifier log written by
the script are the source for roles, tickets, revisions and verifier runs. Both
modes must agree byte for byte. No provider, network or user file is used.

Clean boundary kills stay with the private harness in review_persist.py. The
shipped binary has no kill hook, so its recovery cases are the uncertain
dispatch cuts, which a worker or the verifier causes by killing the process,
and the terminal reopen.
"""
import hashlib
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
from review_persist_cli import KEYS, legacy_refused  # noqa: E402
from review_persist_fixture import Case, gone  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[3] / "scripts"))
import check_modes  # noqa: E402

FINDING = "finding approved src/a.txt high rejection-text-says-approved"
ROUTE = [0, 1, 2, 0, 1, 3]
KILLED = -int(signal.SIGKILL)
FIXED = b"fixed\n"


class Prod(Case):
    """A case whose scoped tree is the work directory and whose verifier is a script."""

    def __init__(self, root, name, script=None, limit=60, *, tail="exit 0", pin=True, command=None):
        super().__init__(root, name, script, limit)
        (self.work / "work.txt").write_text("revision 0\n")
        (self.work / "fixed.txt").write_bytes(FIXED)
        (self.home / "tree").write_text(str(self.work))
        self.check, self.log = self.home / "check.sh", self.home / "check.log"
        self.log.write_text("")
        self.write_check(tail)
        self.write_contract(command or [str(self.check)], pin)

    def write_check(self, tail):
        self.check.write_text('#!/bin/sh\ntest -f work.txt || exit 3\necho "run $$" >> "$HOME/check.log"\n' + tail + "\n")
        self.check.chmod(0o700)

    def write_contract(self, argv, pin=True, path=None):
        tokens = " ".join(f"{len(a.encode())}:{a.encode().hex()}" for a in argv)
        lines = ["noko-review-contract-1", "cmd " + tokens]
        if pin:
            lines.append("pin fixed.txt " + hashlib.sha256(FIXED).hexdigest())
        (path or self.contract).write_text("\n".join(lines) + "\n")

    def runs(self):
        return [line.split()[1] for line in self.log.read_text().splitlines()]


class Mode:
    def __init__(self, name, noko, root):
        self.name, self.noko, self.root = name, noko, root
        self.next_run = 700
        self.seen = {}

    def case(self, name, script=None, **kw):
        return Prod(self.root, f"{self.name}-{name}", script, **kw)

    def run_id(self):
        self.next_run += 1
        return self.next_run

    def env(self, case):
        # Decoys that only the private harness reads. They must change nothing.
        return {"PATH": "/usr/bin:/bin", "HOME": str(case.home), "NOKO_TEST_TREE": str(case.dir / "absent"),
                "NOKO_TEST_VERIFIER": str(case.verifier), "NOKO_TEST_KILL_TREE": "1"}

    def go(self, case, run_id, *, resume=False, **kw):
        argv = [str(a) for a in case.argv(self.noko, run_id, resume=resume, **kw)]
        p = subprocess.run(argv, env=self.env(case), capture_output=True, timeout=90)
        return p.returncode, p.stdout, p.stderr

    def record(self, name, code, out, case):
        self.seen[name] = (code, out, tuple(case.roles()), len(case.runs()))


def parse(out):
    report = json.loads(out)
    assert set(report) == KEYS, report
    return report


def history(case, expect_route):
    effects = case.effect_lines()
    assert [e[0] for e in effects] == expect_route, effects
    assert [e[1] for e in effects] == list(range(1, len(effects) + 1)), effects
    assert len({e[5] for e in effects}) == 1, effects
    gone([e[4] for e in effects])


def accept_cases(mode):
    case = mode.case("accept", {"reviews": [FINDING]})
    run_id = mode.run_id()
    code, out, err = mode.go(case, run_id, steps=6)
    report = parse(out)
    assert code == 0 and not err and report["accepted"] and report["cause"] == "succeeded", (code, out, err)
    assert report["pending"] is None and report["stop"] == "none" and report["runId"] == run_id, report
    assert report["used"] == 6 and report["content"] == 1 and report["claim"] == 1, report
    history(case, ROUTE)
    # The contract ran once for each of the two verifications, in the work directory.
    assert len(case.runs()) == 2, case.runs()
    gone([int(pid) for pid in case.runs()])
    mode.record("accept", code, out, case)
    # A terminal reopen is observational. It launches and verifies nothing.
    before, ran = case.effect_lines(), case.runs()
    again = mode.go(case, run_id, resume=True)
    assert again[:2] == (code, out) and case.effect_lines() == before and case.runs() == ran, again
    legacy_refused(mode.noko, case, run_id, before)
    dup = mode.go(case, run_id)
    assert dup[0] == 1 and case.effect_lines() == before and case.runs() == ran, dup
    # One step short of the exact budget leaves the accept pending.
    short = mode.case("short", {"reviews": [FINDING]})
    code, out, _ = mode.go(short, mode.run_id(), steps=5)
    report = parse(out)
    assert code == 1 and report["cause"] == "step_limit" and report["pending"] == "accept", (code, out)
    history(short, ROUTE[:5])
    mode.record("short", code, out, short)


def failure_cases(mode):
    # A failed verification is an honest failure even though the decoy file says pass.
    failed = mode.case("failed-proof", {"reviews": [FINDING]}, tail="exit 1")
    code, out, _ = mode.go(failed, mode.run_id())
    report = parse(out)
    assert code == 1 and not report["accepted"] and not report["verified"] and not report["approved"], out
    assert report["cause"] != "succeeded" and report["pending"] is None, report
    history(failed, [0])
    assert len(failed.runs()) == 1
    gone([int(pid) for pid in failed.runs()])
    mode.record("failed-proof", code, out, failed)
    # A verifier that is missing or named relatively cannot attest anything.
    for name, argv in (("missing-verifier", ["/nonexistent/check"]), ("relative-verifier", ["check.sh"])):
        case = mode.case(name, {"reviews": [FINDING]}, command=argv)
        code, out, _ = mode.go(case, mode.run_id())
        report = parse(out)
        assert code == 1 and not report["accepted"] and not report["verified"], (name, out)
        history(case, [0])
        assert case.runs() == []
        mode.record(name, code, out, case)
    # Reviewer text can never supply proof. A green verification with a rejection repairs.
    # A passing review with a failing second verification never accepts.
    case = mode.case("second-verify-fails", {"reviews": [FINDING]},
                     tail='n=$(wc -l < "$HOME/check.log" | tr -d " ")\ntest "$n" -lt 2')
    code, out, _ = mode.go(case, mode.run_id())
    report = parse(out)
    assert code == 1 and not report["accepted"] and not report["approved"], out
    history(case, [0, 1, 2, 0])
    mode.record("second-verify-fails", code, out, case)
    # A bad pin refuses admission before the store, the plan roles or any child.
    case = mode.case("pin-mismatch")
    (case.work / "fixed.txt").write_bytes(b"changed\n")
    code, out, err = mode.go(case, mode.run_id())
    assert code == 1 and not out and b"pin-mismatch" in err, (code, out, err)
    assert not list(case.store.iterdir()) and case.effect_lines() == [] and case.runs() == []
    mode.record("pin-mismatch", code, out, case)
    # A store inside the scoped tree is refused before it is created.
    case = mode.case("overlap")
    inside = case.work / "store"
    argv = [str(a) for a in case.argv(mode.noko, mode.run_id())]
    argv[argv.index("--store") + 1] = str(inside)
    p = subprocess.run(argv, env=mode.env(case), capture_output=True, timeout=60)
    assert p.returncode == 1 and not p.stdout and b"scope-overlap" in p.stderr, p
    assert not inside.exists() and case.effect_lines() == []
    # A link in the scope is unsupported.
    case = mode.case("linked")
    (case.work / "l").symlink_to("work.txt")
    code, out, err = mode.go(case, mode.run_id())
    assert code == 1 and not out and b"tree-unreadable" in err, (code, out, err)
    assert case.effect_lines() == [] and not list(case.store.iterdir())
    # Invalid and stale evidence. A reply with an unparsable finding is a failure, not a rejection.
    for name, script, route in (
        ("bad-finding", {"reviews": ["finding r src/a.txt severe defect"]}, [0, 1]),
        ("no-finding", {"reviews": ["rejected without findings"]}, [0, 1]),
        ("edit-read-only", {"edit_role": 1}, [0, 1]),
        ("edit-after-approval", {"reviews": [FINDING], "edit_role": 3}, ROUTE),
    ):
        case = mode.case(name, script)
        code, out, _ = mode.go(case, mode.run_id())
        report = parse(out)
        assert code == 1 and not report["accepted"] and report["pending"] is None, (name, out)
        history(case, route)
        mode.record(name, code, out, case)


def convergence_cases(mode):
    a = "finding r1 src/a.txt high first\nfinding r2 src/b.txt medium second\nprose"
    b = "finding r2 src/b.txt medium second\nfinding r1 src/a.txt high first\nfinding r1 src/a.txt high first"
    case = mode.case("repeat", {"reviews": [a, b]})
    code, out, _ = mode.go(case, mode.run_id())
    report = parse(out)
    assert code == 1 and report["stop"] == "repeat" and report["visits"] == 2 and report["streak"] == 2, out
    history(case, ROUTE[:3] + [0, 1])
    mode.record("repeat", code, out, case)
    changed = mode.case("changed", {"reviews": [a, "finding r3 src/c.txt low third"] + [FINDING] * 2})
    code, out, _ = mode.go(changed, mode.run_id())
    report = parse(out)
    # A changed set restarts the streak. The fourth blocking visit hits the cap.
    assert code == 1 and report["stop"] == "cap" and report["visits"] == 4, out
    history(changed, ([0, 1, 2] * 3) + [0, 1])
    mode.record("changed", code, out, changed)


def recovery_cases(mode):
    # The worker kills the process after logging its effect and before any reply.
    case = mode.case("uncertain-worker", {"reviews": [FINDING], "kill_parent": 2})
    run_id = mode.run_id()
    code, out, _ = mode.go(case, run_id)
    assert code == KILLED and not out and case.roles() == [0, 1], (code, out)
    gone([e[4] for e in case.effect_lines()])
    before, ran = case.effect_lines(), case.runs()
    case.script({"reviews": [FINDING]})
    for _ in range(2):
        code, out, err = mode.go(case, run_id, resume=True)
        assert code == 1 and case.effect_lines() == before and case.runs() == ran, (code, out, err)
        if out:
            assert not parse(out)["accepted"], out
    legacy_refused(mode.noko, case, run_id, before)
    mode.record("uncertain-worker", code, out, case)
    # The verifier kills the process once after the worker replied and before the commit.
    marker = "kill-once"
    tail = f'if [ -f "$HOME/{marker}" ]; then rm "$HOME/{marker}"; kill -9 $PPID; fi\nexit 0'
    case = mode.case("uncertain-verifier", {"reviews": [FINDING]}, tail=tail)
    (case.home / marker).write_text("")
    run_id = mode.run_id()
    code, out, _ = mode.go(case, run_id)
    assert code == KILLED and not out and case.roles() == [0], (code, out)
    gone([e[4] for e in case.effect_lines()] + [int(pid) for pid in case.runs()])
    before, ran = case.effect_lines(), case.runs()
    for _ in range(2):
        code, out, err = mode.go(case, run_id, resume=True)
        assert code == 1 and case.effect_lines() == before and case.runs() == ran, (code, out, err)
        if out:
            assert not parse(out)["accepted"], out
    mode.record("uncertain-verifier", code, out, case)
    # An interrupt while the verifier runs stops it and its group, and approves nothing.
    case = mode.case("cancel-verifier", {"reviews": [FINDING]}, tail="sleep 60")
    argv = [str(a) for a in case.argv(mode.noko, mode.run_id())]
    with subprocess.Popen(argv, env=mode.env(case), stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
        try:
            end = time.monotonic() + 30
            while not case.runs() and proc.poll() is None:
                assert time.monotonic() < end, "verifier did not start"
                time.sleep(0.01)
            proc.send_signal(signal.SIGINT)
            out, err = proc.communicate(timeout=60)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
    report = parse(out)
    assert proc.returncode == 1 and not report["accepted"] and not report["verified"], (out, err)
    history(case, [0])
    gone([int(pid) for pid in case.runs()])
    mode.record("cancel-verifier", proc.returncode, out, case)


def matrix(mode):
    accept_cases(mode)
    failure_cases(mode)
    convergence_cases(mode)
    recovery_cases(mode)
    return mode.seen


def main(noko_debug, noko_speed, scratch):
    results = {}
    for name, noko in check_modes.given((("debug", noko_debug), ("speed", noko_speed))):
        results[name] = matrix(Mode(name, noko, scratch))
        print(f"review-persist prod: {name} {len(results[name])} observations")
    if len(results) > 1:
        assert results["debug"].keys() == results["speed"].keys()
        for key, value in results["debug"].items():
            assert value == results["speed"][key], (key, value, results["speed"][key])
    print(f"review-persist prod: {check_modes.describe(results)} agree on {len(results['debug'])} observations")


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("Assertions are required")
    paths = [Path(p).resolve(strict=True) if p else "" for p in sys.argv[1:3]]
    assert len(paths) == 2, __doc__
    Path(".raven").mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=Path(".raven").resolve(), prefix="review-persist-prod.") as td:
        os.chmod(td, 0o700)
        main(*paths, Path(td))
