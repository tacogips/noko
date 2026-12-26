"""Real process checks of `noko service records` and its owner, parent and worker.

usage: python -I -B tests/service_records/process_check.py NOKO_NONE NOKO_SPEED

NOKO_NONE and NOKO_SPEED are the hash-checked debug (-o:none) and -o:speed
noko executables. The same plan runs against both. Everything is launched by
argv with real pipes, never through a shell. The owner child, the parent, the
pinned Hako SQLite store and the lock file are the production ones.

Scratch. The build root comes from scripts/odin_paths.py before HOME changes.
One private `run.XXXXXXXX` directory under it (made by
`mktemp -d "$root/run.XXXXXXXX"`) holds HOME, TMPDIR, TMP, TEMP, the stores and
the symlinks. Only that directory is removed on exit. Nothing is read from the
user's HOME, the network or a provider. No process is signalled except the
processes this script started and the exact owner PID found below one of them.

Expected values come from the written design (docs/migration/noko-records-cli.md,
noko-service-records.md) and from the quoting rules of the JSON projections, not
from a first run. Timestamps are the only normalized bytes. Every wait is bounded
and a timeout is a failure with a diagnostic, never a hang. Standard library only.
"""
import fcntl
import hashlib
import json
import os
import re
import select
import shutil
import signal
import socket
import stat
import subprocess
import sys
import tempfile
import time
import traceback
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[2] / "scripts"))
import check_modes  # noqa: E402

REPO = Path(__file__).resolve().parents[2]
ODIN_PATHS = REPO / "scripts" / "odin_paths.py"

FRAME_WAIT = 30.0  # longer than every deadline the parent applies itself
GLOBAL_LIMIT = 3000.0
EXIT_WAIT = 30.0
REAP_WAIT = 10.0
PARENT_LOSS_WAIT = 15.0
FRAME_DEADLINE = 10.0  # RC_FRAME_MS of the parent, idle wait included
MAX_REQUEST = 2_100_000
MAX_REPLY = 4_100_000
MAX_CALLS = 4096
MAX_ROWS = 4096
MAX_SCAN = 8_000_000
MAX_PATTERN = 1024
MAX_KEY = 1024
MAX_SCOPE = 512
MAX_PRINCIPAL = 128
MAX_CLIENTS = 64
MAX_SHARED = 64
INT64_MAX = 2**63 - 1
BIG_VALUE_CHARS = 900_000
SECRET = "SECRETVALUE"
PRINCIPAL = "principal-π-" + "x" * 8
PREFIX = "noko: records: "

WF_A, WF_B, WF_C = "wfA", "wfB", "wfC"
ALL_OPS = "get,list,query,set,delete,page"
CLIENTS3 = [
    (WF_A, ALL_OPS, ["p1"]),
    (WF_B, "get,list,query,set", ["p1"]),
    (WF_C, "get", []),
]
NODE_GET, NODE_SET, NODE_DELETE = "noko/kv-get", "noko/kv-set", "noko/kv-delete"
NODE_LIST, NODE_PAGE, NODE_CP = "noko/kv-list", "noko/page-state", "noko/collection-checkpoint"

STAMP = re.compile(rb'"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ"')


def log(text):
    print(text, flush=True)


def short(x, n=400):
    s = x if isinstance(x, str) else repr(x)
    return s if len(s) <= n else s[:n] + "...(%d chars)" % len(s)


class Timeout(Exception):
    pass


class Eof(Exception):
    def __init__(self, partial=b""):
        super().__init__("eof")
        self.partial = partial


class Report:
    def __init__(self, label):
        self.label = label
        self.passed = 0
        self.failed = 0
        self.notes = []

    def check(self, name, cond, detail=""):
        if cond:
            self.passed += 1
            return True
        self.failed += 1
        log("FAIL [%s] %s%s" % (self.label, name, (" :: " + short(detail)) if detail != "" else ""))
        return False

    def note(self, text):
        self.notes.append(text)


class Ctx:
    def __init__(self, label, exe, base, env, rep, deadline):
        self.label, self.exe, self.base, self.env, self.rep = label, exe, base, env, rep
        self.deadline = deadline
        self.home = base
        self.seq = 0
        self.sessions = 0
        self.children = 0
        self.reaped = 0
        self.spawned = []  # every Popen this script started
        self.kids = []  # every owner pid seen
        self.kid_idents = {}  # owner pid -> (ppid, start time, command) at registration
        self.secrets = []

    def root(self, name, mode=0o700):
        self.seq += 1
        path = self.base / ("%s-%03d-%s" % (self.label, self.seq, name))
        path.mkdir(mode=0o700)
        os.chmod(path, mode)
        return os.path.realpath(path)


# ---- byte helpers: the quoting of the projections ----


def enc(o):
    return json.dumps(o, separators=(",", ":"), ensure_ascii=False).encode()


def framed(body):
    return len(body).to_bytes(4, "big") + body


def norm(raw):
    return STAMP.sub(b'"<T>"', raw)


def wq(s):
    """The workflow projection quoting: short escapes for quote, backslash, n, r, t."""
    out = ['"']
    for ch in s:
        if ch == '"':
            out.append('\\"')
        elif ch == "\\":
            out.append("\\\\")
        elif ch == "\n":
            out.append("\\n")
        elif ch == "\r":
            out.append("\\r")
        elif ch == "\t":
            out.append("\\t")
        elif ord(ch) < 0x20:
            out.append("\\u%04x" % ord(ch))
        else:
            out.append(ch)
    out.append('"')
    return "".join(out)


def cq(s):
    """The CLI key quoting of a query reply: every control byte is a \\u00xx escape."""
    out = ['"']
    for ch in s:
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


def wv(v):
    if v is None:
        return "null"
    if v is True:
        return "true"
    if v is False:
        return "false"
    if isinstance(v, int):
        return str(v)
    if isinstance(v, str):
        return wq(v)
    if isinstance(v, list):
        return "[" + ",".join(wv(x) for x in v) + "]"
    items = sorted(v.items(), key=lambda kv: kv[0].encode())
    return "{" + ",".join(wq(k) + ":" + wv(x) for k, x in items) + "}"


def ent(scope, key, value):
    return '{"scope":%s,"key":%s,"value":%s,"createdAt":"<T>","updatedAt":"<T>"}' % (wq(scope), wq(key), wv(value))


def out_get(scope, key, value, found=True, default=None):
    head = '{"status":"ok","operation":"get","scope":%s,"found":%s,"key":%s,"value":' % (wq(scope), "true" if found else "false", wq(key))
    if found:
        return head + wv(value) + ',"entry":' + ent(scope, key, value) + "}"
    return head + wv(default) + "}"


def out_set(scope, key, value):
    return '{"status":"ok","operation":"set","scope":%s,"saved":true,"key":%s,"value":%s,"entry":%s}' % (wq(scope), wq(key), wv(value), ent(scope, key, value))


def out_delete(scope, key, deleted):
    return '{"status":"ok","operation":"delete","scope":%s,"deleted":%s,"key":%s}' % (wq(scope), "true" if deleted else "false", wq(key))


def out_list(scope, rows, limit=100, offset=0):
    entries = ",".join(ent(scope, k, v) for k, v in rows)
    keys = ",".join(wq(k) for k, _ in rows)
    return '{"status":"ok","operation":"list","scope":%s,"count":%d,"entries":[%s],"keys":[%s],"limit":%d,"offset":%d}' % (wq(scope), len(rows), entries, keys, limit, offset)


def out_page(page, revision, state):
    return '{"payload":{"pageId":%s,"revision":%d,"state":%s}}' % (wq(page), revision, wv(state))


def out_cp(key, revision, cursor, pending):
    return '{"payload":{"key":%s,"revision":%d,"cursor":%s,"pendingCount":%d},"when":{"acquire":%s}}' % (
        wq(key), revision, wv(cursor), pending, "true" if pending > 0 else "false")


def ok_reply(revision, output):
    return ('{"v":1,"status":"ok","revision":%d,"output":%s}' % (revision, output)).encode()


def err_reply(status, revision=None):
    if revision is None:
        return ('{"v":1,"status":"%s"}' % status).encode()
    return ('{"v":1,"status":"%s","revision":%d}' % (status, revision)).encode()


def ex(slot, node, inp, cfg=None, expected=None, version="1"):
    o = {"v": 1, "op": "execute", "slot": slot, "node": node, "version": version, "input": inp, "config": {} if cfg is None else cfg}
    if expected is not None:
        o["expected"] = expected
    return o


def qy(slot, pattern, scope=None):
    o = {"v": 1, "op": "query", "slot": slot, "pattern": pattern}
    if scope is not None:
        o["scope"] = scope
    return o


REGISTER = b'{"v":1,"op":"register"}'


# ---- processes ----


def ps_table():
    r = subprocess.run(["/bin/ps", "-A", "-o", "pid=,ppid=,stat="], capture_output=True, text=True, timeout=20, check=False)
    rows = {}
    for line in r.stdout.splitlines():
        parts = line.split()
        if len(parts) >= 3 and parts[0].isdigit() and parts[1].isdigit():
            rows[int(parts[0])] = (int(parts[1]), parts[2])
    return rows


def children_of(pid):
    return sorted(p for p, (pp, _) in ps_table().items() if pp == pid)


def pid_state(pid):
    """None when the pid does not exist, else its ps state. A zombie starts with Z."""
    row = ps_table().get(pid)
    return None if row is None else row[1]


def proc_identity(pid):
    """(ppid, start time, command) of a live pid from ps, or None."""
    if not isinstance(pid, int) or pid <= 0:
        return None
    r = subprocess.run(["/bin/ps", "-o", "ppid=,lstart=,command=", "-p", str(pid)], capture_output=True, text=True, timeout=20, check=False)
    line = r.stdout.strip()
    if r.returncode != 0 or not line:
        return None
    parts = line.split(None, 6)  # ppid, 5 lstart words, command
    if len(parts) < 7 or not parts[0].isdigit():
        return None
    return (int(parts[0]), " ".join(parts[1:6]), parts[6])


def kill_owner(ctx, s, kid, what):
    """SIGKILL only the owner this session's parent started: positive pid, the
    original parent, and the start time and command recorded at registration."""
    want = s.child_ident
    now = proc_identity(kid) if kid == s.child else None
    ok = (
        isinstance(kid, int) and kid > 0 and kid == s.child and want is not None and now is not None
        and now[0] == s.p.pid and now[0] == want[0] and now[1] == want[1] and now[2] == want[2]
    )
    ctx.rep.check("%s: owner identity verified before SIGKILL" % what, ok, (kid, want, now))
    if not ok:
        return False
    try:
        os.kill(kid, signal.SIGKILL)
    except OSError:
        return False
    return True


def wait_gone(pid, limit):
    end = time.monotonic() + limit
    while True:
        st = pid_state(pid)
        if st is None:
            return True
        if time.monotonic() >= end:
            return False
        time.sleep(0.02)


class Reply:
    def __init__(self, raw):
        self.raw = raw
        try:
            self.j = json.loads(raw.decode("utf-8"))
        except Exception:
            self.j = None

    @property
    def status(self):
        return self.j.get("status") if isinstance(self.j, dict) else None

    @property
    def revision(self):
        return self.j.get("revision") if isinstance(self.j, dict) else None


class Session:
    def __init__(self, ctx, tail, label, stdin=subprocess.PIPE, stdout=subprocess.PIPE, root=None, principal=None):
        self.ctx, self.label, self.root, self.principal = ctx, label, root, principal
        self.tail = tail
        self.p = subprocess.Popen(
            [ctx.exe] + tail,
            stdin=stdin,
            stdout=stdout,
            stderr=subprocess.PIPE,
            env=ctx.env,
            cwd=str(ctx.home),
            close_fds=True,
            shell=False,
        )
        ctx.sessions += 1
        ctx.spawned.append(self.p)
        self.in_fd = self.p.stdin.fileno() if self.p.stdin is not None and stdin == subprocess.PIPE else None
        self.out_fd = self.p.stdout.fileno() if self.p.stdout is not None and stdout == subprocess.PIPE else None
        self.err_fd = self.p.stderr.fileno()
        for fd in (self.in_fd, self.out_fd, self.err_fd):
            if fd is not None:
                os.set_blocking(fd, False)
        self.child = None
        self.child_ident = None
        self.replies = []
        self.code = None
        self.err = b""
        self.rest = b""
        self.in_open = self.in_fd is not None
        self.out_open = self.out_fd is not None

    # bounded io
    def _left(self, limit):
        now = time.monotonic()
        end = min(limit, self.ctx.deadline)
        if now >= end:
            raise Timeout("%s: wait expired (global %s)" % (self.label, end == self.ctx.deadline))
        return end - now

    def send(self, data, wait=FRAME_WAIT):
        limit = time.monotonic() + wait
        off = 0
        while off < len(data):
            try:
                off += os.write(self.in_fd, data[off:off + 65536])
            except BlockingIOError:
                select.select([], [self.in_fd], [], self._left(limit))
            except BrokenPipeError:
                raise Eof(b"")
        return off

    def recv_exact(self, n, limit):
        buf = b""
        while len(buf) < n:
            try:
                chunk = os.read(self.out_fd, n - len(buf))
            except BlockingIOError:
                select.select([self.out_fd], [], [], self._left(limit))
                continue
            if not chunk:
                raise Eof(buf)
            buf += chunk
        return buf

    def recv(self, wait=FRAME_WAIT):
        limit = time.monotonic() + wait
        head = self.recv_exact(4, limit)
        n = int.from_bytes(head, "big")
        if n < 1 or n > MAX_REPLY:
            raise Eof(head)
        body = self.recv_exact(n, limit)
        self.replies.append(body)
        return body

    def call(self, obj, wait=FRAME_WAIT):
        body = obj if isinstance(obj, bytes) else enc(obj)
        self.send(framed(body))
        return Reply(self.recv(wait))

    def pipelined(self, objs, wait=FRAME_WAIT):
        """Barrier: every frame is in the pipe before the first reply is read."""
        blob = b"".join(framed(o if isinstance(o, bytes) else enc(o)) for o in objs)
        self.send(blob)
        return [Reply(self.recv(wait)) for _ in objs]

    def register(self, clients):
        r = self.call(REGISTER)
        self.ctx.rep.check("%s ready reply" % self.label, r.raw == ('{"v":1,"status":"ready","clients":%d}' % clients).encode(), r.raw)
        kids = children_of(self.p.pid)
        self.ctx.rep.check("%s exactly one owner child" % self.label, len(kids) == 1, kids)
        if len(kids) == 1:
            self.child = kids[0]
            self.child_ident = proc_identity(kids[0])
            self.ctx.rep.check("%s owner identity recorded under its parent" % self.label, self.child_ident is not None and self.child_ident[0] == self.p.pid, self.child_ident)
            self.ctx.children += 1
            self.ctx.kids.append(kids[0])
            if self.child_ident is not None:
                self.ctx.kid_idents[kids[0]] = self.child_ident
        return r

    def close_stdin(self):
        if self.in_open:
            self.p.stdin.close()
            self.in_open = False

    def close_stdout(self):
        if self.out_open:
            self.p.stdout.close()
            self.out_open = False

    def wait_exit(self, limit=EXIT_WAIT):
        end = time.monotonic() + limit
        while self.p.poll() is None:
            if time.monotonic() >= end or time.monotonic() >= self.ctx.deadline:
                return False
            time.sleep(0.01)
        return True

    def _drain(self, fd):
        out = b""
        while True:
            try:
                chunk = os.read(fd, 65536)
            except (BlockingIOError, OSError):
                break
            if not chunk:
                break
            out += chunk
        return out

    def finish(self, label=None, limit=EXIT_WAIT):
        """Close stdin, wait for the exit, collect leftovers and the owner reap."""
        rep = self.ctx.rep
        name = label or self.label
        self.close_stdin()
        exited = self.wait_exit(limit)
        if not exited:
            rep.check("%s exits within %.0fs" % (name, limit), False, "stderr so far: %r" % self._drain(self.err_fd))
            self.p.kill()
            self.p.wait()
        self.code = self.p.returncode
        if self.out_open:
            self.rest = self._drain(self.out_fd)
        self.err = self._drain(self.err_fd)
        for stream in (self.p.stdout, self.p.stderr):
            if stream is not None and not stream.closed:
                stream.close()
        self.out_open = False
        if self.child is not None:
            gone = wait_gone(self.child, REAP_WAIT)
            rep.check("%s owner pid %d reaped" % (name, self.child), gone, pid_state(self.child))
            if gone:
                self.ctx.reaped += 1
        self.leak_check(name)
        return self.code

    def leak_check(self, name):
        rep = self.ctx.rep
        # The root and the principal appear in no reply and no diagnostic. Rejected
        # input text appears in no diagnostic and no stray output.
        quiet = [self.err, self.rest]
        for needle in (self.root, self.principal):
            if not needle:
                continue
            raw = needle.encode()
            hit = [b for b in quiet + self.replies if raw in b]
            rep.check("%s no leak of %r" % (name, short(needle, 40)), not hit, short(hit))
        for needle in self.ctx.secrets:
            hit = [b for b in quiet if needle.encode() in b]
            rep.check("%s no echo of rejected input" % name, not hit, short(hit))
        # stderr carries one fixed word line or nothing.
        words = {b"", PREFIX.encode() + b"failed\n", PREFIX.encode() + b"invalid\n", PREFIX.encode() + b"usage\n", PREFIX.encode() + b"root\n", PREFIX.encode() + b"stdio\n", b"noko: records owner: control\n"}
        rep.check("%s stderr is a fixed word" % name, self.err in words, self.err)
        if self.code == 0:
            rep.check("%s clean exit has empty stderr" % name, self.err == b"", self.err)
        elif self.code == 1:
            rep.check("%s exit 1 says failed" % name, self.err == (PREFIX + "failed\n").encode(), self.err)
        elif self.code == 2 and self.child is not None:
            rep.check("%s exit 2 says invalid" % name, self.err == (PREFIX + "invalid\n").encode(), self.err)

    def expect(self, name, reply, raw_expected):
        got = norm(reply.raw)
        return self.ctx.rep.check("%s: %s" % (self.label, name), got == raw_expected, (got[:500], raw_expected[:500]))

    def refused(self, name, reply, terminal=False):
        """A definite refusal whose spelling the design leaves to client.Status."""
        j = reply.j
        good = isinstance(j, dict) and j.get("v") == 1 and j.get("status") not in (None, "ok", "incomplete") and set(j) <= {"v", "status", "revision"}
        self.ctx.rep.check("%s: %s refused" % (self.label, name), good, reply.raw)
        if good:
            self.ctx.rep.note("%s -> %s" % (name, j["status"]))
        return good


def spawn_tail(ctx, tail, label, **kw):
    return Session(ctx, tail, label, **kw)


def client_tail(clients):
    out = []
    for wf, ops, shares in clients:
        out += ["--client", wf, "--allow", ops]
        for s in shares:
            out += ["--share", s]
    return out


def start(ctx, label, root, clients=CLIENTS3, mode="create", principal=PRINCIPAL, expect_ready=True):
    tail = ["service", "records", mode, root, principal] + client_tail(clients)
    s = Session(ctx, tail, label, root=root, principal=principal)
    if expect_ready:
        s.register(len(clients))
    return s


def stop(s, name=None):
    code = s.finish(name)
    s.ctx.rep.check("%s clean stop exit 0" % (name or s.label), code == 0, (code, s.err))
    s.ctx.rep.check("%s no stray stdout after last reply" % (name or s.label), s.rest == b"", s.rest)
    return code


def stop_with(s, expect_code, name=None):
    code = s.finish(name)
    s.ctx.rep.check("%s exit %d" % (name or s.label, expect_code), code == expect_code, (code, s.err))
    return code


# ---- scenarios ----


def sc_argv(ctx):
    """Bad argv exits 2 with a fixed word and no protocol output, no child, no store."""
    R = ctx.rep
    root = ctx.root("argv")
    wide = ctx.root("wide", 0o755)
    plain = os.path.join(root, "afile")
    Path(plain).write_text("x")
    link = os.path.join(str(ctx.base), "alias-%d" % ctx.seq)
    os.symlink(root, link)
    good = ["create", root, "pr", "--client", "a", "--allow", "get"]
    cases = {
        "empty tail": [],
        "create only": ["create"],
        "no client": ["create", root, "pr"],
        "client without allow": ["create", root, "pr", "--client", "a"],
        "client without ops": ["create", root, "pr", "--client", "a", "--allow"],
        "extra argument": good + ["extra"],
        "unknown mode": ["make"] + good[1:],
        "mode case": ["CREATE"] + good[1:],
        "ops duplicate": good[:-1] + ["get,get"],
        "ops empty word": good[:-1] + ["get,"],
        "ops empty": good[:-1] + [""],
        "ops case": good[:-1] + ["Get"],
        "ops unknown": good[:-1] + ["get,bogus"],
        "ops space": good[:-1] + ["get set"],
        "allow before client": ["create", root, "pr", "--allow", "get", "--client", "a"],
        "option-like principal": ["create", root, "-pr", "--client", "a", "--allow", "get"],
        "empty principal": ["create", root, "", "--client", "a", "--allow", "get"],
        "option-like workflow": ["create", root, "pr", "--client", "-a", "--allow", "get"],
        "empty workflow": ["create", root, "pr", "--client", "", "--allow", "get"],
        "share equals workflow": good + ["--share", "a"],
        "share duplicate": good + ["--share", "s", "--share", "s"],
        "share without value": good + ["--share"],
        "option-like share": good + ["--share", "-s"],
        "alias flag": ["create", root, "pr", "--workflow", "a", "--allow", "get"],
        "invalid utf8 principal": ["create", root, b"\xff", "--client", "a", "--allow", "get"],
        "invalid utf8 workflow": ["create", root, "pr", "--client", b"\xc3", "--allow", "get"],
        "principal 129 bytes": ["create", root, "p" * (MAX_PRINCIPAL + 1), "--client", "a", "--allow", "get"],
        "workflow 513 bytes": ["create", root, "pr", "--client", "w" * (MAX_SCOPE + 1), "--allow", "get"],
        "share 513 bytes": good + ["--share", "s" * (MAX_SCOPE + 1)],
        "65 shares": good + sum([["--share", "s%d" % i] for i in range(MAX_SHARED + 1)], []),
        "65 clients": ["create", root, "pr"] + sum([["--client", "w%d" % i, "--allow", "get"] for i in range(MAX_CLIENTS + 1)], []),
        "relative root": ["create", "rel", "pr", "--client", "a", "--allow", "get"],
        "dotdot root": ["create", root + "/../" + os.path.basename(root), "pr", "--client", "a", "--allow", "get"],
        "trailing slash root": ["create", root + "/", "pr", "--client", "a", "--allow", "get"],
        "missing root": ["create", root + "/absent", "pr", "--client", "a", "--allow", "get"],
        "file root": ["create", plain, "pr", "--client", "a", "--allow", "get"],
        "mode 0755 root": ["create", wide, "pr", "--client", "a", "--allow", "get"],
        "symlink alias root": ["create", link, "pr", "--client", "a", "--allow", "get"],
    }
    for name, args in cases.items():
        s = Session(ctx, ["service", "records"] + args, "argv:" + name, root=root, principal=None)
        s.close_stdin()
        code = s.finish()
        R.check("argv %s: exit 2" % name, code == 2, (code, s.err))
        R.check("argv %s: no protocol output" % name, s.rest == b"", s.rest)
        R.check("argv %s: fixed usage or root word" % name, s.err in ((PREFIX + "usage\n").encode(), (PREFIX + "root\n").encode()), s.err)
        R.check("argv %s: no owner started" % name, s.child is None and children_of(s.p.pid) == [], "")
    R.check("argv: store never initialized", not os.path.exists(os.path.join(root, "records.sqlite")) and not os.path.exists(os.path.join(wide, "records.sqlite")), os.listdir(root))
    # The whole tail of the pair belongs to this entry, so no other help or fallback answers.
    s = Session(ctx, ["service", "records"], "argv:bare pair")
    s.close_stdin()
    code = s.finish()
    R.check("argv bare pair is owned (exit 2, no stdout)", code == 2 and s.rest == b"" and s.err == (PREFIX + "usage\n").encode(), (code, s.rest, s.err))
    # Control: the same vector with stdin closed gets past argv and answers Invalid on stdout.
    s = Session(ctx, ["service", "records"] + good, "argv:control", root=root)
    s.close_stdin()
    try:
        body = s.recv()
    except (Eof, Timeout) as e:
        body = b"<%s>" % repr(e).encode()
    s.finish()
    R.check("argv control: valid argv reaches the protocol (Invalid, exit 2)", body == err_reply("Invalid") and s.code == 2, (body, s.code))
    R.check("argv control: no store before registration", not os.path.exists(os.path.join(root, "records.sqlite")), os.listdir(root))


def sc_stdio_guard(ctx):
    """Standard streams that are not pipes or sockets are refused before any protocol output."""
    R = ctx.rep
    root = ctx.root("stdio")
    tail = ["service", "records", "create", root, "pr", "--client", "a", "--allow", "get"]
    s = Session(ctx, tail, "stdio:null stdin", stdin=subprocess.DEVNULL, root=root)
    code = s.finish()
    R.check("stdio devnull stdin exit 2", code == 2 and s.rest == b"" and s.err == (PREFIX + "stdio\n").encode(), (code, s.rest, s.err))
    sink = Path(ctx.home) / "stdout-sink"
    with open(sink, "wb") as f:
        s = Session(ctx, tail, "stdio:file stdout", stdout=f, root=root)
        code = s.finish()
    R.check("stdio regular-file stdout exit 2", code == 2 and s.err == (PREFIX + "stdio\n").encode(), (code, s.err))
    R.check("stdio regular-file stdout stays empty", sink.read_bytes() == b"", sink.read_bytes()[:50])
    R.check("stdio no store", not os.path.exists(os.path.join(root, "records.sqlite")), os.listdir(root))


def sc_first_frame(ctx):
    """Only the exact register frame, by decoded fields, starts one owner. Nothing else does."""
    R = ctx.rep
    cases = {
        "execute first": enc(ex(0, NODE_GET, {"key": "k"})),
        "query first": enc(qy(0, "x")),
        "extra member": b'{"v":1,"op":"register","x":1}',
        "version string": b'{"v":"1","op":"register"}',
        "version 2": b'{"v":2,"op":"register"}',
        "version float": b'{"v":1.0,"op":"register"}',
        "missing op": b'{"v":1}',
        "duplicate v": b'{"v":1,"v":1,"op":"register"}',
        "escaped duplicate": b'{"v":1,"\\u0076":1,"op":"register"}',
        "trailing token": b'{"v":1,"op":"register"} 1',
        "not an object": b"[1]",
        "truncated": b'{"v":1,"op":"regis',
        "invalid utf8": b'{"v":1,"op":"register","x":"\xff"}',
        "bad op": b'{"v":1,"op":"Register"}',
    }
    for name, body in cases.items():
        root = ctx.root("first")
        s = start(ctx, "first:" + name, root, expect_ready=False)
        try:
            r = s.call(body)
        except (Eof, Timeout) as e:
            r = Reply(repr(e).encode())
        R.check("first frame %s: Invalid" % name, r.raw == err_reply("Invalid"), r.raw)
        R.check("first frame %s: no owner started" % name, children_of(s.p.pid) == [], "")
        s.finish()
        R.check("first frame %s: exit 2" % name, s.code == 2, (s.code, s.err))
        R.check("first frame %s: store not created" % name, not os.path.exists(os.path.join(root, "records.sqlite")), os.listdir(root))
    # Decoded fields, not text: member order, escapes and spaces still register.
    for name, body in {
        "reordered": b'{"op":"register","v":1}',
        "escaped op": b'{"v":1,"op":"regis\\u0074er"}',
        "spaced": b' {  "v" : 1 ,\n "op" : "register" } ',
    }.items():
        root = ctx.root("firstok")
        s = start(ctx, "first:" + name, root, expect_ready=False)
        r = s.call(body)
        R.check("first frame %s: ready" % name, r.raw == b'{"v":1,"status":"ready","clients":3}', r.raw)
        stop(s)
    # Transport faults on the first frame.
    root = ctx.root("firstio")
    s = start(ctx, "first:eof", root, expect_ready=False)
    s.close_stdin()
    try:
        body = s.recv()
    except (Eof, Timeout) as e:
        body = repr(e).encode()
    s.finish()
    R.check("first frame EOF: Invalid and exit 2", body == err_reply("Invalid") and s.code == 2, (body, s.code))
    for name, blob, code in (
        ("zero length", b"\x00\x00\x00\x00", 2),
        ("one over cap", (MAX_REQUEST + 1).to_bytes(4, "big"), 2),
        ("huge length", b"\xff\xff\xff\xff", 2),
    ):
        s = start(ctx, "first:" + name, ctx.root("firstio"), expect_ready=False)
        s.send(blob)
        try:
            body = s.recv()
        except (Eof, Timeout) as e:
            body = repr(e).encode()
        s.finish()
        R.check("first frame %s: Invalid exit %d" % (name, code), body == err_reply("Invalid") and s.code == code, (body, s.code))
        R.check("first frame %s: no owner started" % name, s.child is None, "")
    s = start(ctx, "first:short header", ctx.root("firstio"), expect_ready=False)
    s.send(b"\x00\x00")
    s.close_stdin()
    s.finish()
    R.check("first frame truncated header: exit 1, no reply", s.code == 1 and s.rest == b"" and not s.replies, (s.code, s.rest))
    s = start(ctx, "first:short body", ctx.root("firstio"), expect_ready=False)
    s.send((50).to_bytes(4, "big") + b'{"v":1')
    s.close_stdin()
    s.finish()
    R.check("first frame truncated body: exit 1, no reply", s.code == 1 and s.rest == b"" and not s.replies, (s.code, s.rest))


def sc_register_twice(ctx):
    """No second registration and no execute before it succeeds."""
    R = ctx.rep
    s = start(ctx, "register-twice", ctx.root("twice"))
    kid = s.child
    r = s.call(REGISTER)
    R.check("second register is Invalid", r.raw == err_reply("Invalid"), r.raw)
    s.finish()
    R.check("second register exit 2", s.code == 2, (s.code, s.err))
    R.check("second register child reaped", kid is not None and pid_state(kid) is None, kid)


def sc_core(ctx):
    """Builtins kv-get, kv-set, kv-delete: exact projections, fences, restart."""
    R = ctx.rep
    root = ctx.root("core")
    s = start(ctx, "core", root)
    kid = s.child
    # null and default
    r = s.call(ex(0, NODE_GET, {"key": "k"}))
    s.expect("get miss is null at revision zero", r, ok_reply(0, out_get(WF_A, "k", None, found=False)))
    r = s.call(ex(0, NODE_GET, {"key": "k", "default": {"b": 2, "a": 1}}))
    s.expect("get miss returns the default", r, ok_reply(0, out_get(WF_A, "k", None, found=False, default={"a": 1, "b": 2})))
    r = s.call(ex(0, NODE_GET, {"key": "k"}, {"default": "from config"}))
    s.expect("config default is taken", r, ok_reply(0, out_get(WF_A, "k", None, found=False, default="from config")))
    # set at zero
    r = s.call(ex(0, NODE_SET, {"key": "k", "value": {"a": 1}}, expected=0))
    s.expect("set at explicit zero makes revision 1", r, ok_reply(1, out_set(WF_A, "k", {"a": 1})))
    stamps = re.findall(rb'"(?:createdAt|updatedAt)":"([^"]+)"', r.raw)
    R.check("set stamps are equal on creation", len(stamps) == 2 and stamps[0] == stamps[1], stamps)
    r = s.call(ex(0, NODE_GET, {"key": "k"}))
    s.expect("get after set", r, ok_reply(1, out_get(WF_A, "k", {"a": 1})))
    # stale expectations
    r = s.call(ex(0, NODE_SET, {"key": "k", "value": 2}, expected=0))
    R.check("set at stale zero conflicts with the real fence", r.raw == err_reply("Conflict", 1), r.raw)
    r = s.call(ex(0, NODE_SET, {"key": "k", "value": 2}, expected=7))
    R.check("set at stale seven conflicts with the real fence", r.raw == err_reply("Conflict", 1), r.raw)
    r = s.call(ex(0, NODE_SET, {"key": "k", "value": 2}, expected=INT64_MAX))
    R.check("set at the largest fence conflicts with revision 1", r.raw == err_reply("Conflict", 1), r.raw)
    r = s.call(ex(0, NODE_GET, {"key": "k"}))
    s.expect("refused writes left the row alone", r, ok_reply(1, out_get(WF_A, "k", {"a": 1})))
    # update keeps creation time, null is a value
    first = re.findall(rb'"createdAt":"([^"]+)"', r.raw)
    r = s.call(ex(0, NODE_SET, {"key": "k", "value": None}, expected=1))
    s.expect("update to null makes revision 2", r, ok_reply(2, out_set(WF_A, "k", None)))
    created = re.findall(rb'"createdAt":"([^"]+)"', r.raw)
    R.check("update keeps the creation stamp", first == created and len(created) == 1, (first, created))
    r = s.call(ex(0, NODE_GET, {"key": "k", "default": 5}))
    s.expect("stored null is found and ignores the default", r, ok_reply(2, out_get(WF_A, "k", None)))
    # template wins over value, whole path keeps its type
    r = s.call(ex(0, NODE_SET, {"key": "t", "value": "plain", "valueTemplate": "{{input.data.n}}", "data": {"n": 3}}, expected=0))
    s.expect("template wins and keeps the integer type", r, ok_reply(1, out_set(WF_A, "t", 3)))
    r = s.call(ex(0, NODE_SET, {"key": "t2", "valueTemplate": {"x": ["{{ data.n }}", True, None]}, "data": {"n": "s"}}, expected=0))
    s.expect("nested template renders with trimmed path", r, ok_reply(1, out_set(WF_A, "t2", {"x": ["s", True, None]})))
    for name, tmpl in (("mixed interpolation", "a{{input.data.n}}"), ("missing path", "{{input.data.zz}}"), ("empty segment", "{{input..n}}"), ("malformed braces", "{{input.data.n")):
        r = s.call(ex(0, NODE_SET, {"key": "tb", "valueTemplate": tmpl, "data": {"n": 1}}, expected=0))
        if name == "malformed braces":
            # Unclosed braces are plain text unless the design rejects them; only no write is required to differ.
            R.note("template %s -> %s" % (name, r.status))
            continue
        s.refused("template " + name, r)
    r = s.call(ex(0, NODE_GET, {"key": "tb"}))
    s.expect("refused templates wrote nothing", r, ok_reply(0, out_get(WF_A, "tb", None, found=False)))
    # delete rules at a fresh key: 0 -> 1, stale delete, 1 -> 2, repeat, miss
    r = s.call(ex(0, NODE_SET, {"key": "d", "value": 7}, expected=0))
    s.expect("d set to revision 1", r, ok_reply(1, out_set(WF_A, "d", 7)))
    r = s.call(ex(0, NODE_DELETE, {"key": "d"}, expected=0))
    R.check("stale delete at zero conflicts", r.raw == err_reply("Conflict", 1), r.raw)
    r = s.call(ex(0, NODE_DELETE, {"key": "d"}, expected=1))
    s.expect("delete at one advances to two", r, ok_reply(2, out_delete(WF_A, "d", True)))
    r = s.call(ex(0, NODE_DELETE, {"key": "d"}, expected=2))
    s.expect("matching delete of a deleted key is false and keeps the fence", r, ok_reply(2, out_delete(WF_A, "d", False)))
    r = s.call(ex(0, NODE_GET, {"key": "d"}))
    s.expect("get at a tombstone is a miss that carries the fence", r, ok_reply(2, out_get(WF_A, "d", None, found=False)))
    r = s.call(ex(0, NODE_DELETE, {"key": "never"}, expected=0))
    s.expect("delete of a never written key is false at zero", r, ok_reply(0, out_delete(WF_A, "never", False)))
    r = s.call(ex(0, NODE_DELETE, {"key": "never"}, expected=3))
    R.check("delete of a missing key at a wrong fence conflicts", r.raw == err_reply("Conflict", 0), r.raw)
    r = s.call(ex(0, NODE_LIST, {}))
    s.expect("list hides the tombstone", r, ok_reply(0, out_list(WF_A, [("k", None), ("t", 3), ("t2", {"x": ["s", True, None]})])))
    # envelope rules that do not end the session
    r = s.call(ex(0, NODE_SET, {"key": "x", "value": 1}))
    R.check("kv-set without expected is Invalid", r.raw == err_reply("Invalid"), r.raw)
    r = s.call(ex(0, NODE_SET, {"key": "x", "value": 1, "expectedRevision": 0}, expected=0))
    R.check("kv-set with a repeated expectation source is Invalid", r.raw == err_reply("Invalid"), r.raw)
    r = s.call(ex(0, NODE_GET, {"key": "x"}, expected=0))
    R.check("envelope expected on kv-get is Invalid", r.raw == err_reply("Invalid"), r.raw)
    r = s.call(ex(0, "noko/kv-bogus", {"key": "x"}))
    R.check("unknown node is Invalid", r.raw == err_reply("Invalid"), r.raw)
    r = s.call(ex(0, NODE_SET, {"key": "x", "value": 1, "extra": 1}, expected=0))
    R.check("unknown authored field is Invalid", r.raw == err_reply("Invalid"), r.raw)
    r = s.call(ex(0, NODE_GET, {"key": "x"}, {"limit": 3}))
    R.check("field of another node in config is Invalid", r.raw == err_reply("Invalid"), r.raw)
    r = s.call(ex(0, NODE_GET, {"key": "x", "data": {"free": ["form"]}}))
    s.expect("input data is arbitrary and inert", r, ok_reply(0, out_get(WF_A, "x", None, found=False)))
    r = s.call(ex(0, NODE_GET, {"key": "x"}, {"data": 1}))
    R.check("data in config is Invalid", r.raw == err_reply("Invalid"), r.raw)
    # keys
    for name, key, want in (
        ("1024 byte key", "k" * MAX_KEY, "ok"),
        ("1025 byte key", "k" * (MAX_KEY + 1), "refused"),
        ("blank key", "  \t", "refused"),
        ("empty key", "", "refused"),
        ("page-state namespace", "noko/page-state/61", "reserved"),
        ("gateway namespace", "noko/gateway/x", "reserved"),
        ("escaped namespace", "noko\u002fgateway/\u0078", "reserved"),
    ):
        r = s.call(ex(0, NODE_SET, {"key": key, "value": 1}, expected=0))
        if want == "ok":
            s.expect(name, r, ok_reply(1, out_set(WF_A, key, 1)))
        elif want == "reserved":
            R.check("%s is Reserved_Key" % name, r.raw == err_reply("Reserved_Key"), r.raw)
        else:
            s.refused(name, r)
    for node in (NODE_GET, NODE_DELETE):
        r = s.call(ex(0, node, {"key": "noko/page-state/61"}, expected=0 if node == NODE_DELETE else None))
        R.check("%s of the page-state namespace is Reserved_Key" % node, r.raw == err_reply("Reserved_Key"), r.raw)
    r = s.call(ex(0, NODE_SET, {"key": "k", "value": 1}, expected=2, version="2"))
    R.check("version 2 ends the session as Invalid", r.raw == err_reply("Invalid"), r.raw)
    stop_with(s, 2)
    # Restart. The data is whole, the fence is the one committed.
    s = start(ctx, "core:restart", root, mode="open")
    R.check("restart starts a new owner pid", s.child is not None and s.child != kid, (s.child, kid))
    r = s.call(ex(0, NODE_GET, {"key": "d"}))
    s.expect("reopened tombstone fence", r, ok_reply(2, out_get(WF_A, "d", None, found=False)))
    r = s.call(ex(0, NODE_GET, {"key": "k"}))
    s.expect("reopened null row", r, ok_reply(2, out_get(WF_A, "k", None)))
    for exp in (0, 1):
        r = s.call(ex(0, NODE_SET, {"key": "d", "value": 8}, expected=exp))
        R.check("recreate at %d is Conflict at the deletion fence" % exp, r.raw == err_reply("Conflict", 2), r.raw)
    r = s.call(ex(0, NODE_SET, {"key": "d", "value": 8}, expected=2))
    s.expect("recreate at the exact fence reaches revision 3", r, ok_reply(3, out_set(WF_A, "d", 8)))
    r = s.call(ex(0, NODE_GET, {"key": "d"}))
    s.expect("recreated row", r, ok_reply(3, out_get(WF_A, "d", 8)))
    # one child pid for every call of the session, then the on-disk store
    R.check("same owner pid after many calls", children_of(s.p.pid) == [s.child], (children_of(s.p.pid), s.child))
    fd_audit(ctx, s, len(CLIENTS3), root)
    stop(s)
    db, lock = os.path.join(root, "records.sqlite"), os.path.join(root, "records.lock")
    R.check("hako sqlite file exists with the sqlite header", os.path.isfile(db) and open(db, "rb").read(16) == b"SQLite format 3\x00", os.listdir(root))
    R.check("db and lock are private 0600", all(os.path.isfile(p) and stat.S_IMODE(os.stat(p).st_mode) == 0o600 for p in (db, lock)), [oct(os.stat(p).st_mode) for p in (db, lock) if os.path.exists(p)])
    R.check("no hot journal after a clean stop", not os.path.exists(os.path.join(root, "records.sqlite-journal")), os.listdir(root))


def fd_audit(ctx, s, n, root):
    """Inherited descriptors of the owner child: only the fixed layout and its own files."""
    R = ctx.rep
    lsof = "/usr/sbin/lsof"
    if not (os.path.isfile(lsof) and os.access(lsof, os.X_OK)):
        R.check("fd audit: %s is required on this target" % lsof, False, "missing")
        return
    try:
        r = subprocess.run([lsof, "-nP", "-p", str(s.child), "-F", "fn"], capture_output=True, text=True, timeout=30, check=False)
    except (OSError, subprocess.TimeoutExpired) as e:
        R.check("fd audit: lsof ran", False, repr(e))
        return
    fds, cur = {}, None
    for line in r.stdout.splitlines():
        if line.startswith("f"):
            cur = line[1:]
        elif line.startswith("n") and cur is not None:
            fds[cur] = line[1:]
    numeric = {int(k): v for k, v in fds.items() if k.isdigit()}
    if r.returncode != 0 or not numeric:
        R.check("fd audit: lsof listed the owner descriptors", False, "lsof status %s" % r.returncode)
        return
    R.check("owner fds 0 1 2 are the null device", all(numeric.get(i) == "/dev/null" for i in (0, 1, 2)), numeric)
    R.check("owner fixed layout 3..%d present" % (4 + n), all(i in numeric for i in range(3, 5 + n)), sorted(numeric))
    R.check("owner holds the private directory on fd 4", numeric.get(4) == root, numeric.get(4))
    extra = {i: v for i, v in numeric.items() if i >= 5 + n}
    # open_darwin.odin pin_directory opens the canonical root a second time,
    # with its own descriptor, before the lock and the database. Exactly one
    # such pin is accounted for, next to the inherited fd 4.
    dir_pins = {i: v for i, v in extra.items() if v == root}
    ok_names = ("/records.sqlite", "/records.lock", "/records.sqlite-journal")
    store = {i: v for i, v in extra.items() if i not in dir_pins}
    R.check("owner holds exactly one independent directory pin beyond fd 4", len(dir_pins) == 1, extra)
    R.check("owner has no descriptor beyond the pin and its own store files", all(any(v == root + t for t in ok_names) for v in store.values()), extra)
    names = sorted(store.values())
    R.check("owner holds the lock file exactly once while live", names.count(root + "/records.lock") == 1, extra)
    R.check("owner holds the sqlite database exactly once while live", names.count(root + "/records.sqlite") == 1, extra)
    R.check("owner holds at most one journal", names.count(root + "/records.sqlite-journal") <= 1, extra)


def sc_scopes(ctx):
    """Two workflows, shared p1, asymmetric grants, forged authority, isolation."""
    R = ctx.rep
    root = ctx.root("scopes")
    s = start(ctx, "scopes", root)
    A, B, C = 0, 1, 2
    r = s.call(ex(A, NODE_SET, {"key": "fixture", "value": 42}, expected=0))
    s.expect("A private write", r, ok_reply(1, out_set(WF_A, "fixture", 42)))
    r = s.call(ex(B, NODE_SET, {"key": "fixture", "value": 99}, expected=0))
    s.expect("B same key is another stream", r, ok_reply(1, out_set(WF_B, "fixture", 99)))
    r = s.call(ex(B, NODE_GET, {"key": "fixture"}))
    s.expect("B reads its own", r, ok_reply(1, out_get(WF_B, "fixture", 99)))
    r = s.call(ex(A, NODE_SET, {"key": "mine", "value": "a"}, expected=0))
    r = s.call(ex(B, NODE_GET, {"key": "mine"}))
    s.expect("B cannot see A private key", r, ok_reply(0, out_get(WF_B, "mine", None, found=False)))
    # shared p1
    r = s.call(ex(A, NODE_SET, {"key": "sh", "value": "from A", "scope": "p1"}, expected=0))
    s.expect("A writes shared p1", r, ok_reply(1, out_set("p1", "sh", "from A")))
    r = s.call(ex(B, NODE_GET, {"key": "sh", "scope": "p1"}))
    s.expect("B reads shared p1", r, ok_reply(1, out_get("p1", "sh", "from A")))
    r = s.call(ex(B, NODE_LIST, {"scope": "p1"}))
    s.expect("B lists shared p1", r, ok_reply(0, out_list("p1", [("sh", "from A")])))
    r = s.call(ex(C, NODE_GET, {"key": "sh", "scope": "p1"}))
    R.check("C has no share of p1: Denied", r.raw == err_reply("Denied"), r.raw)
    r = s.call(ex(B, NODE_GET, {"key": "sh"}, {"scope": "p1"}))
    s.expect("scope from config", r, ok_reply(1, out_get("p1", "sh", "from A")))
    r = s.call(ex(B, NODE_GET, {"key": "sh", "scope": "p1"}, {"scope": WF_B}))
    s.expect("config scope shadows input scope", r, ok_reply(0, out_get(WF_B, "sh", None, found=False)))
    # denied scopes, even when shadowed
    denied = (
        ("A to B scope", A, NODE_GET, {"key": "fixture", "scope": WF_B}, {}),
        ("A foreign delete", A, NODE_DELETE, {"key": "fixture", "scope": WF_B}, {}),
        ("B ungranted scope", B, NODE_GET, {"key": "x", "scope": "p2"}, {}),
        ("shadowed ungranted input scope", B, NODE_GET, {"key": "x", "scope": "p2"}, {"scope": "p1"}),
        ("shadowed ungranted config scope", B, NODE_GET, {"key": "x", "scope": "p1"}, {"scope": "p2"}),
        ("A list of foreign scope", A, NODE_LIST, {"scope": WF_B}, {}),
    )
    for name, slot, node, inp, cfg in denied:
        exp = 0 if node == NODE_DELETE else None
        r = s.call(ex(slot, node, inp, cfg, expected=exp))
        R.check("%s is Denied" % name, r.raw == err_reply("Denied"), r.raw)
    r = s.call(ex(B, NODE_GET, {"key": "x", "scope": ""}))
    s.refused("empty scope", r)
    r = s.call(ex(B, NODE_GET, {"key": "x", "scope": 5}))
    s.refused("non-text scope", r)
    # forged authority fields in both objects, for list and delete, escaped as well
    for field in ("kvRoot", "storeId", "owner"):
        for where in ("input", "config"):
            for node, base in ((NODE_LIST, {}), (NODE_DELETE, {"key": "fixture"})):
                inp, cfg = dict(base), {}
                (inp if where == "input" else cfg)[field] = "/tmp/other"
                r = s.call(ex(A, node, inp, cfg, expected=1 if node == NODE_DELETE else None))
                R.check("forged %s in %s for %s is Denied" % (field, where, node), r.raw == err_reply("Denied"), r.raw)
    forged = b'{"v":1,"op":"execute","slot":0,"node":"noko/kv-delete","version":"1","input":{"key":"fixture","k\\u0076Root":"x"},"config":{},"expected":1}'
    r = s.call(forged)
    R.check("escaped forged kvRoot is Denied", r.raw == err_reply("Denied"), r.raw)
    forged = b'{"v":1,"op":"execute","slot":0,"node":"noko/kv-list","version":"1","input":{},"config":{"\\u006fwner":1}}'
    r = s.call(forged)
    R.check("escaped forged owner is Denied", r.raw == err_reply("Denied"), r.raw)
    # grants
    for name, slot, node, inp, exp in (
        ("B delete", B, NODE_DELETE, {"key": "fixture"}, 1),
        ("C set", C, NODE_SET, {"key": "k", "value": 1}, 0),
        ("C list", C, NODE_LIST, {}, None),
        ("B page", B, NODE_PAGE, {"pageId": "p", "action": "load"}, None),
        ("C page", C, NODE_PAGE, {"pageId": "p", "action": "load"}, None),
        ("B checkpoint", B, NODE_CP, {"key": "c", "action": "load"}, None),
    ):
        r = s.call(ex(slot, node, inp, expected=exp))
        R.check("%s is Denied" % name, r.raw == err_reply("Denied"), r.raw)
    r = s.call(ex(C, NODE_GET, {"key": "fixture"}))
    s.expect("C get-only read of its own scope", r, ok_reply(0, out_get(WF_C, "fixture", None, found=False)))
    r = s.call(qy(C, "x"))
    R.check("C query without the query grant is Denied", r.raw == err_reply("Denied"), r.raw)
    r = s.call(qy(B, "99", WF_A))
    R.check("B query of a foreign scope is Denied", r.raw == err_reply("Denied"), r.raw)
    r = s.call(qy(B, "99"))
    R.check("B query of its own scope finds 99", r.j is not None and r.j.get("keys") == ["fixture"] and r.j.get("complete") is True, r.raw)
    r = s.call(qy(B, "from", "p1"))
    R.check("B query of shared p1", r.j is not None and r.j.get("keys") == ["sh"], r.raw)
    r = s.call(qy(A, "99"))
    R.check("A query cannot see B values", r.j is not None and r.j.get("keys") == [], r.raw)
    stop(s)
    s = start(ctx, "scopes:reopen", root, mode="open")
    r = s.call(ex(A, NODE_GET, {"key": "fixture"}))
    s.expect("reopened A value 42", r, ok_reply(1, out_get(WF_A, "fixture", 42)))
    r = s.call(ex(B, NODE_GET, {"key": "fixture"}))
    s.expect("reopened B value 99", r, ok_reply(1, out_get(WF_B, "fixture", 99)))
    r = s.call(ex(A, NODE_LIST, {}))
    s.expect("A list after forged attempts", r, ok_reply(0, out_list(WF_A, [("fixture", 42), ("mine", "a")])))
    stop(s)
    # Principal isolation on the same store.
    s = start(ctx, "scopes:other principal", root, mode="open", principal="someone-else", expect_ready=False)
    r = s.call(REGISTER)
    if r.raw == err_reply("Unavailable"):
        s.finish()
        R.check("other principal is refused with exit 1", s.code == 1, (s.code, s.err))
        R.note("other principal on an existing store -> Unavailable")
    else:
        R.check("other principal registers", r.raw == b'{"v":1,"status":"ready","clients":3}', r.raw)
        r = s.call(ex(0, NODE_GET, {"key": "fixture"}))
        s.expect("other principal does not see the data", r, ok_reply(0, out_get(WF_A, "fixture", None, found=False)))
        R.note("other principal on an existing store -> isolated empty view")
        stop(s)
    s = start(ctx, "scopes:principal back", root, mode="open")
    r = s.call(ex(A, NODE_GET, {"key": "fixture"}))
    s.expect("original principal data intact", r, ok_reply(1, out_get(WF_A, "fixture", 42)))
    stop(s)


def sc_races(ctx):
    """Two clients, one fence, both orders. One winner, one conflict, on a shared scope."""
    R = ctx.rep
    root = ctx.root("race")
    s = start(ctx, "race", root)
    A, B = 0, 1

    def w(slot, key, val, exp):
        return ex(slot, NODE_SET, {"key": key, "value": val, "scope": "p1"}, expected=exp)

    ra, rb = s.pipelined([w(A, "r1", "A", 0), w(B, "r1", "B", 0)])
    s.expect("race one: first frame wins", ra, ok_reply(1, out_set("p1", "r1", "A")))
    R.check("race one: second frame conflicts at the winner's fence", rb.raw == err_reply("Conflict", 1), rb.raw)
    rb, ra = s.pipelined([w(B, "r2", "B", 0), w(A, "r2", "A", 0)])
    s.expect("race two: first frame wins", rb, ok_reply(1, out_set("p1", "r2", "B")))
    R.check("race two: second frame conflicts at the winner's fence", ra.raw == err_reply("Conflict", 1), ra.raw)
    r = s.call(ex(A, NODE_GET, {"key": "r1", "scope": "p1"}))
    s.expect("race one winner is stored", r, ok_reply(1, out_get("p1", "r1", "A")))
    r = s.call(ex(A, NODE_GET, {"key": "r2", "scope": "p1"}))
    s.expect("race two winner is stored", r, ok_reply(1, out_get("p1", "r2", "B")))
    # positive fence race
    ra, rb = s.pipelined([w(A, "r1", "A2", 1), w(B, "r1", "B2", 1)])
    s.expect("fence one race: first wins to revision 2", ra, ok_reply(2, out_set("p1", "r1", "A2")))
    R.check("fence one race: second conflicts at 2", rb.raw == err_reply("Conflict", 2), rb.raw)
    # write against delete, both orders
    r = s.call(w(A, "wd", "x", 0))
    r = s.call(w(A, "wd2", "x", 0))
    dele = lambda key: ex(A, NODE_DELETE, {"key": key, "scope": "p1"}, expected=1)
    rd, rw = s.pipelined([dele("wd"), w(B, "wd", "late", 1)])
    s.expect("delete then write: delete wins", rd, ok_reply(2, out_delete("p1", "wd", True)))
    R.check("delete then write: write conflicts at the tombstone fence", rw.raw == err_reply("Conflict", 2), rw.raw)
    rw, rd = s.pipelined([w(B, "wd2", "first", 1), dele("wd2")])
    s.expect("write then delete: write wins", rw, ok_reply(2, out_set("p1", "wd2", "first")))
    R.check("write then delete: delete conflicts at 2", rd.raw == err_reply("Conflict", 2), rd.raw)
    r = s.call(ex(A, NODE_GET, {"key": "wd", "scope": "p1"}))
    s.expect("deleted key is a miss at the fence", r, ok_reply(2, out_get("p1", "wd", None, found=False)))
    # page updates: one winner
    base = {"pageId": "race", "action": "update", "state": {"n": 1}, "expectedRevision": 0}
    r1, r2 = s.pipelined([ex(A, NODE_PAGE, base), ex(A, NODE_PAGE, dict(base, state={"n": 2}))])
    s.expect("page race: first update wins", r1, ok_reply(1, out_page("race", 1, {"n": 1})))
    R.check("page race: second conflicts at 1", r2.raw == err_reply("Conflict", 1), r2.raw)
    stop(s)
    s = start(ctx, "race:reopen", root, mode="open")
    r = s.call(ex(A, NODE_PAGE, {"pageId": "race", "action": "load"}))
    s.expect("page winner survives restart", r, ok_reply(1, out_page("race", 1, {"n": 1})))
    r = s.call(ex(A, NODE_GET, {"key": "r1", "scope": "p1"}))
    s.expect("fence race result survives restart", r, ok_reply(2, out_get("p1", "r1", "A2")))
    stop(s)


def sc_list(ctx):
    """kv-list: literal prefix, byte order, limit and offset."""
    R = ctx.rep
    s = start(ctx, "list", ctx.root("list"))
    keys = {"a%1": 1, "a%2": 2, "a_3": 3, "a\u0000z": 4, "b": 5, "日本": 6}
    for k, v in keys.items():
        r = s.call(ex(0, NODE_SET, {"key": k, "value": v}, expected=0))
        s.expect("seed %s" % repr(k), r, ok_reply(1, out_set(WF_A, k, v)))
    order = sorted(keys.items(), key=lambda kv: kv[0].encode())
    r = s.call(ex(0, NODE_LIST, {}))
    s.expect("list all in byte order", r, ok_reply(0, out_list(WF_A, order)))
    r = s.call(ex(0, NODE_LIST, {"keyPrefix": "a%"}))
    s.expect("percent is literal", r, ok_reply(0, out_list(WF_A, [("a%1", 1), ("a%2", 2)])))
    r = s.call(ex(0, NODE_LIST, {"keyPrefix": "a%", "offset": 1}))
    s.expect("offset one under a%", r, ok_reply(0, out_list(WF_A, [("a%2", 2)], offset=1)))
    r = s.call(ex(0, NODE_LIST, {"keyPrefix": "a_"}))
    s.expect("underscore is literal", r, ok_reply(0, out_list(WF_A, [("a_3", 3)])))
    r = s.call(ex(0, NODE_LIST, {"keyPrefix": "a"}, {"limit": 2, "offset": 1}))
    s.expect("limit and offset from config", r, ok_reply(0, out_list(WF_A, order[1:3], limit=2, offset=1)))
    r = s.call(ex(0, NODE_LIST, {"keyPrefix": "a", "offset": 100000}))
    s.expect("offset at the maximum is an empty page", r, ok_reply(0, out_list(WF_A, [], offset=100000)))
    r = s.call(ex(0, NODE_LIST, {"limit": 100}))
    s.expect("limit 100 is the default", r, ok_reply(0, out_list(WF_A, order)))
    for name, inp in (
        ("limit 0", {"limit": 0}), ("limit 101", {"limit": 101}), ("negative offset", {"offset": -1}),
        ("offset 100001", {"offset": 100001}), ("text limit", {"limit": "3"}), ("float limit", {"limit": 2.5}),
        ("non-text prefix", {"keyPrefix": 4}),
    ):
        r = s.call(ex(0, NODE_LIST, inp))
        s.refused(name, r)
    stop(s)


def sc_pages(ctx):
    """page-state and collection-checkpoint with explicit expectations, restart and reserved rows."""
    R = ctx.rep
    root = ctx.root("pages")
    s = start(ctx, "pages", root)
    r = s.call(ex(0, NODE_PAGE, {"pageId": "a", "action": "load"}))
    s.expect("page a starts empty at zero", r, ok_reply(0, out_page("a", 0, {})))
    upd = {"pageId": "a", "action": "update", "state": {"count": "{{input.data.count}}"}, "expectedRevision": 0, "data": {"count": 1}}
    r = s.call(ex(0, NODE_PAGE, upd))
    s.expect("rendered state persists at revision one", r, ok_reply(1, out_page("a", 1, {"count": 1})))
    r = s.call(ex(0, NODE_PAGE, upd))
    R.check("stale zero update conflicts at one", r.raw == err_reply("Conflict", 1), r.raw)
    for name, inp in (
        ("array state", {"pageId": "a", "action": "update", "state": [1], "expectedRevision": 1}),
        ("65536 character field", {"pageId": "a", "action": "update", "state": {"f": "x" * 65536}, "expectedRevision": 1}),
        ("missing expectation", {"pageId": "a", "action": "update", "state": {"n": 1}}),
        ("negative expectation", {"pageId": "a", "action": "update", "state": {"n": 1}, "expectedRevision": -1}),
        ("missing state", {"pageId": "a", "action": "update", "expectedRevision": 1}),
    ):
        r = s.call(ex(0, NODE_PAGE, inp))
        s.refused("page " + name, r)
    r = s.call(ex(0, NODE_PAGE, {"pageId": "a", "action": "load"}))
    s.expect("refused updates left revision one", r, ok_reply(1, out_page("a", 1, {"count": 1})))
    r = s.call(ex(0, NODE_PAGE, {"pageId": "a", "action": "update", "state": {"count": 2}}, {"expectedRevision": 1}))
    s.expect("expectation from config", r, ok_reply(2, out_page("a", 2, {"count": 2})))
    r = s.call(ex(0, NODE_PAGE, {"pageId": "b", "action": "load"}))
    s.expect("page b is independent at zero", r, ok_reply(0, out_page("b", 0, {})))
    # envelope or repeated expectation sources and wrong fields
    r = s.call(ex(0, NODE_PAGE, {"pageId": "a", "action": "update", "state": {"n": 1}, "expectedRevision": 2}, expected=2))
    R.check("envelope expected on page-state is Invalid", r.raw == err_reply("Invalid"), r.raw)
    r = s.call(ex(0, NODE_PAGE, {"pageId": "a", "action": "update", "state": {"n": 1}, "expectedRevision": 2}, {"expectedRevision": 2}))
    R.check("expectation in input and config is Invalid", r.raw == err_reply("Invalid"), r.raw)
    r = s.call(ex(0, NODE_PAGE, {"pageId": "a", "action": "load", "state": {"n": 1}}))
    R.check("load with an update field is Invalid", r.raw == err_reply("Invalid"), r.raw)
    r = s.call(ex(0, NODE_PAGE, {"pageId": "a", "action": "drop"}))
    R.check("unknown page action is Invalid", r.raw == err_reply("Invalid"), r.raw)
    r = s.call(ex(0, NODE_PAGE, {"pageId": "", "action": "load"}))
    s.refused("empty page id", r)
    # checkpoint
    rec = {"key": "c", "action": "record", "items": [{"id": "a", "version": "1"}], "expectedRevision": 0, "cursor": "{{input.data.next}}", "data": {"next": "n1"}}
    r = s.call(ex(0, NODE_CP, {"key": "c", "action": "load"}))
    s.expect("checkpoint starts empty", r, ok_reply(0, out_cp("c", 0, None, 0)))
    r = s.call(ex(0, NODE_CP, rec))
    s.expect("record item a version 1 at zero", r, ok_reply(1, out_cp("c", 1, "n1", 1)))
    r = s.call(ex(0, NODE_CP, rec))
    R.check("stale zero record conflicts at one", r.raw == err_reply("Conflict", 1), r.raw)
    ack = {"key": "c", "action": "acknowledge", "items": [{"id": "a", "version": "1"}], "expectedRevision": 1}
    r = s.call(ex(0, NODE_CP, ack))
    s.expect("acknowledge at one", r, ok_reply(2, out_cp("c", 2, "n1", 0)))
    for name, items in (
        ("duplicate ids", [{"id": "a", "version": "1"}, {"id": "a", "version": "2"}]),
        ("extra member", [{"id": "a", "version": "1", "x": 1}]),
        ("empty id", [{"id": "", "version": "1"}]),
        ("numeric version", [{"id": "a", "version": 1}]),
        ("not an array", {"id": "a", "version": "1"}),
    ):
        r = s.call(ex(0, NODE_CP, dict(rec, items=items, expectedRevision=2)))
        s.refused("checkpoint items " + name, r)
    r = s.call(ex(0, NODE_CP, {"key": "c", "action": "load", "items": []}))
    R.check("checkpoint load with items is Invalid", r.raw == err_reply("Invalid"), r.raw)
    r = s.call(ex(0, NODE_CP, {"key": "c", "action": "acknowledge", "items": [], "expectedRevision": 2, "cursor": "x"}))
    R.check("acknowledge with a cursor is Invalid", r.raw == err_reply("Invalid"), r.raw)
    for key in ("noko/page-state/61", "noko/gateway/x"):
        r = s.call(ex(0, NODE_CP, {"key": key, "action": "load"}))
        R.check("checkpoint key %s is Reserved_Key" % key, r.raw == err_reply("Reserved_Key"), r.raw)
    # internal rows never leak into ordinary reads, lists or queries
    r = s.call(ex(0, NODE_LIST, {}))
    s.expect("internal rows are not listed", r, ok_reply(0, out_list(WF_A, [])))
    r = s.call(qy(0, "count"))
    R.check("internal rows are not queried and not counted", r.j is not None and r.j.get("keys") == [] and r.j.get("visited") == 0 and r.j.get("complete") is True, r.raw)
    r = s.call(qy(0, "n1"))
    R.check("checkpoint rows are not queried", r.j is not None and r.j.get("keys") == [] and r.j.get("visited") == 0, r.raw)
    stop(s)
    s = start(ctx, "pages:reopen", root, mode="open")
    r = s.call(ex(0, NODE_PAGE, {"pageId": "a", "action": "load"}))
    s.expect("page a count two after reopen", r, ok_reply(2, out_page("a", 2, {"count": 2})))
    r = s.call(ex(0, NODE_PAGE, {"pageId": "a", "action": "update", "state": {"count": 2}, "expectedRevision": 1}))
    R.check("stale one conflicts at two after reopen", r.raw == err_reply("Conflict", 2), r.raw)
    r = s.call(ex(0, NODE_CP, {"key": "c", "action": "load"}))
    s.expect("checkpoint after reopen", r, ok_reply(2, out_cp("c", 2, "n1", 0)))
    r = s.call(ex(0, NODE_CP, dict(rec, items=[{"id": "a", "version": "2"}], expectedRevision=2)))
    s.expect("new version at two after reopen is pending again", r, ok_reply(3, out_cp("c", 3, "n1", 1)))
    stop(s)


def sc_unicode(ctx):
    """Bytes are never normalized. Escapes decode to the same stream as raw text."""
    R = ctx.rep
    wf = "ワーク日本"
    root = ctx.root("unicode")
    clients = [(wf, ALL_OPS, ["共有π"])]
    s = start(ctx, "unicode", root, clients=clients, principal="π-主体")
    items = {
        "日本語": "値",
        "e\u0301": "decomposed",
        "\u00e9": "precomposed",
        "😀": "astral",
        "a\u0000z": "nul",
        'q"\\\x01\x7f': "specials",
        "tab\tnl\n": "ctl",
        "q1": "é",
        "q2": "é",
        "q3": "日本語",
        "q4": "日本",
        "q5": "😀",
    }
    for k, v in items.items():
        r = s.call(ex(0, NODE_SET, {"key": k, "value": v}, expected=0))
        s.expect("set %s" % ascii(k), r, ok_reply(1, out_set(wf, k, v)))
    r = s.call(ex(0, NODE_SET, {"key": "e\u0301", "value": "again"}, expected=1))
    s.expect("decomposed key is its own stream", r, ok_reply(2, out_set(wf, "e\u0301", "again")))
    r = s.call(ex(0, NODE_GET, {"key": "\u00e9"}))
    s.expect("precomposed key still at one", r, ok_reply(1, out_get(wf, "\u00e9", "precomposed")))
    esc = b'{"v":1,"op":"execute","slot":0,"node":"noko/kv-get","version":"1","input":{"key":"caf\\u00e9","default":"\\ud83d\\ude00"},"config":{}}'
    r = s.call(esc)
    s.expect("escaped key and surrogate pair default", r, ok_reply(0, out_get(wf, "caf\u00e9", None, found=False, default="😀")))
    r = s.call(ex(0, NODE_SET, {"key": "caf\u00e9", "value": "x"}, expected=0))
    s.expect("raw utf-8 key set", r, ok_reply(1, out_set(wf, "caf\u00e9", "x")))
    r = s.call(esc.replace(b"caf\\u00e9", b"caf\\u0065\\u0301"))
    s.expect("escaped decomposed spelling is a different key", r, ok_reply(0, out_get(wf, "cafe\u0301", None, found=False, default="😀")))
    r = s.call(ex(0, NODE_GET, {"key": "caf\u00e9"}))
    s.expect("escaped and raw spellings share a stream", r, ok_reply(1, out_get(wf, "caf\u00e9", "x")))
    r = s.call(ex(0, NODE_GET, {"key": "k", "scope": "共有π"}))
    s.expect("unicode shared scope", r, ok_reply(0, out_get("共有π", "k", None, found=False)))
    r = s.call(ex(0, NODE_LIST, {"keyPrefix": "e"}))
    s.expect("list decomposed prefix", r, ok_reply(0, out_list(wf, [("e\u0301", "again")])))
    # queries over scalars, no normalization
    def keys_of(q):
        rr = s.call(qy(0, q))
        return rr.j.get("keys") if isinstance(rr.j, dict) else rr.raw

    R.check("query 日本 finds the value", keys_of("値") == ["日本語"], keys_of("値"))
    R.check("precomposed pattern does not match the decomposed value", keys_of("\u00e9") == ["q1"], keys_of("\u00e9"))
    R.check("decomposed pattern does not match the precomposed value", keys_of("e\u0301") == ["q2"], keys_of("e\u0301"))
    R.check("astral pattern", keys_of("😀") == ["q5"], keys_of("😀"))
    R.check("astral value by ascii word", keys_of("astral") == ["😀"], keys_of("astral"))
    R.check("日本 finds both 日本語 and 日本", keys_of("日本") == ["q3", "q4"], keys_of("日本"))
    R.check("anchored ^日本$ skips 日本語", keys_of("^日本$") == ["q4"], keys_of("^日本$"))
    rr = s.call(qy(0, "specials"))
    expected = ('{"v":1,"status":"ok","keys":[%s],"complete":true,"reason":"None","visited":' % cq('q"\\\x01\x7f')).encode()
    R.check("query key escaping is exact", norm(rr.raw).startswith(expected), (rr.raw, expected))
    rr = s.call(qy(0, "nul"))
    R.check("embedded NUL key is escaped as \\u0000", rr.raw.startswith(('{"v":1,"status":"ok","keys":[%s]' % cq("a\u0000z")).encode()), rr.raw)
    stop(s)
    s = start(ctx, "unicode:reopen", root, clients=clients, principal="π-主体", mode="open")
    r = s.call(ex(0, NODE_GET, {"key": "😀"}))
    s.expect("astral key after restart", r, ok_reply(1, out_get(wf, "😀", "astral")))
    stop(s)


def model_match(pattern, text):
    """Independent literal model of the design: alternation and line anchors."""
    for alt in pattern.split("|"):
        front, back = alt.startswith("^"), alt.endswith("$")
        lit = alt[1 if front else 0: len(alt) - (1 if back else 0)]
        lines = text.split("\n")
        for ln in lines if (front or back) else [text]:
            if front and back and ln == lit:
                return True
            if front and not back and ln.startswith(lit):
                return True
            if back and not front and ln.endswith(lit):
                return True
            if not front and not back and lit in ln:
                return True
    return False


def sc_query(ctx):
    """Typed query: complete answers, exact projection, bounded work, rejected syntax."""
    R = ctx.rep
    root = ctx.root("query")
    s = start(ctx, "query", root)
    rows = {
        "k01": "alpha", "k02": "beta", "k03": "alphabet", "k04": "日本語", "k05": "日本", "k06": "本日",
        "k07": "\u00e9", "k08": "e\u0301", "k09": {"a": 1}, "k10": 5, "k11": "line1\nline2",
        'k"\\\x01': "alpha", "k13": None, "k14": ["x", "alpha"],
    }
    for k, v in rows.items():
        s.call(ex(0, NODE_SET, {"key": k, "value": v}, expected=0))
    s.call(ex(0, NODE_SET, {"key": "gone", "value": "alpha"}, expected=0))
    s.call(ex(0, NODE_DELETE, {"key": "gone"}, expected=1))
    s.call(ex(0, NODE_PAGE, {"pageId": "alpha", "action": "update", "state": {"alpha": 1}, "expectedRevision": 0}))
    stored = {k: wv(v) for k, v in rows.items()}
    scanned = sum(len(t.encode()) for t in stored.values())

    def text_of(v):
        return v if isinstance(v, str) else wv(v)

    ordered = sorted(rows, key=lambda k: k.encode())
    for pattern in ("alpha", "^alpha$", "beta|gamma", "alpha$", "bet$", "^alp", "日本", "^日本$", "本日", "\u00e9", "e\u0301", "1", "5", "^line2", "line1$", "^line1$", "zzz", "alpha|日本|beta", "x"):
        want = [k for k in ordered if model_match(pattern, text_of(rows[k]))]
        r = s.call(qy(0, pattern))
        head = ('{"v":1,"status":"ok","keys":[%s],"complete":true,"reason":"None","visited":%d,"scanned":%d,"steps":' % (",".join(cq(k) for k in want), len(rows), scanned)).encode()
        good = r.raw.startswith(head) and re.fullmatch(rb"\d+\}", r.raw[len(head):]) is not None
        R.check("query %r exact projection" % pattern, good, (r.raw[:300], head[:300]))
    for pattern, want in (("al?pha", ["k01", "k03", 'k"\\\x01', "k14"]), ("alp*ha", ["k01", "k03", 'k"\\\x01', "k14"]), ("al+pha", ["k01", "k03", 'k"\\\x01', "k14"])):
        want = sorted(want, key=lambda k: k.encode())
        r = s.call(qy(0, pattern))
        R.check("repetition %r" % pattern, r.j is not None and r.j.get("keys") == want and r.j.get("complete") is True, r.raw)
    for pattern in ("a.b", "(a)", "[a]", "a\\d", "{2}", "+x", "a**", "^^a"):
        r = s.call(qy(0, pattern))
        s.refused("unsupported syntax %r" % pattern, r)
    r = s.call(qy(0, "a" * MAX_PATTERN))
    R.check("1024 byte pattern is a complete miss", r.j is not None and r.j.get("keys") == [] and r.j.get("complete") is True and r.j.get("status") == "ok", r.raw)
    r = s.call(qy(0, "alpha", WF_A))
    R.check("explicit own scope equals the default", r.j is not None and r.j.get("keys") == [k for k in ordered if model_match("alpha", text_of(rows[k]))], r.raw)
    r = s.call(qy(0, "alpha", "p1"))
    R.check("granted empty shared scope is a complete miss", r.j is not None and r.j.get("keys") == [] and r.j.get("visited") == 0 and r.j.get("complete") is True, r.raw)
    r = s.call(qy(0, "alpha", WF_B))
    R.check("ungranted scope is Denied", r.raw == err_reply("Denied"), r.raw)
    r = s.call(qy(0, "alpha", ""))
    R.check("empty scope ends the session as Invalid", r.raw == err_reply("Invalid"), r.raw)
    stop_with(s, 2)
    for name, obj in (
        ("empty pattern", qy(0, "")),
        ("pattern 1025 bytes", qy(0, "a" * (MAX_PATTERN + 1))),
        ("pattern not text", {"v": 1, "op": "query", "slot": 0, "pattern": 5}),
        ("unknown member", {"v": 1, "op": "query", "slot": 0, "pattern": "a", "budget": 5}),
        ("kind member", {"v": 1, "op": "query", "slot": 0, "pattern": "a", "kind": "Internal"}),
        ("limit member", {"v": 1, "op": "query", "slot": 0, "pattern": "a", "limit": 5}),
        ("scope not text", {"v": 1, "op": "query", "slot": 0, "pattern": "a", "scope": 5}),
        ("slot out of range", qy(3, "a")),
        ("negative slot", qy(-1, "a")),
    ):
        s = start(ctx, "query:" + name, root, mode="open")
        r = s.call(obj)
        R.check("query %s: Invalid and exit 2" % name, r.raw == err_reply("Invalid"), r.raw)
        stop_with(s, 2)


def sc_exhaustion(ctx):
    """Bounded query work: row cap and byte cap report incomplete, never a complete miss."""
    R = ctx.rep
    root = ctx.root("rows")
    total = MAX_ROWS + 1
    keys = ["r%05d" % i for i in range(total)]
    done = 0
    while done < total:
        s = start(ctx, "rows:seed%d" % done, root, clients=CLIENTS3[:1], mode="create" if done == 0 else "open")
        batch = min(MAX_CALLS, total - done)
        bad = 0
        for i in range(done, done + batch):
            r = s.call(ex(0, NODE_SET, {"key": keys[i], "value": "x"}, expected=0))
            if r.status != "ok":
                bad += 1
                if bad == 1:
                    R.check("rows seed %d" % i, False, r.raw)
        R.check("rows seed batch %d..%d all ok" % (done, done + batch), bad == 0, bad)
        done += batch
        log("[%s] seeded %d/%d rows" % (ctx.label, done, total))
        stop(s)
    s = start(ctx, "rows:query", root, clients=CLIENTS3[:1], mode="open")
    r = s.call(qy(0, "x"))
    head = ('{"v":1,"status":"incomplete","keys":[%s],"complete":false,"reason":"Rows","visited":%d,"scanned":%d,"steps":' % (",".join('"%s"' % k for k in keys[:MAX_ROWS]), MAX_ROWS, 3 * MAX_ROWS)).encode()
    R.check("row cap stops at 4096 rows with every hit and an incomplete reason", r.raw.startswith(head) and re.fullmatch(rb"\d+\}", r.raw[len(head):]) is not None, r.raw[:200])
    r = s.call(qy(0, "zzz"))
    R.check("a miss under the row cap is incomplete, not a miss", r.j is not None and r.j.get("keys") == [] and r.j.get("complete") is False and r.j.get("status") == "incomplete" and r.j.get("reason") == "Rows" and r.j.get("visited") == MAX_ROWS, r.raw[:300])
    r = s.call(ex(0, NODE_LIST, {}))
    s.expect("list default limit 100", r, ok_reply(0, out_list(WF_A, [(k, "x") for k in keys[:100]])))
    r = s.call(ex(0, NODE_LIST, {"limit": 3, "offset": MAX_ROWS - 1}))
    s.expect("list across the row cap", r, ok_reply(0, out_list(WF_A, [(k, "x") for k in keys[MAX_ROWS - 1:MAX_ROWS + 2]], limit=3, offset=MAX_ROWS - 1)))
    r = s.call(ex(0, NODE_DELETE, {"key": keys[0]}, expected=1))
    s.expect("delete the first row", r, ok_reply(2, out_delete(WF_A, keys[0], True)))
    r = s.call(qy(0, "x"))
    R.check("after one delete 4096 live rows are complete", r.j is not None and r.j.get("complete") is True and r.j.get("visited") == MAX_ROWS and r.j.get("keys") == keys[1:], r.raw[:200])
    stop(s)
    # byte cap
    root = ctx.root("bytes")
    s = start(ctx, "bytes", root, clients=CLIENTS3[:1])
    val = "a" * BIG_VALUE_CHARS
    stored = BIG_VALUE_CHARS + 2
    for i in range(9):
        r = s.call(ex(0, NODE_SET, {"key": "big%d" % i, "value": val}, expected=0))
        R.check("big row %d stored" % i, r.status == "ok" and r.revision == 1, r.raw[:120])
    fits = MAX_SCAN // stored
    r = s.call(qy(0, "zzz"))
    want = ('{"v":1,"status":"incomplete","keys":[],"complete":false,"reason":"Bytes","visited":%d,"scanned":%d,"steps":' % (fits, fits * stored)).encode()
    R.check("byte cap stops before the row that would exceed it", r.raw.startswith(want) and re.fullmatch(rb"\d+\}", r.raw[len(want):]) is not None, (r.raw, want))
    r = s.call(qy(0, "^a"))
    R.check("hits before the byte cap are preserved", r.j is not None and r.j.get("keys") == ["big%d" % i for i in range(fits)] and r.j.get("reason") == "Bytes" and r.j.get("complete") is False, r.raw[:300])
    stop(s)

    keys = [f"boundary{i}" for i in range(9)]
    # A set also charges the key and two timestamps. Use the admitted large
    # rows above and vary the final value around the separate query budget.
    scanned = 8 * len(enc(val))
    for delta in (-1, 0, 1):
        tail = MAX_SCAN + delta - scanned
        root = ctx.root(f"bytes-boundary-{tail}")
        values = [val] * 8 + ["a" * (tail - 2)]
        total = scanned + len(enc(values[-1]))
        R.check("fixture counts encoded bytes including both quotes", total == MAX_SCAN + delta, total)
        s = start(ctx, f"bytes-boundary-{tail}:seed", root, clients=CLIENTS3[:1])
        if delta == -1:
            oversized = s.call(ex(0, NODE_SET, {"key": "oversized", "value": "a" * (999_990 - 2)}, expected=0))
            R.check("the set budget includes the key and timestamps", oversized.raw == err_reply("Too_Large"),
                    oversized.raw[:120])
        for key, value in zip(keys, values):
            r = s.call(ex(0, NODE_SET, {"key": key, "value": value}, expected=0))
            R.check(f"bytes {total}: stored {key}", r.status == "ok" and r.revision == 1, r.raw[:120])
        stop(s)
        s = start(ctx, f"bytes-boundary-{tail}:query", root, clients=CLIENTS3[:1], mode="open")
        r = s.call(qy(0, "^a"))
        if delta <= 0:
            R.check(f"bytes {total}: all nine rows complete", r.j is not None and r.j.get("keys") == keys
                    and r.j.get("status") == "ok" and r.j.get("complete") is True and r.j.get("visited") == 9
                    and r.j.get("scanned") == total and r.j.get("reason") == "None", r.raw[:300])
        else:
            R.check("one byte over: stop before charging the ninth row", r.j is not None
                    and r.j.get("status") == "incomplete" and r.j.get("keys") == keys[:8]
                    and r.j.get("complete") is False and r.j.get("reason") == "Bytes"
                    and r.j.get("visited") == 8 and r.j.get("scanned") == 7_200_016, r.raw[:300])
        stop(s)


def sc_call_cap(ctx):
    """At most 4096 calls after registration, then Invalid and exit 2."""
    R = ctx.rep
    s = start(ctx, "callcap", ctx.root("callcap"), clients=CLIENTS3[:1])
    want = ok_reply(0, out_get(WF_A, "k", None, found=False))
    frame = enc(ex(0, NODE_GET, {"key": "k"}))
    bad = 0
    for _ in range(MAX_CALLS):
        r = s.call(frame)
        if r.raw != want:
            bad += 1
    R.check("4096 calls all answered exactly", bad == 0, bad)
    R.check("one owner pid for all 4096 calls", children_of(s.p.pid) == [s.child], (children_of(s.p.pid), s.child))
    r = s.call(frame)
    R.check("call 4097 is Invalid", r.raw == err_reply("Invalid"), r.raw)
    stop_with(s, 2)


def sc_frame_caps(ctx):
    """Request frame cap: exactly 2100000 bytes is read, one over and zero are Invalid."""
    R = ctx.rep
    s = start(ctx, "caps", ctx.root("caps"), clients=CLIENTS3[:1])
    base = enc(ex(0, NODE_GET, {"key": "k"}))
    pad = MAX_REQUEST - len(base)
    body = base[:-1] + b" " * pad + b"}"
    R.check("padded frame is exactly the cap", len(body) == MAX_REQUEST, len(body))
    r = s.call(body)
    s.expect("frame of exactly 2100000 bytes is served", r, ok_reply(0, out_get(WF_A, "k", None, found=False)))
    s.send((MAX_REQUEST + 1).to_bytes(4, "big"))
    try:
        body = s.recv()
    except (Eof, Timeout) as e:
        body = repr(e).encode()
    R.check("length 2100001 is Invalid before any body", body == err_reply("Invalid"), body)
    stop_with(s, 2)
    for name, blob in (("zero length", b"\x00\x00\x00\x00"), ("max length", b"\xff\xff\xff\xff")):
        s = start(ctx, "caps:" + name, ctx.root("caps"), clients=CLIENTS3[:1])
        s.send(blob)
        try:
            body = s.recv()
        except (Eof, Timeout) as e:
            body = repr(e).encode()
        R.check("%s is Invalid" % name, body == err_reply("Invalid"), body)
        stop_with(s, 2)


def sc_maxima(ctx):
    """64 bindings, 64 shares, 128 byte principal, 512 byte workflow and slot bounds."""
    R = ctx.rep
    clients = [("w%02d" % i, "get,set", ["s%d" % j for j in range(MAX_SHARED)] if i == 0 else ["only%d" % i]) for i in range(MAX_CLIENTS)]
    clients[1] = ("W" * MAX_SCOPE, "get,set", [])
    principal = "p" * MAX_PRINCIPAL
    s = start(ctx, "maxima", ctx.root("maxima"), clients=clients, principal=principal)
    r = s.call(ex(63, NODE_GET, {"key": "k"}))
    s.expect("slot 63 answers for its workflow", r, ok_reply(0, out_get("w63", "k", None, found=False)))
    r = s.call(ex(1, NODE_SET, {"key": "k", "value": 1}, expected=0))
    s.expect("512 byte workflow name writes its own scope", r, ok_reply(1, out_set("W" * MAX_SCOPE, "k", 1)))
    r = s.call(ex(0, NODE_GET, {"key": "k", "scope": "s63"}))
    s.expect("the 64th share is granted", r, ok_reply(0, out_get("s63", "k", None, found=False)))
    r = s.call(ex(5, NODE_GET, {"key": "k", "scope": "s63"}))
    R.check("another slot does not inherit the shares", r.raw == err_reply("Denied"), r.raw)
    r = s.call(ex(64, NODE_GET, {"key": "k"}))
    R.check("slot 64 is Invalid", r.raw == err_reply("Invalid"), r.raw)
    stop_with(s, 2)


def sc_malformed(ctx):
    """Malformed frames end the session as Invalid, exit 2, and write nothing."""
    R = ctx.rep
    root = ctx.root("malformed")
    good = {"v": 1, "op": "execute", "slot": 0, "node": NODE_SET, "version": "1", "input": {"key": "z", "value": 1}, "config": {}, "expected": 0}

    def text(**over):
        o = dict(good)
        o.update(over)
        return enc(o)

    base = text()
    deep = b"[" * 200 + b"]" * 200
    cases = {
        "not json": b"set it",
        "trailing token": base + b" 1",
        "trailing garbage object": base + b"{}",
        "truncated": base[:-5],
        "duplicate top name": base[:-1] + b',"slot":0}',
        "escaped duplicate top name": base[:-1] + b',"sl\\u006ft":0}',
        "duplicate in input": base.replace(b'"input":{"key":"z","value":1}', b'"input":{"key":"z","key":"y","value":1}'),
        "escaped duplicate in input": base.replace(b'"input":{"key":"z","value":1}', b'"input":{"key":"z","ke\\u0079":"y","value":1}'),
        "duplicate in nested data": base.replace(b'"value":1}', b'"value":1,"data":{"a":{"b":1,"b":2}}}'),
        "duplicate in config": base.replace(b'"config":{}', b'"config":{"x":1,"x":2}'),
        "duplicate in array object": base.replace(b'"value":1}', b'"value":[{"a":1,"a":1}]}'),
        "unknown control member": text(extra=1),
        "forged shadow member": text(kvRoot="x"),
        "version number": text(version=1),
        "version 2 text": text(version="2"),
        "version empty": text(version=""),
        "v string": text(v="1"),
        "v float": base.replace(b'"v":1', b'"v":1.0'),
        "v two": text(v=2),
        "slot text": text(slot="0"),
        "slot float": base.replace(b'"slot":0', b'"slot":0.0'),
        "slot out of range": text(slot=3),
        "slot negative": text(slot=-1),
        "slot overflow": base.replace(b'"slot":0', b'"slot":99999999999999999999'),
        "expected negative": text(expected=-1),
        "expected overflow": base.replace(b'"expected":0', b'"expected":9223372036854775808'),
        "expected float": base.replace(b'"expected":0', b'"expected":0.5'),
        "expected text": text(expected="0"),
        "node number": text(node=5),
        "node empty": text(node=""),
        "op number": text(op=5),
        "op unknown": text(op="exec"),
        "input array": text(input=[1]),
        "input null": text(input=None),
        "config null": text(config=None),
        "missing input": enc({k: v for k, v in good.items() if k != "input"}),
        "missing config": enc({k: v for k, v in good.items() if k != "config"}),
        "missing node": enc({k: v for k, v in good.items() if k != "node"}),
        "lone high surrogate": base.replace(b'"value":1', b'"value":"\\ud800"'),
        "lone low surrogate": base.replace(b'"value":1', b'"value":"\\udc00"'),
        "bad escape": base.replace(b'"value":1', b'"value":"SECRETVALUE\\q"'),
        "short unicode escape": base.replace(b'"value":1', b'"value":"\\u12"'),
        "invalid utf8": base.replace(b'"value":1', b'"value":"\xffSECRETVALUE"'),
        "overlong utf8": base.replace(b'"value":1', b'"value":"\xc0\x80"'),
        "nan": base.replace(b'"value":1', b'"value":NaN'),
        "infinity": base.replace(b'"value":1', b'"value":Infinity'),
        "huge exponent": base.replace(b'"value":1', b'"value":1e999'),
        "nesting 200": base.replace(b'"value":1', b'"value":' + deep),
        "nesting in data": base.replace(b'"value":1', b'"value":1,"data":' + deep),
        "empty object": b"{}",
        "array frame": b"[]",
        "number frame": b"1",
        "single quotes": base.replace(b'"', b"'"),
    }
    sentinel_ok = 0
    for name, body in cases.items():
        s = start(ctx, "malformed:" + name, root, clients=CLIENTS3[:1], mode="create" if sentinel_ok == 0 else "open")
        sentinel_ok += 1
        try:
            r = s.call(body)
            raw = r.raw
        except (Eof, Timeout) as e:
            raw = repr(e).encode()
        R.check("malformed %s: Invalid" % name, raw == err_reply("Invalid"), raw)
        s.finish()
        R.check("malformed %s: exit 2" % name, s.code == 2, (s.code, s.err))
    s = start(ctx, "malformed:verify", root, clients=CLIENTS3[:1], mode="open")
    r = s.call(ex(0, NODE_GET, {"key": "z"}))
    s.expect("sentinel key was never written", r, ok_reply(0, out_get(WF_A, "z", None, found=False)))
    r = s.call(ex(0, NODE_LIST, {}))
    s.expect("no key exists after every malformed frame", r, ok_reply(0, out_list(WF_A, [])))
    r = s.call(ex(0, NODE_SET, {"key": "z", "value": 1}, expected=0))
    s.expect("the fence is still zero", r, ok_reply(1, out_set(WF_A, "z", 1)))
    stop(s)


def owner_on_socket(ctx, args, arrange):
    """Run one private owner with a connected control socket as its descriptor 3.

    arrange(peer) puts the peer in its final state before the spawn, so nothing
    races the child's startup. Whatever the checker itself had on descriptor 3
    is put back. Returns (status, stdout, stderr), or None on a timeout.
    """
    pair = socket.socketpair()
    high = []  # the same two ends, above descriptor 3
    saved = None  # (copy, inheritable) of the checker's own descriptor 3
    installed = False
    try:
        for end in pair:
            high.append(socket.socket(fileno=fcntl.fcntl(end.fileno(), fcntl.F_DUPFD_CLOEXEC, 10)))
        for end in pair:
            end.close()  # before looking at 3: the pair itself may have held it
        peer, control = high
        try:
            inheritable = os.get_inheritable(3)
        except OSError:
            pass  # descriptor 3 is free
        else:
            saved = (fcntl.fcntl(3, fcntl.F_DUPFD_CLOEXEC, 10), inheritable)
        os.dup2(control.fileno(), 3)
        installed = True
        control.close()
        arrange(peer)
        p = subprocess.Popen([ctx.exe] + args, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=ctx.env, cwd=str(ctx.home), pass_fds=(3,), close_fds=True)
        ctx.spawned.append(p)
        try:
            out, err = p.communicate(timeout=EXIT_WAIT)
            return p.returncode, out, err
        except subprocess.TimeoutExpired:
            return None
        finally:
            if p.poll() is None:
                p.kill()
                p.communicate()
    finally:
        if saved is not None:
            if installed:
                os.dup2(saved[0], 3, inheritable=saved[1])
            os.close(saved[0])
        elif installed:
            os.close(3)
        for sock in (*pair, *high):
            sock.close()


def sc_contention(ctx):
    """A competing open fails while the first owner serves, leaves it untouched, leaves no child."""
    R = ctx.rep
    root = ctx.root("lock")
    s1 = start(ctx, "lock:first", root)
    r = s1.call(ex(0, NODE_SET, {"key": "k", "value": "held"}, expected=0))
    s1.expect("first owner writes", r, ok_reply(1, out_set(WF_A, "k", "held")))
    kid = s1.child
    for mode in ("open", "create"):
        s2 = start(ctx, "lock:second-" + mode, root, mode=mode, expect_ready=False)
        t0 = time.monotonic()
        r = s2.call(REGISTER)
        R.check("competing %s is Unavailable" % mode, r.raw == err_reply("Unavailable"), r.raw)
        R.check("competing %s fails within the startup bound" % mode, time.monotonic() - t0 < 25, time.monotonic() - t0)
        s2.finish()
        R.check("competing %s exits 1" % mode, s2.code == 1, (s2.code, s2.err))
        R.check("competing %s leaves no helper behind" % mode, children_of(s2.p.pid) == [], "")
        r = s1.call(ex(0, NODE_GET, {"key": "k"}))
        s1.expect("first owner unaffected after competing %s" % mode, r, ok_reply(1, out_get(WF_A, "k", "held")))
        R.check("first owner pid unchanged after competing %s" % mode, children_of(s1.p.pid) == [kid], children_of(s1.p.pid))
    stop(s1)
    s = start(ctx, "lock:reacquired", root, mode="open")
    r = s.call(ex(0, NODE_GET, {"key": "k"}))
    s.expect("lock reacquired and state whole", r, ok_reply(1, out_get(WF_A, "k", "held")))
    stop(s)
    # open never initializes a missing store
    empty = ctx.root("emptystore")
    s = start(ctx, "lock:open missing", empty, mode="open", expect_ready=False)
    r = s.call(REGISTER)
    R.check("open on a missing store is Unavailable", r.raw == err_reply("Unavailable"), r.raw)
    s.finish()
    R.check("open on a missing store exits 1", s.code == 1, (s.code, s.err))
    R.check("open never created a database", not os.path.exists(os.path.join(empty, "records.sqlite")), os.listdir(empty))
    # Private owner mode is guarded.
    for name, args, want in (("extra tail", ["__records-owner", "extra"], 64), ("two diags", ["__records-owner", "--diag", "--diag"], 64), ("wrong diag", ["__records-owner", "--Diag"], 64)):
        s = Session(ctx, args, "owner:" + name)
        s.close_stdin()
        s.finish()
        R.check("private owner %s exits %d with no output" % (name, want), s.code == want and s.rest == b"" and s.err == b"", (s.code, s.rest, s.err))
    s = Session(ctx, ["__records-owner"], "owner:no descriptors")
    s.close_stdin()
    s.finish()
    R.check("private owner without inherited descriptors exits 65", s.code == 65 and s.rest == b"" and s.err == b"", (s.code, s.rest, s.err))
    s = Session(ctx, ["__records-owner", "--diag"], "owner:diag")
    s.close_stdin()
    s.finish()
    R.check("private owner diag speaks one fixed word on stderr only", s.code == 65 and s.rest == b"" and s.err == b"noko: records owner: control\n", (s.code, s.rest, s.err))
    # Over a connected control socket, a bad CONFIG header and an orderly EOF
    # are separate handshake failures. Neither reaches a store open. The peer
    # stays open: a disconnected socket is refused earlier, at link open.
    for name, args, arrange, word in (
        ("private owner with a malformed CONFIG header exits 70 silently",
         ["__records-owner"], lambda peer: peer.sendall(b"\xff" * 8), b""),
        ("private owner diag at orderly control EOF exits 70 as handshake",
         ["__records-owner", "--diag"], lambda peer: peer.shutdown(socket.SHUT_WR), b"noko: records owner: handshake\n"),
    ):
        got = owner_on_socket(ctx, args, arrange)
        R.check(name, got == (70, b"", word), "timeout" if got is None else got)


def sc_faults(ctx):
    """Broken stdout, truncated input, lost owner, lost parent: exits, reaping, lock, whole state."""
    R = ctx.rep

    def reopen_get(name, root, key, value, rev):
        s = start(ctx, name, root, mode="open")
        r = s.call(ex(0, NODE_GET, {"key": key}))
        if rev == 0:
            s.expect("%s: key absent" % name, r, ok_reply(0, out_get(WF_A, key, None, found=False)))
        else:
            s.expect("%s: key whole at revision %d" % (name, rev), r, ok_reply(rev, out_get(WF_A, key, value)))
        stop(s)

    # stdout broken before the ready reply
    root = ctx.root("brk0")
    s = start(ctx, "fault:stdout before ready", root, expect_ready=False)
    s.close_stdout()
    s.send(framed(REGISTER))
    s.finish()
    R.check("stdout closed before ready: exit 1", s.code == 1, (s.code, s.err))
    reopen_get("fault:after ready write failure", root, "k", None, 0)
    # stdout broken with a mutation in flight: the reply is lost, the commit stands
    root = ctx.root("brk1")
    s = start(ctx, "fault:stdout during call", root)
    s.close_stdout()
    s.send(framed(enc(ex(0, NODE_SET, {"key": "k", "value": "committed"}, expected=0))))
    s.finish()
    R.check("stdout closed during a call: exit 1", s.code == 1, (s.code, s.err))
    reopen_get("fault:committed reply dropped", root, "k", "committed", 1)
    # truncated input after a committed call
    root = ctx.root("trunc")
    s = start(ctx, "fault:truncated input", root)
    r = s.call(ex(0, NODE_SET, {"key": "k", "value": "kept"}, expected=0))
    R.check("truncation seed", r.status == "ok", r.raw)
    s.send((100).to_bytes(4, "big") + b'{"v":1,"op"')
    s.close_stdin()
    s.finish()
    R.check("truncated input: exit 1 and no reply", s.code == 1 and s.rest == b"", (s.code, s.rest, s.err))
    reopen_get("fault:after truncated input", root, "k", "kept", 1)
    # lost owner, read and mutation
    for kind in ("read", "mutation", "zero mutation"):
        root = ctx.root("lost")
        s = start(ctx, "fault:lost owner %s" % kind, root)
        r = s.call(ex(0, NODE_SET, {"key": "k", "value": "before"}, expected=0))
        R.check("lost owner seed", r.status == "ok", r.raw)
        kid = s.child
        kill_owner(ctx, s, kid, "fault:lost owner %s" % kind)
        end = time.monotonic() + 10
        while time.monotonic() < end:
            state = pid_state(kid)
            if state is None or state.startswith("Z"):
                break
            time.sleep(0.02)
        if kind == "read":
            r = s.call(ex(0, NODE_GET, {"key": "k"}))
            R.check("lost owner read replies No_Reply", r.raw == err_reply("No_Reply"), r.raw)
        elif kind == "mutation":
            r = s.call(ex(0, NODE_SET, {"key": "k", "value": "after"}, expected=1))
            R.check("lost owner mutation replies Unknown_Outcome", r.raw == err_reply("Unknown_Outcome"), r.raw)
        else:
            r = s.call(ex(0, NODE_SET, {"key": "k2", "value": "after"}, expected=0))
            R.check("lost owner explicit-zero write replies a lost read or Unknown_Outcome", r.raw in (err_reply("No_Reply"), err_reply("Unknown_Outcome")), r.raw)
            ctx.rep.note("lost owner explicit-zero write -> %s" % r.status)
        s.finish()
        R.check("lost owner %s: session exits 1" % kind, s.code == 1, (s.code, s.err))
        reopen_get("fault:after lost owner %s" % kind, root, "k", "before", 1)
    # lost parent: SIGKILL of the checker's own noko parent stops the owner
    root = ctx.root("orphan")
    s = start(ctx, "fault:parent loss", root)
    r = s.call(ex(0, NODE_SET, {"key": "k", "value": "orphaned"}, expected=0))
    R.check("parent loss seed", r.status == "ok", r.raw)
    kid = s.child
    s.p.kill()
    s.p.wait()
    gone = wait_gone(kid, PARENT_LOSS_WAIT)
    R.check("owner stops after its parent disappears", gone, pid_state(kid))
    if not gone:
        # The parent is dead, so the owner is now reparented: verify the same
        # start time and command, and that it is no longer a child of the parent.
        now = proc_identity(kid)
        want = s.child_ident
        if (isinstance(kid, int) and kid > 0 and kid == s.child and want is not None and now is not None
                and now[0] != os.getpid() and now[1] == want[1] and now[2] == want[2]):
            try:
                os.kill(kid, signal.SIGKILL)
            except OSError:
                pass
        else:
            R.check("fault:parent loss: owner identity verified before SIGKILL", False, (kid, want, now))
        wait_gone(kid, REAP_WAIT)
    s.finish()
    reopen_get("fault:after parent loss", root, "k", "orphaned", 1)


def wait_gone_all(s):
    if s.child is not None:
        return wait_gone(s.child, REAP_WAIT)
    return True


def sc_stalls(ctx):
    """The 10 second frame deadline covers idle waits and partial frames. Both run together."""
    R = ctx.rep
    ra, rb = ctx.root("idle"), ctx.root("partial")
    a = start(ctx, "stall:idle", ra, clients=CLIENTS3[:1])
    r = a.call(ex(0, NODE_SET, {"key": "k", "value": "a"}, expected=0))
    R.check("idle seed", r.status == "ok", r.raw)
    b = start(ctx, "stall:partial", rb, clients=CLIENTS3[:1])
    r = b.call(ex(0, NODE_SET, {"key": "k", "value": "b"}, expected=0))
    R.check("partial seed", r.status == "ok", r.raw)
    t0 = time.monotonic()
    b.send((60).to_bytes(4, "big") + b'{"v":1,"op"')
    for name, s in (("idle", a), ("partial", b)):
        if not s.wait_exit(FRAME_DEADLINE + 15):
            R.check("stall %s ends within the deadline plus slack" % name, False, "still running")
    elapsed = time.monotonic() - t0
    R.check("stall ends near the 10 second deadline (took %.1fs)" % elapsed, FRAME_DEADLINE - 1.5 <= elapsed <= FRAME_DEADLINE + 8, elapsed)
    for name, s, root, val in (("idle", a, ra, "a"), ("partial", b, rb, "b")):
        s.finish()
        R.check("stall %s: exit 1 without a reply" % name, s.code == 1 and s.rest == b"", (s.code, s.rest, s.err))
        s2 = start(ctx, "stall:%s reopen" % name, root, clients=CLIENTS3[:1], mode="open")
        r = s2.call(ex(0, NODE_GET, {"key": "k"}))
        s2.expect("stall %s: state whole" % name, r, ok_reply(1, out_get(WF_A, "k", val)))
        stop(s2)


SCENARIOS = [
    sc_argv, sc_stdio_guard, sc_first_frame, sc_register_twice, sc_core, sc_scopes, sc_races, sc_list,
    sc_pages, sc_unicode, sc_query, sc_frame_caps, sc_maxima, sc_malformed, sc_contention, sc_faults,
    sc_call_cap, sc_stalls, sc_exhaustion,
]

UNVERIFIED = [
    "Revision overflow at the signed 64-bit maximum: no input reaches 2^63-1 through the CLI; large fences are only checked as expected-value inputs (9223372036854775807 accepted, 9223372036854775808 refused), never as a returned fence.",
    "Query exhaustion by Transitions (16,000,000 steps) and Interrupted: no pattern and fixture pair is derivable from the design with a guaranteed step count; only Rows and Bytes are driven.",
    "Exact step counts of query replies: only presence of a non-negative integer is checked.",
    "Byte edges of the 1,000,000 input, config, rendered value and stored-record layers, the 4,000,000 output cap, template expansion and depth 64/65: not driven here.",
    "Hot journal recovery, interrupted sync, precommit exit and postcommit lost reply at the SQLite layer: only a dropped reply after a real commit (closed stdout) and a killed owner between calls are driven.",
    "Private owner invocation with a valid CONFIG frame plus an extra inherited descriptor, and a wrong directory identity: only bad tails, no descriptors, and a connected control socket with a malformed header or an orderly EOF are driven; a disconnected peer is not.",
    "Reply cap 4,100,000 and a reply that does not fit (Too_Large): no fixture reaches it within the 1,000,000 stored-cost budget.",
    "Allocation-failure paths and short writes: the checked package-main tests own them.",
    "Exact routes against old help, workflow serve/run and work serve: only the records pair and its bare tail are exercised.",
    "Concurrent separate R6 client processes: the parent serializes one pipe; the barrier here pipelines two bound clients on one parent. Separate-process racing stays with the R6 regression.",
    "Direct unbound or wrong-workflow execution: reachable only through the in-process workflow API, not through the CLI frame.",
]


def sha256_of(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def run_mode(label, exe, run_dir, deadline):
    base = run_dir / label
    home = base / "home"
    tmp = base / "tmp"
    for d in (base, home, tmp):
        d.mkdir(mode=0o700, parents=True, exist_ok=True)
    env = {"HOME": str(home), "TMPDIR": str(tmp), "TMP": str(tmp), "TEMP": str(tmp), "PATH": "/usr/bin:/bin", "LC_ALL": "C"}
    rep = Report(label)
    ctx = Ctx(label, exe, base, env, rep, deadline)
    ctx.home = home
    ctx.secrets = [SECRET]
    for fn in SCENARIOS:
        before = (rep.passed, rep.failed)
        t0 = time.monotonic()
        try:
            fn(ctx)
        except Timeout as e:
            rep.check("%s completes" % fn.__name__, False, "timeout: %s" % e)
        except Eof as e:
            rep.check("%s completes" % fn.__name__, False, "unexpected end of reply stream, partial %r" % (e.partial,))
        except Exception:
            rep.check("%s completes" % fn.__name__, False, traceback.format_exc())
        live = [p.pid for p in ctx.spawned if p.poll() is None]
        for p in ctx.spawned:
            if p.poll() is None:
                p.kill()
                p.wait()
        if live:
            rep.check("%s leaves no running parent" % fn.__name__, False, live)
        log("[%s] %-18s checks +%d failed +%d  %.1fs" % (label, fn.__name__, rep.passed - before[0], rep.failed - before[1], time.monotonic() - t0))
    leaked = [pid for pid in ctx.kids if pid_state(pid) is not None]
    for pid in leaked:
        want = ctx.kid_idents.get(pid)
        now = proc_identity(pid)
        if pid > 0 and want is not None and now is not None and now[1] == want[1] and now[2] == want[2]:
            try:
                os.kill(pid, signal.SIGKILL)
            except OSError:
                pass
        else:
            rep.check("leaked owner %d: identity verified before SIGKILL" % pid, False, (want, now))
    rep.check("no owner pid survives the mode", not leaked, leaked)
    log("[%s] sessions=%d owner_children=%d reaped_confirmed=%d leaked=%d" % (label, ctx.sessions, ctx.children, ctx.reaped, len(leaked)))
    return ctx


def main(argv):
    if len(argv) != 3:
        print("usage: process_check.py NOKO_NONE NOKO_SPEED", file=sys.stderr)
        return 2
    exes = []
    for label, arg in check_modes.given((("none", argv[1]), ("speed", argv[2]))):
        path = Path(arg).resolve()
        if not path.is_file() or not os.access(path, os.X_OK):
            print("process_check: %s executable missing or not executable" % label, file=sys.stderr)
            return 2
        exes.append((label, str(path), sha256_of(path)))
    # The build root is resolved before HOME changes.
    got = subprocess.run([sys.executable, "-I", "-B", str(ODIN_PATHS)], capture_output=True, text=True, timeout=60, check=False)
    if got.returncode != 0 or not got.stdout.strip():
        print("process_check: scripts/odin_paths.py failed", file=sys.stderr)
        return 2
    root = Path(got.stdout.strip()).resolve()
    made = subprocess.run(["/usr/bin/mktemp", "-d", str(root) + "/run.XXXXXXXX"], capture_output=True, text=True, timeout=60, check=False)
    if made.returncode != 0 or not made.stdout.strip():
        print("process_check: mktemp -d failed", file=sys.stderr)
        return 2
    run_dir = Path(made.stdout.strip()).resolve()
    ok = run_dir.parent == root and re.fullmatch(r"run\.[A-Za-z0-9_]{8}", run_dir.name) is not None
    if not ok:
        print("process_check: unexpected run directory name", file=sys.stderr)
        shutil.rmtree(run_dir, ignore_errors=True)
        return 2
    os.chmod(run_dir, 0o700)
    for k in ("HOME", "TMPDIR", "TMP", "TEMP"):
        os.environ[k] = str(run_dir / "self")
    (run_dir / "self").mkdir(mode=0o700)
    started = time.monotonic()
    deadline = started + GLOBAL_LIMIT
    failed = 0
    passed = 0
    ctxs = []
    try:
        for label, exe, digest in exes:
            log("mode %s: %s sha256=%s" % (label, exe, digest))
        for label, exe, digest in exes:
            ctx = run_mode(label, exe, run_dir, deadline)
            ctxs.append(ctx)
            passed += ctx.rep.passed
            failed += ctx.rep.failed
        for label, exe, digest in exes:
            same = sha256_of(exe) == digest
            if not same:
                failed += 1
                log("FAIL [%s] executable hash changed during the run" % label)
    finally:
        for ctx in ctxs:
            for p in ctx.spawned:
                if p.poll() is None:
                    p.kill()
                    p.wait()
        shutil.rmtree(run_dir, ignore_errors=True)
    removed = not run_dir.exists()
    if not removed:
        failed += 1
        log("FAIL run directory was not removed")
    for ctx in ctxs:
        for note in ctx.rep.notes:
            log("observed [%s] %s" % (ctx.label, note))
    log("unverified scenarios:")
    for item in UNVERIFIED:
        log("  - " + item)
    log("totals: checks passed=%d failed=%d sessions=%d owner_children=%d reaped=%d scenarios=%d modes=%d elapsed=%.1fs run_dir_removed=%s"
        % (passed, failed, sum(c.sessions for c in ctxs), sum(c.children for c in ctxs), sum(c.reaped for c in ctxs), len(SCENARIOS), len(ctxs), time.monotonic() - started, removed))
    return 0 if failed == 0 and len(ctxs) == len(exes) else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv))
