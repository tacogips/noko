#!/usr/bin/env python3
"""Acceptance gate for the native journeys in debug and speed builds.

Run through `mise run verify:native-journeys`. It builds one private pair per
mode, runs every journey together and alone, verifies exact evidence, rejects
mutated copies of that evidence and checks the negative entry point paths.
"""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

sys.dont_write_bytecode = True

import builds  # noqa: E402
import harness  # noqa: E402
import verify  # noqa: E402
from contract import CONTRACT, MODES  # noqa: E402

RUNNER = Path(__file__).resolve().with_name("run.py")
CASES = list(CONTRACT)
UNSUPPORTED = "Cli.auth.invite"


def require(condition, what):
    if not condition:
        raise AssertionError(what)


def output(work, name):
    path = work / name
    path.mkdir(mode=0o700)
    return path


def run(folder, cases, mode=None, pair=None):
    env = {key: value for key, value in os.environ.items() if not key.startswith("NOKO_PARITY_")}
    if mode:
        env["NOKO_PARITY_MODE"] = mode
    if pair:
        env["NOKO_PARITY_PAIR"] = str(pair)
    return subprocess.run([sys.executable, "-B", str(RUNNER), str(folder), *cases], cwd=harness.ROOT, env=env,
                          capture_output=True, text=True, timeout=900)


def passing(work, name, cases, mode, pair):
    folder = output(work, name)
    result = run(folder, cases, mode, pair)
    require(result.returncode == 0, f"{mode} {cases}: exit {result.returncode}\n{result.stdout}{result.stderr}")
    verify.verify(folder, cases, mode)
    print(f"native-journeys {mode}: {len(cases)} verified ({name})", flush=True)
    return folder


def edit_record(case, change):
    def apply(folder):
        path = folder / f"{case}.json"
        record = json.loads(path.read_text())
        change(record)
        path.write_text(json.dumps(record))
    return apply


def mutants(work, evidence):
    """Every defective copy of real evidence must be rejected."""
    case, other = CASES[0], CASES[1]
    record = lambda folder, name=case: folder / f"{name}.json"  # noqa: E731

    def drop_action(value):
        for key in ("actions", "expected", "observed"):
            value[key].pop()

    def repeat_action(value):
        for key in ("actions", "expected", "observed"):
            value[key].append(value[key][-1])

    def empty_actions(value):
        for key in ("actions", "expected", "observed"):
            value[key] = []

    def noop(value):
        value["expected"][0] = value["observed"][0] = {"code": value["observed"][0]["code"]}

    def both_wrong(value):
        value["expected"][0]["code"] = value["observed"][0]["code"] = 7

    changes = {
        "missing record": lambda f: record(f).unlink(),
        "empty record": lambda f: record(f).write_text(""),
        "empty object": lambda f: record(f).write_text("{}"),
        "extra record": lambda f: shutil.copyfile(record(f), f / "Cli.extra.json"),
        "repeated record": lambda f: shutil.copyfile(record(f), record(f, other)),
        "duplicate key": lambda f: record(f).write_text('{"passed": false,' + record(f).read_text()[1:]),
        "empty log": lambda f: (f / f"{case}.log").write_text(""),
        "unlogged actions": lambda f: (f / f"{case}.log").write_text("no actions ran\n"),
        "mislabeled": edit_record(case, lambda v: v.update(case=other)),
        "wrong backend": edit_record(case, lambda v: v.update(backend="GraphQl")),
        "wrong mode": edit_record(case, lambda v: v.update(mode="other")),
        "failed": edit_record(case, lambda v: v.update(passed=False)),
        "nonzero exit": edit_record(case, lambda v: v.update(exitCode=1)),
        "missing action": edit_record(case, drop_action),
        "repeated action": edit_record(case, repeat_action),
        "empty actions": edit_record(case, empty_actions),
        "no-op outcome": edit_record(case, noop),
        "failed outcome": edit_record(case, lambda v: v["observed"][0].update(stdout="wrong")),
        "wrong code": edit_record(case, both_wrong),
    }
    for index, (name, change) in enumerate(changes.items()):
        copy = work / f"mutant-{index}"
        shutil.copytree(evidence, copy)
        change(copy)
        try:
            verify.verify(copy, CASES, "debug")
        except verify.EvidenceError:
            continue
        raise AssertionError(f"verifier accepted mutant: {name}")
    for selection in ([], CASES + [case], CASES[1:]):
        try:
            verify.verify(evidence, selection, "debug")
        except verify.EvidenceError:
            continue
        raise AssertionError(f"verifier accepted selection: {selection}")
    print(f"native-journeys: {len(changes)} evidence mutants rejected", flush=True)


def negative_entry(work, pair):
    folder = output(work, "unsupported")
    result = run(folder, [UNSUPPORTED], "debug", pair)
    require(result.returncode == 1 and f"{UNSUPPORTED}: no native journey implemented" in result.stderr
            and not any(folder.iterdir()), f"unsupported ID: {result.returncode} {result.stderr}")
    for name, cases, diagnostic in (("duplicate", [CASES[0], CASES[0]], "duplicate case ID"),
                                    ("invalid", ["../escape"], "invalid case ID")):
        folder = output(work, name)
        result = run(folder, cases, "debug", pair)
        require(result.returncode == 2 and diagnostic in result.stderr and not any(folder.iterdir()),
                f"{name} selection: {result.returncode} {result.stderr}")
    folder = output(work, "mixed")
    result = run(folder, ["Cli.workflow.validate", UNSUPPORTED], "debug", pair)
    require(result.returncode == 1 and f"{UNSUPPORTED}: no native journey implemented" in result.stderr,
            f"mixed selection: {result.returncode} {result.stderr}")
    verify.verify(folder, ["Cli.workflow.validate"], "debug")


def build_boundaries(work):
    """Release destinations are refused before launch and a failed build stays private."""
    before = builds.release_state()
    private = output(work, "forced-failure")
    for name in builds.RELEASE_PATHS:
        try:
            builds.check_destinations(["odin/cmd/noko", f"-out:{name}"], private)
        except (builds.DestinationError, FileNotFoundError):
            continue
        raise AssertionError(f"release destination accepted: {name}")
    log = []
    try:
        builds.compile_private(["odin/runhost/tests/driver", "-define:RUNHOST_DRIVER=true", "-no-such-flag",
                                f"-out:{private / 'runhost-driver'}"], private, log)
    except builds.BuildError:
        require(not (private / "runhost-driver").exists(), "failed build left a binary")
    else:
        raise AssertionError("forced build failure succeeded")
    require(builds.release_state() == before, "a release path changed")


def main():
    if not os.environ.get("RAVEN_RUN_DIR"):
        print("run through mise run verify:native-journeys", file=sys.stderr)
        return 2
    os.umask(0o077)
    inventory = (harness.ROOT / "tests/native_parity/inventory.txt").read_text().splitlines()
    require(all(inventory.count(case) == 1 for case in [*CASES, UNSUPPORTED]), "case missing from the inventory")
    released = builds.release_state()
    work = harness.owned_run()
    try:
        build_boundaries(work)
        pairs, log = {}, []
        for mode in MODES:
            pairs[mode] = work / f"pair-{mode}"
            builds.build_pair(mode, pairs[mode], log)
        full = {mode: passing(work, f"all-{mode}", CASES, mode, pairs[mode]) for mode in MODES}
        for mode in MODES:
            for case in CASES:
                passing(work, f"{mode}-{case}", [case], mode, pairs[mode])
        mutants(work, full["debug"])
        negative_entry(work, pairs["debug"])
        # The entry point without a supplied pair builds its own.
        passing(work, "standalone", ["Cli.workflow.validate"], "debug", None)
        require(builds.release_state() == released, "a release path changed during the gate")
    finally:
        shutil.rmtree(work)
    print("native-journeys: ok", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
