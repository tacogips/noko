"""Process acceptance for typed review targets on `review-run --store`.

    python -B odin/planhost/tests/review_targets.py NOKO_DEBUG NOKO_SPEED HARNESS_DEBUG HARNESS_SPEED

NOKO_* are production binaries with the trusted hooks. HARNESS_* are the private
persist harness, which is used only for kills at clean boundaries. The worker is
the synthetic typed controller. Its effect log is the independent source for
gates, roles, tickets and repair sets. Both modes must agree byte for byte.
"""
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile

sys.path.insert(0, str(Path(__file__).resolve().parent))
from review_persist import BARRIERS, ROUTE, Mode as HarnessMode  # noqa: E402
from review_persist_cli import KEYS  # noqa: E402
from review_persist_fixture import Case, gone  # noqa: E402
from review_persist_prod import Mode as ProdMode, Prod  # noqa: E402
from review_targets_fixture import rejection, use_typed_driver, with_target  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[3] / "scripts"))
import check_modes  # noqa: E402

D, I = "design", "implementation"
TYPED_KEYS = KEYS | {"target", "design", "implementation", "replan"}
KILLED = -int(signal.SIGKILL)
A = "r1 src/a.txt medium first"
B = "r2 src/b.txt high second"


class Typed(Prod):
    def __init__(self, root, name, script=None, target=D, **kw):
        super().__init__(root, name, script, **kw)
        self.target = target
        use_typed_driver(self)

    def argv(self, binary, run_id, **kw):
        return with_target(super().argv(binary, run_id, **kw), self.target)


class Barrier(Case):
    """The harness layout with the typed worker."""

    def __init__(self, root, name, script=None, target=D):
        super().__init__(root, name, script)
        self.target = target
        use_typed_driver(self)

    def argv(self, binary, run_id, **kw):
        return with_target(super().argv(binary, run_id, **kw), self.target)


def parse(out, keys=TYPED_KEYS):
    report = json.loads(out)
    assert set(report) == keys, report
    return report


def effects(case, roles, gates):
    """Roles, gates and tickets from the child log. A gate mismatch fails here."""
    log = case.effect_lines()
    assert [e[0] for e in log] == roles, log
    assert [e[6] for e in log] == gates, log
    assert [e[1] for e in log] == list(range(1, len(log) + 1)), log
    gone([e[4] for e in log])
    return log


def rules(log):
    """The rule names each repair received, in canonical order."""
    return [[f[0] for f in e[7]] for e in log if e[0] == 2]


def rounds(gates):
    """Roles and gates for a chain of rejections, one (from, to) pair each."""
    roles, seen = [], []
    for source, target in gates:
        roles += [0, 1, 2]
        seen += [source, source, target]
    return roles, seen


def create(mode, case, **kw):
    run_id = mode.run_id()
    code, out, err = mode.go(case, run_id, **kw)
    return run_id, code, out, err


def accept_cases(mode):
    """Both initial gates, both redirects and same gate repairs."""
    for first in (D, I):
        for to in (D, I):
            name = f"accept-{first}-{to}"
            case = Typed(mode.root, f"{mode.name}-{name}", {"reviews": [rejection(to, B, A)]}, first)
            run_id, code, out, err = create(mode, case, steps=6)
            report = parse(out)
            assert code == 0 and not err and report["accepted"] and report["cause"] == "succeeded", (out, err)
            assert report["target"] == to and report["used"] == 6 and report["replan"] is False, report
            assert report[to] == [1, 0] and report[D if to == I else I] == [0, 0], report
            log = effects(case, ROUTE, [first, first, to, to, to, to])
            assert rules(log) == [["r1", "r2"]], log
            assert len(case.runs()) == 2, case.runs()
            again = mode.go(case, run_id, resume=True)
            assert again[:2] == (code, out) and len(case.effect_lines()) == 6, again
            mode.record(name, code, out, case)
    short = Typed(mode.root, f"{mode.name}-short", {"reviews": [rejection(I, A)]})
    _, code, out, _ = create(mode, short, steps=5)
    report = parse(out)
    assert code == 1 and report["cause"] == "step_limit" and report["pending"] == "accept", out
    effects(short, ROUTE[:5], [D, D, I, I, I])
    mode.record("short", code, out, short)


def convergence_cases(mode):
    for first, other in ((D, I), (I, D)):
        # A+B in one gate, A+B in the other, then B+A+A in the first gate.
        name = f"repeat-{first}"
        reviews = [rejection(first, A, B), rejection(other, A, B), rejection(first, B, A, A)]
        case = Typed(mode.root, f"{mode.name}-{name}", {"reviews": reviews}, first)
        _, code, out, _ = create(mode, case)
        report = parse(out)
        assert code == 1 and report["stop"] == "repeat" and report["replan"] is True, out
        assert report["target"] == first and report[first] == [2, 2] and report[other] == [1, 1], report
        roles, gates = rounds([(first, first), (first, other), (other, first)])
        effects(case, roles[:-1], gates[:-1])
        mode.record(name, code, out, case)
    # One changed field restarts the streak.
    for name, changed in (("severity", "r1 src/a.txt critical first"), ("rule", "r9 src/a.txt medium first"),
                          ("location", "r1 src/z.txt medium first"), ("defect", "r1 src/a.txt medium other")):
        case = Typed(mode.root, f"{mode.name}-changed-{name}",
                     {"reviews": [rejection(D, A), rejection(D, changed)]})
        _, code, out, _ = create(mode, case)
        report = parse(out)
        assert code == 0 and report["accepted"] and report["design"] == [2, 0], (name, out)
        mode.record("changed-" + name, code, out, case)
    # A, B, C, C in one gate with another gate between them stops for the cap alone.
    c, e = "r3 src/c.txt low third", "r4 src/d.txt low fourth"
    reviews = [rejection(D, A), rejection(I, A), rejection(D, B), rejection(D, c), rejection(D, c), rejection(D, e)]
    case = Typed(mode.root, f"{mode.name}-cap", {"reviews": reviews})
    _, code, out, _ = create(mode, case)
    report = parse(out)
    assert code == 1 and report["stop"] == "cap" and report["design"] == [4, 2], out
    assert report["implementation"] == [1, 1], out
    roles, gates = rounds([(D, D), (D, I), (I, D), (D, D), (D, D)])
    effects(case, roles[:-1], gates[:-1])
    mode.record("cap", code, out, case)


def failure_cases(mode):
    echo = "noko-target-2 design\n"
    line = "finding design " + A + "\n"
    bad = {
        "no-header": line,
        "wrong-echo": "noko-target-2 implementation\n" + line,
        "duplicate-header": echo + echo + line,
        "mixed-targets": echo + line + "finding implementation " + B + "\n",
        "bad-last-line": echo + line + "finding design r2 src/b.txt urgent second\n",
        "legacy-line": echo + "finding " + A + "\n",
        "unknown-target": echo + "finding release " + A + "\n",
        "mixed-format": echo + "noko-findings-1 00\n" + line,
        "no-findings": echo + "rejected without evidence\n",
        "unsafe-location": echo + "finding design r1 ../a.txt medium first\n",
    }
    for name, raw in bad.items():
        case = Typed(mode.root, f"{mode.name}-bad-{name}", {"reviews": [{"raw": raw}]})
        _, code, out, _ = create(mode, case)
        report = parse(out)
        assert code == 1 and not report["accepted"] and not report["approved"], (name, out)
        assert report["design"] == [0, 0] and report["implementation"] == [0, 0], (name, out)
        effects(case, [0, 1], [D, D])
        mode.record("bad-" + name, code, out, case)
    case = Typed(mode.root, f"{mode.name}-approve-with-findings",
                 {"reviews": [{"raw": echo + line, "verdict": "pass"}]})
    _, code, out, _ = create(mode, case)
    assert code == 1 and not parse(out)["accepted"], out
    effects(case, [0, 1], [D, D])
    mode.record("approve-with-findings", code, out, case)
    case = Typed(mode.root, f"{mode.name}-bad-verify", {"verify_raw": "checked"})
    _, code, out, _ = create(mode, case)
    assert code == 1 and not parse(out)["verified"] and case.runs() == [], out
    effects(case, [0], [D])
    mode.record("bad-verify", code, out, case)
    # A failed command supports no approval and an edited tree drops proof rights.
    case = Typed(mode.root, f"{mode.name}-failed-proof", tail="exit 1")
    _, code, out, _ = create(mode, case)
    assert code == 1 and not parse(out)["verified"], out
    effects(case, [0], [D])
    mode.record("failed-proof", code, out, case)
    case = Typed(mode.root, f"{mode.name}-edited", {"edit_role": 1})
    _, code, out, _ = create(mode, case)
    assert code == 1 and not parse(out)["accepted"], out
    effects(case, [0, 1], [D, D])
    mode.record("edited", code, out, case)
    # The legacy route never accepts a typed record.
    case = Prod(mode.root, f"{mode.name}-legacy-typed", {"reviews": ["finding design " + A]})
    _, code, out, _ = create(mode, case)
    assert code == 1 and not parse(out, KEYS)["accepted"] and case.roles() == [0, 1], out
    mode.record("legacy-typed", code, out, case)


def usage_cases(mode):
    case = Typed(mode.root, f"{mode.name}-usage", target=None)
    base = [str(a) for a in case.argv(mode.noko, mode.run_id())]
    at = base.index("--verifier-contract") + 2
    pick = ["--review-target", D]
    variants = [
        base[:at] + ["--review-target", "both"] + base[at:],
        base[:at] + pick + pick + base[at:],
        base[:at] + ["--resume"] + pick + base[at:],
        base[:at - 2] + pick + base[at - 2:],
        base[:-1] + pick + base[-1:],
        base[:3] + pick + base[5:],
    ]
    for argv in variants:
        p = subprocess.run(argv, env=mode.env(case), capture_output=True, timeout=90)
        assert p.returncode == 2 and not p.stdout, (argv, p.returncode, p.stdout, p.stderr)
    assert case.roles() == [] and case.runs() == [] and list(case.store.iterdir()) == []


def uncertain_cases(mode):
    case = Typed(mode.root, f"{mode.name}-uncertain", {"reviews": [rejection(I, A)], "kill_parent": 2})
    run_id, code, out, _ = create(mode, case)
    assert code == KILLED and not out and case.roles() == [0, 1], (code, out)
    for _ in range(2):
        code, out, _ = mode.go(case, run_id, resume=True)
        assert code == 1 and case.roles() == [0, 1], (code, out)
        if out:
            assert not parse(out)["accepted"], out


def barrier_cases(mode):
    """Kill at clean boundaries and resume in fresh processes."""
    plan = {"reviews": [rejection(I, A, B)]}
    gates = [D, D, I, I, I, I]
    case = Barrier(mode.root, f"{mode.name}-whole", plan)
    run_id = mode.run_id()
    code, out, err = mode.go(case, run_id, steps=6)
    whole = parse(out)
    assert code == 0 and whole["accepted"], (out, err)
    effects(case, ROUTE, gates)
    volatile = ("claim", "runId", "revision")
    for name, ordinal in BARRIERS.items():
        case = Barrier(mode.root, f"{mode.name}-crash-{name}", plan)
        run_id = mode.run_id()
        code, out, _ = mode.go(case, run_id, kill=ordinal, steps=6)
        assert code == KILLED and not out, (name, code, out)
        code, out, _ = mode.go(case, run_id, resume=True)
        report = parse(out)
        assert code == 0 and report["claim"] == 2, (name, out)
        assert {k: v for k, v in report.items() if k not in volatile} == \
               {k: v for k, v in whole.items() if k not in volatile}, (name, report, whole)
        effects(case, ROUTE, gates)
        mode.record("crash-" + name, code, out, case.roles())
    # Histories survive a restart between the two gates.
    reviews = [rejection(D, A, B), rejection(I, A, B), rejection(D, B, A, A)]
    case = Barrier(mode.root, f"{mode.name}-restart-repeat", {"reviews": reviews})
    run_id = mode.run_id()
    code, _, _ = mode.go(case, run_id, kill=BARRIERS["after-rejection"])
    assert code == KILLED
    code, out, _ = mode.go(case, run_id, resume=True)
    report = parse(out)
    assert code == 1 and report["stop"] == "repeat" and report["design"] == [2, 2], out
    assert report["implementation"] == [1, 1] and report["claim"] == 2, out
    mode.record("restart-repeat", code, out, case.roles())


def binding_cases(mode):
    """A resume with another selection is refused before claim or launch."""
    case = Barrier(mode.root, f"{mode.name}-binding", {"reviews": [rejection(I, A)]})
    run_id = mode.run_id()
    code, _, _ = mode.go(case, run_id, kill=BARRIERS["after-rejection"])
    assert code == KILLED
    before = case.effect_lines()
    for target in (I, None):
        case.target = target
        code, out, _ = mode.go(case, run_id, resume=True)
        assert code == 1 and not out and case.effect_lines() == before, (target, code, out)
    case.target = D
    code, out, _ = mode.go(case, run_id, resume=True)
    assert code == 0 and parse(out)["claim"] == 2, out
    legacy = Case(mode.root, f"{mode.name}-legacy-binding", {"reviews": ["r1|src/a.txt|2|d"]})
    run_id = mode.run_id()
    code, _, _ = mode.go(legacy, run_id, kill=BARRIERS["after-rejection"])
    assert code == KILLED
    before = legacy.effect_lines()
    argv = with_target([str(a) for a in legacy.argv(mode.harness, run_id, resume=True)], D)
    p = subprocess.run(argv, env=mode.env(legacy), capture_output=True, timeout=90)
    assert p.returncode == 1 and not p.stdout and legacy.effect_lines() == before, (p.returncode, p.stdout)
    code, out, _ = mode.go(legacy, run_id, resume=True)
    assert code == 0 and parse(out, KEYS)["accepted"], out
    # A damaged stored set fails closed without another launch.
    case = Barrier(mode.root, f"{mode.name}-corrupt", {"reviews": [rejection(I, A)]})
    run_id = mode.run_id()
    code, _, _ = mode.go(case, run_id, kill=BARRIERS["after-rejection"])
    assert code == KILLED
    sets = []
    for path in case.store.rglob("*"):
        if path.is_file():
            data = path.read_bytes()
            if data[:5] == b"\x02\x01\x00\x00\x00":
                sets.append((path, data))
    assert len(sets) == 1, sets
    path, data = sets[0]
    permissions = path.stat().st_mode & 0o777
    path.chmod(0o600)
    path.write_bytes(data[:-1] + bytes([data[-1] ^ 1]))
    path.chmod(permissions)
    before = case.effect_lines()
    code, out, _ = mode.go(case, run_id, resume=True)
    assert code == 1 and case.effect_lines() == before, (code, out)


def main(noko_debug, noko_speed, harness_debug, harness_speed, scratch):
    results = {}
    for name, noko, harness in check_modes.given((("debug", noko_debug, harness_debug), ("speed", noko_speed, harness_speed))):
        root = scratch / name
        root.mkdir(mode=0o700)
        prod = ProdMode(name, noko, root)
        accept_cases(prod)
        convergence_cases(prod)
        failure_cases(prod)
        usage_cases(prod)
        uncertain_cases(prod)
        cut = HarnessMode(name, noko, harness, root)
        barrier_cases(cut)
        binding_cases(cut)
        results[name] = {**prod.seen, **cut.seen}
        print(f"review-targets process: {name} {len(results[name])} observations", flush=True)
    if len(results) > 1:
        assert results["debug"].keys() == results["speed"].keys()
        for key, value in results["debug"].items():
            assert value == results["speed"][key], (key, value, results["speed"][key])
    print(f"review-targets process: {check_modes.describe(results)} agree on {len(results['debug'])} observations")


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("Assertions are required")
    assert len(sys.argv) == 5, __doc__
    paths = [Path(p).resolve(strict=True) if p else "" for p in sys.argv[1:5]]
    Path(".raven").mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=Path(".raven").resolve(), prefix="review-targets.") as td:
        os.chmod(td, 0o700)
        main(*paths, Path(td))
