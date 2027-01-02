#!/usr/bin/env python3
"""Gate for the sliding fanout window replay (docs/migration/noko-fanout-window.md).

Run from anywhere with the pinned mise environment, foreground, to exit:

    mise exec -- python3 -B odin/flowrun/window_replay/check.py

Every stage runs to a terminal status. A missing tool, fixture, witness or
proof is a failure and never a skip. The first failed stage stops the gate with
exit 1. Only a complete run exits 0, and it makes no claim beyond the replay,
proof and model checks listed here. CLI process acceptance, flowplan, local and
planhost suites are owned by their own gate commands.

Stages
  tools        pinned quint (standalone), raven, odin, source files
  baseline     hashes of the protected design, model, proof and production files
  deps         flowplan stays free of flowrun, the kernel has no imports,
               the replay package imports only public flowrun names
  proof        compiled Window.lean with axiom audit and no sorry or admit
  model        quint check, 2000 seeded random runs of `safe`, 15 named witnesses
               exported as ITF, seeded random ITF traces for two seeds
  replay       debug and optimized replay of every directed and random trace,
               positive coverage of every reply and the stale, cancelled,
               drained and joined slot families
  negative     malformed traces and tampered expectations are rejected
  mutants      six one-edit mutants of window.odin in an isolated source copy,
               each replayed against its witness with the exact failing step,
               action and mismatching fields, bracketed by clean baselines
  consumer     an external package compiles against the public API and fails
               on a private kernel helper
  after        deps and hashes again, the real sources are unchanged

Scratch lives under .raven/noko-window-replay/check.XXXX. Child processes get a
private run directory from scripts/odin_paths.py as TMPDIR, TMP and TEMP, which
this script alone removes. No network, provider, credential or user data.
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
ROOT = HERE.parents[2]
PKG = ROOT / "odin" / "flowrun"
MODEL = PKG / "window.qnt"
PROOF = PKG / "proofs" / "Window.lean"
# The pure kernel. flowrun re-exports its names, which the replay uses.
CORE = ROOT / "odin" / "flowcore"
KERNEL = CORE / "window.odin"
REPLAY = PKG / "window_replay"
DEPS = ROOT / ".agents" / "skills" / "odin-package-design" / "scripts" / "deps.py"
sys.path.insert(0, str(ROOT / "scripts"))
from odin_paths import build_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[3] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
from quint_version import pinned_quint_version  # noqa: E402

SEEDS = (12345, 20260)
RANDOM_TRACES = 300
RANDOM_STEPS = 60
RUN_SAMPLES = 2000
RUN_STEPS = 40
WITNESSES = [
    "emptyJoinTest", "refillTest", "completionOrderTest", "capacityOneTest", "staleTest",
    "priorWaveTest", "budgetExactTest", "budgetShortTest", "budgetEmptyTest",
    "budgetEmptyShortTest", "failureDrainTest", "cancelFinalRaceTest", "cancelAfterClaimTest",
    "refusedStartTest", "limitTest",
]
PROTECTED = [
    "odin/flowcore/window.odin", "odin/flowrun/window.qnt", "odin/flowrun/proofs/Window.lean",
    "odin/flowrun/window_run.odin", "odin/flowcore/window_set.odin", "odin/flowcore/window_test.odin",
    "odin/flowcore/window_invariant_test.odin", "odin/flowrun/window_run_test.odin",
    "docs/migration/noko-fanout-window.md",
]
# Every reply of every action must occur in the directed witnesses.
DIRECTED_PAIRS = [
    ("source", "Source"), ("open", "Opened"), ("open", "Step_Limit"), ("issue", "Issued"),
    ("issue", "Full"), ("issue", "Exhausted"), ("issue", "Stopped"), ("start", "Authorized"),
    ("start", "Duplicate"), ("start", "Unknown"), ("settle", "Committed"), ("settle", "Ignored"),
    ("settle", "Failed"), ("settle", "Drained"), ("settle", "Limit"), ("claim", "Claimed"),
    ("claim", "Not_Ready"), ("close", "Closed"), ("close", "Busy"), ("stop", "Stopped"),
    ("stop", "Noop"), ("refuse", "Refused"),
]
RANDOM_PAIRS = [
    ("open", "Opened"), ("issue", "Issued"), ("start", "Authorized"), ("settle", "Committed"),
    ("settle", "Ignored"), ("claim", "Claimed"), ("close", "Closed"), ("stop", "Stopped"),
]

# name, window.odin edit list, witness, predicate on the clean trace that picks the
# intended step, mismatching fields in report order, first mismatch line
MUTANTS = [
    ("batch-waiting",
     [("if w.live >= w.c { return {}, 0, .Full }", "if w.live > 0 { return {}, 0, .Full }")],
     "refillTest",
     lambda s: s["inp"]["op"] == "issue" and s["rep"] == "Issued" and s["st"]["next"] == 2,
     ["reply", "used", "slots", "status", "next", "spent", "live"],
     "field reply: expected Issued actual Full"),
    ("overissue",
     [("if w.live >= w.c { return {}, 0, .Full }", "if w.live >= MAX_CONCURRENCY { return {}, 0, .Full }"),
      ("for i in 0 ..< w.c {", "for i in u32(0) ..< MAX_CONCURRENCY {")],
     "capacityOneTest",
     lambda s: s["inp"]["op"] == "issue" and s["rep"] == "Full",
     ["reply", "used", "slots", "status", "next", "spent", "live", "invariant"],
     "field reply: expected Full actual Issued"),
    ("stale-acceptance",
     [("!s.started || s.ticket != t || t.run_id", "!s.started || t.run_id")],
     "staleTest",
     lambda s: s["inp"]["op"] == "settle" and s["rep"] == "Ignored" and s["inp"]["slot"] == 1
     and s["inp"]["tk"]["serial"] == 2,
     ["reply", "slots", "status", "bytes", "done", "live", "results", "commits", "invariant"],
     "field reply: expected Ignored actual Committed"),
    ("completion-order",
     [("word, bit := idx / 64, idx % 64", "word, bit := w.done / 64, w.done % 64")],
     "completionOrderTest",
     lambda s: s["inp"]["op"] == "settle" and s["rep"] == "Committed" and s["inp"]["tk"]["item"] == 1,
     ["status", "commits", "invariant"],
     "field status: expected lcppppppp actual cdppppppp"),
    ("double-join",
     [("w != nil && w.phase == .Running && !w.joined && w.done == w.n && w.live == 0",
       "w != nil && w.phase == .Running && w.done == w.n && w.live == 0")],
     "budgetExactTest",
     lambda s: s["inp"]["op"] == "claim" and s["rep"] == "Not_Ready",
     ["reply"],
     "field reply: expected Not_Ready actual No_Credit"),
    ("post-stop-refill",
     [("\tif w.phase == .Stopped { return {}, 0, .Stopped }\n", "")],
     "failureDrainTest",
     lambda s: s["inp"]["op"] == "issue" and s["rep"] == "Stopped",
     ["reply", "used", "slots", "status", "next", "spent", "live", "stopNext", "stopUsed"],
     "field reply: expected Stopped actual Issued"),
]
AUDIT = r"axiom audit ok: .*\(\d+ declarations, [1-9]\d* theorems?, only propext/Classical.choice/Quot.sound\)"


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
        scratch = ROOT / ".raven" / "noko-window-replay"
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
        self.exe = {}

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
        for path in (MODEL, PROOF, KERNEL, REPLAY / "main.odin", DEPS, ROOT / "examples" / "workflows" / "fanout.json"):
            self.need(path.is_file(), f"missing prerequisite {path}")
        self.cmd("odin-version", ["odin", "version"])
        self.cmd("quint-version", [self.quint, "--version"])

    def baseline(self):
        return {rel: sha256(ROOT / rel) for rel in PROTECTED}

    def stage_deps(self, label):
        self.stage(f"deps {label}")
        py = sys.executable
        flowrun = ["--forbid", "odin/cmd", "--forbid", "odin/flowapi", "--forbid", "odin/aicli",
                   "--forbid", "odin/pdfcli", "--forbid", "odin/cliargs"]
        self.cmd(f"deps-flowplan-{label}", [py, DEPS, "odin/flowplan", "--forbid", "odin/flowrun",
                                            "--forbid", "odin/planhost"])
        self.cmd(f"deps-flowrun-{label}", [py, DEPS, "odin/flowrun", "--require", "odin/flowgraph",
                                           "--require", "odin/adapter", "--require", "vendor/miko/agent",
                                           "--require", "odin/flowcore", *flowrun])
        self.cmd(f"deps-flowcore-{label}", [py, DEPS, "odin/flowcore", "--forbid", "odin/flowrun",
                                            "--forbid", "odin/adapter", "--forbid", "vendor/miko", *flowrun])
        self.cmd(f"deps-replay-{label}", [py, DEPS, "odin/flowrun/window_replay", "--require", "odin/flowrun",
                                          "--require", "vendor/raven/quint-odin", *flowrun])
        self.direct_imports()

    def direct_imports(self):
        """flowrun and the replay never import flowplan or planhost themselves.

        The transitive closure cannot be forbidden: flowgraph/read_view.odin, which
        flowrun requires, imports both. Only the direct imports are ours to check."""
        files = [p for p in sorted([*PKG.glob("*.odin"), *CORE.glob("*.odin")]) if not p.name.endswith("_test.odin")]
        files.append(REPLAY / "main.odin")
        for path in files:
            for m in re.finditer(r'^import\s+(?:\w+\s+)?"([^"]+)"', path.read_text(), re.M):
                self.need(not re.search(r"(^|/)(flowplan|planhost)$", m.group(1)),
                          f"{path.name} imports {m.group(1)}")

    def stage_sources(self):
        self.stage("sources")
        kernel = KERNEL.read_text()
        self.need(not re.search(r"^\s*(import|foreign)\b", kernel, re.M), "window.odin must have no import or foreign")
        main = (REPLAY / "main.odin").read_text()
        imports = set(re.findall(r'^import\s+(?:\w+\s+)?"([^"]+)"', main, re.M))
        wanted = {"core:fmt", "core:mem", "core:os", "core:strings", "../../../vendor/raven/quint-odin", ".."}
        self.need(imports == wanted, f"replay imports {sorted(imports)} != {sorted(wanted)}")
        # Every flowrun name the replay uses must be a public declaration.
        names = set(re.findall(r"\bflowrun\.([A-Za-z_]\w*)", main))
        self.need(names, "the replay uses no flowrun names")
        sources = [p for p in sorted(PKG.glob("*.odin")) if not p.name.endswith("_test.odin")]
        for name in sorted(names):
            declared = False
            for path in sources:
                lines = path.read_text().splitlines()
                for i, line in enumerate(lines):
                    if re.match(rf"{name}\s*::", line):
                        declared = True
                        before = lines[i - 1] if i else ""
                        self.need("@(private" not in before, f"flowrun.{name} is private")
            self.need(declared, f"flowrun.{name} has no declaration")
        self.ok(f"window.odin has no imports and the replay uses {len(names)} public flowrun names")

    def stage_proof(self):
        self.stage("proof")
        code = "\n".join(re.sub(r"--.*$", "", line) for line in PROOF.read_text().splitlines())
        self.need(not re.search(r"\b(sorry|admit|axiom|native_decide)\b", code), "Window.lean has an unproved or extra axiom")
        out = self.cmd("lean-window", [ROOT / ".raven" / "raven", "lean", "prove", PROOF])
        self.need(re.search(AUDIT, out), "no successful axiom audit line in the Window.lean proof log")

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
        self.ok(f"{len(found)} named witnesses exported as ITF")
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
        self.ok(f"{len(SEEDS)} seeds x {RANDOM_TRACES} random traces x up to {RANDOM_STEPS} steps")

    def build(self, name, source, mode, out_dir):
        exe = Path(out_dir) / name
        flags = ["-debug"] if mode == "debug" else [check_modes.tool()]
        self.cmd(f"build-{name}", ["odin", "build", source, "-vet", "-vet-packages:main,flowrun,flowcore", *flags, f"-out:{exe}"])
        return exe

    def replay(self, name, exe, traces, code=0):
        return self.cmd(name, [exe, *traces], expect=code)

    def clean_line(self, count):
        return f"Replayed {count} traces (window) leaks=0 bad_frees=0"

    def stage_replay(self):
        self.stage("replay")
        for mode in check_modes.select(("debug", "speed")):
            exe = self.build(f"replay-{mode}", REPLAY, mode, self.work)
            self.exe[mode] = exe
            groups = [("directed", list(self.directed.values()))]
            groups += [(f"random-{seed}", traces) for seed, traces in self.random]
            for label, traces in groups:
                out = self.replay(f"replay-{mode}-{label}", exe, traces)
                self.need(out.splitlines().count(self.clean_line(len(traces))) == 1,
                          f"missing clean replay line for {label} in {mode}")
        self.coverage()

    def coverage(self):
        pairs = {}
        for name, path in self.directed.items():
            for s in states(path):
                pairs.setdefault((s["inp"]["op"], s["rep"]), set()).add(name)
        missing = [p for p in DIRECTED_PAIRS if p not in pairs]
        self.need(not missing, f"directed witnesses miss {missing}")
        random_pairs, shapes = {}, set()
        for seed, traces in self.random:
            for path in traces:
                rows = states(path)
                self.need(rows[0]["inp"]["op"] == "init", f"{path} does not start at init")
                for s in rows:
                    key = (s["inp"]["op"], s["rep"])
                    random_pairs[key] = random_pairs.get(key, 0) + 1
                    if key == ("open", "Opened"):
                        shapes.add((s["inp"]["n"], s["inp"]["c"]))
        missing = [p for p in RANDOM_PAIRS if p not in random_pairs]
        self.need(not missing, f"random exploration misses {missing}")
        self.need(len(shapes) >= 6, f"random exploration opened only {len(shapes)} wave shapes")
        # The named families, read from the model's own trace values.
        stale = states(self.directed["staleTest"])
        self.need(sum(1 for s in stale if s["rep"] == "Ignored") >= 8, "staleTest lacks ignored receipts")
        self.need(sum(1 for s in states(self.directed["failureDrainTest"]) if s["rep"] == "Drained") == 1, "no drained slot")
        cancel = states(self.directed["cancelFinalRaceTest"])
        self.need(any(s["st"]["cause"] == "cancelled" and s["st"]["phase"] == "stopped" for s in cancel), "no cancelled slot")
        refill = states(self.directed["refillTest"])
        self.need(refill[-2]["st"]["joined"] and refill[-2]["st"]["out"] == [2, 3, 4, 5], "no ordered joined slot")
        all_pairs = {**{k: len(v) for k, v in pairs.items()}}
        (self.work / "coverage.json").write_text(json.dumps(
            {"directed": {f"{a}:{b}": n for (a, b), n in sorted(all_pairs.items())},
             "random": {f"{a}:{b}": n for (a, b), n in sorted(random_pairs.items())},
             "wave_shapes": len(shapes)}, indent=1))
        self.ok(f"coverage: {len(DIRECTED_PAIRS)} directed and {len(RANDOM_PAIRS)} random reply cases ({self.work / 'coverage.json'})")

    def replay_doc(self, name, doc=None, raw=None, code=None):
        path = self.work / "tampered" / name
        path.parent.mkdir(exist_ok=True)
        path.write_bytes(raw if raw is not None else json.dumps(doc).encode())
        proc = subprocess.run([str(self.exe["debug"]), str(path)], capture_output=True, text=True, timeout=120,
                              env=self.env, cwd=ROOT)
        out = proc.stdout + proc.stderr
        (self.work / "tampered" / f"{name}.log").write_text(f"exit {proc.returncode}\n{out}")
        if code is not None:
            self.need(proc.returncode == code, f"{name}: exit {proc.returncode}, wanted {code}: {out[:400]}")
        return path, out

    def stage_negative(self):
        self.stage("negative")
        base = json.loads(self.directed["refillTest"].read_text())
        rows = states(self.directed["refillTest"])
        i = next(k for k, s in enumerate(rows) if s["inp"]["op"] == "issue" and s["rep"] == "Issued" and s["st"]["next"] == 2)

        def doc():
            import copy
            return copy.deepcopy(base)

        def clean(label):
            _, out = self.replay_doc(f"{label}.clean.itf.json", doc=base, code=0)
            self.need(self.clean_line(1) in out.splitlines(), f"{label}: clean refillTest did not replay cleanly")

        # Tampered expectations are caught on the exact step and field.
        mutated = doc()
        mutated["states"][i]["rep"] = "Full"
        clean("reply")
        path, out = self.replay_doc("reply.mutant.itf.json", doc=mutated, code=1)
        lines = out.splitlines()
        self.need(lines[0] == f"{path} step {i} action issue kind STATE_MISMATCH", f"wrong tamper header {lines[:1]}")
        self.need([x.strip() for x in lines if x.strip().startswith("field ")] == ["field reply: expected Full actual Issued"],
                  f"wrong tamper fields {out[:600]}")
        mutated = doc()
        used = rows[i]["st"]["used"]
        mutated["states"][i]["st"]["used"] = {"#bigint": str(used + 1)}
        clean("used")
        path, out = self.replay_doc("used.mutant.itf.json", doc=mutated, code=1)
        self.need([x.strip() for x in out.splitlines() if x.strip().startswith("field ")]
                  == [f"field used: expected {used + 1} actual {used}"], f"wrong used mismatch {out[:600]}")
        self.ok("tampered reply and used are rejected at the exact step with the exact field")

        # Malformed traces are decode faults.
        cases = []
        d = doc()
        del d["states"][2]["rep"]
        cases.append(("missing-variable", {"doc": d}, "DECODE", "rep"))
        d = doc()
        d["states"][2]["surplus"] = True
        cases.append(("surplus-variable", {"doc": d}, "DECODE", "surplus"))
        d = doc()
        d["states"][2]["inp"]["op"] = "frobnicate"
        cases.append(("unknown-operation", {"doc": d}, "DECODE", "unknown op"))
        d = doc()
        d["states"][2]["inp"]["tk"]["serial"] = {"#bigint": "999"}
        cases.append(("out-of-alphabet", {"doc": d}, "DECODE", "outside the model alphabet"))
        d = doc()
        d["states"][2]["rep"] = "Bogus"
        cases.append(("unknown-reply", {"doc": d}, "DECODE", "unknown reply"))
        d = doc()
        d["states"][2]["st"]["status"]["#map"].pop()
        cases.append(("short-status", {"doc": d}, "DECODE", "one entry per index"))
        d = doc()
        d["states"] = []
        cases.append(("empty-run", {"doc": d}, "BAD_TRACE", ""))
        cases.append(("trailing-junk", {"raw": json.dumps(base).encode() + b" x"}, "PARSE", ""))
        for label, kwargs, kind, detail in cases:
            clean(label)
            _, out = self.replay_doc(f"{label}.mutant.itf.json", code=1, **kwargs)
            self.need(f"kind {kind}" in out and detail in out, f"{label}: expected kind {kind} with '{detail}': {out[:400]}")
        self.ok(f"{len(cases)} malformed traces rejected with their decode kinds")

    # -- isolated source copy ---------------------------------------------------

    def make_stage(self):
        stage = self.work / "stage"
        odin = stage / "odin"
        odin.mkdir(parents=True)
        (stage / "vendor").symlink_to(ROOT / "vendor", target_is_directory=True)
        # Sibling packages #load fixtures relative to the checkout root.
        (stage / "examples").symlink_to(ROOT / "examples", target_is_directory=True)
        for p in (ROOT / "odin").iterdir():
            if p.is_dir() and p not in (PKG, CORE):
                (odin / p.name).symlink_to(p, target_is_directory=True)
        shutil.copytree(PKG, odin / "flowrun", ignore=shutil.ignore_patterns("tests", "review_replay", "replay"))
        # The mutants edit the kernel, so the core is a private copy too.
        shutil.copytree(CORE, odin / "flowcore")
        return stage

    def parse_failure(self, out):
        lines = out.splitlines()
        fields = [x.strip() for x in lines if x.strip().startswith("field ")]
        names = [re.match(r"field (\w+):", x).group(1) for x in fields]
        return lines, fields, names

    def stage_mutants(self, stage):
        self.stage("mutants")
        kernel = stage / "odin" / "flowcore" / "window.odin"
        original = KERNEL.read_text()
        self.need(kernel.read_text() == original, "staged window.odin differs from the source")
        entry = stage / "odin" / "flowrun" / "window_replay"
        clean = self.build("mutant-clean", entry, "debug", self.work)
        self.cmd("mutant-clean-selfcheck", [clean, *self.directed.values()])
        for name, edits, witness, pick, wanted_fields, primary in MUTANTS:
            trace = self.directed[witness]
            rows = states(trace)
            hits = [k for k, s in enumerate(rows) if pick(s)]
            self.need(hits, f"{name}: no intended step in {witness}")
            step = hits[0]
            out = self.cmd(f"mutant-{name}-before", [clean, trace])
            self.need(self.clean_line(1) in out.splitlines(), f"{name}: unclean baseline")
            text = original
            for old, new in edits:
                self.need(text.count(old) == 1, f"{name}: invalid mutation site {old!r}")
                text = text.replace(old, new)
            kernel.write_text(text)
            try:
                exe = self.build(f"mutant-{name}", entry, "debug", self.work)
                output = self.cmd(f"mutant-{name}-replay", [exe, trace], expect=1)
            finally:
                kernel.write_text(original)
            self.need(kernel.read_bytes() == KERNEL.read_bytes(), f"{name}: staged source did not restore")
            lines, fields, names = self.parse_failure(output)
            header = f"{trace} step {step} action {rows[step]['inp']['op']} kind STATE_MISMATCH"
            self.need(lines[:1] == [header], f"{name}: wanted '{header}', got {lines[:1]}")
            self.need(fields[:1] == [primary], f"{name}: wanted '{primary}', got {fields[:1]}")
            self.need(names == wanted_fields, f"{name}: mismatching fields {names} != {wanted_fields}")
            self.need("memory error" not in output, f"{name}: leaked or freed badly")
            self.ok(f"{name}: diverges at step {step} of {witness} with {primary} and fields {names}")
        restored = self.build("mutant-restored", entry, "debug", self.work)
        self.cmd("mutant-restored-replay", [restored, *self.directed.values()])

    def stage_consumer(self, stage):
        self.stage("consumer")
        good = stage / "odin" / "window_probe_ok"
        good.mkdir()
        (good / "main.odin").write_text('''package main

import flowrun "../flowrun"

main :: proc() {
	w: flowrun.Window
	used: u32 = 1
	if flowrun.window_open(&w, 7, 1, 5, 6, 0, 1, used, 8) != .Opened {
		return
	}
	_, r := flowrun.window_claim_join(&w, &used, 8)
	if r != .Claimed || !flowrun.window_invariant(&w) || !flowrun.window_close(&w) {
		return
	}
}
''')
        self.cmd("consumer-public", ["odin", "check", good, "-vet"])
        bad = stage / "odin" / "window_probe_private"
        bad.mkdir()
        (bad / "main.odin").write_text('''package main

import flowcore "../flowcore"

main :: proc() {
	w: flowcore.Window
	flowcore.window_release(&w, 0)
}
''')
        out = self.cmd("consumer-private", ["odin", "check", bad, "-vet"], expect=1)
        self.need("window_release" in out, "the private probe failed for another reason")

    # -- driver ---------------------------------------------------------------

    def go(self):
        faults = fault_controls.wanted("verify:windows", [
            (f"{name} edit {index}", KERNEL, old)
            for name, edits, *_ in MUTANTS for index, (old, _) in enumerate(edits, 1)
        ])
        self.stage_tools()
        self.hashes = self.baseline()
        self.stage_deps("before")
        self.stage_sources()
        self.stage_proof()
        self.stage_model()
        self.stage_replay()
        self.stage_negative()
        stage = self.make_stage()
        if faults:
            self.stage_mutants(stage)
        self.stage_consumer(stage)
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
