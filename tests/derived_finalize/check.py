"""Gate for `noko workflow git-finalize` over a derived child of `noko workflow rerun`.

Covers package boundaries, the Lean theorem, unit vectors with seeded defects, the native
rebuild and allocation sweep, an independent Quint model with production replay and mutants,
and real debug and -o:speed CLI binaries over private local Git repositories.

Run through `.raven/raven builds run` so RAVEN_RUN_DIR is private scratch. Logs and a summary
stay under .raven. Everything is synthetic and offline. Agent steps use the scripted local
claude fixture. No provider, network, account or user repository is used.

The crash cuts, hold barriers and failed sync use separate binaries built with
-define:GF_DRIVER=true. The shipped binaries contain none of those switches.

A tampered missing grant cannot be written through any CLI history without also breaking the
child binding. Those combinations run through the production decisions only (unit vectors,
Lean and Quint replay)."""
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import signal
import struct
import subprocess
import sys
import tempfile
import time
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[2]
HERE = Path(__file__).resolve().parent
PKG = ROOT / "odin/gitfinalize"
DEPS = ROOT / ".agents/skills/odin-package-design/scripts/deps.py"
FIXTURE = ROOT / "odin/flowrun/tests/claude_fixture.py"

# The synthetic repository settings of the ordinary finalization gate.
_spec = importlib.util.spec_from_file_location("git_finalize_check", ROOT / "tests/git_finalize/check.py")
base_gate = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(base_gate)
GIT, GIT_ENV, REF, VET, FORBID_PURE = base_gate.GIT, base_gate.GIT_ENV, base_gate.REF, base_gate.VET, base_gate.FORBID_PURE

SEEDS = 12
STEPS = 12
NATIVE = "runhost.gf_derived_child_rebuilds_and_allocation_failures_refuse_without_leaks"
UNIT_CONTROLS = {
    "parent_authority": "derived_eligibility_requires_exact_evidence_and_own_approval",
    "ignore_lineage": "derived_eligibility_requires_exact_evidence_and_own_approval",
    "ignore_policy": "derived_eligibility_requires_exact_evidence_and_own_approval",
    "skip_final_evidence": "derived_publication_repeats_evidence_after_live_guards",
    "retry_at_c": "reconcile_at_c_never_sends_cas",
}
REPLAY_CONTROLS = {
    "parent_authority": "reason",
    "ignore_lineage": "reason",
    "ignore_policy": "reason",
    "skip_final_evidence": "decision",
    "retry_at_c": "decision",
}


def require(ok, detail):
    if not ok:
        raise ValueError(detail)


def expect(label, got, want):
    require(got == want, f"{label}: got {got!r} want {want!r}")


def sha(data):
    return hashlib.sha256(data).hexdigest()


def error(reason):
    return b"noko workflow git-finalize: error: " + reason.encode() + b"\n"


class World:
    """One private repository, store, fixture home and launch grant."""

    def __init__(self, binary, base, name):
        self.binary = binary
        self.label = name
        self.dir = base / name
        self.dir.mkdir(mode=0o700)
        for part in ("repo", "store", "home", "wd"):
            (self.dir / part).mkdir(mode=0o700)
        self.repo = Path(os.path.realpath(self.dir / "repo"))
        self.store = Path(os.path.realpath(self.dir / "store"))
        self.home = Path(os.path.realpath(self.dir / "home"))
        self.wd = Path(os.path.realpath(self.dir / "wd"))
        self.claude = self.home.parent / "claude"
        self.claude.write_text(f"#!{sys.executable}\n" + FIXTURE.read_text())
        self.claude.chmod(0o755)
        self.env = {"HOME": str(self.home), "TMPDIR": str(self.home), "TMP": str(self.home),
                    "TEMP": str(self.home), "PATH": "/usr/bin:/bin"}
        self.git("init", "-q", "--initial-branch=main")
        (self.repo / "a.txt").write_text("base\n")
        self.git("add", "a.txt")
        self.git("commit", "-q", "-m", "base")
        self.p = self.git("rev-parse", "HEAD")
        tree = self.git("rev-parse", "HEAD^{tree}")
        self.c = self.git("commit-tree", tree, "-p", self.p, "-m", "child")
        self.s = self.git("commit-tree", tree, "-p", self.p, "-m", "sibling")
        self.bad = self.git("commit-tree", tree, "-p", self.s, "-m", "wrong parent")
        self.git("update-ref", REF, self.p)
        os.chmod(self.repo / ".git", 0o700)
        os.chmod(self.repo / ".git/config", 0o600)
        a, b = os.stat(self.repo), os.stat(self.repo / ".git")
        path = str(self.repo).encode()
        self.w = sha(b"\x01" + struct.pack(">I", len(path)) + path + struct.pack(">QQQQ", a.st_dev, a.st_ino, b.st_dev, b.st_ino))

    # ---- processes -----------------------------------------------------------------------------------------------
    def git(self, *args):
        r = subprocess.run([GIT, "-C", str(self.repo), *args], capture_output=True,
                           env=dict(GIT_ENV, HOME=str(self.home)), timeout=30)
        require(r.returncode == 0, f"git {args} failed: {r.stderr!r}")
        return r.stdout.decode().strip()

    def noko(self, args, extra=None, binary=None):
        return subprocess.run([str(binary or self.binary), *args], capture_output=True, stdin=subprocess.DEVNULL,
                              env=dict(self.env, **(extra or {})), cwd=self.home, timeout=120)

    def grant(self):
        return ["--authorize-launch", "--claude", str(self.claude), "--workdir", str(self.wd), "--home", str(self.home)]

    def launches(self):
        log = self.home / "launches.log"
        return len(log.read_text().splitlines()) if log.exists() else 0

    # ---- histories -------------------------------------------------------------------------------------------------
    def sink(self, commit=None, w=None, predecessor=None):
        return f"noko-git-v1 {w or self.w} {REF} {predecessor or self.p} {commit or self.c}"

    def script(self, rule):
        (self.home / "script.json").write_text(json.dumps({"rules": [dict(rule, prompt="ask")]}))

    def run_plan(self, plan, run_id=7, agent=False, code=0):
        path = self.dir / f"wf{run_id}.json"
        path.write_text(json.dumps(plan))
        r = self.noko(["workflow", "run", "--store", str(self.store), "--run-id", str(run_id),
                       *(self.grant() if agent else []), str(path)])
        require(r.returncode == code, f"{self.label}: run {run_id} exit {r.returncode}: {r.stderr!r}")

    def literal_parent(self, text, step="start", durable=False):
        plan = {"format": "noko-local-v1", "id": "gf", "entryStepId": step,
                "nodes": [{"id": "seed", "kind": "literal", "text": text}],
                "steps": [{"id": step, "nodeId": "seed"}], "transitions": []}
        if durable:
            plan = {"format": "noko-plan-1", "id": "root", "extends": "base", "parameters": [], "steps": [],
                    "bases": [{"id": "base", "entryStepId": step, "nodes": [{"id": "n", "kind": "literal", "text": text}],
                               "steps": [{"id": step, "nodeId": "n"}], "transitions": []}]}
        self.run_plan(plan)

    def agent_parent(self, text):
        self.script({"action": "reply", "text": text})
        self.run_plan({"format": "noko-local-v1", "id": "gfa", "entryStepId": "start",
                       "nodes": [{"id": "askn", "kind": "literal", "text": "ask"}, {"id": "ag", "kind": "agent"},
                                 {"id": "cp", "kind": "pass"}],
                       "steps": [{"id": "start", "nodeId": "askn"}, {"id": "a", "nodeId": "ag"},
                                 {"id": "publish", "nodeId": "cp"}],
                       "transitions": [{"fromStepId": "start", "target": {"kind": "local", "toStepId": "a"}},
                                       {"fromStepId": "a", "target": {"kind": "local", "toStepId": "publish"}}]}, agent=True)

    def question_parent(self, text):
        """A boolean question run answered to completion. Its last step publishes the sink."""
        rules = [{"prompt": p, "action": "reply", "text": p} for p in ("left", "right", "true", "false")]
        (self.home / "script.json").write_text(json.dumps({"rules": rules}))
        fan = {"items": ["left", "right"], "concurrency": 1, "question": {"item": 1, "prompt": "go on", "response": "boolean"}}
        path = self.dir / "wf7.json"
        path.write_text(json.dumps({
            "format": "noko-local-v1", "id": "gfq", "entryStepId": "start",
            "nodes": [{"id": "seed", "kind": "literal", "text": "go"}, {"id": "ag", "kind": "agent"},
                      {"id": "cp", "kind": "pass"}, {"id": "out", "kind": "literal", "text": text}],
            "steps": [{"id": "start", "nodeId": "seed"}, {"id": "each", "nodeId": "ag"}, {"id": "end", "nodeId": "cp"},
                      {"id": "publish", "nodeId": "out"}],
            "transitions": [{"fromStepId": "start", "target": {
                "kind": "fanout", "targetStepId": "each", "joinStepId": "end", "fanoutDecl": fan}},
                {"fromStepId": "end", "target": {"kind": "local", "toStepId": "publish"}}]}))
        r = self.noko(["workflow", "run", "--store", str(self.store), "--run-id", "7", *self.grant(), str(path)])
        require(r.returncode == 0, f"{self.label}: question run exit {r.returncode}: {r.stderr!r}")
        question = json.loads(r.stdout)["pending_question"]
        r = self.noko(["workflow", "continue", "--store", str(self.store), "--run-id", "7", "--question-id", question["id"],
                       "--if-revision", str(question["revision"]), "--answer", "true", *self.grant()])
        require(r.returncode == 0, f"{self.label}: continue exit {r.returncode}: {r.stderr!r}")

    def rerun(self, child, parent, step, agent=False, code=0):
        r = self.noko(["workflow", "rerun", "--store", str(self.store), "--run-id", str(child), "--from-run", str(parent),
                       "--from-step", step, *(self.grant() if agent else [])])
        require(r.returncode == code, f"{self.label}: rerun {child} exit {r.returncode}: {r.stderr!r}")
        return json.loads(r.stdout)["rerun"]

    def use(self, run_id):
        """Select the generation that later finalize operands name."""
        r = self.noko(["session", "status", str(run_id), "--store", str(self.store), "--output", "json"])
        require(r.returncode == 0, f"{self.label}: session status failed: {r.stderr!r}")
        session = json.loads(r.stdout)["session"]
        self.id, self.rev, self.dig = run_id, session["revision"], session["digest"]

    # ---- finalize ----------------------------------------------------------------------------------------------------
    def args(self, p=None, c=None, rev=None, dig=None):
        return ["workflow", "git-finalize", "--store", str(self.store), "--run-id", str(self.id), "--revision", rev or self.rev,
                "--digest", dig or self.dig, "--authorize-local-repo", str(self.repo), "--ref", REF,
                "--predecessor", p or self.p, "--commit", c or self.c]

    def line(self, phase="done"):
        head = '{"gitFinalize":{"runId":"%d","revision":"%s","digest":"%s","phase":"%s"' % (self.id, self.rev, self.dig, phase)
        if phase != "absent":
            head += ',"ref":"%s","predecessor":"%s","commit":"%s"' % (REF, self.p, self.c)
        return (head + "}}\n").encode()

    def status(self):
        return self.noko(["workflow", "git-finalize", "status", "--store", str(self.store), "--run-id", str(self.id),
                          "--revision", self.rev, "--digest", self.dig]).stdout

    def tip(self):
        return self.git("rev-parse", REF)

    def ref_stat(self):
        info = (self.repo / ".git" / REF).stat()
        return info.st_ino, info.st_mtime_ns

    def host(self, run_id=None):
        return self.store / ("h-%016x" % (self.id if run_id is None else run_id))

    def files(self, run_id=None):
        return sorted(p.name for p in self.host(run_id).iterdir() if p.name.startswith("gf-"))

    def snapshot(self):
        """HEAD, index, worktree, config, unrelated refs and every run file except operation records."""
        index = self.repo / ".git/index"
        out = {
            "head": (self.repo / ".git/HEAD").read_bytes(),
            "index": sha(index.read_bytes()) if index.exists() else None,
            "worktree": {str(p.relative_to(self.repo)): (p.lstat().st_mode, sha(p.read_bytes()) if p.is_file() else None)
                         for p in sorted(self.repo.rglob("*")) if p.relative_to(self.repo).parts[0] != ".git"},
            "config": (self.repo / ".git/config").read_bytes(),
            "refs": [l for l in self.git("for-each-ref", "--format=%(refname) %(objectname)").splitlines()
                     if not l.startswith(REF + " ")],
        }
        for path in sorted(self.store.rglob("*")):
            if path.is_file() and path.name != "owner.lock" and not path.name.startswith("gf-"):
                out[str(path.relative_to(self.store))] = (path.stat().st_mode, sha(path.read_bytes()))
        return out

    def check(self, label, code, stdout, stderr, args=None, extra=None, binary=None):
        before = self.snapshot()
        r = self.noko(args or self.args(), extra=extra, binary=binary)
        expect(f"{self.label} {label}", (r.returncode, r.stdout, r.stderr), (code, stdout, stderr))
        expect(f"{self.label} {label} leaves checkout and evidence", self.snapshot(), before)

    def refused(self, label, reason, tip=None, **kw):
        self.check(label, 1, b"", error(reason), **kw)
        expect(f"{self.label} {label} ref", self.tip(), tip or self.p)

    def finalizes(self, label="finalize", **kw):
        self.check(label, 0, self.line(), b"", **kw)
        expect(f"{self.label} {label} ref", self.tip(), self.c)

    def wait_unlocked(self):
        lock = self.repo / ".git" / (REF + ".lock")
        deadline = time.time() + 5
        while lock.exists() and time.time() < deadline:
            time.sleep(0.02)
        require(not lock.exists(), f"{self.label}: a ref lock stayed behind")

    def held(self, label, driver, point, mutate):
        """Stop the driver at one boundary, change evidence, then let it decide."""
        before = self.snapshot()
        p = subprocess.Popen([str(driver), *self.args()], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                             stdin=subprocess.DEVNULL, env=dict(self.env, GF_HOLD_POINT=point), cwd=self.home)
        try:
            deadline = time.time() + 60
            while True:
                pid, state = os.waitpid(p.pid, os.WUNTRACED | os.WNOHANG)
                if pid:
                    require(os.WIFSTOPPED(state), f"{self.label} {label}: exited before {point}")
                    break
                require(time.time() < deadline, f"{self.label} {label}: never reached {point}")
                time.sleep(0.01)
            restore = mutate()
            os.kill(p.pid, signal.SIGCONT)
            out, err = p.communicate(timeout=120)
        finally:
            if p.returncode is None:
                p.kill()
                p.communicate(timeout=30)
        self.wait_unlocked()
        if restore:
            restore()
        expect(f"{self.label} {label} leaves checkout and evidence", self.snapshot(), before)
        return p.returncode, out, err

    def cut(self, point, driver):
        """Kill the driver at one durable boundary. Only operation records and the ref may change."""
        before = self.snapshot()
        r = self.noko(self.args(), extra={"GF_CRASH_POINT": point}, binary=driver)
        expect(f"{self.label} {point} cut exit", r.returncode, 42)
        self.wait_unlocked()
        expect(f"{self.label} {point} cut leaves checkout and evidence", self.snapshot(), before)


# ---- evidence mutations. Each returns a function that restores the exact bytes and mode. ------------------------------
def rewrite(path, change):
    data, mode = path.read_bytes(), path.stat().st_mode & 0o777
    os.chmod(path, 0o600)
    path.write_bytes(change(data))
    os.chmod(path, mode)

    def restore():
        os.chmod(path, 0o600)
        path.write_bytes(data)
        os.chmod(path, mode)
    return restore


def flip(path, at=None):
    def change(data):
        out = bytearray(data)
        out[len(out) // 2 if at is None else at] ^= 1
        return bytes(out)
    return rewrite(path, change)


def truncate(path):
    return rewrite(path, lambda data: data[:-8])


def remove(path):
    data, mode = path.read_bytes(), path.stat().st_mode & 0o777
    path.unlink()

    def restore():
        path.write_bytes(data)
        os.chmod(path, mode)
    return restore


def relabel(path, offset):
    """Change one manifest field and reseal its trailing checksum so it still decodes."""
    def change(data):
        out = bytearray(data[:-32])
        out[offset] ^= 1
        return bytes(out) + hashlib.sha256(bytes(out)).digest()
    return rewrite(path, change)


def every_blob(world, run_id, mutate):
    """Blob names are key hashes, so mutate every result to be sure the needed one changes."""
    found = sorted(world.host(run_id).glob("r-*"))
    require(found, f"{world.label}: run {run_id} has no result blob")
    restores = [mutate(path) for path in found]

    def restore():
        for undo in restores:
            undo()
    return restore


def journal(world, run_id):
    return world.store / ("%016x" % run_id) / "journal"


# ---- cases ------------------------------------------------------------------------------------------------------------
def literal_child(world, **kw):
    world.literal_parent(world.sink(**kw))
    report = world.rerun(8, 7, "start")
    world.use(8)
    return report


def carried_child(world, **kw):
    world.agent_parent(world.sink(**kw))
    report = world.rerun(8, 7, "publish", agent=True)
    world.use(8)
    return report


def ordinary_case(w, magic, pinned):
    expect(w.label + " binding", (w.host(7) / "binding").read_bytes()[:8], magic)
    expect(w.label + " pin", (w.host(7) / "instance").exists(), pinned)
    w.use(7)
    w.finalizes()
    w.finalizes("duplicate")
    expect(w.label + " records", w.files(), ["gf-done", "gf-intent"])


def success_cases(new):
    # Ordinary runs keep their old behavior. Both file plan formats bind a plan pin.
    # A question run keeps the legacy binding that has no pin.
    for name, durable in (("ordinary-local", False), ("ordinary-plan", True)):
        w = new(name)
        w.literal_parent(w.sink(), durable=durable)
        ordinary_case(w, b"NOKOPLN1", True)
    w = new("ordinary-legacy")
    w.question_parent(w.sink())
    ordinary_case(w, b"NOKOHST1", False)

    w = new("literal")
    report = literal_child(w)
    lineage = report["lineage"]
    expect("literal child counts", (lineage["counts"]["executed"], lineage["counts"]["imports"], lineage["deliveries"]), ("1", "0", []))
    expect("literal child output", report["outcome"]["sink"]["hash"], sha(w.sink().encode()))
    w.check("status absent", 0, w.line("absent"), b"", args=["workflow", "git-finalize", "status", "--store", str(w.store),
            "--run-id", "8", "--revision", w.rev, "--digest", w.dig])
    before = w.ref_stat()
    w.finalizes()
    require(w.ref_stat() != before, "the ref was not updated")
    once = w.ref_stat()
    expect("status done", w.status(), w.line())
    w.finalizes("duplicate")
    racers = [subprocess.Popen([str(w.binary), *w.args()], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                               env=w.env, cwd=w.home, stdin=subprocess.DEVNULL) for _ in range(4)]
    for p in racers:
        out, err = p.communicate(timeout=120)
        require((p.returncode, out, err) in ((0, w.line(), b""), (1, b"", error("missing_evidence"))),
                f"duplicate racer: {(p.returncode, out, err)!r}")
    expect("one transaction only", w.ref_stat(), once)
    expect("child records", w.files(), ["gf-done", "gf-intent"])
    expect("parent has no record", w.files(7), [])

    w = new("race")
    literal_child(w)
    racers = [subprocess.Popen([str(w.binary), *w.args()], stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                               env=w.env, cwd=w.home, stdin=subprocess.DEVNULL) for _ in range(4)]
    results = [(p, *p.communicate(timeout=120)) for p in racers]
    require(any(p.returncode == 0 for p, _, _ in results), "no racing request finalized")
    for p, out, err in results:
        require((p.returncode, out, err) in ((0, w.line(), b""), (1, b"", error("missing_evidence"))),
                f"racing request: {(p.returncode, out, err)!r}")
    expect("raced ref", w.tip(), w.c)
    expect("raced records", w.files(), ["gf-done", "gf-intent"])

    w = new("pinned")
    w.literal_parent(w.sink(), durable=True)
    require((w.host(7) / "instance").exists(), "the pinned parent has no pin")
    w.rerun(8, 7, "start")
    w.use(8)
    restore = flip(w.host(7) / "instance", 0)
    w.refused("tampered parent pin", "lineage")
    restore()
    w.finalizes()

    w = new("carried")
    w.agent_parent(w.sink())
    launched = w.launches()
    report = w.rerun(8, 7, "publish", agent=True)
    w.use(8)
    lineage = report["lineage"]
    expect("carried child counts", (lineage["counts"]["executed"], lineage["counts"]["imports"], len(lineage["deliveries"])), ("1", "1", 1))
    expect("carried output", report["outcome"]["sink"]["hash"], sha(w.sink().encode()))
    expect("carried child launches nothing", w.launches(), launched)
    w.finalizes()
    w.finalizes("duplicate")

    w = new("generation")
    carried_child(w)
    report = w.rerun(9, 8, "publish", agent=True)
    expect("second generation parent", report["lineage"]["parent_binding"], "derived")
    expect("second generation counts", (report["lineage"]["counts"]["imports"], len(report["lineage"]["deliveries"])), ("1", 1))
    w.use(9)
    for label, mutate in (("grandparent receipt", lambda: flip(w.host(7) / "receipt")),
                          ("grandparent origin", lambda: every_blob(w, 7, flip)),
                          ("derived parent manifest", lambda: flip(w.host(8) / "lineage"))):
        restore = mutate()
        w.refused(label, "lineage")
        restore()
    w.finalizes()
    w.use(8)
    w.refused("successor without this intent", "no_intent", tip=w.c)

    w = new("regenerated")
    w.agent_parent(w.sink())
    w.rerun(8, 7, "start", agent=True)
    w.use(8)
    expect("regenerated child dispatched once", w.launches(), 2)
    restore = every_blob(w, 8, flip)
    w.refused("modified child artifact", "missing_evidence")
    restore()
    w.finalizes()


def tamper_cases(new):
    w = new("tamper")
    carried_child(w)
    child, parent = w.host(8), w.host(7)
    # Manifest offsets: parent u64 at 16, parent revision at 24, parent chain at 32.
    cases = (
        ("child manifest", "missing_evidence", lambda: flip(child / "lineage")),
        ("child parent id", "missing_evidence", lambda: relabel(child / "lineage", 16)),
        ("child parent revision", "missing_evidence", lambda: relabel(child / "lineage", 24)),
        ("child parent chain", "missing_evidence", lambda: relabel(child / "lineage", 32)),
        ("child binding policy", "missing_evidence", lambda: flip(child / "binding")),
        ("child receipt", "missing_evidence", lambda: flip(child / "receipt")),
        ("parent receipt as child", "missing_evidence",
         lambda: rewrite(child / "receipt", lambda _: (parent / "receipt").read_bytes())),
        ("child journal", "missing_evidence", lambda: truncate(journal(w, 8))),
        ("child source", "missing_evidence", lambda: flip(child / "source")),
        ("parent receipt", "lineage", lambda: flip(parent / "receipt")),
        ("parent receipt removed", "lineage", lambda: remove(parent / "receipt")),
        ("parent binding", "lineage", lambda: flip(parent / "binding")),
        ("parent journal", "lineage", lambda: truncate(journal(w, 7))),
        ("parent source", "lineage", lambda: flip(parent / "source")),
        ("origin bytes", "lineage", lambda: every_blob(w, 7, flip)),
        ("origin removed", "lineage", lambda: every_blob(w, 7, remove)),
    )
    for label, reason, mutate in cases:
        restore = mutate()
        w.refused(label, reason)
        expect(f"{label} wrote no record", w.files(), [])
        restore()
    # Without the explicit repository approval the request is refused before any IO.
    args = w.args()
    at = args.index("--authorize-local-repo")
    w.check("missing repository approval", 2, b"", error("usage"), args=args[:at] + args[at + 2:])
    expect("missing approval ref", w.tip(), w.p)
    w.refused("wrong revision", "missing_evidence", args=w.args(rev=str(int(w.rev) + 1)))
    w.refused("wrong digest", "missing_evidence", args=w.args(dig="0" * 64))
    w.refused("wrong predecessor", "lineage", args=w.args(p=w.s))
    w.refused("sibling commit", "lineage", args=w.args(c=w.s))
    expect("refusals left no record", w.files(), [])
    w.finalizes()


def refusal_cases(new, driver):
    for name, step, text, reason in (("named-step", "git-finalize", lambda w: "noko-git-v1 invalid", "sink"),
                                     ("other-workspace", "start", lambda w: w.sink(w="0" * 64), "workspace")):
        w = new(name)
        w.literal_parent(text(w), step=step)
        w.rerun(8, 7, step)
        w.use(8)
        w.refused(name, reason)
        expect(name + " no record", w.files(), [])

    w = new("wrong-parent")
    literal_child(w, commit=w.bad)
    w.refused("commit with another parent", "lineage", args=w.args(c=w.bad))

    w = new("failed")
    w.run_plan({"format": "noko-local-v1", "id": "f", "entryStepId": "start",
                "nodes": [{"id": "s", "kind": "literal", "text": "go"}, {"id": "boom", "kind": "fail"}],
                "steps": [{"id": "start", "nodeId": "s"}, {"id": "end", "nodeId": "boom"}],
                "transitions": [{"fromStepId": "start", "target": {"kind": "local", "toStepId": "end"}}]}, code=1)
    w.rerun(8, 7, "start", code=1)
    w.use(8)
    w.refused("failed child", "missing_evidence")

    w = new("uncertain")
    w.agent_parent(w.sink())
    w.script({"action": "exit", "code": 7})
    r = w.noko(["workflow", "rerun", "--store", str(w.store), "--run-id", "8", "--from-run", "7", "--from-step", "start", *w.grant()])
    require(r.returncode != 0, "uncertain child succeeded")
    w.use(8)
    w.refused("uncertain child", "missing_evidence")

    w = new("revoked")
    literal_child(w)
    os.close(os.open(w.host() / "gf-revoke", os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600))
    w.refused("revoked", "revoked")
    expect("revoked leaves pending", w.status(), w.line("pending"))
    (w.host() / "gf-revoke").unlink()
    w.finalizes()
    expect("adopted epoch", w.files(), ["gf-a-0000000000000002", "gf-done", "gf-intent"])

    w = new("cancelled")
    literal_child(w)
    os.close(os.open(w.host() / "cancel", os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600))
    w.refused("cancelled", "cancelled")

    w = new("foreign-intent")
    carried_child(w)
    child_id, child_rev, child_dig = w.id, w.rev, w.dig
    w.use(7)
    r = w.noko(w.args(), extra={"GF_CRASH_POINT": "intent"}, binary=driver)
    expect("parent intent cut", r.returncode, 42)
    w.wait_unlocked()
    w.id, w.rev, w.dig = child_id, child_rev, child_dig
    target = w.host() / "gf-intent"
    target.write_bytes((w.host(7) / "gf-intent").read_bytes())
    os.chmod(target, 0o600)
    w.refused("parent intent in the child", "identity")
    target.unlink()
    w.finalizes()


def recovery_cases(new, driver):
    for point, moved, phase in (("intent", False, "pending"), ("prepared", False, "pending"),
                                ("cas", True, "pending"), ("done", True, "done")):
        w = new("cut-" + point)
        carried_child(w)
        w.cut(point, driver)
        expect(point + " cut ref", w.tip(), w.c if moved else w.p)
        expect(point + " durable phase", w.status(), w.line(phase))
        once = w.ref_stat()
        w.finalizes("recovery after " + point)
        if moved:
            expect(point + " settles without another update", w.ref_stat(), once)
        epochs = [] if phase == "done" else ["gf-a-0000000000000002"]
        expect(point + " records", w.files(), epochs + ["gf-done", "gf-intent"])

    w = new("adoption")
    literal_child(w)
    for point in ("intent", "adopt"):
        w.cut(point, driver)
    expect("interrupted adoption keeps the ref", w.tip(), w.p)
    w.finalizes()
    expect("epochs", w.files(), ["gf-a-0000000000000002", "gf-a-0000000000000003", "gf-done", "gf-intent"])

    w = new("lost-output")
    literal_child(w)
    read_end, write_end = os.pipe()
    os.close(read_end)
    p = subprocess.Popen([str(w.binary), *w.args()], stdout=write_end, stderr=subprocess.PIPE, env=w.env, cwd=w.home,
                         stdin=subprocess.DEVNULL)
    os.close(write_end)
    _, err = p.communicate(timeout=120)
    expect("lost output", (p.returncode, err), (1, error("write failed")))
    once = w.ref_stat()
    w.finalizes("after lost output")
    expect("no second update", w.ref_stat(), once)

    w = new("third-commit")
    literal_child(w)
    expect("intent cut", w.noko(w.args(), extra={"GF_CRASH_POINT": "intent"}, binary=driver).returncode, 42)
    w.git("update-ref", REF, w.s)
    w.refused("divergence", "divergent", tip=w.s)
    expect("conflict status", w.status(), w.line("conflict"))
    w.refused("fenced retry", "conflict", tip=w.s)

    for name, record, moved in (("sync-intent", "gf-intent", False), ("sync-done", "gf-done", True)):
        w = new(name)
        literal_child(w)
        r = w.noko(w.args(), extra={"GF_FAULT_POINT": record}, binary=driver)
        expect(name, (r.returncode, r.stdout, r.stderr), (1, b"", error("unknown")))
        w.wait_unlocked()
        expect(name + " ref", w.tip(), w.c if moved else w.p)
        expect(name + " records", w.files(), ["gf-intent"] if moved else [])
        w.finalizes("retry after " + name)


def barrier_cases(new, driver):
    """Change evidence while the owner is stopped at each boundary."""
    for point, label, mutate, reason, moved, files in (
            ("admit", "source", lambda w: flip(w.host(7) / "receipt"), "lineage", False, []),
            ("intent", "origin", lambda w: every_blob(w, 7, flip), "lineage", False, ["gf-intent"]),
            ("prepared", "source", lambda w: flip(w.host(7) / "receipt"), "lineage", False, ["gf-intent"]),
            ("prepared", "manifest", lambda w: flip(w.host(8) / "lineage"), "lineage", False, ["gf-intent"]),
            ("prepared", "journal", lambda w: truncate(journal(w, 8)), "identity", False, ["gf-intent"]),
            ("cas", "source", lambda w: flip(w.host(7) / "receipt"), "lineage", True, ["gf-intent"])):
        w = new(f"held-{point}-{label}")
        carried_child(w)
        got = w.held(label, driver, point, lambda: mutate(w))
        expect(f"held {point} {label}", got, (1, b"", error(reason)))
        expect(f"held {point} {label} ref", w.tip(), w.c if moved else w.p)
        expect(f"held {point} {label} records", w.files(), files)
        once = w.ref_stat()
        w.finalizes("restored evidence")
        if moved:
            expect("settlement only", w.ref_stat(), once)

    # A recorded intent is no shortcut. Evidence is read again before adoption and before settlement at C.
    for cut, moved in (("intent", False), ("cas", True)):
        w = new("held-recovery-" + cut)
        carried_child(w)
        w.cut(cut, driver)
        once = w.ref_stat()
        got = w.held("recovery", driver, "admit", lambda: flip(w.host(7) / "receipt"))
        expect(f"recovery after {cut} with changed source", got, (1, b"", error("lineage")))
        expect(f"recovery after {cut} records no adoption", w.files(), ["gf-intent"])
        expect(f"recovery after {cut} sends no update", (w.tip(), w.ref_stat()), (w.c if moved else w.p, once))
        w.finalizes("restored evidence")

    w = new("held-revoke")
    carried_child(w)

    def revoke():
        racer = w.noko(w.args())
        expect("second request while owned", (racer.returncode, racer.stderr), (1, error("missing_evidence")))
        os.close(os.open(w.host() / "gf-revoke", os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600))

    expect("revoked after prepare", w.held("revoke", driver, "prepared", revoke), (1, b"", error("revoked")))
    expect("revoked ref", w.tip(), w.p)
    (w.host() / "gf-revoke").unlink()
    w.finalizes()


def main():
    faults = fault_controls.wanted("verify:derived-finalize", [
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
    evidence = Path(tempfile.mkdtemp(prefix="derived-finalize-check.", dir=ROOT / ".raven"))
    work = Path(tempfile.mkdtemp(prefix="derived-finalize-bin.", dir=scratch))
    summary = {"steps": [], "cli": []}
    print("evidence", evidence.relative_to(ROOT), flush=True)

    def run(name, argv, expect_fail=False, timeout=1800, cwd=ROOT):
        log = evidence / (name + ".log")
        with log.open("x") as output:
            try:
                code = subprocess.run([str(a) for a in argv], stdout=output, stderr=subprocess.STDOUT,
                                      stdin=subprocess.DEVNULL, timeout=timeout, cwd=cwd).returncode
            except subprocess.TimeoutExpired:
                code = None
        text = log.read_text(errors="replace")
        require(code is not None, name + " timed out\n" + text[-1500:])
        summary["steps"].append({"name": name, "exit": code, "expected_failure": expect_fail, "log": str(log.relative_to(ROOT))})
        print(name, "exit", code, "(expected failure)" if expect_fail else "", flush=True)
        require((code != 0) == expect_fail, name + " failed:\n" + text[-2500:])
        return text

    # ---- package boundaries (before) ---------------------------------------------------------------------------------
    forbid = [x for f in [*FORBID_PURE, "odin/cliargs"] for x in ("--forbid", f)]
    run("deps-gitfinalize", [sys.executable, "-B", DEPS, PKG, *forbid])
    run("deps-replay", [sys.executable, "-B", DEPS, HERE / "replay", "--require", "odin/gitfinalize",
                        "--require", "vendor/raven/quint-odin", "--forbid", "odin/runhost", "--forbid", "odin/runstore",
                        "--forbid", "odin/flowrun", "--forbid", "odin/adapter", "--forbid", "odin/cmd"])
    run("deps-runhost", [sys.executable, "-B", DEPS, ROOT / "odin/runhost", "--require", "odin/gitfinalize"])
    run("deps-cli", [sys.executable, "-B", DEPS, ROOT / "odin/cmd/noko", "--require", "odin/runhost", "--require", "odin/operator"])

    # ---- Lean --------------------------------------------------------------------------------------------------------
    lean = PKG / "proofs/Verified.lean"
    body = "\n".join(l for l in lean.read_text().splitlines() if not l.lstrip().startswith("--"))
    for word in ("sorry", "admit", "axiom", "native_decide", "partial", "unsafe"):
        require(re.search(r"\b" + word + r"\b", body) is None, "proof uses " + word)
    audited = work / "VerifiedAudit.lean"
    audited.write_text(lean.read_text().replace("end Verified", "#print axioms derived_commit\n"
                       "#print axioms derived_denied_preserves\n#print axioms derived_reconcile_at_successor_preserves\n\nend Verified"))
    text = run("lean-axioms", [ROOT / ".raven/raven", "lean", "prove", audited])
    require("sorryAx" not in text and "ofReduceBool" not in text, "the derived proof depends on an unreviewed axiom")
    if faults:
        broken = work / "VerifiedFalse.lean"
        broken.write_text(lean.read_text().replace("end Verified",
                          "example : eligible childVector childVector \u27e8true, false, true, true\u27e9 = Reason.none := by decide\n\nend Verified"))
        text = run("lean-false-theorem", [ROOT / ".raven/raven", "lean", "prove", broken], expect_fail=True)
        require("error" in text.lower(), "a false statement was accepted by the prover")

    # ---- unit vectors, seeded defects and the native derived rebuild ---------------------------------------------------
    for mode in check_modes.select(("none", "speed")):
        run(f"unit-{mode}", ["odin", "test", PKG, "-vet", f"-o:{mode}", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true",
                             "-define:ODIN_TEST_THREADS=1", f"-out:{work}/unit-{mode}"])
        # The native fixtures create their stores under a private .raven of the working directory.
        fixture = work / ("fixture-" + mode)
        (fixture / ".raven").mkdir(mode=0o700, parents=True)
        text = run(f"native-{mode}", ["odin", "test", ROOT / "odin/runhost", "-vet", *(["-debug"] if mode == "none" else []),
                                      f"-o:{mode}", "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
                                      f"-define:ODIN_TEST_NAMES={NATIVE}", f"-out:{work}/native-{mode}"], cwd=fixture)
        require(re.search(r"Finished 1 test in [^\n]*successful", text), "the native derived test did not run exactly once")
    for mutant, test in UNIT_CONTROLS.items() if faults else ():
        text = run("unit-control-" + mutant, ["odin", "test", PKG, "-vet", "-o:none", f"-define:GITFINALIZE_MUTANT={mutant}",
                                               "-define:ODIN_TEST_THREADS=1", f"-out:{work}/unit-control-{mutant}"], expect_fail=True)
        require(test in text, f"control {mutant} did not fail {test}")

    # ---- Quint ---------------------------------------------------------------------------------------------------------
    model = HERE / "model.qnt"
    run("quint-check", [ROOT / ".raven/raven", "quint", "check", model])
    out = run("quint-witnesses", ["quint", "test", model, "--backend", "rust", "--match", "_run$",
                                  "--out-itf", str(evidence / "{test}.itf.json")])
    require("passing" in out and "failing" not in out, "witness runs did not all pass")
    traces = sorted(evidence.glob("*_run*.itf.json"))
    require(len(traces) >= 13, f"expected a trace per witness, found {len(traces)}")
    witnesses = len(traces)
    for seed in range(1, SEEDS + 1):
        target = evidence / f"seed-{seed}.itf.json"
        run(f"quint-seed-{seed}", ["quint", "run", model, "--backend", "rust", "--invariant", "safe", "--max-steps", str(STEPS),
                                    "--max-samples", "20", "--seed", str(seed), "--out-itf", str(target)])
        traces.append(target)
    clean = work / "replay-clean"
    run("replay-build-clean", ["odin", "build", HERE / "replay", "-vet", check_modes.tool(), f"-out:{clean}"])
    run("replay-clean", [clean, *traces])
    for mutant, field in REPLAY_CONTROLS.items() if faults else ():
        binary = work / ("replay-" + mutant)
        run("replay-build-" + mutant, ["odin", "build", HERE / "replay", "-vet", check_modes.tool(),
                                       f"-define:GITFINALIZE_MUTANT={mutant}", f"-out:{binary}"])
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

    # ---- real CLI binaries ---------------------------------------------------------------------------------------------
    for mode, flags in check_modes.select((("none", ["-debug", "-o:none"]), ("speed", ["-o:speed"]))):
        binary, driver = work / ("noko-" + mode), work / ("noko-driver-" + mode)
        run("cli-build-" + mode, ["python", "-IB", str(ROOT / "scripts/noko_artifact.py"), "build", "--", "odin", "build", ROOT / "odin/cmd/noko", "-vet", VET, *flags, f"-out:{binary}"])
        run("cli-build-driver-" + mode, ["odin", "build", ROOT / "odin/cmd/noko", VET, *flags, "-define:GF_DRIVER=true", f"-out:{driver}"])
        base = work / ("cli-" + mode)
        base.mkdir(mode=0o700)

        def new(name):
            return World(binary, base, name)

        success_cases(new)
        tamper_cases(new)
        refusal_cases(new, driver)
        recovery_cases(new, driver)
        barrier_cases(new, driver)
        summary["cli"].append(mode)
        print("cli cases passed", mode, flush=True)

    # ---- package boundaries (after) --------------------------------------------------------------------------------------
    run("deps-gitfinalize-after", [sys.executable, "-B", DEPS, PKG, *forbid])
    summary["traces"] = len(traces)
    (evidence / "summary.json").write_text(json.dumps(summary, indent=1))
    print("derived finalize gate passed; evidence", evidence.relative_to(ROOT))


if __name__ == "__main__":
    main()
