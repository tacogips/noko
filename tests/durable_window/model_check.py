#!/usr/bin/env python3
"""Model and production replay gate for the durable sliding window kernel.

Run from anywhere with the pinned mise environment, in the foreground, to exit:

    mise exec -- python3 -B tests/durable_window/model_check.py

Every stage runs to a terminal status. A missing tool, trace, witness or
prerequisite is a failure and never a skip. The first failed stage stops the
gate with exit 1. Only a complete run exits 0.

Evidence labels used in the log
  model        facts about odin/runstate/window.qnt only (typecheck, invariant
               runs, named witnesses and seeded random traces).
  production   facts about the real kernel (runstate.window_apply, window_fold,
               window_next over the flowrun window decisions) driven from the
               external consumer tests/durable_window/replay through the public
               names only, after every step of every trace.
This gate does not exercise prepare, the runstore image, runhost consume_start,
the driver or the CLI. Those stages do not exist yet and are not claimed.

Stages
  tools        pinned quint (standalone), raven, odin, source files
  baseline     hashes of the protected production, model and design files
  deps         runstate keeps its boundary, the consumer imports only the
               allowed public packages and uses only public production names
  model        quint check, typecheck, seeded invariant runs, named witnesses
               exported as ITF, seeded random ITF traces for two seeds
  replay       debug and optimized replay of every directed, random and
               retained regression trace, with positive coverage of replies,
               decisions, causes, rights and restarts
  negative     tampered expectations and malformed traces are rejected
  mutants      eight one-edit mutants of production sources in an isolated copy,
               each replayed against its witness with the exact failing step,
               action and first mismatching field, bracketed by clean baselines
  consumer     an external package compiles against the public API and fails
               on a private kernel helper
  after        deps and hashes again, the real sources are unchanged

Seeds are retained below. Minimized failing traces are checked in under
tests/durable_window/regressions/*.itf.json and replayed on every run.
Scratch lives under the active Raven run directory or .raven/noko-durable-window.
Child processes get a private run directory from scripts/odin_paths.py as TMPDIR,
TMP and TEMP, which this script alone removes. No network, provider, credential
or user data.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
RUNSTATE = ROOT / "odin" / "runstate"
FLOWRUN = ROOT / "odin" / "flowrun"
FLOWCORE = ROOT / "odin" / "flowcore"
MODEL = RUNSTATE / "window.qnt"
KERNEL = RUNSTATE / "window.odin"
REPLAY = HERE / "replay"
STRICT_PROOF = HERE / "StrictClock.lean"
AUDIT = (r"axiom audit ok: .*\([0-9]+ declarations, [1-9][0-9]* theorems?, "
         r"only propext/Classical.choice/Quot.sound\)")
CLOCK_MODEL = HERE / "clock.qnt"
CLOCK_REPLAY = HERE / "clock_replay"
CLOCK_WITNESSES = ["justBeforeTest", "equalityTest", "regressionTest", "lossTest", "cancelTieTest", "recoveryTest"]
CANCEL_FIRST = "\tif sample.cancel {return {priority = .Cancelled}}\n"
# name, source under odin, edits, witness that diverges at step 1
CLOCK_MUTANTS = [
    ("inclusive-deadline", "flowcore/machine.odin",
     [("if elapsed >= budget {", "if elapsed > budget {")], "equalityTest"),
    ("reversed-priority", "runstate/admission.odin",
     [(CANCEL_FIRST, ""), ("{return {priority = .Timeout}}\n", "{return {priority = .Timeout}}\n" + CANCEL_FIRST)],
     "cancelTieTest"),
]
REGRESSIONS = HERE / "regressions"
DEPS = ROOT / ".agents" / "skills" / "odin-package-design" / "scripts" / "deps.py"
sys.path.insert(0, str(ROOT / "scripts"))
sys.path.insert(0, str(ROOT / "odin" / "runhost"))
from odin_paths import build_dir  # noqa: E402
from scratch import active_run  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
from quint_version import pinned_quint_version  # noqa: E402

SEEDS = (12345, 20260)
RANDOM_TRACES = 300
RANDOM_STEPS = 60
RUN_SAMPLES = 2000
RUN_STEPS = 40
WITNESSES = [
    "emptyTest", "refillTest", "reverseTest", "capacityOneTest", "forgedIssueTest", "staleTest",
    "crashCutsTest", "takeoverTest", "budgetExactTest", "budgetShortTest", "budgetEmptyTest",
    "budgetEmptyShortTest", "failureDrainTest", "cancelTieTest", "cancelFinalRaceTest",
    "cancelAfterClaimTest", "doubleJoinTest", "limitTest",
    "stoppedReservedNoStartTest", "failedReservedNoStartTest",
]
PROTECTED = [
    "odin/runstate/window.odin", "odin/runstate/window_test.odin", "odin/runstate/window.qnt",
    "odin/flowcore/window.odin", "tests/durable_window/replay/main.odin",
    "odin/flowcore/machine.odin", "odin/runstate/admission.odin", "tests/durable_window/clock.qnt",
    "tests/durable_window/clock_replay/main.odin", "tests/durable_window/StrictClock.lean",
    "docs/migration/noko-window-durable.md",
]
PUBLIC_IMPORTS = {
    "core:fmt", "core:mem", "core:os", "core:strings", "../../../vendor/raven/quint-odin",
    "../../../odin/flowrun", "../../../odin/runstate",
}
# Every reply of every operation must occur in the directed witnesses.
DIRECTED_PAIRS = [
    ("open", "Applied"), ("open", "Rejected"), ("issue", "Applied"), ("issue", "Rejected"),
    ("dispatch", "Applied"), ("dispatch", "Rejected"), ("settle", "Applied"), ("settle", "Rejected"),
    ("claim", "Applied"), ("claim", "Rejected"), ("stop", "Applied"), ("stop", "Rejected"),
    ("restart", "Restarted"),
]
DIRECTED_DECISIONS = {"Open_Window", "Issue", "Replace", "Ambiguous", "Claim_Join", "Join_Claimed", "Stopped"}
DIRECTED_CAUSES = {"failed", "cancelled", "limit"}
RANDOM_PAIRS = [
    ("open", "Applied"), ("issue", "Applied"), ("dispatch", "Applied"), ("settle", "Applied"),
    ("settle", "Rejected"), ("claim", "Applied"), ("stop", "Applied"), ("restart", "Restarted"),
]

# name, edits as (file under odin, old, new), witness, predicate picking the
# intended step on the clean trace, first mismatching field at that step.
# The conflict each one models is named in the first column.
MUTANTS = [
    ("batch-wait",
     [("flowcore/window.odin", "if w.live >= w.c { return {}, 0, .Full }", "if w.live > 0 { return {}, 0, .Full }")],
     "refillTest",
     lambda s: s["inp"]["op"] == "issue" and s["rep"] == "Applied" and s["st"]["next"] == 2,
     "reply"),
    ("double-charge",
     [("runstate/window.odin",
       "if fc.window_start(w, e.slot, e.ticket) != .Authorized {return .Rejected}",
       "if fc.window_start(w, e.slot, e.ticket) != .Authorized {return .Rejected}\n\t\tc.used += 1")],
     "refillTest",
     lambda s: s["inp"]["op"] == "dispatch" and s["rep"] == "Applied",
     "used"),
    ("stale-owner-acceptance",
     [("runstate/window.odin", "\t\tcase .Ignored:\n\t\t\treturn .Rejected\n", "\t\tcase .Ignored:\n")],
     "staleTest",
     lambda s: s["inp"]["op"] == "settle" and s["rep"] == "Rejected",
     "reply"),
    ("start-before-confirmation",
     [("flowcore/window.odin",
       "w.slots[i] = Window_Slot{busy = true, ticket = t}",
       "w.slots[i] = Window_Slot{busy = true, started = true, ticket = t}")],
     "refillTest",
     lambda s: s["inp"]["op"] == "issue" and s["rep"] == "Applied",
     "nxt"),
    ("repeat-after-crash",
     [("runstate/window.odin", "if started > 0 {return .Ambiguous}", "if started > 0 {return .Replace}")],
     "crashCutsTest",
     lambda s: s["st"]["nxt"] == "Ambiguous",
     "nxt"),
    ("completion-order-publication",
     [("flowcore/window.odin", "word, bit := idx / 64, idx % 64", "word, bit := w.done / 64, w.done % 64")],
     "reverseTest",
     lambda s: s["inp"]["op"] == "settle" and s["rep"] == "Applied" and s["inp"]["tk"]["item"] == 1,
     "reply"),
    ("double-join",
     [("runstate/window.odin",
       "if r != .Claimed || t != e.ticket {return .Rejected}",
       "if (r != .Claimed || t != e.ticket) && !(w.joined && r == .Not_Ready) {return .Rejected}")],
     "doubleJoinTest",
     lambda s: s["inp"]["op"] == "claim" and s["rep"] == "Rejected",
     "reply"),
    ("ignored-cancel",
     [("runstate/window.odin", "\t\tfc.window_stop(w, e.cause)\n",
       "\t\tif e.cause != .Cancelled {fc.window_stop(w, e.cause)}\n")],
     "cancelTieTest",
     lambda s: s["inp"]["op"] == "stop" and s["rep"] == "Applied",
     "nxt"),
]


class Failure(Exception):
    pass


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


def value(v):
    """Plain Python value of an ITF value."""
    if isinstance(v, dict):
        keys = set(v)
        if keys == {"#bigint"}:
            return int(v["#bigint"])
        if keys == {"#map"}:
            return {value(k): value(x) for k, x in v["#map"]}
        if keys == {"#tup"}:
            return [value(x) for x in v["#tup"]]
        if keys == {"#set"}:
            return [value(x) for x in v["#set"]]
        return {k: value(x) for k, x in v.items()}
    if isinstance(v, list):
        return [value(x) for x in v]
    return v


def states(path):
    return [value(s) for s in json.loads(Path(path).read_text())["states"]]


class Gate:
    def __init__(self):
        scratch = active_run() or (ROOT / ".raven" / "noko-durable-window")
        scratch.mkdir(parents=True, exist_ok=True)
        self.work = Path(tempfile.mkdtemp(prefix="check.", dir=scratch))
        self.tmp_root = build_dir(ROOT)  # resolved before anything touches HOME
        self.run_dir = Path(tempfile.mkdtemp(prefix="run.", dir=self.tmp_root))
        self.env = dict(os.environ, TMPDIR=str(self.run_dir), TMP=str(self.run_dir), TEMP=str(self.run_dir))
        self.records = []
        self.count = 0
        self.quint = None
        self.hashes = {}
        self.directed = {}
        self.random = []
        self.regressions = []

    def cleanup(self):
        shutil.rmtree(self.run_dir, ignore_errors=True)

    # -- plumbing -------------------------------------------------------------

    def cmd(self, name, argv, *, expect=0, timeout=3600, env=None):
        """Run one foreground command to exit. Returns its combined output."""
        self.count += 1
        log = self.work / f"{self.count:03d}-{name}.log"
        text = " ".join(str(a) for a in argv)
        started = time.monotonic()
        try:
            proc = subprocess.run([str(a) for a in argv], cwd=ROOT, env=env or self.env, timeout=timeout,
                                  stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            status, out = proc.returncode, proc.stdout.decode("utf-8", "replace")
        except subprocess.TimeoutExpired as e:
            status, out = 124, (e.stdout or b"").decode("utf-8", "replace") + "\nTIMED OUT (not a pass)\n"
        except OSError as e:
            status, out = 127, f"cannot run: {e.__class__.__name__}\n"
        log.write_text(f"$ {text}\n{out}\nexit {status} after {time.monotonic() - started:.1f}s\n")
        good = status == expect
        self.records.append((name, text, status, log, good))
        print(f"  [{'ok' if good else 'FAIL'}] {text} -> exit {status} ({log})", flush=True)
        if not good:
            raise Failure(f"{name}: exit {status}, wanted {expect}; log {log}\n{out[-1500:]}")
        return out

    def ok(self, what):
        self.count += 1
        log = self.work / f"{self.count:03d}-note.log"
        log.write_text(what + "\n")
        self.records.append(("note", what, 0, log, True))
        print(f"  [ok] {what}", flush=True)

    def need(self, condition, what):
        if not condition:
            raise Failure(what)

    def stage(self, name):
        print(f"== {name}", flush=True)

    # -- stages ---------------------------------------------------------------

    def find_quint(self):
        version = pinned_quint_version(ROOT)
        magics = {b"\xcf\xfa\xed\xfe", b"\xfe\xed\xfa\xcf", b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca"}
        for entry in self.env.get("PATH", "").split(os.pathsep):
            path = Path(entry) / "quint"
            if not (path.is_file() and os.access(path, os.X_OK)):
                continue
            real = path.resolve()
            try:
                with open(real, "rb") as handle:
                    head = handle.read(4)
            except OSError:
                continue
            if head not in magics:
                continue  # a script or shim, possibly Node
            try:
                result = subprocess.run([str(real), "--version"], capture_output=True, text=True, timeout=60)
            except (OSError, subprocess.TimeoutExpired):
                continue
            if result.returncode == 0 and result.stdout.strip() == version:
                return real
        return None

    def stage_tools(self):
        self.stage("tools")
        self.quint = self.find_quint()
        self.need(self.quint is not None, "no standalone quint on PATH matching mise.toml (a missing tool is a failure)")
        self.env["PATH"] = str(self.quint.parent) + os.pathsep + self.env.get("PATH", "")
        raven = ROOT / ".raven" / "raven"
        self.need(raven.is_file() and os.access(raven, os.X_OK), f"missing pinned {raven}")
        for path in (MODEL, KERNEL, FLOWCORE / "window.odin", REPLAY / "main.odin", DEPS):
            self.need(path.is_file(), f"missing prerequisite {path}")
        self.cmd("odin-version", ["odin", "version"])
        self.cmd("quint-version", [self.quint, "--version"])

    def baseline(self):
        return {rel: sha256(ROOT / rel) for rel in PROTECTED}

    def stage_deps(self, label):
        self.stage(f"deps {label}")
        py = sys.executable
        self.cmd(f"deps-runstate-{label}", [py, "-B", DEPS, "odin/runstate", "--require", "odin/flowcore",
                                            "--forbid", "odin/flowrun", "--forbid", "odin/adapter",
                                            "--forbid", "odin/flowapi", "--forbid", "odin/cmd",
                                            "--forbid", "odin/runstore", "--forbid", "odin/runhost",
                                            "--forbid", "vendor/raven"])
        self.cmd(f"deps-consumer-{label}", [py, "-B", DEPS, "tests/durable_window/replay", "--require", "odin/runstate",
                                            "--require", "odin/flowrun", "--require", "vendor/raven/quint-odin",
                                            "--forbid", "odin/flowapi", "--forbid", "odin/cmd",
                                            "--forbid", "odin/runstore", "--forbid", "odin/runhost"])

    def stage_sources(self):
        self.stage("sources")
        main = (REPLAY / "main.odin").read_text()
        imports = set(re.findall(r'^import\s+(?:\w+\s+)?"([^"]+)"', main, re.M))
        self.need(imports == PUBLIC_IMPORTS, f"consumer imports {sorted(imports)} != {sorted(PUBLIC_IMPORTS)}")
        # Every production name the consumer uses must be a public declaration.
        for alias, pkg in (("fr", FLOWRUN), ("rs", RUNSTATE)):
            names = set(re.findall(rf"\b{alias}\.([A-Za-z_]\w*)", main))
            self.need(names, f"the consumer uses no {alias} names")
            sources = [p for p in sorted(pkg.glob("*.odin")) if not p.name.endswith("_test.odin")]
            for name in sorted(names):
                declared = False
                for path in sources:
                    lines = path.read_text().splitlines()
                    for i, line in enumerate(lines):
                        if re.match(rf"{name}\s*::", line):
                            declared = True
                            before = lines[i - 1] if i else ""
                            self.need("@(private" not in before, f"{alias}.{name} is private")
                self.need(declared, f"{alias}.{name} has no declaration")
            self.ok(f"production evidence: the consumer uses {len(names)} public {alias} names")

    def stage_model(self):
        self.stage("model")
        raven = ROOT / ".raven" / "raven"
        self.cmd("quint-check", [raven, "quint", "check", MODEL])
        self.cmd("quint-typecheck", [self.quint, "typecheck", MODEL])
        self.cmd("quint-run-safe", [self.quint, "run", MODEL, "--main=window", "--invariant=safe",
                                    f"--max-samples={RUN_SAMPLES}", f"--max-steps={RUN_STEPS}", "--seed=12345",
                                    "--backend", "rust", "--verbosity=1"])
        out = self.work / "directed"
        out.mkdir()
        self.cmd("quint-test", [self.quint, "test", MODEL, "--main=window", "--match", "Test$", "--backend", "rust",
                                "--seed=12345", "--out-itf", f"{out}/{{test}}.itf.json"])
        found = {p.name[: -len(".itf.json")]: p for p in out.glob("*.itf.json")}
        self.need(sorted(found) == sorted(WITNESSES), f"witness traces {sorted(found)} != {sorted(WITNESSES)}")
        for name, path in found.items():
            self.need(len(states(path)) >= 2, f"witness {name} has fewer than two states")
        self.directed = found
        self.ok(f"model evidence: {len(found)} named witnesses exported as ITF")
        for seed in SEEDS:
            text = self.cmd(f"simulate-{seed}", [raven, "quint", "simulate", MODEL, "safe", RANDOM_TRACES,
                                                  RANDOM_STEPS, seed])
            match = re.search(r"^ITF directory (\S+)", text, re.M)
            self.need(match is not None, f"no ITF directory for seed {seed}")
            directory = ROOT / match.group(1)
            traces = sorted(directory.glob("*.itf.json"))
            self.need(len(traces) == RANDOM_TRACES, f"seed {seed}: {len(traces)} traces, wanted {RANDOM_TRACES}")
            for path in traces:
                self.need(len(states(path)) >= 2, f"seed {seed}: {path.name} has fewer than two states")
            self.random.append((seed, traces))
        self.regressions = sorted(REGRESSIONS.glob("*.itf.json")) if REGRESSIONS.is_dir() else []
        self.ok(f"model evidence: {len(SEEDS)} seeds x {RANDOM_TRACES} random traces x up to {RANDOM_STEPS} steps, "
                f"{len(self.regressions)} retained regression traces")

    def build(self, name, source, mode, out_dir):
        exe = Path(out_dir) / name
        flags = ["-debug"] if mode == "debug" else [check_modes.tool()]
        self.cmd(f"build-{name}", ["odin", "build", source, "-vet", "-vet-packages:main,flowrun,flowcore,runstate", *flags,
                                   f"-out:{exe}"])
        return exe

    def clean_line(self, count):
        return f"Replayed {count} traces (window) leaks=0 bad_frees=0"

    def stage_replay(self):
        self.stage("replay")
        for mode in check_modes.select(("debug", "speed")):
            exe = self.build(f"replay-{mode}", REPLAY, mode, self.work)
            groups = [("directed", list(self.directed.values()))]
            groups += [(f"random-{seed}", traces) for seed, traces in self.random]
            if self.regressions:
                groups.append(("regressions", self.regressions))
            for label, traces in groups:
                out = self.cmd(f"replay-{mode}-{label}", [exe, *traces])
                self.need(out.splitlines().count(self.clean_line(len(traces))) == 1,
                          f"missing clean replay line for {label} in {mode}")
        self.ok("production evidence: every step of every trace matched the real kernel in debug and speed")
        self.coverage()

    def coverage(self):
        pairs, decisions, causes = set(), set(), set()
        rights = starts = acq = 0
        for path in self.directed.values():
            for s in states(path):
                pairs.add((s["inp"]["op"], s["rep"]))
                decisions.add(s["st"]["nxt"])
                if s["st"]["cause"]:
                    causes.add(s["st"]["cause"])
                rights = max(rights, sum(1 for v in s["st"]["slots"].values() if v["right"]))
                starts = max(starts, max(s["st"]["starts"].values()))
                acq = max(acq, s["st"]["acq"])
        self.need(not [p for p in DIRECTED_PAIRS if p not in pairs],
                  f"directed witnesses miss {[p for p in DIRECTED_PAIRS if p not in pairs]}")
        self.need(DIRECTED_DECISIONS <= decisions, f"directed decisions miss {sorted(DIRECTED_DECISIONS - decisions)}")
        self.need(DIRECTED_CAUSES <= causes, f"directed causes miss {sorted(DIRECTED_CAUSES - causes)}")
        self.need(rights == 2 and starts == 1 and acq >= 2, f"rights {rights}, starts {starts}, acquisitions {acq}")
        seen = set()
        for _, traces in self.random:
            for path in traces:
                for s in states(path):
                    seen.add((s["inp"]["op"], s["rep"]))
        missing = [p for p in RANDOM_PAIRS if p not in seen]
        self.need(not missing, f"random traces miss {missing}")
        self.ok(f"model evidence: directed pairs {len(pairs)}, decisions {sorted(decisions)}, causes {sorted(causes)}, "
                f"random pairs {len(seen)}")

    def replay_doc(self, name, doc=None, raw=None, code=1):
        path = self.work / name
        path.write_text(raw if raw is not None else json.dumps(doc))
        out = self.cmd(f"negative-{name}", [self.exe["debug"], path], expect=code)
        return path, out

    def stage_negative(self):
        self.stage("negative")
        self.exe = {"debug": self.work / "replay-debug"}
        source = self.directed["refillTest"]
        base = json.loads(Path(source).read_text())

        def doc():
            return json.loads(json.dumps(base))

        # The unmodified copy passes, so each rejection below comes from its edit.
        clean = self.work / "clean-copy.itf.json"
        clean.write_text(json.dumps(doc()))
        out = self.cmd("negative-clean-control", [self.exe["debug"], clean])
        self.need(self.clean_line(1) in out.splitlines(), "unclean negative control")

        def first(pick):
            for k, s in enumerate(states(source)):
                if pick(s):
                    return k
            raise Failure("no row for the tamper")

        def tamper(label, edit, field):
            d = doc()
            edit(d["states"], first(lambda s: s["inp"]["op"] == "dispatch" and s["rep"] == "Applied"))
            _, out = self.replay_doc(f"{label}.itf.json", doc=d)
            self.need(re.search(rf"^\s*field {field}:", out, re.M), f"{label}: wanted a {field} mismatch\n{out[-600:]}")

        def reply(rows, k):
            rows[k]["rep"] = "Rejected"

        def used(rows, k):
            rows[k]["st"]["used"] = {"#bigint": str(int(rows[k]["st"]["used"]["#bigint"]) + 1)}

        def decision(rows, k):
            rows[k]["st"]["nxt"] = "Issue"

        tamper("reply", reply, "reply")
        tamper("used", used, "used")
        tamper("nxt", decision, "nxt")
        d = doc()
        d["states"][2]["inp"]["op"] = "teleport"
        _, out = self.replay_doc("op.itf.json", doc=d)
        self.need("kind DECODE" in out and "unknown op" in out, "an unknown operation must be a decode fault")
        d = doc()
        del d["states"][2]["inp"]["escaped"]
        _, out = self.replay_doc("field.itf.json", doc=d)
        self.need("kind DECODE" in out, "a missing field must be a decode fault")
        _, out = self.replay_doc("truncated.itf.json", raw=Path(source).read_text()[:200])
        self.need("kind PARSE" in out, "a truncated trace must be a parse fault")
        self.ok("production evidence: tampered replies, credits, decisions and malformed rows are rejected")

    def stage_strict_proof(self):
        self.stage("strict clock proof")
        code = re.sub(r"--.*$", "", STRICT_PROOF.read_text(), flags=re.M)
        self.need(not re.search(r"\b(sorry|admit|axiom|unsafe|native_decide)\b", code),
                  "StrictClock.lean has an unproved or extra axiom")
        out = self.cmd("strict-clock-lean", [ROOT / ".raven" / "raven", "lean", "prove", STRICT_PROOF],
                       env=dict(self.env, RAVEN_LEAN_SRC=str(ROOT)))
        self.need(re.search(AUDIT, out), "no successful axiom audit line in the StrictClock.lean proof log")

    def stage_clock(self, faults):
        """Clock priority witnesses replayed through public runstate.decide_priority."""
        self.stage("clock priority")
        imports = set(re.findall(r'^import\s+(?:\w+\s+)?"([^"]+)"', (CLOCK_REPLAY / "main.odin").read_text(), re.M))
        self.need(imports <= PUBLIC_IMPORTS, f"clock consumer imports {sorted(imports - PUBLIC_IMPORTS)}")
        self.cmd("deps-clock-consumer", [sys.executable, "-B", DEPS, "tests/durable_window/clock_replay",
                                         "--require", "odin/runstate", "--forbid", "odin/runstore",
                                         "--forbid", "odin/runhost", "--forbid", "odin/cmd"])
        self.cmd("clock-typecheck", [self.quint, "typecheck", CLOCK_MODEL])
        self.cmd("clock-run-safe", [self.quint, "run", CLOCK_MODEL, "--main=clock", "--invariant=safe",
                                    f"--max-samples={RUN_SAMPLES}", f"--max-steps={RUN_STEPS}", "--seed=12345",
                                    "--backend", "rust", "--verbosity=1"])
        out = self.work / "clock-directed"
        out.mkdir()
        self.cmd("clock-test", [self.quint, "test", CLOCK_MODEL, "--main=clock", "--match", "Test$",
                                "--backend", "rust", "--seed=12345", "--out-itf", f"{out}/{{test}}.itf.json"])
        found = {p.name[: -len(".itf.json")]: p for p in out.glob("*.itf.json")}
        self.need(sorted(found) == sorted(CLOCK_WITNESSES), f"clock traces {sorted(found)} != {sorted(CLOCK_WITNESSES)}")
        clean = f"Replayed {len(found)} traces (clock) leaks=0 bad_frees=0"
        for mode in check_modes.select(("debug", "speed")):
            exe = self.build(f"clock-{mode}", CLOCK_REPLAY, mode, self.work)
            text = self.cmd(f"clock-{mode}-replay", [exe, *found.values()])
            self.need(text.splitlines().count(clean) == 1, f"missing clean clock replay line in {mode}")
        for name, rel, edits, witness in CLOCK_MUTANTS if faults else ():
            stage = self.work / f"clock-{name}"
            shutil.copytree(ROOT / "odin", stage / "odin",
                            ignore=shutil.ignore_patterns("*_test.odin", ".raven", "*.log"))
            (stage / "vendor").symlink_to(ROOT / "vendor", target_is_directory=True)
            shutil.copytree(CLOCK_REPLAY, stage / "tests" / "durable_window" / "clock_replay")
            target = stage / "odin" / rel
            for old, new in edits:
                text = target.read_text()
                self.need(text.count(old) == 1, f"{name}: invalid mutation site {old!r} in {rel}")
                target.write_text(text.replace(old, new))
            # A mutant that does not compile fails the build command and never counts as a kill.
            exe = self.build(f"clock-mutant-{name}", stage / "tests" / "durable_window" / "clock_replay",
                             "debug", self.work)
            output = self.cmd(f"clock-mutant-{name}-replay", [exe, found[witness]], expect=1)
            lines, _, names = self.parse_failure(output)
            header = f"{found[witness]} step 1 action sample kind STATE_MISMATCH"
            self.need(lines[:1] == [header] and names[:1] == ["priority"],
                      f"{name}: wanted '{header}' on priority, got {lines[:1]} {names[:1]}")
            self.ok(f"production evidence: {name} diverges at step 1 of {witness}")

    def make_stage(self):
        stage = self.work / "stage"
        stage.mkdir()
        shutil.copytree(ROOT / "odin", stage / "odin",
                        ignore=shutil.ignore_patterns("*_test.odin", ".raven", "*.log"))
        (stage / "vendor").symlink_to(ROOT / "vendor", target_is_directory=True)
        if (ROOT / "examples").is_dir():
            (stage / "examples").symlink_to(ROOT / "examples", target_is_directory=True)
        shutil.copytree(REPLAY, stage / "tests" / "durable_window" / "replay")
        return stage

    def parse_failure(self, out):
        lines = out.splitlines()
        fields = [x.strip() for x in lines if x.strip().startswith("field ")]
        names = [re.match(r"field (\w+):", x).group(1) for x in fields]
        return lines, fields, names

    def stage_mutants(self, stage):
        self.stage("mutants")
        entry = stage / "tests" / "durable_window" / "replay"
        clean = self.build("mutant-clean", entry, "debug", self.work)
        self.cmd("mutant-clean-selfcheck", [clean, *self.directed.values()])
        for name, edits, witness, pick, primary in MUTANTS:
            trace = self.directed[witness]
            rows = states(trace)
            hits = [k for k, s in enumerate(rows) if pick(s)]
            self.need(hits, f"{name}: no intended step in {witness}")
            step = hits[0]
            out = self.cmd(f"mutant-{name}-before", [clean, trace])
            self.need(self.clean_line(1) in out.splitlines(), f"{name}: unclean baseline")
            originals = {}
            try:
                for rel, old, new in edits:
                    path = stage / "odin" / rel
                    text = originals.setdefault(path, path.read_text())
                    self.need(text.count(old) == 1, f"{name}: invalid mutation site {old!r} in {rel}")
                    path.write_text(path.read_text().replace(old, new))
                exe = self.build(f"mutant-{name}", entry, "debug", self.work)
                output = self.cmd(f"mutant-{name}-replay", [exe, trace], expect=1)
            finally:
                for path, text in originals.items():
                    path.write_text(text)
            for path, text in originals.items():
                real = ROOT / "odin" / path.relative_to(stage / "odin")
                self.need(path.read_bytes() == real.read_bytes(), f"{name}: staged source did not restore")
            lines, fields, names = self.parse_failure(output)
            header = f"{trace} step {step} action {rows[step]['inp']['op']} kind STATE_MISMATCH"
            self.need(lines[:1] == [header], f"{name}: wanted '{header}', got {lines[:1]}")
            self.need(names[:1] == [primary], f"{name}: wanted first field '{primary}', got {names[:1]}")
            self.need("memory error" not in output, f"{name}: leaked or freed badly")
            self.ok(f"production evidence: {name} diverges at step {step} of {witness}, first field {primary}, "
                    f"fields {names}")
        restored = self.build("mutant-restored", entry, "debug", self.work)
        self.cmd("mutant-restored-replay", [restored, *self.directed.values()])

    def stage_consumer(self, stage):
        self.stage("consumer")
        base = stage / "tests" / "durable_window"
        good = base / "probe_ok"
        good.mkdir()
        (good / "main.odin").write_text('''package main

import fr "../../../odin/flowrun"
import rs "../../../odin/runstate"

main :: proc() {
	c := rs.window_cursor_init(1, 1, 8)
	events := [?]rs.Window_Event{
		{op = .Open, n = 0, c = 1, worker = 5, join = 6},
		{op = .Claim, ticket = fr.Ticket{run_id = 7, serial = 2, step = 6, wave = 1, item = 0}},
	}
	applied, ok := rs.window_fold(&c, 7, events[:])
	if !ok || applied != 2 || rs.window_next(&c) != .Join_Claimed || !fr.window_invariant(&c.window) {
		return
	}
}
''')
        self.cmd("consumer-public", ["odin", "check", good, "-vet"])
        bad = base / "probe_private"
        bad.mkdir()
        (bad / "main.odin").write_text('''package main

import fc "../../../odin/flowcore"

main :: proc() {
	w: fc.Window
	fc.window_release(&w, 0)
}
''')
        out = self.cmd("consumer-private", ["odin", "check", bad, "-vet"], expect=1)
        self.need("window_release" in out, "the private probe failed for another reason")

    # -- driver ---------------------------------------------------------------

    def go(self):
        faults = fault_controls.wanted("verify:durable-window", [
            *((f"{name} edit {index}", ROOT / "odin" / file, old)
              for name, edits, *_ in MUTANTS for index, (file, old, _) in enumerate(edits, 1)),
            *((f"clock {name} edit {index}", ROOT / "odin" / file, old)
              for name, file, edits, _ in CLOCK_MUTANTS for index, (old, _) in enumerate(edits, 1)),
        ])
        self.stage_tools()
        self.hashes = self.baseline()
        self.stage_deps("before")
        self.stage_sources()
        self.stage_model()
        self.stage_replay()
        self.stage_negative()
        stage = self.make_stage()
        if faults:
            self.stage_mutants(stage)
        self.stage_consumer(stage)
        self.stage_strict_proof()
        self.stage_clock(faults)
        self.stage("after")
        self.need(self.baseline() == self.hashes, "a protected file changed during the gate")
        self.stage_deps("after")

    def summary(self, error):
        lines = [f"{'PASS' if ok else 'FAIL'} {name}: {text} -> exit {status} log {log}"
                 for name, text, status, log, ok in self.records]
        failed = sum(1 for r in self.records if not r[4])
        lines.append(f"seeds {SEEDS}; work {self.work}")
        if error:
            lines.append(f"GATE FAILED: {error}")
        lines.append(f"{len(self.records) - failed} passed, {failed} failed")
        text = "\n".join(lines) + "\n"
        (self.work / "summary.log").write_text(text)
        print("\n" + text, end="")
        print(f"summary: {self.work / 'summary.log'}")


def main():
    gate = Gate()
    error = None
    try:
        gate.go()
    except Failure as e:
        error = str(e)
    finally:
        gate.cleanup()
    gate.summary(error)
    return 1 if error else 0


if __name__ == "__main__":
    sys.exit(main())
