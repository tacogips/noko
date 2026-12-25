"""Process acceptance for durable `review-run --store`.

    python -B odin/planhost/tests/review_persist.py NOKO_DEBUG NOKO_SPEED HARNESS_DEBUG HARNESS_SPEED

NOKO_* are production binaries built with -o:none and -o:speed. HARNESS_* are
the private process harness from odin/planhost/tests/persist built in the same
two modes. The harness is the same CLI route with synthetic local hooks and a
tree, a verifier file and a trace file given by its environment. Every case
runs real child processes, kills real processes at clean boundaries and reopens
them in new processes. Exit codes and bytes are compared and the independent
effect log written by the child is the source for roles, tickets and revisions.
Both modes must agree byte for byte. No provider, network or user file is used.
"""
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parent))
from review_persist_cli import KEYS, cli_cases, legacy_refused  # noqa: E402
from review_persist_fixture import Case, gone  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[3] / "scripts"))
import check_modes  # noqa: E402

FINDING = "approved|src/a.txt|2|rejection-text-says-approved"
# A defect is one token of printable bytes without spaces, as canonical_set requires.
EXPECTED_TRACE = ["tree", "proof", "tree", "tree", "tree", "findings", "tree", "tree", "tree", "tree",
                  "proof", "tree", "tree", "tree", "tree", "tree"]
# One based tree call ordinals of clean boundaries in the accepting history.
# Each is the guard call that follows a committed receipt. The harness kills
# the process at the start of that call, before the next dispatch.
BARRIERS = {"before-review": 3, "after-rejection": 5, "after-repair": 7, "after-verify": 10, "before-accept": 12}
ROUTE = [0, 1, 2, 0, 1, 3]
KILLED = -int(signal.SIGKILL)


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

    def env(self, case, trace=None, kill=None):
        env = {"PATH": "/usr/bin:/bin", "HOME": str(case.home),
               "NOKO_TEST_TREE": str(case.tree), "NOKO_TEST_VERIFIER": str(case.verifier)}
        if trace:
            env["NOKO_TEST_TRACE"] = str(trace)
        if kill:
            env["NOKO_TEST_KILL_TREE"] = str(kill)
        return env

    def go(self, case, run_id, *, resume=False, trace=None, kill=None, **kw):
        argv = [str(a) for a in case.argv(self.harness, run_id, resume=resume, **kw)]
        p = subprocess.run(argv, env=self.env(case, trace, kill), capture_output=True, timeout=90)
        return p.returncode, p.stdout, p.stderr

    def record(self, name, code, out, roles):
        self.seen[name] = (code, out, tuple(roles))


def parse(out):
    report = json.loads(out)
    assert set(report) == KEYS, report
    return report


def trace_of(path):
    return path.read_text().split() if path.exists() else []


def history(case, expect_route):
    """Roles, tickets, revisions and step identities from the child log alone."""
    effects = case.effect_lines()
    assert [e[0] for e in effects] == expect_route, effects
    assert [e[1] for e in effects] == list(range(1, len(effects) + 1)), effects
    assert len({e[5] for e in effects}) == 1, effects
    steps = {}
    for role, _, step, _, _, _ in effects:
        assert steps.setdefault(role, step) == step, effects
    assert len(set(steps.values())) == len(steps), effects
    return [e[3] for e in effects]


def accepted(mode, case, run_id, code, out, *, claim=1):
    report = parse(out)
    assert code == 0 and report["accepted"] and report["cause"] == "succeeded", (code, out)
    assert report["pending"] is None and report["stop"] == "none" and report["runId"] == run_id, report
    assert report["used"] == len(ROUTE) and report["content"] == 1 and report["claim"] == claim, report
    assert history(case, ROUTE) == [0, 0, 0, 1, 1, 1]
    assert case.roles().count(3) == 1
    gone([e[4] for e in case.effect_lines()])
    return report


def accept_cases(mode):
    case = mode.case("accept", {"reviews": [FINDING]})
    run_id, trace = mode.run_id(), mode.root / f"{mode.name}-accept.trace"
    code, out, err = mode.go(case, run_id, trace=trace, steps=6)
    assert not err, err
    base = accepted(mode, case, run_id, code, out)
    assert trace_of(trace) == EXPECTED_TRACE, trace_of(trace)
    mode.record("accept", code, out, case.roles())
    before = case.effect_lines()
    # Terminal reopen is observational. It commits no claim and launches nothing.
    again = mode.go(case, run_id, resume=True)
    assert again[:2] == (code, out) and case.effect_lines() == before, again
    # An ordinary resume or status refuses the review run before any effect.
    legacy_refused(mode.noko, case, run_id, before)
    # A duplicate create and a resume of a missing run change nothing.
    dup = mode.go(case, run_id)
    assert dup[0] == 1 and case.effect_lines() == before, dup
    missing = mode.go(case, mode.run_id(), resume=True)
    assert missing[0] == 1 and not missing[1] and case.effect_lines() == before, missing
    # One step short of the exact budget stops with the accept still pending.
    short = mode.case("short", {"reviews": [FINDING]})
    short_id = mode.run_id()
    code, out, _ = mode.go(short, short_id, steps=5)
    report = parse(out)
    assert code == 1 and not report["accepted"] and report["cause"] == "step_limit", (code, out)
    assert report["used"] == 5 and report["pending"] == "accept", report
    history(short, ROUTE[:5])
    mode.record("short", code, out, short.roles())
    return base


def negative_cases(mode):
    forged = [
        ("forged-proof", {"reviews": [FINDING]}, [0], "fail"),
        ("missing-proof", {"reviews": [FINDING]}, [0], None),
    ]
    for name, script, route, verifier in forged:
        case = mode.case(name, script)
        if verifier is None:
            case.verifier.unlink()
        else:
            case.verifier.write_text(verifier + "\n")
        code, out, _ = mode.go(case, mode.run_id())
        report = parse(out)
        assert code == 1 and not report["accepted"] and not report["verified"] and not report["approved"], (name, out)
        history(case, route)
        mode.record(name, code, out, case.roles())
        gone([e[4] for e in case.effect_lines()])
    child = [
        ("failed-exit", {"fail_role": 1}, [0, 1]),
        ("extra-byte", {"extra_role": 1}, [0, 1]),
        ("wrong-ticket", {"ticket_role": 1}, [0, 1]),
        ("revoked-grant", {"chmod_role": 1}, [0, 1]),
        ("edit-read-only", {"edit_role": 1}, [0, 1]),
        ("edit-after-approval", {"reviews": [FINDING], "edit_role": 3}, ROUTE),
    ]
    for name, script, route in child:
        case = mode.case(name, script)
        code, out, _ = mode.go(case, mode.run_id())
        os.chmod(case.work, 0o700)
        report = parse(out)
        assert code == 1 and not report["accepted"] and report["pending"] is None, (name, out)
        history(case, route)
        mode.record(name, code, out, case.roles())
        gone([e[4] for e in case.effect_lines()])
    case = mode.case("timeout", {"sleep_role": 1})
    code, out, _ = mode.go(case, mode.run_id(), deadline=2500)
    report = parse(out)
    assert code == 1 and report["cause"] == "timeout" and not report["accepted"], out
    history(case, [0, 1])
    gone([e[4] for e in case.effect_lines()])
    mode.record("timeout", code, out, case.roles())
    case = mode.case("cancel", {"sleep_role": 1})
    argv = [str(a) for a in case.argv(mode.harness, mode.run_id())]
    with subprocess.Popen(argv, env=mode.env(case), stdout=subprocess.PIPE, stderr=subprocess.PIPE) as proc:
        try:
            end = time.monotonic() + 20
            while len(case.effect_lines()) != 2 and proc.poll() is None:
                assert time.monotonic() < end, "review did not start"
                time.sleep(0.01)
            proc.send_signal(signal.SIGINT)
            out, err = proc.communicate(timeout=30)
        finally:
            if proc.poll() is None:
                proc.kill()
                proc.wait()
    report = parse(out)
    assert proc.returncode == 1 and report["cause"] == "cancelled" and not report["accepted"], (out, err)
    history(case, [0, 1])
    gone([e[4] for e in case.effect_lines()])
    mode.record("cancel", proc.returncode, out, case.roles())


def convergence_cases(mode):
    a = "r1|src/a.txt|2|first\nr2|src/b.txt|3|second"
    b = "r2|src/b.txt|3|second\nr1|src/a.txt|2|first"
    cases = [
        # Reordered identical sets are equal. The second rejection stops the run.
        ("repeat", [a, b], "repeat", 2, ROUTE[:3] + [0, 1]),
        # Four distinct sets stop at the blocking visit cap.
        ("cap", [f"r{i}|src/{i}.txt|2|d{i}" for i in range(1, 6)], "cap", 4, ([0, 1, 2] * 3) + [0, 1]),
        # Cap and repeat on the same visit. The cap wins.
        ("both", ["r1|src/1.txt|2|d", "r2|src/2.txt|2|d", "r3|src/3.txt|2|d", "r3|src/3.txt|2|d", "r3|src/3.txt|2|d"],
         "cap", 4, ([0, 1, 2] * 3) + [0, 1]),
    ]
    for name, reviews, stop, visits, route in cases:
        case = mode.case(name, {"reviews": reviews})
        code, out, _ = mode.go(case, mode.run_id())
        report = parse(out)
        assert code == 1 and not report["accepted"] and report["stop"] == stop and report["visits"] == visits, (name, out)
        history(case, route)
        mode.record(name, code, out, case.roles())
    # An equal streak survives a crash and the fresh claim.
    case = mode.case("repeat-restart", {"reviews": [a, b]})
    run_id, trace = mode.run_id(), mode.root / f"{mode.name}-repeat.trace"
    code, _, _ = mode.go(case, run_id, kill=BARRIERS["after-rejection"])
    assert code == KILLED, code
    assert case.roles() == [0, 1]
    code, out, _ = mode.go(case, run_id, resume=True, trace=trace)
    report = parse(out)
    assert code == 1 and report["stop"] == "repeat" and report["visits"] == 2 and report["streak"] == 2, out
    assert report["claim"] == 2, report
    history(case, ROUTE[:3] + [0, 1])
    mode.record("repeat-restart", code, out, case.roles())


def crash_cases(mode, base):
    for name, ordinal in BARRIERS.items():
        case = mode.case("crash-" + name, {"reviews": [FINDING]})
        run_id = mode.run_id()
        code, out, _ = mode.go(case, run_id, kill=ordinal)
        assert code == KILLED and not out, (name, code, out)
        partial = case.roles()
        assert partial == ROUTE[:len(partial)] and 0 < len(partial) < len(ROUTE), (name, partial)
        gone([e[4] for e in case.effect_lines()])
        legacy_refused(mode.noko, case, run_id, case.effect_lines())
        code, out, _ = mode.go(case, run_id, resume=True)
        report = accepted(mode, case, run_id, code, out, claim=2)
        # The run id is per case and recovery appends reopen records, so the revision may only grow.
        volatile = ("claim", "runId", "revision")
        assert {k: v for k, v in report.items() if k not in volatile} == {k: v for k, v in base.items() if k not in volatile}, report
        assert report["revision"] >= base["revision"], (report, base)
        mode.record("crash-" + name, code, out, case.roles())
    # Three processes. Generation grows by one on each non terminal reopen.
    case = mode.case("crash-twice", {"reviews": [FINDING]})
    run_id = mode.run_id()
    first, second = BARRIERS["after-rejection"], BARRIERS["after-verify"]
    code, _, _ = mode.go(case, run_id, kill=first)
    assert code == KILLED
    code, _, _ = mode.go(case, run_id, resume=True, kill=second - first + 1)
    assert code == KILLED, code
    code, out, _ = mode.go(case, run_id, resume=True)
    accepted(mode, case, run_id, code, out, claim=3)
    mode.record("crash-twice", code, out, case.roles())
    # Rejected resumes leave a clean boundary alone. Then a good resume finishes.
    case = mode.case("resume-guards", {"reviews": [FINDING]})
    run_id = mode.run_id()
    code, _, _ = mode.go(case, run_id, kill=BARRIERS["after-rejection"])
    assert code == KILLED
    before = case.effect_lines()
    other = case.dir / "other-contract"
    other.write_text("noko-review-contract-1\ncmd 1:62\n")
    code, out, err = mode.go(case, run_id, resume=True, contract=other)
    assert code == 1 and not out and case.effect_lines() == before, (code, out, err)
    case.plan_file.write_text(json.dumps({**json.loads(case.plan_file.read_text()), "maxIssues": 59}))
    code, out, err = mode.go(case, run_id, resume=True)
    assert code == 1 and case.effect_lines() == before, (code, out, err)
    case.plan_file.write_text(json.dumps({**json.loads(case.plan_file.read_text()), "maxIssues": 60}))
    code, out, _ = mode.go(case, run_id, resume=True)
    accepted(mode, case, run_id, code, out, claim=2)
    # A reordered command list is a different contract.
    case = mode.case("reorder", {"reviews": [FINDING]})
    pair, swapped = case.dir / "pair", case.dir / "swapped"
    pair.write_text("noko-review-contract-1\ncmd 1:61\ncmd 1:62\n")
    swapped.write_text("noko-review-contract-1\ncmd 1:62\ncmd 1:61\n")
    run_id = mode.run_id()
    code, _, _ = mode.go(case, run_id, kill=BARRIERS["after-rejection"], contract=pair)
    assert code == KILLED
    before = case.effect_lines()
    code, out, err = mode.go(case, run_id, resume=True, contract=swapped)
    assert code == 1 and not out and case.effect_lines() == before, (code, out, err)
    code, out, _ = mode.go(case, run_id, resume=True, contract=pair)
    accepted(mode, case, run_id, code, out, claim=2)
    # Two owners race for one reopen. No role runs twice.
    case = mode.case("race", {"reviews": [FINDING]})
    run_id = mode.run_id()
    code, _, _ = mode.go(case, run_id, kill=BARRIERS["after-rejection"])
    assert code == KILLED
    argv = [str(a) for a in case.argv(mode.harness, run_id, resume=True)]
    procs = [subprocess.Popen(argv, env=mode.env(case), stdout=subprocess.PIPE, stderr=subprocess.PIPE) for _ in range(2)]
    results = []
    for proc in procs:
        out, err = proc.communicate(timeout=90)
        results.append((proc.returncode, out))
    assert any(code == 0 for code, _ in results), results
    for code, out in results:
        if code == 0:
            assert parse(out)["accepted"], out
    assert case.roles() == ROUTE, case.roles()
    history(case, ROUTE)
    gone([e[4] for e in case.effect_lines()])
    # A child effect without a committed receipt is uncertain. Nothing relaunches.
    case = mode.case("uncertain", {"reviews": [FINDING], "kill_parent": 2})
    run_id = mode.run_id()
    code, out, _ = mode.go(case, run_id)
    assert code == KILLED and not out and case.roles() == [0, 1]
    gone([e[4] for e in case.effect_lines()])
    before = case.effect_lines()
    case.script({"reviews": [FINDING]})
    for _ in range(2):
        code, out, err = mode.go(case, run_id, resume=True)
        assert code == 1 and case.effect_lines() == before, (code, out, err)
        if out:
            assert not parse(out)["accepted"], out
    legacy_refused(mode.noko, case, run_id, before)


def matrix(mode):
    base = accept_cases(mode)
    negative_cases(mode)
    convergence_cases(mode)
    crash_cases(mode, base)
    return mode.seen


def main(noko_debug, noko_speed, harness_debug, harness_speed, scratch):
    results = {}
    for name, noko, harness in check_modes.given((("debug", noko_debug, harness_debug), ("speed", noko_speed, harness_speed))):
        mode = Mode(name, noko, harness, scratch)
        results[name] = matrix(mode)
        print(f"review-persist process: {name} {len(results[name])} observations")
    if len(results) > 1:
        assert results["debug"].keys() == results["speed"].keys()
        for key, value in results["debug"].items():
            assert value == results["speed"][key], (key, value, results["speed"][key])
    cli_total = 0
    for name, binary in check_modes.given((("debug", noko_debug), ("speed", noko_speed))):
        private = scratch / f"cli-{name}"
        private.mkdir(mode=0o700)
        cli_total += cli_cases(binary, private)
    print(f"review-persist process: {check_modes.describe(results)} agree on {len(results['debug'])} observations, {cli_total} cli cases")


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("Assertions are required")
    paths = [Path(p).resolve(strict=True) if p else "" for p in sys.argv[1:5]]
    assert len(paths) == 4, __doc__
    Path(".raven").mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=Path(".raven").resolve(), prefix="review-persist.") as td:
        os.chmod(td, 0o700)
        main(*paths, Path(td))
