#!/usr/bin/env python3
"""Strict independent checks for odin/planhost (single admission decision).

Run from the pinned mise environment, foreground, to a terminal exit:

    mise exec -- python -B odin/planhost/check.py

Every stage runs a command (or a short Python check) to completion; its
command line, exit status and complete log path are recorded in the
summary under the run directory (.raven/noko-planhost-terra/check.XXXX).
Exit status is strict:

  * 0  every stage passed, including the loopback GraphQL differential;
  * 3  incomplete: everything passed except a stage the sandbox made
       impossible (loopback bind denied). Never a pass;
  * 1  any failure (including missing tools).

Stages: approved-input digests (proofs/design/review are hashed, never
written), tool pinning, Lean proof with axiom audit, Quint check/test/
run, random ITF traces, production replay in both Odin modes, isolated
pristine/mutant/restored replay controls, native Odin tests in both
modes (allocation sweeps and failure paths included), dependency
closure, and the existing CLI differential (tests/check.py) whose
loopback section is the GraphQL consumer evidence. The command never
invokes `mise run test`. Scratch lives under .raven and the
checkout-hashed build root; TMPDIR/TMP/TEMP point at a private run
directory that this script alone removes.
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

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "odin" / "planhost"
MODEL = PKG / "model.qnt"
sys.path.insert(0, str(ROOT / "scripts"))
from odin_paths import build_dir  # noqa: E402
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
from quint_version import pinned_quint_version  # noqa: E402
from trace_refusals import REFUSALS, capture, verdict as refusal_verdict  # noqa: E402

APPROVED = {
    "odin/planhost/design.md": "7f325b764e6f6903c19e4d6645e5f7daa0cdfd07465366eb5da890cb20bd0008",
    "odin/planhost/proofs/Planhost.lean": "597a498248c78b58c9989ff3bb615fa717eeaf87ac0b7bee8f991080e1c42e2d",
    "odin/planhost/design-review.md": "c59a0582ab6cb871e7438ab268b9a4b99fea11b7a30a660b526a15883422f460",
}
SEED = 12345
RANDOM_TRACES = 100
RANDOM_STEPS = 40


def sha256(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()


class Check:
    def __init__(self):
        self.records = []  # (stage, text, status, log, ok)
        self.incomplete = False
        base = ROOT / ".raven" / "noko-planhost-terra"
        base.mkdir(parents=True, exist_ok=True)
        self.work = Path(tempfile.mkdtemp(prefix="check.", dir=base))
        try:
            self.tmp_root = Path(tempfile.mkdtemp(prefix="run.", dir=build_dir(ROOT)))
        except OSError:
            self.tmp_root = Path(tempfile.mkdtemp(prefix="run.", dir=self.work))
        self.env = dict(os.environ, TMPDIR=str(self.tmp_root), TMP=str(self.tmp_root),
                        TEMP=str(self.tmp_root))
        self.quint = None
        self.state = {}

    def cleanup(self):
        shutil.rmtree(self.tmp_root, ignore_errors=True)

    def cmd(self, stage, name, argv, *, timeout=1800, expect=0):
        log = self.work / f"{stage}.{name}.log"
        text = " ".join(str(a) for a in argv)
        started = time.monotonic()
        try:
            proc = subprocess.run([str(a) for a in argv], cwd=ROOT, env=self.env,
                                  timeout=timeout, stdin=subprocess.DEVNULL,
                                  stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
            status, out = proc.returncode, proc.stdout.decode("utf-8", "replace")
        except subprocess.TimeoutExpired as e:
            status, out = 124, (e.stdout or b"").decode("utf-8", "replace") + "\nTIMED OUT (not a pass)\n"
        except OSError as e:
            status, out = 127, f"cannot run: {e.__class__.__name__}\n"
        log.write_text(f"$ {text}\n{out}\nexit {status} after {time.monotonic() - started:.1f}s\n")
        ok = status == expect
        self.records.append((stage, text, status, log, ok))
        print(f"  [{'ok' if ok else 'FAIL'}] {stage}: {text} -> exit {status} ({log})", flush=True)
        return status, out

    def note(self, stage, what, ok=True, incomplete=False):
        log = self.work / f"{stage}.note-{len(self.records):03d}.log"
        log.write_text(what + "\n")
        self.records.append((stage, what, 0 if ok else 1, log, ok))
        if incomplete:
            self.incomplete = True
        print(f"  [{'ok' if ok else 'FAIL'}] {stage}: {what}", flush=True)

    # -- stages -----------------------------------------------------------

    def stage_approved(self):
        for rel, want in APPROVED.items():
            got = sha256(ROOT / rel)
            self.note("approved", f"{rel} digest {'matches' if got == want else f'CHANGED {got} != {want}'}",
                      got == want)
        first = (PKG / "design-review.md").read_text().splitlines()
        self.note("approved", "design-review.md line one is APPROVED",
                  bool(first) and first[0] == "APPROVED")

    def find_quint(self):
        version = pinned_quint_version(ROOT)
        magics = {b"\xcf\xfa\xed\xfe", b"\xfe\xed\xfa\xcf", b"\xca\xfe\xba\xbe", b"\xbe\xba\xfe\xca"}
        for entry in self.env.get("PATH", "").split(os.pathsep):
            path = Path(entry) / "quint"
            if not (path.is_file() and os.access(path, os.X_OK)):
                continue
            try:
                with open(path.resolve(), "rb") as handle:
                    head = handle.read(4)
            except OSError:
                continue
            if head not in magics:
                continue
            try:
                result = subprocess.run([str(path.resolve()), "--version"], capture_output=True,
                                        text=True, timeout=60, env=self.env)
            except (OSError, subprocess.TimeoutExpired):
                continue
            if result.returncode == 0 and result.stdout.strip() == version:
                return path.resolve()
        return None

    def stage_tools(self):
        self.quint = self.find_quint()
        if self.quint is None:
            self.note("tools", "no standalone Mach-O quint on PATH matching mise.toml (missing tool is a failure)", False)
            return
        self.env["PATH"] = str(self.quint.parent) + os.pathsep + self.env.get("PATH", "")
        self.note("tools", f"quint {self.quint}")
        raven = ROOT / ".raven" / "raven"
        self.note("tools", f"raven {raven}", raven.is_file() and os.access(raven, os.X_OK))
        self.cmd("tools", "odin-version", ["odin", "version"])
        self.cmd("tools", "quint-version", [self.quint, "--version"])

    def stage_proof(self):
        status, out = self.cmd("proof", "lean", [ROOT / ".raven" / "raven", "lean", "prove",
                                                  PKG / "proofs" / "Planhost.lean"])
        pattern = r"axiom audit ok: .*\(\d+ declarations, [1-9]\d* theorems?, only propext/Classical.choice/Quot.sound\)"
        self.note("proof", "successful axiom audit line present", status == 0 and bool(re.search(pattern, out)))
        self.cmd("proof", "design-gate", ["sh", "scripts/verify-design.sh", "planhost"])

    def stage_quint_check(self):
        self.cmd("quint-check", "raven", [ROOT / ".raven" / "raven", "quint", "check", MODEL])

    def stage_quint_test(self):
        if self.quint is None:
            self.note("quint-test", "quint missing; directed traces unavailable", False)
            return
        out = self.work / "directed"
        out.mkdir(exist_ok=True)
        self.cmd("quint-test", "directed", [self.quint, "test", MODEL, "--match", "_run$",
                                            "--backend", "rust", f"--seed={SEED}",
                                            "--out-itf", f"{out}/{{test}}.itf.json"])
        found = sorted(out.glob("*_run.itf.json"))
        declared = set(re.findall(r"^\s*run\s+(\w+_run)\s*=", MODEL.read_text(), re.M))
        names = {p.name[: -len(".itf.json")] for p in found}
        self.note("quint-test", f"directed traces {sorted(names)} vs declared {sorted(declared)}",
                  names == declared and len(found) >= 4)
        for path in found:
            trace = json.loads(path.read_text())
            meta = trace.get("#meta", {})
            ok = (Path(meta.get("source", "")).resolve() == MODEL.resolve() and meta.get("status") == "ok"
                  and len(trace.get("states", [])) >= 2 and trace["states"][0].get("op") == "init")
            if not ok:
                self.note("quint-test", f"invalid witness metadata in {path.name}", False)
        self.state["directed"] = found

    def stage_quint_run(self):
        if self.quint is None:
            self.note("quint-run", "quint missing; invariant run unavailable", False)
            return
        self.cmd("quint-run", "invariant", [self.quint, "run", MODEL, "--invariant=safe",
                                            "--max-samples=1000", "--max-steps=40",
                                            f"--seed={SEED}", "--backend", "rust", "--verbosity=1"],
                 timeout=3600)

    def stage_random(self):
        status, out = self.cmd("random", "simulate", [ROOT / ".raven" / "raven", "quint", "simulate",
                                                      MODEL, "safe", RANDOM_TRACES, RANDOM_STEPS, SEED])
        match = re.search(r"^ITF directory (\S+)", out, re.M)
        if status != 0 or not match:
            self.note("random", "no ITF directory reported by raven quint simulate", False)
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
        self.note("random", f"{len(nonempty)} nonempty of {len(traces)} traces, seed {SEED}",
                  len(traces) == RANDOM_TRACES and len(nonempty) == RANDOM_TRACES)
        self.state["random"] = nonempty

    def coverage(self, paths):
        seen = {"surf": set(), "fix": set(), "prof": set(), "op": set()}
        for path in paths:
            for row in json.loads(Path(path).read_text())["states"]:
                for key in seen:
                    if isinstance(row.get(key), str):
                        seen[key].add(row[key])
        return seen

    def stage_replay(self):
        binaries = {}
        for mode, flags in check_modes.select((("debug", ["-debug", "-o:none"]), ("speed", ["-o:speed"]))):
            binary = self.work / f"replay-{mode}"
            self.cmd("replay-build", mode, ["odin", "build", PKG / "replay", "-vet", *flags,
                                            f"-out:{binary}"])
            binaries[mode] = binary
        refusal = next(case for case in REFUSALS if case.package == "planhost")
        for mode, exe in binaries.items():
            label = f"{refusal.id}-{mode}"
            ok = capture(refusal, exe, self.work, label=label, env=self.env)
            self.note("replay", f"{mode} unchanged inspect dispatch refusal ({self.work / (label + '.json')})", ok)
        directed, random = self.state.get("directed", []), self.state.get("random", [])
        if not directed or not random:
            self.note("replay", "directed and random traces are both required", False)
            return
        seen = self.coverage([*directed, *random])
        need = {"surf": {"validate", "inspect", "serve", "run"},
                "fix": {"fanout", "agent", "bad", "dup", "revbranch"},
                "prof": {"check", "nocheck"},
                "op": {"init", "open", "project", "release", "run"}}
        missing = {k: sorted(v - seen[k]) for k, v in need.items() if v - seen[k]}
        self.note("replay", f"positive coverage over directed+random (missing: {missing})", not missing)
        for mode, exe in binaries.items():
            for kind, traces in (("directed", directed), ("random", random)):
                status, output = self.cmd("replay", f"{kind}-{mode}", [exe, *traces], timeout=3600)
                expected = f"Replayed {len(traces)} traces (planhost) leaks=0 bad_frees=0"
                self.note("replay", f"clean {kind} replay in {mode}: {expected}",
                          status == 0 and output.splitlines().count(expected) == 1)

            # Same admitted owner and projected effect in every case. Only
            # the final operation's surface changes. A mismatch after dispatch
            # is too late and must not count as rejection.
            witness = json.loads((PKG / "tests" / "read_dispatch.itf.json").read_text())
            for label in ("baseline", "validate", "inspect", "serve", "restored"):
                surface = "run" if label in ("baseline", "restored") else label
                witness["states"][2]["surf"] = surface
                path = self.work / f"{mode}-{label}.itf.json"
                path.write_text(json.dumps(witness))
                accepted = surface == "run"
                code, output = self.cmd("replay", f"{mode}-{label}", [exe, path],
                                        timeout=20, expect=0 if accepted else 1)
                if accepted:
                    marker = "Replayed 1 traces (planhost) leaks=0 bad_frees=0"
                    good = code == 0 and output.splitlines().count(marker) == 1
                else:
                    good = refusal_verdict(refusal, path, code, output) is not None
                self.note("replay", f"{mode} {label} dispatch boundary", good)

    def stage_mutants(self):
        """Isolated pristine/mutant/restored replay controls (design.md).

        Each case truncates a directed witness at the first diverging
        action, runs the pristine copy (must pass), the mutated copy
        (must fail at that step with exactly the predicted field
        mismatches), and the restored copy (must pass). Approved files
        outside the copied production sources are never touched.
        """
        directed = {p.name[: -len(".itf.json")]: p for p in self.state.get("directed", [])}
        cases = [
            ("admission-bypass", "denial_run", 1,
             lambda s: s.get("op") == "open" and s.get("fix") == "agent" and s.get("prof") == "nocheck",
             "planhost/planhost.odin",
             "if d = fp.admit(&plan, caps); d.code != .None {",
             "if d = fp.admit(&plan, caps); false {",
             [("plan", "", "agent"), ("published", "false", "true"), ("diag", "deniedAgent", ""),
              ("entry", "-1", "0"), ("edges", "", "0>1"), ("stepNodes", "", "0,1"),
              ("nodeUses", "", "1,1"), ("maxIssues", "0", "256"), ("revTag", "", "agent")]),
            ("swapped-wave-endpoint", "wave_run", 1,
             lambda s: s.get("op") == "open" and s.get("fix") == "fanout",
             "planhost/view.odin",
             "dst.edge_to[dst.edge_count] = u32(e.join)",
             "dst.edge_to[dst.edge_count] = u32(e.source)",
             [("edges", "0>1,1>2", "0>1,1>0")]),
            ("lost-related-location", "rejection_run", 2,
             lambda s: s.get("op") == "open" and s.get("fix") == "dup",
             "planhost/planhost.odin",
             "\tif d.code != .None {\n\t\treturn nil, d\n\t}",
             "\tif d.code != .None {\n\t\td.has_related = false\n\t\treturn nil, d\n\t}",
             [("hasRelated", "true", "false")]),
            ("wrong-projected-prompt", "run_boundary_run", 6,
             lambda s: s.get("op") == "run" and s.get("fix") == "agent",
             "flowplan/execution.odin",
             'case .Incoming: return {incoming,""}, {}',
             'case .Incoming: return {"wrong-prompt",""}, {}',
             [("prompt", "hi", "wrong-prompt")]),
        ]
        if not fault_controls.wanted("test:planhost", [
                (name, ROOT / "odin" / rel, old) for name, _, _, rel, old, *_ in cases]):
            return
        work = self.work / "mutants"
        base = work / "odin" / "planhost"
        work.mkdir(parents=True, exist_ok=True)
        (work / "vendor").symlink_to(ROOT / "vendor", target_is_directory=True)
        # Copy non-test sources in the replay dependency closure, preserving
        # the layout for relative imports. Replay drives flowplan/local through
        # flowrun and compiles flowplan's command projection support.
        originals = {}
        for sub in ("planhost", "flowplan", "flowrun", "flowcore", "flowgraph", "adapter", "profilemodels", "agentaccess",
                    "agentpolicy", "httpgrant", "httpturns", "turnprofile", "datastep",
                    "statestep", "cachepolicy", "stdoutprojection", "launchvalues",
                    "connectors/resend/spec", "connectors/googleservice/spec", "connectors/gcsreader/spec",
                    "connectors/documentocr/operands", "connectors/documentocr/spec",
                    "connectors/wrike/admin", "connectors/wrike/operands", "connectors/wrike/reader",
                    "connectors/wrike/spec", "connectors/wrike/wire", "connectors/wrike/writer",
                    "authusers/strictjson"):
            for path in sorted((ROOT / "odin" / sub).rglob("*.odin")):
                if path.name.endswith("_test.odin"):
                    continue
                rel = Path(sub) / path.relative_to(ROOT / "odin" / sub)
                dest = work / "odin" / rel
                dest.parent.mkdir(parents=True, exist_ok=True)
                originals[rel] = path.read_bytes()
                dest.write_bytes(originals[rel])
        for asset in ("v1.json", "v1beta3.json"):
            rel = Path("connectors/documentocr/spec") / asset
            shutil.copyfile(ROOT / "odin" / rel, work / "odin" / rel)

        for name, trace_name, at, pred, rel_name, old, new, fields in cases:
            if trace_name not in directed:
                self.note("mutants", f"{name}: witness trace {trace_name} missing", False)
                continue
            doc = json.loads(directed[trace_name].read_text())
            index = next((i for i, s in enumerate(doc["states"]) if pred(s)), None)
            if index != at:
                self.note("mutants", f"{name}: expected witness at step {at} in {trace_name}, found {index}", False)
                continue
            witness_doc = dict(doc, states=doc["states"][: index + 1])
            witness = work / f"{name}.itf.json"
            witness.write_text(json.dumps(witness_doc))
            action = witness_doc["states"][-1]["op"]
            target = work / "odin" / rel_name
            original = originals[Path(rel_name)].decode()
            if original.count(old) != 1:
                self.note("mutants", f"{name}: mutation anchor not unique in {rel_name}", False)
                continue
            for stage in ("original", "mutant", "restored"):
                target.write_text(original.replace(old, new) if stage == "mutant" else original)
                runner = work / f"{name}-{stage}"
                status, _ = self.cmd("mutants", f"{name}-{stage}-build",
                                     ["odin", "build", base / "replay", "-vet", "-debug",
                                      *check_modes.plain(), f"-out:{runner}"], timeout=600)
                if status != 0:
                    self.note("mutants", f"{name}/{stage}: replay build failed", False)
                    continue
                label = f"{name}.{stage}"
                log = self.work / f"mutants.{label}.log"
                rc, output = self.cmd("mutants", label, [runner, witness], timeout=300,
                                      expect=1 if stage == "mutant" else 0)
                if stage == "mutant":
                    first = output.splitlines()[0] if output.splitlines() else ""
                    got_fields = [ln.strip() for ln in output.splitlines()
                                  if ln.strip().startswith("field ")]
                    want_fields = [f"field {k}: expected {e} actual {a}".rstrip() for k, e, a in fields]
                    good = (rc == 1
                            and first == f"{witness} step {index} action {action} kind STATE_MISMATCH"
                            and got_fields == want_fields
                            and not re.search(r"(?i)panic|signal|bad.free|leak|assertion", output))
                    self.note("mutants",
                              f"{name}: mutant rejected at step {index} with {want_fields} (log {log})",
                              good)
                else:
                    self.note("mutants", f"{name}/{stage}: pristine replay passes (log {log})",
                              rc == 0 and output.strip() == "Replayed 1 traces (planhost) leaks=0 bad_frees=0")
            restored_ok = target.read_bytes() == originals[Path(rel_name)]
            self.note("mutants", f"{name}: source restored byte-identical", restored_ok)

    def stage_native(self):
        # Lean/Odin differential: proofs/Planhost.lean boundary vectors
        # are pinned against native constants and decisions by
        # test_lean_boundary_vectors_native; the kernel side runs in the
        # proof stage. Both Odin modes run here with memory tracking.
        for pkg, minimum in ((PKG, 13), (PKG / "cli", 12)):
            for mode, flags in check_modes.select((("debug", ["-debug"]), ("speed", ["-o:speed"]))):
                label = f"{pkg.name}-{mode}"
                status, output = self.cmd("native", label, [
                    "odin", "test", pkg, "-vet", *flags,
                    "-define:ODIN_TEST_THREADS=1",
                    "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                    f"-out:{self.work / label}"], timeout=1800)
                count = re.search(r"Finished (\d+) tests in .*All tests were successful", output)
                self.note("native", f"{label}: at least {minimum} tests successful",
                          status == 0 and bool(count) and int(count[1]) >= minimum)

    def stage_deps(self):
        deps = ROOT / ".agents" / "skills" / "odin-package-design" / "scripts" / "deps.py"
        self.cmd("deps", "planhost", [sys.executable, deps, "odin/planhost",
                                      "--require", "odin/flowplan",
                                      "--forbid", "odin/flowrun", "--forbid", "odin/flowapi",
                                      "--forbid", "odin/adapter", "--forbid", "vendor/miko",
                                      "--forbid", "odin/cmd"])
        self.cmd("deps", "planhost-cli", [sys.executable, deps, "odin/planhost/cli",
                                          "--require", "odin/planhost",
                                          "--require", "odin/flowplan",
                                          "--require", "odin/flowplan/local",
                                          "--require", "odin/flowrun",
                                          "--require", "odin/runhost",
                                          "--require", "odin/reviewpersist"])
        self.cmd("deps", "flowgraph", [sys.executable, deps, "odin/flowgraph",
                                       "--require", "odin/planhost",
                                       "--require", "odin/flowplan",
                                       "--forbid", "odin/flowapi", "--forbid", "odin/adapter",
                                       "--forbid", "vendor/miko"])
        self.cmd("deps", "flowapi", [sys.executable, deps, "odin/flowapi",
                                     "--require", "odin/flowgraph",
                                     "--forbid", "odin/adapter", "--forbid", "vendor/miko"])
        self.cmd("deps", "cmd-noko", [sys.executable, deps, "odin/cmd/noko",
                                      "--require", "odin/planhost/cli",
                                      "--require", "odin/flowapi",
                                      "--require", "odin/flowgraph",
                                      "--require", "odin/flowplan"])
        # Linked-binary surface: record native libraries (otool -L) and
        # confirm planhost admission symbols are reachable in the debug
        # binary (design.md: check linked symbols in a debug build).
        binary = self.work / "noko-debug"
        status, _ = self.cmd("deps", "build-debug", ["odin", "build", "odin/cmd/noko",
                                                     "-vet", "-debug", f"-out:{binary}"])
        if status == 0:
            self.cmd("deps", "otool", ["otool", "-L", binary], expect=0)
            _, nm_out = self.cmd("deps", "nm", ["nm", binary], expect=0)
            self.note("deps", "debug binary reaches planhost.open and cli execute_run",
                      "_planhost::open" in nm_out and "_cli::execute_run" in nm_out)

    def stage_cli(self):
        # Existing differential script builds both modes and covers
        # validate/inspect/run/serve plus loopback GraphQL. Exit 3 from
        # it means the loopback section was sandbox-blocked: incomplete,
        # never a pass.
        log = self.work / "cli.differential.log"
        started = time.monotonic()
        try:
            proc = subprocess.run([sys.executable, "-B", PKG / "tests" / "check.py"],
                                  cwd=ROOT, env=self.env, timeout=4800,
                                  stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                  stderr=subprocess.STDOUT)
            status, out = proc.returncode, proc.stdout.decode("utf-8", "replace")
        except subprocess.TimeoutExpired as e:
            status, out = 124, (e.stdout or b"").decode("utf-8", "replace") + "\nTIMED OUT\n"
        log.write_text(f"$ {sys.executable} -B odin/planhost/tests/check.py\n{out}\n"
                       f"exit {status} after {time.monotonic() - started:.1f}s\n")
        ok = status in (0, 3) and "failures: 0" in out
        self.records.append(("cli", "tests/check.py differential", status, log, ok))
        print(f"  [{'ok' if ok else 'FAIL'}] cli: tests/check.py -> exit {status} ({log})", flush=True)
        if status == 3 and "failures: 0" in out:
            self.incomplete = True
            print("  [INCOMPLETE] cli: loopback bind sandbox-blocked; differential passed otherwise", flush=True)

    def go(self):
        print(f"planhost checks: run directory {self.work}", flush=True)
        print(f"temporary directory {self.tmp_root}", flush=True)
        try:
            self.stage_approved()
            self.stage_tools()
            self.stage_proof()
            self.stage_quint_check()
            self.stage_quint_test()
            self.stage_quint_run()
            self.stage_random()
            self.stage_replay()
            self.stage_mutants()
            self.stage_native()
            self.stage_deps()
            self.stage_cli()
        except Exception as exc:  # never let a harness crash read as a pass
            self.note("harness", f"exception aborted remaining stages: {exc!r}", False)
        finally:
            failures = [r for r in self.records if not r[4]]
            summary = self.work / "summary.log"
            lines = [f"stage: {s}\n  $ {t}\n  exit {rc} log: {log}"
                     for s, t, rc, log, _ in self.records]
            lines.append(f"checks: {len(self.records)}, failures: {len(failures)}")
            for s, t, rc, log, _ in failures:
                lines.append(f"FAIL {s}: {t} (exit {rc}, log {log})")
            code = 1 if failures else (3 if self.incomplete else 0)
            lines.append(f"result: exit {code} ({'all stages passed' if code == 0 else 'INCOMPLETE (sandbox-blocked stage)' if code == 3 else 'FAILED'})")
            summary.write_text("\n".join(lines) + "\n")
            print("\n".join(lines[-3:]), flush=True)
            print(f"summary log: {summary}", flush=True)
            self.cleanup()
        return code


if __name__ == "__main__":
    sys.exit(Check().go())
