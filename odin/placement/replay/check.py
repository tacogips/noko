#!/usr/bin/env python3
"""Gate for the worker placement proof, model and production replay.

Design: docs/migration/noko-worker-placement.md. Run from anywhere with the
pinned mise environment, in the foreground, to exit:

    mise exec -- python3 -B odin/placement/replay/check.py

Every stage runs to a terminal status. A missing tool, fixture, witness or
proof is a failure and never a skip. The first failed stage stops the gate with
exit 1. Only a complete run exits 0. It claims nothing beyond the checks below.
Process acceptance and the store and host suites have their own gate commands.

Stages
  tools      pinned quint (standalone), raven, odin and the source files
  deps       placement imports nothing, placementstore imports only placement,
             workerhost stays free of runhost, providers and the terminal UI
  proof      compiled Placement.lean with axiom audit and no sorry or admit
  model      quint check, seeded random runs of `safe`, 13 named witnesses
             exported as ITF, seeded random ITF traces for two seeds
  replay     debug and optimized replay of every directed and random trace,
             with positive coverage of the directed reply cases
  negative   malformed traces and tampered expectations are rejected
  mutants    six one-edit mutants of placement.odin in an isolated source copy,
             each replayed against its witness and rejected at the exact step
  consumer   an external package compiles against the public API and fails on
             a private kernel helper
  after      deps and hashes again, the real sources are unchanged

Scratch lives under .raven/noko-placement-replay/check.XXXX. Child processes
get a private run directory from scripts/odin_paths.py as TMPDIR, TMP and TEMP,
which this script alone removes. No network, provider, credential or user data.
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
PKG = ROOT / "odin" / "placement"
MODEL = PKG / "model.qnt"
PROOF = PKG / "proofs" / "Placement.lean"
KERNEL = PKG / "placement.odin"
REPLAY = PKG / "replay"
DEPS = ROOT / ".agents" / "skills" / "odin-package-design" / "scripts" / "deps.py"
sys.path.insert(0, str(ROOT / "scripts"))
from odin_paths import build_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[3] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
from quint_version import pinned_quint_version  # noqa: E402

SEEDS = (12345, 20260)
RANDOM_TRACES = 200
RANDOM_STEPS = 50
RUN_SAMPLES = 2000
RUN_STEPS = 40
WITNESSES = [
    "dupAssignTest", "lostAckTest", "cancelRaceTest", "cancelQueuedTest", "killRetryTest",
    "restartBeforeGoTest", "restartAfterCommitTest", "slotHeldTest", "expiryTest", "lateGoTest",
    "exhaustTest", "staleTest", "replyOrderTest",
]
PROTECTED = [
    "odin/placement/placement.odin", "odin/placement/placement_test.odin", "odin/placement/model.qnt",
    "odin/placement/proofs/Placement.lean", "odin/placement/replay/main.odin",
    "docs/migration/noko-worker-placement.md",
]
# (operation, decision) pairs that the named witnesses must show.
DIRECTED_PAIRS = [
    ("init", "Opened"), ("schedule", "Reserved"), ("schedule", "Idle"), ("ready", "Accepted"),
    ("ready", "Duplicate"), ("ready", "Fenced"), ("authorize", "Authorized"), ("authorize", "Duplicate"),
    ("authorize", "Refused_State"), ("authorize", "Refused_Late"), ("authorize", "Fenced"),
    ("result", "Published"), ("result", "Duplicate"), ("result", "Conflict"),
    ("result", "Rejected_Cancelled"), ("result", "Rejected_Late"), ("result", "Refused_State"),
    ("result", "Fenced"), ("lost", "Marked_Lost"), ("lost", "Fenced"), ("stopped", "Retry_Queued"),
    ("stopped", "Cancelled_Job"), ("stopped", "Exhausted_Job"), ("stopped", "Stop_Freed"),
    ("stopped", "Fenced"), ("cancel", "Cancel_Recorded"), ("cancel", "Cancel_Repeat"),
    ("takeover", "Epoch_Advanced"), ("takeover", "Invalid"),
]
RANDOM_PAIRS = [("schedule", "Reserved"), ("ready", "Accepted"), ("authorize", "Authorized"),
                ("result", "Published"), ("stopped", "Retry_Queued")]

# name, edit list on placement.odin, witness, predicate that picks the intended step,
# first mismatching field line
MUTANTS = [
    ("stale-generation",
     [("if j.b != ev.b || ev.b.attempt == 0 {return .Fenced, .None, {}}",
       "if j.b.idx != ev.b.idx || ev.b.attempt == 0 {return .Fenced, .None, {}}")],
     "staleTest",
     lambda s: s["inp"]["op"] == "ready" and s["rep"] == "Fenced",
     "field reply: expected Fenced actual Duplicate"),
    ("double-charge",
     [("\t\tcase .Ready:\n\t\t\tif s.cancel {return .Refused_Cancelled", "\t\tcase .Ready, .Charged:\n\t\t\tif s.cancel {return .Refused_Cancelled"),
      ("\t\tcase .Charged, .Done:\n\t\t\treturn .Duplicate, .None, ev.b", "\t\tcase .Done:\n\t\t\treturn .Duplicate, .None, ev.b")],
     "dupAssignTest",
     lambda s: s["inp"]["op"] == "authorize" and s["rep"] == "Duplicate",
     "field reply: expected Duplicate actual Authorized"),
    ("publish-after-cancel",
     [("\t\t\tif s.cancel {return .Rejected_Cancelled, .Send_Stop, ev.b}\n", "")],
     "cancelRaceTest",
     lambda s: s["inp"]["op"] == "result" and s["rep"] == "Rejected_Cancelled",
     "field reply: expected Rejected_Cancelled actual Published"),
    ("timeout-as-stop",
     [("\t\tj.phase = .Lost\n\t\treturn .Marked_Lost, .Send_Stop, ev.b",
       "\t\tj.phase = .Lost\n\t\ts.owner[j.b.slot] = -1\n\t\treturn .Marked_Lost, .Send_Stop, ev.b")],
     "killRetryTest",
     lambda s: s["inp"]["op"] == "lost" and s["rep"] == "Marked_Lost",
     "field owner0: expected 0 actual -1"),
    ("receipt-replacement",
     [("\t\t\treturn .Conflict, .None, ev.b",
       "\t\t\tj.code = ev.code\n\t\t\tj.digest = ev.digest\n\t\t\treturn .Duplicate, .Ack, ev.b")],
     "lostAckTest",
     lambda s: s["inp"]["op"] == "result" and s["rep"] == "Conflict",
     "field reply: expected Conflict actual Duplicate"),
    ("charge-refund",
     [("\t\t\tj.phase = .Queued\n\t\t\treturn .Retry_Queued",
       "\t\t\tj.phase = .Queued\n\t\t\tif j.charged > 0 {\n\t\t\t\tj.charged -= 1\n\t\t\t\ts.charges -= 1\n\t\t\t}\n\t\t\treturn .Retry_Queued")],
     "killRetryTest",
     lambda s: s["inp"]["op"] == "stopped" and s["rep"] == "Retry_Queued",
     "field charges: expected 1 actual 0"),
]
AUDIT = r"axiom audit ok: .*\(\d+ declarations, [1-9]\d* theorems?, only propext/Classical.choice/Quot.sound\)"
IMPORT = re.compile(r'^import\s+(?:\w+\s+)?"([^"]+)"', re.M)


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
        scratch = ROOT / ".raven" / "noko-placement-replay"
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
        for path in (MODEL, PROOF, KERNEL, REPLAY / "main.odin", DEPS):
            self.need(path.is_file(), f"missing prerequisite {path}")
        self.cmd("odin-version", ["odin", "version"])
        self.cmd("quint-version", [self.quint, "--version"])

    def baseline(self):
        return {rel: sha256(ROOT / rel) for rel in PROTECTED}

    def imports(self, directory, *, tests=False):
        found = set()
        for path in sorted(Path(directory).glob("*.odin")):
            if path.name.endswith("_test.odin") and not tests:
                continue
            found.update(IMPORT.findall(path.read_text()))
        return found

    def stage_deps(self, label):
        self.stage(f"deps {label}")
        py = sys.executable
        kernel_imports = self.imports(PKG, tests=True)
        self.need(not any(i.startswith("../") or i.startswith("odin") for i in kernel_imports),
                  f"placement imports a repository package: {sorted(kernel_imports)}")
        self.need(not re.search(r"^\s*foreign\b", KERNEL.read_text(), re.M), "placement.odin has a foreign block")
        self.need(self.imports(PKG) == set(), f"placement production code imports {sorted(self.imports(PKG))}")
        store_imports = self.imports(ROOT / "odin" / "placementstore")
        self.need(not any(i.startswith("../") and i != "../placement" for i in store_imports),
                  f"placementstore imports {sorted(store_imports)}")
        self.cmd(f"deps-placementstore-{label}", [py, DEPS, "odin/placementstore", "--require", "odin/placement",
                                                  "--forbid", "odin/workerhost", "--forbid", "odin/runhost",
                                                  "--forbid", "odin/cmd", "--forbid", "odin/tui"])
        self.cmd(f"deps-workerhost-{label}", [py, DEPS, "odin/workerhost", "--require", "odin/placement",
                                              "--require", "odin/placementstore", "--require", "odin/anydoc",
                                              "--forbid", "odin/runhost", "--forbid", "odin/tui",
                                              "--forbid", "odin/adapter", "--forbid", "odin/aicli",
                                              "--forbid", "odin/flowapi", "--forbid", "odin/cmd"])
        self.cmd(f"deps-replay-{label}", [py, DEPS, "odin/placement/replay", "--require", "odin/placement",
                                          "--require", "vendor/raven/quint-odin", "--forbid", "odin/placementstore",
                                          "--forbid", "odin/workerhost", "--forbid", "odin/cmd"])

    def stage_sources(self):
        self.stage("sources")
        main = (REPLAY / "main.odin").read_text()
        imports = set(IMPORT.findall(main))
        wanted = {"core:fmt", "core:mem", "core:os", "../../../vendor/raven/quint-odin", ".."}
        self.need(imports == wanted, f"replay imports {sorted(imports)} != {sorted(wanted)}")
        names = set(re.findall(r"\bplacement\.([A-Za-z_]\w*)", main))
        self.need(names, "the replay uses no placement names")
        lines = KERNEL.read_text().splitlines()
        for name in sorted(names):
            hits = [i for i, line in enumerate(lines) if re.match(rf"{name}\s*::", line)]
            self.need(hits, f"placement.{name} has no declaration")
            for i in hits:
                self.need("@(private" not in (lines[i - 1] if i else ""), f"placement.{name} is private")
        self.ok(f"placement.odin has no imports and the replay uses {len(names)} public placement names")

    def stage_proof(self):
        self.stage("proof")
        code = "\n".join(re.sub(r"--.*$", "", line) for line in PROOF.read_text().splitlines())
        self.need(not re.search(r"\b(sorry|admit|axiom|native_decide)\b", code), "Placement.lean has an unproved or extra axiom")
        out = self.cmd("lean-placement", [ROOT / ".raven" / "raven", "lean", "prove", PROOF])
        self.need(re.search(AUDIT, out), "no successful axiom audit line in the Placement.lean proof log")

    def stage_model(self):
        self.stage("model")
        raven = ROOT / ".raven" / "raven"
        self.cmd("quint-check", [raven, "quint", "check", MODEL])
        self.cmd("quint-typecheck", [self.quint, "typecheck", MODEL])
        self.cmd("quint-run-safe", [self.quint, "run", MODEL, "--main=placement", "--invariant=safe",
                                    f"--max-samples={RUN_SAMPLES}", f"--max-steps={RUN_STEPS}", "--seed=12345",
                                    "--backend", "rust", "--verbosity=1"])
        out = self.work / "directed"
        out.mkdir()
        self.cmd("quint-test", [self.quint, "test", MODEL, "--main=placement", "--match", "Test$", "--backend", "rust",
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
        self.cmd(f"build-{name}", ["odin", "build", source, "-vet", "-vet-packages:main,placement", *flags, f"-out:{exe}"])
        return exe

    def clean_line(self, count):
        return f"Replayed {count} traces (placement) leaks=0 bad_frees=0"

    def stage_replay(self):
        self.stage("replay")
        for mode in check_modes.select(("debug", "speed")):
            exe = self.build(f"replay-{mode}", REPLAY, mode, self.work)
            self.exe[mode] = exe
            groups = [("directed", list(self.directed.values()))]
            groups += [(f"random-{seed}", traces) for seed, traces in self.random]
            for label, traces in groups:
                out = self.cmd(f"replay-{mode}-{label}", [exe, *traces])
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
        random_pairs = {}
        for seed, traces in self.random:
            for path in traces:
                rows = states(path)
                self.need(rows[0]["inp"]["op"] == "init", f"{path} does not start at init")
                for s in rows:
                    key = (s["inp"]["op"], s["rep"])
                    random_pairs[key] = random_pairs.get(key, 0) + 1
        missing = [p for p in RANDOM_PAIRS if p not in random_pairs]
        self.need(not missing, f"random exploration misses {missing}")
        (self.work / "coverage.json").write_text(json.dumps(
            {"directed": {f"{a}:{b}": len(v) for (a, b), v in sorted(pairs.items())},
             "random": {f"{a}:{b}": n for (a, b), n in sorted(random_pairs.items())}}, indent=1))
        self.ok(f"coverage: {len(DIRECTED_PAIRS)} directed and {len(RANDOM_PAIRS)} random cases ({self.work / 'coverage.json'})")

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
        import copy
        witness = self.directed["killRetryTest"]
        base = json.loads(witness.read_text())
        rows = states(witness)
        i = next(k for k, s in enumerate(rows) if s["inp"]["op"] == "stopped" and s["rep"] == "Retry_Queued")

        def doc():
            return copy.deepcopy(base)

        def clean(label):
            _, out = self.replay_doc(f"{label}.clean.itf.json", doc=base, code=0)
            self.need(self.clean_line(1) in out.splitlines(), f"{label}: clean witness did not replay cleanly")

        mutated = doc()
        mutated["states"][i]["rep"] = "Idle"
        clean("reply")
        path, out = self.replay_doc("reply.mutant.itf.json", doc=mutated, code=1)
        lines = out.splitlines()
        self.need(lines[0] == f"{path} step {i} action stopped kind STATE_MISMATCH", f"wrong tamper header {lines[:1]}")
        self.need([x.strip() for x in lines if x.strip().startswith("field ")] == ["field reply: expected Idle actual Retry_Queued"],
                  f"wrong tamper fields {out[:600]}")
        mutated = doc()
        charges = rows[i]["st"]["charges"]
        mutated["states"][i]["st"]["charges"] = {"#bigint": str(charges + 1)}
        clean("charges")
        path, out = self.replay_doc("charges.mutant.itf.json", doc=mutated, code=1)
        self.need([x.strip() for x in out.splitlines() if x.strip().startswith("field ")]
                  == [f"field charges: expected {charges + 1} actual {charges}"], f"wrong charges mismatch {out[:600]}")
        self.ok("tampered reply and charges are rejected at the exact step with the exact field")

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
        d["states"][2]["inp"]["b"]["gen"] = {"#bigint": "99999"}
        cases.append(("out-of-alphabet", {"doc": d}, "DECODE", "outside the model alphabet"))
        d = doc()
        d["states"][2]["rep"] = "Bogus"
        cases.append(("unknown-reply", {"doc": d}, "DECODE", "unknown decision"))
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
        for p in (ROOT / "odin").iterdir():
            if p.is_dir() and p != PKG:
                (odin / p.name).symlink_to(p, target_is_directory=True)
        shutil.copytree(PKG, odin / "placement")
        return stage

    def stage_mutants(self, stage):
        self.stage("mutants")
        kernel = stage / "odin" / "placement" / "placement.odin"
        original = KERNEL.read_text()
        self.need(kernel.read_text() == original, "staged placement.odin differs from the source")
        entry = stage / "odin" / "placement" / "replay"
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
            lines = output.splitlines()
            fields = [x.strip() for x in lines if x.strip().startswith("field ")]
            header = f"{trace} step {step} action {rows[step]['inp']['op']} kind STATE_MISMATCH"
            self.need(lines[:1] == [header], f"{name}: wanted '{header}', got {lines[:1]}")
            self.need(fields[:1] == [primary], f"{name}: wanted '{primary}', got {fields[:1]}")
            self.need("memory error" not in output, f"{name}: leaked or freed badly")
            self.ok(f"{name}: diverges at step {step} of {witness} with {primary}")
        restored = self.build("mutant-restored", entry, "debug", self.work)
        self.cmd("mutant-restored-replay", [restored, *self.directed.values()])

    def stage_consumer(self, stage):
        self.stage("consumer")
        good = stage / "odin" / "placement_probe_ok"
        good.mkdir()
        (good / "main.odin").write_text('''package main

import placement "../placement"

main :: proc() {
	s: placement.State
	_, _, _ = placement.step(&s, placement.Event{kind = .Open, n = 2, epoch = 1})
	if !placement.invariant(&s) {
		return
	}
}
''')
        self.cmd("consumer-public", ["odin", "check", good, "-vet"])
        bad = stage / "odin" / "placement_probe_private"
        bad.mkdir()
        (bad / "main.odin").write_text('''package main

import placement "../placement"

main :: proc() {
	s: placement.State
	_ = placement.current(&s, placement.Binding{})
}
''')
        out = self.cmd("consumer-private", ["odin", "check", bad, "-vet"], expect=1)
        self.need("current" in out, "the private probe failed for another reason")

    # -- driver ---------------------------------------------------------------

    def go(self):
        faults = fault_controls.wanted("verify:worker-placement", [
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
        from lease import run as verify_lease
        verify_lease(self, PKG, AUDIT, IMPORT, states)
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
