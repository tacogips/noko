"""Ordered command records of the window gates.

See docs/migration/noko-window-verification-reuse.md. A record is data only.
"{work}" names the private Raven run directory and "{root}" the checkout root.
"""
from dataclasses import dataclass, replace
import sys
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

MODES = ("none", "speed")


def selected(modes):
    return check_modes.select(MODES) if modes is None else modes


def builds(modes, **kw):
    return [build("debug" if m == "none" else "speed", **kw) for m in modes]
# The only records that a second gate may take from an earlier success.
SHARED = frozenset({
    "build:debug", "build:speed",
    "test:flowplan/local:none", "test:flowplan/local:speed",
})
FOCUSED = tuple("flowcore." + name for name in (
    "window_room_counts_source_workers_and_join",
    "window_refills_before_the_slowest_sibling_settles",
    "window_empty_has_zero_workers_and_one_join",
    "window_open_fails_on_shortage_without_state",
    "window_rejects_duplicate_start_and_stale_receipts",
    "window_failure_drains_and_never_joins",
    "window_cancel_racing_last_success_is_not_a_join",
    "window_refused_start_has_no_phantom_join",
    "window_budget_bounds_every_debit",
    "window_join_bytes_stop_at_the_exact_ceiling",
    "window_schedules_agree_for_254_items_in_any_completion_order",
))
REPORT = "-define:ODIN_TEST_JSON_REPORT="
ATTRIBUTES = "-custom-attribute:raven_checked,raven_wrap"
DEPS = ".agents/skills/odin-package-design/scripts/deps.py"


class PlanError(Exception):
    pass


@dataclass(frozen=True)
class Step:
    phase: str
    argv: tuple
    kind: str = "run"  # run, require, proof, unit, focused, host or reuse
    cwd: str = "root"  # root, or fixture:NAME for a fresh private directory
    output: str = ""  # path below the run directory that this record owns
    needs: tuple = ()  # build outputs that must exist from this run
    share: str = ""


def script(phase, *args, **fields):
    return Step(phase, ("python", "-B", *args), **fields)


def test(package, mode, *, label="", focused=False, fixture=False, **fields):
    base = label or package.rsplit("/", 1)[-1]
    target = f"{{root}}/odin/{package}" if fixture else f"odin/{package}"
    argv = ["odin", "test", target, "-vet", f"-o:{mode}"]
    if package == "flowrun":
        argv.append(ATTRIBUTES)
    argv += ["-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1"]
    if focused:
        argv.append("-define:ODIN_TEST_NAMES=" + ",".join(FOCUSED))
    output = f"{base}-{mode}"
    if focused or package == "runhost":
        argv.append(f"{REPORT}{{work}}/{output}.json")
    argv.append(f"-out:{{work}}/{output}")
    what = "focused" if focused else "full"
    return Step(f"unit tests {what} {package} {mode}", tuple(argv), output=output,
                kind="focused" if focused else "host" if package == "runhost" else "run",
                cwd=f"fixture:{base}" if fixture else "root", **fields)


def build(mode, *, driver=False):
    variant = ("driver-" if driver else "") + mode
    argv = ["odin", "build", "odin/cmd/noko", "-vet", "-vet-packages:main,tui",
            "-debug" if mode == "debug" else "-o:speed"]
    if driver:
        argv.append("-define:RUNHOST_DRIVER=true")
    output = f"{variant}/noko"
    argv.append(f"-out:{{work}}/{output}")
    return Step(f"compile noko {variant}", tuple(argv), output=output,
                share="" if driver else f"build:{mode}")


def process_suite(path, modes, prefix=""):
    """The suite takes fixed positions: an absent optimized build is an empty argument."""
    ran = ["debug" if m == "none" else "speed" for m in modes]
    needs = tuple(f"{prefix}{kind}/noko" for kind in ran)
    arguments = [f"{{work}}/{n}" for n in needs] + [""] * (2 - len(needs))
    return script(f"cli process suite {path} ({', '.join(ran)})", path, *arguments, needs=needs)


def require(path):
    return Step(f"require {path}", (path,), kind="require")


def local_test(mode):
    return test("flowplan/local", mode, share=f"test:flowplan/local:{mode}")


def durable(modes=None):
    modes = selected(modes)
    proof = "odin/runstate/proofs/Window.lean"
    steps = [require("odin/runstate/window.odin"), require("odin/runstate/window_test.odin")]
    for package, needed in (("runstate", "odin/flowcore"), ("runstore", "odin/runstate")):
        steps.append(script(f"package boundary {package}", DEPS, f"odin/{package}",
                            "--require", needed, "--forbid", "odin/flowrun",
                            "--forbid", "odin/adapter", "--forbid", "odin/flowapi",
                            "--forbid", "odin/cmd", "--forbid", "vendor/raven"))
    steps.append(script(f"unit tests counted window ({', '.join(modes)})",
                        "tests/durable_window/unit_check.py", "{work}/window-unit"))
    for mode in modes:
        steps += [test("runstate", mode), local_test(mode),
                  test("runstore", mode, fixture=True), test("runhost", mode, fixture=True)]
    steps += [
        Step("lean proof runstate Window.lean", (".raven/raven", "lean", "prove", proof), kind="proof"),
        script("quint model and replay durable model_check.py", "tests/durable_window/model_check.py"),
        *builds(modes),
        process_suite("tests/durable_window/cli_check.py", modes),
        process_suite("tests/durable_window/staged_check.py", modes),
        *builds(modes, driver=True),
        process_suite("tests/durable_window/fault_check.py", modes, "driver-"),
    ]
    return steps


def fanout(modes=None):
    modes = selected(modes)
    steps = [require("odin/flowcore/window.odin"), require("odin/flowcore/window_test.odin")]
    for mode in modes:
        steps += [test("flowcore", mode, label="window", focused=True),
                  test("flowcore", mode), test("flowrun", mode),
                  test("flowplan", mode), local_test(mode),
                  test("planhost", mode), test("planhost/cli", mode)]
    steps += [
        *builds(modes),
        process_suite("tests/fanout_window/check.py", modes),
        script("lean, quint and replay fanout window_replay/check.py",
               "odin/flowrun/window_replay/check.py"),
    ]
    return steps


def quick(modes=None):
    unit = script("unit tests counted window (none)", "tests/durable_window/unit_check.py",
                  "{work}/window-unit", "--debug-only", kind="unit")
    focused = test("flowcore", "none", label="window", focused=True)
    return [require("odin/flowcore/window.odin"), require("odin/flowcore/window_test.odin"), unit, focused]


def combine(*gates):
    """Joins gates. A SHARED record that is identical to an earlier one becomes a
    reference to it. Every other repeat or output collision is an error."""
    steps, shared, owned = [], {}, set()
    for step in (step for gate in gates for step in gate):
        if step.share:
            if step.share not in SHARED:
                raise PlanError(f"{step.share} may not be shared")
            if step.share in shared:
                if step != shared[step.share]:
                    raise PlanError(f"conflicting definitions of {step.share}")
                steps.append(replace(step, kind="reuse", phase=f"reuse {step.phase}"))
                continue
            shared[step.share] = step
        if step.output:
            if step.output in owned:
                raise PlanError(f"output collision at {step.output}")
            owned.add(step.output)
        steps.append(step)
    return steps


def plan(selector, modes=None):
    gates = {"durable": (durable,), "fanout": (fanout,), "windows": (durable, fanout), "quick": (quick,)}
    if selector not in gates:
        raise PlanError(f"unknown selector {selector}")
    return combine(*(gate(modes) for gate in gates[selector]))
