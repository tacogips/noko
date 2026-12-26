#!/usr/bin/env python3
"""Real processes over the typed library consumers and the CLI.

usage: process.py INSPECT DURABLE DURABLE_DRIVER NOKO NOKO_DRIVER

Every binary is absolute and comes from one build mode. Drivers are built with
-define:RUNHOST_DRIVER=true. Stores and homes are private synthetic fixtures
below RAVEN_RUN_DIR. The only worker is the offline scripted fixture, and its
own log counts physical starts. No network, account or user data.
"""
import hashlib
import json
import os
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

if len(sys.argv) != 6 or not all(os.path.isabs(a) for a in sys.argv[1:]):
    sys.exit("usage: process.py INSPECT DURABLE DURABLE_DRIVER NOKO NOKO_DRIVER")
INSPECT, DURABLE, DRIVER, NOKO, NOKO_DRIVER = sys.argv[1:]
ROOT = Path(__file__).resolve().parents[2]
WORK = Path(tempfile.mkdtemp(prefix="library-", dir=os.environ["RAVEN_RUN_DIR"])).resolve()
(WORK / "no-home").mkdir()
ENV = {"PATH": "/usr/bin:/bin", "HOME": str(WORK / "no-home"), "TMPDIR": str(WORK)}
CLEAN = "memory leaks=0 bad_frees=0"
FAILURES = []
CHECKS = [0]
STARTED = []


def check(cond, what):
    CHECKS[0] += 1
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return bool(cond)


def run(binary, args, **extra):
    return subprocess.run([binary, *args], capture_output=True, text=True, timeout=60,
                          env={**ENV, **extra}, stdin=subprocess.DEVNULL)


def records(r, what):
    """Ordered consumer records. The trailing memory record must be clean."""
    lines = r.stdout.splitlines()
    check(bool(lines) and lines[-1] == CLEAN and r.stderr == "",
          f"{what}: clean memory record and empty stderr: {r.stdout[-200:]!r} {r.stderr[:200]!r}")
    return lines[:-1]


def fields(line):
    return dict(p.split("=", 1) for p in line.split()[1:] if "=" in p)


def sha(data):
    return hashlib.sha256(data).hexdigest()


def tree(root):
    return {str(p.relative_to(root)): (p.lstat().st_mode, p.read_bytes() if p.is_file() else b"")
            for p in sorted(root.rglob("*")) if p.name != "owner.lock"}


def lit(i, text):
    return {"id": i, "kind": "literal", "text": text}


CHAIN = {"format": "noko-local-v1", "id": "t", "entryStepId": "a",
         "nodes": [lit("x", "hi"), {"id": "y", "kind": "pass"}],
         "steps": [{"id": "a", "nodeId": "x"}, {"id": "b", "nodeId": "y"}],
         "transitions": [{"fromStepId": "a", "target": {"kind": "local", "toStepId": "b"}}]}


def fanout(question):
    decl = {"items": ["left", "right"], "concurrency": 1}
    if question:
        decl["question"] = {"item": 1, "prompt": "Publish result?", "response": "boolean"}
    return {"format": "noko-local-v1", "id": "t", "entryStepId": "start",
            "nodes": [lit("seed", "go"), {"id": "ag", "kind": "agent"}, {"id": "cp", "kind": "pass"}],
            "steps": [{"id": "start", "nodeId": "seed"}, {"id": "each", "nodeId": "ag"},
                      {"id": "end", "nodeId": "cp"}],
            "transitions": [{"fromStepId": "start", "target": {
                "kind": "fanout", "targetStepId": "each", "joinStepId": "end", "fanoutDecl": decl}}]}


JOIN = json.dumps(["left-out", "right-out"], separators=(",", ":")).encode()


class Case:
    count = 0

    def __init__(self, wf):
        Case.count += 1
        self.dir = WORK / f"case{Case.count}"
        self.dir.mkdir()
        self.store, self.home, self.wd = self.dir / "store", self.dir / "home", self.dir / "wd"
        self.store.mkdir(mode=0o700)
        self.home.mkdir()
        self.wd.mkdir()
        (self.dir / "other").mkdir()
        self.claude = self.dir / "claude"
        fixture = (ROOT / "odin" / "flowrun" / "tests" / "claude_fixture.py").read_text()
        self.claude.write_text(f"#!{sys.executable}\n" + fixture)
        self.claude.chmod(0o755)
        rules = [{"prompt": p, "action": "reply", "text": f"{p}-out"} for p in ("left", "right", "true")]
        (self.home / "script.json").write_text(json.dumps({"rules": rules}))
        self.file = self.dir / "wf.json"
        self.file.write_text(json.dumps(wf) if isinstance(wf, dict) else wf)

    def grant(self, home=None):
        return [str(self.claude), str(self.wd), str(home or self.home)]

    def cli_grant(self):
        exe, wd, home = self.grant()
        return ["--authorize-launch", "--claude", exe, "--workdir", wd, "--home", home]

    def prompts(self):
        log = self.home / "launches.log"
        return [json.loads(l)["prompt"] for l in log.read_text().splitlines()] if log.exists() else []

    def create(self, rid, grant=True, binary=DURABLE, **env):
        return run(binary, ["create", str(self.store), str(rid), str(self.file), "16", "60000",
                            *(self.grant() if grant else ["-"])], **env)

    def resume(self, rid, expected="-", grant=None):
        return run(DURABLE, ["resume", str(self.store), str(rid), str(expected), *(grant or ["-"])])

    def status(self, rid):
        return run(DURABLE, ["status", str(self.store), str(rid)])

    def derive(self, parent, child, step, expected="-", grant=None):
        return run(DURABLE, ["derive", str(self.store), str(parent), str(child), step, str(expected),
                             *(grant or ["-"])])

    def cli(self, verb, rid, *tail, binary=NOKO, **env):
        return run(binary, ["workflow", verb, "--store", str(self.store), "--run-id", str(rid), *tail], **env)

    def view(self, rid):
        r = self.cli("status", rid)
        check(r.returncode == 0 and r.stdout.startswith("{"), f"cli status {rid}: {r.returncode} {r.stderr!r}")
        return json.loads(r.stdout) if r.stdout.startswith("{") else {}


def error(c, r, code, what, before=None, launches=None):
    """A refusal record and an unchanged store."""
    lines = records(r, what)
    head = fields(lines[0]) if lines else {}
    got = head.get("code", "none")
    check(r.returncode != 0 and got != "none" and got.startswith(code), f"{what}: {r.returncode} {lines[:1]}")
    if before is not None:
        check(tree(c.store) == before, f"{what}: the store is unchanged")
    if launches is not None:
        check(c.prompts() == launches, f"{what}: physical starts are {c.prompts()}")


def view_of(r, what):
    lines = records(r, what)
    got = {}
    for line in lines:
        word = line.split()[0]
        if word in ("create", "resume", "derive", "view", "lineage"):
            got.update(fields(line))
        elif word.startswith(("definition=", "digest=")):
            key, value = word.split("=")
            got[key] = value
    return got, lines


def case_inspect_and_literal():
    c = Case(CHAIN)
    source = c.file.read_bytes()
    cli = run(NOKO, ["workflow", "validate", "--file", str(c.file)])
    check(cli.returncode == 0, f"validate accepts: {cli.stderr!r}")
    instance = json.loads(cli.stdout)["instance"]
    got = records(run(INSPECT, [str(c.file), "compute"]), "inspect")
    want = ["inspect code=none executable=true digests=true entry=0 nodes=2 steps=2 edges=1 diagnostics=0",
            f"revision={sha(source)}", f"instance={instance}",
            "step index=0 node=0", "step index=1 node=1", "edge from=0 to=1"]
    check(got == want, f"inspect records: {got}")

    made = c.create(1, grant=False)
    check(made.returncode == 0, f"create succeeds: {made.returncode} {made.stdout!r}")
    head, lines = view_of(made, "create")
    cli_view = c.view(1)
    want = ["create exit=0 kind=View_Report code=none",
            "view id=1 revision=7 used=2 active=0 receipts=2 terminal=Succeeded pending=false",
            f"definition={sha(source)}", f"digest={cli_view.get('digest')}"]
    for i, receipt in enumerate(cli_view.get("receipts", [])):
        serial, step, wave, item, attempt = receipt["key"]
        check((int(serial), int(step), receipt["disposition"]) == (i + 1, i, "success"), f"receipt {i}: {receipt}")
        want.append(f"receipt serial={serial} step={step} item={item} attempt={attempt} disposition=Success size=2")
    want.append(f"sink size=2 hash={sha(b'hi')}")
    check(lines == want, f"create records: {lines}")
    check(cli_view.get("revision") == "7" and cli_view.get("definition") == sha(source), f"cli parity: {cli_view}")

    c.file.unlink()
    before = tree(c.store)
    status = records(c.status(1), "status")
    check(status == ["status id=1 revision=7 terminal=true cause=succeeded"], f"status record: {status}")
    again = c.resume(1, 7)
    check(records(again, "resume")[1:] == lines[1:] and again.returncode == 0, "terminal resume repeats the view")
    cli = c.cli("resume", 1)
    check(cli.returncode == 0 and tree(c.store) == before, "cli terminal resume changes nothing")
    error(c, c.resume(1, 0), "stale_revision", "stale terminal resume", before)
    error(c, c.resume(1, 8), "stale_revision", "future terminal resume", before)

    # CLI creates, the library reads.
    other = Case(CHAIN)
    r = other.cli("run", 2, str(other.file))
    check(r.returncode == 0, f"cli run: {r.stderr!r}")
    other.file.unlink()
    check(records(other.status(2), "status of cli run") == ["status id=2 revision=7 terminal=true cause=succeeded"],
          "library status reads a CLI run")
    head, _ = view_of(other.resume(2), "resume of cli run")
    check(head.get("digest") == json.loads(r.stdout)["digest"], "library resume confirms the CLI digest")


def case_preview():
    """A legacy document stays a preview, without digests or a store write."""
    doc = {"id": "w", "entryStepId": "a", "nodes": [{"id": "n"}],
           "steps": [{"id": "a", "nodeId": "n"}, {"id": "b", "nodeId": "n"}],
           "transitions": [{"fromStepId": "a", "target": {"kind": "local", "toStepId": "b"}}]}
    c = Case(json.dumps(doc))
    got = records(run(INSPECT, [str(c.file), "compute"]), "preview inspect")
    zero = "0" * 64
    want = ["inspect code=none executable=false digests=false entry=0 nodes=1 steps=2 edges=1 diagnostics=0",
            f"revision={zero}", f"instance={zero}",
            "step index=0 node=0", "step index=1 node=0", "edge from=0 to=1"]
    check(got == want, f"preview records: {got}")
    check(not any(c.store.iterdir()), "preview inspection writes no store")


def case_interrupted(creator):
    c = Case(fanout(False))
    if creator == "library":
        r = c.create(3, binary=DRIVER, RH_CRASH_POINT="after_reserve:3")
    else:
        r = c.cli("run", 3, *c.cli_grant(), str(c.file), binary=NOKO_DRIVER, RH_CRASH_POINT="after_reserve:3")
    what = f"{creator} interrupted"
    check(r.returncode == 42 and c.prompts() == ["left"], f"{what}: cut after the right reservation: {r.returncode}")
    accepted = c.view(3).get("receipts")
    check(records(c.status(3), what) == ["status id=3 revision=8 terminal=false cause="], f"{what}: status")
    before = tree(c.store)
    error(c, c.resume(3, 7, c.grant()), "stale_revision", f"{what}: stale", before, ["left"])
    error(c, c.resume(3, 8), "denied", f"{what}: no grant", before, ["left"])
    error(c, c.resume(3, 8, c.grant(c.dir / "other")), "denied", f"{what}: other home", before, ["left"])
    exe, wd, home = c.grant()
    error(c, c.resume(3, 8, ["/usr/bin/false", wd, home]), "denied", f"{what}: other executable", before, ["left"])
    c.file.unlink()
    r = c.resume(3, 8, c.grant())
    head, _ = view_of(r, what)
    check(r.returncode == 0 and head.get("terminal") == "Succeeded" and c.prompts() == ["left", "right"],
          f"{what}: only right starts: {r.returncode} {c.prompts()}")
    done = c.view(3)
    check(done.get("receipts", [])[:len(accepted)] == accepted, f"{what}: accepted work is retained")
    check(done.get("terminal", {}).get("sink") == {"size": str(len(JOIN)), "hash": sha(JOIN)},
          f"{what}: ordered join survives the restart")


def case_ambiguous_and_cancel():
    c = Case(fanout(False))
    r = c.create(4, binary=DRIVER, RH_CRASH_POINT="after_dispatch:3")
    check(r.returncode == 42 and c.prompts() == ["left"], f"cut after dispatch: {r.returncode} {c.prompts()}")
    r = c.resume(4, "-", c.grant())
    head, _ = view_of(r, "orphaned dispatch")
    check(r.returncode == 1 and head.get("terminal") == "Ambiguous" and c.prompts() == ["left"],
          f"orphaned dispatch is ambiguous without a start: {r.returncode} {head}")
    before = tree(c.store)
    error(c, c.derive(4, 40, "end", "-", c.grant()), "rerun_uncertain_work", "uncertain parent", before, ["left"])

    c = Case(fanout(False))
    c.create(5, binary=DRIVER, RH_CRASH_POINT="after_reserve:3")
    r = c.cli("cancel", 5)
    check(r.returncode == 0, f"cli cancel: {r.returncode} {r.stderr!r}")
    r = c.resume(5, "-", c.grant())
    head, _ = view_of(r, "cancelled resume")
    check(r.returncode == 130 and head.get("terminal") == "Cancelled" and c.prompts() == ["left"],
          f"cancellation is kept: {r.returncode} {head}")
    before = tree(c.store)
    error(c, c.derive(5, 50, "end", "-", c.grant()), "rerun_", "cancelled parent never reached the join", before,
          ["left"])


def case_question():
    c = Case(fanout(True))
    r = c.create(6)
    head, _ = view_of(r, "parked create")
    check(r.returncode == 0 and head.get("pending") == "true" and head.get("revision") == "9"
          and c.prompts() == ["left"], f"create parks: {r.returncode} {head}")
    pending = c.view(6).get("pending_question", {})
    before = tree(c.store)
    r = c.resume(6, 9)
    head, _ = view_of(r, "redisplay")
    check(r.returncode == 0 and head.get("pending") == "true" and tree(c.store) == before and c.prompts() == ["left"],
          "library redisplay needs no grant and appends nothing")
    check(c.cli("resume", 6).returncode == 0 and tree(c.store) == before, "cli redisplay appends nothing")
    answer = ["--question-id", pending.get("id", ""), "--answer", "true"]
    stale = c.cli("continue", 6, *answer, "--if-revision", "7", *c.cli_grant())
    check(stale.returncode == 1 and "stale_question" in stale.stderr and tree(c.store) == before, "stale answer")
    error(c, c.derive(6, 60, "end", "-", c.grant()), "rerun_unsettled", "unsettled parent", before, ["left"])
    ok = c.cli("continue", 6, *answer, "--if-revision", pending.get("revision", "0"), *c.cli_grant())
    check(ok.returncode == 0 and c.prompts() == ["left", "true"], f"one authorized continue: {ok.stderr!r}")
    after = tree(c.store)
    again = c.cli("continue", 6, *answer, "--if-revision", pending.get("revision", "0"), *c.cli_grant())
    check(again.returncode == 1 and tree(c.store) == after, "conflicting second answer is refused")
    head, _ = view_of(c.resume(6), "answered resume")
    check(head.get("terminal") == "Succeeded" and c.prompts() == ["left", "true"], "answered run is terminal")
    before = tree(c.store)
    error(c, c.derive(6, 61, "end", "-", c.grant()), "rerun_unsupported_carry", "question parent", before,
          ["left", "true"])


def case_derive():
    c = Case(fanout(False))
    r = c.create(7)
    head, _ = view_of(r, "parent")
    check(r.returncode == 0 and c.prompts() == ["left", "right"], f"parent succeeds: {r.returncode}")
    parent_rev = head.get("revision")
    parent = c.view(7)
    before = tree(c.store)
    error(c, c.derive(7, 70, "end", 0, c.grant()), "stale_revision", "stale parent", before, ["left", "right"])
    error(c, c.derive(7, 7, "end", "-", c.grant()), "usage", "parent reuse", before, ["left", "right"])
    error(c, c.derive(7, 70, "nope", "-", c.grant()), "rerun_unknown_step", "unknown step", before)
    error(c, c.derive(7, 70, "end"), "denied", "derive without grant", before, ["left", "right"])

    r = c.derive(7, 70, "end", parent_rev, c.grant())
    head, lines = view_of(r, "derive join")
    check(r.returncode == 0 and c.prompts() == ["left", "right"], f"join child starts nothing: {r.returncode}")
    check([l for l in lines if l.startswith(("lineage", "delivery"))] == [
        f"lineage published=true parent=7 child=70 revision={parent_rev} form=Joined count=2 deliveries=2 select=None",
        "delivery child=70 source=7 slot=0", "delivery child=70 source=7 slot=1"], f"join lineage: {lines}")
    report = run(NOKO, ["session", "lineage", "70", "--store", str(c.store)])
    check(report.returncode == 0 and report.stdout.startswith("{"), f"cli reads library lineage: {report.stderr!r}")
    child = c.view(70)
    check(child.get("terminal", {}).get("sink") == {"size": str(len(JOIN)), "hash": sha(JOIN)}, "child join bytes")

    r = c.derive(7, 71, "start", parent_rev, c.grant())
    head, lines = view_of(r, "derive entry")
    check(r.returncode == 0 and c.prompts() == ["left", "right", "left", "right"], f"entry child: {c.prompts()}")
    check(f"lineage published=true parent=7 child=71 revision={parent_rev} form=Empty count=0 deliveries=0 select=None"
          in lines, f"entry lineage: {lines}")

    cli = c.cli("rerun", 72, "--from-run", "7", "--from-step", "end", *c.cli_grant())
    check(cli.returncode == 0, f"cli rerun: {cli.returncode} {cli.stderr!r}")
    head, _ = view_of(c.resume(72), "library resume of a CLI child")
    check(head.get("terminal") == "Succeeded" and head.get("id") == "72", f"library reads a CLI child: {head}")

    before = tree(c.store)
    error(c, c.derive(7, 70, "end", parent_rev, c.grant()), "", "duplicate child", before)
    check(c.view(7) == parent, "the parent is unchanged")

    racers = [subprocess.Popen([DURABLE, "derive", str(c.store), "7", "73", "end", parent_rev, *c.grant()],
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, env=ENV)
              for _ in range(2)]
    STARTED.extend(racers)
    codes = []
    for p in racers:
        out, _ = p.communicate(timeout=60)
        check(out.rstrip().endswith(CLEAN), f"racer memory: {out[-200:]!r}")
        codes.append(p.returncode)
    check(sorted(code == 0 for code in codes) == [False, True], f"one racing derive wins: {codes}")
    check(c.view(7) == parent, "the parent survives the race")


def case_busy():
    c = Case(CHAIN)
    owner = subprocess.Popen([NOKO_DRIVER, "workflow", "run", "--store", str(c.store), "--run-id", "8", str(c.file)],
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE, env={**ENV, "RH_PAUSE_POINT": "after_create"})
    STARTED.append(owner)
    deadline = time.time() + 30
    stopped = False
    while time.time() < deadline and not stopped:
        pid, status = os.waitpid(owner.pid, os.WUNTRACED | os.WNOHANG)
        if pid and os.WIFSTOPPED(status):
            stopped = True
        elif pid:
            break
        else:
            time.sleep(0.01)
    if check(stopped, "the owner pauses while it holds the store"):
        before = tree(c.store)
        error(c, c.resume(8), "busy", "busy resume", before)
        error(c, c.derive(8, 80, "a"), "busy", "busy derive", before)
    owner.send_signal(signal.SIGKILL)
    owner.wait(timeout=30)


def case_refusals():
    dangling = dict(CHAIN, transitions=[{"fromStepId": "a", "target": {"kind": "local", "toStepId": "gone"}}])
    for name, wf, code in (("malformed", "{\"format\":", "invalid_json"), ("dangling", dangling, "invalid_plan")):
        c = Case(wf)
        got = records(run(INSPECT, [str(c.file), "compute"]), name)
        check(bool(got) and fields(got[0]).get("code") == code, f"{name} inspect: {got[:1]}")
        error(c, c.create(9, grant=False), "invalid", f"{name} create", {})
    c = Case(fanout(False))
    error(c, c.create(9, grant=False), "denied", "agent work without consent", {}, [])
    c = Case(CHAIN)
    error(c, c.create(9), "denied", "unused authority", {}, [])
    error(c, c.create(0, grant=False), "usage", "zero run ID", {})
    missing = c.dir / "absent"
    r = run(DURABLE, ["create", str(missing), "9", str(c.file), "16", "60000", "-"])
    error(c, r, "missing", "missing root")
    check(not missing.exists(), "a missing root is never created")
    public = c.dir / "public"
    public.mkdir()
    public.chmod(0o755)
    linked = c.dir / "linked"
    linked.symlink_to(c.store)
    for name, root in (("public", public), ("linked", linked)):
        r = run(DURABLE, ["create", str(root), "9", str(c.file), "16", "60000", "-"])
        error(c, r, "", f"{name} store", {})
    check(not any(public.iterdir()), "a public store stays empty")
    for name in ("source", "instance"):
        c = Case(CHAIN)
        check(c.create(10, grant=False).returncode == 0, f"{name}: create")
        path = c.store / ("h-%016x" % 10) / name
        data = bytearray(path.read_bytes())
        data[-1] ^= 1
        mode = path.stat().st_mode & 0o777
        path.chmod(0o600)
        path.write_bytes(bytes(data))
        path.chmod(mode)
        before = tree(c.store)
        error(c, c.resume(10), "", f"changed stored {name}", before)


def case_fence_order():
    """Stale refusal precedes receipt repair, and damaged evidence precedes it."""
    c = Case(CHAIN)
    check(c.create(11, grant=False).returncode == 0, "fence order: create")
    receipt = c.store / ("h-%016x" % 11) / "receipt"
    receipt.unlink()
    before = tree(c.store)
    error(c, c.resume(11, 6), "stale_revision", "stale resume before repair", before)
    check(not receipt.exists(), "a stale resume repairs no receipt")
    r = c.resume(11, 7)
    check(r.returncode == 0 and receipt.exists(), f"a matching resume repairs the receipt: {r.returncode} {r.stdout!r}")

    path = c.store / ("h-%016x" % 11) / "source"
    data = bytearray(path.read_bytes())
    data[-1] ^= 1
    mode = path.stat().st_mode & 0o777
    path.chmod(0o600)
    path.write_bytes(bytes(data))
    path.chmod(mode)
    before = tree(c.store)
    r = c.resume(11, 6)
    error(c, r, "", "damaged evidence with a stale expectation", before)
    check("code=stale_revision" not in r.stdout, f"invalid evidence takes precedence: {r.stdout!r}")


def case_historical_routes():
    """The CLI observes an earlier completed run. The typed resume never does."""
    # The launch-profile fixtures read their binary from argv at import time.
    saved_argv, saved_path = sys.argv, list(sys.path)
    sys.argv = ["check.py", NOKO]
    sys.path.insert(0, str(ROOT / "tests" / "launch_profiles"))
    try:
        import history_fixtures as hf
    finally:
        sys.argv, sys.path[:] = saved_argv, saved_path
    failed = len(hf.check.failures)
    rid = 12
    old_env = hf.check.ENV
    hf.check.ENV = {**old_env, **ENV}
    try:
        c, _ = hf.terminal_run(hf.legacy_writer(WORK), rid)
    finally:
        hf.check.ENV = old_env
    check(len(hf.check.failures) == failed, f"the historical fixture is built: {hf.check.failures[failed:]}")
    binding = (hf.host(c, rid) / "binding").read_bytes()[:8]
    manifest = (hf.host(c, rid) / "model-manifest").read_bytes()
    check(binding == b"NOKOHST3" and hf.OLD.encode() in manifest, f"the fixture is a historical record: {binding}")
    before, launched = tree(c.store), c.launches()

    reader = hf.sources.reader_tree(WORK / "history-reader", extra=("tests/workflow_library/durable",))
    cli = hf.sources.build(reader / "odin/cmd/noko", reader / "noko")
    durable = hf.sources.build(reader / "tests/workflow_library/durable", reader / "durable")

    def observe(binary):
        views = []
        for args in (hf.status_args(c, rid), hf.resume_args(c, rid)):
            r = hf.invoke(binary, args, extra=ENV)
            check(r.returncode == 0 and r.stdout.startswith("{"),
                  f"cli observes the completed run: {args[1]} {r.returncode} {r.stderr!r}")
            views.append(json.loads(r.stdout) if r.stdout.startswith("{") else {})
        check(views[0] == views[1] and "terminal" in views[0], f"cli status and resume agree: {views}")
        return views[0]

    ordinary = observe(NOKO)
    seen = observe(cli)
    revision = str(seen.get("revision", ""))
    # The refusal precedes the revision fence, so a wrong value would not show below.
    check(revision.isdigit(), f"the observed run states its revision: {seen}")
    grant = [str(c.exe["claude"]), str(c.wd), str(c.roots["claude"])]
    check(str(ordinary.get("revision")) == revision, "the production CLI confirms the same revision")
    control = run(DURABLE, ["resume", str(c.store), str(rid), revision, *grant])
    control_rows = records(control, "ordinary reader of the synthetic digest")
    view = fields(control_rows[1]) if len(control_rows) >= 2 else {}
    check(control.returncode == 0 and bool(control_rows) and fields(control_rows[0]).get("kind") == "View_Report"
          and view.get("revision") == revision and view.get("terminal") not in (None, "none"),
          f"ordinary reader confirms the terminal view: {control_rows}")
    check(tree(c.store) == before and c.launches() == launched, "ordinary reads leave the store unchanged")
    for expected in ("-", revision):
        for supplied in (None, grant):
            what = f"typed resume of a historical run, expected={expected} grant={bool(supplied)}"
            r = run(durable, ["resume", str(c.store), str(rid), expected, *(supplied or ["-"])])
            lines = records(r, what)
            head = fields(lines[0]) if lines else {}
            check(r.returncode != 0 and len(lines) == 1 and head.get("kind") == "Error"
                  and head.get("code") == "corrupt_validate", f"{what}: {lines}")
            check(tree(c.store) == before, f"{what}: the store is unchanged")
            check(c.launches() == launched, f"{what}: no worker starts")
    check(observe(cli) == seen and tree(c.store) == before and c.launches() == launched,
          "cli observation is unchanged afterwards")


try:
    case_inspect_and_literal()
    case_preview()
    case_interrupted("library")
    case_interrupted("cli")
    case_ambiguous_and_cancel()
    case_question()
    case_derive()
    case_busy()
    case_refusals()
    case_fence_order()
    case_historical_routes()
finally:
    for p in STARTED:
        if p.poll() is None:
            p.kill()
            p.wait(timeout=30)

if FAILURES:
    print(f"library process suite FAILED {len(FAILURES)} of {CHECKS[0]} checks in {WORK}")
    sys.exit(1)
print(f"library process suite ok, {CHECKS[0]} checks")
