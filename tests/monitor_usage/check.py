#!/usr/bin/env python3
"""Scoped gate for RC3 monitored usage settlement.

Runs inside `.raven/raven builds run` from mise verify:monitor-usage. The
stages are package boundaries and the private probe, native suites in checked and speed
builds, the Lean proof, the Quint model with directed witnesses and a seeded
corpus replayed through the public production path, compiling mutants with
expected divergences, and real debug and speed CLI processes against private
offline fixtures. Every log stays under .raven/monitor-usage-check.
"""
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
HERE = ROOT / "tests" / "monitor_usage"
sys.path.insert(0, str(ROOT / "odin" / "runhost"))
from scratch import active_run  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

SEED = 3301
SEEDED = 100
CANARIES = ("canary-secret-3301", "prompt-canary-3301", "reply-canary-3301")
# Plain and timed wire lengths of paired and single entries.
PAIR_SIZES = (572, 584)
SINGLE_SIZES = (332, 344)
WITNESSES = ["reverse_run", "forward_run", "missing_run", "zero_run", "overflow_run",
             "heartbeat_run", "late_run", "crash_run"]

# name, file, anchor, replacement, witness, mismatching field
MUTANTS = [
    ("merge-retries", "odin/recovery/engine.odin",
     "if e.attempts[i].key == key {return i}", "if e.attempts[i].key.ticket == key.ticket {return i}",
     "reverse_run", "status"),
    ("charge-twice", "odin/recovery/engine.odin",
     "sum, ok := add_u64(t.units, a.units)", "sum, ok := add_u64(t.units, a.units + a.units)",
     "reverse_run", "units"),
    ("price-heartbeats", "odin/runhost/monitor_usage.odin",
     "return {}, .Pending", "return {}, .Settle", "heartbeat_run", "status"),
    ("collapse-missing", "odin/runhost/monitor_usage.odin",
     "present := .Cost_USD in sample.present", "present := true", "missing_run", "usage"),
    ("wrap-sums", "odin/recovery/engine.odin",
     "if a > max(u64) - b {return 0, false}", "", "overflow_run", "status"),
    ("drop-late-cost", "odin/recovery/engine.odin",
     "a := &s.attempts[i]\n\twant := Usage_State.Reported",
     "a := &s.attempts[i]\n\tif a.phase == .Fenced {\n\t\tr.status, r.reason = .Idle, .None\n\t\treturn r\n\t}\n"
     "\twant := Usage_State.Reported",
     "late_run", "status"),
    ("admit-fenced", "odin/recovery/engine.odin",
     "if a.phase == .Stopping || a.phase == .Fenced {\n\t\t// A committed fence",
     "if a.phase == .Stopping {a.phase = .Started}\n\tif a.phase == .Fenced {\n\t\t// A committed fence",
     "late_run", "status"),
]

failures = []
processes = []


def check(cond, what):
    if not cond:
        failures.append(what)
        print(f"FAIL: {what}", flush=True)
    return cond


def main():
    faults = fault_controls.wanted("verify:monitor-usage", [
        (name, ROOT / filename, old) for name, filename, old, *_ in MUTANTS
    ])
    os.chdir(ROOT)
    run_dir = active_run()
    if run_dir is None:
        sys.exit("run through mise verify:monitor-usage")
    evidence = ROOT / ".raven" / "monitor-usage-check"
    evidence.mkdir(parents=True, exist_ok=True)
    logs = Path(tempfile.mkdtemp(prefix="logs.", dir=evidence))
    work = Path(os.path.realpath(tempfile.mkdtemp(prefix="monitor-usage-", dir=run_dir)))
    print("logs", logs, flush=True)
    scratch = work / "tmp"
    scratch.mkdir(mode=0o700)
    env = {**os.environ, "TMPDIR": str(scratch), "TMP": str(scratch), "TEMP": str(scratch)}

    def run(name, args, cwd=ROOT, expect=0):
        log = logs / f"{name}.log"
        with log.open("w") as out:
            code = subprocess.run([str(a) for a in args], cwd=cwd, env=env, stdout=out,
                                  stderr=subprocess.STDOUT, timeout=900).returncode
        print(name, "exit", code, "log", log, flush=True)
        text = log.read_text(errors="replace")
        if expect is not None:
            check(code == expect, f"{name} exit {code}: {text[-800:]}")
        return code, text

    deps = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
    boundaries = [
        ("odin/runhost", ["odin/recovery", "odin/runstore", "odin/flowrun", "odin/agentusage"], ["odin/cmd"]),
        ("odin/runstore", [], ["odin/recovery", "odin/runhost", "odin/agentusage"]),
        ("odin/recovery", [], ["odin/runhost", "odin/runstore", "odin/agentusage"]),
        ("odin/flowrun", [], ["odin/runhost", "odin/runstore", "odin/agentusage"]),
        ("tests/monitor_usage/replay", ["odin/runhost", "odin/recovery"], ["odin/cmd"]),
    ]
    for index, (package, required, forbidden) in enumerate(boundaries):
        args = [sys.executable, "-B", deps, package]
        for item in required:
            args += ["--require", item]
        for item in forbidden:
            args += ["--forbid", item]
        run(f"deps-{index}", args)

    code, text = run("probe-private", ["odin", "check", HERE / "probe_private", "-vet", "-max-error-count:20"], expect=None)
    check(code != 0, "private probe must not compile")
    for name in ("mon_usage_pair", "mon_usage_capture", "progress_publish_pair", "Monitor_Claim"):
        check(f"'{name}' is not exported by 'rh'" in text, f"probe refuses {name}")

    native_names = ",".join([
        "runhost.monitor_usage_decision_distinguishes_every_report",
        "runhost.monitor_usage_pairing_needs_an_armed_settlement",
        "runhost.monitor_usage_binding_refuses_stale_owner_and_reused_slot",
        "runhost.monitor_usage_capture_checks_route_and_forced_stop",
        "runhost.monitor_usage_pairing_refuses_exhaustion_overflow_and_conflict",
    ])
    store_names = ",".join([
        "runstore.pair_round_trip_and_damage", "runstore.pair_shapes_are_closed",
        "runstore.pair_advances_two_steps_only_as_a_pair", "runstore.pair_replacement_binds_the_old_key",
        "runstore.timed_pair_round_trip_and_damage", "runstore.timed_pair_refuses_version_and_length_mismatch",
        "runstore.timed_pair_time_bound_and_chain",
    ])
    for mode in check_modes.select(("none", "speed")):
        for package, names, count in (("runhost", native_names, 5), ("runstore", store_names, 7)):
            fixture = Path(tempfile.mkdtemp(prefix=f"{package}-", dir=work))
            (fixture / ".raven").mkdir()
            _, text = run(f"native-{package}-{mode}", [
                "odin", "test", ROOT / "odin" / package, "-vet", f"-o:{mode}",
                "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
                f"-define:ODIN_TEST_NAMES={names}", f"-out:{work / f'{package}-{mode}'}"], cwd=fixture)
            check(f"Finished {count} tests" in text, f"{package} {mode} ran {count} tests")

    _, text = run("lean", [ROOT / ".raven/raven", "lean", "prove", HERE / "Settlement.lean"])
    code_lines = "\n".join(x for x in (HERE / "Settlement.lean").read_text().splitlines()
                           if not x.lstrip().startswith("--"))
    check(not any(word in code_lines for word in ("sorry", "admit", "native_decide", "axiom ")),
          "proof has no admits or new axioms")

    model = HERE / "MonitorUsage.qnt"
    run("quint-check", [ROOT / ".raven/raven", "quint", "check", model])
    directed, seeded = work / "directed", work / "seeded"
    directed.mkdir()
    seeded.mkdir()
    run("quint-directed", ["quint", "test", model, "--backend", "rust", "--match", "_run$",
                           f"--seed={SEED}", "--out-itf", directed / "{test}.itf.json"])
    run("quint-seeded", ["quint", "run", model, "--backend", "rust", "--invariant", "safe",
                         "--seed", str(SEED), "--max-samples", str(SEEDED), "--n-traces", str(SEEDED),
                         "--max-steps", "24", "--out-itf", seeded / "{seq}.itf.json"])
    witnesses = {}
    for name in WITNESSES:
        found = sorted(directed.glob(f"{name}*.itf.json"))
        if check(len(found) == 1, f"witness {name} produced one trace"):
            witnesses[name] = found[0]
    corpus = sorted(seeded.glob("*.itf.json"))
    check(len(corpus) == SEEDED, f"seeded corpus size {len(corpus)}")
    replayer = work / "replay"
    run("replay-build", ["odin", "build", HERE / "replay", *check_modes.plain(), "-vet", f"-out:{replayer}"])
    if replayer.is_file() and witnesses and corpus:
        traces = [*witnesses.values(), *corpus]
        _, text = run("replay", [replayer, "trace", *traces])
        check(f"replayed {len(traces)}" in text, "every trace replayed")

    for name, filename, anchor, replacement, witness, field in MUTANTS if faults else ():
        tree = work / f"mutant-{name}"
        # The whole source tree is copied so every import resolves to one copy.
        shutil.copytree(ROOT / "odin", tree / "odin", symlinks=True)
        (tree / "vendor").symlink_to(ROOT / "vendor")
        (tree / "examples").symlink_to(ROOT / "examples")
        shutil.copytree(HERE / "replay", tree / "tests/monitor_usage/replay")
        source = (tree / filename).read_text()
        if not check(source.count(anchor) == 1, f"mutant {name}: anchor present once"):
            continue
        (tree / filename).write_text(source.replace(anchor, replacement))
        binary = work / f"replay-{name}"
        code, _ = run(f"mutant-build-{name}", ["odin", "build", tree / "tests/monitor_usage/replay", *check_modes.plain(), f"-out:{binary}"])
        if code != 0 or witness not in witnesses:
            continue
        code, text = run(f"mutant-{name}", [binary, "trace", witnesses[witness]], expect=None)
        check(code != 0 and "mismatch step" in text and f"field {field}" in text,
              f"mutant {name}: {witness} diverges in {field}: {text[-300:]}")

    bins = {}
    for mode in check_modes.select(("none", "speed")):
        flags = ["-debug", "-o:none"] if mode == "none" else [check_modes.tool()]
        normal, driver = work / f"noko-{mode}", work / f"driver-{mode}"
        run(f"cli-build-{mode}", ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", "odin/cmd/noko", "-vet", *flags, f"-out:{normal}"])
        run(f"driver-build-{mode}", ["odin", "build", "odin/cmd/noko", "-vet", *flags,
                                     "-define:RUNHOST_DRIVER=true", f"-out:{driver}"])
        bins[mode] = (normal, driver)
    for mode, (normal, driver) in bins.items():
        if normal.is_file() and driver.is_file() and replayer.is_file():
            Cli(work / f"cases-{mode}", normal, driver, replayer, mode).all()

    for p in processes:
        if p.poll() is None:
            os.killpg(p.pid, signal.SIGKILL)
    shutil.rmtree(work, ignore_errors=True)
    if failures:
        print(f"{len(failures)} failures, logs {logs}")
        sys.exit(1)
    print("monitor usage gate passed, logs", logs)


class Cli:
    def __init__(self, work, binary, driver, reader, mode):
        work.mkdir()
        self.work, self.binary, self.driver, self.reader, self.mode = work, binary, driver, reader, mode
        self.n = 0
        self.env = {"PATH": "/usr/bin:/bin", "NOKO_CANARY_SECRET": CANARIES[0]}

    def case(self, plans):
        self.n += 1
        d = self.work / f"case{self.n:02d}"
        rec, store, wd, home, bindir = (d / x for x in ("record", "store", "wd", "home", "bin"))
        d.mkdir()
        for x in (rec, store, wd, home, bindir):
            x.mkdir(mode=0o700)
            os.chmod(x, 0o700)
        exe = bindir / "claude"
        body = (HERE / "provider.py").read_text().replace("__RECORD__", str(rec))
        if len(sys.executable) < 100 and not any(c.isspace() for c in sys.executable):
            exe.write_text(f"#!{sys.executable}\n{body}")
        else:
            exe.write_text(f'#!/bin/sh\n"exec" "{sys.executable}" "$0" "$@"\n{body}')
        exe.chmod(0o755)
        for name, lines in plans.items():
            (rec / f"plan-{name}").write_text("".join(x + "\n" for x in lines))
        wf = d / "wf.json"
        wf.write_text(json.dumps({
            "format": "noko-local-v1", "id": "t", "entryStepId": "start",
            "nodes": [{"id": "seed", "kind": "literal", "text": f"go {CANARIES[1]}"}, {"id": "ag", "kind": "agent"}],
            "steps": [{"id": "start", "nodeId": "seed"}, {"id": "a", "nodeId": "ag"}],
            "transitions": [{"fromStepId": "start", "target": {"kind": "local", "toStepId": "a"}}],
        }))
        return {"dir": d, "rec": rec, "store": store, "wd": wd, "home": home, "exe": exe, "wf": wf, "id": self.n}

    def base(self, c):
        return ["--store", str(c["store"]), "--run-id", str(c["id"])]

    def grant(self, c, exe=None):
        return ["--max-steps", "5", "--deadline-ms", "60000", "--authorize-launch", "--claude", str(exe or c["exe"]),
                "--workdir", str(c["wd"]), "--home", str(c["home"]), "--model", "m-1"]

    def args(self, c, stall=3, replacements=1, exe=None, monitored=True):
        pair = ["--stall-seconds", str(stall), "--max-replacements", str(replacements)] if monitored else []
        return ["workflow", "run", *self.base(c), *self.grant(c, exe), *pair, str(c["wf"])]

    def spawn(self, args, binary=None, extra=None):
        p = subprocess.Popen([str(binary or self.binary), *args], env={**self.env, **(extra or {})},
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, start_new_session=True)
        processes.append(p)
        return p

    def finish(self, p):
        try:
            out, err = p.communicate(timeout=90)
        except subprocess.TimeoutExpired:
            os.killpg(p.pid, signal.SIGKILL)
            out, err = p.communicate()
            check(False, f"{self.mode}: a process exceeded its bound")
        return p.returncode, out, err

    def cli(self, args, binary=None, extra=None):
        return self.finish(self.spawn(args, binary, extra))

    def read(self, c, store=None):
        r = subprocess.run([str(self.reader), "read", str(store or c["store"]), str(c["id"])],
                           capture_output=True, text=True, timeout=60)
        fields = dict(x.split("=", 1) for x in r.stdout.split() if "=" in x)
        check(r.returncode == 0 and fields.get("leaks") == "0" and fields.get("bad_frees") == "0",
              f"{self.mode}: typed read is clean: {r.stdout} {r.stderr}")
        return fields

    def expect(self, c, label, **want):
        got = self.read(c)
        for key, value in want.items():
            check(got.get(key) == str(value), f"{self.mode} {label}: {key} is {got.get(key)} not {value}")
        return got

    def launches(self, c):
        return len(list(c["rec"].glob("launch-*")))

    def view(self, out):
        try:
            return json.loads(out)
        except ValueError:
            return {}

    def cause(self, out):
        return (self.view(out).get("terminal") or {}).get("cause")

    def files(self, c):
        host = c["store"] / f"h-{c['id']:016x}"
        return host, {f.name: f.read_bytes() for f in host.iterdir()
                      if f.name == "monitor" or f.name.startswith(("i-", "e-"))}

    def scan(self, c, outputs, label):
        blobs = [o.encode() for o in outputs] + list(self.files(c)[1].values())
        for word in CANARIES:
            check(all(word.encode() not in b for b in blobs), f"{self.mode} {label}: {word} leaked")

    def all(self):
        self.replacement()
        self.single_reports()
        self.late_and_silent()
        self.refusals()
        self.crashes()

    def replacement(self):
        c = self.case({
            "1": ["cost 0.25", "mark started", "think", "hang 3.0", "result drained"],
            "2": ["cost 0.5", f"delta {CANARIES[2]}", "effect", "result second"],
        })
        rc, out, err = self.cli(self.args(c, stall=2))
        check(rc == 0 and self.cause(out) == "succeeded", f"{self.mode} replacement: {rc} {err!r} {out}")
        check(self.launches(c) == 2 and len(list(c["rec"].glob("effect-*"))) == 1,
              f"{self.mode} replacement: two launches, one effect")
        for _ in range(2):
            self.expect(c, "replacement", status="Ok", launched=2, pending=0, unreported=0, reported=2,
                        zero=0, units=750000000, complete="true")
        self.scan(c, [out, err], "replacement")
        host, before = self.files(c)
        pairs = sorted(n for n, b in before.items() if n.startswith("e-") and len(b) in PAIR_SIZES)
        if not check(len(pairs) == 2, f"{self.mode} replacement: two paired entries, got {len(pairs)}"):
            return
        for _ in range(2):
            r = subprocess.run([str(self.reader), "history", str(host / "monitor"), str(host / pairs[-1]), str(host)],
                               capture_output=True, text=True, timeout=60)
            check(r.returncode == 0 and "history ok receipts 2 launched 2 units 750000000" in r.stdout,
                  f"{self.mode} reverse replay: {r.stdout} {r.stderr}")
        check(self.files(c)[1] == before and self.launches(c) == 2,
              f"{self.mode} replay keeps selected bytes and launches")
        check(any(n.startswith("e-") and len(b) in SINGLE_SIZES for n, b in before.items()),
              f"{self.mode} replacement: history mixes single and paired entries")
        self.orphans(c, pairs[-1])
        self.damage(c, pairs[0])

    def orphans(self, c, pair):
        # Files that no journal record selects, as an interrupted publication leaves them.
        copy = self.copy_store(c, "orphans")
        host = copy / f"h-{c['id']:016x}"
        for name, data in (("i-" + "0" * 64, b"orphan image"),
                           ("e-ffff-" + "0" * 64, (host / pair).read_bytes())):
            (host / name).write_bytes(data)
            os.chmod(host / name, 0o600)
        got = self.read(c, copy)
        check(got.get("status") == "Ok" and got.get("reported") == "2" and got.get("units") == "750000000",
              f"{self.mode} orphans are not selected: {got}")

    def copy_store(self, c, label):
        copy = c["dir"] / label
        shutil.copytree(c["store"], copy)
        for path in [copy, *copy.rglob("*")]:
            if path.is_dir():
                os.chmod(path, 0o700)
        return copy

    def damage(self, c, pair):
        host_name = f"h-{c['id']:016x}"
        image = None
        data = (c["store"] / host_name / pair).read_bytes()
        image = "i-" + data[-64:-32].hex()

        def flip(path):
            raw = bytearray(path.read_bytes())
            raw[len(raw) // 2] ^= 1
            path.write_bytes(raw)

        def truncate(path):
            path.write_bytes(path.read_bytes()[:-1])

        for label, name, hurt in (("flipped pair", pair, flip), ("short pair", pair, truncate),
                                  ("flipped image", image, flip), ("lost image", image, os.unlink)):
            copy = self.copy_store(c, f"damaged-{label.replace(' ', '-')}")
            hurt(copy / host_name / name)
            got = self.read(c, copy)
            check(got.get("status") == "Corrupt", f"{self.mode} {label}: {got}")

    def single_reports(self):
        for cost, want in (
            ("0.25", dict(reported=1, unreported=0, zero=0, units=250000000, complete="true")),
            ("0", dict(reported=1, unreported=0, zero=1, units=0, complete="true")),
            ("null", dict(reported=0, unreported=1, zero=0, units=0, complete="false")),
            ("absent", dict(reported=0, unreported=1, zero=0, units=0, complete="false")),
        ):
            c = self.case({"default": [f"cost {cost}", "effect", "result ok"]})
            rc, out, err = self.cli(self.args(c))
            check(rc == 0 and self.cause(out) == "succeeded", f"{self.mode} cost {cost}: {rc} {err!r}")
            self.expect(c, f"cost {cost}", status="Ok", launched=1, pending=0, **want)
        # A report that cannot be converted never publishes an unmetered success.
        for cost in ("1e30", "-1"):
            c = self.case({"default": [f"cost {cost}", "result ok"]})
            rc, out, err = self.cli(self.args(c))
            check(rc != 0 and self.cause(out) != "succeeded", f"{self.mode} cost {cost}: {rc} {out}")
            self.expect(c, f"cost {cost}", reported=0, units=0, complete="false")
            check(self.launches(c) == 1, f"{self.mode} cost {cost}: no retry for accounting")

    def late_and_silent(self):
        c = self.case({"default": ["cost 0.25", "mark started", "think", "hang 3.0", "result drained"]})
        rc, out, err = self.cli(self.args(c, stall=2, replacements=0))
        check(self.cause(out) == "timeout", f"{self.mode} late: {self.cause(out)} {err!r}")
        self.expect(c, "late fenced receipt", launched=1, reported=1, units=250000000)
        check(all(r.get("disposition") != "success" or r.get("output", {}).get("size") != str(len("drained"))
                  for r in self.view(out).get("receipts", [])), f"{self.mode} late: fenced output not admitted")
        c = self.case({"default": ["term silent", "mark started", "hang 30"]})
        rc, out, err = self.cli(self.args(c, stall=2, replacements=0))
        check(self.cause(out) == "ambiguous", f"{self.mode} silent: {self.cause(out)} {err!r}")
        self.expect(c, "silent", launched=1, pending=1, reported=0, unreported=0, units=0, complete="false")
        check(not any(n.startswith("e-") and len(b) in PAIR_SIZES for n, b in self.files(c)[1].items()),
              f"{self.mode} silent: no paired entry without a report")

    def refusals(self):
        c = self.case({"default": ["cost 0.25", "result ok"]})
        rc, out, err = self.cli(self.args(c, monitored=False))
        check(rc == 0, f"{self.mode} legacy run: {rc} {err!r}")
        self.expect(c, "legacy", status="Unsupported")
        c = self.case({})
        self.expect(c, "missing run", status="Unavailable")
        rc, out, err = self.cli(self.args(c, exe=c["dir"] / "absent"))
        check(rc != 0 and self.launches(c) == 0, f"{self.mode} denied launch: {rc}")
        self.expect(c, "denied launch", status="Ok", launched=0, reported=0, units=0, complete="false")
        c = self.case({"default": ["mark started", "hang 30"]})
        p = self.spawn(self.args(c, stall=20))
        end = time.monotonic() + 30
        while time.monotonic() < end and not (c["rec"] / "mark-1-started").exists():
            time.sleep(0.01)
        self.cli(["workflow", "cancel", *self.base(c)])
        rc, out, err = self.finish(p)
        check(self.cause(out) != "succeeded", f"{self.mode} cancel: {out}")
        self.expect(c, "cancel", reported=0, units=0, complete="false")

    def crashes(self):
        # Cut after the settlement append. The selected receipt survives.
        # The literal seed step owns the first receipt and dispatch.
        c = self.case({"default": ["cost 0.25", "result ok"]})
        rc, _, err = self.cli(self.args(c), binary=self.driver, extra={"RH_CRASH_POINT": "after_receipt_commit:2"})
        check(rc == 42, f"{self.mode} crash after settlement: {rc} {err!r}")
        self.expect(c, "crash after settlement", launched=1, reported=1, units=250000000)
        # Cut at the successor claim. Only the replaced attempt is charged.
        c = self.case({
            "1": ["cost 0.25", "mark started", "think", "hang 3.0", "result drained"],
            "2": ["cost 0.5", "result second"],
        })
        rc, _, err = self.cli(self.args(c, stall=2), binary=self.driver, extra={"RH_CRASH_POINT": "after_dispatch:3"})
        check(rc == 42, f"{self.mode} crash at successor claim: {rc} {err!r}")
        self.expect(c, "crash at successor claim", launched=1, reported=1, units=250000000)


if __name__ == "__main__":
    main()
