#!/usr/bin/env python3
"""Focused checks for odin/flowrun (`noko workflow run`).

Run from anywhere inside the pinned mise environment, foreground, to exit:

    mise exec -- python odin/flowrun/check.py [--stage NAME ...]

Every stage is a command (or a short Python check) run to terminal exit. Its
command line, exit status and complete log path are recorded in the summary,
which is also written to RUN/summary.log. A truncated, timed-out or skipped
stage never counts as a pass: a failed stage exits 1, a run with skipped
stages (--stage) exits 3, and only a complete green run exits 0.

Policy
  * Never invokes `mise run test` and never changes mise.toml, workflows or
    dependencies. The coordinator owns full-suite integration.
  * Uses the pinned .raven/raven and selects the standalone Mach-O Quint from
    mise.toml ahead of any Node shim (--backend rust). No npm, no Node.
  * Offline: only the scripted fixture claude, no provider, token or user data.
  * Scratch: logs, traces and binaries under .raven/noko-flowrun/check.XXXX.
    Temporary files live in a private run directory below the Odin build root
    from scripts/odin_paths.py (resolved before HOME could change), which this
    script alone removes. HOME is left alone for tool resolution; the CLI
    stages pass the production binary an explicit environment of their own.
  * Approved inputs (design.md, design-review.md, proofs/Flowrun.lean) are
    only hashed, never written.
"""
import argparse
import copy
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

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "odin" / "flowrun"
# The pure plan and scheduler the runner drives. Its tests run with these checks.
CORE = ROOT / "odin" / "flowcore"
SPEC = PKG / "flowrun.qnt"
sys.path.insert(0, str(ROOT / "scripts"))
from odin_paths import build_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
from quint_version import pinned_quint_version  # noqa: E402

APPROVED = {
    "odin/flowrun/design.md": "418962ce1e4c14a8a97d121732683cc55a2f84d4cbd0a520457b7f070f621ee6",
    "odin/flowrun/proofs/Flowrun.lean": "71c6ac4cb7f22464e0903fae2fd18b4a865a615643359bb85b6e61133555a18f",
}
SEED = 12345
RANDOM_TRACES = 120
RANDOM_STEPS = 40
STAGES = check_modes.select([
    "approved", "tools", "proof", "quint-check", "quint-test", "quint-run", "random-traces",
    "replay-build", "replay", "replay-negative", "odin-check", "deps", "native-debug",
    "native-speed", "build-debug", "build-speed", "cli-debug", "cli-speed", "preserve",
])


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


class Check:
    def __init__(self, stages):
        self.stages = stages
        self.records = []  # (stage, command, status, log)
        stamp = tempfile.mkdtemp(prefix="check.", dir=self._scratch())
        self.work = Path(stamp)
        self.tmp_root = build_dir(ROOT)  # resolved before anything touches HOME
        self.run_dir = Path(tempfile.mkdtemp(prefix="run.", dir=self.tmp_root))
        self.env = dict(os.environ, TMPDIR=str(self.run_dir), TMP=str(self.run_dir), TEMP=str(self.run_dir))
        self.quint = None
        self.state = {}
        self.notes = 0

    @staticmethod
    def _scratch():
        path = ROOT / ".raven" / "noko-flowrun"
        path.mkdir(parents=True, exist_ok=True)
        return path

    def cleanup(self):
        shutil.rmtree(self.run_dir, ignore_errors=True)

    # -- command plumbing ---------------------------------------------------

    def cmd(self, stage, name, argv, *, env=None, timeout=1800, expect=0):
        """Run one foreground command to exit. Returns (status, output)."""
        log = self.work / f"{stage}.{name}.log"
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
        ok = status == expect
        self.records.append((stage, text, status, log, ok))
        print(f"  [{'ok' if ok else 'FAIL'}] {text} -> exit {status} ({log})")
        return status, out

    def fail(self, stage, what):
        self.notes += 1
        log = self.work / f"{stage}.failure-{self.notes:03d}.log"
        log.write_text(what + "\n")
        self.records.append((stage, what, 1, log, False))
        print(f"  [FAIL] {what} ({log})")

    def ok(self, stage, what):
        # One log per call: earlier notes are never overwritten.
        self.notes += 1
        log = self.work / f"{stage}.note-{self.notes:03d}.log"
        log.write_text(what + "\n")
        self.records.append((stage, what, 0, log, True))
        print(f"  [ok] {what}")

    # -- stages ---------------------------------------------------------------

    def stage_approved(self):
        for rel, want in APPROVED.items():
            got = sha256(ROOT / rel)
            if got == want:
                self.ok("approved", f"{rel} matches its approved digest")
            else:
                self.fail("approved", f"{rel} changed: {got} != approved {want}")
        review = (PKG / "design-review.md").read_text().splitlines()
        if review and review[0] == "APPROVED":
            self.ok("approved", "design-review.md line one is APPROVED")
        else:
            self.fail("approved", "design-review.md must start with APPROVED")

    def find_quint(self):
        """A standalone Mach-O quint matching mise.toml ahead of any Node shim."""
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
        self.quint = self.find_quint()
        if self.quint is None:
            self.fail("tools", "no standalone Mach-O quint on PATH matching mise.toml (tools missing is a failure)")
            return
        self.env["PATH"] = str(self.quint.parent) + os.pathsep + self.env.get("PATH", "")
        self.ok("tools", f"quint {self.quint}")
        raven = ROOT / ".raven" / "raven"
        if raven.is_file() and os.access(raven, os.X_OK):
            self.ok("tools", f"raven {raven}")
        else:
            self.fail("tools", f"missing pinned {raven}")
        self.cmd("tools", "odin", ["odin", "version"])
        self.cmd("tools", "quint-version", [self.quint, "--version"])

    def stage_proof(self):
        status, out = self.cmd("proof", "lean", [ROOT / ".raven" / "raven", "lean", "prove", PKG / "proofs" / "Flowrun.lean"])
        pattern = r"axiom audit ok: .*\(\d+ declarations, [1-9]\d* theorems?, only propext/Classical.choice/Quot.sound\)"
        if status == 0 and not re.search(pattern, out):
            self.fail("proof", "no successful axiom audit line in the proof log")
        self.cmd("proof", "design-gate", ["sh", "scripts/verify-design.sh", "flowrun"])

    def stage_quint_check(self):
        self.cmd("quint-check", "raven", [ROOT / ".raven" / "raven", "quint", "check", SPEC])

    def stage_quint_test(self):
        out = self.work / "directed"
        out.mkdir(exist_ok=True)
        self.cmd("quint-test", "directed", [self.quint, "test", SPEC, "--match", "_run$", "--backend", "rust",
                                            f"--seed={SEED}", "--out-itf", f"{out}/{{test}}.itf.json"])
        found = sorted(out.glob("*_run.itf.json"))
        want = {"green_run", "fanout_two_run", "fanout_one_run", "budget_before_batch_run",
                "bad_ticket_run", "terminal_run", "child_failure_run"}
        names = {p.name[: -len(".itf.json")] for p in found}
        if names != want:
            self.fail("quint-test", f"directed traces {sorted(names)} != {sorted(want)}")
        else:
            self.ok("quint-test", f"{len(found)} directed traces, seed {SEED}")
        self.state["directed"] = found

    def stage_quint_run(self):
        self.cmd("quint-run", "invariant", [self.quint, "run", SPEC, "--invariant=safe", "--max-samples=1000",
                                            "--max-steps=40", f"--seed={SEED}", "--backend", "rust", "--verbosity=1"])

    def stage_random_traces(self):
        status, out = self.cmd("random-traces", "simulate", [ROOT / ".raven" / "raven", "quint", "simulate", SPEC,
                                                              "safe", RANDOM_TRACES, RANDOM_STEPS, SEED])
        match = re.search(r"^ITF directory (\S+)", out, re.M)
        if status != 0 or not match:
            self.fail("random-traces", "no ITF directory reported by raven quint simulate")
            return
        directory = ROOT / match.group(1)
        traces = sorted(directory.glob("*.itf.json"))
        nonempty = []
        for path in traces:
            try:
                states = json.loads(path.read_text())["states"]
            except (ValueError, KeyError):
                continue
            if len(states) >= 2:
                nonempty.append(path)
        if len(traces) != RANDOM_TRACES or len(nonempty) != RANDOM_TRACES:
            self.fail("random-traces", f"{len(nonempty)} nonempty of {len(traces)} traces, wanted {RANDOM_TRACES}")
            return
        self.ok("random-traces", f"{len(nonempty)} nonempty random traces in {directory}, seed {SEED}")
        self.state["random"] = nonempty

    def stage_replay_build(self):
        binary = self.work / "replay"
        self.cmd("replay-build", "odin", ["odin", "build", PKG / "replay", "-vet", "-debug", "-vet-packages:main,flowrun,flowcore",
                                          f"-out:{binary}"])
        self.state["replay"] = binary

    @staticmethod
    def value(v):
        """Plain Python value of an ITF value (big ints, lists, records)."""
        if isinstance(v, dict) and "#bigint" in v:
            return int(v["#bigint"])
        if isinstance(v, dict):
            return {k: Check.value(x) for k, x in v.items()}
        if isinstance(v, list):
            return [Check.value(x) for x in v]
        return v

    def coverage(self, paths):
        counts = {}

        def hit(name):
            counts[name] = counts.get(name, 0) + 1

        for path in paths:
            states = [Check.value(s) for s in json.loads(Path(path).read_text())["states"]]
            for s in states:
                op, acc, st = s["inp"]["op"], s["acc"], s["st"]
                hit(f"op:{op}:{'accepted' if acc else 'refused'}")
                if st["hasWave"]:
                    hit(f"wave:conc{st['conc']}")
                    hit("wave:open" if st["bopen"] else "wave:closed")
                if len(st["live"]) == 2:
                    hit("live:two")
                if st["joins"] >= 1:
                    hit("join:ready")
                if st["term"]:
                    hit(f"terminal:{st['cause']}")
                if s["effHas"]:
                    hit("effect:issued")
        return counts

    def stage_replay(self):
        binary = self.state.get("replay")
        directed, random = self.state.get("directed", []), self.state.get("random", [])
        if not binary or not directed or not random:
            self.fail("replay", "replay binary, directed traces and random traces are all required")
            return
        optimized = None
        if check_modes.release():
            optimized = self.work / "replay-speed"
            self.cmd("replay", "build-speed", ["odin", "build", PKG / "replay", "-vet",
                                              "-vet-packages:main,flowrun,flowcore", "-o:speed", f"-out:{optimized}"])
        for mode, exe in check_modes.select((("debug", binary), ("speed", optimized))):
            for kind, traces in (("directed", directed), ("random", random)):
                status, output = self.cmd("replay", f"{kind}-{mode}", [exe, *traces])
                expected = f"Replayed {len(traces)} traces (flowrun) leaks=0 bad_frees=0"
                if status != 0 or output.splitlines().count(expected) != 1:
                    self.fail("replay", f"missing clean {kind} replay in {mode}: {expected}")
                    return
        # Positive per-case coverage over the union of directed and random traces.
        counts = self.coverage([*directed, *random])
        required = [
            "op:init:accepted", "op:issue:accepted", "op:issue:refused", "op:success:accepted",
            "op:success:refused", "op:fail:accepted", "op:fail:refused", "op:stop:accepted", "op:stop:refused",
            "wave:conc1", "wave:conc2", "wave:open", "wave:closed", "live:two", "join:ready",
            "terminal:succeeded", "terminal:failed", "terminal:cancelled", "terminal:step_limit", "effect:issued",
        ]
        missing = [name for name in required if counts.get(name, 0) < 1]
        (self.work / "coverage.json").write_text(json.dumps(counts, indent=1, sort_keys=True))
        self.state["coverage"] = counts
        if missing:
            self.fail("replay", f"coverage has zero hits for {missing}")
        else:
            self.ok("replay", f"positive coverage for all {len(required)} cases ({self.work / 'coverage.json'})")

    def replay_once(self, name, doc=None, raw=None):
        binary = self.state["replay"]
        path = self.work / "mutants" / name
        path.parent.mkdir(exist_ok=True)
        path.write_bytes(raw if raw is not None else json.dumps(doc).encode())
        proc = subprocess.run([str(binary), str(path)], capture_output=True, text=True, timeout=120, env=self.env)
        output = proc.stdout + proc.stderr
        # Every replay, clean or mutated, keeps its command, status and full output.
        logs = self.work / "replay-logs"
        logs.mkdir(exist_ok=True)
        log = logs / f"{name}.log"
        log.write_text(f"$ {binary} {path}\n{output}\nexit {proc.returncode}\n")
        self.state.setdefault("replay_logs", []).append(str(log))
        return proc.returncode, output

    def stage_replay_negative(self):
        directed = {p.name[: -len(".itf.json")]: p for p in self.state.get("directed", [])}
        if not self.state.get("replay") or len(directed) < 7:
            self.fail("replay-negative", "replay binary and all directed traces are required")
            return

        def load(name):
            return json.loads(directed[name].read_text())

        def first_state(trace, pred):
            for i, s in enumerate(trace["states"]):
                if pred(Check.value(s)):
                    return i
            raise KeyError

        cases = []  # (name, trace file, mutated doc, predicted step, predicted field, expected, actual, kind)
        t = load("fanout_two_run")
        i = first_state(t, lambda s: s["inp"]["op"] == "issue" and s["acc"] and s["st"]["used"] == 4)
        real = Check.value(t["states"][i]["st"]["used"])
        m = copy.deepcopy(t)
        m["states"][i]["st"]["used"] = {"#bigint": str(real + 1)}
        cases.append(("used", "fanout_two_run", m, i, "used", str(real + 1), str(real)))

        i = first_state(t, lambda s: s["inp"]["op"] == "success" and s["st"]["joins"] == 1)
        m = copy.deepcopy(t)
        m["states"][i]["st"]["joins"] = {"#bigint": "0"}
        cases.append(("joins", "fanout_two_run", m, i, "joins", "0", "1"))

        t = load("terminal_run")
        i = first_state(t, lambda s: s["inp"]["op"] == "stop" and s["acc"])
        m = copy.deepcopy(t)
        m["states"][i]["st"]["cause"] = "timeout"
        cases.append(("cause", "terminal_run", m, i, "cause", "timeout", "cancelled"))

        t = load("bad_ticket_run")
        i = first_state(t, lambda s: s["inp"]["op"] == "success" and not s["acc"])
        m = copy.deepcopy(t)
        m["states"][i]["acc"] = True
        cases.append(("acc", "bad_ticket_run", m, i, "acc", "true", "false"))

        t = load("green_run")
        i = first_state(t, lambda s: s["inp"]["op"] == "success" and s["st"]["hasReady"])
        real = Check.value(t["states"][i]["st"]["ready"])
        m = copy.deepcopy(t)
        m["states"][i]["st"]["ready"] = {"#bigint": str(real + 1)}
        cases.append(("ready", "green_run", m, i, "ready", str(real + 1), str(real)))

        for field, name, mutated, step, key, want, got in cases:
            # The exact pristine case must pass its whole oracle first.
            status, out = self.replay_once(f"{name}.{field}.clean.itf.json", doc=load(name))
            pristine_ok = status == 0 and re.search(r"Replayed 1 traces \(flowrun\) leaks=0 bad_frees=0", out)
            if not pristine_ok:
                self.fail("replay-negative", f"pristine {name} did not replay cleanly (exit {status}); no control run")
                continue
            self.ok("replay-negative", f"clean {name} (before the {field} control) replayed: {self.work / 'replay-logs' / f'{name}.{field}.clean.itf.json.log'}")
            status, out = self.replay_once(f"{name}.{field}.mutant.itf.json", doc=mutated)
            first = out.splitlines()[0] if out.splitlines() else ""
            wanted_field = f"field {key}: expected {want} actual {got}"
            good = (status == 1 and re.search(rf" step {step} action \w+ kind STATE_MISMATCH", first)
                    and any(line.strip() == wanted_field for line in out.splitlines()))
            if good:
                self.ok("replay-negative", f"{name}: mutating {field} at step {step} is rejected with '{wanted_field}' (mutant log {self.work / 'replay-logs' / f'{name}.{field}.mutant.itf.json.log'})")
            else:
                self.fail("replay-negative", f"{name}/{field}: expected exit 1 at step {step} with '{wanted_field}', got {status}: {out[:400]}")

        # Malformed traces are rejected; each is a one-edit copy of a clean trace.
        base = load("green_run")
        missing = copy.deepcopy(base)
        del missing["states"][2]["acc"]
        extra = copy.deepcopy(base)
        extra["states"][2]["surplus"] = True
        unknown = copy.deepcopy(base)
        unknown["states"][2]["inp"]["op"] = "frobnicate"
        empty = copy.deepcopy(base)
        empty["states"] = []
        outside = copy.deepcopy(base)
        outside["states"][2]["inp"]["t"]["serial"] = {"#bigint": "999"}
        junk = json.dumps(base).encode() + b" x"
        for name, kwargs, kind in (
            ("missing-observation", {"doc": missing}, "DECODE"),
            ("surplus-variable", {"doc": extra}, "DECODE"),
            ("unknown-operation", {"doc": unknown}, "DECODE"),
            ("out-of-alphabet", {"doc": outside}, "DECODE"),
            ("empty-run", {"doc": empty}, "BAD_TRACE"),
            ("trailing-junk", {"raw": junk}, "PARSE"),
        ):
            # The exact clean green_run must replay in full before each control.
            status, out = self.replay_once(f"green.{name}.clean.itf.json", doc=base)
            if status != 0 or not re.search(r"Replayed 1 traces \(flowrun\) leaks=0 bad_frees=0", out):
                self.fail("replay-negative", f"clean green_run before '{name}' did not replay (exit {status}); control skipped")
                continue
            self.ok("replay-negative", f"clean green_run before '{name}' replayed: {self.work / 'replay-logs' / f'green.{name}.clean.itf.json.log'}")
            status, out = self.replay_once(f"green.{name}.mutant.itf.json", **kwargs)
            good = status == 1 and (kind is None or f"kind {kind}" in out)
            if good:
                self.ok("replay-negative", f"malformed trace '{name}' rejected (exit 1{', ' + kind if kind else ''}; mutant log {self.work / 'replay-logs' / f'green.{name}.mutant.itf.json.log'})")
            else:
                self.fail("replay-negative", f"malformed trace '{name}': exit {status}, output {out[:300]!r}")

    def stage_odin_check(self):
        self.cmd("odin-check", "package", ["odin", "check", PKG, "-no-entry-point", "-vet", "-vet-packages:flowrun"])
        self.cmd("odin-check", "core", ["odin", "check", CORE, "-no-entry-point", "-vet", "-vet-packages:flowcore"])

    def stage_deps(self):
        deps = ROOT / ".agents" / "skills" / "odin-package-design" / "scripts" / "deps.py"
        self.cmd("deps", "flowrun", [sys.executable, deps, "odin/flowrun", "--require", "odin/flowgraph",
                                     "--require", "odin/adapter", "--require", "vendor/miko/agent",
                                     "--require", "odin/httpgrant", "--require", "odin/flowcore",
                                     "--forbid", "odin/cmd", "--forbid", "odin/flowapi", "--forbid", "odin/aicli",
                                     "--forbid", "odin/pdfcli", "--forbid", "odin/cliargs"])
        self.cmd("deps", "flowcore", [sys.executable, deps, "odin/flowcore", "--require", "odin/flowgraph",
                                      "--forbid", "odin/flowrun", "--forbid", "odin/adapter",
                                      "--forbid", "odin/httpgrant", "--forbid", "odin/httpturns",
                                      "--forbid", "odin/agentpolicy", "--forbid", "vendor/miko",
                                      "--forbid", "vendor/odin-http-client"])
        self.cmd("deps", "noko", [sys.executable, deps, "odin/cmd/noko", "--require", "odin/flowrun",
                                  "--require", "odin/flowgraph", "--require", "odin/pdfcli", "--require", "odin/aicli"])

    def native(self, mode):
        # Each package runs its own suite. The minimum is what it holds today, so a
        # test cannot drop out of either one unnoticed.
        for name, package, minimum in (("core", CORE, 45), ("odin-test", PKG, 39)):
            out = self.work / f"native-{mode}-{name}"
            status, output = self.cmd(f"native-{mode}", name, [
                "odin", "test", package, "-vet", "-debug" if mode == "debug" else check_modes.tool(),
                "-define:ODIN_TEST_THREADS=1", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                "-custom-attribute:raven_checked,raven_wrap", f"-out:{out}"])

            count = re.search(r"Finished (\d+) tests in .*?All tests were successful", output)
            if count and package == PKG:
                self.state[f"native-{mode}-tests"] = int(count[1])
            if status == 0 and (not count or int(count[1]) < minimum):
                self.fail(f"native-{mode}", f"missing completed native {name} suite (minimum {minimum})")

    def build(self, mode):
        binary = self.work / f"noko-{mode}"
        self.cmd(f"build-{mode}", "odin-build", [
            "odin", "build", ROOT / "odin" / "cmd" / "noko", "-vet",
            "-vet-packages:main,flowrun,flowcore,flowgraph,aicli,pdfcli,flowapi",
            "-debug" if mode == "debug" else check_modes.tool(), f"-out:{binary}"])
        self.state[f"noko-{mode}"] = binary

    def cli(self, mode):
        binary = self.state.get(f"noko-{mode}")
        if not binary or not Path(binary).exists():
            self.fail(f"cli-{mode}", f"no {mode} noko binary was built")
            return
        status, output = self.cmd(f"cli-{mode}", "workflow-run", [sys.executable, "-B", PKG / "tests" / "check.py", binary], timeout=3600)

        count = re.search(r"^(\d+) checks, 0 failures$", output, re.M)
        if count:
            self.state[f"cli-{mode}-checks"] = int(count[1])
        if status == 0 and (not count or int(count[1]) < 830):
            self.fail(f"cli-{mode}", "missing completed fixture suite (minimum 830)")
        self.cmd(f"cli-{mode}", "local", [sys.executable, "-B", ROOT / "tests" / "workflow_run.py", binary])

    def stage_preserve(self):
        binary = self.state.get(f"noko-{check_modes.last('debug')}")
        if not binary or not Path(binary).exists():
            self.fail("preserve", "no noko binary was built")
            return
        for name in ("flowgraph", "aicli", "pdfcli"):
            self.cmd("preserve", name, [sys.executable, "-B", ROOT / "odin" / name / "tests" / "check.py", binary],
                     timeout=3600)
        # Byte-exact help routing for the neighbours of `workflow run`.
        proc = subprocess.run([str(binary), "workflow", "--help"], capture_output=True, timeout=60)
        want = (ROOT / "odin/flowgraph/tests/workflow_help.golden").read_bytes()
        if proc.returncode == 0 and proc.stdout == want and proc.stderr == b"":
            self.ok("preserve", "noko workflow --help equals odin/flowgraph/tests/workflow_help.golden")
        else:
            self.fail("preserve", f"noko workflow --help differs from odin/flowgraph/tests/workflow_help.golden: {proc.returncode} {proc.stdout!r} {proc.stderr!r}")
        proc = subprocess.run([str(binary), "workflow", "serve", "--help"], capture_output=True, timeout=60)
        golden = (PKG / "tests" / "serve_help.golden").read_bytes()
        if proc.returncode == 0 and proc.stdout == golden and proc.stderr == b"":
            self.ok("preserve", f"noko workflow serve --help is byte-identical to the golden ({len(golden)} bytes)")
        else:
            self.fail("preserve", f"noko workflow serve --help differs from the golden: {proc.returncode} {proc.stdout!r} {proc.stderr!r}")
        for args, want in (
            (["--version"], None),
            (["pdf", "--help"], None),
            (["ai", "--help"], None),
        ):
            # Their exact bytes are asserted by the pdfcli and aicli suites above;
            # here the routing must still reach them with a clean exit and no stderr.
            proc = subprocess.run([str(binary), *args], capture_output=True, timeout=60)
            if proc.returncode == 0 and proc.stdout and proc.stderr == b"":
                self.ok("preserve", f"noko {' '.join(args)} still exits 0 with output and no stderr")
            else:
                self.fail("preserve", f"noko {' '.join(args)}: {proc.returncode} {proc.stderr!r}")

    # -- driver ---------------------------------------------------------------

    def go(self):
        order = check_modes.select([
            ("approved", self.stage_approved), ("tools", self.stage_tools), ("proof", self.stage_proof),
            ("quint-check", self.stage_quint_check), ("quint-test", self.stage_quint_test),
            ("quint-run", self.stage_quint_run), ("random-traces", self.stage_random_traces),
            ("replay-build", self.stage_replay_build), ("replay", self.stage_replay),
            ("replay-negative", self.stage_replay_negative), ("odin-check", self.stage_odin_check),
            ("deps", self.stage_deps), ("native-debug", lambda: self.native("debug")),
            ("native-speed", lambda: self.native("speed")), ("build-debug", lambda: self.build("debug")),
            ("build-speed", lambda: self.build("speed")), ("cli-debug", lambda: self.cli("debug")),
            ("cli-speed", lambda: self.cli("speed")), ("preserve", self.stage_preserve),
        ])
        # Tool selection always runs: every other stage depends on it. A stage
        # that cannot find its tool fails; it is never silently skipped.
        skipped = []
        for name, fn in order:
            if self.stages and name not in self.stages and name != "tools":
                skipped.append(name)
                continue
            print(f"== {name}")
            fn()
        return skipped

    def summary(self, skipped):
        lines = []
        failed = [r for r in self.records if not r[4]]
        for stage, text, status, log, ok in self.records:
            lines.append(f"{'PASS' if ok else 'FAIL'} {stage}: {text} -> exit {status} log {log}")
        for name in skipped:
            lines.append(f"SKIPPED {name}")
        lines.append(f"seed {SEED}; random traces {RANDOM_TRACES} x {RANDOM_STEPS} steps; work {self.work}")
        lines.append(f"{len(self.records) - len(failed)} passed, {len(failed)} failed, {len(skipped)} skipped")
        text = "\n".join(lines) + "\n"
        (self.work / "summary.log").write_text(text)
        print("\n" + text)
        print(f"summary: {self.work / 'summary.log'}")
        return 1 if failed else (3 if skipped else 0)

    def write_tests_md(self, path):
        """Record a complete green run: exact commands, seeds, counts, logs, statuses."""
        counts = self.state.get("coverage", {})
        lines = [
            "# odin/flowrun verification record",
            "",
            "Written by `python3 -B odin/flowrun/check.py` only after every stage",
            "ran to a zero exit (no skipped stages). Foreground, from the repository root. Scratch and logs live under",
            f"`{self.work.relative_to(ROOT)}`; every command's complete log path is listed below.",
            "",
            f"* Seed `{SEED}`; `{RANDOM_TRACES}` random traces of up to `{RANDOM_STEPS}` steps (`raven quint simulate`).",
            f"* Directed Quint traces: `{len(self.state.get('directed', []))}`; random ITF traces replayed: `{len(self.state.get('random', []))}`.",
            f"* Modes: {check_modes.describe()}. Native tests: debug `{self.state.get('native-debug-tests')}`, optimized `{self.state.get('native-speed-tests', 'release run only')}`.",
            f"* Production CLI checks: debug `{self.state.get('cli-debug-checks')}`, optimized `{self.state.get('cli-speed-checks', 'release run only')}`.",
            f"* Replay coverage counts ({self.work / 'coverage.json'}):",
            "",
            "```json",
            json.dumps(counts, indent=1, sort_keys=True),
            "```",
            "",
            "## Commands, statuses and logs",
            "",
            "| Result | Stage | Command or note | Exit | Complete log |",
            "| --- | --- | --- | --- | --- |",
        ]
        for stage, text, status, log, ok in self.records:
            lines.append(f"| {'PASS' if ok else 'FAIL'} | {stage} | `{text.replace('|', '/')}` | {status} | `{log}` |")
        lines += ["", "## Negative-control logs (clean before every mutant)", ""]
        lines += [f"* `{p}`" for p in self.state.get("replay_logs", [])]
        lines += ["", "CLI oracle controls (clean case, then one mutation) print `CLEAN` and `MUTANT` lines",
                  "in the `cli-debug`/`cli-speed` `workflow-run` logs above.", ""]
        # Record portable commands even when mise lives on an external volume.
        report = "\n".join(lines).replace(str(self.quint), "quint")
        report = report.replace(str(ROOT) + "/", "")
        report = report.replace(str(Path.home()) + "/", "~/")
        Path(path).write_text(report)
        print(f"tests record: {path}")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--stage", action="append", default=[], choices=STAGES, help="run only these stages (the gate then exits 3)")
    parser.add_argument("--write-tests-md", action="store_true",
                        help="accepted for compatibility; tests.md is written by default after a complete green run")
    parser.add_argument("--no-write-tests-md", action="store_true", help="do not write odin/flowrun/tests.md")
    args = parser.parse_args()
    check = Check(args.stage)
    try:
        skipped = check.go()
        code = check.summary(skipped)
        if code == 0 and not args.no_write_tests_md:
            check.write_tests_md(PKG / "tests.md")
        return code
    finally:
        check.cleanup()


if __name__ == "__main__":
    sys.exit(main())
