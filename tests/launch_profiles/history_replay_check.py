#!/usr/bin/env python3
"""Replay profile_history.qnt through the production workflow CLI entry.

usage: history_replay_check.py ABSOLUTE_WORK_DIR

Targeted mutants of a scratch copy of production must diverge at the intended
step. A missing fixture, a failed build and a crash never count as detection.
"""
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

import check
import history_fixtures as hf
import sources

sys.path.insert(0, str(sources.ROOT / "tests/launch_profiles/history_replay"))
import scheduler  # noqa: E402
import scheduler_checks  # noqa: E402

ROOT = sources.ROOT
sys.path.append(str(ROOT / "scripts"))
import fault_controls  # noqa: E402
MODEL = ROOT / "odin/runhost/profile_history.qnt"
CONSUMER = "tests/launch_profiles/history_replay"
WITNESSES = ("read_run", "control_run", "live_run", "receipt_run", "history_run", "lock_run", "plan_run",
             "current_run")
POLICY = "odin/runhost/profile_history_read.odin"
READ = "odin/runhost/profile_history_read_darwin.odin"
# name: (file, old, new, witness, diverging step)
MUTANTS = {
    "admit_plan_records": (POLICY, "return kind == .Profile && version == .Legacy",
                           "return kind == .Profile", "plan_run", 1),
    # Always true for every cause. It keeps the file's only use of the rs import,
    # so the mutant still builds under -vet.
    "admit_live_records": (READ, "term.cause != rs.Cause.None && ", "term.cause >= rs.Cause.None && ",
                           "live_run", 1),
    "skip_history": ("odin/runhost/model_host_darwin.odin",
                     "if ctx.mismatch || ctx.matched != int(h.count) {", "if ctx.matched < 0 {", "history_run", 1),
    "repair_receipts": (READ, "facts.receipt = history_receipt_exact(s)",
                        "_ = ensure_receipt(s)\n\tfacts.receipt = history_receipt_exact(s)", "receipt_run", 1),
    "grant_control": (POLICY, "(op == .Status || op == .Resume)",
                      "(op == .Status || op == .Resume || op == .Cancel)", "control_run", 1),
}


def need(cond, what):
    if not cond:
        sys.exit(f"FAIL: {what}")


def run(args, env=None, timeout=600):
    return subprocess.run([str(a) for a in args], capture_output=True, text=True, timeout=timeout,
                          env=env, cwd=ROOT)


def probes(work):
    """The public entry builds. Each private historical name is refused."""
    tree = sources.scratch_tree(work / "probe-tree", [])
    private = ("history_open", "history_decide", "execute_with")
    for name, symbols in (("public", ("process_main",)), ("private", private)):
        package = tree / f"probe_{name}"
        package.mkdir()
        body = "".join(f"\t_ = runhost.{symbol}\n" for symbol in symbols)
        (package / "main.odin").write_text(
            f'package main\n\nimport runhost "../odin/runhost"\n\nmain :: proc() {{\n{body}}}\n')
        done = run(["odin", "check", package])
        text = done.stdout + done.stderr
        if name == "public":
            need(done.returncode == 0, f"public probe must build: {text}")
        else:
            refused = re.findall(r"Error: '(\w+)' is not exported by 'runhost'", text)
            need(done.returncode != 0 and sorted(refused) == sorted(symbols),
                 f"private historical names must not be importable: {done.returncode} {text}")


def publish(base, fx, c, rid, expected, store=None):
    d = base / f"fx{fx}"
    d.mkdir()
    shutil.copytree(store or c.store, d / "store", symlinks=True)
    (d / "rid").write_text(str(rid))
    (d / "grant").write_text("\n".join(c.grant()) + "\n")
    (d / "log").write_text(str(c.rec / "launches.log"))
    (d / "expected").write_text(expected)
    return d


def build_fixtures(base, legacy, current):
    def status(writer, c, rid):
        r = hf.invoke(writer, hf.status_args(c, rid))
        need(r.returncode == 0, f"writer status: {r.stderr!r}")
        return r.stdout

    done, _ = hf.terminal_run(legacy, 81)
    want = status(legacy, done, 81)
    for fx in (1, 2, 4, 5, 6, 7):
        d = publish(base, fx, done, 81, want)
        h = d / "store" / f"h-{81:016x}"
        if fx == 2:
            (h / "instance").write_bytes(bytes(32))
            (h / "instance").chmod(0o600)
        elif fx == 4:
            (h / "receipt").unlink()
        elif fx == 5:
            data = bytearray((h / "receipt").read_bytes())
            data[-1] ^= 1
            (h / "receipt").write_bytes(bytes(data))
        elif fx == 6:
            path = h / "models.hist"
            data = bytearray(path.read_bytes())
            data[84 + 12] ^= 1  # first anchor digest, older than the head
            data[-32:] = __import__("hashlib").sha256(bytes(data[:-32])).digest()
            path.write_bytes(bytes(data))
        elif fx == 7:
            (d / "store" / "owner.lock").unlink()
    live = hf.live_run(legacy, 83)
    publish(base, 3, live, 83, want)
    plan_writer = hf.plan_writer()
    pinned, _ = hf.terminal_run(plan_writer, 88)
    publish(base, 8, pinned, 88, status(plan_writer, pinned, 88))
    now, _ = hf.terminal_run(current, 89, sealed=hf.CUR)
    publish(base, 9, now, 89, status(current, now, 89))
    need(not check.failures, f"fixture construction failed: {check.failures}")


def main():
    need(len(sys.argv) == 2, "usage: history_replay_check.py ABSOLUTE_WORK_DIR")
    faults = fault_controls.wanted("verify:cli-matrix", [
        (name, rel, old) for name, (rel, old, *_) in MUTANTS.items()
    ])
    work = Path(os.path.realpath(tempfile.mkdtemp(prefix="history-replay-", dir=sys.argv[1])))
    legacy = hf.legacy_writer(work)
    current = sources.build(ROOT / "odin/cmd/noko", work / "noko-current", "-define:RUNHOST_DRIVER=true")
    pristine = work / "pristine"
    pristine.mkdir(mode=0o700)
    build_fixtures(pristine, legacy, current)

    fixtures = work / "fixtures"

    def replay(binary, trace):
        # Every replay starts from the same stores, so one mutant cannot
        # leave writes behind for the next.
        shutil.rmtree(fixtures, ignore_errors=True)
        shutil.copytree(pristine, fixtures, symlinks=True)
        return run([binary, trace], env=dict(os.environ, HISTORY_FIXTURES=str(fixtures)))

    # The replay reads the earlier records, so it and its mutants know EARLIER.
    # Both writers stay as they are.
    reader = sources.reader_tree(work / "reader", extra=(CONSUMER,))
    binary = sources.build(reader / CONSUMER, work / "history-replay")
    itf = work / "itf"
    itf.mkdir()
    done = run(["quint", "test", MODEL, "--backend", "rust", "--match", "_run$", "--seed=12345",
                "--out-itf", f"{itf}/{{test}}.itf.json"])
    need(done.returncode == 0, f"witness runs failed: {done.stdout}{done.stderr}")
    traces = {name: itf / f"{name}.itf.json" for name in WITNESSES}
    for name, trace in traces.items():
        need(trace.is_file(), f"missing witness trace {name}")
        res = replay(binary, trace)
        need(res.returncode == 0 and "leaks=0 bad_frees=0" in res.stdout, f"replay {name}: {res.stdout}{res.stderr}")
        print(f"ok: replay {name}", flush=True)

    directed = [traces[name] for name in WITNESSES[:7]]
    scheduler_checks.run(work, binary, pristine, directed)

    # Up to 60000 production CLI calls, each between two store snapshots. Only
    # this invocation selects the scheduling adapter as its runner.
    env = dict(os.environ, RAVEN_RUNNER=f"{CONSUMER}/adapter")
    env[scheduler.WORK_ENV] = str(work)
    env[scheduler.DEADLINE_ENV] = str(scheduler.clock() + 5400 - 120)
    # Owned here, outside the Raven process group, so a killed scheduler leaves no stores.
    with scheduler.private_run() as private:
        env[scheduler.RUN_ENV] = str(private.path)
        code, out, err = scheduler.run_group(
            [ROOT / ".raven/raven", "quint", "test", MODEL, "safe", "1000", "60", "12345"], env, ROOT, 5400, work)
        print(out + err, flush=True)
    need(code == 0, f"Raven random replay failed: {code}")
    reports = [line for line in out.splitlines() if line.startswith("history batch ok: ")]
    need(len(reports) == 1 and reports[0].startswith("history batch ok: traces=1000 "),
         f"one validated batch report is required: {reports}")

    empty = work / "empty"
    empty.mkdir()
    res = run([binary, traces["read_run"]], env=dict(os.environ, HISTORY_FIXTURES=str(empty)))
    need(res.returncode == 1 and "kind ACTION_REJECTED" in res.stderr, f"missing fixture: {res.stderr}")

    for name, (rel, old, new, witness, step) in MUTANTS.items() if faults else ():
        tree = sources.reader_tree(work / name, [(rel, old, new)], extra=(CONSUMER,))
        mutant = sources.build(tree / CONSUMER, work / f"mutant-{name}")
        res = replay(mutant, traces[witness])
        need(res.returncode == 1 and f" step {step} action " in res.stderr and "kind STATE_MISMATCH" in res.stderr,
             f"mutant {name} not detected: {res.returncode} {res.stderr}")
        control = replay(mutant, traces["current_run"])
        need(control.returncode == 0, f"mutant {name} is not targeted: {control.stderr}")
        print(f"ok: mutant {name} rejected", flush=True)

    probes(work)
    print(f"checked={len(WITNESSES) + (len(MUTANTS) if faults else 0) + 4} failures=0")


main()
