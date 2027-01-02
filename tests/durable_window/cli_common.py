"""Shared helpers of the durable window CLI acceptance (cli_check.py, fault_check.py).

Everything here is offline. Agent workers are fake_worker.py installed as an
executable named `claude` inside a private case directory and reached through a
real launch grant on the production argv. Every case owns a private store, a
private workdir, a private home and a private record directory under one work
root. The work root is TMPDIR when it names a directory, else the Raven run
directory, else <checkout>/.raven. No network, no credential, no user data.

Evidence rules
  * Concurrency, refill, order and no-repeat claims come from the fixture's own
    ledger and exclusive marker files, never from sleeps. A bounded poll only
    waits for a named observable.
  * Sink bytes are read back from the store blob that the terminal reference
    names. The expected array is built here by an independent encoder.
  * Every case must leave no fixture process. A final scan of the process table
    for the work root is part of the verdict.
"""
import hashlib
import json
import os
import re
import signal
import subprocess
import sys
import tempfile
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
FAKE_SOURCE = (HERE / "fake_worker.py").read_text()
BASE_ENV = {"PATH": "/usr/bin:/bin"}
MODEL = "fixture-window"
OTHER_MODEL = "fixture-window-other"
WINDOW_FLAG = "--durable-window"
MAX_ITEMS = 254
MAX_TEXT = 4096
JOIN_CEILING = 196633
MAX_SOURCE = 1 << 20
SOURCE_AND_JOIN = 2
RUN_TIMEOUT = 300
POLL_SECONDS = 0.01
USAGE_EXIT = 2
FAIL_EXIT = 1
CANCEL_EXIT = 130
TIMEOUT_EXIT = 124
CRASH_EXIT = 42


class Tally:
    def __init__(self):
        self.checked = 0
        self.failures = []

    def check(self, cond, what):
        self.checked += 1
        if not cond:
            self.failures.append(what)
            print(f"FAIL: {what}", flush=True)

    def expect(self, mode, what, got, want):
        self.check(got == want, f"[{mode}] {what}: got {got!r} want {want!r}")

    def finish(self):
        print(f"checked={self.checked} failures={len(self.failures)}", flush=True)
        return 1 if self.failures else 0


T = Tally()
check = T.check
expect = T.expect
WORK = None
LIVE = []
KILLED_ORPHANS = 0


def work_root(prefix):
    """Creates the private work root for this run and returns its real path."""
    global WORK
    tmp = os.environ.get("TMPDIR")
    base = None
    if tmp and os.path.isabs(tmp) and os.path.isdir(tmp):
        base = Path(os.path.realpath(tmp))
    else:
        sys.path.insert(0, str(ROOT / "odin/runhost"))  # scratch.py only, read for the Raven run directory
        try:
            from scratch import active_run  # noqa: WPS433
            base = active_run()
        except (ImportError, ValueError):
            base = None
        if base is None:
            base = (ROOT / ".raven").resolve(strict=True)
    WORK = Path(os.path.realpath(tempfile.mkdtemp(prefix=prefix, dir=base)))
    os.chmod(WORK, 0o700)
    return WORK


def parse_binaries(argv, count, usage):
    if len(argv) != count or not any(argv) or not all(os.path.isabs(a) and os.path.isfile(a) for a in argv if a):
        sys.exit(usage)
    return argv


# --- independent encoder of the join array ---------------------------------

def enc(text):
    out = ['"']
    for ch in text:
        if ch == '"':
            out.append('\\"')
        elif ch == "\\":
            out.append("\\\\")
        elif ord(ch) < 0x20:
            out.append("\\u%04x" % ord(ch))
        else:
            out.append(ch)
    out.append('"')
    return "".join(out)


def array_text(texts):
    """The compact JSON array the join receives and the sink holds. No LF."""
    return "[" + ",".join(enc(t) for t in texts) + "]"


def array_bytes(texts):
    return array_text(texts).encode("utf-8")


def fixture_text(body):
    exe = sys.executable
    plain = len(exe) < 100 and not any(ch.isspace() for ch in exe)
    if plain:
        return f"#!{exe}\n{body}"
    if any(ch in exe for ch in '"\\$`\n'):
        raise SystemExit("interpreter path cannot be quoted safely for the fixture header")
    return f'#!/bin/sh\n"exec" "{exe}" "$0" "$@"\n{body}'


# --- plans --------------------------------------------------------------------

def plan(items, conc=2, worker="pass", join="pass", params=None, fmt="noko-plan-1", window=True, extra_decl=None):
    decl = {"items": items, "concurrency": conc}
    if window is not None:
        decl["window"] = window
    decl.update(extra_decl or {})
    doc = {
        "format": fmt, "id": "demo", "entryStepId": "start",
        "nodes": [{"id": "seed", "kind": "literal", "text": "go"}, {"id": "w", "kind": worker}, {"id": "j", "kind": join}],
        "steps": [{"id": "start", "nodeId": "seed"}, {"id": "each", "nodeId": "w"}, {"id": "end", "nodeId": "j"}],
        "transitions": [{"fromStepId": "start", "target": {"kind": "fanout", "targetStepId": "each", "joinStepId": "end", "fanoutDecl": decl}}],
    }
    if params:
        doc["parameters"] = params
    return json.dumps(doc, ensure_ascii=False, separators=(",", ":"))


def tokens(n):
    return [f"item{k} @@{k}@@" for k in range(n)]


def padded_item(k, size):
    """An operand of exactly `size` UTF-8 bytes that still carries its token."""
    head = f"@@{k}@@"
    room = size - len(head.encode())
    return head + "é" * (room // 2) + "x" * (room % 2)


ESCAPES = ["日本語", 'say "hi"', "tab\there", "back\\slash", "new\nline", "emoji \U0001F600", "same", "same", "plain", "é"]


def escaped_replies(n):
    return [ESCAPES[k % len(ESCAPES)] + f" #{k}" if k % 7 == 5 else ESCAPES[k % len(ESCAPES)] for k in range(n)]


# --- cases ---------------------------------------------------------------------

def tree_state(path):
    out = {}
    for p in sorted(Path(path).rglob("*")):
        rel = str(p.relative_to(path))
        if p.is_symlink():
            out[rel] = "link"
        elif p.is_file():
            out[rel] = hashlib.sha256(p.read_bytes()).hexdigest()
        else:
            out[rel] = "dir"
    return out


class Case:
    n = 0

    def __init__(self, label, mode, bin_path, env_extra=None):
        Case.n += 1
        self.rid = Case.n
        self.mode = mode
        self.bin = bin_path
        self.env = {**BASE_ENV, **(env_extra or {})}
        self.dir = WORK / f"case{Case.n}-{label}-{mode}"
        self.dir.mkdir()
        os.chmod(self.dir, 0o700)
        self.rec = self.dir / "record"
        self.wd = self.dir / "wd"
        self.home = self.dir / "home"
        self.store = self.dir / "store"
        for d in (self.rec, self.wd, self.home, self.store):
            d.mkdir(mode=0o700)
            os.chmod(d, 0o700)
        self.exe = self.install("bin")
        self.file = self.dir / "plan.json"

    def install(self, name):
        bindir = self.dir / name
        bindir.mkdir()
        exe = bindir / "claude"
        exe.write_text(fixture_text(FAKE_SOURCE.replace("__RECORD__", str(self.rec))))
        exe.chmod(0o755)
        return exe

    # control of the fixture
    def control(self, hold=None, fail=None, reply=None, join_hold=None, join_reply=None):
        doc = {"hold": {str(k): v for k, v in (hold or {}).items()}, "fail": list(fail or []),
               "reply": {str(k): v for k, v in (reply or {}).items()}}
        if join_hold:
            doc["join_hold"] = join_hold
        if join_reply:
            doc["join_reply"] = join_reply
        (self.rec / "control.json").write_text(json.dumps(doc, ensure_ascii=False))

    def release(self, k):
        (self.rec / f"release-{k}").write_text("")

    def release_all(self, n):
        for k in list(range(n)) + ["join"]:
            self.release(k)

    # argv of the production CLI
    def grant(self, exe=None, workdir=None, home=None, model=None):
        return ["--authorize-launch", "--claude", str(exe or self.exe), "--workdir", str(workdir or self.wd),
                "--home", str(home or self.home), "--model", model or MODEL]

    def base(self, verb):
        return ["workflow", verb, "--store", str(self.store), "--run-id", str(self.rid)]

    def run_argv(self, grant=True, extra=(), flag=True):
        return [*self.base("run"), *([WINDOW_FLAG] if flag else []), *(self.grant() if grant else []), *extra, str(self.file)]

    def resume_argv(self, grant=True, flag=True, **over):
        return [*self.base("resume"), *([WINDOW_FLAG] if flag else []), *(self.grant(**over) if grant else [])]

    def status_argv(self):
        return self.base("status")

    def cancel_argv(self):
        return self.base("cancel")

    # execution
    def noko(self, argv, env_extra=None, timeout=RUN_TIMEOUT):
        env = {**self.env, **(env_extra or {})}
        try:
            r = subprocess.run([self.bin, *argv], capture_output=True, env=env, timeout=timeout)
        except subprocess.TimeoutExpired:
            check(False, f"[{self.mode}] {self.dir.name}: noko {argv[1]} timed out")
            return -999, b"", b"timeout"
        return r.returncode, r.stdout, r.stderr

    def spawn(self, argv, env_extra=None):
        env = {**self.env, **(env_extra or {})}
        p = subprocess.Popen([self.bin, *argv], stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env, start_new_session=True)
        LIVE.append(p)
        return p

    def write_plan(self, source):
        self.file.write_text(source, encoding="utf-8")

    # evidence
    def events(self):
        path = self.rec / "ledger.log"
        if not path.exists():
            return []
        return [line.split() for line in path.read_text().splitlines() if line.strip()]

    def pids(self):
        out = []
        for e in self.events():
            if e[0] in ("start", "finish"):
                out.append(int(e[2]))
            elif e[0] == "join":
                out.append(int(e[1]))
        return out

    def prompt(self, k):
        path = self.rec / f"prompt-{k}"
        return path.read_bytes() if path.exists() else None

    def state(self):
        return tree_state(self.dir)

    def store_state(self):
        return tree_state(self.store)

    def survivors(self):
        """Fixture pids that run now: every process whose running file or script is one of this
        case's installed executables. A child forked just before a crash has no ledger line
        yet, so the process table is the evidence, never the ledger. Raises when the table
        cannot be read in full."""
        return scan_case_pids(self.dir)

    def kill_orphans(self):
        """Kills fixture children that outlived a crashed noko. Returns how many. Each pid is
        revalidated as a worker of this case immediately before the signal."""
        global KILLED_ORPHANS
        n = 0
        for p in self.survivors():
            if not alive_here(p, self.dir):
                continue
            try:
                os.kill(p, signal.SIGKILL)
                n += 1
            except ProcessLookupError:
                pass
        KILLED_ORPHANS += n
        deadline = time.monotonic() + 15
        while time.monotonic() < deadline and self.survivors():
            time.sleep(POLL_SECONDS)
        return n


PS = "/bin/ps"
WORKER_INTERPRETER = re.compile(r"(?:.*/)?(?:[Pp]ython[0-9.]*|sh|bash)")


def ps_table():
    """[(pid, command)] of every process. Fails closed: a failed, empty or truncated listing
    (this process missing from it) raises and never reads as 'no process'."""
    try:
        r = subprocess.run([PS, "-axww", "-o", "pid=,command="], capture_output=True, text=True, timeout=60)
    except (OSError, subprocess.SubprocessError) as exc:
        raise RuntimeError(f"process table unavailable: {exc!r}")
    if r.returncode != 0:
        raise RuntimeError(f"process table unavailable: ps exited {r.returncode}")
    rows = []
    for line in r.stdout.splitlines():
        parts = line.strip().split(None, 1)
        if len(parts) == 2 and parts[0].isdigit():
            rows.append((int(parts[0]), parts[1]))
    if os.getpid() not in {pid for pid, _ in rows}:
        raise RuntimeError("process table incomplete: this process is missing")
    return rows


def case_executables(case_dir):
    return [str(Path(case_dir) / d / "claude") for d in ("bin", "bin-other")]


def is_case_worker(command, case_dir):
    """True when command runs an installed executable of the case as its file or script: the
    path stands at an argv boundary (start, or right after the interpreter) and ends at the
    end or a space. Mentions in other positions and sibling paths never match."""
    for exe in case_executables(case_dir):
        start = command.find(exe)
        while start != -1:
            end = start + len(exe)
            if end == len(command) or command[end] == " ":
                prefix = command[:start]
                if prefix == "":
                    return True
                if prefix.endswith(" ") and (prefix[:-1] == sys.executable or WORKER_INTERPRETER.fullmatch(prefix[:-1])):
                    return True
            start = command.find(exe, start + 1)
    return False


def scan_case_pids(case_dir):
    """Pids of running workers of this case, from one complete process table."""
    mine = {os.getpid(), os.getppid()}
    return sorted(pid for pid, command in ps_table() if pid not in mine and is_case_worker(command, case_dir))


def alive_here(pid, case_dir):
    """True when pid is a running worker of this case. Pid reuse is excluded by the command line."""
    return any(p == pid and is_case_worker(command, case_dir) for p, command in ps_table())


def wait_events(case, proc, ready, timeout=90):
    """Waits for ready(events) or for the process to end. Waiting only, never evidence."""
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if ready(case.events()):
            return True
        if proc is not None and proc.poll() is not None:
            return ready(case.events())
        time.sleep(POLL_SECONDS)
    return False


def has_start(k):
    return lambda ev: any(e[0] == "start" and e[1] == str(k) for e in ev)


def has_finish(k):
    return lambda ev: any(e[0] == "finish" and e[1] == str(k) for e in ev)


def all_of(*preds):
    return lambda ev: all(p(ev) for p in preds)


def finish(p, timeout=120):
    try:
        out, err = p.communicate(timeout=timeout)
    except subprocess.TimeoutExpired:
        kill_group(p)
        out, err = p.communicate(timeout=30)
        check(False, "a noko process did not end in time")
        return -999, out, err
    return p.returncode, out, err


def kill_group(p):
    try:
        os.killpg(p.pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError):
        pass


def reap_live():
    for p in LIVE:
        kill_group(p)
        try:
            p.communicate(timeout=30)
        except subprocess.TimeoutExpired:
            check(False, "a noko process outlived its case")
    LIVE.clear()


def verdict(events):
    """Starts and finishes in ledger order, duplicate markers, joins, peak live workers."""
    started, finished, dups, joins, timeouts = [], [], [], 0, []
    now, peak = set(), 0
    for e in events:
        if e[0] == "start":
            started.append(int(e[1]))
            now.add(int(e[1]))
            peak = max(peak, len(now))
        elif e[0] == "finish":
            finished.append(int(e[1]))
            now.discard(int(e[1]))
        elif e[0] == "dup":
            dups.append(int(e[1]))
        elif e[0] == "join":
            joins += 1
        elif e[0] == "timeout":
            timeouts.append(e[1])
    return started, finished, dups, joins, peak, timeouts


def order(events):
    return [(e[0], int(e[1])) for e in events if e[0] in ("start", "finish")]


# --- views ----------------------------------------------------------------------

def view(out):
    try:
        v = json.loads(out)
    except ValueError:
        return None
    return v if isinstance(v, dict) else None


def cause(v):
    t = (v or {}).get("terminal")
    return t["cause"] if isinstance(t, dict) else None


def sink_ref(v):
    t = (v or {}).get("terminal")
    return t.get("sink") if isinstance(t, dict) else None


def success_receipts(v):
    return [r for r in (v or {}).get("receipts", []) if r.get("disposition") == "success"]


def phases(v):
    return [a.get("phase") for a in (v or {}).get("active", [])]


def uncertain_items(v):
    t = (v or {}).get("terminal") or {}
    return sorted(int(k[3]) for k in t.get("uncertain", []))


def decisive_item(v):
    t = (v or {}).get("terminal") or {}
    key = t.get("decisive")
    return int(key[3]) if key else None


def find_blob(store, ref):
    """Bytes of the stored blob the reference names, or None when no file matches."""
    if not ref:
        return None
    size, digest = int(ref["size"]), ref["hash"]
    for dirpath, _, names in os.walk(store):
        for name in names:
            p = Path(dirpath) / name
            try:
                if p.is_symlink() or p.stat().st_size != size:
                    continue
                data = p.read_bytes()
            except OSError:
                continue
            if hashlib.sha256(data).hexdigest() == digest:
                return data
    return None


BLOB_EVIDENCE = {"direct": 0, "reference": 0}


def sink_matches(case, v, want, need_blob=False):
    """The terminal sink holds exactly `want`. Raw blob bytes are compared whenever the blob is
    found. A hash-only match is never byte verification: with need_blob it fails, else it is
    only counted as reference evidence."""
    ref = sink_ref(v)
    if not ref:
        return False
    if int(ref["size"]) != len(want) or ref["hash"] != hashlib.sha256(want).hexdigest():
        return False
    data = find_blob(case.store, ref)
    if data is None:
        BLOB_EVIDENCE["reference"] += 1
        return not need_blob
    BLOB_EVIDENCE["direct"] += 1
    return data == want


def store_blobs(store):
    """Every regular file of the store keyed by sha256 hex, one directory walk. Staged agent
    results are the only blobs the owner keeps: a pure join output is recomputed, never stored."""
    out = {}
    for dirpath, _, names in os.walk(store):
        for name in names:
            p = Path(dirpath) / name
            try:
                if p.is_symlink() or not p.is_file():
                    continue
                data = p.read_bytes()
            except OSError:
                continue
            out[hashlib.sha256(data).hexdigest()] = data
    return out


def worker_blobs_exact(case, texts):
    """Raw bytes of every agent reply, read back from the staged blob files. Returns the indices
    whose reply is missing or differs. A hash alone is never counted as byte verification."""
    blobs = store_blobs(case.store)
    bad = []
    for k, text in enumerate(texts):
        want = text.encode("utf-8")
        data = blobs.get(hashlib.sha256(want).hexdigest())
        if data is None or data != want:
            bad.append(k)
        else:
            BLOB_EVIDENCE["direct"] += 1
    return bad


def sink_ref_exact(v, want):
    """The terminal sink reference equals size and sha256 of `want`, an independently encoded
    array. This is a reference check only, used where the join output is recomputed and no blob
    exists. It is never reported as raw byte verification."""
    ref = sink_ref(v)
    return bool(ref) and int(ref["size"]) == len(want) and ref["hash"] == hashlib.sha256(want).hexdigest()


def identity_rederived(case, v, inputs, raw=False):
    """Identity run (pass worker, identity join): the sink is the ordered array of every exact
    source input. Size and sha256 are rederived here from all inputs. With raw the stored blob
    must be found, equal those bytes and decode to the inputs in order."""
    want = array_bytes(inputs)
    ref = sink_ref(v)
    if not ref or int(ref["size"]) != len(want) or ref["hash"] != hashlib.sha256(want).hexdigest():
        return False
    if not raw:
        return True
    data = find_blob(case.store, ref)
    if data is None or data != want:
        return False
    try:
        return json.loads(data.decode("utf-8")) == list(inputs)
    except ValueError:
        return False


def judge_success(case, label, got, texts, conc, want_peak=None, agent_join=False, receipts=True, status=True,
                  join_sink=None):
    """One complete run: exit, bytes, receipts, ledger, join input, reap and status."""
    mode = case.mode
    code, out, err = got
    n = len(texts)
    v = view(out)
    check(code == 0 and err == b"" and v is not None, f"[{mode}] {label}: exit 0 with one view: {code} {err!r} {out[:120]!r}")
    if v is None:
        return None
    want = array_bytes(texts)
    check(v.get("id") == str(case.rid), f"[{mode}] {label}: session id {v.get('id')!r}")
    check(cause(v) == "succeeded", f"[{mode}] {label}: terminal {cause(v)!r}")
    sink_want = want if join_sink is None else join_sink
    uses_agent = bool(case.events())
    if agent_join:
        # The join reply is a staged agent blob: its raw bytes must be found and equal.
        check(sink_matches(case, v, sink_want, need_blob=True),
              f"[{mode}] {label}: sink raw bytes are exact ({len(sink_want)} bytes)")
    else:
        # A pure join output is recomputed by the owner and not stored. Size and sha256 must equal
        # the independently encoded ordered array. This is a reference check, not raw bytes.
        check(sink_ref_exact(v, sink_want),
              f"[{mode}] {label}: sink size and sha256 equal the independent array ({len(sink_want)} bytes)")
    if uses_agent:
        missing = worker_blobs_exact(case, [t for t in texts if t])
        check(missing == [], f"[{mode}] {label}: raw staged bytes of every agent reply are exact, bad {missing}")
    if join_sink is None:
        check(identity_rederived(case, v, texts, raw=False),
              f"[{mode}] {label}: sink rederived from all {n} exact inputs in order")
    check(v.get("used") == str(n + SOURCE_AND_JOIN), f"[{mode}] {label}: used {v.get('used')!r} want {n + SOURCE_AND_JOIN}")
    check(v.get("active") == [], f"[{mode}] {label}: nothing active after the terminal")
    if receipts:
        rows = success_receipts(v)
        serials = [r["key"][0] for r in rows]
        check(len(rows) == n + SOURCE_AND_JOIN and len(set(serials)) == len(serials),
              f"[{mode}] {label}: {n + SOURCE_AND_JOIN} distinct success receipts, got {len(rows)}")
    started, finished, dups, joins, peak, timeouts = verdict(case.events())
    if started or finished:
        check(sorted(started) == list(range(n)) and sorted(finished) == list(range(n)) and dups == [] and timeouts == [],
              f"[{mode}] {label}: one start and one finish per index: {started} {finished} {dups} {timeouts}")
        check(peak <= conc, f"[{mode}] {label}: peak {peak} within capacity {conc}")
        if want_peak is not None:
            check(peak == want_peak, f"[{mode}] {label}: peak {peak} want {want_peak}")
        for k in range(n):
            item = case.prompt(k)
            check(item is not None and f"@@{k}@@".encode() in item, f"[{mode}] {label}: prompt of item {k} carries its operand")
    check(joins == (1 if agent_join else 0), f"[{mode}] {label}: join launched {joins} times, want {1 if agent_join else 0}")
    if agent_join:
        captured = (case.rec / "prompt-join").read_bytes() if (case.rec / "prompt-join").exists() else None
        check(captured == want, f"[{mode}] {label}: captured join prompt is exactly the array bytes")
    check(case.survivors() == [], f"[{mode}] {label}: no fixture process survives")
    if status:
        scode, sout, serr = case.noko(case.status_argv())
        check((scode, serr) == (0, b"") and view(sout) == v, f"[{mode}] {label}: status repeats the terminal view: {scode} {serr!r}")
    return v


def final_survivors():
    """Fixture or noko processes of this run that are still alive. Empty means clean."""
    mine = os.getpid()
    return [f"{pid} {command}" for pid, command in ps_table()
            if pid != mine and str(WORK) in command and PS not in command]


def run_cases(globals_):
    for name, fn in list(globals_.items()):
        if name.startswith("case_") and callable(fn):
            try:
                fn()
            except Exception as exc:  # a raising case is a failure, never a pass
                check(False, f"{name} raised {exc!r}")
            reap_live()
    left = final_survivors()
    check(left == [], f"no fixture or noko process survives the run: {left}")
    print(f"blob evidence: direct={BLOB_EVIDENCE['direct']} reference-only={BLOB_EVIDENCE['reference']} orphans-killed={KILLED_ORPHANS}", flush=True)
    sys.exit(T.finish())


ERROR_LINE = re.compile(rb"noko: workflow (run|resume|status|cancel): [a-z_]+\n")
