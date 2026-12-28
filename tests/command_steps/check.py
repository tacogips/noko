#!/usr/bin/env python3
"""Black box checks of command steps (docs/migration/noko-command-steps.md).

    check.py pure CONSUMER SCRATCH      result text and the guard, against a
                                        separate reference written here
    check.py records DRIVER SCRATCH     stored fixtures and the base binary
    check.py process BINARY SCRATCH     real runs: BINARY is the runhost driver
                                        or noko; crash cuts need the driver
    check.py noko NOKO DRIVER SCRATCH   the other CLI surfaces and maintenance
    check.py fixtures DRIVER SCRATCH    rewrite fixtures/command-stores.json
    check.py case NAME BINARY SCRATCH   one group, for mutations.py

Everything runs below SCRATCH with its own HOME. No provider, network or user
file is touched."""
import base64
import codecs
import contextlib
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import traceback

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(ROOT / "odin" / "catalog"))
from fixture_fds import fixture_fds, fd_env  # noqa: E402
sys.path.append(str(ROOT / "scripts"))
import check_modes  # noqa: E402
sys.path.append(str(HERE))
from children import reap, run_jobs  # noqa: E402
FIXTURES = HERE / "fixtures"
RECORDER = str(HERE / "recorder.py")
PYTHON = sys.executable
BASE_COMMIT = "87ed07e355545334e789edacbd412ef755b715f1"
TIMEOUT = 1800
SECRET = "canary-6f1d0c9a-secret"
KEEP, ESCAPED_ROOM, CAPTURE = 4097, 3936, 4097 + 4096
# A shell program that lives until "$1".stop exists, at most about 100 s.
LINGER = 'n=0; while [ ! -e "$1.stop" ] && [ $n -lt 2000 ]; do /bin/sleep 0.05; n=$((n+1)); done'
# Seconds a case waits for the marker of the program it started.
MARKER_SECONDS = 60

LOCK = threading.Lock()
checks = 0
failures = []
# The expectations of the job that runs on this thread: [checks, failed].
COLLECTED = threading.local()


def expect(condition, what):
    global checks
    box = getattr(COLLECTED, "box", None)
    if box is not None:
        box[0] += 1
        if not condition:
            box[1].append(what)
        return
    with LOCK:
        checks += 1
        if not condition:
            failures.append(what)
            print("FAIL " + what, flush=True)


def publish(box):
    global checks
    with LOCK:
        checks += box[0]
        for what in box[1]:
            failures.append(what)
            print("FAIL " + what, flush=True)


def collected_jobs(one, items):
    """run_jobs, with the expectations of each job held back until all have
    joined and then counted and printed job by job in item order."""
    items = list(items)
    boxes = [[0, []] for _ in items]

    def job(index):
        previous = getattr(COLLECTED, "box", None)
        COLLECTED.box = boxes[index]
        try:
            return one(items[index])
        finally:
            COLLECTED.box = previous

    try:
        return run_jobs(job, range(len(items)))
    finally:
        for box in boxes:
            publish(box)


# ---------------------------------------------------------------- pure

def mask(data, secrets):
    window = data[:CAPTURE]
    marked = set()
    for secret in secrets:
        s = secret.encode()
        at = window.find(s)
        while at >= 0:
            marked.update(range(at, at + len(s)))
            at = window.find(s, at + 1)
    return bytes(42 if i in marked else b for i, b in enumerate(window))


def escape(window, cut):
    out, replaced, at = b"", False, 0
    short = {'"': b'\\"', "\\": b"\\\\", "\n": b"\\n", "\r": b"\\r", "\t": b"\\t"}
    while at < len(window):
        char = None
        for size in range(1, 5):
            try:
                char = window[at:at + size].decode("utf-8")
                break
            except UnicodeDecodeError:
                pass
        invalid = char is None
        if invalid:
            rest = window[at:]
            try:
                incomplete = len(rest) < 4 and codecs.getincrementaldecoder("utf-8")().decode(rest) == ""
            except UnicodeDecodeError:
                incomplete = False
            if cut and incomplete:
                return out, True, replaced
            size, piece = 1, "\ufffd".encode()
        elif char in short:
            piece = short[char]
        elif ord(char) < 0x20:
            piece = b"\\u00%02x" % ord(char)
        else:
            piece = window[at:at + size]
        if len(piece) > ESCAPED_ROOM - len(out):
            return out, True, replaced
        out += piece
        replaced = replaced or invalid
        at += size
    return out, cut, replaced


def report(data, total, end):
    window = data[:KEEP]
    out, truncated, replaced = escape(window, total > len(window))
    kind, stage, code, timeout = end
    head = {
        "exited": '{"status":"exited","code":%d' % code,
        "signalled": '{"status":"signalled","signal":%d' % code,
        "spawn_failed": '{"status":"spawn_failed","stage":"%s","errno":%d' % (stage, code),
        "timed_out": '{"status":"timed_out","timeoutMs":%d' % timeout,
    }[kind]
    flags = ',"stdoutBytes":%d,"stdoutTruncated":%s,"stdoutReplaced":%s,"stdout":"' % (
        total, str(truncated).lower(), str(replaced).lower())
    return head.encode() + flags.encode() + out + b'"}'


def reference(data, form, accept_any, end, secrets):
    total = len(data)
    data = mask(data, secrets)
    kind, stage, code, _ = end
    success = kind == "exited" and code == 0
    if success or accept_any:
        if form == "report":
            return report(data, total, end), False
        if form == "status":
            text = {"exited": "exited:%d" % code, "signalled": "signalled:%d" % code,
                    "spawn_failed": "spawn_failed:%s:%d" % (stage, code), "timed_out": "timed_out"}[kind]
            return text.encode(), False
        if success and total <= KEEP and total == len(data):
            text = data[:-1] if data.endswith(b"\n") else data
            try:
                decoded = text.decode("utf-8")
            except UnicodeDecodeError:
                decoded = None
            if decoded is not None and 0 < len(text) <= 4096 and "\0" not in decoded and decoded.strip(" \t\n\v\f\r\x85\xa0"):
                return text, False
    return report(data, total, end), True


def pure(consumer, scratch):
    subprocess.run(["lean", str(ROOT / "odin/commandrun/proofs/ChangeEvidence.lean")],
                   cwd=ROOT, check=True)
    work = Path(tempfile.mkdtemp(prefix="pure.", dir=scratch))
    ends = [("exited", "none", 0, 0), ("exited", "none", 3, 0), ("signalled", "none", 9, 0),
            ("spawn_failed", "exec", 2, 0), ("spawn_failed", "chdir", 13, 0), ("timed_out", "none", 0, 7200000)]
    texts = [b"", b"\n", b"  \n", b"hello\n", b'q"b\\s\n\r\t\x01\x1f', b"a\x00b", b"\xff\xfe mid \xc3", "é漢\n".encode()]
    texts += [b"x" * n for n in (4095, 4096, 4097, 4098)]
    texts += [b"x" * 4095 + b"\n", b"x" * 4096 + b"\n", b'"' * 4000, b"\x01" * 4000,
              b"y" * 4096 + "é".encode() + b"tail", b"\xff" * 5000, b"z" * 20000]
    cases = [(t, form, accept, end, []) for t in texts for form in ("stdout", "status", "report")
             for accept in (False, True) for end in ends if not (form == "stdout" and accept)]
    # The full product is large; texts meet every form on two ends, ends meet
    # every form on two texts.
    cases = [c for i, c in enumerate(cases) if c[3] in (ends[0], ends[1]) or c[0] in (texts[3], texts[-1])]
    for offset in range(4085, 4101):
        data = b"p" * offset + SECRET.encode() + b" tail"
        cases.append((data, "report", False, ends[0], [SECRET]))
        cases.append((data, "stdout", False, ends[0], [SECRET]))
    cases.append((b"abcdefgh12345678\n", "stdout", False, ends[0], ["abcdefgh12", "gh12345678"]))

    def one(item):
        index, (data, form, accept, end, secrets) = item
        source = work / ("data%d" % index)
        source.write_bytes(data)
        spec = work / ("spec%d.json" % index)
        spec.write_text(json.dumps({"form": form, "accept_any": accept, "kind": end[0], "stage": end[1],
                                    "code": end[2], "timeout_ms": end[3], "data_file": str(source),
                                    "chunk": 1 + index % 977, "secrets": secrets}))
        got = subprocess.run([consumer, "render", str(spec)], capture_output=True, timeout=TIMEOUT)
        want, failed = reference(data, form, accept, end, secrets)
        name = "render %d %s accept=%s %s len=%d" % (index, form, accept, end[0], len(data))
        expect(got.returncode == (10 if failed else 0) and got.stdout == want,
               name + ": rc=%d got %r want %r" % (got.returncode, got.stdout[:160], want[:160]))
        if got.stdout.startswith(b'{"status"'):
            expect(len(got.stdout) <= 4096 and json.loads(got.stdout), name + " is bounded JSON")
        if secrets:
            expect(SECRET[:6].encode() not in got.stdout and b"abcdefgh" not in got.stdout, name + " leaks")

    run_jobs(one, enumerate(cases))
    guard_cases(consumer, work)


def alive(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    return True


def left_alive(pids, seconds=5):
    """The pids still alive after at most `seconds`; nothing is signalled. An
    exit seen once retires its number: it is never probed again, as it may
    belong to another process by then."""
    end = time.monotonic() + seconds
    left = list(pids)
    while True:
        left = [p for p in left if alive(p)]
        if not left or time.monotonic() >= end:
            return left
        time.sleep(0.05)


def stopper(path):
    """The release of a fixture program, which ends once `path`.stop exists."""
    return lambda: Path(str(path) + ".stop").write_text("")


def expect_gone(pids, what, release=None, seconds=5):
    """Expects every pid to end within `seconds`, and returns whether they did.
    Nothing is signalled: a number that ended may belong to another process by
    then, and one that still answers is not proven to be ours. A survivor fails
    the check first and is then asked through `release`, the private shutdown
    of its fixture, to end; that exit is waited for with the same bound."""
    left = left_alive(pids, seconds)
    expect(not left, what)
    if left and release is not None:
        release()
        left_alive(left, seconds)
    return not left


def wait_file(path, seconds=60):
    end = time.monotonic() + seconds
    while not path.exists():
        if time.monotonic() > end:
            raise RuntimeError("no " + str(path))
        time.sleep(0.02)
    return path.read_text()


def guard_cases(consumer, work):
    def run(name, argv, env=(), cwd=None, stdin=b"", timeout_ms=30000, cancel=None):
        (work / (name + ".in")).write_bytes(stdin)
        spec = {"argv": argv, "cwd": str(cwd or work), "env": list(env), "stdin_file": str(work / (name + ".in")),
                "out_file": str(work / (name + ".out")), "timeout_ms": timeout_ms, "grace_ms": 500,
                "cancel_file": str(cancel or "")}
        (work / (name + ".json")).write_text(json.dumps(spec))
        got = subprocess.run([consumer, "run", str(work / (name + ".json"))], capture_output=True, timeout=TIMEOUT)
        expect(got.returncode == 0, name + " consumer: %r" % got.stderr[:200])
        out = work / (name + ".out")
        return json.loads(got.stdout), out.read_bytes() if out.exists() else b""

    end, out = run("argv", ["/bin/echo", "a b", "$HOME", ";", "", "*"])
    expect(out == b"a b $HOME ;  *\n", "argv is passed literally: %r" % out)
    end, out = run("env", ["/usr/bin/env"], env=[["A", "1"], ["B", ""]])
    expect(out == b"A=1\nB=\n", "the environment is exactly the stated one: %r" % out)
    for name, argv, cwd, stage, code in (("enoent", ["/nonexistent/x"], None, "Exec", 2),
                                         ("eacces", ["/etc/hosts"], None, "Exec", 13),
                                         ("nocwd", ["/bin/echo"], work / "none", "Chdir", 2)):
        end, _ = run(name, argv, cwd=cwd)
        expect((end["kind"], end["stage"], end["code"]) == ("Spawn_Failed", stage, code), name + " %r" % end)
    end, _ = run("exit", ["/bin/sh", "-c", "exit 7"])
    expect((end["kind"], end["code"]) == ("Exited", 7), "exit status %r" % end)
    end, _ = run("kill", ["/bin/sh", "-c", "kill -KILL $$"])
    expect((end["kind"], end["code"]) == ("Signalled", 9), "signal %r" % end)
    end, out = run("unread", ["/bin/echo", "ok"], stdin=b"q" * 190000)
    expect(end["status"] == "Ended" and out == b"ok\n", "stdin that is never read %r" % end)
    end, out = run("cat", ["/bin/cat"], stdin=b"z" * 100000)
    expect(end["total"] == 100000 and len(out) == CAPTURE, "output is counted and bounded %r" % end)
    end, out = run("background", ["/bin/sh", "-c", "sleep 100 & echo hi"])
    expect((end["kind"], out) == ("Exited", b"hi\n"), "a background child does not hold the step %r" % end)
    for name, kwargs, want in (("timeout", {"timeout_ms": 15000}, "Ended"), ("cancel", {}, "Cancelled")):
        pids = work / (name + ".pids")
        if name == "cancel":
            flag = work / "cancel.flag"
            threading.Thread(target=lambda: (wait_file(pids), flag.write_text(""))).start()
            kwargs = {"cancel": flag}
        end, _ = run(name, [PYTHON, RECORDER, str(work / (name + ".log")), "stubborn", str(pids)], **kwargs)
        expect(end["status"] == want and (want != "Ended" or end["kind"] == "Timed_Out"), name + " %r" % end)
        leader = [int(x) for x in wait_file(pids).split()]
        expect_gone(leader[:2], name + " leaves no process of the group", stopper(work / (name + ".log")))
    # A program that reads nothing keeps the input pipe full. Stop and the loss of
    # the owner must both still end the guard and its group.
    full = ["/bin/sh", "-c", 'echo "$$" > "$1.part"; /bin/mv "$1.part" "$1"; ' + LINGER, "x"]
    pids, flag = work / "full-stop.pids", work / "full-stop.flag"
    threading.Thread(target=lambda: (wait_file(pids), flag.write_text(""))).start()
    end, _ = run("full-stop", full + [str(pids)], stdin=b"q" * 190000, cancel=flag)
    expect(end["status"] == "Cancelled", "stop with a full input pipe %r" % end)
    expect_gone([int(wait_file(pids))], "stop with a full input pipe leaves no process", stopper(pids))
    pids = work / "full-loss.pids"
    (work / "full-loss.in").write_bytes(b"q" * 190000)
    (work / "full-loss.json").write_text(json.dumps(
        {"argv": full + [str(pids)], "cwd": str(work), "env": [], "stdin_file": str(work / "full-loss.in"),
         "out_file": "", "timeout_ms": 90000, "grace_ms": 500, "cancel_file": ""}))
    owner = subprocess.Popen([consumer, "run", str(work / "full-loss.json")],
                             stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        leader = int(wait_file(pids))
    finally:
        owner.kill()
        owner.wait(timeout=TIMEOUT)
    expect_gone([leader], "owner loss with a full input pipe leaves no process", stopper(pids))


def recorded_pids(log):
    """The PID of the first complete record of a recorder log, as a list; empty
    when there is none. The log is created before its line is written."""
    try:
        line, newline, _ = log.read_text().partition("\n")
        pid = json.loads(line)["pid"] if newline else None
    except (OSError, ValueError, KeyError, TypeError):
        return []
    return [pid] if type(pid) is int and pid > 1 else []


def marked_pids(marker):
    """The two tracked PIDs of a complete stubborn marker; empty otherwise."""
    try:
        words = marker.read_text().split()
    except (OSError, ValueError):
        return []
    if len(words) != 3 or not all(w.isascii() and w.isdigit() and int(w) > 1 for w in words):
        return []
    return [int(words[0]), int(words[1])]


def wait_pids(read, path):
    end = time.monotonic() + MARKER_SECONDS
    while True:
        found = read(path)
        if found:
            return found
        if time.monotonic() > end:
            raise RuntimeError("no " + str(path))
        time.sleep(0.02)


@contextlib.contextmanager
def owned_driver(child, known, recorded, what, release=None, seconds=5):
    """Owns a driver from its launch. `known` takes the PIDs of its programs as
    the case learns them; recorded() names those of complete private records.
    On every path the driver is reaped first and then every known process must
    be gone within `seconds`; `release` asks the programs to end when one is
    not, or when none became known. A failure of this cleanup is reported and
    replaces nothing."""
    try:
        yield
    finally:
        try:
            expect(reap(child), what + ": the driver is reaped")
            known.extend(pid for pid in recorded() if pid not in known)
            if known:
                expect_gone(known, what, release, seconds)
            elif release is not None:
                release()
        except Exception:
            expect(False, "%s: cleanup raised %s" % (what, traceback.format_exc()[-800:]))


# ---------------------------------------------------------------- runs

class Home:
    """One private HOME, store and command directory, and one binary."""

    def __init__(self, binary, scratch, name):
        self.binary = str(Path(binary).resolve())
        self.prefix = ["workflow"] if Path(self.binary).name == "noko" else []
        self.root = Path(tempfile.mkdtemp(prefix=name + ".", dir=scratch)).resolve()
        for part in ("home", "store", "work", "tmp"):
            (self.root / part).mkdir(mode=0o700)
        self.store, self.work, self.log = self.root / "store", self.root / "work", self.root / "starts.log"

    def env(self, extra):
        env = {"PATH": "/usr/bin:/bin", "HOME": str(self.root / "home"), "TMPDIR": str(self.root / "tmp")}
        env.update(extra or {})
        return env

    def argv(self, verb, args):
        return [self.binary, *self.prefix, verb, "--store", str(self.store), "--run-id", "7", *args]

    def call(self, verb, *args, env=None):
        done = subprocess.run(self.argv(verb, args), env=self.env(env), capture_output=True, text=True,
                              timeout=TIMEOUT, stdin=subprocess.DEVNULL, cwd=self.root)
        return done

    def grant(self):
        return ["--commands", str(self.work), "--authorize-launch"]

    def plan(self, *commands, extra=None):
        """A literal step followed by the given command nodes in a chain."""
        nodes = [{"id": "s", "kind": "literal", "text": "from the first step"}]
        for i, command in enumerate(commands):
            nodes.append({"id": "c%d" % i, "kind": "command", "command": command, **(extra or {})})
        ids = [n["id"] for n in nodes]
        plan = {"format": "noko-plan-2", "id": "t", "entryStepId": "s", "nodes": nodes,
                "steps": [{"id": i, "nodeId": i} for i in ids],
                "transitions": [{"fromStepId": a, "target": {"kind": "local", "toStepId": b}}
                                for a, b in zip(ids, ids[1:])]}
        path = self.root / "plan.json"
        path.write_text(json.dumps(plan))
        return str(path)

    def recorder(self, *actions, output="report", **more):
        return {"argv": [PYTHON, RECORDER, str(self.log), *[str(a) for a in actions]], "output": output, **more}

    def run(self, plan, *flags, env=None, grant=None):
        return self.call("run", *(self.grant() if grant is None else grant), *flags, plan, env=env)

    def starts(self):
        if not self.log.exists():
            return []
        return [json.loads(line) for line in self.log.read_text().splitlines()]

    def snapshot(self):
        return {str(p.relative_to(self.store)): (p.read_bytes() if p.is_file() else b"")
                for p in sorted(self.store.rglob("*")) if p.name != "owner.lock"}


def view(done):
    try:
        return json.loads(done.stdout)
    except ValueError:
        return {}


def cause(done):
    return (view(done).get("terminal") or {}).get("cause")


def describe(done):
    return "rc=%s out=%s err=%s" % (done.returncode, done.stdout[-500:], done.stderr[-300:])


def blobs(home):
    return b"".join(data for data in home.snapshot().values())


def results(home):
    return [data for name, data in home.snapshot().items() if "/r-" in name]


# ---------------------------------------------------------------- process

def case_values(binary, scratch):
    h = Home(binary, scratch, "values")
    (h.work / "sub").mkdir()
    plan = h.plan(
        h.recorder("say", "first", output="stdout"),
        h.recorder("say", "second", output="report", cwd="sub"),
        {"argv": ["/usr/bin/env"], "output": "report", "env": [{"name": "A", "value": "1 $HOME"}]},
        h.recorder("exit", 3, output="status", accept="any"),
    )
    done = h.run(plan)
    expect(done.returncode == 0 and cause(done) == "succeeded", "a chain of commands succeeds " + describe(done))
    seen = h.starts()
    expect(len(seen) == 3, "each command started once %r" % seen)
    if len(seen) == 3:
        expect(seen[0]["stdin"] == hashlib.sha256(b"from the first step").hexdigest(), "stdin is the earlier result")
        expect(seen[1]["stdin"] == hashlib.sha256(b"first").hexdigest(), "stdin is the earlier command result")
        expect(seen[0]["cwd"] == str(h.work) and seen[1]["cwd"] == str(h.work / "sub"), "working directory")
        expect(seen[0]["group"] != os.getpgrp(), "the command has its own process group")
    stored = results(h)
    expect(b"first" in stored and b"exited:3" in stored, "stdout and status results are stored %r" % stored)
    expect(any(b'"stdout":"A=1 $HOME\\n"' in r for r in stored), "the environment is the stated one")
    status = h.call("status")
    expect(status.returncode == 0 and status.stdout == done.stdout, "status needs no grant " + describe(status))


def case_failures(binary, scratch):
    for name, command, part in (
            ("exit", {"argv": ["/bin/sh", "-c", "exit 7"]}, {"status": "exited", "code": 7}),
            ("signal", {"argv": ["/bin/sh", "-c", "kill -KILL $$"]}, {"status": "signalled", "signal": 9}),
            ("enoent", {"argv": ["/nonexistent/program"]}, {"status": "spawn_failed", "stage": "exec", "errno": 2}),
            ("eacces", {"argv": ["/etc/hosts"]}, {"status": "spawn_failed", "stage": "exec", "errno": 13}),
            ("cwd", {"argv": ["/bin/echo"], "cwd": "missing"}, {"status": "spawn_failed", "stage": "chdir", "errno": 2})):
        h = Home(binary, scratch, name)
        done = h.run(h.plan({**command, "output": "stdout"}))
        rows = view(done).get("commandFailures") or [{}]
        result = rows[0].get("result", {})
        expect(done.returncode == 1 and cause(done) == "failed" and all(result.get(k) == v for k, v in part.items()),
               name + " is a distinct result " + describe(done))
        expect(h.call("status").stdout == done.stdout, name + " status shows the same failure")


def case_branch(binary, scratch):
    """A later step is chosen by the status result of a command."""
    h = Home(binary, scratch, "branch")
    nodes = [{"id": "s", "kind": "literal", "text": "x"},
             {"id": "t", "kind": "command",
              "command": {"argv": ["/bin/sh", "-c", "exit 3"], "output": "status", "accept": "any"}},
             {"id": "yes", "kind": "command", "command": h.recorder("say", "three", output="stdout")},
             {"id": "no", "kind": "command", "command": h.recorder("say", "other", output="stdout")}]
    path = h.root / "plan.json"
    path.write_text(json.dumps({
        "format": "noko-plan-2", "id": "t", "entryStepId": "s", "nodes": nodes,
        "steps": [{"id": n["id"], "nodeId": n["id"]} for n in nodes],
        "transitions": [{"fromStepId": "s", "target": {"kind": "local", "toStepId": "t"}},
                        {"fromStepId": "t", "target": {"kind": "local", "toStepId": "yes", "equals": "exited:3"}},
                        {"fromStepId": "t", "target": {"kind": "local", "toStepId": "no", "otherwise": True}}]}))
    done = h.run(str(path))
    expect(done.returncode == 0 and cause(done) == "succeeded" and [s["argv"] for s in h.starts()] == [["say", "three"]],
           "the branch follows exited:3 " + describe(done))


def case_validate(binary, scratch):
    """validate launches nothing and lists the command steps."""
    h = Home(binary, scratch, "validate")
    plan = h.plan({"argv": ["/bin/echo"], "output": "report", "accept": "any", "repeatable": True})
    for flags, ok in ((["--check-agent"], True), ([], False)):
        done = subprocess.run([h.binary, "workflow", "validate", *flags, "--file", plan], env=h.env(None), cwd=h.root,
                              capture_output=True, text=True, timeout=TIMEOUT)
        if ok:
            expect(done.returncode == 0 and view(done).get("commandSteps") ==
                   [{"node": "c0", "output": "report", "accept": "any", "repeatable": True}],
                   "validate lists command steps " + describe(done))
        else:
            expect(done.returncode != 0 and "Admission Denied Command" in done.stderr,
                   "validate without the check refuses " + describe(done))
    expect(not h.starts() and not any(h.store.iterdir()), "validate starts nothing")


def case_parallel(binary, scratch):
    h = Home(binary, scratch, "fanout")
    nodes = [{"id": "s", "kind": "literal", "text": "items"},
             {"id": "w", "kind": "command", "command": {"argv": ["/bin/cat"], "output": "stdout"}},
             {"id": "j", "kind": "command", "command": {"argv": ["/bin/cat"], "output": "report"}}]
    path = h.root / "plan.json"
    path.write_text(json.dumps({
        "format": "noko-plan-2", "id": "t", "entryStepId": "s", "nodes": nodes,
        "steps": [{"id": n["id"], "nodeId": n["id"]} for n in nodes],
        "transitions": [{"fromStepId": "s", "target": {"kind": "fanout", "targetStepId": "w", "joinStepId": "j",
                                                       "fanoutDecl": {"items": ["a", "b"], "concurrency": 2}}}]}))
    done = h.run(str(path))
    expect(done.returncode == 0 and cause(done) == "succeeded", "two workers and a join " + describe(done))


def session_reads(h, what):
    """The two session readers, which only noko has."""
    def read(*args):
        return subprocess.run([h.binary, "session", *args, "--store", str(h.store)], env=h.env(None), cwd=h.root,
                              capture_output=True, text=True, timeout=TIMEOUT, stdin=subprocess.DEVNULL)

    diff = subprocess.run([h.binary, "session", "diff", "7", "7", "--store", str(h.store), "--output", "json"], env=h.env(None),
                          cwd=h.root, capture_output=True, text=True, timeout=TIMEOUT, stdin=subprocess.DEVNULL)
    expect(diff.returncode == 0 and '"equal":true' in diff.stdout, what + " session diff " + describe(diff))
    events = read("events", "7")
    expect(events.returncode == 0, what + " session events " + describe(events))


def case_failed_sibling(binary, scratch):
    """One failed worker closes its live sibling in the same record."""
    h = Home(binary, scratch, "sibling")
    pids = h.root / "pids"
    nodes = [{"id": "s", "kind": "literal", "text": "items"},
             {"id": "w", "kind": "command", "command": {
                 "argv": ["/bin/sh", "-c", 'if [ "$(cat)" = a ]; then while [ ! -s "$1" ]; do sleep 0.05; done; exit 7; fi; '
                          'echo "$$" > "$1"; ' + LINGER, "x", str(pids)], "output": "stdout"}},
             {"id": "j", "kind": "command", "command": {"argv": ["/bin/cat"], "output": "report"}}]
    path = h.root / "plan.json"
    path.write_text(json.dumps({
        "format": "noko-plan-2", "id": "t", "entryStepId": "s", "nodes": nodes,
        "steps": [{"id": n["id"], "nodeId": n["id"]} for n in nodes],
        "transitions": [{"fromStepId": "s", "target": {"kind": "fanout", "targetStepId": "w", "joinStepId": "j",
                                                       "fanoutDecl": {"items": ["a", "b"], "concurrency": 2}}}]}))
    done = h.run(str(path))
    rows = view(done).get("commandFailures") or []
    expect(done.returncode == 1 and cause(done) == "failed" and len(rows) == 1 and
           rows[0].get("result", {}).get("code") == 7, "the failed worker is named " + describe(done))
    expect_gone([int(wait_file(pids))], "the live sibling is ended", stopper(pids))
    if Path(binary).name == "noko":
        session_reads(h, "failed worker with a sibling")


def case_failed_alone(binary, scratch):
    h = Home(binary, scratch, "alone")
    done = h.run(h.plan({"argv": ["/bin/sh", "-c", "exit 7"], "output": "stdout"}))
    expect(cause(done) == "failed", "a lone failed command " + describe(done))
    session_reads(h, "lone failed command")


def case_stopping(binary, scratch, how):
    h = Home(binary, scratch, how)
    pids = h.root / "pids"
    more = {"timeoutMs": 15000} if how == "step_timeout" else {}
    plan = h.plan(h.recorder("stubborn", pids, **more))
    flags = ["--deadline-ms", "30000"] if how == "run_deadline" else []
    child = subprocess.Popen(h.argv("run", [*h.grant(), *flags, plan]), env=h.env(None), cwd=h.root,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    group = []
    with owned_driver(child, group, lambda: marked_pids(pids) + recorded_pids(h.log),
                      how + " ends the whole process group", stopper(h.log)):
        group.extend(wait_pids(marked_pids, pids))
        if how == "cancel":
            expect(h.call("cancel").returncode in (0, 1), "cancel is accepted")
        elif how == "sigint":
            child.send_signal(signal.SIGINT)
        elif how == "sigkill":
            child.send_signal(signal.SIGKILL)
        out, err = child.communicate(timeout=TIMEOUT)
    done = subprocess.CompletedProcess([], child.returncode, out, err)
    if how == "step_timeout":
        result = (view(done).get("commandFailures") or [{}])[0].get("result", {})
        expect(cause(done) == "failed" and result.get("status") == "timed_out", how + " " + describe(done))
    elif how == "run_deadline":
        expect(cause(done) == "timeout", how + " " + describe(done))
    elif how in ("cancel", "sigint"):
        expect(cause(done) == "cancelled", how + " " + describe(done))
    else:
        after = h.call("resume", *h.grant())
        expect(cause(after) == "ambiguous" and len(h.starts()) == 1, "a killed command never repeats " + describe(after))


class Cut(Exception):
    """A crash cut that did not happen as asked. The case stops before anything
    recovers or compares the store."""


def crashed(h, point, plan, *flags, grant=None, result=None):
    """A run cut at `point`, proved by its exit and by the journal it left.
    `grant` replaces the default grant of the Home; an empty list asks for no
    authority. `result` is the bytes a cut after the result sync has staged."""
    done = h.run(plan, *flags, env={"RH_CRASH_POINT": point}, grant=grant)
    if done.returncode != 42:
        problem = describe(done)
    else:
        problem = cut_problem(h, point, result)
    expect(problem is None, "crash point %s reached %s" % (point, problem))
    if problem is not None:
        raise Cut("crash point %s: %s" % (point, problem))


def cut_operations(point):
    """The operations of a serial run cut at `point`, or None for an unknown
    point. Every earlier step committed reserve, dispatch and complete."""
    name, _, occurrence = point.partition(":")
    n, step = int(occurrence or "1"), ["reserve", "dispatch", "complete"]
    if name == "after_reserve":
        return step * (n - 1) + step[:1]
    if name == "after_dispatch":
        return step * (n - 1) + step[:2]
    if name == "after_receipt_commit":
        return step * n
    # The literal first step stages nothing, so sync n is that of serial n + 1.
    if name == "after_result_sync":
        return step * n + step[:2]
    return None


def result_name(key, data):
    """The blob name of `data` under the 104 wire bytes of its key."""
    wire = key + len(data).to_bytes(4, "little") + hashlib.sha256(data).digest()
    return "r-" + hashlib.sha256(wire).hexdigest()


def cut_problem(h, point, result):
    """Why the stored run is not the one cut at `point`, or None."""
    journal = journal_decoder()
    try:
        records, _ = stored(journal, (h.store / RUN_JOURNAL).read_bytes())
    except (OSError, journal.Bad) as error:
        return "no readable journal: %s" % error
    operations = [r["op"] for r in records]
    if operations != cut_operations(point):
        return "the journal holds %r" % operations
    serial = 0
    for index, record in enumerate(records):
        key = record["key"]
        if record["op"] == "reserve":
            serial += 1
            if [k.serial for k in record["issued"]] != [serial]:
                return "record %d reserves another ticket" % index
            continue
        if key.serial != serial:
            return "record %d names serial %d, not %d" % (index, key.serial, serial)
        if record["op"] == "complete":
            closed = [(c["ticket"], c["attempt"], c["disposition"]) for c in record["closed"]]
            if closed != [(key.raw[72:96], key.attempt, journal.SUCCESS)]:
                return "record %d is no success of its ticket" % index
    ended = [r["cause"] for r in records]
    last = (journal.CAUSE_NONE, journal.CAUSE_SUCCEEDED) if operations[-1] == "complete" else (journal.CAUSE_NONE,)
    if any(c != journal.CAUSE_NONE for c in ended[:-1]) or ended[-1] not in last:
        return "the journal ends the run early"
    name = point.partition(":")[0]
    if name not in ("after_dispatch", "after_result_sync"):
        return None
    # A dispatch and a later result sync leave the same journal: only the staged
    # blob of the outstanding key tells them apart.
    key = records[-1]["key"].raw
    staged = []
    try:
        for path in (h.store / HOST_DIR).glob("r-*"):
            data = path.read_bytes()
            if path.name == result_name(key, data):
                staged.append(data)
    except OSError as error:
        return "a staged result is unreadable: %s" % error
    if name == "after_dispatch":
        return "a result of the outstanding ticket is staged" if staged else None
    if len(staged) != 1:
        return "%d staged results of the outstanding ticket" % len(staged)
    if result is not None and staged[0] != result:
        return "the staged result is %r" % staged[0][:80]
    return None


def case_crash(binary, scratch, point, repeatable):
    """One row of the crash table: (where, starts before, starts after, cause)."""
    name = "crash_%s_%s" % (point, repeatable)
    h = Home(binary, scratch, name.replace(":", "_"))
    plan = h.plan(h.recorder("say", "done", output="stdout", repeatable=repeatable))
    crashed(h, point, plan, result=b"done")
    before = len(h.starts())
    ran = point.startswith(("after_result_sync", "after_receipt_commit"))
    expect(before == (1 if ran else 0), name + " starts before recovery %d" % before)
    stored = h.snapshot()
    reserved_only = point.startswith("after_reserve")
    needs_grant = reserved_only or point.startswith(("after_dispatch", "after_result_sync")) and repeatable
    if needs_grant:
        denied = h.call("resume")
        expect(denied.returncode == 1 and "denied" in denied.stderr, name + " resume needs the grant " + describe(denied))
        other = h.root / "other"
        other.mkdir()
        denied = h.call("resume", "--commands", str(other), "--authorize-launch")
        expect(denied.returncode == 1 and "denied" in denied.stderr, name + " another directory is refused " + describe(denied))
        expect(h.snapshot() == stored and len(h.starts()) == before, name + " a refusal changes nothing")
        done = h.call("resume", *h.grant())
    elif point.startswith("after_receipt_commit"):
        done = h.call("resume", *h.grant())
    else:
        # A command that may have run is decided without a grant.
        done = h.call("resume")
    after = len(h.starts())
    if reserved_only or point.startswith("after_receipt_commit"):
        expect(cause(done) == "succeeded" and after == 1, name + " runs exactly once " + describe(done))
    elif repeatable:
        expect(cause(done) == "succeeded" and after == before + 1, name + " is repeated " + describe(done))
    else:
        expect(cause(done) == "ambiguous" and after == before and done.returncode == 1,
               name + " is never repeated " + describe(done))


def case_crash_running(binary, scratch, repeatable):
    """A real SIGKILL while the program runs."""
    h = Home(binary, scratch, "running_%s" % repeatable)
    plan = h.plan(h.recorder("sleep", 15, "say", "done", output="stdout", repeatable=repeatable))
    child = subprocess.Popen(h.argv("run", [*h.grant(), plan]), env=h.env(None), cwd=h.root,
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    group = []
    with owned_driver(child, group, lambda: recorded_pids(h.log), "the command dies with its owner", stopper(h.log)):
        group.extend(wait_pids(recorded_pids, h.log))
        child.kill()
        child.wait(timeout=TIMEOUT)
    done = h.call("resume", *h.grant())
    if repeatable:
        expect(cause(done) == "succeeded" and len(h.starts()) == 2, "a repeatable command repeats " + describe(done))
    else:
        expect(cause(done) == "ambiguous" and len(h.starts()) == 1, "it is not repeated " + describe(done))


def case_attempt_cap(binary, scratch):
    h = Home(binary, scratch, "cap")
    plan = h.plan(h.recorder("say", "x", output="stdout", repeatable=True))
    crashed(h, "after_dispatch:2", plan, "--max-steps", "2")
    resumes = 0
    while resumes < 60:
        done = h.call("resume", *h.grant(), env={"RH_CRASH_POINT": "after_dispatch"})
        if done.returncode != 42:
            break
        resumes += 1
    attempts = int(view(done).get("highest_attempt", "0"))
    # limit 2 plus the 32 replacements of the engine.
    expect(cause(done) == "ambiguous" and attempts == 34 and not h.starts(),
           "repeating is bounded: %d resumes %s" % (resumes, describe(done)))


def case_refusals(binary, scratch):
    h = Home(binary, scratch, "refusals")
    plan = h.plan(h.recorder("say", "x"))

    def refused(done, word, what):
        expect(done.returncode != 0 and word in done.stderr + done.stdout, what + " " + describe(done))
        expect(not any(p.name != "owner.lock" for p in h.store.iterdir()), what + " creates nothing")

    refused(h.run(plan, grant=[]), "denied", "no --commands")
    refused(h.run(plan, grant=["--commands", str(h.work)]), "usage", "no --authorize-launch")
    plain = h.root / "plain.json"
    plain.write_text('{"format":"noko-plan-1","id":"t","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"hi"}],"steps":[{"id":"s","nodeId":"s"}]}')
    refused(h.run(str(plain)), "denied", "--commands for a plan without commands")
    narrow = h.plan(h.recorder("say", "x"), extra={"agentSandbox": "read-only"})
    refused(h.run(narrow), "access_unsupported node=c0 route=command agentSandbox=read-only", "read-only by node")
    layered = h.root / "layered.json"
    body = {"argv": ["/usr/bin/true"], "output": "status"}
    layered.write_text(json.dumps({"format": "noko-plan-2", "id": "root", "extends": "base",
        "nodes": [{"id": "c0", "kind": "command", "command": body}],
        "bases": [{"id": "base", "entryStepId": "s",
                   "nodes": [{"id": "s", "kind": "literal", "text": "x"},
                             {"id": "c0", "kind": "command", "command": body, "agentSandbox": "read-only"}],
                   "steps": [{"id": "s", "nodeId": "s"}, {"id": "c0", "nodeId": "c0"}],
                   "transitions": [{"fromStepId": "s", "target": {"kind": "local", "toStepId": "c0"}}]}]}))
    refused(h.run(str(layered)), "access_unsupported node=c0 route=command agentSandbox=read-only", "read-only by base")
    secret = h.plan({"argv": ["/usr/bin/true"], "output": "status", "env": [{"name": "K", "secret": "MY_SECRET"}]})
    refused(h.run(secret), "secret_missing node=c0 name=MY_SECRET", "a missing secret")
    refused(h.run(secret, env={"MY_SECRET": "short"}), "secret_invalid node=c0 name=MY_SECRET", "a short secret")
    refused(h.run(h.plan(h.recorder("say", "x")), "--pause-uncertain"), "usage", "--pause-uncertain with --commands")
    expect(not h.starts(), "no refusal started a program")


def case_plain_run(binary, scratch):
    h = Home(binary, scratch, "plain")
    plain = h.root / "plain.json"
    plain.write_text('{"format":"noko-plan-1","id":"t","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"hi"}],"steps":[{"id":"s","nodeId":"s"}]}')
    done = h.run(str(plain), grant=[])
    expect(done.returncode == 0, "a plan without commands runs as before " + describe(done))
    u = Home(binary, scratch, "unfinished")
    done = u.run(str(plain), grant=[], env={"RH_CRASH_POINT": "after_reserve"})
    if Path(binary).name != "noko":
        expect(done.returncode == 42, "a plain run is interrupted " + describe(done))
        resume = u.call("resume", *u.grant())
        expect(resume.returncode == 1 and "denied" in resume.stderr, "--commands on a run without commands " + describe(resume))


def case_secret(binary, scratch, killed):
    h = Home(binary, scratch, "secret_%s" % killed)
    actions = ["secret", "TOKEN"] + (["sleep", 30] if killed else ["err", "x", "exit", 5])
    plan = h.plan(h.recorder(*actions, env=[{"name": "TOKEN", "secret": "MY_SECRET"}]))
    env = {"MY_SECRET": SECRET}
    if killed:
        child = subprocess.Popen(h.argv("run", [*h.grant(), plan]), env=h.env(env), cwd=h.root,
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        group = []
        with owned_driver(child, group, lambda: recorded_pids(h.log), "the killed secret run leaves nothing",
                          stopper(h.log)):
            group.extend(wait_pids(recorded_pids, h.log))
            listing = subprocess.run(["/bin/ps", "-axo", "command="], capture_output=True, timeout=TIMEOUT).stdout
            child.kill()
            out, err = child.communicate(timeout=TIMEOUT)
        after = h.call("resume", *h.grant(), env=env)
        output = out + err + (after.stdout + after.stderr).encode() + listing
    else:
        done = h.run(plan, env=env)
        status = h.call("status")
        output = (done.stdout + done.stderr + status.stdout + status.stderr).encode()
        expect(cause(done) == "failed", "the secret command fails " + describe(done))
        expect(any(b"value=" + b"*" * len(SECRET) in r for r in results(h)), "the secret is masked %r" % results(h))
    expect(SECRET.encode() not in output, "no output or argument holds the secret")
    expect(SECRET.encode() not in blobs(h), "no stored file holds the secret")


def change_plan(h, items, limit, *, action="changes", ownership="shared-workspace",
                paths_from="/paths", pin=None, cwd=None, dependency=False):
    layer = {"itemsFrom": "", "concurrency": 2 if ownership else 1}
    if ownership:
        layer["writeOwnership"] = {"mode": ownership}
    if dependency:
        layer.update(dependencies={"branchIdFrom": "/id", "dependsOnFrom": "/deps"},
                     retryFailed=True, failurePolicy="collect-all")
    stat = h.work.stat()
    tracking = {"rootIdentity": pin or f"{stat.st_dev}:{stat.st_ino}", "pathsFrom": paths_from}
    if limit is not None:
        tracking["observationInlineLimit"] = limit
    command = {"argv": [PYTHON, "-B", str(HERE / "change_fixture.py"), str(h.log), action],
               "output": "status", "changeTracking": tracking}
    if action == "accepted":
        command["accept"] = "any"
    if action == "timeout":
        command["timeoutMs"] = 4000
    if dependency:
        command["repeatable"] = True
    if cwd:
        command["cwd"] = cwd
    source = json.dumps(items, ensure_ascii=False, separators=(",", ":"))
    nodes = [{"id": "s", "kind": "literal", "text": source},
             {"id": "w", "kind": "command", "command": command}, {"id": "j", "kind": "pass"}]
    target = {"kind": "fanout", "targetStepId": "w", "joinStepId": "j", "fanoutDecl": layer}
    path = h.root / "plan.json"
    path.write_text(json.dumps({"format": "noko-plan-2", "id": "t", "entryStepId": "s", "nodes": nodes,
                                "steps": [{"id": node["id"], "nodeId": node["id"]} for node in nodes],
                                "transitions": [{"fromStepId": "s", "target": target}]}))
    return str(path), source.encode()


def change_walk(root):
    return {str(path.relative_to(root)): path.read_bytes()
            for path in root.rglob("*") if path.is_file()}


def change_commitment(before, after):
    def u32(n):
        return n.to_bytes(4, "little")

    def field(data):
        return u32(len(data)) + data

    def present(data):
        if data is None:
            return b"\x00", None
        digest = hashlib.sha256(data)
        return b"\x01" + len(data).to_bytes(8, "little") + digest.digest(), {
            "size": len(data), "sha256": digest.hexdigest()}

    records, frames = [], []
    counts = dict.fromkeys(("added", "modified", "removed"), 0)
    for path in sorted(before.keys() | after.keys(), key=str.encode):
        old, new = before.get(path), after.get(path)
        if old == new:
            continue
        kind = 1 if old is None else 3 if new is None else 2
        name = ("added", "modified", "removed")[kind - 1]
        counts[name] += 1
        b, b_val = present(old)
        a, a_val = present(new)
        frames.append(field(path.encode()) + bytes([kind]) + b + a)
        records.append({"path": path, "kind": name, "before": b_val, "after": a_val})
    digest = hashlib.sha256(b"noko-change-1" + u32(len(frames)) + b"".join(frames)).hexdigest()
    return counts, digest, records


def observation_reports(h):
    reports = []
    for blob in results(h):
        try:
            outer = json.loads(blob)
            envelope = json.loads(outer["stdout"])
        except (ValueError, KeyError, TypeError):
            continue
        if envelope.get("version") == "noko-change-1":
            reports.append((blob, outer, envelope))
    return sorted(reports, key=lambda row: row[2]["item"])


def case_change_observation_bounds(binary, scratch):
    for limit in (0, 1, 10000, 10001, -1):
        h = Home(binary, scratch, "change-bound")
        plan, _ = change_plan(h, [{"paths": ["absent"]}], limit, action="none")
        done = h.run(plan)
        allowed = 0 <= limit <= 10000
        expect((cause(done) == "succeeded" and done.returncode == 0) == allowed and
               len(h.starts()) == int(allowed), f"change_observation_bounds limit={limit} " + describe(done))
        if allowed:
            reports = observation_reports(h)
            expect(len(reports) == 1 and reports[0][2]["capture"] == "complete" and
                   reports[0][2]["total"] == 0, f"change_observation_bounds zero records limit={limit}")


def case_change_observation_files(binary, scratch):
    for limit in (0, 1, 10000):
        h = Home(binary, scratch, "change-files")
        items = [{"paths": ["b"]}, {"paths": ["a"]}]
        for item in items:
            folder = h.work / item["paths"][0]
            folder.mkdir()
            (folder / "edit").write_bytes(b"old")
            (folder / "remove").write_bytes(b"delete")
        before = change_walk(h.work)
        plan, source = change_plan(h, items, limit)
        done = h.run(plan)
        after = change_walk(h.work)
        reports = observation_reports(h)
        expect(cause(done) == "succeeded" and len(h.starts()) == 2 and len(reports) == 2,
               "change observation writes confirmed both attempts " + describe(done))
        if len(reports) != 2:
            continue
        for index, (_, outer, result) in enumerate(reports):
            selected = items[index]["paths"][0]
            take = lambda values: {k: v for k, v in values.items() if k.startswith(selected + "/")}
            counts, digest, records = change_commitment(take(before), take(after))
            selection = hashlib.sha256(b"noko-change-selection-1\x01\x00\x00\x00" +
                                       len(selected).to_bytes(4, "little") + selected.encode()).hexdigest()
            expect(len(records) == 3 and result.get("total") == 3 and result.get("digest") == digest and
                   result.get("counts") == counts and result.get("capture") == "complete",
                   "change observation filesystem witness differs")
            expect(result.get("records") == records[:limit] and result.get("inline") == min(3,limit) and
                   result.get("omitted") == 3-min(3,limit), f"whole inline prefix at {limit}")
            expect(result.get("selection") == selection and result.get("item") == index and
                   result.get("source") == {"size": len(source), "sha256": hashlib.sha256(source).hexdigest()} and
                   result.get("wave") == 1, "evidence binds source receipt and item index")
            expect(outer.get("stdoutBytes") == len(b"legacy text\n") and result.get("legacy") == "exited:0",
                   "the outer metadata and legacy status retain their values")
        joined = json.dumps([blob.decode() for blob, _, _ in reports], separators=(",", ":")).encode()
        expect((view(done).get("terminal") or {}).get("sink") == {
            "size": str(len(joined)), "hash": hashlib.sha256(joined).hexdigest()}, "join follows source order")
        (h.work / "b" / "edit").write_text("different after confirmation")
        reopened = h.call("status")
        expect(reopened.stdout == done.stdout and observation_reports(h) == reports,
               "fresh metadata read preserves original evidence after workspace drift")
        expect_gone([row["pid"] for row in h.starts()], "tracked children reaped")


def case_change_observation_order(binary, scratch):
    h = Home(binary,scratch,"change-equal-items")
    items = [{"paths": ["missing"]}, {"paths": ["missing"]}]
    plan, _ = change_plan(h,items,0,action="none")
    result = h.run(plan)
    reports = observation_reports(h)
    expect(cause(result) == "succeeded" and len(h.starts()) == 2 and len(reports) == 2,
           "two byte-identical items bind separately " + describe(result))
    if len(reports) == 2:
        e = [row[2] for row in reports]
        expect([row["item"] for row in e] == [0,1] and e[0]["selection"] == e[1]["selection"] and
               e[0]["serial"] != e[1]["serial"], "selection equality never chooses the ticket")

    h = Home(binary,scratch,"change-reverse")
    items = [{"paths": ["first"], "wait": True}, {"paths": ["second"]}]
    for item in items:
        folder = h.work / item["paths"][0]
        folder.mkdir()
        (folder / "edit").write_bytes(b"old")
        (folder / "remove").write_bytes(b"old")
    plan, _ = change_plan(h,items,1,action="reverse")
    child = subprocess.Popen(h.argv("run",[*h.grant(),plan]),env=h.env(None),cwd=h.root,
                             stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
    journal = journal_decoder()
    release = h.root / "release"
    with owned_driver(child,[],lambda: [r["pid"] for r in h.starts()], "reverse observation workers",
                      lambda: release.touch()):
        committed = []
        try:
            end = time.monotonic() + 15
            while time.monotonic() < end and child.poll() is None:
                try:
                    _, history = bound_records(journal,(h.store / RUN_JOURNAL).read_bytes())
                    committed = [r["key"].item for r in history if r["op"] == "complete" and r["key"].wave == 1]
                except (OSError, journal.Bad):
                    pass
                if committed:
                    break
                time.sleep(0.015)
            expect(committed == [1], "item 1 commits before item 0 can end")
        finally:
            release.touch()
        out,err = child.communicate(timeout=TIMEOUT)
    final = subprocess.CompletedProcess([],child.returncode,out,err)
    rows = observation_reports(h)
    joined = json.dumps([blob.decode() for blob, _, _ in rows],separators=(",",":")).encode()
    expect(cause(final) == "succeeded" and len(rows) == 2 and
           (view(final).get("terminal") or {}).get("sink",{}).get("hash") == hashlib.sha256(joined).hexdigest(),
           "reverse completion still joins source order " + describe(final))


def case_change_observation_overflow(binary, scratch):
    h = Home(binary,scratch,"change-overflow")
    (h.work / "outputs").mkdir()
    plan, _ = change_plan(h,[{"paths": ["outputs"]}],10000,action="many")
    done = h.run(plan)
    reports = observation_reports(h)
    expect(cause(done) == "succeeded" and len(reports) == 1,"overflow result confirmed " + describe(done))
    if len(reports) != 1:
        return
    raw, outer, envelope = reports[0]
    counts,digest,records = change_commitment({},change_walk(h.work))
    kept = envelope["inline"]
    expect(0 < kept < len(records) == 40 and envelope.get("counts") == counts and
           envelope.get("total") == 40 and envelope.get("digest") == digest and
           envelope.get("omitted") == 40-kept and envelope.get("records") == records[:kept],
           "overflow commits the entire independent witness and retains a whole prefix")
    if kept < len(records):
        longer = dict(envelope,inline=kept+1,omitted=39-kept,records=records[:kept+1])
        encoded = dict(outer,stdout=json.dumps(longer,separators=(",",":")))
        expect(len(raw) <= 4096 < len(json.dumps(encoded,separators=(",",":")).encode()),
               "the next whole record exceeds the double-escaped limit")


def case_change_observation_refusals(binary, scratch):
    for name, items, options, grant in (
            ("last-item", [{"paths": ["ok"]}, {"paths": ["../escape"]}], {}, None),
            ("bad-pointer", [{"paths": ["ok"]}], {"paths_from": "/~2"}, None),
            ("string-item", ['{"paths":["ok"]}'], {}, None),
            ("duplicate-key", [{"paths": ["ok"]}], {}, None),
            ("read-only", [{"paths": ["ok"]}], {"ownership": "read-only"}, None),
            ("unstated", [{"paths": ["ok"]}], {"ownership": ""}, None),
            ("wrong-pin", [{"paths": ["ok"]}], {"pin": "1:2"}, None),
            ("no-grant", [{"paths": ["ok"]}], {}, []),
            ("link", [{"paths": ["alias"]}], {}, None)):
        h = Home(binary, scratch, name)
        (h.work / "ok").write_text("original")
        (h.work / "alias").symlink_to("ok")
        plan, _ = change_plan(h, items, 1, action="none", **options)
        if name == "duplicate-key":
            path = Path(plan)
            doc = json.loads(path.read_text())
            doc["nodes"][0]["text"] = '[{"paths":["ok"],"paths":["ok"]}]'
            path.write_text(json.dumps(doc))
        result = h.run(plan, grant=grant)
        expect(cause(result) != "succeeded" and not h.starts() and not observation_reports(h),
               name + " is refused before any process " + describe(result))


def case_change_observation_dispositions(binary, scratch):
    for action, wanted in (("failure", "failed"), ("accepted", "succeeded"), ("link", "succeeded")):
        h = Home(binary, scratch, "change-" + action)
        (h.work / "inside").write_bytes(b"inside")
        (h.work / "target").write_bytes(b"old")
        plan, _ = change_plan(h, [{"paths": ["target"]}], 1, action=action)
        done = h.run(plan)
        reports = observation_reports(h)
        expect(cause(done) == wanted and len(reports) == 1 and len(h.starts()) == 1,
               action + " keeps process disposition " + describe(done))
        if len(reports) != 1:
            continue
        _, outer, evidence = reports[0]
        if action == "link":
            expect(evidence.get("capture") == "incomplete" and evidence.get("counts") is None and
                   "digest" not in evidence, "post-pass link is incomplete, not empty")
        else:
            expect(outer["code"] == 7 and evidence.get("capture") == "complete" and
                   evidence.get("counts", {}).get("modified") == 1, action + " retains failed attempt write")


def case_change_observation_stat_faults(binary, scratch):
    for errno, allowed in ((4,True),(5,False),(13,False)):
        h = Home(binary,scratch,"change-stat-fault")
        (h.work / "picked").write_bytes(b"present")
        plan, _ = change_plan(h,[{"paths": ["picked"]}],0,action="none")
        done = h.run(plan,env={"RH_STAT_FAULT": f"picked:{errno}:1"})
        expect((cause(done) == "succeeded") == allowed and len(h.starts()) == int(allowed),
               f"stat errno {errno} is {'retried' if allowed else 'a nonlaunch'}, {describe(done)}")
        if not allowed:
            expect(not observation_reports(h), "an unreadable path is never a verified absence")


def case_change_observation_sources(binary, scratch):
    driver = Path(binary).name != "noko"
    for kind, damage in (("pass",False),("command",False),("command",True)):
        if damage and not driver:
            continue
        h = Home(binary,scratch,"change-source")
        plan, source = change_plan(h,[{"paths": ["missing"]}],0,action="none")
        path = Path(plan)
        doc = json.loads(path.read_text())
        seed = dict(doc["nodes"][0],id="seed")
        doc["entryStepId"] = "seed"
        doc["nodes"][0] = {"id": "s", "kind": kind}
        if kind == "command":
            doc["nodes"][0]["command"] = {"argv": ["/bin/cat"],"output": "stdout"}
        doc["nodes"].append(seed)
        doc["steps"].append({"id": "seed","nodeId": "seed"})
        doc["transitions"].append({"fromStepId": "seed","target": {"kind": "local","toStepId": "s"}})
        path.write_text(json.dumps(doc))
        if driver:
            crashed(h,"after_reserve:3",plan)
            if damage:
                blob = next(p for p in h.store.rglob("r-*") if p.read_bytes() == source)
                blob.write_bytes(b"x" * len(source))
            done = h.call("resume",*h.grant())
        else:
            done = h.run(plan)
        if damage:
            expect(done.returncode != 0 and "bad_result" in done.stderr and not h.starts(),
                   "a changed recorded source starts no tracked process " + describe(done))
            continue
        reports = observation_reports(h)
        expect(cause(done) == "succeeded" and len(reports) == 1 and len(h.starts()) == 1,
               kind + " source reconstructs the wave " + describe(done))
        if reports:
            evidence = reports[0][2]
            expect(evidence.get("wave") == 2 and evidence.get("source") == {
                "size": len(source), "sha256": hashlib.sha256(source).hexdigest()},
                kind + " source bytes match the confirmed receipt")


def case_change_observation_recovery(binary, scratch):
    for point, before, after, wanted in (
            ("after_reserve:2", 0, 1, "succeeded"),
            ("after_dispatch:2", 0, 0, "ambiguous"),
            ("after_result_sync", 1, 1, "ambiguous"),
            ("after_receipt_commit:2", 1, 1, "succeeded"),
            ("after_receipt_commit:3", 1, 1, "succeeded")):
        h = Home(binary, scratch, "change-cut")
        plan, _ = change_plan(h, [{"paths": ["missing"]}], 0, action="none")
        crashed(h, point, plan)
        expect(len(h.starts()) == before, point + " actual starts before reopen")
        saved_reports = observation_reports(h)
        (h.work / "missing").write_text("later")
        done = h.call("resume", *h.grant())
        expect(cause(done) == wanted and len(h.starts()) == after, point + " recovery " + describe(done))
        if before:
            expect(observation_reports(h) == saved_reports, point + " no rescan or re-publication")
        receipts = view(done).get("receipts", [])
        if wanted == "ambiguous":
            expect(not any(row.get("key", [None])[0] == "2" and row.get("disposition") == "success"
                           for row in receipts), point + " an orphan is never a confirmed payload")
        if point == "after_receipt_commit:3" and saved_reports:
            receipt_bytes = saved_reports[0][0]
            result = next(path for path in h.store.rglob("r-*") if path.read_bytes() == receipt_bytes)
            result.write_bytes(b"damage")
            readback = h.call("status")
            expect(readback.returncode != 0 and "bad_result" in readback.stderr and
                   view(readback).get("verification") == "structural" and "receipts" not in view(readback),
                   "damaged confirmed evidence refuses fresh status " + describe(readback))
        expect_gone([row["pid"] for row in h.starts()], point + " children reaped")

    h = Home(binary, scratch, "change-root-replaced")
    plan, _ = change_plan(h, [{"paths": ["missing"]}], 0, action="none")
    crashed(h, "after_reserve:2", plan)
    h.work.rename(h.root / "old-work")
    h.work.mkdir(mode=0o700)
    done = h.call("resume", *h.grant())
    expect(cause(done) != "succeeded" and not h.starts(), "reopen rejects substituted root " + describe(done))


def case_change_observation_retry(binary, scratch):
    h = Home(binary, scratch, "change-retry")
    (h.work / "file").write_bytes(b"old")
    plan, _ = change_plan(h, [{"id": "one", "deps": [], "paths": ["file"]}], 0,
                          action="retry", dependency=True)
    done = h.run(plan)
    if cause(done) != "succeeded":
        done = h.call("resume", *h.grant())
    reports = sorted(observation_reports(h), key=lambda row: row[2]["attempt"])
    expect(cause(done) == "succeeded" and len(h.starts()) == 2 and len(reports) == 2,
           "a failed attempt with evidence can retry " + describe(done))
    if len(reports) == 2:
        for index, (_, outer, inner) in enumerate(reports):
            old,new = [(b"old",b"first"),(b"first",b"second")][index]
            _, digest, _ = change_commitment({"file": old},{"file": new})
            expect(inner.get("digest") == digest and inner.get("item") == 0 and
                   outer.get("code") == (7 if index == 0 else 0), "retry keeps each attempt's own commitment")
        expect(reports[0][2]["attempt"] < reports[1][2]["attempt"], "retry key is fresh")
    expect_gone([row["pid"] for row in h.starts()], "retried commands are reaped")


def case_change_observation_stop(binary, scratch):
    h = Home(binary, scratch, "change-timeout")
    (h.work / "file").write_bytes(b"old")
    plan, _ = change_plan(h, [{"paths": ["file"]}], 0, action="timeout")
    done = h.run(plan)
    reports = observation_reports(h)
    expect(cause(done) == "failed" and len(reports) == 1 and len(h.starts()) == 1,
           "timeout publishes evidence for definite end " + describe(done))
    if reports:
        _, outer, inner = reports[0]
        _, digest, _ = change_commitment({"file": b"old"},{"file": b"new"})
        expect(outer.get("status") == "timed_out" and inner.get("digest") == digest,
               "timed out attempt keeps its write")
    expect_gone([row["pid"] for row in h.starts()], "timed out children reaped")

    h = Home(binary, scratch, "change-cancel")
    (h.work / "file").write_bytes(b"old")
    plan, _ = change_plan(h, [{"paths": ["file"]}], 0, action="sleep")
    child = subprocess.Popen(h.argv("run", [*h.grant(),plan]), env=h.env(None), cwd=h.root,
                             stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    with owned_driver(child, [], lambda: recorded_pids(h.log), "tracked cancellation"):
        wait_pids(recorded_pids,h.log)
        expect(h.call("cancel").returncode in (0,1), "tracked cancellation acknowledged")
        out,err = child.communicate(timeout=TIMEOUT)
    done = subprocess.CompletedProcess([],child.returncode,out,err)
    expect(cause(done) == "cancelled" and not observation_reports(h),
           "cancel does not publish complete observation " + describe(done))


def case_change_observation_budgets(binary, scratch):
    for limit in (0,10000):
        for size, allowed in ((8*1024*1024, True),(8*1024*1024+1, False)):
            h = Home(binary,scratch,"change-bytes")
            with (h.work / "file").open("wb") as output:
                output.truncate(size)
            plan, _ = change_plan(h, [{"paths": ["file"]}], limit, action="none")
            done = h.run(plan)
            expect((cause(done) == "succeeded") == allowed and len(h.starts()) == int(allowed),
                   f"{size} bytes at inline {limit} " + describe(done))
        for count, allowed in ((256,True),(257,False)):
            h = Home(binary,scratch,"change-file-count")
            folder = h.work / "inputs"
            folder.mkdir()
            for i in range(count):
                (folder / str(i)).touch()
            plan, _ = change_plan(h, [{"paths": ["inputs"]}], limit, action="none")
            done = h.run(plan)
            expect((cause(done) == "succeeded") == allowed and len(h.starts()) == int(allowed),
                   f"{count} files at inline {limit} " + describe(done))

        for extra in (0,1):
            h = Home(binary,scratch,"change-retained-path-bytes")
            folder = h.work / "inputs"
            folder.mkdir()
            for i in range(256):
                size = 249 + (extra if i == 255 else 0)
                leaf = f"{i:03d}-".ljust(size,"x")
                (folder / leaf).touch()
            plan, _ = change_plan(h, [{"paths": ["inputs"]}], limit, action="none")
            done = h.run(plan)
            expect((cause(done) == "succeeded") == (extra == 0) and len(h.starts()) == int(extra == 0),
                   f"{65536+extra} retained path bytes at inline {limit} " + describe(done))
        for extra in (0,1):
            h = Home(binary,scratch,"change-entry-count")
            folder = h.work / "inputs"
            folder.mkdir()
            for i in range(339):
                (folder / f"d{i:03d}").mkdir()
            for i in range(2+extra):
                (folder / f"f{i}").touch()
            plan, _ = change_plan(h, [{"paths": ["inputs"]}], limit, action="none")
            done = h.run(plan)
            expect((cause(done) == "succeeded") == (extra == 0) and len(h.starts()) == int(extra == 0),
                   f"{1024+extra} entries at inline {limit} " + describe(done))
        for extra in (0,1):
            h = Home(binary,scratch,"change-selection-count")
            items = [{"paths": [f"p{i:03d}" for i in range(32)]} for _ in range(8)]
            if extra:
                items.append({"paths": ["one-more"]})
            plan, _ = change_plan(h, items, limit, action="none")
            done = h.run(plan)
            expect((cause(done) == "succeeded") == (extra == 0) and len(h.starts()) == (8 if extra == 0 else 0),
                   f"{256+extra} selections at inline {limit} " + describe(done))


PROJECTION_FIXTURE = str(HERE / "projection_fixture.py")
PROJECTION_SCHEMA = {
    "type": "object",
    "properties": {
        "a": {"type": "array", "items": {"type": "object", "properties": {
            "y": {"type": "integer"}, "b": {"type": "integer"}}, "required": ["b", "y"]}},
        "z": {"type": "integer"},
        "optional": {"type": "integer"},
    },
    "required": ["a", "z"],
}
PROJECTED = b'{"a":[{"b":3,"y":2}],"z":1}'
UNPROJECTED = b'{"z":1,"a":[{"y":2,"discarded":0,"b":3}],"optional":"wrong","canary":"child-text"}'
INVALID_SUMMARY = b'{"status":"invalid_summary","stdout":""}'


def projection_command(h, data, *, schema=PROJECTION_SCHEMA, mode="emit", code=0, **options):
    fixture = h.root / "child-output"
    fixture.write_bytes(data)
    argv = [PYTHON, "-B", PROJECTION_FIXTURE, str(h.log), mode, str(fixture), str(code)]
    command = {"argv": argv, "output": "stdout", **options}
    if schema is not None:
        command["stdoutSchema"] = schema
    return command


def projection_ref(data):
    return {"size": str(len(data)), "hash": hashlib.sha256(data).hexdigest()}


def projection_committed(h, data, disposition):
    """Match stored bytes to the journal closure, including failed results."""
    journal = journal_decoder()
    _, records = bound_records(journal, (h.store / RUN_JOURNAL).read_bytes())
    ref = (len(data), hashlib.sha256(data).digest())
    for record in records:
        if record["op"] != "complete":
            continue
        key = record["key"].raw
        for closure in record["closed"]:
            if (closure["ticket"] == key[72:96] and closure["output"] == ref and
                    closure["disposition"] == disposition):
                path = h.store / HOST_DIR / result_name(key, data)
                if path.is_file() and path.read_bytes() == data:
                    return True
    return False


def projection_sink(done):
    return (view(done).get("terminal") or {}).get("sink")


def compare_projection_reopen(h, done):
    before, starts = sorted(results(h)), h.starts()
    for verb in ("status", "resume"):
        read = h.call(verb, *h.grant()) if verb == "resume" else h.call(verb)
        expect(view(read) == view(done) and sorted(results(h)) == before and h.starts() == starts,
               "fresh " + verb + " preserves projected evidence and starts " + describe(read))


def case_projection_admission(binary, scratch):
    for label, schema, options in (
        ("bad-pattern", {"type": "object", "properties": {"x": {"type": "string", "pattern": "."}}}, {}),
        ("bad-root", {"type": ["object"]}, {}),
        ("bad-mode", PROJECTION_SCHEMA, {"output": "report", "accept": "any"}),
        ("valid", PROJECTION_SCHEMA, {}),
    ):
        h = Home(binary, scratch, "projection-" + label)
        plan = h.plan(projection_command(h, UNPROJECTED, schema=schema, **options))
        if h.prefix:
            validation = subprocess.run([h.binary, *h.prefix, "validate", "--check-agent", "--file", plan],
                                        env=h.env(None), cwd=h.root, capture_output=True, text=True, timeout=TIMEOUT)
            expect((validation.returncode == 0) == (label == "valid"), "schema validation " + describe(validation))
            expect(not h.starts() and not results(h), "schema validation launches nothing")
        done = h.run(plan, grant=[] if label == "valid" else None)
        expect(done.returncode != 0 and not h.starts() and not results(h),
               label + " refuses before launch and publication " + describe(done))


def case_projection_values(binary, scratch):
    for schema, wanted in ((PROJECTION_SCHEMA, PROJECTED), (None, UNPROJECTED)):
        h = Home(binary, scratch, "projection-values")
        saved = h.work / "stdin"
        command = projection_command(h, UNPROJECTED + b"\n", schema=schema)
        sink = {"argv": [PYTHON, "-B", PROJECTION_FIXTURE, str(h.log), "sink", str(saved)], "output": "stdout"}
        done = h.run(h.plan(command, sink))
        expect(cause(done) == "succeeded" and projection_sink(done) == projection_ref(wanted),
               "projected or original sink reference " + describe(done))
        starts = h.starts()
        expect(len(starts) == 2 and saved.exists() and saved.read_bytes() == wanted and
               starts[-1]["stdin"] == projection_ref(wanted)["hash"],
               "the successor reads exact settled bytes")
        expect(wanted in results(h) and any(r.get("output") == projection_ref(wanted)
               and r.get("disposition") == "success" for r in view(done).get("receipts", [])),
               "stored bytes and receipt hash agree")
        compare_projection_reopen(h, done)


def case_projection_failures(binary, scratch):
    cases = (
        ("missing", b'{"a":[],"canary":"child-text"}', 0, "emit", "invalid_summary"),
        ("type", b'{"a":[],"z":false}', 0, "emit", "invalid_summary"),
        ("element", b'{"a":[{"y":2}],"z":1}', 0, "emit", "invalid_summary"),
        ("malformed", b'{"a":[],"z":1', 0, "emit", "invalid_summary"),
        ("utf8", b'{"a":[],"z":1,"canary":"\xff"}', 0, "emit", "invalid_summary"),
        ("trailing", PROJECTED + b" {}", 0, "emit", "invalid_summary"),
        ("clipped", PROJECTED + b" " * CAPTURE, 0, "emit", "invalid_summary"),
        ("nonzero", UNPROJECTED, 7, "emit", "exited"),
        ("timeout", UNPROJECTED, 0, "timeout", "timed_out"),
    )
    for label, data, code, mode, status in cases:
        h = Home(binary, scratch, "projection-" + label)
        cmd = projection_command(h, data, code=code, mode=mode, **({"timeoutMs": 750} if mode == "timeout" else {}))
        done = h.run(h.plan(cmd, h.recorder("say", "must not run", output="stdout")))
        receipts = view(done).get("receipts", [])
        rows = view(done).get("commandFailures") or []
        expect(cause(done) == "failed" and not (projection_sink(done) or {}).get("hash") and len(h.starts()) == 1,
               label + " cannot feed a successor or sink " + describe(done))
        reports = [r for r in results(h) if r.startswith(b'{"status":')]
        expect(len(reports) == 1 and json.loads(reports[0]).get("stdout") == "" and
               rows and rows[0].get("result", {}).get("status") == status,
               label + " stores and displays failure metadata without child text")
        if status == "invalid_summary":
            expect(reports == [INVALID_SUMMARY] and any(r.get("disposition") == "failure" and
                   r.get("failure") == "failed" and r.get("output") is None
                   for r in receipts) and projection_committed(h, INVALID_SUMMARY, 2), "invalid summary is non-retryable failure evidence")
        elif status == "exited":
            expect(reports and json.loads(reports[0]).get("code") == 7, "retains the nonzero exit code")
        expect(b"child-text" not in blobs(h), label + " does not persist discarded text")
        compare_projection_reopen(h, done)

    h = Home(binary, scratch, "projection-secret")
    schema = {"type": "object", "properties": {"s": {"type": "string"}}, "required": ["s"]}
    cmd = projection_command(h, b"", schema=schema, mode="secret",
                             env=[{"name": "PROJECTION_TOKEN", "secret": "PROJECTION_TOKEN"}])
    done = h.run(h.plan(cmd), env={"PROJECTION_TOKEN": SECRET})
    stars = "*" * len(SECRET)
    wanted = json.dumps({"s": stars + " " + stars}, separators=(",", ":")).encode()
    expect(cause(done) == "succeeded" and wanted in results(h) and SECRET.encode() not in blobs(h),
           "raw and escaped forms of a synthetic secret are masked " + describe(done))
    compare_projection_reopen(h, done)


def projection_change_plan(h, items, schema, *, policy=None):
    plan, source = change_plan(h, items, 1, action="none", dependency=policy is not None)
    document = json.loads(Path(plan).read_bytes())
    command = document["nodes"][1]["command"]
    command.update(argv=[PYTHON, "-B", PROJECTION_FIXTURE, str(h.log), "tracked"], output="stdout")
    if schema is not None:
        command["stdoutSchema"] = schema
    if policy is not None:
        document["transitions"][0]["target"]["fanoutDecl"]["failurePolicy"] = policy
    Path(plan).write_text(json.dumps(document))
    return plan, source


def projection_item(h, name, data, deps=None):
    fixture = h.root / ("child-output-" + name)
    fixture.write_bytes(data)
    item = {"paths": [name], "payload": str(fixture)}
    if deps is not None:
        item.update(id=name, deps=deps)
    return item


def case_projection_tracking(binary, scratch):
    for label, data, schema, wanted, outcome in (
        ("valid", UNPROJECTED, PROJECTION_SCHEMA, PROJECTED, "succeeded"),
        ("legacy", UNPROJECTED, None, UNPROJECTED, "succeeded"),
        ("invalid", b'{"z":1,"canary":"child-text"}', PROJECTION_SCHEMA, INVALID_SUMMARY, "failed"),
        ("overflow", b'{"s":"' + b"\\n" * 1600 + b'"}',
         {"type": "object", "properties": {"s": {"type": "string"}}, "required": ["s"]}, INVALID_SUMMARY, "failed"),
    ):
        h = Home(binary, scratch, "tracked-projection-" + label)
        (h.work / "file").write_bytes(b"before")
        plan, source = projection_change_plan(h, [projection_item(h, "file", data)], schema)
        done = h.run(plan)
        reports = observation_reports(h)
        expect(cause(done) == outcome and len(reports) == len(h.starts()) == 1,
               label + " tracked settlement " + describe(done))
        if len(reports) != 1:
            continue
        blob, outer, inner = reports[0]
        counts, digest, records = change_commitment({"file": b"before"}, {"file": b"observed"})
        expect(inner.get("legacy", "").encode() == wanted and inner.get("digest") == digest and
               inner.get("counts") == counts and inner.get("records") == records and inner.get("attempt") == 2 and
               inner.get("source") == {"size": len(source), "sha256": projection_ref(source)["hash"]},
               label + " preserves the original observation and settled legacy value")
        expect(outer.get("status") == ("invalid_summary" if outcome == "failed" else "exited") and
               projection_committed(h, blob, 2 if outcome == "failed" else 1), label + " preserves outer disposition")
        compare_projection_reopen(h, done)


def case_projection_dependency_routing(binary, scratch):
    for policy in ("collect-all", "collect-partial"):
        h = Home(binary, scratch, "projection-" + policy)
        items = [projection_item(h, "b", b'{"a":[],"canary":"child-text"}', []),
                 projection_item(h, "x", PROJECTED, ["b"]), projection_item(h, "c", UNPROJECTED, [])]
        done = h.run(projection_change_plan(h, items, PROJECTION_SCHEMA, policy=policy)[0])
        reports = observation_reports(h)
        starts = sorted(row["item"]["id"] for row in h.starts())
        expect(starts == ["b", "c"] and len(reports) == 2,
               policy + " starts b once, starts c and never starts blocked x " + describe(done))
        if len(reports) != 2:
            continue
        expect(reports[0][2].get("legacy", "").encode() == INVALID_SUMMARY and
               reports[1][2].get("legacy", "").encode() == PROJECTED and b"child-text" not in blobs(h),
               policy + " retains only safe evidence from the attempts")
        if policy == "collect-partial":
            joined = json.dumps({"branches": [{"index": 2, "branchId": "c", "result": reports[1][0].decode()}],
                                 "failedBranches": [{"index": 0, "branchId": "b", "status": "failed", "blockedBy": []},
                                                    {"index": 1, "branchId": "x", "status": "skipped", "blockedBy": ["b"]}]},
                                separators=(",", ":")).encode()
            expect(cause(done) == "succeeded" and projection_sink(done) == projection_ref(joined),
                   "collect-partial joins the successful result and precise failure routing")
        else:
            expect(cause(done) == "failed" and not (projection_sink(done) or {}).get("hash"),
                   "collect-all suppresses the join")
        compare_projection_reopen(h, done)


def case_projection_recovery(driver, scratch):
    h = Home(driver, scratch, "projection-cut")
    plan = h.plan(projection_command(h, UNPROJECTED))
    crashed(h, "after_receipt_commit:2", plan)
    starts, stored = h.starts(), sorted(results(h))
    done = h.call("resume", *h.grant())
    expect(len(starts) == 1 and h.starts() == starts and PROJECTED in stored and sorted(results(h)) == stored and
           cause(done) == "succeeded" and projection_sink(done) == projection_ref(PROJECTED),
           "recovery uses the confirmed projection without re-execution " + describe(done))
    compare_projection_reopen(h, done)


def process(binary, scratch):
    driver = Path(binary).name != "noko"
    cases = [(case_values,), (case_branch,), (case_failures,), (case_parallel,), (case_refusals,), (case_plain_run,),
             (case_secret, False), (case_secret, True), (case_crash_running, False), (case_crash_running, True)]
    cases += [(case_stopping, how) for how in ("step_timeout", "run_deadline", "cancel", "sigint", "sigkill")]
    cases.append((case_failed_sibling,))
    cases += [(c,) for c in (case_projection_admission, case_projection_values, case_projection_failures,
                             case_projection_tracking, case_projection_dependency_routing)]
    cases += [(c,) for c in (case_change_observation_bounds, case_change_observation_files,
                             case_change_observation_refusals, case_change_observation_dispositions,
                             case_change_observation_retry, case_change_observation_stop,
                             case_change_observation_budgets, case_change_observation_order,
                             case_change_observation_overflow, case_change_observation_sources)]
    if not driver:
        cases.append((case_validate,))
        cases.append((case_failed_alone,))
    if driver:
        cases += [(case_change_observation_recovery,), (case_change_observation_stat_faults,), (case_projection_recovery,)]
        points = ("after_reserve:2", "after_dispatch:2", "after_result_sync", "after_receipt_commit:2")
        cases += [(case_crash, p, r) for p in points for r in (False, True)]
        cases.append((case_attempt_cap,))
        cases += [(case_gate_stop, how) for how in ("deadline", "lost", "cancel")]

    def one(case):
        try:
            case[0](binary, scratch, *case[1:])
        except Exception:
            expect(False, "%s%r raised %s" % (case[0].__name__, case[1:], traceback.format_exc()[-800:]))

    collected_jobs(one, cases)


# ------------------------------------------------------------ live dispatch

# Run 7: its journal, host directory and host binding, below the store.
RUN_ID = 7
RUN_JOURNAL = "0000000000000007/journal"
HOST_DIR = "h-0000000000000007"
HOST_BINDING = HOST_DIR + "/binding"
OBSERVE_SECONDS = 600


def journal_decoder():
    """The independent decoder of the answer checks. Loaded on first use, so a
    staged copy of this folder alone still imports this module."""
    spec = importlib.util.spec_from_file_location("journal_decoder", ROOT / "tests" / "answer_cross" / "journal.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


# The header versions of a plain, a command and a dynamic fan-out run.
HEADER_VERSIONS = (1, 4, 5)


# The header bounds of odin/runstate/admission.odin header_valid.
HEADER_MAX_BUDGET, HEADER_MAX_TIME_MS = 256, 86_399_000


def bound_records(journal, image):
    """The identity one whole sealed journal's header declares and its records.
    Raises journal.Bad for an image the store would not open. The layout is that
    of odin/runstore/codec.odin."""
    records = journal.decode(image)
    version = int.from_bytes(image[8:10], "little")
    budget = int.from_bytes(image[84:88], "little")
    deadline = int.from_bytes(image[96:104], "little")
    stall = int.from_bytes(image[104:112], "little")
    journal.need(version in HEADER_VERSIONS, "header version")
    journal.need(1 <= budget <= HEADER_MAX_BUDGET, "header budget")
    journal.need(1 <= deadline <= HEADER_MAX_TIME_MS, "header deadline")
    # A command or dynamic run (versions 4 and 5) has no stall time.
    journal.need(stall <= HEADER_MAX_TIME_MS and (version == 1 or stall == 0), "header stall")
    journal.need(int.from_bytes(image[10:12], "little") == journal.FRAME_BYTES, "header frame size")
    identity = bytes(image[12:84])
    journal.need(identity[8:40] != bytes(32) and identity[40:72] != bytes(32), "header without identity")
    return identity, records


def closure_problem(journal, record, receipt):
    """One closure as canonical_record_slots admits it in a run without a stop."""
    journal.need(receipt["revision"] == record["revision"], "closure of another revision")
    size, digest = receipt["output"]
    disposition, failed = receipt["disposition"], receipt["failure"] != 0
    own = record["op"] == "complete" and receipt["ticket"] == record["key"].raw[72:96]
    stored = size > 0 and digest != bytes(32)
    journal.need(disposition != 0, "an absent closure")
    if disposition == journal.SUCCESS:
        journal.need(own and record["outcome"] == 1, "a success without a successful completion")
        journal.need(stored, "a success without its output")
    else:
        # Only the report of a failed command is kept beside a failure.
        report = own and record["outcome"] == 2 and disposition == 2 and stored
        journal.need(report or (size == 0 and digest == bytes(32)), "output on an unsuccessful closure")
    journal.need((disposition == 2) == failed, "the failure of a closure")


def replay(journal, identity, records):
    """The tickets live after the decoded records of a run without recovery, as
    {ticket bytes: (issued key, dispatched)}, empty once the run has ended.
    Raises journal.Bad for a history such a run never writes."""
    live, highest, ended = {}, 0, False
    run = RUN_ID.to_bytes(8, "little")
    journal.need(identity[:8] == run, "the header names another run")
    for record in records:
        op, key = record["op"], record["key"]
        journal.need(not ended, "a record after the terminal one")
        journal.need(record["identity"] == identity, "a record of another identity")
        journal.need(op in ("reserve", "dispatch", "progress", "poll", "complete"), "operation " + op)
        journal.need((op == "complete") == (record["outcome"] != 0), "the outcome of " + op)
        journal.need(record["reason"] == 0, "a stop reason on " + op)
        journal.need(op not in ("reserve", "poll") or key.raw == bytes(104), op + " names a key")
        journal.need(op == "complete" or not record["closed"], op + " closes a ticket")
        journal.need(op == "reserve" or not record["issued"], op + " issues a ticket")
        if op == "dispatch":
            held = live.get(key.raw[72:96])
            journal.need(held is not None and held[0].raw == key.raw, "dispatch of a key that was not issued")
            journal.need(not held[1], "dispatched twice")
            live[key.raw[72:96]] = (held[0], True)
        if op == "complete":
            held = live.get(key.raw[72:96])
            journal.need(held is not None and held[0].raw == key.raw and held[1], "completion of a key not dispatched")
            journal.need(any(c["ticket"] == key.raw[72:96] for c in record["closed"]), "completion without its closure")
        for receipt in record["closed"]:
            held = live.pop(receipt["ticket"], None)
            journal.need(held is not None and held[0].attempt == receipt["attempt"], "closure of another attempt")
            closure_problem(journal, record, receipt)
        for issued in record["issued"]:
            ticket = issued.raw[72:96]
            journal.need(issued.raw[:72] == identity and ticket[:8] == run, "a key of another run")
            journal.need(ticket not in live, "a live ticket is issued again")
            journal.need(issued.attempt > highest, "a stale attempt")
            highest = issued.attempt
            live[ticket] = (issued, False)
        if record["cause"] != journal.CAUSE_NONE:
            live.clear()
            ended = True
    return live


# odin/flowcore/types.odin, the item limits of odin/runstate/dynamic.odin and
# the causes a failed closure may name in odin/runstore/image.odin.
MAX_STEPS, MAX_CONCURRENCY, MAX_JOINED_BYTES = 128, 2, 196_633
SERIAL_ITEMS, DYNAMIC_ITEMS = 8, 254
FAILURE_CAUSES = (2, 4, 5, 9, 10)


def number(data):
    return int.from_bytes(data, "little")


def canonical(journal, image):
    """The fields of one image that the decoder and replay() leave unread, under
    the rules of odin/runstore/image.odin. `image` has passed bound_records().
    Raises journal.Bad."""
    identity = bytes(image[12:84])
    limit, dynamic = number(image[84:88]), number(image[8:10]) == 5
    items = DYNAMIC_ITEMS if dynamic else SERIAL_ITEMS

    def key(raw, revision):
        serial, step, wave, item = (number(raw[at:at + 4]) for at in (80, 84, 88, 92))
        journal.need(raw[:72] == identity and raw[72:80] == identity[:8], "key identity")
        journal.need(1 <= serial <= limit, "key serial")
        journal.need(step < MAX_STEPS, "key step")
        journal.need(1 <= number(raw[96:104]) <= 2 * (revision - 1), "key attempt")
        journal.need((wave == 0 and item == 0) or (0 < wave < serial and item < items), "key wave and item")
        return serial, number(raw[96:104])

    def output(size, digest):
        journal.need(size <= MAX_JOINED_BYTES and (size > 0 or not any(digest)), "output reference")

    for at in range(journal.HEADER_BYTES, len(image) - journal.SEAL_BYTES, journal.FRAME_BYTES):
        body = bytes(image[at + 14:at + 1056])
        op, revision = body[96], number(body[80:88])
        issued, closed = number(body[411:415]), number(body[571:575])
        journal.need(not any(body[203 + 104 * issued:411]), "an unused issued slot")
        journal.need(not any(body[415 + 78 * closed:571]), "an unused closed slot")
        for i in range(issued):
            key(body[203 + 104 * i:307 + 104 * i], revision)
        if any(body[97:201]):
            key(body[97:201], revision)
        for i in range(closed):
            slot = body[415 + 78 * i:493 + 78 * i]
            key(identity + slot[:32], revision)
            journal.need(1 <= slot[40] <= 4, "closure disposition")
            output(number(slot[41:45]), slot[45:77])
            journal.need(slot[77] in FAILURE_CAUSES if slot[40] == 2 else slot[77] == 0, "closure failure")

        journal.need(body[575] <= 1, "route flag")
        if body[575] == 0:
            journal.need(not any(body[576:597]), "an unused route slot")
        else:
            journal.need(op == 3 and body[201] == 1, "a route without a success")
            kind = body[576]
            following, worker, join, count, at_once = (number(body[i:i + 4]) for i in range(577, 597, 4))
            if kind == 0:
                journal.need(not any(body[577:597]), "a sink route")
            elif kind == 1:
                journal.need(following < MAX_STEPS and not any(body[581:597]), "a local route")
            else:
                journal.need(kind == 2 and following == 0 and worker < MAX_STEPS and join < MAX_STEPS and
                             count <= items and 1 <= at_once <= MAX_CONCURRENCY and
                             (dynamic or 0 < count and at_once <= count), "a fan-out route")

        end = body[597:1042]
        cause = end[80]
        if cause == journal.CAUSE_NONE:
            journal.need(not any(end), "an absent terminal")
            continue
        journal.need(cause <= 10, "terminal cause")
        uncertain = number(end[441:445])
        journal.need(uncertain <= 2 and not any(end[233 + 104 * uncertain:441]), "an unused uncertain slot")
        journal.need(end[:72] == identity and number(end[72:80]) == revision, "terminal identity and revision")
        used, highest = number(end[185:189]), number(end[189:197])
        journal.need(used <= limit and highest <= 2 * (revision - 1), "terminal counts")
        size, digest, decisive = number(end[197:201]), end[201:233], end[81:185]
        output(size, digest)
        if cause == journal.CAUSE_SUCCEEDED:
            journal.need(size > 0 and any(digest), "success without a sink")
            journal.need(any(decisive) and uncertain == 0, "success without a decisive key")
        else:
            journal.need(not any(end[197:233]), "a sink on an unsuccessful end")
        named = [decisive] if any(decisive) else []
        for raw in named + [end[233 + 104 * i:337 + 104 * i] for i in range(uncertain)]:
            serial, attempt = key(raw, revision)
            journal.need(attempt <= highest and serial <= used, "a terminal key beyond its counts")


def stored(journal, image):
    """The records of one image the store would open, and its live tickets."""
    identity, records = bound_records(journal, image)
    live = replay(journal, identity, records)
    canonical(journal, image)
    return records, live


def outstanding(journal, image):
    """The (run, serial, step, wave, item) of every ticket that one image holds
    dispatched and not closed, empty once it is terminal. None for bytes that
    are not one whole sealed journal of a history without recovery."""
    try:
        _, live = stored(journal, image)
    except journal.Bad:
        return None
    return {(int.from_bytes(k.raw[72:80], "little"), k.serial, k.step, k.wave, k.item)
            for k, dispatched in live.values() if dispatched}


def observe_dispatched(h, child, want, seconds=None):
    """True once one selected image of the run holds exactly the tickets `want`
    dispatched while the child lives. False when the child has exited or the
    time is up."""
    journal = journal_decoder()
    deadline = time.monotonic() + (OBSERVE_SECONDS if seconds is None else seconds)
    while child.poll() is None:
        try:
            # One read of one file: a publication replaces it by name.
            image = (h.store / RUN_JOURNAL).read_bytes()
            bound = (h.store / HOST_BINDING).stat().st_size > 0
        except OSError:
            image, bound = b"", False
        if bound and outstanding(journal, image) == want and child.poll() is None:
            return True
        if time.monotonic() >= deadline:
            break
        time.sleep(0.05)
    return False


# ---------------------------------------------------------------- surfaces

def case_gate_stop(driver, scratch, how):
    """A passed or unreadable deadline or a cancel marker ends a repeatable
    dispatched command without a grant. Another directory is still refused. The
    driver's scripted clock decides, so no run can expire before the cut."""
    h = Home(driver, scratch, "gate_" + how)
    plan = h.plan(h.recorder("say", "done", output="stdout", repeatable=True))
    crashed(h, "after_dispatch:2", plan)
    env = None
    evidence = h.root / "clock"
    if how == "cancel":
        marker = h.store / "h-0000000000000007" / "cancel"
        marker.touch()
        marker.chmod(0o600)
    else:
        stored = h.snapshot()
        denied = h.call("resume")
        expect(denied.returncode == 1 and "denied" in denied.stderr and h.snapshot() == stored,
               how + " in native time still needs the grant " + describe(denied))
        env = {"RH_FAKE_NOW": "exact" if how == "deadline" else "lost", "RH_FAKE_STRICT": "immediate",
               "RH_FAKE_EVIDENCE": str(evidence), "RH_STORE": str(h.store), "RH_RUN_ID": "7"}
    other = h.root / "other"
    other.mkdir()
    stored = h.snapshot()
    denied = h.call("resume", "--commands", str(other), "--authorize-launch", env=env)
    expect(denied.returncode == 1 and "denied" in denied.stderr and h.snapshot() == stored,
           how + " another directory is refused without a change " + describe(denied))
    done = h.call("resume", env=env)
    expect(cause(done) == ("cancelled" if how == "cancel" else "timeout") and not h.starts(),
           how + " stops without a grant " + describe(done))
    if env:
        mode = env["RH_FAKE_NOW"] + " 7 "
        lines = evidence.read_text().splitlines() if evidence.exists() else []
        expect(any(line.startswith(mode) for line in lines), how + " used the scripted clock %r" % lines[:3])
    if how == "lost":
        expect(len(view(done).get("terminal", {}).get("uncertain", [])) == 1,
               how + " keeps the command uncertain " + describe(done))


def case_surfaces(noko, scratch):
    """Every other CLI surface refuses a command plan: no run and no start."""
    h = Home(noko, scratch, "surfaces")
    plan = h.plan(h.recorder("say", "x", output="stdout"))
    (h.work / "agent").mkdir(mode=0o700)
    agent = ["--authorize-launch", "--claude", "/usr/bin/true", "--workdir", str(h.work), "--home", str(h.work / "agent"),
             "--model", "fixture-model"]
    store = ["--store", str(h.store), "--run-id", "9"]

    def call(args, fds=()):
        env = h.env(None)
        if fds:
            fd_env(env, fds)
        return subprocess.run([noko, *args], env=env, cwd=h.root, capture_output=True, text=True, pass_fds=fds,
                              timeout=TIMEOUT, stdin=subprocess.DEVNULL)

    def refused(args, code, word, what):
        done = call(args)
        expect(done.returncode == code and word in done.stderr, what + " " + describe(done))
        expect(not any(p.name != "owner.lock" for p in h.store.iterdir()) and not h.starts(), what + " creates nothing")

    refused(["workflow", "run", plan], 1, "denied", "standalone")
    refused(["workflow", "run", *agent, plan], 1, "denied", "standalone with an agent grant")
    refused(["workflow", "run", "--file", plan], 1, "Admission Denied Command", "standalone --file")
    refused(["workflow", "run", *h.grant(), plan], 2, "usage", "standalone --commands")
    for name, flags in (("monitored", ["--stall-seconds", "60", "--max-replacements", "1"]),
                        ("prompt", ["--stall-seconds", "60", "--max-replacements", "1", "--prompt-limit", "2",
                                    "--retry-step-ceiling", "4", "--max-steps", "4", "--deadline-ms", "600000"])):
        refused(["workflow", "run", *store, *h.grant(), *flags, plan], 2, "usage", name + " with --commands")
        refused(["workflow", "run", *store, *agent, *flags, plan], 1, "denied", name + " with an agent grant")
    refused(["workflow", "run", *store, "--durable-window", *h.grant(), plan], 2, "usage", "window with --commands")
    refused(["workflow", "run", *store, "--durable-window", *agent, plan], 1, "denied", "window")
    refused(["workflow", "run", *store, "--pause-uncertain", plan], 1, "denied", "--pause-uncertain")
    refused(["workflow", "review-run", "--verify", "s", "--review", "s", "--repair", "s", "--accept", "s",
             "--authorize-launch", "--review-driver", "/usr/bin/true", "--workdir", str(h.work),
             "--home", str(h.root / "home"), plan], 1, "Admission Denied Command", "review run")

    # Catalog start, call-step and event start run stored catalog snapshots
    # only, and the catalog takes no command plan.
    for part in ("config", "project"):
        (h.root / part).mkdir(mode=0o700)
    plain = '{"format":"noko-local-v1","id":"q","entryStepId":"s","nodes":[{"id":"n","kind":"literal","text":"q"}],"steps":[{"id":"s","nodeId":"n"}],"transitions":[]}'
    for name, text in (("q.json", plain), ("t.json", Path(plan).read_text())):
        (h.root / "project" / name).write_text(text)
        (h.root / "project" / name).chmod(0o600)
    with fixture_fds(h.root) as fds:
        def catalog(*args):
            return call(["workflow", "catalog", *args], fds)

        expect(catalog("init").returncode == 0, "the catalog is created")
        control = catalog("import", "q", "q.json", "--request", "1" * 32, "--reason", "control")
        expect(control.returncode == 0, "a plain plan is imported " + describe(control))
        before = catalog("list").stdout
        done = catalog("import", "t", "t.json", "--request", "2" * 32, "--reason", "command")
        expect(done.returncode == 1 and "Invalid_Input" in done.stderr and catalog("list").stdout == before,
               "the catalog refuses a command plan " + describe(done))

    done = h.run(plan)
    expect(cause(done) == "succeeded" and len(h.starts()) == 1, "the source run " + describe(done))
    stored = h.snapshot()
    rerun = ["workflow", "rerun", "--store", str(h.store), "--run-id", "8", "--from-run", "7", "--from-step", "c0"]
    # Rerun admits its source without the command capability and reports that
    # source as unreadable (rerun_selection select_run).
    for args, code, word in ((rerun, 1, "bad_result"), ([*rerun, *h.grant()], 2, "usage")):
        answer = call(args)
        expect(answer.returncode == code and word in answer.stderr and h.snapshot() == stored and len(h.starts()) == 1,
               "rerun from a command run " + describe(answer))


def case_maintenance(noko, driver, scratch):
    """Reconcile keeps command runs protected and still settles a later plain run."""
    h = Home(driver, scratch, "maintenance")
    profile = h.root / "profiles"
    profile.mkdir(mode=0o700)
    where = ["--profile-dir", str(profile), "--profile", "main"]

    def call(*args):
        return subprocess.run([noko, *args], env=h.env(None), cwd=h.root, capture_output=True, text=True,
                              timeout=TIMEOUT, stdin=subprocess.DEVNULL)

    expect(call("config", "init", *where).returncode == 0, "the profile is created")
    store = profile / "main" / "runs"
    if not store.exists():
        store.mkdir(mode=0o700)
    plain = h.root / "plain.json"
    plain.write_text('{"format":"noko-plan-1","id":"t","entryStepId":"s","nodes":[{"id":"s","kind":"literal","text":"hi"}],"steps":[{"id":"s","nodeId":"s"}]}')
    command = h.plan(h.recorder("say", "x", output="stdout"))

    def producer(run_id, grant, plan, point, limit):
        argv = [h.binary, "run", "--store", str(store), "--run-id", run_id, *grant, *limit, plan]
        return subprocess.run(argv, env=h.env({"RH_CRASH_POINT": point} if point else None), cwd=h.root,
                              capture_output=True, text=True, timeout=TIMEOUT, stdin=subprocess.DEVNULL)

    # noko reads the real clock here. Runs 1 and 3 must expire before the
    # reconcile, run 2 must finish.
    later = ["--deadline-ms", "20000"]
    for run_id, grant, plan, point, limit in (("1", h.grant(), command, "after_dispatch:2", later),
                                              ("2", h.grant(), command, None, []),
                                              ("3", [], str(plain), "after_create", later)):
        done = producer(run_id, grant, plan, point, limit)
        expect(done.returncode == (42 if point else 0), "producer %s %s" % (run_id, describe(done)))
    expired = time.monotonic() + 20.5
    while time.monotonic() < expired:
        time.sleep(0.1)

    def command_files():
        return {str(p.relative_to(store)): p.read_bytes() for name in ("%016x" % 1, "%016x" % 2)
                for d in (name, "h-" + name) for p in sorted((store / d).rglob("*"))
                if p.is_file() and p.name != "owner.lock"}

    def rows(applied, reason):
        return {"sessions": [{"sessionId": "1", "applied": False, "reason": "protected"},
                             {"sessionId": "2", "applied": False, "reason": "protected"},
                             {"sessionId": "3", "applied": applied, "reason": reason}]}

    before = command_files()
    for extra, want in (([], rows(False, "candidate")), (["--apply"], rows(True, "reconciled")),
                        (["--apply"], rows(False, "protected"))):
        done = call("session", "reconcile", *where, "--abandoned-after-hours", "0", *extra)
        expect(done.returncode == 0 and view(done) == want, "reconcile %s %s" % (extra, describe(done)))
    expect(command_files() == before and len(h.starts()) == 1, "the command runs are untouched")


def noko_cases(noko, driver, scratch):
    for case in (lambda: case_surfaces(noko, scratch), lambda: case_maintenance(noko, driver, scratch)):
        case()


# ---------------------------------------------------------------- records

def restore(files, store):
    for entry in files:
        path = store / entry["path"]
        if entry["dir"]:
            path.mkdir(exist_ok=True)
        else:
            path.write_bytes(base64.b64decode(entry["data"]))
    for entry in sorted(files, key=lambda e: -len(e["path"])):
        os.chmod(store / entry["path"], int(entry["mode"], 8))


def capture_store(store):
    out = []
    for path in sorted(store.rglob("*")):
        out.append({"path": str(path.relative_to(store)), "mode": oct(path.stat().st_mode & 0o777),
                    "dir": path.is_dir(), "data": None if path.is_dir() else base64.b64encode(path.read_bytes()).decode()})
    return out


def fixtures(driver, scratch):
    """Writes the three command stores this binary produces."""
    cases = {}
    for name, command, point in (
            ("finished", {"argv": ["/bin/cat"], "output": "stdout"}, None),
            ("failed", {"argv": ["/bin/sh", "-c", "echo out; exit 3"], "output": "stdout"}, None),
            ("dispatched", {"argv": ["/bin/cat"], "output": "stdout"}, "after_dispatch:2")):
        h = Home(driver, scratch, "fixture_" + name)
        h.work = Path("/")
        plan = h.plan(command)
        done = h.run(plan, env={"RH_CRASH_POINT": point} if point else None)
        expect(done.returncode == (42 if point else 1 if name == "failed" else 0), name + " fixture run " + describe(done))
        files = capture_store(h.store)
        status = h.call("status")
        resume = h.call("resume")
        cases[name] = {"source": Path(plan).read_text(), "files": files,
                       "status": [status.returncode, status.stdout, status.stderr],
                       "resume": [resume.returncode, resume.stdout, resume.stderr]}
    FIXTURES.mkdir(exist_ok=True)
    (FIXTURES / "command-stores.json").write_text(json.dumps({"runId": "7", "cases": cases}, indent=1) + "\n")


def decisions(text):
    """What a resume decided, without the time dependent revision digest."""
    v = json.loads(text) if text else {}
    return (v.get("terminal"), [(r["key"], r["disposition"], r["failure"], r["output"]) for r in v.get("receipts", [])])


def stored_runs(driver, scratch, label, old):
    data = json.loads((FIXTURES / (label + "-stores.json")).read_text())
    for name, case in data["cases"].items():
        h = Home(driver, scratch, "%s_%s" % (label, name))
        restore(case["files"], h.store)
        status = h.call("status")
        expect([status.returncode, status.stdout, status.stderr] == case["status"],
               "%s %s: status bytes are unchanged %s" % (label, name, describe(status)))
        grant = []
        if label == "legacy" and '"agent"' in case["source"]:
            grant = data["grant"]
        unfinished = view(status).get("terminal") is None
        resume = h.call("resume", *grant)
        if not unfinished:
            expect(resume.returncode == case["resume"][0] and decisions(resume.stdout) == decisions(case["resume"][1]),
                   "%s %s: resume decides as stored %s" % (label, name, describe(resume)))
        elif label == "legacy":
            # The deadline of a stored run has passed and depends on the boot
            # clock, so the base binary decides the same store now.
            b = Home(old, scratch, "base_%s" % name)
            restore(case["files"], b.store)
            before = b.call("resume", *grant)
            expect(resume.returncode == before.returncode and decisions(resume.stdout) == decisions(before.stdout),
                   "%s %s: resume decides as the base binary %s / %s" % (label, name, describe(resume), describe(before)))
        else:
            now, then = decisions(resume.stdout), decisions(case["resume"][1])
            expect(resume.returncode != 0 and now[1] == then[1] and (now[0] or {}).get("uncertain") == then[0]["uncertain"],
                   "%s %s: the dispatched command stays uncertain %s" % (label, name, describe(resume)))
        if label == "legacy":
            definition = view(status).get("definition")
            expect(definition == hashlib.sha256(case["source"].encode()).hexdigest(), name + " keeps its revision")


def base_binary(scratch):
    """The driver of the commit before command steps. Unavailable means failed."""
    work = Path(tempfile.mkdtemp(prefix="base.", dir=scratch))
    archive = subprocess.run(["git", "-C", str(ROOT), "archive", BASE_COMMIT, "odin"],
                             capture_output=True, timeout=TIMEOUT)
    if archive.returncode != 0:
        raise RuntimeError("the base commit is unavailable: %r" % archive.stderr)
    with tarfile.open(fileobj=io.BytesIO(archive.stdout)) as tar:
        tar.extractall(work, filter="data")
    (work / "vendor").symlink_to(ROOT / "vendor")
    out = work / "driver"
    built = subprocess.run(["odin", "build", str(work / "odin/runhost/tests/driver"), *check_modes.plain(), "-define:RUNHOST_DRIVER=true",
                            "-out:" + str(out)], capture_output=True, text=True, timeout=TIMEOUT, cwd=work)
    if built.returncode != 0:
        raise RuntimeError("the base driver does not build: " + built.stderr[-800:])
    return str(out)


def records(driver, scratch):
    old = base_binary(scratch)
    stored_runs(driver, scratch, "legacy", old)
    stored_runs(driver, scratch, "command", old)
    h = Home(old, scratch, "old_plan")
    plan = h.plan({"argv": ["/bin/cat"], "output": "stdout"})
    done = h.run(plan, grant=[])
    expect(done.returncode == 1 and "invalid_plan" in done.stderr, "the base binary refuses a new plan " + describe(done))
    data = json.loads((FIXTURES / "command-stores.json").read_text())
    for name, case in data["cases"].items():
        h = Home(old, scratch, "old_" + name)
        restore(case["files"], h.store)
        before = h.snapshot()
        for verb in ("status", "resume", "cancel"):
            done = h.call(verb)
            expect(done.returncode == 1 and "unsupported_validate" in done.stderr,
                   "the base binary refuses the %s store on %s %s" % (name, verb, describe(done)))
        expect(h.snapshot() == before, "the base binary leaves the %s store unchanged" % name)


def one_case(name, binary, scratch):
    """One named group, for the mutation controls."""
    if name == "guard":
        guard_cases(binary, Path(tempfile.mkdtemp(prefix="guard.", dir=scratch)))
    elif name == "sigkill":
        case_stopping(binary, scratch, "sigkill")
    elif name == "change_observation_bounds":
        case_change_observation_bounds(binary, scratch)
    elif name == "change_observation_files":
        case_change_observation_files(binary, scratch)
    elif name == "change_observation_refusals":
        case_change_observation_refusals(binary, scratch)
    elif name == "change_observation_dispositions":
        case_change_observation_dispositions(binary, scratch)
    elif name == "change_observation_stat_faults":
        case_change_observation_stat_faults(binary, scratch)
    elif name == "change_observation_sources":
        case_change_observation_sources(binary, scratch)
    elif name == "change_observation_recovery":
        case_change_observation_recovery(binary, scratch)
    elif name == "change_observation_retry":
        case_change_observation_retry(binary, scratch)
    elif name == "change_observation_stop":
        case_change_observation_stop(binary, scratch)
    elif name == "change_observation_order":
        case_change_observation_order(binary, scratch)
    elif name == "change_observation_overflow":
        case_change_observation_overflow(binary, scratch)
    elif name == "change_observation_budgets":
        case_change_observation_budgets(binary, scratch)
    elif name == "refusals":
        case_refusals(binary, scratch)
    else:
        case_crash(binary, scratch, "after_dispatch:2", name == "crash_repeatable")


def main():
    if len(sys.argv) == 5 and sys.argv[1] == "case":
        mode = "case " + sys.argv[2]
        binary, scratch = str(Path(sys.argv[3]).resolve()), Path(sys.argv[4]).resolve()
        scratch.mkdir(parents=True, exist_ok=True)
        one_case(sys.argv[2], binary, scratch)
    elif len(sys.argv) == 5 and sys.argv[1] == "noko":
        mode = "noko"
        noko, driver, scratch = (str(Path(a).resolve()) for a in sys.argv[2:])
        scratch = Path(scratch)
        scratch.mkdir(parents=True, exist_ok=True)
        noko_cases(noko, driver, scratch)
    elif len(sys.argv) == 4 and sys.argv[1] in ("pure", "records", "process", "fixtures"):
        mode, binary, scratch = sys.argv[1], str(Path(sys.argv[2]).resolve()), Path(sys.argv[3]).resolve()
        scratch.mkdir(parents=True, exist_ok=True)
        {"pure": pure, "records": records, "process": process, "fixtures": fixtures}[mode](binary, scratch)
    else:
        sys.exit(__doc__)
    print("command_steps %s: %d checks, %d failures" % (mode, checks, len(failures)))
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
