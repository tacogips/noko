#!/usr/bin/env python3
"""Replay profile_authority.qnt through the exported runhost APIs.

usage: authority_replay_check.py WORK_DIR

Builds six durable runs with real noko writers and offline provider fakes, then
replays the directed witnesses and the Raven random traces. Targeted mutants of
a scratch copy of production must diverge at the intended step. A mutant that
does not build is a failure, never a rejection. A probe naming the private
inspection parser must not build.
"""
import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import sources  # noqa: E402

ROOT = sources.ROOT
sys.path.append(str(ROOT / "scripts"))
import fault_controls  # noqa: E402
OLD, CUR = sources.EARLIER, sources.CURRENT
MODEL = ROOT / "odin/runhost/profile_authority.qnt"
CONSUMER = "tests/launch_profiles/replay"
FAKE = (Path(__file__).resolve().parent / "fake_provider.py").read_text()
ENV = {"PATH": "/usr/bin:/bin"}
# fixture: (sealed model bytes, fingerprinted model, default profile)
FIXTURES = {1: (CUR, CUR, "claude"), 2: (OLD, OLD, "claude"), 3: (OLD, CUR, "claude"),
            4: (CUR, OLD, "claude"), 5: (OLD, OLD, "codex"), 6: (CUR, CUR, "codex")}
WITNESSES = ("current_run", "earlier_run", "earlier_current_fingerprint_run", "stale_fingerprint_run",
             "unused_earlier_run", "unused_drift_run", "inspection_run")
# name: (file, old, new, witness, diverging step, diverging field)
MUTANTS = {
    "relabel_on_inspection": (
        "odin/runhost/model_host_darwin.odin",
        "return profile_manifest_model(&c.pmanifest, slot)",
        f'if c.historical[slot] {{return "{CUR}", true}}\n\treturn profile_manifest_model(&c.pmanifest, slot)',
        "earlier_run", 1, "claude"),
    "accept_earlier_grants": (
        "odin/runhost/profile.odin",
        "if !allow_historical {", "if false && !allow_historical {", "earlier_run", 2, "ok"),
    "ignore_unused_drift": (
        "odin/runhost/profile.odin",
        "!sok || fp != m.fps[i] ||", "!sok || (g.id == default && fp != m.fps[i]) ||", "unused_drift_run", 1, "ok"),
}
WF = {
    "format": "noko-local-v1", "id": "t", "entryStepId": "start",
    "nodes": [{"id": "askn", "kind": "literal", "text": "ask"}, {"id": "ag", "kind": "agent"}, {"id": "cp", "kind": "pass"}],
    "steps": [{"id": "start", "nodeId": "askn"}, {"id": "a", "nodeId": "ag"}, {"id": "b", "nodeId": "ag"},
              {"id": "end", "nodeId": "cp"}],
    "transitions": [{"fromStepId": a, "target": {"kind": "local", "toStepId": b}}
                    for a, b in (("start", "a"), ("a", "b"), ("b", "end"))],
}


def need(cond, what):
    if not cond:
        sys.exit(f"FAIL: {what}")


def run(args, env=None, timeout=600):
    return subprocess.run([str(a) for a in args], capture_output=True, text=True, timeout=timeout,
                          env=env, cwd=ROOT)


def script(body):
    interpreter = sys.executable
    if len(interpreter) < 100 and not any(ch.isspace() for ch in interpreter):
        return f"#!{interpreter}\n{body}"
    need(not any(ch in interpreter for ch in '"\\$`\n'), "interpreter path cannot be quoted")
    return f'#!/bin/sh\n"exec" "{interpreter}" "$0" "$@"\n{body}'


def private(path):
    path.mkdir(mode=0o700)
    os.chmod(path, 0o700)
    return path


def make_fixture(base, fx, writer, default):
    """One run cut after step a's receipt, then agy selected for step b."""
    rid = str(100 + fx)
    for cut in range(1, 6):
        d = base / f"fx{fx}"
        shutil.rmtree(d, ignore_errors=True)
        private(d)
        store, wd, priv, rec = (private(d / n) for n in ("store", "wd", "priv", "record"))
        roots = {"claude": private(priv / "claude"), "codex": private(wd / "codex-root"), "agy": private(priv / "agy")}
        exes = {}
        for role in roots:
            (d / f"bin-{role}").mkdir()
            exes[role] = d / f"bin-{role}" / role
            exes[role].write_text(script(FAKE.replace("__RECORD__", str(rec))))
            exes[role].chmod(0o755)
        (d / "wf.json").write_text(json.dumps(WF))
        grant = ["--authorize-launch", "--workdir", wd, "--default-profile", default]
        models = {"claude": FIXTURES[fx][0], "codex": "fixture-code", "agy": "fixture-agy"}
        for role in roots:
            grant += ["--profile", role, exes[role], roots[role], "--grant-model", models[role]]
        common = ["--store", store, "--run-id", rid]
        first = run([writer, "workflow", "run", *common, *grant, d / "wf.json"],
                    env=dict(ENV, RH_CRASH_POINT=f"after_receipt_commit:{cut}"), timeout=60)
        log = rec / "launches.log"
        launched = len(log.read_text().splitlines()) if log.exists() else 0
        if first.returncode == 42 and launched == 1:
            picked = run([writer, "workflow", "model", "set", *common, "--if-revision", "0", "--step", "b",
                          "--profile", "agy"], env=ENV, timeout=60)
            need(picked.returncode == 0, f"fx{fx}: selection failed: {picked.stderr!r}")
            rows = [str(wd)] + [f"{r}\t{exes[r]}\t{roots[r]}" for r in roots]
            (d / "grant.txt").write_text("\n".join(rows) + "\n")
            return
        need(first.returncode == 42 and launched == 0, f"fx{fx}: no safe cut: {first.returncode} {first.stderr!r}")
    need(False, f"fx{fx}: no safe cut")


def probes(work):
    tree = sources.scratch_tree(work / "probe-tree", [])
    for name, symbol in (("public", "model_inspect"), ("private", "profile_manifest_inspect")):
        package = tree / f"probe_{name}"
        package.mkdir()
        (package / "main.odin").write_text(
            f'package main\n\nimport runhost "../odin/runhost"\n\nmain :: proc() {{\n\t_ = runhost.{symbol}\n}}\n')
        done = run(["odin", "check", package])
        if name == "public":
            need(done.returncode == 0, f"public probe must build: {done.stdout}{done.stderr}")
        else:
            need(done.returncode != 0 and symbol in done.stdout + done.stderr,
                 f"private parser must not be importable: {done.returncode} {done.stdout}{done.stderr}")


def main():
    need(len(sys.argv) == 2, "usage: authority_replay_check.py WORK_DIR")
    faults = fault_controls.wanted("verify:cli-matrix", [
        (name, rel, old) for name, (rel, old, *_) in MUTANTS.items()
    ])
    work = Path(os.path.realpath(tempfile.mkdtemp(prefix="authority-", dir=sys.argv[1])))
    writers = {}
    fixtures = private(work / "fixtures")
    for fx, (sealed, fingerprinted, default) in FIXTURES.items():
        key = (sealed, fingerprinted)
        if key not in writers:
            tree = sources.scratch_tree(work / f"writer-{len(writers)}", sources.writer_edits(*key))
            writers[key] = sources.build(tree / "odin/cmd/noko", tree / "noko", "-define:RUNHOST_DRIVER=true")
        make_fixture(fixtures, fx, writers[key], default)

    env = dict(os.environ, PROFILE_FIXTURES=str(fixtures))
    reader = sources.reader_tree(work / "reader", extra=(CONSUMER,))
    binary = sources.build(reader / CONSUMER, work / "authority-replay")
    itf = work / "itf"
    itf.mkdir()
    done = run(["quint", "test", MODEL, "--backend", "rust", "--match", "_run$", "--seed=12345",
                "--out-itf", f"{itf}/{{test}}.itf.json"])
    need(done.returncode == 0, f"witness runs failed: {done.stdout}{done.stderr}")
    traces = {name: itf / f"{name}.itf.json" for name in WITNESSES}
    for name, trace in traces.items():
        need(trace.is_file(), f"missing witness trace {name}")
        # Inspection alone must work without any provider file.
        hidden = list(fixtures.glob("fx*/bin-*")) if name == "inspection_run" else []
        for path in hidden:
            path.rename(path.with_name("hidden-" + path.name))
        res = run([binary, trace], env=env)
        for path in hidden:
            path.with_name("hidden-" + path.name).rename(path)
        need(res.returncode == 0 and "leaks=0 bad_frees=0" in res.stdout, f"replay {name}: {res.stdout}{res.stderr}")
        print(f"ok: replay {name}", flush=True)

    res = run([ROOT / ".raven/raven", "quint", "test", MODEL, "safe", "1000", "60", "12345"],
              env=dict(env, RAVEN_RUNNER=str(reader / CONSUMER)))
    print(res.stdout + res.stderr, flush=True)
    need(res.returncode == 0, "Raven random replay failed")

    # A missing fixture is a fault, not an expected refusal.
    empty = private(work / "empty")
    res = run([binary, traces["current_run"]], env=dict(env, PROFILE_FIXTURES=str(empty)))
    need(res.returncode == 1 and "kind ACTION_REJECTED" in res.stderr, f"missing fixture: {res.stderr}")

    for name, (rel, old, new, witness, step, field) in MUTANTS.items() if faults else ():
        tree = sources.reader_tree(work / name, [(rel, old, new)], extra=(CONSUMER,))
        mutant = sources.build(tree / CONSUMER, work / f"mutant-{name}")
        res = run([mutant, traces[witness]], env=env)
        need(res.returncode == 1 and f" step {step} action " in res.stderr and "kind STATE_MISMATCH" in res.stderr
             and f"field {field}:" in res.stderr, f"mutant {name} not detected: {res.returncode} {res.stderr}")
        control = run([mutant, traces["current_run"]], env=env)
        need(control.returncode == 0, f"mutant {name} is not targeted: {control.stderr}")
        print(f"ok: mutant {name} rejected", flush=True)

    probes(work)
    print(f"checked={len(WITNESSES) + (len(MUTANTS) if faults else 0) + 4} failures=0")


main()
