#!/usr/bin/env python3
"""Process level acceptance for `noko workflow rerun` and `noko session lineage`.

Usage: python -B tests/rerun_evidence/processes.py REAL_BINARY DRIVER_BINARY
       (absolute paths, run once per build mode under an existing RAVEN_RUN_DIR)

The real binary runs fresh private stores against the offline scripted Claude
fixture (odin/flowrun/tests/claude_fixture.py). No network, provider, account
or ambient HOME is used. Every launch is counted from the fixture's own log,
never from the code under test. Waits are rendezvous files or journal growth
with a bounded poll, never sleep as evidence.

Exit codes. 0 all cases passed and nothing is uncovered. 1 a check failed.
3 every check passed but a required hook is missing, so the evidence is
incomplete. The missing paths are printed as UNCOVERED lines with the exact
recommendation, and are never skipped silently.
"""
import hashlib
import importlib.util
import json
import os
import shutil
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

if len(sys.argv) != 3 or not all(os.path.isabs(a) for a in sys.argv[1:]):
    sys.exit("usage: processes.py ABS_REAL_NOKO ABS_DRIVER_NOKO")
BIN, DRIVER = sys.argv[1:]
ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "scripts"))
import check_modes  # noqa: E402
import fault_controls  # noqa: E402
FIX = Path(__file__).resolve().parent / "fixtures"
sys.path.insert(0, str(ROOT / "odin/runhost"))
from scratch import active_run  # noqa: E402

RUN = active_run()
if RUN is None:
    sys.exit("run under an existing RAVEN_RUN_DIR (.raven/raven builds run)")
for path in (BIN, DRIVER):
    if not os.access(path, os.X_OK):
        sys.exit(f"missing executable {path}")
WORK = Path(tempfile.mkdtemp(prefix="rerun-evidence-", dir=RUN))
PRIVATE_PROCESS_HOME = WORK / "home"
PRIVATE_PROCESS_HOME.mkdir()
ENV = {"PATH": "/usr/bin:/bin", "HOME": str(PRIVATE_PROCESS_HOME),
       "TMPDIR": str(WORK), "TMP": str(WORK), "TEMP": str(WORK)}
FAST = 60
SECRET = "SYNTH-SECRET"

failures = []
uncovered = []
checked = 0
procs = []


def check(cond, what):
    global checked
    checked += 1
    if not cond:
        failures.append(what)
        print(f"FAIL: {what}", flush=True)
    return bool(cond)


def gap(what, recommendation):
    uncovered.append((what, recommendation))


def sha(data):
    return hashlib.sha256(data).hexdigest()


def compact(value):
    return json.dumps(value, separators=(",", ":"), ensure_ascii=False).encode()


def run_bin(binary, args, extra_env=None, timeout=FAST, stdout=None):
    env = {**ENV, **(extra_env or {})}
    return subprocess.run([binary, *args], stdout=stdout or subprocess.PIPE, stderr=subprocess.PIPE,
                          text=True, timeout=timeout, env=env, stdin=subprocess.DEVNULL)


def run(args, **kw):
    return run_bin(BIN, args, **kw)


def spawn(args, binary=None, extra_env=None):
    p = subprocess.Popen([binary or BIN, *args], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                         env={**ENV, **(extra_env or {})}, stdin=subprocess.DEVNULL)
    procs.append(p)
    return p


def finish(p, timeout=FAST):
    out, err = p.communicate(timeout=timeout)
    return p.returncode, out, err


def wait_for(path, timeout=25):
    end = time.time() + timeout
    while time.time() < end:
        if Path(path).exists():
            return True
        time.sleep(0.01)
    return False


def pid_gone(pid, timeout=15):
    end = time.time() + timeout
    while time.time() < end:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return True
        except PermissionError:
            return False
        time.sleep(0.02)
    return False


def launch_pid(home, key, timeout=25):
    path = Path(home) / f"launch-{key}"
    end = time.time() + timeout
    while time.time() < end:
        text = path.read_text().strip() if path.exists() else ""
        if text.isdigit():
            return int(text)
        time.sleep(0.01)
    return 0


def cleanup():
    for case in WORK.iterdir():
        home = case / "home"
        if home.is_dir():
            for launch in home.glob("launch-*"):
                (home / ("release-" + launch.name[len("launch-"):])).touch(exist_ok=True)
    for p in procs:
        if p.poll() is None:
            try:
                p.terminate()
            except ProcessLookupError:
                pass
    for p in procs:
        try:
            p.wait(timeout=5)
        except subprocess.TimeoutExpired:
            p.kill()
            p.wait(timeout=5)
    for launch in WORK.glob("*/home/launch-*"):
        try:
            pid = int(launch.read_text().strip())
            if not pid_gone(pid, timeout=2):
                os.kill(pid, signal.SIGKILL)
        except (ValueError, ProcessLookupError, PermissionError, OSError):
            pass


def load(name):
    return (FIX / name).read_bytes()


def host(store, rid):
    return Path(store) / ("h-%016x" % rid)


def journal_dir(store, rid):
    return Path(store) / ("%016x" % rid)


def snapshot(*dirs):
    """Content, mode and mtime of every file under the dirs, keyed by path."""
    image = {}
    for d in dirs:
        d = Path(d)
        if not d.exists():
            image[str(d)] = None
            continue
        for p in [d, *sorted(d.rglob("*"))]:
            info = p.lstat()
            body = sha(p.read_bytes()) if p.is_file() else ""
            image[str(p)] = (info.st_mode, info.st_size, info.st_ino, info.st_mtime_ns, body)
    return image


def whole_store(store):
    image = snapshot(store)
    return {k: v for k, v in image.items() if not k.endswith("owner.lock")}


def names_absent(store, rid):
    return not host(store, rid).exists() and not journal_dir(store, rid).exists()


class Case:
    _next = 0

    def __init__(self, script=None):
        Case._next += 1
        self.dir = WORK / f"case{Case._next:02d}"
        self.dir.mkdir(mode=0o700)
        self.store = self.dir / "store"
        self.store.mkdir(mode=0o700)
        self.home = self.dir / "home"
        self.home.mkdir(mode=0o700)
        self.wd = self.dir / "wd"
        self.wd.mkdir(mode=0o700)
        self.claude = self.dir / "claude"
        fixture = (ROOT / "odin" / "flowrun" / "tests" / "claude_fixture.py").read_text()
        self.claude.write_text(f"#!{sys.executable}\n" + fixture)
        self.claude.chmod(0o755)
        self.workflows = {}
        if script is not None:
            self.script(script)

    def script(self, rules):
        (self.home / "script.json").write_text(json.dumps({"rules": rules}))

    def grant(self):
        return ["--authorize-launch", "--claude", str(self.claude),
                "--workdir", str(self.wd), "--home", str(self.home)]

    def wf(self, name):
        if name not in self.workflows:
            p = self.dir / name
            p.write_bytes(load(name))
            self.workflows[name] = p
        return self.workflows[name]

    def launches(self):
        log = self.home / "launches.log"
        if not log.exists():
            return []
        return [json.loads(l) for l in log.read_text().splitlines() if l.strip()]

    def prompts(self, since=0):
        return [l["prompt"] for l in self.launches()[since:]]

    def run_args(self, rid, name, grant=True):
        return ["workflow", "run", "--store", str(self.store), "--run-id", str(rid),
                *(self.grant() if grant else []), str(self.wf(name))]

    def run(self, rid, name, grant=True):
        return run(self.run_args(rid, name, grant))

    def rerun_args(self, child, parent, step, grant=True):
        return ["workflow", "rerun", "--store", str(self.store), "--run-id", str(child),
                "--from-run", str(parent), "--from-step", step, *(self.grant() if grant else [])]

    def rerun(self, child, parent, step, grant=True, **kw):
        return run(self.rerun_args(child, parent, step, grant), **kw)

    def status(self, rid):
        r = run(["workflow", "status", "--store", str(self.store), "--run-id", str(rid)])
        return r, (json.loads(r.stdout) if r.stdout.startswith("{") else {})

    def lineage(self, rid):
        r = run(["session", "lineage", str(rid), "--store", str(self.store), "--output", "json"])
        return r, (json.loads(r.stdout) if r.stdout.startswith("{") else {})

    def leaks(self, text):
        bad = [str(self.dir), str(self.store), str(self.home), str(self.wd), str(self.claude), SECRET]
        return [b for b in bad if b in text]


def err(verb, code):
    return f"noko: workflow {verb}: {code}\n"


def reply(prompt, text):
    return {"prompt": prompt, "action": "reply", "text": text}


def gate(prompt, key, text):
    return {"prompt": prompt, "action": "gate", "key": key, "text": text}


def sink_hash(view):
    return (view.get("terminal") or {}).get("sink", {}).get("hash") if (view.get("terminal") or {}).get("sink") else None


def run_gated_parent(c, rid, name, first, second):
    """Run a two item fanout whose items complete in reverse order."""
    c.script(first)
    p = spawn(c.run_args(rid, name))
    ok = wait_for(c.home / "launch-L") and wait_for(c.home / "launch-R")
    check(ok, f"parent {rid} reaches both gated items")
    journal = journal_dir(c.store, rid) / "journal"
    before = journal.stat().st_size if journal.exists() else 0
    (c.home / "release-R").touch()
    end = time.time() + 20
    grew = False
    while time.time() < end:
        if journal.exists() and journal.stat().st_size > before:
            grew = True
            break
        time.sleep(0.01)
    check(grew, f"parent {rid} right item settles first")
    check(p.poll() is None, f"parent {rid} still waits for the left item")
    (c.home / "release-L").touch()
    code, out, serr = finish(p)
    return code, out, serr


TEXT_L = 'L"1\\x'
TEXT_R = 'R"2\\y'
TEXT_L2 = 'L"3\\x'
TEXT_R2 = 'R"4\\y'
SINK_OLD = sha(compact([TEXT_L, TEXT_R]))
SINK_NEW = sha(compact([TEXT_L2, TEXT_R2]))


def check_report_clean(c, r, what):
    check(c.leaks(r.stdout + r.stderr) == [], f"{what} prints no path, grant or payload text")


def lineage_of(report):
    return report["rerun"]["lineage"]


def deliveries_ok(c, lin, child, count, what):
    d = lin["deliveries"]
    check(len(d) == count, f"{what} has {count} deliveries: {len(d)}")
    check([x["slot"] for x in d] == [str(i) for i in range(len(d))], f"{what} slots are ordered")
    keys = [tuple(x["origin"]) for x in d]
    check(len(set(keys)) == len(keys), f"{what} origin keys are distinct")
    items = [int(x["origin"][3]) for x in d]
    check(items == sorted(items), f"{what} origins follow declaration order")
    check(all(x["destination"] == [child, lin["step"], x["slot"]] for x in d), f"{what} destinations name child step slot")
    check(all(x["origin_run"] for x in d), f"{what} origin run is named")
    return d


def case_join_and_worker():
    c = Case()
    first = [gate("left", "L", TEXT_L), gate("right", "R", TEXT_R)]
    code, out, serr = run_gated_parent(c, 1, "join_fanout.json", first, None)
    v = json.loads(out) if out.startswith("{") else {}
    check(code == 0 and v.get("terminal", {}).get("cause") == "succeeded", f"parent succeeds: {code} {serr!r}")
    check(sink_hash(v) == SINK_OLD, "parent sink is the ordered escaped join")
    check(sorted(c.prompts()) == ["left", "right"], "parent launched each item once")
    _, pv = c.status(1)
    source = (host(c.store, 1), journal_dir(c.store, 1))
    before = snapshot(*source)
    base = len(c.launches())

    # select the join, child gets two fresh ordered deliveries and no calls
    r = c.rerun(2, 1, "end")
    check(r.returncode == 0 and r.stderr == "", f"join rerun: {r.returncode} {r.stderr!r}")
    rep = json.loads(r.stdout) if r.stdout.startswith("{") else {"rerun": {"lineage": {}, "outcome": {}, "selection": {}}}
    check(r.stdout.endswith("\n") and r.stdout.count("\n") == 1 and compact(rep) + b"\n" == r.stdout.encode(),
          "join rerun report is one compact JSON line")
    body = rep["rerun"]
    lin = lineage_of(rep)
    check(body["parent"] == "1" and body["child"] == "2", "report names parent and child")
    check(body["selection"]["kind"] == "ready" and body["selection"]["form"] == "joined", f"join selection: {body['selection']}")
    check(lin["parent"] == "1" and lin["child"] == "2", "lineage names parent and child")
    check(lin["head_revision"] == pv.get("revision") and lin["chain"] == pv.get("digest"),
          "lineage binds the source head revision and chain digest")
    check(lin["definition"] == sha(load("join_fanout.json")) and lin["parent_definition"] == lin["definition"],
          "lineage binds the definition digest")
    check(lin["parent_binding"] == "plain" and lin["base_used"] == "0", "join child has a plain parent and base 0")
    d = deliveries_ok(c, lin, "2", 2, "join")
    check(len({json.dumps(x["ref"]) for x in d}) == 2 and all(x["ref"] for x in d), "join origins carry two distinct refs")
    counts = lin["counts"]
    check(counts is not None and (counts["reservations"], counts["executed"], counts["accepted"], counts["imports"]) == ("1", "1", "1", "2"),
          f"join counts keep reservations executed accepted and imports apart: {counts}")
    check([s["executed"] for s in (counts or {}).get("steps", [])] == ["1"]
          and counts["steps"][0]["step"] == body["selection"]["step"], "only the join step executed")
    out_c = body["outcome"]
    check(out_c.get("cause") == "succeeded" and (out_c.get("sink") or {}).get("hash") == SINK_OLD,
          "child join result bytes equal the parent join result")
    check(len(c.launches()) == base, "join rerun makes zero provider calls")
    check(snapshot(*source) == before, "join rerun leaves the source files and journal untouched")
    check_report_clean(c, r, "join report")
    r2, lv = c.lineage(2)
    check(r2.returncode == 0 and r2.stderr == "" and lv.get("lineage") == lin, "lineage after reopen equals the rerun lineage")
    check(lv.get("head", {}).get("cause") == "succeeded", "lineage head shows the settled child")
    check_report_clean(c, r2, "lineage output")
    snap = whole_store(c.store)
    r3 = run(["session", "lineage", "2", "--store", str(c.store)])
    check(r3.stdout == r2.stdout and whole_store(c.store) == snap, "lineage is read only and repeatable")
    rs_, sv = c.status(2)
    check(rs_.returncode == 0 and sv.get("terminal", {}).get("cause") == "succeeded", "status reads the child")
    rse = run(["session", "status", "2", "--store", str(c.store)])
    check(rse.returncode == 0, f"session status accepts the child: {rse.stderr!r}")

    # repeated NEW refuses and changes nothing
    snap = snapshot(host(c.store, 2), journal_dir(c.store, 2))
    r = c.rerun(2, 1, "end")
    check(r.returncode == 1 and r.stdout == "" and len(c.launches()) == base, f"repeated NEW refused: {r.returncode} {r.stderr!r}")
    check(snapshot(host(c.store, 2), journal_dir(c.store, 2)) == snap, "repeated NEW leaves the child unchanged")
    r = c.rerun(2, 1, "each")
    check(r.returncode == 1 and r.stdout == "" and len(c.launches()) == base, "repeated NEW with another step refused")

    # select the worker, two fresh calls, one join and changed output
    c.script([reply("left", TEXT_L2), reply("right", TEXT_R2)])
    r = c.rerun(3, 1, "each")
    check(r.returncode == 0, f"worker rerun: {r.returncode} {r.stderr!r}")
    rep = json.loads(r.stdout) if r.stdout.startswith("{") else {"rerun": {"lineage": {}, "outcome": {}, "selection": {}}}
    lin = lineage_of(rep)
    check(sorted(c.prompts(base)) == ["left", "right"], f"worker rerun launched each worker once: {c.prompts(base)}")
    check(rep["rerun"]["selection"]["kind"] == "wave" and lin["base_used"] == "1", "worker child reserves the wave context")
    counts = lin["counts"] or {}
    # A wave child regenerates from its trigger, so it carries no origin. The
    # reserved wave context is neither an execution nor an import.
    check((counts.get("executed"), counts.get("accepted"), counts.get("imports")) == ("3", "3", "0"),
          f"worker counts are two workers and a join with no import: {counts}")
    check(sorted(s["executed"] for s in counts.get("steps", [])) == ["1", "2"], "worker steps execute two and one")
    check((rep["rerun"]["outcome"].get("sink") or {}).get("hash") == SINK_NEW, "regenerated evidence changes the output")
    check(snapshot(*source) == before, "worker rerun leaves the source untouched")
    check_report_clean(c, r, "worker report")
    base2 = len(c.launches())

    # second generation after reopen follows the imported links
    r = c.rerun(4, 3, "end")
    check(r.returncode == 0 and r.stderr == "", f"second generation rerun: {r.returncode} {r.stderr!r}")
    rep = json.loads(r.stdout) if r.stdout.startswith("{") else {"rerun": {"lineage": {}, "outcome": {}}}
    lin = lineage_of(rep)
    check(lin.get("parent") == "3" and lin.get("parent_binding") == "derived", "second generation names its immediate derived parent")
    check((rep["rerun"]["outcome"].get("sink") or {}).get("hash") == SINK_NEW, "second generation carries the regenerated bytes")
    check(len(c.launches()) == base2, "second generation makes zero provider calls")
    check(len(lin.get("deliveries", [])) == 2, "second generation has two deliveries")
    check(c.lineage(4)[1].get("lineage") == lin, "second generation lineage after reopen")

    # entry selection has empty carry and still names the parent
    c.script([reply("left", TEXT_L2), reply("right", TEXT_R2)])
    base3 = len(c.launches())
    r = c.rerun(5, 1, "start")
    check(r.returncode == 0, f"entry rerun: {r.returncode} {r.stderr!r}")
    rep = json.loads(r.stdout) if r.stdout.startswith("{") else {"rerun": {"lineage": {}, "outcome": {}, "selection": {}}}
    lin = lineage_of(rep)
    check(lin.get("parent") == "1" and lin.get("deliveries") == [] and lin.get("base_used") == "0", "entry child has empty carry and names the parent")
    check(rep["rerun"]["selection"].get("form") == "empty" and rep["rerun"]["selection"].get("kind") == "ready", "entry selection is ready and empty")
    counts = lin.get("counts") or {}
    check((counts.get("executed"), counts.get("imports")) == ("4", "0"), f"entry counts: {counts}")
    check(sorted(c.prompts(base3)) == ["left", "right"], "entry rerun launches each worker once")
    check(snapshot(*source) == before, "entry rerun leaves the source untouched")

    # broken stdout after commit does not undo the child
    base4 = len(c.launches())
    rfd, wfd = os.pipe()
    os.close(rfd)
    p = subprocess.Popen([BIN, *c.rerun_args(9, 1, "end")], stdout=wfd, stderr=subprocess.PIPE, text=True,
                         env=ENV, stdin=subprocess.DEVNULL)
    os.close(wfd)
    _, serr = p.communicate(timeout=FAST)
    check(p.returncode == 1 and "write_failed" in serr, f"broken stdout reported once: {p.returncode} {serr!r}")
    check(len(c.launches()) == base4, "broken stdout case makes no provider call")
    rl, lv = c.lineage(9)
    _, sv = c.status(9)
    check(rl.returncode == 0 and lv.get("head", {}).get("cause") == "succeeded" and sv.get("terminal", {}).get("cause") == "succeeded",
          f"the committed child survives a failed report write: {rl.returncode} {rl.stderr!r}")
    return c


def case_worker_tamper():
    """Source integrity refusals leave both child names absent and launch nothing."""
    base_case = Case([gate("left", "L", TEXT_L), gate("right", "R", TEXT_R)])
    code, out, serr = run_gated_parent(base_case, 1, "join_fanout.json", [gate("left", "L", TEXT_L), gate("right", "R", TEXT_R)], None)
    check(code == 0, f"tamper parent succeeds: {code} {serr!r}")
    base_case.script([reply("left", "a"), reply("right", "b")])
    blobs = sorted(host(base_case.store, 1).glob("r-*"))
    check(len(blobs) >= 2, f"parent staged result blobs: {blobs}")

    def mutate(name, fn):
        d = WORK / f"tamper-{name}"
        shutil.copytree(base_case.store, d / "store")
        d.chmod(0o700)
        (d / "store").chmod(0o700)
        for p in [*(d / "store").rglob("*")]:
            if p.is_dir():
                p.chmod(0o700)
        store = d / "store"
        fn(store)
        launches = len(base_case.launches())
        before = whole_store(store)
        args = ["workflow", "rerun", "--store", str(store), "--run-id", "2", "--from-run", "1", "--from-step", "end",
                *base_case.grant()]
        r = run(args)
        check(r.returncode == 1 and r.stdout == "", f"tamper {name} refused: {r.returncode} {r.stdout[:60]!r} {r.stderr!r}")
        check(names_absent(store, 2), f"tamper {name} leaves both child names absent")
        check(len(base_case.launches()) == launches, f"tamper {name} launches nothing")
        check(whole_store(store) == before, f"tamper {name} leaves the store as found")
        check(str(d) not in r.stderr and str(store) not in r.stderr, f"tamper {name} refusal leaks no path")

    def flip(path):
        data = bytearray(path.read_bytes())
        data[len(data) // 2] ^= 0x01
        path.write_bytes(bytes(data))

    def swap(store):
        a, b = sorted(host(store, 1).glob("r-*"))[:2]
        da, db = a.read_bytes(), b.read_bytes()
        a.write_bytes(db)
        b.write_bytes(da)

    mutate("blob_removed", lambda s: sorted(host(s, 1).glob("r-*"))[0].unlink())
    mutate("blob_swapped", swap)
    mutate("blob_flipped", lambda s: flip(sorted(host(s, 1).glob("r-*"))[0]))
    mutate("source_flipped", lambda s: flip(host(s, 1) / "source"))
    mutate("binding_flipped", lambda s: flip(host(s, 1) / "binding"))
    mutate("receipt_flipped", lambda s: flip(host(s, 1) / "receipt"))
    mutate("receipt_removed", lambda s: (host(s, 1) / "receipt").unlink())
    mutate("journal_truncated", lambda s: (journal_dir(s, 1) / "journal").write_bytes(
        (journal_dir(s, 1) / "journal").read_bytes()[:-8]))
    mutate("journal_extended", lambda s: (journal_dir(s, 1) / "journal").open("ab").write(b"\0" * 8))
    mutate("orphan_only", lambda s: [p.unlink() for p in (host(s, 1) / "receipt", host(s, 1) / "binding")])

    def alias(store):
        (host(store, 1) / "binding").unlink()
        os.link(str(host(store, 1) / "source"), str(host(store, 1) / "binding"))

    mutate("binding_aliased", alias)

    # wrong or missing grant is refused before creation
    c = base_case
    before = whole_store(c.store)
    n = len(c.launches())
    for label, extra in (("missing", []),
                         ("model", [*c.grant(), "--model", "other-model"]),
                         ("claude", ["--authorize-launch", "--claude", str(c.dir / "other"), "--workdir", str(c.wd), "--home", str(c.home)])):
        r = run(["workflow", "rerun", "--store", str(c.store), "--run-id", "7", "--from-run", "1", "--from-step", "end", *extra])
        check(r.returncode == 1 and r.stdout == "" and names_absent(c.store, 7), f"{label} grant refused before creation: {r.returncode} {r.stderr!r}")
    check(whole_store(c.store) == before and len(c.launches()) == n, "refused grants leave the store and provider untouched")


def case_usage_and_selection():
    c = Case([reply("ask", "green")])
    r = c.run(1, "chain.json")
    check(r.returncode == 0, f"chain parent: {r.returncode} {r.stderr!r}")
    store_before = whole_store(c.store)
    n = len(c.launches())
    bad = [
        ["--store", str(c.store), "--run-id", "2", "--from-run", "2", "--from-step", "a"],
        ["--store", str(c.store), "--run-id", "02", "--from-run", "1", "--from-step", "a"],
        ["--store", str(c.store), "--run-id", "0", "--from-run", "1", "--from-step", "a"],
        ["--store", str(c.store), "--run-id", "2", "--from-run", "1"],
        ["--store", "relative", "--run-id", "2", "--from-run", "1", "--from-step", "a"],
        ["--store", str(c.store), "--run-id", "2", "--from-run", "1", "--from-step", "a", "--max-steps", "3"],
        ["--store", str(c.store), "--run-id", "2", "--from-run", "1", "--from-step", "a", "--deadline-ms", "5"],
        ["--store", str(c.store), "--run-id", "2", "--from-run", "1", "--from-step", "a", str(c.wf("chain.json"))],
        ["--store", str(c.store), "--run-id", "2", "--from-run", "1", "--from-step", ""],
    ]
    for args in bad:
        r = run(["workflow", "rerun", *args])
        check((r.returncode, r.stdout, r.stderr) == (2, "", err("rerun", "usage")), f"usage {args[2:]}: {r.returncode} {r.stderr!r}")
    check(whole_store(c.store) == store_before and names_absent(c.store, 2), "usage errors touch no store")
    r = run(["workflow", "rerun", "--help"])
    check(r.returncode == 0 and r.stdout.startswith("usage: noko workflow rerun --store ROOT --run-id NEW --from-run SOURCE --from-step STEP [GRANT]\n"), "rerun --help")
    for args in (["lineage", "0", "--store", str(c.store)], ["lineage", "1", "--store", "relative"], ["lineage", "1"],
                 ["lineage", "1", "--store", str(c.store), "--output", "text"]):
        r = run(["session", *args])
        check((r.returncode, r.stdout, r.stderr) == (2, "", "noko session: error: usage\n"), f"lineage usage {args}: {r.returncode} {r.stderr!r}")
    r = run(["session", "lineage", "--help"])
    check(r.returncode == 0 and r.stdout.startswith("usage: noko session lineage ID"), "lineage --help")
    r = run(["session", "lineage", "1", "--store", str(c.store)])
    check((r.returncode, r.stdout, r.stderr) == (1, "", "noko session: error: confirmed lineage unavailable\n"), "plain run has no lineage")
    r = run(["session", "lineage", "99", "--store", str(c.store)])
    check((r.returncode, r.stdout) == (1, ""), "missing run has no lineage")

    # unknown, unreached and missing parent refuse with fixed codes
    for step, code in (("nosuch", "rerun_unknown_step"), ("stop", "rerun_unreached")):
        r = c.rerun(3, 1, step)
        check((r.returncode, r.stdout, r.stderr) == (1, "", err("rerun", code)), f"select {step}: {r.returncode} {r.stderr!r}")
        check(names_absent(c.store, 3), f"select {step} leaves both child names absent")
    r = c.rerun(3, 55, "a")
    check(r.returncode == 1 and r.stdout == "" and names_absent(c.store, 3), f"missing parent refused: {r.stderr!r}")
    check(len(c.launches()) == n and whole_store(c.store) == store_before, "refusals launch nothing and change nothing")

    # A linear conditional changes route after regeneration. A carried input
    # must come from agent bytes, because a literal or a pass of a literal has
    # no accepted result blob to follow. The selected step therefore follows an
    # agent step, and the old route ends in an agent step as well.
    c = Case([reply("ask", "mid"), reply("mid", "red"), reply("red", "alt1")])
    r = c.run(11, "route.json")
    check(r.returncode == 0, f"red parent: {r.returncode} {r.stderr!r}")
    check(c.prompts() == ["ask", "mid", "red"], f"red parent takes the old route: {c.prompts()}")
    n = len(c.launches())
    c.script([reply("mid", "green")])
    r = c.rerun(12, 11, "a")
    rep = json.loads(r.stdout) if r.stdout.startswith("{") else {"rerun": {"lineage": {}, "outcome": {}}}
    lin = lineage_of(rep)
    check(r.returncode == 0 and rep["rerun"]["outcome"].get("cause") == "succeeded", f"route change rerun: {r.returncode} {r.stderr!r}")
    check(c.prompts(n) == ["mid"], f"route change regenerates the one agent call from the carried input: {c.prompts(n)}")
    counts = lin.get("counts") or {}
    check(counts.get("executed") == "2" and counts.get("imports") == "1" and len(lin.get("deliveries", [])) == 1,
          f"new route skips the other step: {counts}")
    # carry the actual predecessor of a join on the old route
    r = c.rerun(13, 11, "end")
    rep = json.loads(r.stdout) if r.stdout.startswith("{") else {"rerun": {"outcome": {}}}
    check(r.returncode == 0 and len(c.launches()) == n + 1, f"old route join carries its predecessor: {r.returncode} {r.stderr!r}")
    check((rep["rerun"]["outcome"].get("sink") or {}).get("hash") == sha(b"alt1"),
          "old route join returns the exact old predecessor bytes")
    # a literal predecessor has no accepted result and is refused by a fixed code
    c2 = Case([reply("ask", "green")])
    c2.run(1, "chain.json")
    n2 = len(c2.launches())
    r = c2.rerun(2, 1, "a")
    check((r.returncode, r.stdout, r.stderr) == (1, "", err("rerun", "rerun_unsupported_carry")), f"literal carry refused: {r.returncode} {r.stderr!r}")
    check(names_absent(c2.store, 2) and len(c2.launches()) == n2, "literal carry refusal creates nothing")

    # A settled failure. An agent that dies without a frame freezes as ambiguous
    # work and is never a source, so the failed producer is a fail node worker.
    u = Case([{"prompt": "ask", "action": "exit", "code": 7}])
    r = u.run(1, "chain.json")
    v = json.loads(r.stdout) if r.stdout.startswith("{") else {}
    check(r.returncode != 0 and v.get("terminal", {}).get("cause") == "ambiguous", f"dead agent freezes ambiguous: {r.returncode} {r.stdout[:100]!r}")
    n = len(u.launches())
    r = u.rerun(2, 1, "end")
    check(r.returncode == 1 and r.stdout == "" and r.stderr in (err("rerun", "rerun_uncertain_work"), err("rerun", "rerun_unsettled")),
          f"uncertain failure is refused and never carried: {r.returncode} {r.stderr!r}")
    check(names_absent(u.store, 2) and len(u.launches()) == n, "uncertain source creates nothing")

    f = Case()
    r = f.run(1, "fail_wave.json", grant=False)
    v = json.loads(r.stdout) if r.stdout.startswith("{") else {}
    check(r.returncode == 1 and v.get("terminal", {}).get("cause") == "failed",
          f"settled failing parent: {r.returncode} {r.stdout[:100]!r} {r.stderr!r}")
    n = len(f.launches())
    source = (host(f.store, 1), journal_dir(f.store, 1))
    before = snapshot(*source)
    r = f.rerun(2, 1, "end", grant=False)
    check((r.returncode, r.stdout, r.stderr) == (1, "", err("rerun", "rerun_blocked step=1 wave=1 item=0 reason=latest_failed")),
          f"failed prerequisite names its producer instance: {r.returncode} {r.stderr!r}")
    check(names_absent(f.store, 2) and len(f.launches()) == n, "blocked selection creates nothing")
    r = f.rerun(3, 1, "each", grant=False)
    rep = json.loads(r.stdout) if r.stdout.startswith("{") else {"rerun": {"outcome": {}, "selection": {}}}
    check(r.returncode == 1 and rep["rerun"]["selection"].get("kind") == "wave" and rep["rerun"]["outcome"].get("cause") == "failed",
          f"selecting the failed producer regenerates the wave and fails again: {r.returncode} {r.stderr!r}")
    check(len(f.launches()) == n and f.lineage(3)[0].returncode == 0, "failed producer regeneration has a lineage and no provider call")
    check(snapshot(*source) == before, "failed producer regeneration leaves the source untouched")


def case_equal_and_renamed():
    c = Case([reply("same", 'S"=\\')])
    r = c.run(1, "renamed_equal.json")
    check(r.returncode == 0, f"renamed parent: {r.returncode} {r.stderr!r}")
    n = len(c.launches())
    check(c.prompts() == ["same", "same"], "equal items launch twice")
    r = c.rerun(2, 1, "j0")
    rep = json.loads(r.stdout) if r.stdout.startswith("{") else {"rerun": {"lineage": {}, "outcome": {}}}
    lin = lineage_of(rep)
    check(r.returncode == 0 and len(lin.get("deliveries", [])) == 2, f"equal bytes keep two deliveries: {r.returncode} {r.stderr!r}")
    d = lin.get("deliveries", [])
    check(len({tuple(x["origin"]) for x in d}) == 2 and len({x["slot"] for x in d}) == 2, "equal bytes do not merge deliveries")
    check(len(c.launches()) == n, "equal item join makes zero calls")
    check((rep["rerun"]["outcome"].get("sink") or {}).get("hash") == sha(compact(['S"=\\', 'S"=\\'])), "renamed join returns escaped equal texts")
    r = c.rerun(3, 1, "w0")
    check(r.returncode == 0 and c.prompts(n) == ["same", "same"], "renamed worker selection regenerates both calls")


def case_concurrency_cancel_kill():
    c = Case([gate("left", "L", TEXT_L), gate("right", "R", TEXT_R)])
    code, out, serr = run_gated_parent(c, 1, "join_fanout.json", [gate("left", "L", TEXT_L), gate("right", "R", TEXT_R)], None)
    check(code == 0, f"parent for races: {code} {serr!r}")
    (c.home / "launch-L").unlink()
    (c.home / "launch-R").unlink()
    (c.home / "release-L").unlink()
    (c.home / "release-R").unlink()
    base = len(c.launches())
    source = (host(c.store, 1), journal_dir(c.store, 1))
    before = snapshot(*source)

    # two creators for one NEW, one winner and one publication
    c.script([gate("left", "L", TEXT_L2), gate("right", "R", TEXT_R2)])
    pa = spawn(c.rerun_args(30, 1, "each"))
    pb = spawn(c.rerun_args(30, 1, "each"))
    check(wait_for(c.home / "launch-L") and wait_for(c.home / "launch-R"), "winner reaches both gated workers")
    end = time.time() + 25
    while time.time() < end and sum(p.poll() is not None for p in (pa, pb)) < 1:
        time.sleep(0.01)
    done = [p for p in (pa, pb) if p.poll() is not None]
    check(len(done) == 1, "exactly one creator is still running")
    if len(done) == 1:
        loser = done[0]
        lout, lerr = loser.communicate(timeout=FAST)
        check(loser.returncode == 1 and lout == "", f"loser is refused without output: {loser.returncode} {lerr!r}")
        winner = pb if loser is pa else pa
    else:
        winner = pa
    (c.home / "release-R").touch()
    (c.home / "release-L").touch()
    wcode, wout, werr = finish(winner)
    check(wcode == 0, f"winner completes: {wcode} {werr!r}")
    check(sorted(c.prompts(base)) == ["left", "right"], "racing creators launched each worker once")
    check(c.lineage(30)[0].returncode == 0, "one child publication is readable")
    check(snapshot(*source) == before, "race leaves the source untouched")

    # cancellation of a child owner
    for k in ("L", "R"):
        for pre in ("launch-", "release-"):
            (c.home / (pre + k)).unlink(missing_ok=True)
    base = len(c.launches())
    p = spawn(c.rerun_args(31, 1, "each"))
    check(wait_for(c.home / "launch-L") and wait_for(c.home / "launch-R"), "cancel child reaches the gated workers")
    rc = run(["workflow", "cancel", "--store", str(c.store), "--run-id", "31"])
    pending = (rc.returncode, rc.stdout) == (1, '{"cancel":"requested"}\n')
    confirmed = rc.returncode == 0 and rc.stdout.startswith("{")
    check(pending or confirmed, f"child cancel is pending or confirmed: {rc.returncode} {rc.stdout[:80]!r} {rc.stderr!r}")
    (c.home / "release-L").touch()
    (c.home / "release-R").touch()
    code, out, serr = finish(p)
    rep = json.loads(out) if out.startswith("{") else {"rerun": {"outcome": {}}}
    check(code == 130 and rep["rerun"]["outcome"].get("cause") == "cancelled", f"child owner exits cancelled: {code} {serr!r}")
    check(len(c.prompts(base)) <= 2, "cancelled child never launches a worker twice")
    check(c.lineage(31)[0].returncode == 0 and c.status(31)[1].get("terminal", {}).get("cause") == "cancelled", "cancelled child reopens with its lineage")
    check(snapshot(*source) == before, "cancellation leaves the source untouched")

    # an owner killed after launch is recovered as ambiguous and never relaunched
    for k in ("L", "R"):
        for pre in ("launch-", "release-"):
            (c.home / (pre + k)).unlink(missing_ok=True)
    base = len(c.launches())
    p = spawn(c.rerun_args(32, 1, "each"))
    check(wait_for(c.home / "launch-L") and wait_for(c.home / "launch-R"), "kill child reaches the gated workers")
    pids = [launch_pid(c.home, "L"), launch_pid(c.home, "R")]
    p.send_signal(signal.SIGKILL)
    p.wait(timeout=10)
    (c.home / "release-L").touch()
    (c.home / "release-R").touch()
    check(all(pid and pid_gone(pid) for pid in pids), "orphaned workers exit after release")
    _, v0 = c.status(32)
    wrong = ["--authorize-launch", "--claude", str(c.claude), "--workdir", str(c.wd), "--home", str(c.home), "--model", "other-model"]
    r = run(["workflow", "resume", "--store", str(c.store), "--run-id", "32", *wrong])
    check((r.returncode, r.stderr) == (1, err("resume", "denied")), f"wrong child grant refused before resume: {r.returncode} {r.stderr!r}")
    check(c.status(32)[1].get("revision") == v0.get("revision") and len(c.prompts(base)) == 2, "wrong grant changed nothing")
    r = run(["workflow", "resume", "--store", str(c.store), "--run-id", "32"])
    v = json.loads(r.stdout) if r.stdout.startswith("{") else {}
    check(v.get("terminal", {}).get("cause") == "ambiguous", f"interrupted owner freezes ambiguous: {r.returncode} {r.stderr!r}")
    check(len(c.prompts(base)) == 2, "recovery relaunches nothing")
    r = c.rerun(32, 1, "each")
    check(r.returncode == 1 and r.stdout == "" and len(c.prompts(base)) == 2, "interrupted NEW cannot be recreated")
    n = len(c.launches())
    r = c.rerun(33, 32, "end")
    check(r.returncode == 1 and r.stdout == "" and names_absent(c.store, 33) and len(c.launches()) == n,
          f"ambiguous child is not a rerun source: {r.returncode} {r.stderr!r}")
    check(r.stderr in (err("rerun", "rerun_uncertain_work"), err("rerun", "rerun_unsettled")), f"uncertain source code: {r.stderr!r}")
    check(snapshot(*source) == before, "kill recovery leaves the original tickets unchanged")


def case_driver():
    """Parent interruption through the existing crash driver, then the rerun hook probe."""
    c = Case([gate("ask", "K", "green")])
    r = run_bin(DRIVER, c.run_args(1, "chain.json"), {"RH_CRASH_POINT": "after_dispatch"})
    check(r.returncode == 42, f"driver stops the parent after dispatch: {r.returncode} {r.stderr!r}")
    n = len(c.launches())
    before = whole_store(c.store)
    r = c.rerun(2, 1, "end")
    check(r.returncode == 1 and r.stdout == "" and names_absent(c.store, 2) and len(c.launches()) == n,
          f"live interrupted parent refused: {r.returncode} {r.stderr!r}")
    check(whole_store(c.store) == before, "live parent refusal leaves the store as found")
    (c.home / "release-K").touch()
    r = run(["workflow", "resume", "--store", str(c.store), "--run-id", "1"])
    v = json.loads(r.stdout) if r.stdout.startswith("{") else {}
    check(v.get("terminal", {}).get("cause") == "ambiguous", f"interrupted parent settles ambiguous: {r.stderr!r}")
    r = c.rerun(3, 1, "end")
    check(r.returncode == 1 and r.stderr in (err("rerun", "rerun_uncertain_work"), err("rerun", "rerun_unsettled"))
          and names_absent(c.store, 3), f"ambiguous parent refused by fixed code: {r.stderr!r}")

    probe = run_bin(DRIVER, ["workflow", "rerun", "--help"])
    hooked = check(probe.returncode == 0 and probe.stdout.startswith("usage: noko workflow rerun"), "driver routes workflow rerun")
    if not hooked:
        return  # the failed check already fails the run, nothing is skipped silently
    for point in ("before_initial_receipt", "after_create", "after_reserve", "after_dispatch", "after_result_sync", "after_receipt_commit"):
        d = settled_join_parent()
        base = len(d.launches())
        source = (host(d.store, 1), journal_dir(d.store, 1))
        before = snapshot(*source)
        d.script([reply("left", TEXT_L2), reply("right", TEXT_R2)])
        r = run_bin(DRIVER, d.rerun_args(2, 1, "each"), {"RH_CRASH_POINT": point})
        check(r.returncode == 42, f"driver stops rerun at {point}: {r.returncode} {r.stderr!r}")
        r = run(["workflow", "resume", "--store", str(d.store), "--run-id", "2", *d.grant()])
        new = d.prompts(base)
        check(len(new) <= 2 and len(set(new)) == len(new), f"{point} never launches one worker twice: {new}")
        check(snapshot(*source) == before, f"{point} leaves the source untouched")
        r = d.rerun(2, 1, "each")
        check(r.returncode == 1 and len(d.prompts(base)) == len(new), f"{point} NEW cannot be recreated or relaunched")


def settled_join_parent():
    """A settled two item parent with a script that regenerates nothing yet."""
    d = Case([reply("left", TEXT_L), reply("right", TEXT_R)])
    r = d.run(1, "join_fanout.json")
    check(r.returncode == 0, f"fault parent: {r.stderr!r}")
    return d


def case_faults():
    """Driver only publication faults of a derived child. Each one keeps the
    permanent reservation, launches nothing it should not and fences the source."""
    # a loss after the reservation and after staging, before the initial image
    for point, staged in (("rerun_after_reserve", False), ("rerun_after_stage", True)):
        d = settled_join_parent()
        base = len(d.launches())
        source = (host(d.store, 1), journal_dir(d.store, 1))
        before = snapshot(*source)
        d.script([reply("left", TEXT_L2), reply("right", TEXT_R2)])
        r = run_bin(DRIVER, d.rerun_args(2, 1, "each"), {"RH_CRASH_POINT": point})
        check(r.returncode == 42 and r.stdout == "", f"{point} stops the driver: {r.returncode} {r.stderr!r}")
        check(host(d.store, 2).is_dir() and not journal_dir(d.store, 2).exists(), f"{point} keeps the reservation without a journal")
        check((host(d.store, 2) / "binding").exists() == staged and (host(d.store, 2) / "lineage").exists() == staged,
              f"{point} staged exactly what it had reached")
        check(len(d.launches()) == base, f"{point} launches nothing")
        r = d.rerun(2, 1, "each")
        check(r.returncode == 1 and r.stdout == "" and len(d.launches()) == base, f"{point} NEW is permanently reserved: {r.stderr!r}")
        r = run(["workflow", "resume", "--store", str(d.store), "--run-id", "2", *d.grant()])
        check(r.returncode != 0 and len(d.launches()) == base and not journal_dir(d.store, 2).exists(),
              f"{point} orphan is never promoted by resume: {r.returncode} {r.stderr!r}")
        check(d.leaks(r.stderr) == [], f"{point} refusal prints no path or grant")
        r = d.rerun(3, 1, "each")
        check(r.returncode == 0 and sorted(d.prompts(base)) == ["left", "right"], f"{point} another NEW still derives: {r.returncode} {r.stderr!r}")
        check(snapshot(*source) == before, f"{point} leaves the source untouched")

    # a failed sync while staging
    d = settled_join_parent()
    base = len(d.launches())
    source = (host(d.store, 1), journal_dir(d.store, 1))
    before = snapshot(*source)
    r = run_bin(DRIVER, d.rerun_args(2, 1, "each"), {"RH_FAULT_POINT": "rerun_failed_sync"})
    check(r.returncode == 1 and r.stdout == "" and r.stderr.startswith("noko: workflow rerun: "), f"failed sync is a fixed refusal: {r.returncode} {r.stderr!r}")
    check(d.leaks(r.stderr) == [], "failed sync prints no path or grant")
    check(host(d.store, 2).is_dir() and not journal_dir(d.store, 2).exists() and not (host(d.store, 2) / "binding").exists(),
          "failed sync keeps the reservation and never writes the binding")
    check(len(d.launches()) == base, "failed sync launches nothing")
    r = d.rerun(2, 1, "each")
    check(r.returncode == 1 and r.stdout == "" and len(d.launches()) == base, "failed sync NEW is not reused")
    check(snapshot(*source) == before, "failed sync leaves the source untouched")

    # a lost acknowledgement of a real initial publication
    d = settled_join_parent()
    base = len(d.launches())
    source = (host(d.store, 1), journal_dir(d.store, 1))
    before = snapshot(*source)
    d.script([reply("left", TEXT_L2), reply("right", TEXT_R2)])
    r = run_bin(DRIVER, d.rerun_args(2, 1, "each"), {"RH_FAULT_POINT": "rerun_ack_lost"})
    check(r.returncode == 1 and r.stdout == "" and "unknown_commit" in r.stderr, f"lost ack is an unknown commit: {r.returncode} {r.stderr!r}")
    check(d.leaks(r.stderr) == [], "lost ack prints no path or grant")
    check(journal_dir(d.store, 2).is_dir() and len(d.launches()) == base, "lost ack resolves from the store and launches nothing")
    r = d.rerun(2, 1, "each")
    check(r.returncode == 1 and r.stdout == "" and len(d.launches()) == base, "lost ack NEW is not recreated")
    r = run(["workflow", "resume", "--store", str(d.store), "--run-id", "2", *d.grant()])
    new = d.prompts(base)
    check(len(new) <= 2 and len(set(new)) == len(new), f"lost ack never launches one worker twice: {new}")
    check(snapshot(*source) == before, "lost ack leaves the source untouched")

    # a parent binding change raced between selection and publication
    d = settled_join_parent()
    base = len(d.launches())
    source = (host(d.store, 1), journal_dir(d.store, 1))
    before = snapshot(*source)
    r = run_bin(DRIVER, d.rerun_args(2, 1, "each"), {"RH_FAULT_POINT": "rerun_binding_race"})
    check(r.returncode == 1 and r.stdout == "" and r.stderr.startswith("noko: workflow rerun: "), f"binding race is refused: {r.returncode} {r.stderr!r}")
    check(d.leaks(r.stderr) == [], "binding race prints no path or grant")
    check(names_absent(d.store, 2) and len(d.launches()) == base, "binding race leaves both child names absent and launches nothing")
    after = snapshot(*source)
    changed = {k for k in before if before[k] != after.get(k) and not os.path.isdir(k)}
    check(changed == {str(host(d.store, 1) / "binding")}, f"the race changed exactly the parent binding: {sorted(changed)}")


def case_verified_prefix_cuts():
    spec = importlib.util.spec_from_file_location("typed_operations", ROOT / "tests/graphql_operations/check.py")
    ops = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(ops)
    h = ops.h
    for cut, selected in (("rerun_after_reserve", False), ("rerun_after_stage", False),
                          ("prefix_before_select", False), ("before_initial_receipt", True),
                          ("after_create", True), ("rerun_ack_lost", True)):
        case = h.Case(h.RUN)
        _, text, _ = ops.serve(BIN, ops.execute_args(case, "1", case.file(h.PURE)),
                               ops.body(ops.MUTATION, {"input": {"workflowName": "demo", "maxSteps": 5}}))
        _, state = h.status(BIN, case.store, "1")
        if not check(state and state.get("terminal", {}).get("cause") == "succeeded", f"{cut}: source settled: {text}"):
            continue
        before = snapshot(host(case.store, 1), journal_dir(case.store, 1))
        argv = ops.rerun_args(case, "2", "1", str(state["revision"]))
        doc = ops.body(ops.RERUN, {"input": {"workflowId": "demo-1", "sessionId": "1", "stepId": "end"},
                                 "options": {"preserveHistory": True}})
        fault = "RH_FAULT_POINT" if cut == "rerun_ack_lost" else "RH_CRASH_POINT"
        with h.one_shot.Host([DRIVER, *map(str, argv)], {**h.ENV, fault: cut}, h.RUN, token=h.tok()) as server:
            if not check(server.port is not None, f"{cut}: typed driver announces"):
                continue
            trip = server.round_trip(doc)
            exit_code, error = trip.code, trip.err
        if cut == "rerun_ack_lost":
            data = json.loads(trip.body) if trip.body else {}
            check(ops.error_code(data) == "RESOLVER", "selected cut with lost ack returns redacted RESOLVER")
        else:
            check(exit_code == 42, f"{cut}: cut terminates the driver, got {exit_code} {error[:120]}")
        selected_path = journal_dir(case.store, 2) / "journal"
        check(selected_path.exists() == selected, f"{cut}: expected journal selection is observed")
        if selected_path.exists():
            check(not ops.journal_records(case.store, "2"), f"{cut}: selection creates evidence and no starts")
        resume = ["workflow", "resume", "--store", case.store, "--run-id", "2"]
        code, _, _ = h.cli(BIN, resume)
        if selected:
            check(code == 0, f"{cut}: owner reconciles selected child")
            if selected_path.exists():
                settled = selected_path.read_bytes()
                check([r[96] for r in ops.journal_records(case.store, "2")] == [0, 1, 3],
                      f"{cut}: recovery committed one suffix closure")
                again, _, _ = h.cli(BIN, resume)
                check(again == 0 and settled == selected_path.read_bytes(), f"{cut}: repeated recovery is inert")
        else:
            check(code != 0 and not selected_path.exists(), f"{cut}: precommit reservation never resumes")
        _, _, data = ops.serve(BIN, argv, doc)
        check(ops.error_code(data) == "RESOLVER", f"{cut}: duplicate ID cannot publish another child")
        check(snapshot(host(case.store, 1), journal_dir(case.store, 1)) == before, f"{cut}: source remains byte-identical")
    check(not h.FAILURES, f"typed fixture harness assertions passed: {h.FAILURES}")


def case_prefix_unrelated_review():
    """Keep a real accepted review in the store while fencing a missing grandparent."""
    spec = importlib.util.spec_from_file_location("typed_prefix_review_operations", ROOT / "tests/graphql_operations/check.py")
    ops = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(ops)
    h = ops.h
    case = h.Case(h.RUN)
    sys.path.insert(0, str(ROOT / "odin/planhost/tests"))
    from review_persist_prod import FINDING, Mode, Prod
    mode = Mode("prefix-review", BIN, WORK)
    review = Prod(WORK, "unrelated-review", {"reviews": [FINDING]})
    review.store = case.store
    exit_code, raw, error = mode.go(review, 41, steps=6)
    if not check(exit_code == 0 and json.loads(raw).get("accepted"), f"offline unrelated review accepted: {error[:120]!r}"):
        return
    review_snapshot = snapshot(host(case.store, 41), journal_dir(case.store, 41))
    review_effects = review.effect_lines()
    _, _, _ = ops.serve(BIN, ops.execute_args(case, "1", case.file(h.PURE)),
                       ops.body(ops.MUTATION, {"input": {"workflowName": "demo", "maxSteps": 5}}))
    _, parent = h.status(BIN, case.store, "1")
    if not check(parent and parent.get("terminal", {}).get("cause") == "succeeded", "typed root has one verified cut"):
        return

    def document(parent_id):
        return ops.body(ops.RERUN, {"input": {"workflowId": "demo-1", "sessionId": parent_id, "stepId": "end"},
                                    "options": {"preserveHistory": True}})

    _, _, first = ops.serve(BIN, ops.rerun_args(case, "2", "1", str(parent["revision"])), document("1"))
    if not check((first.get("data") or {}).get("rerunSession", {}).get("status") == "completed",
                 "unrelated acceptance grants nothing and does not block the real cut"):
        return
    _, second = h.status(BIN, case.store, "2")
    args = ops.rerun_args(case, "3", "2", str(second["revision"]))
    receipt = host(case.store, 1) / "receipt"
    held = receipt.with_name("withheld-publisher")
    with h.Host(BIN, args, h.tok()) as server:
        if not check(server.port is not None, "two-hop preserving request announces with an intact root"):
            return
        receipt.rename(held)
        try:
            before = h.tree(case.store)
            _, _, refused = h.parse(server.post(document("2")))
            server.finish()
            after = h.tree(case.store)
            check(ops.error_code(refused) == "RESOLVER" and names_absent(case.store, 3),
                  "missing grandparent publisher refuses before creating either child name")
            check(all(after.get(path) == value for path, value in before.items() if path != "owner.lock"),
                  "pre-reservation refusal preserves every unaffected file")
        finally:
            held.rename(receipt)
    _, _, repaired = ops.serve(BIN, args, document("2"))
    check((repaired.get("data") or {}).get("rerunSession", {}).get("status") == "completed",
          "restoring the actual publisher admits the same child ID")
    check(snapshot(host(case.store, 41), journal_dir(case.store, 41)) == review_snapshot and
          review.effect_lines() == review_effects and not h.FAILURES,
          "accepted review and its physical worker counts are unchanged")


PREFIX_PUBLISHER = "odin/runhost/rerun_publish_darwin.odin"
PREFIX_ANCESTOR_GUARD = "ancestors := prefix_unchanged(w.prefix, w.prefix_req, w.recheck[:])"


def prefix_tree(name):
    tree = WORK / name
    shutil.copytree(ROOT / "odin", tree / "odin", symlinks=True,
                    ignore=shutil.ignore_patterns(".raven", "*.bin", "proofs"))
    for shared in ("vendor", "examples", "tests"):
        (tree / shared).symlink_to(ROOT / shared)
    return tree


def case_prefix_ancestor_fence():
    faults = fault_controls.wanted("verify:rerun-evidence", [
        ("ancestor publication fence", PREFIX_PUBLISHER, PREFIX_ANCESTOR_GUARD),
    ])
    tree = prefix_tree("prefix-ancestor-fence") if faults else WORK / "prefix-ancestor-fence"
    tree.mkdir(exist_ok=True)
    if faults:
        target = tree / "odin/runhost/rerun_publish_darwin.odin"
        text = target.read_text()
        anchor = PREFIX_ANCESTOR_GUARD
        if not check(text.count(anchor) == 1, "omitted ancestor fence has one production anchor"):
            return
        target.write_text(text.replace(anchor,
            "ancestors := s.host_fd >= 0 || prefix_unchanged(w.prefix, w.prefix_req, w.recheck[:])"))
    fixture = tree / "fixture"
    fixture.mkdir()
    (fixture / ".raven").mkdir()
    isolated_home = fixture / "home"
    isolated_home.mkdir()
    witness = "forged_ancestor_zero_dispatch"
    variants = [("restored", ROOT / "odin/runhost", 0)]
    if faults:
        variants.insert(0, ("faulty", tree / "odin/runhost", 1))
    for label, package, expected in variants:
        command = ["odin", "test", str(package), *check_modes.plain(), "-debug",
                   "-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true", "-define:ODIN_TEST_THREADS=1",
                   f"-define:ODIN_TEST_NAMES=runhost.{witness}", f"-out:{tree / label}"]
        result = subprocess.run(command, cwd=fixture, capture_output=True, text=True, timeout=120,
                                env={**os.environ, "HOME": str(isolated_home)})
        output = result.stdout + result.stderr
        log = tree / f"{label}.log"
        log.write_text(output + f"\n[exit {result.returncode}]\n")
        print(f"ancestor fence {label}: exit {result.returncode} log {log}", flush=True)
        check(result.returncode == expected and "Finished 1 test" in output,
              f"ancestor fence {label} reaches the unchanged native oracle")
        if expected:
            check("ancestor substitution immediately before selection refused" in output,
                  "the missing fence diverges at the final selection assertion")



def case_prefix_observer():
    tree = prefix_tree("prefix-start-observer")
    dispatch = tree / "odin/cmd/noko/rerun_session_darwin.odin"
    production = dispatch.read_text()
    import_anchor = 'import tr "../../typedrun"'
    entry_anchor = 'session_rerun_dispatch :: proc(host: ^Session_Rerun, principal: rawptr, body: []byte, limits: gql.Limits, allocator: mem.Allocator) -> (gql.Response, gql.Exec_Error) {'
    if not check(production.count(import_anchor) == 1 and production.count(entry_anchor) == 1,
                 "observer has one typed dispatch envelope"):
        return
    fault_controls.adapt(dispatch, import_anchor, import_anchor + '\nimport st "../../runstore"')
    fault_controls.adapt(dispatch, entry_anchor, entry_anchor + "\n\tst.probe_begin()\n\tdefer st.probe_end()")
    coordinator = tree / "odin/runhost/coordinator.odin"
    production = coordinator.read_text()
    anchor = "\tif !fr.kind_traits(kind).recorded {"
    if not check(production.count(anchor) == 1, "one observation site follows successful right consumption"):
        return
    fault_controls.adapt(coordinator, anchor, """
	when RUNHOST_DRIVER {
		step_index := id_hex(u64(key.ticket.step))
		label: [17]u8
		copy(label[:16], step_index[:])
		st.probe_note("prefix-start", s.host_fd, cstring(&label[0]))
	}
""" + anchor)
    observed = tree / "observed"
    command = ["odin", "build", str(tree / "odin/cmd/noko"), *check_modes.plain(), "-debug",
               "-define:RUNHOST_DRIVER=true", f"-out:{observed}"]
    built = subprocess.run(command, cwd=tree, capture_output=True, text=True, timeout=120)
    build_log = tree / "start-observer-build.log"
    build_log.write_text(built.stdout + built.stderr + f"\n[exit {built.returncode}]\n")
    print(f"prefix start observer build: exit {built.returncode} log {build_log}", flush=True)
    if not check(built.returncode == 0, "right-consumption observer links the restored production coordinator"):
        return
    case_prefix_start_observation(observed)


def case_prefix_start_observation(observed):
    spec = importlib.util.spec_from_file_location("typed_prefix_start_operations", ROOT / "tests/graphql_operations/check.py")
    ops = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(ops)
    h = ops.h
    case = h.Case(h.RUN)
    _, _, _ = ops.serve(BIN, ops.execute_args(case, "1", case.file(h.PURE)),
                       ops.body(ops.MUTATION, {"input": {"workflowName": "demo", "maxSteps": 5}}))
    _, state = h.status(BIN, case.store, "1")
    if not check(state and state.get("terminal", {}).get("cause") == "succeeded", "start observer source settled"):
        return
    for parent, child, preserve in (("1", "2", True), ("2", "3", True), ("2", "4", False)):
        _, state = h.status(BIN, case.store, parent)
        access_log = case.dir / f"starts-{child}.log"
        args = ops.rerun_args(case, child, parent, str(state["revision"]))
        doc = ops.body(ops.RERUN, {"input": {"workflowId": "demo-1", "sessionId": parent, "stepId": "end"},
                                 "options": {"preserveHistory": preserve}})
        with h.one_shot.Host([str(observed), *map(str, args)], {**h.ENV, "RH_ACCESS_LOG": str(access_log)},
                             h.RUN, token=h.tok()) as server:
            trip = server.round_trip(doc)
        data = json.loads(trip.body) if trip.body else {}
        if not check((data.get("data") or {}).get("rerunSession", {}).get("status") == "completed",
                     f"observed typed child {child} completes: {trip.body}"):
            return
        log = access_log.read_text().splitlines()
        check(len(log) >= 2 and log[0] == "start" and log[-1] == f"done\t{len(log) - 2}",
              f"child {child} completed the private observation log")
        observed_starts = [line.split("\t", 1)[1] for line in log if line.startswith("prefix-start\t")]
        committed_steps = [int.from_bytes(r[181:185], "little") for r in ops.journal_records(case.store, child)
                           if r[96] == 1]
        check(len(observed_starts) == 1 and len(committed_steps) == 1 and
              observed_starts[0].endswith(f"/h-{int(child):016x}/{committed_steps[0]:016x}") and
              committed_steps == [1] and not (case.home / "launches.log").exists(),
              f"child {child} independently consumes only the committed suffix right")


def case_probes():
    r = run(["workflow", "rerun", "--help"])
    check(r.returncode == 0, "real binary routes workflow rerun")
    # Two checks cannot occur through any CLI history and live in the required
    # native suite, run separately as `python -B tests/rerun_evidence/native.py`.
    # They are neither skipped nor claimed here. See NATIVE_REQUIRED there.
    print("NATIVE: failed replacement after success, stale parent completion against a live child, "
          "allocator tracking, allocation sweeps and bound runs are required from tests/rerun_evidence/native.py", flush=True)


def main():
    try:
        for case in (case_probes, case_usage_and_selection, case_join_and_worker, case_equal_and_renamed,
                     case_worker_tamper, case_concurrency_cancel_kill, case_driver, case_faults, case_verified_prefix_cuts,
                     case_prefix_unrelated_review, case_prefix_ancestor_fence, case_prefix_observer):
            print(f"case {case.__name__}", flush=True)
            try:
                case()
            except Exception as exc:  # a crashed case is a failed case, never a skipped one
                failures.append(f"{case.__name__} raised {type(exc).__name__}: {exc}")
                print(f"FAIL: {failures[-1]}", flush=True)
    finally:
        cleanup()
    print(f"binary={BIN} checked={checked} failures={len(failures)} uncovered={len(uncovered)}")
    for f in failures:
        print(f"FAIL: {f}")
    for what, rec in uncovered:
        print(f"UNCOVERED: {what}\n  RECOMMENDATION: {rec}")
    if failures:
        return 1
    return 3 if uncovered else 0


if __name__ == "__main__":
    sys.exit(main())
