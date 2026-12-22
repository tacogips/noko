#!/usr/bin/env python3
"""Real CLI acceptance of the blocked rerun receipt.

Usage: python -B tests/rerun_blocker/cli.py ABS_NOKO ABS_FIXTURE_TEST_BINARY
       (run once per build mode under an existing RAVEN_RUN_DIR)

The second argument is the runhost test binary that writes the recovery and
linear failed parents through the normal prepare, append and receipt APIs. Everything else is the real
CLI over private synthetic stores and offline provider scripts. Launches are
counted from the provider records, never from the code under test.
"""
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

if len(sys.argv) != 3 or not all(os.path.isabs(a) for a in sys.argv[1:]):
    sys.exit("usage: cli.py ABS_NOKO ABS_FIXTURE_TEST_BINARY")
BIN, FIXTURE_BIN = sys.argv[1:]
ROOT = Path(__file__).resolve().parents[2]

# Reuse the store, snapshot and provider helpers of the rerun process suite.
sys.argv = [sys.argv[0], BIN, BIN]
sys.path.insert(0, str(ROOT / "tests/rerun_evidence"))
import processes as base  # noqa: E402

check, err, host, sha, compact = base.check, base.err, base.host, base.sha, base.compact
whole_store, names_absent, reply = base.whole_store, base.names_absent, base.reply
MODEL = ["--model", "m-1"]


def blocked(step, wave, item, reason="latest_failed"):
    return err("rerun", f"rerun_blocked step={step} wave={wave} item={item} reason={reason}")


GENERIC = err("rerun", "rerun_blocked")


def report_of(r):
    return json.loads(r.stdout) if r.stdout.startswith("{") else {"rerun": {"lineage": {}, "outcome": {}, "selection": {}}}


def rerun(c, child, parent, step, grant, store=None):
    return base.run(["workflow", "rerun", "--store", str(store or c.store), "--run-id", str(child),
                     "--from-run", str(parent), "--from-step", step, *grant])


def refused(c, child, parent, step, grant, want, what, store=None):
    """A pre-create denial: exact streams, unchanged store, no child and no launch.
    want is the exact stderr, or None for any line without blocker detail."""
    store = store or c.store
    before = whole_store(store)
    calls = len(c.launches())
    r = rerun(c, child, parent, step, grant, store)
    check(r.returncode == 1 and r.stdout == "", f"{what}: refused: {r.returncode} {r.stdout[:60]!r} {r.stderr!r}")
    if want is None:
        check(r.stderr.startswith("noko: workflow rerun: ") and r.stderr.count("\n") == 1 and "step=" not in r.stderr,
              f"{what}: no blocker detail: {r.stderr!r}")
    else:
        check(r.stderr == want, f"{what}: exact line: {r.stderr!r} != {want!r}")
    check(len(r.stderr.encode()) <= 256 and c.leaks(r.stderr) == [] and str(store) not in r.stderr,
          f"{what}: bounded and redacted")
    if "step=" in r.stderr:
        check(len(r.stderr.encode()) <= 128, f"{what}: blocker line within 128 bytes")
    check(names_absent(store, child), f"{what}: both child names absent")
    check(whole_store(store) == before, f"{what}: store unchanged")
    check(len(c.launches()) == calls, f"{what}: no launch")


def control_copy(c, name, child, parent, step, grant, line):
    """An undamaged copy keeps the exact line. A later denial on a damaged copy
    is then caused by the damage and not by copying the store."""
    copy = c.dir / name
    shutil.copytree(c.store, copy)
    refused(c, child, parent, step, grant, line, f"undamaged {name}", store=copy)


def write_workflow(c, name, nodes, steps, transitions):
    path = c.dir / name
    path.write_text(json.dumps({"format": "noko-local-v1", "id": "t", "entryStepId": steps[0][0],
                                "nodes": [dict(zip(("id", "kind", "text"), n)) for n in nodes],
                                "steps": [{"id": s, "nodeId": n} for s, n in steps], "transitions": transitions}))
    c.workflows[name] = path
    return name


def local(a, b, **extra):
    return {"fromStepId": a, "target": {"kind": "local", "toStepId": b, **extra}}


def failed_parent(c, rid, name, grant=False):
    r = c.run(rid, name, grant=grant)
    v = json.loads(r.stdout) if r.stdout.startswith("{") else {}
    check(r.returncode == 1 and v.get("terminal", {}).get("cause") == "failed",
          f"{name}: settled failing parent: {r.returncode} {r.stdout[:80]!r} {r.stderr!r}")


def case_shapes():
    # A fail node with an outgoing edge is not admissible. It never becomes a parent.
    c = base.Case()
    write_workflow(c, "fail_edge.json", [("seed", "literal", "go"), ("boom", "fail"), ("cp", "pass")],
                   [("start", "seed"), ("each", "boom"), ("end", "cp")], [local("start", "each"), local("each", "end")])
    r = c.run(1, "fail_edge.json", grant=False)
    check((r.returncode, r.stdout, r.stderr) == (1, "", err("run", "invalid_plan")) and names_absent(c.store, 1),
          f"fail node with a successor is rejected: {r.returncode} {r.stderr!r}")

    # An agent that exits without a result is uncertain, never a settled failure.
    c = base.Case([{"prompt": "go", "action": "exit", "code": 7}])
    write_workflow(c, "dead.json", [("seed", "literal", "go"), ("boom", "agent"), ("cp", "pass")],
                   [("start", "seed"), ("each", "boom"), ("end", "cp")], [local("start", "each"), local("each", "end")])
    r = c.run(1, "dead.json")
    v = json.loads(r.stdout) if r.stdout.startswith("{") else {}
    check(r.returncode == 1 and v.get("terminal", {}).get("cause") == "ambiguous" and c.prompts() == ["go"],
          f"dead agent freezes ambiguous: {r.returncode} {r.stderr!r}")
    refused(c, 2, 1, "end", c.grant(), err("rerun", "rerun_uncertain_work"), "uncertain source")

    # Settled ordinary producer failures come from the native history writer.
    for shape, target in (("linear", "end"), ("renamed", "s2")):
        c = base.Case()
        export_parent(c, shape)
        grant = [*c.grant(), *MODEL]
        _, v = c.status(41)
        check(v.get("terminal", {}).get("cause") == "failed" and c.launches() == [],
              f"{shape}: the CLI reopens the failed parent: {v}")
        line = blocked(1, 0, 0)
        refused(c, 42, 41, target, grant, line, f"{shape} linear failure")
        refused(c, 42, 41, target, [], GENERIC, f"{shape} linear failure without grant")
        refused(c, 42, 41, target, [*c.grant(), "--model", "m-2"], GENERIC, f"{shape} with another model")
        refused(c, 42, 41, "nosuch", grant, err("rerun", "rerun_unknown_step"), f"{shape} unknown target")
        control_copy(c, "linear-control", 42, 41, target, grant, line)
        copy = c.dir / "linear-receipt"
        shutil.copytree(c.store, copy)
        flip(host(copy, 41) / "receipt")
        refused(c, 42, 41, target, grant, None, f"{shape} with substituted receipt", store=copy)

    # A fail worker with no outgoing edge settles a wave without any agent.
    c = base.Case()
    write_workflow(c, "fan.json", [("seed", "literal", "go"), ("boom", "fail"), ("cp", "pass")],
                   [("start", "seed"), ("each", "boom"), ("end", "cp"), ("after", "cp")],
                   [{"fromStepId": "start", "target": {"kind": "fanout", "targetStepId": "each", "joinStepId": "end",
                                                       "fanoutDecl": {"items": ["left", "right"], "concurrency": 1}}},
                    local("end", "after")])
    failed_parent(c, 1, "fan.json")
    grant = []
    for target in ("end", "after"):
        refused(c, 2, 1, target, grant, blocked(1, 1, 0), f"fanout target {target}")
    refused(c, 2, 1, "end", c.grant(), GENERIC, "grant on a plan without agents")
    # Plan bindings pin the instance. A substituted pin shows nothing.
    control_copy(c, "pin-control", 2, 1, "end", grant, blocked(1, 1, 0))
    copy = c.dir / "pin-copy"
    shutil.copytree(c.store, copy)
    flip(host(copy, 1) / "instance")
    refused(c, 2, 1, "end", grant, None, "blocked source with substituted plan pin", store=copy)

    calls = len(c.launches())
    r = rerun(c, 3, 1, "each", grant)
    check(r.returncode == 1 and report_of(r)["rerun"]["outcome"].get("cause") == "failed" and len(c.launches()) == calls
          and c.lineage(3)[0].returncode == 0,
          f"producer rerun publishes a fresh wave that fails: {r.returncode} {r.stderr!r}")
    refused(c, 4, 3, "end", grant, blocked(1, 1, 0), "derived parent")
    before = whole_store(c.store)
    calls = len(c.launches())
    r = rerun(c, 3, 1, "end", grant)
    check((r.returncode, r.stdout, r.stderr) == (1, "", blocked(1, 1, 0)) and whole_store(c.store) == before
          and len(c.launches()) == calls, f"an existing child name is preserved: {r.stderr!r}")
    control_copy(c, "ancestor-control", 4, 3, "end", grant, blocked(1, 1, 0))
    copy = c.dir / "ancestor-copy"
    shutil.copytree(c.store, copy)
    flip(host(copy, 1) / "receipt")
    refused(c, 4, 3, "end", grant, None, "derived parent with substituted ancestor", store=copy)

    # A closed stderr keeps exit 1 and publishes nothing.
    before = whole_store(c.store)
    rfd, wfd = os.pipe()
    os.close(rfd)
    p = subprocess.Popen([BIN, *c.rerun_args(5, 1, "end", grant=False)],stdout=subprocess.PIPE, stderr=wfd,
                         env=base.ENV, stdin=subprocess.DEVNULL)
    os.close(wfd)
    out, _ = p.communicate(timeout=base.FAST)
    check(p.returncode == 1 and out == b"" and names_absent(c.store, 5) and whole_store(c.store) == before,
          f"a failed diagnostic write stays exit 1: {p.returncode}")

    c = base.Case()
    write_workflow(c, "branch.json", [("seed", "literal", "x"), ("boom", "fail"), ("cp", "pass")],
                   [("start", "seed"), ("bad", "boom"), ("other", "cp")],
                   [local("start", "bad", equals="x"), local("start", "other", otherwise=True)])
    failed_parent(c, 1, "branch.json")
    refused(c, 2, 1, "other", [], err("rerun", "rerun_unreached"), "unrelated branch")


def flip(path):
    data = bytearray(path.read_bytes())
    data[len(data) // 2] ^= 0x01
    path.write_bytes(bytes(data))


def export_parent(c, shape=""):
    """Write a native failed parent with a grant naming this case's own paths."""
    cwd = Path(tempfile.mkdtemp(prefix="export-", dir=c.dir))
    (cwd / ".raven").mkdir()
    p = subprocess.run([FIXTURE_BIN], cwd=cwd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                       timeout=base.FAST, env={**base.ENV, "RERUN_BLOCKED_FIXTURE": str(c.dir), "RERUN_BLOCKED_SHAPE": shape},
                       stdin=subprocess.DEVNULL)
    check(p.returncode == 0 and "Finished 1 test" in p.stdout and host(c.store, 41).is_dir(),
          f"{shape or 'wave'} parent export:{p.returncode} {p.stdout[-600:]!r}")


def case_recovery():
    c = base.Case()
    export_parent(c)
    grant = [*c.grant(), *MODEL]
    _, v = c.status(41)
    check(v.get("terminal", {}).get("cause") == "failed" and c.launches() == [], f"the CLI reopens the parent: {v}")
    line = blocked(1, 1, 1)
    for target in ("end", "after"):
        refused(c, 42, 41, target, grant, line, f"recovery target {target}")

    # Authority denials keep the prior generic refusal and show nothing.
    refused(c, 42, 41, "end", [], GENERIC, "blocked source without grant")
    refused(c, 42, 41, "end", [*c.grant(), "--model", "m-2"], GENERIC, "blocked source with another model")
    control_copy(c, "blocked-control", 42, 41, "end", grant, line)
    for leaf in ("source", "binding", "receipt"):
        copy = c.dir / f"blocked-{leaf}"
        shutil.copytree(c.store, copy)
        flip(host(copy, 41) / leaf)
        refused(c, 42, 41, "end", grant, None, f"blocked source with substituted {leaf}", store=copy)

    # Repair the producer from the same parent under a fresh ID.
    c.script([reply("left", base.TEXT_L2), reply("right", base.TEXT_R2)])
    r = rerun(c, 43, 41, "each", grant)
    rep = report_of(r)
    check(r.returncode == 0 and r.stderr == "", f"producer repair: {r.returncode} {r.stderr!r}")
    check(sorted(c.prompts()) == ["left", "right"], f"producer repair makes two new calls: {c.prompts()}")
    check((rep["rerun"]["outcome"].get("sink") or {}).get("hash") == base.SINK_NEW, "repaired child joins the new results")

    r = rerun(c, 44, 43, "end", grant)
    rep = report_of(r)
    lin = rep["rerun"]["lineage"]
    check(r.returncode == 0 and r.stderr == "", f"join rerun of the repaired child: {r.returncode} {r.stderr!r}")
    d = lin.get("deliveries", [])
    check(len(d) == 2 and [x["slot"] for x in d] == ["0", "1"] and [x["origin_run"] for x in d] == ["43", "43"],
          f"two ordered origins from the repaired child: {d}")
    if len(d) == 2:
        check(sha(base.TEXT_L2.encode()) in json.dumps(d[0]["ref"]) and sha(base.TEXT_R2.encode()) in json.dumps(d[1]["ref"]),
              "exact result refs in declaration order")
        check(tuple(d[0]["origin"]) != tuple(d[1]["origin"]), "distinct origin keys")
        check([x["destination"] for x in d] == [["44", lin["step"], "0"], ["44", lin["step"], "1"]], "distinct new deliveries")
    check((rep["rerun"]["outcome"].get("sink") or {}).get("hash") == base.SINK_NEW, "identical joined bytes")
    check(len(c.launches()) == 2, "the join rerun makes zero producer calls")
    check(c.lineage(44)[1].get("lineage") == lin, "lineage is stable after reopen")
    refused(c, 45, 41, "end", grant, line, "the original refusal stands")
    case_artifacts(c, grant)


def case_artifacts(c, grant):
    """Damage each artifact of the repaired derived source on its own copy."""
    control = c.dir / "control"
    shutil.copytree(c.store, control)
    r = rerun(c, 50, 43, "end", grant, control)
    check(r.returncode == 0, f"an undamaged copy still derives: {r.returncode} {r.stderr!r}")
    check(len(list(host(c.store, 43).glob("r-*"))) == 2, "the repaired child holds two artifacts")

    def blob(store, i):
        return sorted(host(store, 43).glob("r-*"))[i]

    def swap(store):
        a, b = blob(store, 0), blob(store, 1)
        da, db = a.read_bytes(), b.read_bytes()
        a.write_bytes(db)
        b.write_bytes(da)

    mutations = {"swapped-keys": swap}
    for i in (0, 1):
        mutations[f"deleted-{i}"] = lambda s, i=i: blob(s, i).unlink()
        mutations[f"changed-{i}"] = lambda s, i=i: flip(blob(s, i))
    for leaf in ("source", "binding", "receipt", "lineage"):
        mutations[f"child-{leaf}"] = lambda s, leaf=leaf: flip(host(s, 43) / leaf)
    for leaf in ("binding", "receipt"):
        mutations[f"ancestor-{leaf}"] = lambda s, leaf=leaf: flip(host(s, 41) / leaf)
    for name, mutate in mutations.items():
        copy = c.dir / f"damaged-{name}"
        shutil.copytree(c.store, copy)
        mutate(copy)
        refused(c, 50, 43, "end", grant, None, f"artifact {name}", store=copy)

    for i in (0, 1):
        # Access is revoked for the call and restored for the snapshot comparison.
        copy = c.dir / f"revoked-{i}"
        shutil.copytree(c.store, copy)
        before = whole_store(copy)
        path = blob(copy, i)
        mode = path.stat().st_mode & 0o777
        path.chmod(0)
        r = rerun(c, 50, 43, "end", grant, copy)
        path.chmod(mode)
        check(r.returncode == 1 and r.stdout == "" and "step=" not in r.stderr, f"revoked artifact {i}: {r.stderr!r}")
        check(names_absent(copy, 50) and whole_store(copy) == before and len(c.launches()) == 2,
              f"revoked artifact {i} creates and launches nothing")

    refused(c, 50, 43, "end", [], None, "successful source without grant")
    refused(c, 50, 43, "end", [*c.grant(), "--model", "m-2"], None, "successful source with another model")


def case_cli_success_pin():
    """A CLI created success with reverse completion, then a substituted pin."""
    rules = [base.gate("left", "L", base.TEXT_L), base.gate("right", "R", base.TEXT_R)]
    c = base.Case()
    code, _, serr = base.run_gated_parent(c, 1, "join_fanout.json", rules, None)
    check(code == 0, f"reverse completion parent: {code} {serr!r}")
    calls = len(c.launches())
    copy = c.dir / "pin"
    shutil.copytree(c.store, copy)
    control = c.dir / "pin-control"
    shutil.copytree(c.store, control)
    r = rerun(c, 2, 1, "end", c.grant(), control)
    check(r.returncode == 0 and len(c.launches()) == calls, f"an undamaged success copy derives: {r.returncode} {r.stderr!r}")
    r = c.rerun(2, 1, "end")
    check(r.returncode == 0 and (report_of(r)["rerun"]["outcome"].get("sink") or {}).get("hash") == base.SINK_OLD
          and len(c.launches()) == calls, f"ordered join without calls: {r.returncode} {r.stderr!r}")
    flip(host(copy, 1) / "instance")
    refused(c, 2, 1, "end", c.grant(), None, "successful source with substituted plan pin", store=copy)


def case_monitored():
    """A genuine monitored replacement failure stays unsupported for rerun."""
    provider = (ROOT / "tests/run_progress/provider.py").read_text()
    for label, replacements, plans in (
        ("replacement failed", 1, {"1": ["mark started", "think", "hang 3.0", "result drained"],
                                   "2": ["mark started", "refuse"]}),
        ("no replacement", 0, {"default": ["mark started", "refuse"]}),
    ):
        c = base.Case()
        record = c.dir / "record"
        record.mkdir(mode=0o700)
        for which, lines in plans.items():
            (record / f"plan-{which}").write_text("".join(x + "\n" for x in lines))
        c.claude.write_text(f"#!{sys.executable}\n" + provider.replace("__RECORD__", str(record)))
        write_workflow(c, "one.json", [("seed", "literal", "go"), ("ag", "agent")], [("start", "seed"), ("a", "ag")],
                       [local("start", "a")])
        grant = [*c.grant(), *MODEL]
        r = base.run(["workflow", "run", "--store", str(c.store), "--run-id", "1", "--max-steps", "5",
                      "--deadline-ms", "60000", *grant, "--stall-seconds", "2", "--max-replacements",
                      str(replacements), str(c.wf("one.json"))])
        v = json.loads(r.stdout) if r.stdout.startswith("{") else {}
        check((v.get("terminal") or {}).get("cause") not in (None, "succeeded"), f"monitored {label}: {r.returncode} {r.stderr!r}")
        starts = (record / "launches.log").read_text().splitlines()
        check(len(starts) == replacements + 1, f"monitored {label}: {len(starts)} launches")
        check((host(c.store, 1) / "monitor").is_file(), f"monitored {label}: monitored binding")
        for target in ("a", "start"):
            refused(c, 2, 1, target, grant, None, f"monitored {label} target {target}")
        check((record / "launches.log").read_text().splitlines() == starts, f"monitored {label}: rerun launches nothing")


def main():
    try:
        for case in (case_shapes, case_recovery, case_cli_success_pin, case_monitored):
            print(f"case {case.__name__}", flush=True)
            try:
                case()
            except Exception as exc:  # a crashed case is a failed case, never a skipped one
                base.failures.append(f"{case.__name__} raised {type(exc).__name__}: {exc}")
                print(f"FAIL: {base.failures[-1]}", flush=True)
    finally:
        base.cleanup()
    print(f"binary={BIN} checked={base.checked} failures={len(base.failures)}")
    for f in base.failures:
        print(f"FAIL: {f}")
    return 1 if base.failures or not base.checked else 0


if __name__ == "__main__":
    sys.exit(main())
