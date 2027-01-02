"""Gate for `noko workflow git-finalize`: package boundaries, Lean, unit tests with seeded
defects, Quint with production replay and targeted mutants, and the real CLI in debug and
-o:speed against private local Git repositories.

Run through `.raven/raven builds run` so RAVEN_RUN_DIR is private scratch. Complete logs and
a summary stay under .raven. Everything is synthetic and offline: every repository, store and
home lives below the run directory. No live provider, no network, no user repository.

The crash cuts use a separate debug binary built with -define:GF_DRIVER=true. The shipped
binaries contain no such switch."""
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import stat
import struct
import subprocess
import sys
import tempfile
import time
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
PKG = ROOT / "odin/gitfinalize"
DEPS = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
GIT = "/usr/bin/git"
SEEDS = 12
STEPS = 10
VET = "-vet-packages:main,operator,gitfinalize"
REF = "refs/heads/noko-finalize/job"
FORBID_PURE = ["odin/runhost", "odin/runstore", "odin/flowrun", "odin/runstate", "odin/adapter", "odin/cmd",
               "odin/aicli", "odin/operator", "odin/planhost", "odin/tui", "odin/flowapi", "vendor/miko"]

UNIT_CONTROLS = {
    "drop_generation": "select_requires_every_field",
    "drop_workspace": "select_requires_every_field",
    "drop_claim": "publication_requires_every_guard",
    "observed_for_p": "recovery_table_is_exact",
    "accept_c_without_intent": "recovery_table_is_exact",
    "retry_at_c": "reconcile_at_c_never_sends_cas",
}
REPLAY_CONTROLS = {
    "drop_generation": "reason",
    "drop_workspace": "reason",
    "drop_claim": "reason",
    "observed_for_p": "decision",
    "accept_c_without_intent": "decision",
    "retry_at_c": "decision",
}


def main():
    faults = fault_controls.wanted("verify:git-finalize", [
        ("Lean false theorem", PKG / "proofs/Verified.lean", "end Verified"),
        *fault_controls.defines("GITFINALIZE_MUTANT", dict.fromkeys([*UNIT_CONTROLS, *REPLAY_CONTROLS]), PKG),
    ])
    os.chdir(ROOT)
    scratch = os.environ.get("RAVEN_RUN_DIR")
    if not scratch:
        sys.exit("run through .raven/raven builds run so RAVEN_RUN_DIR names private scratch")
    if not os.access(GIT, os.X_OK):
        sys.exit("fail closed: the fixed Git executable " + GIT + " is unavailable")
    (ROOT / ".raven").mkdir(exist_ok=True)
    evidence = Path(tempfile.mkdtemp(prefix="git-finalize-check.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="git-finalize-bin.", dir=scratch))
    summary = {"steps": []}
    print("evidence", evidence.relative_to(ROOT), flush=True)

    def run(name, argv, env=None, expect_fail=False, timeout=1800, cwd=ROOT):
        log = evidence / (name + ".log")
        merged = dict(os.environ, **(env or {}))
        with log.open("x") as output:
            try:
                code = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                      timeout=timeout, env=merged, cwd=cwd).returncode
            except subprocess.TimeoutExpired:
                code = None
        text = log.read_text(errors="replace")
        if code is None:
            raise RuntimeError(name + " timed out\n" + text[-1500:])
        summary["steps"].append({"name": name, "exit": code, "expected_failure": expect_fail, "log": str(log.relative_to(ROOT))})
        print(name, "exit", code, "(expected failure)" if expect_fail else "", flush=True)
        if (code != 0) != expect_fail:
            raise RuntimeError(name + " failed:\n" + text[-2500:])
        return text

    def require(ok, detail):
        if not ok:
            raise ValueError(detail)

    # ---- package boundaries (before) --------------------------------------------------------------------------
    forbid = [x for f in FORBID_PURE for x in ("--forbid", f)]
    run("deps-gitfinalize", [sys.executable, "-B", DEPS, PKG, *forbid])
    run("deps-replay", [sys.executable, "-B", DEPS, PKG / "replay", "--require", "odin/gitfinalize", "--require", "vendor/raven/quint-odin",
                        "--forbid", "odin/runhost", "--forbid", "odin/runstore", "--forbid", "odin/flowrun", "--forbid", "odin/adapter",
                        "--forbid", "odin/cmd"])
    run("deps-runhost", [sys.executable, "-B", DEPS, ROOT / "odin/runhost", "--require", "odin/gitfinalize"])
    run("deps-cli", [sys.executable, "-B", DEPS, ROOT / "odin/cmd/noko", "--require", "odin/runhost", "--require", "odin/operator"])
    banned = ("getenv", "core:os", "core:c/libc", "posix.", "fork", "posix_spawn", "execv", "open(",
              "socket", "connect(", "process.", "unlink", "mkdir", "adapter", "runhost", "runstore")
    for source in sorted(PKG.glob("*.odin")):
        if source.name.endswith("_test.odin"):
            continue
        code = "\n".join(line.split("//")[0] for line in source.read_text().splitlines())
        for word in banned:
            require(word not in code, f"{source.name} uses {word}")
        for imported in re.findall(r'^\s*import\s+(?:\w+\s+)?"([^"]+)"', code, re.M):
            require(imported == "base:intrinsics", f"{source.name} imports {imported}")

    # ---- Lean: runnable theorem, no holes, audited axioms ------------------------------------------------------
    lean = PKG / "proofs/Verified.lean"
    body = "\n".join(l for l in lean.read_text().splitlines() if not l.lstrip().startswith("--"))
    for word in ("sorry", "admit", "axiom", "native_decide", "partial", "unsafe"):
        require(re.search(r"\b" + word + r"\b", body) is None, "proof uses " + word)
    text = run("lean", [ROOT / ".raven/raven", "lean", "prove", lean])
    require("sorryAx" not in text, "proof depends on sorryAx")
    if faults:
        broken = work / "VerifiedFalse.lean"
        broken.write_text(lean.read_text().replace("end Verified", "example : observe true Phase.pending Tip.isC = Act.sendCas := by decide\n\nend Verified"))
        text = run("lean-false-theorem", [ROOT / ".raven/raven", "lean", "prove", broken], expect_fail=True)
        require("error" in text.lower(), "a false statement was accepted by the prover")

    # ---- unit tests (checked memory, both modes) and seeded defects -------------------------------------------------
    for mode in check_modes.select(("none", "speed")):
        run(f"unit-{mode}", ["odin", "test", PKG, "-vet", f"-o:{mode}", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                             "-define:ODIN_TEST_THREADS=1", f"-out:{work}/unit-{mode}"])
    for mutant, test in UNIT_CONTROLS.items() if faults else ():
        text = run("unit-control-" + mutant, ["odin", "test", PKG, "-vet", "-o:none", f"-define:GITFINALIZE_MUTANT={mutant}",
                                                "-define:ODIN_TEST_THREADS=1", f"-out:{work}/unit-control-{mutant}"], expect_fail=True)
        require(test in text, f"control {mutant} did not fail {test}")
    run("unit-operator", ["odin", "test", ROOT / "odin/operator", "-o:none", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                          "-define:ODIN_TEST_THREADS=1", f"-out:{work}/unit-operator"])
    for mode in check_modes.select(("none", "speed")):
        binary = work / ("consumer-" + mode)
        run("consumer-build-" + mode, ["odin", "build", ROOT / "tests/operator_consumer", "-vet", "-vet-packages:main", f"-o:{mode}", f"-out:{binary}"])
        run("consumer-run-" + mode, [binary])

    # ---- Quint: check, witnesses, seeded traces, replay through production, mutants -------------------------------
    model = PKG / "model.qnt"
    run("quint-check", [ROOT / ".raven/raven", "quint", "check", model])
    out = run("quint-witnesses", ["quint", "test", model, "--backend", "rust", "--match", "_run$",
                                   "--out-itf", str(evidence / "{test}.itf.json")])
    require("passing" in out and "failing" not in out, "witness runs did not all pass")
    traces = sorted(evidence.glob("*_run*.itf.json"))
    require(len(traces) >= 19, f"expected a trace per witness, found {len(traces)}")
    witnesses = len(traces)
    for seed in range(1, SEEDS + 1):
        target = evidence / f"seed-{seed}.itf.json"
        run(f"quint-seed-{seed}", ["quint", "run", model, "--backend", "rust", "--invariant", "safe", "--max-steps", str(STEPS),
                                    "--max-samples", "20", "--seed", str(seed), "--out-itf", str(target)])
        traces.append(target)
    reasons = set()
    for trace in traces[:witnesses]:
        for state in json.loads(trace.read_text())["states"]:
            reasons.add((state["s"]["phase"], state["s"]["decision"], state["s"]["reason"]))
    for need in (("Done", "Return_Done", "Done"), ("Pending", "Send_Cas", "Unchanged"), ("Pending", "Settle_Done", "None"),
                 ("Pending", "Deny", "Revoked"), ("Pending", "Deny", "Cancelled"), ("Pending", "Deny", "Stale_Owner"),
                 ("Pending", "Record_Conflict", "Divergent"), ("Conflict", "Report_Divergence", "Conflict"),
                 ("Done", "Report_Divergence", "Drift"), ("Absent", "Report_Unknown", "Unknown"), ("Absent", "Deny", "No_Intent"),
                 ("Absent", "Select", "Lineage")):
        require(need in reasons, f"no witness covers {need}")
    for drive, bad in (("driveDone", "neverDone"), ("driveConflict", "neverConflict"), ("driveDenied", "neverDenied")):
        def directed(label, invariant, expect_fail=False):
            return run(label, ["quint", "run", model, "--backend", "rust", f"--step={drive}", f"--invariant={invariant}",
                               "--max-samples=3000", "--max-steps=8", "--seed=7"], expect_fail=expect_fail, timeout=600)
        directed(f"quint-pristine-{bad}", "safe")
        text = directed("quint-false-" + bad, bad, expect_fail=True)
        low = text.lower()
        require("violat" in low and re.search(r"QNT\d+", text) is None, f"{bad}: expected a real counterexample")
        directed(f"quint-restored-{bad}", "safe")
    clean = work / "replay-clean"
    run("replay-build-clean", ["odin", "build", PKG / "replay", "-vet", check_modes.tool(), f"-out:{clean}"])
    run("replay-clean", [clean, *traces])
    for mutant, field in REPLAY_CONTROLS.items() if faults else ():
        binary = work / ("replay-" + mutant)
        run("replay-build-" + mutant, ["odin", "build", PKG / "replay", "-vet", check_modes.tool(), f"-define:GITFINALIZE_MUTANT={mutant}", f"-out:{binary}"])
        failing = None
        for trace in traces[:witnesses]:
            log = evidence / f"control-{mutant}-{trace.stem}.log"
            with log.open("x") as output:
                code = subprocess.run([str(binary), str(trace)], stdout=output, stderr=subprocess.STDOUT, timeout=900).returncode
            if code != 0 and field in log.read_text(errors="replace"):
                failing = trace
                break
        require(failing is not None, f"replay control {mutant} never failed the {field} comparison")
        run(f"replay-control-{mutant}-restored", [clean, failing])
    if faults:
        run("replay-clean-final", [clean, *traces])

    # ---- real CLI binaries over private local repositories ---------------------------------------------------------
    built = {}
    for mode in check_modes.select(("none", "speed")):
        binary = work / ("noko-" + mode)
        run("cli-build-" + mode, ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", ROOT / "odin/cmd/noko", "-vet", VET, f"-o:{mode}", f"-out:{binary}"])
        built[mode] = binary
    driver = work / "noko-driver"
    run("cli-build-driver", ["odin", "build", ROOT / "odin/cmd/noko", VET, "-o:none", "-define:GF_DRIVER=true", f"-out:{driver}"])
    for mode in check_modes.select(("none", "speed")):
        cli_cases(built[mode], mode, work, require, summary, driver if mode == "none" else None)

    # ---- package boundaries (after) ---------------------------------------------------------------------------------
    run("deps-gitfinalize-after", [sys.executable, "-B", DEPS, PKG, *forbid])
    summary["traces"] = len(traces)
    (evidence / "summary.json").write_text(json.dumps(summary, indent=1))
    print("git finalize gate passed; evidence", evidence.relative_to(ROOT))


GIT_ENV = {
    "PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null",
    "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.invalid", "GIT_COMMITTER_NAME": "t",
    "GIT_COMMITTER_EMAIL": "t@example.invalid", "GIT_AUTHOR_DATE": "2020-01-01T00:00:00Z",
    "GIT_COMMITTER_DATE": "2020-01-01T00:00:00Z",
}


def sha(data):
    return hashlib.sha256(data).hexdigest()


def cli_cases(binary, mode, work, require, summary, driver):
    base = work / ("cli-" + mode)
    base.mkdir(mode=0o700)
    home = base / "home"
    home.mkdir(mode=0o700)
    env = {"HOME": str(home), "TMPDIR": str(home), "TMP": str(home), "TEMP": str(home), "PATH": "/usr/bin:/bin"}
    counter = [0]

    def git(repo, *args, check=True):
        r = subprocess.run([GIT, "-C", str(repo), *args], capture_output=True, env=dict(GIT_ENV, HOME=str(home)), timeout=30)
        require(not check or r.returncode == 0, f"git {args} failed: {r.stderr!r}")
        return r.stdout.decode().strip()

    def workspace_id(repo):
        p = os.path.realpath(repo)
        a, b = os.stat(p), os.stat(p + "/.git")
        raw = b"\x01" + struct.pack(">I", len(p.encode())) + p.encode() + struct.pack(">QQQQ", a.st_dev, a.st_ino, b.st_dev, b.st_ino)
        return hashlib.sha256(raw).hexdigest()

    class Fix:
        """One private repository, one store and one successful offline run bound to them."""

        def __init__(self, sink=None, commit="child", bound_c=None, durable=False):
            counter[0] += 1
            self.id = counter[0]
            self.dir = base / f"fix{self.id}"
            self.dir.mkdir(mode=0o700)
            self.repo = self.dir / "repo"
            self.repo.mkdir(mode=0o700)
            self.store = self.dir / "store"
            self.store.mkdir(mode=0o700)
            git(self.repo, "init", "-q", "--initial-branch=main")
            (self.repo / "a.txt").write_text("base\n")
            git(self.repo, "add", "a.txt")
            git(self.repo, "commit", "-q", "-m", "base")
            self.p = git(self.repo, "rev-parse", "HEAD")
            tree = git(self.repo, "rev-parse", "HEAD^{tree}")
            self.c = git(self.repo, "commit-tree", tree, "-p", self.p, "-m", "child")
            self.s = git(self.repo, "commit-tree", tree, "-p", self.p, "-m", "sibling")
            self.bad = git(self.repo, "commit-tree", tree, "-p", self.s, "-m", "wrong parent")
            git(self.repo, "update-ref", REF, self.p)
            os.chmod(self.repo / ".git", 0o700)
            os.chmod(self.repo / ".git/config", 0o600)
            self.repo = Path(os.path.realpath(self.repo))
            self.store = Path(os.path.realpath(self.store))
            self.w = workspace_id(self.repo)
            self.bound_c = bound_c or self.c
            text = sink if sink is not None else f"noko-git-v1 {self.w} {REF} {self.p} {self.bound_c}"
            plan = {"format": "noko-local-v1", "id": "gf", "entryStepId": "start", "nodes": [{"id": "seed", "kind": "literal", "text": text}],
                    "steps": [{"id": "start", "nodeId": "seed"}], "transitions": []}
            if durable:
                # Explicit noko-plan-1 plan: one literal sink node, no agent step and no launch grant.
                plan = {"format": "noko-plan-1", "id": "root", "extends": "base", "parameters": [], "steps": [],
                        "bases": [{"id": "base", "entryStepId": "seed", "nodes": [{"id": "n", "kind": "literal", "text": text}],
                                   "steps": [{"id": "seed", "nodeId": "n"}], "transitions": []}]}
            path =self.dir / "wf.json"
            path.write_text(json.dumps(plan))
            r = noko(["workflow", "run", "--store", str(self.store), "--run-id", "7", str(path)])
            require(r.returncode == 0, f"[{mode}] sink run failed: {r.stderr!r}")
            r = noko(["session", "status", "7", "--store", str(self.store), "--output", "json"])
            require(r.returncode == 0, f"[{mode}] session status failed: {r.stderr!r}")
            session = json.loads(r.stdout)["session"]
            self.rev, self.dig = session["revision"], session["digest"]
            self.host = self.store / "h-0000000000000007"

        def args(self, p=None, c=None, ref=REF, rev=None, dig=None, repo=None, drop=None, extra=()):
            a = ["workflow", "git-finalize", "--store", str(self.store), "--run-id", "7", "--revision", rev or self.rev,
                 "--digest", dig or self.dig, "--authorize-local-repo", str(repo or self.repo), "--ref", ref,
                 "--predecessor", p or self.p, "--commit", c or self.bound_c, *extra]
            return a

        def status_args(self):
            return ["workflow", "git-finalize", "status", "--store", str(self.store), "--run-id", "7", "--revision", self.rev, "--digest", self.dig]

        def ref(self):
            return git(self.repo, "rev-parse", REF)

        def done_line(self):
            return ('{"gitFinalize":{"runId":"7","revision":"%s","digest":"%s","phase":"done","ref":"%s","predecessor":"%s","commit":"%s"}}\n'
                    % (self.rev, self.dig, REF, self.p, self.bound_c))

        def phase_line(self, phase):
            return ('{"gitFinalize":{"runId":"7","revision":"%s","digest":"%s","phase":"%s","ref":"%s","predecessor":"%s","commit":"%s"}}\n'
                    % (self.rev, self.dig, phase, REF, self.p, self.bound_c))

        def snapshot(self):
            """HEAD, index, working file, other refs, config and the run evidence."""
            out = {"head": (self.repo / ".git/HEAD").read_bytes(), "index": sha((self.repo / ".git/index").read_bytes()) if (self.repo / ".git/index").exists() else "",
                   "file": (self.repo / "a.txt").read_bytes(), "config": (self.repo / ".git/config").read_bytes(),
                   "refs": git(self.repo, "for-each-ref", "--format=%(refname) %(objectname)", "refs/heads/main", "refs/tags"),
                   "main": git(self.repo, "rev-parse", "refs/heads/main")}
            for name in ("binding", "receipt", "journal", "source"):
                for candidate in (self.host / name, self.store / "r-0000000000000007" / name):
                    if candidate.exists():
                        out[name] = sha(candidate.read_bytes())
            return out

        def files(self):
            return sorted(p.name for p in self.host.iterdir() if p.name.startswith("gf-"))

        def wait_unlocked(self):
            lock = self.repo / ".git" / (REF + ".lock")
            deadline = time.time() + 5
            while lock.exists() and time.time() < deadline:
                time.sleep(0.02)
            require(not lock.exists(), "a ref lock stayed behind")

    def noko(args, extra_env=None, bin_path=None, timeout=60):
        return subprocess.run([str(bin_path or binary), *args], capture_output=True, env=dict(env, **(extra_env or {})), cwd=home, timeout=timeout)

    def held(args, point, change):
        """Stop the driver at one boundary, change evidence, then let it decide. The change must be quick:
        the stop counts against the Git child's budget."""
        p = subprocess.Popen([str(driver), *args], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                             stdin=subprocess.DEVNULL, env=dict(env, GF_HOLD_POINT=point), cwd=home)
        try:
            deadline = time.time() + 60
            while True:
                pid, state = os.waitpid(p.pid, os.WUNTRACED | os.WNOHANG)
                if pid:
                    require(os.WIFSTOPPED(state), f"[{mode}] exited before {point}")
                    break
                require(time.time() < deadline, f"[{mode}] never reached {point}")
                time.sleep(0.01)
            change()
            os.kill(p.pid, signal.SIGCONT)
            out, err = p.communicate(timeout=60)
        finally:
            if p.returncode is None:
                p.kill()
                p.communicate(timeout=30)
        return p.returncode, out, err

    def expect(label, got, want):
        require(got == want, f"[{mode}] {label}: got {got!r} want {want!r}")

    def refused(label, f, args, code, reason, ref_after=None, stdout=b""):
        before = f.snapshot()
        r = noko(args)
        expect(label + " exit and streams", (r.returncode, r.stdout, r.stderr),
               (code, stdout, b"" if code == 0 else (b"noko workflow git-finalize: error: " + reason.encode() + b"\n")))
        expect(label + " ref", f.ref(), ref_after or f.p)
        after = f.snapshot()
        expect(label + " untouched checkout and run", {k: v for k, v in after.items()}, before)
        return r

    # ---- success, readback and exact replay ------------------------------------------------------------------------------
    f = Fix()
    before = f.snapshot()
    expect("absent status", noko(f.status_args()).stdout,
           ('{"gitFinalize":{"runId":"7","revision":"%s","digest":"%s","phase":"absent"}}\n' % (f.rev, f.dig)).encode())
    r = noko(f.args())
    expect("finalize", (r.returncode, r.stdout, r.stderr), (0, f.done_line().encode(), b""))
    expect("ref advanced to the commit", f.ref(), f.c)
    after = f.snapshot()
    require(after == before, f"[{mode}] checkout, config, other refs or run evidence changed")
    expect("status done", noko(f.status_args()).stdout, f.done_line().encode())
    r = noko(f.args())
    expect("exact replay", (r.returncode, r.stdout, r.stderr), (0, f.done_line().encode(), b""))
    expect("replay leaves the ref", f.ref(), f.c)
    expect("record files", f.files(), ["gf-done", "gf-intent"])

    # ---- durable noko-plan-1 pin: finalize, reopen and settle refuse a lost or substituted pin ------------------------------
    def pin_state(fx):
        return {n: sha((fx.host / n).read_bytes()) for n in ("binding", "instance", "source") if (fx.host / n).exists()}

    def pin_refused(label, fx, ref_after):
        before = pin_state(fx)
        r = noko(fx.args())
        require(r.returncode != 0 and r.stdout == b"" and r.stderr.startswith(b"noko workflow git-finalize: error: "),
                f"[{mode}] {label}: not refused: {(r.returncode, r.stdout, r.stderr)!r}")
        expect(label + " ref", fx.ref(), ref_after)
        expect(label + " pin evidence untouched", pin_state(fx), before)

    def damage(fx, how):
        pin = fx.host / "instance"
        good = pin.read_bytes()
        if how == "tampered":
            os.chmod(pin, 0o600)
            pin.write_bytes(bytes([good[0] ^ 1]) + good[1:])
        else:
            pin.unlink()
        return pin, good

    f = Fix(durable=True)
    require((f.host / "binding").read_bytes()[:8] == b"NOKOPLN1" and (f.host / "instance").exists(), f"[{mode}] durable run has a plan binding and pin")
    expect("durable status absent", noko(f.status_args()).stdout,
           ('{"gitFinalize":{"runId":"7","revision":"%s","digest":"%s","phase":"absent"}}\n' % (f.rev, f.dig)).encode())
    r = noko(f.args())
    expect("durable finalize", (r.returncode, r.stdout, r.stderr), (0, f.done_line().encode(), b""))
    expect("durable ref advanced by CAS", f.ref(), f.c)
    expect("durable status done", noko(f.status_args()).stdout, f.done_line().encode())
    expect("durable replay", noko(f.args()).stdout, f.done_line().encode())
    expect("durable record files", f.files(), ["gf-done", "gf-intent"])
    # Reopen after settlement with a tampered, then a missing pin: refused, ref kept.
    pin, good = damage(f, "tampered")
    pin_refused("settled reopen with tampered pin", f, f.c)
    pin.unlink()
    pin_refused("settled reopen with missing pin", f, f.c)

    for how in ("tampered", "missing"):
        f = Fix(durable=True)
        pin, good = damage(f, how)
        pin_refused(f"finalize with {how} pin", f, f.p)
        expect(f"{how} pin left no record", f.files(), [])
        pin.write_bytes(good)
        os.chmod(pin, 0o600)
        r = noko(f.args())
        expect(f"restored pin finalizes after {how}", (r.returncode, r.stdout), (0, f.done_line().encode()))
        expect(f"restored ref after {how}", f.ref(), f.c)

    if driver is not None:
        for how in ("tampered", "missing"):
            # Reopen of a pending intent (cut before the CAS): a lost pin must not let the ref move.
            f = Fix(durable=True)
            r = noko(f.args(), extra_env={"GF_CRASH_POINT": "prepared"}, bin_path=driver)
            expect(f"durable crash prepared ({how}) exit", r.returncode, 42)
            f.wait_unlocked()
            pin, good = damage(f, how)
            pin_refused(f"reopen pending with {how} pin", f, f.p)
            pin.write_bytes(good)
            os.chmod(pin, 0o600)
            r = noko(f.args())
            expect(f"restored pin completes after {how}", (r.returncode, r.stdout), (0, f.done_line().encode()))
            expect(f"restored pending ref after {how}", f.ref(), f.c)
            # Settlement after the CAS: a lost pin must not write done.
            f = Fix(durable=True)
            r = noko(f.args(), extra_env={"GF_CRASH_POINT": "cas"}, bin_path=driver)
            expect(f"durable crash cas ({how}) exit", r.returncode, 42)
            f.wait_unlocked()
            pin, good = damage(f, how)
            pin_refused(f"settle with {how} pin", f, f.c)
            require("gf-done" not in f.files(), f"[{mode}] settle with {how} pin wrote done")

    # ---- usage is refused before any IO ----------------------------------------------------------------------------------
    f = Fix()
    good = f.args()
    for label, args in (("missing operand", good[:-2]), ("extra operand", good + ["--extra", "x"]),
                        ("swapped order", good[:3] + good[5:7] + good[3:5] + good[7:]),
                        ("namespace", f.args(ref="refs/heads/main")), ("tag namespace", f.args(ref="refs/tags/noko-finalize/job")),
                        ("same ids", f.args(c=f.p)), ("uppercase digest", f.args(dig=f.dig.upper())),
                        ("zero revision", f.args(rev="0")), ("padded revision", f.args(rev="07")),
                        ("relative repo", f.args(repo="repo")), ("repo inside store", f.args(repo=str(f.store / "r"))),
                        ("short commit", f.args(c=f.c[:39])), ("zero commit", f.args(c="0" * 40))):
        r = noko(args)
        expect("usage " + label, (r.returncode, r.stdout, r.stderr), (2, b"", b"noko workflow git-finalize: error: usage\n"))
    expect("usage left no record", f.files(), [])
    expect("usage left the ref", f.ref(), f.p)

    # ---- refusals never publish ------------------------------------------------------------------------------------------
    f = Fix()
    refused("wrong revision", f, f.args(rev=str(int(f.rev) + 1)), 1, "missing_evidence")
    refused("wrong digest", f, f.args(dig="0" * 64), 1, "missing_evidence")
    refused("forged predecessor", f, f.args(p=f.s), 1, "lineage")
    refused("wrong commit", f, f.args(c=f.s), 1, "lineage")
    expect("refusals left no record", f.files(), [])
    f = Fix()
    git(f.repo, "update-ref", REF, f.s)
    refused("moved ref without intent", f, f.args(), 1, "no_intent", ref_after=f.s)
    expect("no intent written", f.files(), [])
    f = Fix()
    (f.repo / ".git" / (REF + ".lock")).write_bytes(b"")
    refused("busy lock", f, f.args(), 1, "workspace")
    f = Fix()
    with (f.repo / ".git/config").open("a") as cfg:
        cfg.write("[user]\n\tname = x\n")
    refused("config escape", f, f.args(), 1, "workspace")
    f = Fix()
    git(f.repo, "symbolic-ref", "HEAD", REF)
    refused("checked-out target", f, f.args(), 1, "workspace")
    # HEAD -> alias -> target would move with the target while index and work tree stay.
    f = Fix()
    git(f.repo, "symbolic-ref", "refs/heads/alias", REF)
    git(f.repo, "symbolic-ref", "HEAD", "refs/heads/alias")
    refused("aliased checked-out target", f, f.args(), 1, "workspace")
    expect("alias left no record", f.files(), [])
    if driver is not None:
        f = Fix()
        before = f.snapshot()

        def alias_head():
            git(f.repo, "symbolic-ref", "refs/heads/alias", REF)
            git(f.repo, "symbolic-ref", "HEAD", "refs/heads/alias")

        got = held(f.args(), "prepared", alias_head)
        expect("alias after prepare", got, (1, b"", b"noko workflow git-finalize: error: workspace\n"))
        f.wait_unlocked()
        expect("alias after prepare ref", f.ref(), f.p)
        (f.repo / ".git/HEAD").write_bytes(before["head"])
        expect("alias after prepare left no commit", f.snapshot(), before)
        require("gf-done" not in f.files(), f"[{mode}] alias after prepare wrote done")

        # Forced at the live guards only: a target that cannot be looked up, and a
        # marker scan past its visit limit. No commit at prepare, no Done and no
        # rollback at settlement; without the fault the same request completes.
        for fault, reason in (("gf-target", b"workspace"), ("gf-guard-visits", b"claim")):
            for boundary, ref_then in (("prepare", "p"), ("settlement", "c")):
                f = Fix()
                if boundary == "settlement":
                    expect(fault + " cut", noko(f.args(), extra_env={"GF_CRASH_POINT": "cas"}, bin_path=driver).returncode, 42)
                    f.wait_unlocked()
                r = noko(f.args(), extra_env={"GF_FAULT_POINT": fault}, bin_path=driver)
                expect(f"{fault} at {boundary}", (r.returncode, r.stdout, r.stderr),
                       (1, b"", b"noko workflow git-finalize: error: " + reason + b"\n"))
                f.wait_unlocked()
                expect(f"{fault} at {boundary} ref", f.ref(), f.p if ref_then == "p" else f.c)
                require("gf-done" not in f.files(), f"[{mode}] {fault} at {boundary} wrote done")
                r = noko(f.args())
                expect(f"{fault} at {boundary} retry", (r.returncode, r.stdout), (0, f.done_line().encode()))
        # An overflowing scan of a retry adopts nothing.
        f = Fix()
        expect("overflow cut", noko(f.args(), extra_env={"GF_CRASH_POINT": "intent"}, bin_path=driver).returncode, 42)
        r = noko(f.args(), extra_env={"GF_FAULT_POINT": "gf-visits"}, bin_path=driver)
        expect("overflowing retry", (r.returncode, r.stdout, r.stderr), (1, b"", b"noko workflow git-finalize: error: claim\n"))
        expect("overflowing retry adopted nothing", f.files(), ["gf-intent"])
        expect("overflowing retry ref", f.ref(), f.p)

        # A retry whose directory has no room for its marker adopts nothing and
        # prepares nothing; with one free entry it adopts and its guards read the
        # marker back at exactly the limit. Both scans share the limit. Tip P
        # retries after a cut at the intent, tip C after a cut at the update.
        for cut, ref_then in (("intent", "p"), ("cas", "c")):
            f = Fix()
            expect(f"full {cut} cut", noko(f.args(), extra_env={"GF_CRASH_POINT": cut}, bin_path=driver).returncode, 42)
            f.wait_unlocked()
            tip = f.p if ref_then == "p" else f.c
            listed = sorted(p.name for p in f.host.iterdir())
            entries = len(listed) + 2  # the scan also returns "." and ".."
            for limit in (entries - 1, entries):
                r = noko(f.args(), extra_env={"GF_VISIT_LIMIT": str(limit), "GF_CRASH_POINT": "prepared"}, bin_path=driver)
                expect(f"full {cut} limit {limit}", (r.returncode, r.stdout, r.stderr),
                       (1, b"", b"noko workflow git-finalize: error: claim\n"))
                expect(f"full {cut} limit {limit} inventory", sorted(p.name for p in f.host.iterdir()), listed)
                expect(f"full {cut} limit {limit} ref", f.ref(), tip)
            r = noko(f.args(), extra_env={"GF_VISIT_LIMIT": str(entries + 1)}, bin_path=driver)
            expect(f"one free slot after {cut}", (r.returncode, r.stdout, r.stderr), (0, f.done_line().encode(), b""))
            expect(f"one free slot after {cut} ref", f.ref(), f.c)
            expect(f"one free slot after {cut} records", f.files(), ["gf-a-0000000000000002", "gf-done", "gf-intent"])

        # A marker is a record, not a name. Bad history adopts nothing.
        def markers(fx, rows):
            for epoch, content in rows:
                path = fx.host / ("gf-a-%016x" % epoch)
                if path.exists():
                    path.unlink()
                fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
                os.write(fd, content)
                os.close(fd)

        for label, rows in (("empty marker", ((2, b""),)), ("wrong epoch", ((2, struct.pack("<Q", 3)),)),
                            ("gap", ((3, struct.pack("<Q", 3)),))):
            f = Fix()
            expect(label + " cut", noko(f.args(), extra_env={"GF_CRASH_POINT": "intent"}, bin_path=driver).returncode, 42)
            markers(f, rows)
            listed = f.files()
            refused(label, f, f.args(), 1, "claim")
            expect(label + " adopted nothing", f.files(), listed)
        # Replaced after prepare: no commit and no Done.
        f = Fix()
        expect("replacement cut", noko(f.args(), extra_env={"GF_CRASH_POINT": "intent"}, bin_path=driver).returncode, 42)
        got = held(f.args(), "prepared", lambda: markers(f, ((2, struct.pack("<Q", 9)),)))
        expect("replaced marker", got, (1, b"", b"noko workflow git-finalize: error: claim\n"))
        f.wait_unlocked()
        expect("replaced marker ref", f.ref(), f.p)
        require("gf-done" not in f.files(), f"[{mode}] replaced marker wrote done")
        # A valid history is adopted again.
        markers(f, ((2, struct.pack("<Q", 2)),))
        r = noko(f.args())
        expect("valid retry", (r.returncode, r.stdout), (0, f.done_line().encode()))
        expect("valid retry markers", f.files(), ["gf-a-0000000000000002", "gf-a-0000000000000003", "gf-done", "gf-intent"])

    # Status reports only the generation its own store confirms and writes nothing.
    f = Fix()
    require(noko(f.args()).returncode == 0, "status setup finalize")
    records = {name: (f.host / name).read_bytes() for name in ("gf-intent", "gf-done")}

    def put_records(change):
        for name, good in records.items():
            data = bytearray(good)
            change(data)
            data[392:424] = hashlib.sha256(bytes(data[:392])).digest()
            os.chmod(f.host / name, 0o600)
            (f.host / name).write_bytes(bytes(data))

    # Offsets of the fixed record: policy 64, digest 96, ticket 128, attempt 144.
    for label, at in (("policy", 64), ("digest", 96), ("ticket", 128), ("attempt", 144)):
        put_records(lambda data: data.__setitem__(at, data[at] ^ 1))
        r = noko(f.status_args())
        expect("foreign " + label + " status", (r.returncode, r.stdout, r.stderr),
               (1, b"", b"noko workflow git-finalize: error: identity\n"))
    put_records(lambda data: None)
    expect("own records report again", noko(f.status_args()).stdout, f.done_line().encode())

    lock = f.store / "owner.lock"
    aside = f.store / "owner.aside"
    lock.rename(aside)
    listed = sorted(p.name for p in f.store.iterdir())
    r = noko(f.status_args())
    expect("status without a lock", (r.returncode, r.stdout, r.stderr),
           (1, b"", b"noko workflow git-finalize: error: missing_evidence\n"))
    expect("status created nothing", sorted(p.name for p in f.store.iterdir()), listed)
    aside.rename(lock)
    expect("status with the lock restored", noko(f.status_args()).stdout, f.done_line().encode())

    f = Fix()
    os.makedirs(f.repo / ".git/refs/replace", exist_ok=True)
    refused("replacement refs", f, f.args(), 1, "workspace")
    f = Fix()
    (f.repo / ".git/objects/info/alternates").write_text("/nonexistent\n")
    refused("alternates", f, f.args(), 1, "workspace")
    f = Fix()
    ref_file = f.repo / ".git" / REF
    ref_file.unlink()
    os.symlink(f.repo / ".git/refs/heads/main", ref_file)
    refused("indirect ref", f, f.args(), 1, "workspace", ref_after=f.p)
    f2 = Fix(sink="noko-git-v1 " + "0" * 64 + " " + REF + " x y")
    r = noko(f2.args())
    expect("malformed sink", (r.returncode, r.stdout), (1, b""))
    expect("malformed sink ref", f2.ref(), f2.p)
    probe = Fix()
    f4 = Fix(sink=f"noko-git-v1 {probe.w} {REF} {probe.p} {probe.c} ")
    r = noko(f4.args())
    expect("trailing byte in sink", (r.returncode, r.stdout, r.stderr), (1, b"", b"noko workflow git-finalize: error: sink\n"))
    # A commit whose parent is not P is refused even when the sink and request agree.
    probe = Fix()
    f6 = Fix(bound_c=probe.bad)
    r = noko(f6.args(c=f6.bad))
    expect("wrong parent", (r.returncode, r.stdout, r.stderr), (1, b"", b"noko workflow git-finalize: error: lineage\n"))
    expect("wrong parent ref", f6.ref(), f6.p)
    # A different workspace at the same path: same bytes, other inodes.
    f = Fix()
    old = f.repo.with_name("repo-old")
    os.rename(f.repo, old)
    shutil.copytree(old, f.repo, symlinks=True)
    os.chmod(f.repo, 0o700)
    os.chmod(f.repo / ".git", 0o700)
    r = noko(f.args())
    expect("replaced workspace", (r.returncode, r.stdout, r.stderr), (1, b"", b"noko workflow git-finalize: error: workspace\n"))
    expect("replaced workspace ref", f.ref(), f.p)
    expect("replaced workspace left no record", f.files(), [])
    # Foreign run adoption: the intent of one request is never adopted by another.
    f = Fix()
    r = noko(f.args(), extra_env={"GF_CRASH_POINT": "intent"}, bin_path=driver) if driver else None
    if driver:
        expect("crash at intent exit", r.returncode, 42)
        intent = f.host / "gf-intent"
        data = bytearray(intent.read_bytes())
        data[100] ^= 1
        os.chmod(intent, 0o600)
        intent.write_bytes(bytes(data))
        refused("corrupt intent", f, f.args(), 1, "unknown")

    # ---- revoked publication keeps the old branch --------------------------------------------------------------------------
    f = Fix()
    marker = f.host / "gf-revoke"
    fd = os.open(marker, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    os.close(fd)
    r = noko(f.args())
    expect("revoked", (r.returncode, r.stdout, r.stderr), (1, b"", b"noko workflow git-finalize: error: revoked\n"))
    f.wait_unlocked()
    expect("revoked kept the old branch", f.ref(), f.p)
    expect("revoked left a pending intent", noko(f.status_args()).stdout, f.phase_line("pending").encode())
    marker.unlink()
    r = noko(f.args())
    expect("fresh authority completes", (r.returncode, r.stdout), (0, f.done_line().encode()))
    expect("adopted by a new owner", f.files(), ["gf-a-0000000000000002", "gf-done", "gf-intent"])
    expect("completed ref", f.ref(), f.c)

    # ---- cancelled run marker is honored -----------------------------------------------------------------------------------
    f = Fix()
    fd = os.open(f.host / "cancel", os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    os.close(fd)
    r = noko(f.args())
    expect("cancelled", (r.returncode, r.stdout, r.stderr), (1, b"", b"noko workflow git-finalize: error: cancelled\n"))
    f.wait_unlocked()
    expect("cancelled kept the old branch", f.ref(), f.p)

    # ---- interruption on both sides of the compare-and-swap (debug driver only) ----------------------------------------------------
    if driver is not None:
        for point, ref_then, phase_then in (("intent", "p", "pending"), ("prepared", "p", "pending"), ("cas", "c", "pending"), ("done", "c", "done")):
            f = Fix()
            r = noko(f.args(), extra_env={"GF_CRASH_POINT": point}, bin_path=driver)
            expect(f"crash {point} exit", r.returncode, 42)
            f.wait_unlocked()
            expect(f"crash {point} ref", f.ref(), f.p if ref_then == "p" else f.c)
            expect(f"crash {point} durable phase", noko(f.status_args()).stdout, f.phase_line(phase_then).encode())
            r = noko(f.args())
            expect(f"recovery after {point}", (r.returncode, r.stdout, r.stderr), (0, f.done_line().encode(), b""))
            expect(f"recovered ref after {point}", f.ref(), f.c)
            r = noko(f.args())
            expect(f"exact replay after {point}", (r.returncode, r.stdout), (0, f.done_line().encode()))
        # Divergence after interruption preserves the moved branch and fences retries.
        f = Fix()
        noko(f.args(), extra_env={"GF_CRASH_POINT": "intent"}, bin_path=driver)
        git(f.repo, "update-ref", REF, f.s)
        r = noko(f.args())
        expect("divergence", (r.returncode, r.stdout, r.stderr), (1, b"", b"noko workflow git-finalize: error: divergent\n"))
        expect("divergence ref", f.ref(), f.s)
        expect("conflict status", noko(f.status_args()).stdout, f.phase_line("conflict").encode())
        r = noko(f.args())
        expect("fenced retry", (r.returncode, r.stdout, r.stderr), (1, b"", b"noko workflow git-finalize: error: conflict\n"))
        expect("fenced retry ref", f.ref(), f.s)
    # Drift after Done is reported and never repaired, in both shipped binaries.
    f = Fix()
    require(noko(f.args()).returncode == 0, "setup finalize")
    git(f.repo, "update-ref", REF, f.s)
    r = noko(f.args())
    expect("drift", (r.returncode, r.stdout, r.stderr), (1, b"", b"noko workflow git-finalize: error: drift\n"))
    expect("drift ref", f.ref(), f.s)
    summary.setdefault("cli", []).append(mode)


if __name__ == "__main__":
    main()
