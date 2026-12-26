#!/usr/bin/env python3
"""Deterministic local acceptance run for `noko storage`.

Runs the real built `noko` host with the real built `noko-storage` sibling, and isolated
fixture workers, against synthetic private directories. No network, no live S3, no real
user data. Every verb is driven through inherited descriptors: a checked private directory
and a grant pipe that stays open and silent while authority lasts.

Build assumptions (this script never builds anything)
  mise run build:noko     leaves .raven/bin/noko and .raven/bin/noko-storage (-o:speed)
  Debug pair, built into one private directory under the scratch root, for example:
    odin build odin/cmd/noko-storage -vet -vet-packages:main,storage -out:DIR/noko-storage
    odin build odin/cmd/noko -vet -vet-packages:main,storagecli -out:DIR/noko
  macOS only. Python 3.9 or newer. Descriptors 3 and 4 must be closed in this process.

Usage (from the repository root)
  python3 -B tests/storage_soko/local/run.py [--bin-dir DIR] [--noko PATH] [--worker PATH]
                                              [--only TEXT] [--list] [--keep]
  --bin-dir  directory holding noko and noko-storage, default .raven/bin
  --noko / --worker  explicit binaries, for example a debug pair
  --only     run the cases whose name contains TEXT
  --list     print case names and exit
  --keep     keep the private run directory for inspection

Both binaries are copied into one run directory first, so the sibling lookup is exact.
Scratch space is a new `run.XXXXXXXX` directory under the root that scripts/odin_paths.py
prints. Only that directory is removed at exit. Exit 0 means every case passed, 1 means a
case failed and 2 means a setup problem.

Deterministic synchronisation: fixture workers write marker files, and the script polls for
them with a bounded wait. Revocation, cancellation and expiry then happen at a known phase.
Layout assumption: Soko stores an object at <dir>/store/<bucket>/<key>. The roundtrip case
checks it first, so one failure names a changed layout.
"""
import argparse
import collections
import contextlib
import errno
import fcntl
import hashlib
import json
import os
import re
import select
import shlex
import shutil
import signal
import stat
import subprocess
import sys
import tempfile
import threading
import time
import traceback
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import wirelib as w  # noqa: E402

REPO = HERE.parents[2]
BUCKET = "testbucket"
OWNER = 7
GEN = 3
USAGE = b"noko: error: invalid storage arguments, see noko storage --help\n"
PAIR = re.compile(rb"(\d+)\t([\x21-\x7e]{1,64})\n")
STAGE = ".soko-tmp-"

RUN_DIR = ""
NOKO = ""
WORKER = ""
POISON = ""
CASES = []


def case(fn):
    CASES.append(fn)
    return fn


def die(msg):
    print("setup: " + msg, file=sys.stderr)
    sys.exit(2)


# ----------------------------------------------------------------------------- helpers

def blob(n, tag=b"noko"):
    return hashlib.shake_256(tag).digest(n) if n else b""


def lift(fd):
    """Moves a descriptor to 10 or above, close on exec, and closes the original."""
    new = fcntl.fcntl(fd, fcntl.F_DUPFD_CLOEXEC, 10)
    os.close(fd)
    return new


class Sys:
    """The descriptor and process calls a launch makes. Controls refuse single ones."""

    def pipe(self):
        return os.pipe()

    def open(self, path, flags):
        return os.open(path, flags)

    def dup_high(self, fd):
        """A close-on-exec duplicate at 10 or above."""
        return fcntl.fcntl(fd, fcntl.F_DUPFD_CLOEXEC, 10)

    def dup_to(self, fd, slot):
        os.dup2(fd, slot, inheritable=True)

    def close(self, fd):
        os.close(fd)

    def write(self, fd, data):
        return os.write(fd, data)

    def popen(self, argv, **kw):
        return subprocess.Popen(argv, **kw)


class Owned:
    """The descriptors a launch must close, each exactly once."""

    def __init__(self, sys_):
        self.sys, self.fds = sys_, []

    def take(self, fd):
        self.fds.append(fd)
        return fd

    def pipe(self):
        reader, writer = self.sys.pipe()
        return self.take(reader), self.take(writer)

    def dup_high(self, fd):
        """A high duplicate of a borrowed descriptor."""
        return self.take(self.sys.dup_high(fd))

    def lift(self, fd):
        """Moves an owned descriptor to 10 or above."""
        high = self.dup_high(fd)
        self.close(fd)
        return high

    def map(self, fd, slot):
        self.sys.dup_to(fd, slot)
        self.take(slot)

    def give(self, fd):
        """Hands the descriptor to another owner."""
        self.fds.remove(fd)
        return fd

    def close(self, fd):
        # Ownership ends first, so a reused number is never closed twice.
        self.fds.remove(fd)
        self.sys.close(fd)

    def close_all(self):
        """Tries every close and reports the first failure."""
        failed = None
        while self.fds:
            try:
                self.close(self.fds[-1])
            except OSError as error:
                failed = failed or error
        if failed is not None:
            raise failed


def write_all(fd, data, write=os.write):
    view = memoryview(data)
    while view:
        n = write(fd, view)
        if n <= 0:
            raise OSError("a write made no progress")
        view = view[n:]


def reap(proc, wait_s=10):
    """Ends a live child, waits for it within a bound and closes the streams still
    open, so a second call releases nothing twice and signals no exited child."""
    try:
        if proc.poll() is None:
            with contextlib.suppress(OSError):  # the bounded wait still runs
                proc.kill()
        proc.wait(timeout=wait_s)
    finally:
        failed = None
        for stream in (proc.stdin, proc.stdout, proc.stderr):
            try:
                if stream is not None and not stream.closed:
                    stream.close()
            except BrokenPipeError:
                pass
            except OSError as error:
                failed = failed or error
        if failed is not None:
            raise failed


DRAIN_S = 10  # what a killed child gets to close its streams and be reaped


def also(failure, error):
    """Records a later error of a cleanup on the failure that stays."""
    failure.secondary = getattr(failure, "secondary", []) + [error]


@contextlib.contextmanager
def releasing(*steps):
    """Runs the body, then every step, each even after an earlier one failed. The
    first failure is raised; later ones are recorded on it."""
    first = None
    try:
        yield
    except BaseException as error:
        first = error
    for step in steps:
        try:
            step()
        except Exception as error:
            if first is None:
                first = error
            else:
                also(first, error)
    if first is not None:
        raise first


class HarnessTimeout(Exception):
    """The harness's own limit passed, which fails the case whatever the child
    said: no result of such a run is used. An application reply named timeout is
    ordinary output and never raises this."""

    def __init__(self, proc, secondary=()):
        super().__init__("the harness timed out")
        self.proc, self.secondary = proc, list(secondary)

    @property
    def code(self):
        """The confirmed exit status, or None while the exit is unconfirmed."""
        return self.proc.returncode

    def __str__(self):
        code = "unconfirmed" if self.code is None else str(self.code)
        return "the harness timed out: exit %s, cleanup errors %r" % (code, self.secondary)


def finish_host(proc, data, timeout):
    """communicate under a limit. After a timeout a live child is killed and
    drained within DRAIN_S, an exited one is not signalled, and HarnessTimeout is
    raised. The final reap and the streams stay with the owner of the child."""
    try:
        return proc.communicate(data, timeout=timeout)
    except subprocess.TimeoutExpired as first:
        secondary = []
        if proc.poll() is None:
            try:
                proc.kill()
            except OSError as error:
                secondary.append(error)
        try:
            proc.communicate(timeout=DRAIN_S)
        except (subprocess.TimeoutExpired, OSError, ValueError) as error:
            secondary.append(error)
        raise HarnessTimeout(proc, secondary) from first


class DirectWorker:
    """A worker started on the contract descriptors, and its grant writer."""

    def __init__(self, proc, owned, writer):
        self.proc, self.owned, self.writer = proc, owned, writer

    def send(self, data):
        write_all(self.writer, data, self.owned.sys.write)

    def shut(self):
        if self.writer is not None:
            fd, self.writer = self.writer, None
            self.owned.close(fd)


@contextlib.contextmanager
def direct_worker(tree, argv, sys_=None):
    """Starts argv with the tree on 3 and the grant reader on 4, which must be free.
    Leaving the block closes the writer and ends, reaps and drains the child."""
    sys_ = sys_ or Sys()
    owned, proc = Owned(sys_), None

    def end():
        if proc is not None:
            reap(proc)

    with releasing(owned.close_all, end):
        reader, writer = owned.pipe()
        # Both ends leave the low numbers before either slot is mapped.
        reader, writer = owned.lift(reader), owned.lift(writer)
        directory = owned.dup_high(tree.fd)
        owned.map(directory, 3)
        owned.map(reader, 4)
        proc = sys_.popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          pass_fds=(3, 4), env={}, close_fds=True)
        for fd in (3, 4, reader, directory):
            owned.close(fd)
        yield DirectWorker(proc, owned, writer)


class Recording(Sys):
    """Records what a launch acquires and releases, and refuses the nth call of one kind.
    A refused close still releases the descriptor, so a control leaks nothing."""

    def __init__(self, refuse="", nth=1):
        self.refuse, self.nth = refuse, nth
        self.calls = collections.Counter()
        self.taken, self.closed, self.procs = [], [], []

    def _call(self, name):
        self.calls[name] += 1
        if name == self.refuse and self.calls[name] == self.nth:
            raise OSError(errno.EMFILE, "refused " + name)

    def pipe(self):
        self._call("pipe")
        ends = super().pipe()
        self.taken += ends
        return ends

    def open(self, path, flags):
        self._call("open")
        fd = super().open(path, flags)
        self.taken.append(fd)
        return fd

    def dup_high(self, fd):
        self._call("dup_high")
        high = super().dup_high(fd)
        self.taken.append(high)
        return high

    def dup_to(self, fd, slot):
        self._call("dup_to")
        super().dup_to(fd, slot)
        self.taken.append(slot)

    def close(self, fd):
        self.closed.append(fd)
        super().close(fd)
        self._call("close")

    def write(self, fd, data):
        self._call("write")
        return super().write(fd, data)

    def popen(self, argv, **kw):
        self._call("popen")
        proc = super().popen(argv, **kw)
        self.procs.append(proc)
        return proc


def refused(c, what, action):
    try:
        action()
    except OSError:
        return
    c.ok(False, what + ": the failure was not reported")


def released(c, sys_, tree, what):
    """Every acquired end was closed once, the borrowed tree is open and nothing runs."""
    c.eq(sorted(sys_.closed), sorted(sys_.taken), what + ": each end released once")
    c.ok(tree.fd not in sys_.closed and fd_open(tree.fd), what + ": the tree descriptor was closed")
    c.ok(not fd_open(3) and not fd_open(4), what + ": slots 3 and 4 are not free")
    for proc in sys_.procs:
        c.ok(proc.returncode is not None, what + ": child not reaped")
        c.ok(all(s.closed for s in (proc.stdin, proc.stdout, proc.stderr)), what + ": a stream stayed open")


def fl(slug, cause=None):
    return ("noko: error: storage " + slug + (" after " + cause if cause else "") + "\n").encode()


class R:
    def __init__(self, code, out, err):
        self.code, self.out, self.err = code, out, err

    def triple(self):
        return (self.code, self.out, self.err)


def snapshot(path):
    """Every entry under path without following links, with a cheap content identity."""
    out = {}
    for base, dirs, files in os.walk(path):
        for name in dirs + files:
            p = os.path.join(base, name)
            st = os.lstat(p)
            rel = os.path.relpath(p, path)
            if stat.S_ISREG(st.st_mode):
                if st.st_size <= 1 << 20:
                    with open(p, "rb") as f:
                        ident = hashlib.sha256(f.read()).hexdigest()
                else:
                    ident = (st.st_size, st.st_mtime_ns)
                out[rel] = ("file", stat.S_IMODE(st.st_mode), ident)
            elif stat.S_ISDIR(st.st_mode):
                out[rel] = ("dir", stat.S_IMODE(st.st_mode), None)
            else:
                out[rel] = ("other", stat.S_IFMT(st.st_mode), None)
    return out


def stages(tree):
    found = []
    for base, dirs, files in os.walk(tree.path):
        found += [os.path.join(base, n) for n in dirs + files if n.startswith(STAGE)]
    return found


def host_env():
    return {"HOME": RUN_DIR, "TMPDIR": RUN_DIR, "TMP": RUN_DIR, "TEMP": RUN_DIR, "PATH": POISON}


def fd_open(fd):
    try:
        fcntl.fcntl(fd, fcntl.F_GETFD)
        return True
    except OSError:
        return False


def wait_marker(path, timeout=15.0):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if os.path.exists(path):
            return True
        time.sleep(0.005)
    return False


def pid_dead(pid):
    for _ in range(150):
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return True
        except PermissionError:
            return False
        time.sleep(0.02)
    return False


# ------------------------------------------------------------------------- case state

class Tree:
    """A private directory with a lifted descriptor and its identity."""

    def __init__(self, path):
        os.mkdir(path, 0o700)
        os.chmod(path, 0o700)
        self.path = path
        self.fd = lift(os.open(path, os.O_RDONLY | os.O_DIRECTORY))
        st = os.fstat(self.fd)
        self.dev = st.st_dev & 0xFFFFFFFF
        self.ino = st.st_ino

    def obj(self, key):
        return os.path.join(self.path, "store", BUCKET, key)

    def close(self):
        if self.fd >= 0:
            os.close(self.fd)
            self.fd = -1


class Case:
    def __init__(self, name):
        self.name = name
        self.errors = []
        self.root = os.path.join(RUN_DIR, name)
        os.mkdir(self.root, 0o700)
        self.trees = []
        self.n = 0
        self._outside = None

    def tree(self):
        self.n += 1
        t = Tree(os.path.join(self.root, "t%d" % self.n))
        self.trees.append(t)
        return t

    def sub(self, name):
        p = os.path.join(self.root, name)
        os.mkdir(p, 0o700)
        return p

    def ok(self, cond, msg):
        if not cond:
            self.errors.append(msg)

    def eq(self, got, want, msg):
        if got != want:
            self.errors.append("%s: got %r, want %r" % (msg, _short(got), _short(want)))

    def outside(self):
        """A sentinel directory beside the trees. Nothing may ever change it."""
        if self._outside is None:
            d = self.sub("outside")
            with open(os.path.join(d, "sentinel.txt"), "wb") as f:
                f.write(b"outside sentinel")
            self._outside = (d, snapshot(d))
        return self._outside[0]

    def outside_intact(self, what=""):
        if self._outside is not None:
            self.eq(snapshot(self._outside[0]), self._outside[1], "outside sentinel changed " + what)

    def close(self):
        for t in self.trees:
            t.close()


def _short(v):
    s = repr(v)
    return s if len(s) < 300 else s[:300] + "..."


# ------------------------------------------------------------------------ host driver

class G:
    """A grant. The directory identity and deadline default from the tree and the clock."""

    def __init__(self, **kw):
        self.bucket, self.prefix, self.verbs = BUCKET, "a/", w.VERBS
        self.max_bytes, self.owner, self.gen = 1 << 20, OWNER, GEN
        self.ttl, self.dev, self.ino, self.deadline_ns, self.verbs_raw = 60.0, None, None, None, None
        for k, v in kw.items():
            if not hasattr(self, k):
                raise AttributeError(k)
            setattr(self, k, v)

    def frame(self, tree):
        dl = self.deadline_ns if self.deadline_ns is not None else time.time_ns() + int(self.ttl * 1e9)
        return w.grant(self.bucket, self.prefix, self.verbs, self.max_bytes, self.owner, self.gen,
                       tree.dev if self.dev is None else self.dev,
                       tree.ino if self.ino is None else self.ino, dl, self.verbs_raw)


class Host:
    """One `noko storage` process with an open grant pipe."""

    def __init__(self, tree, verb, g=None, *, noko=None, stdin=b"", key=None, prefix=None, limit=None,
                 cursor=None, owner=OWNER, gen=GEN, bucket=BUCKET, attempt=1, grant_bytes=None,
                 grant_tail=b"", close_grant=False, raw=None, env=None, grant_file=None, dirfd=None,
                 launcher=None, sys_=None, stdout=None):
        g = g or G()
        self.sys = sys_ or Sys()
        self.stdin, self.w, self.proc = stdin, None, None
        self.thread, self.res, self.failure = None, None, None
        gb = (g.frame(tree) if grant_bytes is None else grant_bytes) + grant_tail
        owned, writer = Owned(self.sys), None
        try:
            if grant_file is not None:
                with open(grant_file, "wb") as f:
                    f.write(gb)
                gfd = owned.lift(owned.take(self.sys.open(grant_file, os.O_RDONLY)))
            else:
                reader, writer = owned.pipe()
                gfd, writer = owned.lift(reader), owned.lift(writer)
            dfd = owned.dup_high(tree.fd) if dirfd is None else dirfd
            if raw is not None:
                args = [a.replace("{D}", str(dfd)).replace("{G}", str(gfd)) for a in raw]
            else:
                args = [verb, "--dir-fd", str(dfd), "--grant-fd", str(gfd), "--attempt", str(attempt),
                        "--owner", str(owner), "--generation", str(gen), "--bucket", bucket]
                if verb == "list":
                    args += ["--prefix", prefix or "a/"]
                    if limit is not None:
                        args += ["--limit", str(limit)]
                    if cursor:
                        args += ["--cursor", cursor]
                else:
                    args += ["--key", key or "a/x"]
            argv, env = [noko or NOKO, "storage"] + args, env or host_env()
            # Called once the two inputs have their numbers; it may put a launcher
            # in front, which must end by exec of this command.
            if launcher is not None:
                argv = launcher(dfd, gfd, argv, env)
            self.proc = self.sys.popen(argv, stdin=subprocess.PIPE,
                                       stdout=subprocess.PIPE if stdout is None else stdout,
                                       stderr=subprocess.PIPE, pass_fds=(dfd, gfd), env=env, close_fds=True)
            owned.close(gfd)
            if dirfd is None:
                owned.close(dfd)
            if writer is not None:
                self.w = owned.give(writer)
                write_all(self.w, gb, self.sys.write)
                if close_grant:
                    self.shut()
        except BaseException:
            steps = [owned.close_all] + ([self.abort] if self.proc is not None else [])
            with releasing(*steps):
                raise

    def abort(self):
        """Closes the grant writer and finishes the host, whatever state it is in."""
        with releasing(lambda: reap(self.proc)):
            self.shut()

    def shut(self):
        if self.w is not None:
            fd, self.w = self.w, None
            self.sys.close(fd)

    def revoke_byte(self):
        os.write(self.w, b"x")

    def run(self, timeout=60):
        """The result of a run that ended inside the limit; see HarnessTimeout.
        The grant end is released and the host reaped on every path."""
        with releasing(self.shut, lambda: reap(self.proc)):
            out, err = finish_host(self.proc, self.stdin, timeout)
        return R(self.proc.returncode, out, err)

    def run_async(self, timeout=60):
        def work():
            try:
                self.res = self.run(timeout)
            except BaseException as error:  # raised again by join
                self.failure = error

        self.thread = threading.Thread(target=work, daemon=True)
        self.thread.start()

    def join(self, timeout=20):
        """The result of run_async, or its failure. Both waits are bounded."""
        self.thread.join(timeout)
        if self.thread.is_alive():
            secondary = []
            if self.proc.poll() is None:
                try:
                    self.proc.kill()
                except OSError as error:
                    secondary.append(error)
            self.thread.join(DRAIN_S)
            if self.thread.is_alive():
                secondary.append(AssertionError("the runner thread did not end"))
            if self.failure is not None:
                secondary.append(self.failure)
            raise HarnessTimeout(self.proc, secondary)
        if self.failure is not None:
            raise self.failure
        return self.res


def cli(tree, verb, g=None, **kw):
    return Host(tree, verb, g, **kw).run()


def run_plain(args, noko=None, env=None, sys_=None):
    sys_ = sys_ or Sys()
    p = sys_.popen([noko or NOKO, "storage"] + args, stdin=subprocess.DEVNULL,
                   stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env or host_env(),
                   close_fds=True)
    try:
        out, err = p.communicate(timeout=60)
    finally:
        reap(p)
    return R(p.returncode, out, err)


def run_worker(tree, grant_b, req_b, start_b=b"", *, close_chan=False, chan_tail=b"", argv=(),
               stdin_tail=b"", timeout=60, sys_=None):
    """Runs the real worker directly with the contract descriptors 0 to 4."""
    with direct_worker(tree, [WORKER] + list(argv), sys_) as child:
        child.send(grant_b + start_b + chan_tail)
        if close_chan:
            child.shut()
        out, err = finish_host(child.proc, req_b + stdin_tail, timeout)
    return R(child.proc.returncode, out, err)


class Fixture:
    """A copied host next to an isolated fixture worker with marker files."""

    def __init__(self, c, cfg, worker=True):
        self.dir = c.sub("fx%d" % (len(os.listdir(c.root))))
        self.noko = os.path.join(self.dir, "noko")
        try:
            os.link(NOKO, self.noko)  # same inode, so many fixtures cost no disk
        except OSError:
            shutil.copy2(NOKO, self.noko)
            os.chmod(self.noko, 0o755)
        if worker:
            shutil.copy(HERE / "wirelib.py", self.dir)
            shutil.copy(HERE / "fixture_worker.py", self.dir)
            with open(os.path.join(self.dir, "mode.json"), "w") as f:
                json.dump(cfg, f)
            script = "#!/bin/sh\nexec %s -IB %s\n" % (
                shlex.quote(sys.executable), shlex.quote(os.path.join(self.dir, "fixture_worker.py")))
            self.sibling = os.path.join(self.dir, "noko-storage")
            with open(self.sibling, "w") as f:
                f.write(script)
            os.chmod(self.sibling, 0o700)

    def path(self, name):
        return os.path.join(self.dir, name)

    def spawned(self):
        return os.path.exists(self.path("spawned"))

    def pid(self):
        with open(self.path("spawned")) as f:
            return int(f.read())


def mutating(verb):
    return verb in w.MUTATING


def after_start_failure(verb, why):
    """What the host reports when a started attempt is lost."""
    return fl("unknown-mutation", why) if mutating(verb) else fl(why)


def request_args(verb):
    body = b"hello" if verb == "put" else b""
    key = "a/x"
    return body, key


def fixture_run(c, cfg, verb="get", g=None, body=None, **kw):
    fx = Fixture(c, cfg)
    t = c.tree()
    stdin, key = request_args(verb)
    h = Host(t, verb, g, noko=fx.noko, stdin=stdin if body is None else body, key=key, **kw)
    return fx, t, h


# ------------------------------------------------------------------------------ cases

class Stalled:
    """A child that starts nothing and records every call made to end it, in order.
    `outcomes` answers communicate one call at a time, the last one repeating:
    "timeout", or (out, err)."""

    class Stream:
        def __init__(self, name, calls):
            self.name, self.calls, self.closes = name, calls, 0

        @property
        def closed(self):
            return self.closes > 0

        def close(self):
            self.closes += 1
            self.calls.append(("close", self.name))

    def __init__(self, returncode, kill_fails=False, outcomes=("timeout",), dies=True, gate=None):
        self.returncode, self.calls, self.kill_fails = returncode, [], kill_fails
        self.outcomes, self.dies, self.gate = list(outcomes), dies, gate
        self.entered = threading.Event()
        self.stdin = None
        self.stdout, self.stderr = self.Stream("stdout", self.calls), self.Stream("stderr", self.calls)

    def communicate(self, data=None, timeout=None):
        if timeout is None:
            raise AssertionError("an unbounded communicate")
        self.calls.append(("communicate", timeout))
        self.entered.set()
        if self.gate is not None and not self.gate.wait(DRAIN_S):
            raise AssertionError("the blocked communicate was never released")
        outcome = self.outcomes.pop(0) if len(self.outcomes) > 1 else self.outcomes[0]
        if outcome == "timeout":
            raise subprocess.TimeoutExpired("noko", timeout)
        return outcome

    def poll(self):
        return self.returncode

    def kill(self):
        self.calls.append(("kill", None))
        if self.kill_fails:
            raise PermissionError("injected kill")
        if self.dies:
            self.returncode = -signal.SIGKILL
        if self.gate is not None:
            self.gate.set()

    def wait(self, timeout=None):
        if timeout is None:
            raise AssertionError("an unbounded wait")
        self.calls.append(("wait", timeout))
        if self.returncode is None:
            raise subprocess.TimeoutExpired("noko", timeout)
        return self.returncode


def stalled_host(proc, close_fails=False):
    """A Host over a Stalled child whose grant end records its one release."""

    class Grant(Sys):
        def close(self, fd):
            proc.calls.append(("grant", fd))
            if close_fails:
                raise OSError(errno.EIO, "injected grant close")

    host = object.__new__(Host)
    host.proc, host.stdin, host.w, host.sys = proc, b"", 99, Grant()
    host.thread, host.res, host.failure = None, None, None
    return host


def outcome_of(action):
    """(result, None) or (None, the exception raised)."""
    try:
        return action(), None
    except Exception as error:  # noqa: BLE001
        return None, error


def plain_host_timeout_is_reaped(c):
    """A live host is killed, an exited one is not, and the timeout stays a failure."""
    closes = [("close", "stdout"), ("close", "stderr")]
    for what, code, want in [
        ("live", None, [("communicate", 60), ("kill", None), ("wait", 10)] + closes),
        ("exited", 2, [("communicate", 60), ("wait", 10)] + closes),
    ]:
        proc = Stalled(code)

        class Starts(Sys):
            def popen(self, argv, **kw):
                return proc

        try:
            run_plain([], noko="stalled", env={}, sys_=Starts())
        except subprocess.TimeoutExpired:
            pass
        else:
            c.ok(False, what + ": the timeout was not reported")
        c.eq(proc.calls, want, what + ": cleanup calls")
        c.ok(proc.stdout.closed and proc.stderr.closed, what + ": a stream stayed open")


@case
def host_and_worker_timeouts_are_bounded(c):
    """Every harness timeout fails, even after a late drain and an exit 0: each wait
    has a bound, each end is released once and the whole call sequence is fixed."""
    said, drain, wait = ("communicate", 5), ("communicate", DRAIN_S), ("wait", 10)
    kill, grant = ("kill", None), ("grant", 99)
    out, err = ("close", "stdout"), ("close", "stderr")
    late = ("timeout", (b"", b""))
    TE, KE, OE = subprocess.TimeoutExpired, PermissionError, OSError
    # name, child, grant close fails, confirmed status, events, secondary errors
    rows = [
        ("exit 0, two timeouts", dict(returncode=0), False, 0,
         [said, drain, grant, wait, out, err], [TE]),
        ("late drain", dict(returncode=None, outcomes=late), False, -signal.SIGKILL,
         [said, kill, drain, grant, wait, out, err], []),
        ("refused kill", dict(returncode=None, kill_fails=True), False, None,
         [said, kill, drain, grant, kill, wait, out, err], [KE, TE, TE]),
        ("missing exit", dict(returncode=None, dies=False), False, None,
         [said, kill, drain, grant, kill, wait, out, err], [TE, TE]),
        ("grant close fails", dict(returncode=2, outcomes=late), True, 2,
         [said, drain, grant, wait, out, err], [OE]),
    ]
    for what, child, close_fails, code, events, secondary in rows:
        proc = Stalled(**child)
        host = stalled_host(proc, close_fails)
        r, failure = outcome_of(lambda: host.run(timeout=5))
        c.ok(r is None and isinstance(failure, HarnessTimeout), what + ": no harness failure")
        if isinstance(failure, HarnessTimeout):
            c.eq(failure.code, code, what + ": status")
            c.eq([type(e) for e in failure.secondary], secondary, what + ": secondary errors")
            c.ok(isinstance(failure.__cause__, TE), what + ": the first timeout was lost")
        c.eq(proc.calls, events, what + ": host events")
        if code is not None:
            # A later abort signals nothing and releases nothing again.
            host.abort()
            c.eq(proc.calls, events + [wait], what + ": events after abort")

        proc = Stalled(**child)

        class Starts(Sys):
            def popen(self, argv, **kw):
                return proc

            def write(self, fd, data):
                return len(data)

        tree = c.tree()
        r, failure = outcome_of(lambda: run_worker(tree, b"g", b"r", timeout=5, sys_=Starts()))
        c.ok(r is None and isinstance(failure, HarnessTimeout), what + ": no worker harness failure")
        if isinstance(failure, HarnessTimeout):
            c.eq(failure.code, code, what + ": worker status")
        c.eq(proc.calls, [e for e in events if e != grant], what + ": worker events")
        c.ok(not fd_open(3) and not fd_open(4), what + ": a slot stayed open")

    # An empty success inside the limit is an ordinary result.
    proc = Stalled(0, outcomes=[(b"", b"")])
    r, failure = outcome_of(lambda: stalled_host(proc).run(timeout=5))
    c.ok(failure is None and r is not None and r.triple() == (0, b"", b""), "clean run: %r" % (failure,))
    c.eq(proc.calls, [said, grant, wait, out, err], "clean run events")

    # Cancellation: an abort of a live host that never ran.
    proc = Stalled(None)
    stalled_host(proc).abort()
    c.eq(proc.calls, [grant, kill, wait, out, err], "cancellation events")

    # The thread's failure reaches join.
    proc = Stalled(0)
    host = stalled_host(proc)
    host.run_async(timeout=5)
    r, failure = outcome_of(lambda: host.join(DRAIN_S))
    c.ok(r is None and isinstance(failure, HarnessTimeout) and failure.code == 0, "join: %r %r" % (r, failure))
    c.eq(proc.calls, [said, drain, grant, wait, out, err], "join events")

    # A runner still blocked at the join limit: killed, joined within a bound, failed.
    proc = Stalled(None, outcomes=[(b"", b"")], gate=threading.Event())
    host = stalled_host(proc)
    host.run_async(timeout=5)
    c.ok(proc.entered.wait(DRAIN_S), "late join: the runner never started")
    r, failure = outcome_of(lambda: host.join(0.2))
    c.ok(r is None and isinstance(failure, HarnessTimeout), "late join: %r %r" % (r, failure))
    c.ok(not host.thread.is_alive(), "late join: the runner is still alive")
    c.eq(proc.calls, [said, kill, grant, wait, out, err], "late join events")


@case
def usage_help_and_override_flags_start_nothing(c):
    plain_host_timeout_is_reaped(c)
    for args, why in [
        ([], "no arguments"), (["frobnicate"], "unknown verb"), (["PUT"], "case"),
        (["put"], "no flags"), (["get", "--key", "a/x"], "missing flags"),
        (["--help", "x"], "help with word"), (["put", "--help", "x"], "verb help with word"),
        (["--endpoint", "http://127.0.0.1:1"], "endpoint"),
    ]:
        c.eq(run_plain(args).triple(), (2, b"", USAGE), why)
    common = ["--dir-fd", "3", "--grant-fd", "4", "--attempt", "1", "--owner", "7",
              "--generation", "3", "--bucket", BUCKET]
    for flag in ["--endpoint", "--endpoint-url", "--region", "--access-key", "--secret-key",
                 "--session-token", "--profile", "--proxy", "--url", "--tls", "--insecure",
                 "--credentials", "--worker", "--path", "--root", "--store", "--env", "--retries",
                 "--range", "--if-match", "--multipart"]:
        r = run_plain(["get"] + common + ["--key", "a/x", flag, "v"])
        c.eq(r.triple(), (2, b"", USAGE), "override " + flag)
    base = ["get"] + common + ["--key", "a/x"]
    for bad, why in [
        (["--dir-fd", "2"], "fd below 3"), (["--dir-fd", "256"], "fd above 255"),
        (["--dir-fd", "03"], "leading zero"), (["--dir-fd", "+3"], "sign"),
        (["--attempt", "18446744073709551616"], "overflow"), (["--limit", "5"], "get limit"),
        (["--cursor", "c"], "get cursor"), (["--prefix", "a/"], "get prefix"),
        (["--key", "a/y"], "duplicate key"), (["--key", "a b"], "space"),
    ]:
        args = base[:]
        if bad[0] in args and bad[0] != "--key":
            args[args.index(bad[0]) + 1] = bad[1]
        else:
            args += bad
        r = run_plain(args)
        c.eq(r.triple(), (2, b"", USAGE), why)
    same = ["get", "--dir-fd", "5", "--grant-fd", "5", "--attempt", "1", "--owner", "7",
            "--generation", "3", "--bucket", BUCKET, "--key", "a/x"]
    c.eq(run_plain(same).triple(), (2, b"", USAGE), "same descriptor")
    c.eq(run_plain(base[:-1] + ["x" * 1025]).triple(), (2, b"", USAGE), "key over 1024")
    c.eq(run_plain(["list"] + common + ["--prefix", "a/", "--limit", "0"]).triple(), (2, b"", USAGE), "limit 0")
    c.eq(run_plain(["list"] + common + ["--prefix", "a/", "--limit", "101"]).triple(), (2, b"", USAGE), "limit 101")
    c.eq(run_plain(["list"] + common + ["--prefix", "a/", "--cursor", "c" * 1089]).triple(), (2, b"", USAGE),
         "cursor over ceiling")
    r = run_plain(["--help"])
    c.ok(r.code == 0 and r.out.startswith(b"Usage: noko storage <command>") and r.err == b"", "root help")
    for verb in w.VERBS:
        r = run_plain([verb, "--help"])
        c.ok(r.code == 0 and r.out.startswith(b"Usage: noko storage " + verb.encode()) and r.err == b""
             and b"Exit 0 is success" in r.out, "help " + verb)
        c.eq(run_plain([verb, "-h"]).triple(), r.triple(), "short help " + verb)
    c.ok(not os.path.exists(os.path.join(POISON, "hit")), "usage and help reached PATH")


@case
def roundtrip_bytes_limits_and_disk_state(c):
    t = c.tree()
    g = G(max_bytes=1 << 20)
    bodies = [("empty", b""), ("binary", bytes(range(256)) * 3), ("multichunk", blob(70000)),
              ("exact_limit", blob(1 << 20))]
    for name, body in bodies:
        key = "a/" + name
        r = cli(t, "put", g, key=key, stdin=body)
        m = PAIR.fullmatch(r.out)
        c.ok(r.code == 0 and m is not None and int(m.group(1)) == len(body) and r.err == b"",
             "put %s: %r" % (name, r.triple() if len(r.out) < 200 else r.code))
        if name == "empty":
            c.ok(os.path.isfile(t.obj(key)), "layout assumption store/<bucket>/<key>")
        c.ok(os.path.isfile(t.obj(key)) and open(t.obj(key), "rb").read() == body, "disk bytes " + name)
        r = cli(t, "get", g, key=key)
        c.ok(r.code == 0 and r.out == body and r.err == b"", "get exact bytes " + name)
        h = cli(t, "head", g, key=key)
        hm = PAIR.fullmatch(h.out)
        c.ok(h.code == 0 and hm is not None and int(hm.group(1)) == len(body) and h.err == b"", "head " + name)
    c.eq(stages(t), [], "no staging debris after normal puts")
    # Replacing an object gives whole new bytes. A failed put keeps the old bytes.
    new = blob(300, b"new")
    c.eq(cli(t, "put", g, key="a/empty", stdin=new).code, 0, "replace")
    c.eq(cli(t, "get", g, key="a/empty").out, new, "replaced bytes")
    snap = snapshot(t.path)
    small = G(max_bytes=10)
    r = cli(t, "put", small, key="a/empty", stdin=blob(11))
    c.eq(r.triple(), (1, b"", fl("limit")), "limit plus one")
    c.eq(snapshot(t.path), snap, "limit plus one changed disk")
    c.eq(cli(t, "get", g, key="a/empty").out, new, "old bytes after failed put")
    r = cli(t, "put", small, key="a/ten", stdin=blob(10))
    c.ok(r.code == 0 and PAIR.fullmatch(r.out) is not None, "exact grant limit")
    r = cli(t, "put", G(max_bytes=0), key="a/zero", stdin=b"")
    c.ok(r.code == 0, "zero ceiling accepts empty")
    r = cli(t, "put", G(max_bytes=0), key="a/zero2", stdin=b"x")
    c.eq(r.triple(), (1, b"", fl("limit")), "zero ceiling refuses one byte")
    # A grant above the content ceiling is clamped. An endless body stops at the probe byte.
    r = cli(t, "put", G(max_bytes=1 << 40), key="a/big", stdin=blob((1 << 20) + 1))
    c.eq(r.triple(), (1, b"", fl("limit")), "1 MiB plus one under a huge grant")
    r = cli(t, "put", G(max_bytes=1 << 20), key="a/big", stdin=blob(4 << 20))
    c.eq(r.triple(), (1, b"", fl("limit")), "4 MiB body refused at the probe")
    c.ok(not os.path.exists(t.obj("a/big")), "oversized body left a file")
    # Delete is idempotent. Reads of a deleted object report not-found.
    for _ in range(2):
        r = cli(t, "delete", g, key="a/empty")
        c.eq(r.triple(), (0, b"ok\n", b""), "delete")
    c.eq(cli(t, "get", g, key="a/empty").triple(), (1, b"", fl("not-found")), "get after delete")
    c.eq(cli(t, "head", g, key="a/empty").triple(), (1, b"", fl("not-found")), "head after delete")
    c.eq(cli(t, "delete", g, key="a/never-written").triple(), (0, b"ok\n", b""), "delete absent")
    c.eq(stages(t), [], "no staging debris at the end")


@case
def get_over_ceiling_withholds_partial_bytes(c):
    t = c.tree()
    c.eq(cli(t, "put", G(max_bytes=100), key="a/x", stdin=blob(100)).code, 0, "seed")
    r = cli(t, "get", G(max_bytes=99), key="a/x")
    c.eq(r.triple(), (1, b"", fl("limit")), "get over grant ceiling")
    r = cli(t, "get", G(max_bytes=100), key="a/x")
    c.eq((r.code, r.out), (0, blob(100)), "get at ceiling")
    r = cli(t, "get", G(max_bytes=0), key="a/x")
    c.eq(r.triple(), (1, b"", fl("limit")), "get under zero ceiling")


@case
def absent_store_reads_create_nothing(c):
    t = c.tree()
    g = G()
    c.eq(cli(t, "get", g, key="a/x").triple(), (1, b"", fl("not-found")), "get")
    c.eq(cli(t, "head", g, key="a/x").triple(), (1, b"", fl("not-found")), "head")
    c.eq(cli(t, "list", g, prefix="a/").triple(), (0, b"", b""), "list")
    c.eq(cli(t, "delete", g, key="a/x").triple(), (0, b"ok\n", b""), "delete")
    c.eq(snapshot(t.path), {}, "reads created a store")


DENIALS = [
    ("wrong owner", dict(owner=8), "denied"),
    ("wrong generation", dict(gen=4), "denied"),
    ("wrong bucket", dict(bucket="otherbucket"), "denied"),
    ("sibling prefix", dict(key="ab/x"), "denied"),
    ("parent of prefix", dict(key="a"), "denied"),
    ("unrelated prefix", dict(key="b/x"), "denied"),
    ("traversal", dict(key="a/../b"), "invalid-input"),
    ("traversal up", dict(key="../a/x"), "invalid-input"),
    ("dot", dict(key="a/./x"), "invalid-input"),
    ("dot dot", dict(key=".."), "invalid-input"),
    ("absolute", dict(key="/a/x"), "invalid-input"),
    ("empty segment", dict(key="a//x"), "invalid-input"),
    ("trailing slash", dict(key="a/x/"), "invalid-input"),
    ("backslash", dict(key="a\\x"), "invalid-input"),
    ("percent escape", dict(key="a/%2e%2e/x"), "invalid-input"),
    ("uppercase", dict(key="a/X"), "invalid-input"),
    ("reserved stage", dict(key="a/" + STAGE + "0123456789abcdef"), "invalid-input"),
    ("reserved prefix", dict(key="a/.soko"), "invalid-input"),
    ("65 components", dict(key="a/" + "/".join(["d"] * 64)), "invalid-input"),
]


@case
def denied_requests_touch_nothing(c):
    c.outside()
    for verb in ("put", "get", "head", "delete"):
        for why, kw, slug in DENIALS:
            t = c.tree()
            kw = dict(kw)
            kw.setdefault("key", "a/x")
            body = b"payload" if verb == "put" else b""
            r = cli(t, verb, G(), stdin=body, **kw)
            c.eq(r.triple(), (1, b"", fl(slug)), "%s %s" % (verb, why))
            c.eq(snapshot(t.path), {}, "%s %s changed the tree" % (verb, why))
    # A verb the grant lacks.
    for verb in w.VERBS:
        t = c.tree()
        rest = tuple(v for v in w.VERBS if v != verb)
        r = cli(t, verb, G(verbs=rest), stdin=b"x" if verb == "put" else b"", prefix="a/")
        c.eq(r.triple(), (1, b"", fl("denied")), "missing verb " + verb)
        c.eq(snapshot(t.path), {}, "missing verb changed the tree " + verb)
    # List prefixes.
    for why, prefix, slug in [("sibling", "ab/", "denied"), ("unrelated", "b/", "denied"),
                              ("no slash", "a/b", "invalid-input"), ("bare", "a", "invalid-input"),
                              ("traversal", "a/../", "invalid-input"), ("double slash", "a//", "invalid-input"),
                              ("root", "/", "invalid-input")]:
        t = c.tree()
        c.eq(cli(t, "list", G(), prefix=prefix).triple(), (1, b"", fl(slug)), "list " + why)
    # Malformed grant prefixes admit nothing.
    for p in ["a", "", "a//", "A/", STAGE + "/", "a/.soko/", "/"]:
        t = c.tree()
        r = cli(t, "get", G(prefix=p) if p else G(prefix=""), key="a/x")
        c.eq(r.triple(), (1, b"", fl("invalid-input")), "grant prefix %r" % p)
    c.outside_intact()


@case
def name_bounds_are_exact(c):
    t = c.tree()
    parts = ["a"] + ["x" * 100] * 9 + ["x" * 113]
    key = "/".join(parts)
    c.eq(len(key), 1024, "constructed key length")
    c.eq(cli(t, "head", G(), key=key).triple(), (1, b"", fl("not-found")), "1024 byte key reaches the store")
    c.eq(run_plain(["head", "--dir-fd", "3", "--grant-fd", "4", "--attempt", "1", "--owner", "7",
                    "--generation", "3", "--bucket", BUCKET, "--key", key + "x"]).triple(),
         (2, b"", USAGE), "1025 byte key")
    deep64 = "a/" + "/".join(["d"] * 62) + "/f"
    c.eq(len(deep64.split("/")), 64, "64 components")
    r = cli(t, "put", G(), key=deep64, stdin=b"deep")
    c.ok(r.code == 0 and PAIR.fullmatch(r.out) is not None, "64 components put: %r" % (r.triple(),))
    c.eq(cli(t, "get", G(), key=deep64).out, b"deep", "64 components get")
    deep65 = deep64 + "/g"
    c.eq(cli(t, "put", G(), key=deep65, stdin=b"x").triple(), (1, b"", fl("invalid-input")), "65 components")
    long_seg = "a/" + "s" * 300
    r = cli(t, "put", G(), key=long_seg, stdin=b"x")
    c.eq((r.code, r.out), (1, b""), "segment longer than a file name")
    c.ok(r.err in (fl("storage"), fl("invalid-input")), "long segment error: %r" % (r.err,))


KEYS = ["a/k%d" % i for i in range(1, 8)] + ["a/d/e", "a/d/f", "a/e"]


def parse_page(out):
    rows, nxt = [], None
    lines = out.split(b"\n")
    if lines[-1] != b"":
        return None, None
    for ln in lines[:-1]:
        f = ln.decode().split("\t")
        if f[0] == "next" and len(f) == 2:
            nxt = f[1]
        else:
            rows.append((f[0], int(f[1]), f[2]))
    return rows, nxt


def page_all(c, t, g, prefix, limit, what):
    rows, cur, tokens = [], None, []
    for _ in range(60):
        r = cli(t, "list", g, prefix=prefix, limit=limit, cursor=cur)
        c.eq((r.code, r.err), (0, b""), what + " page")
        page, nxt = parse_page(r.out)
        if page is None:
            c.ok(False, what + " page not newline terminated")
            break
        c.ok(len(page) <= limit, what + " page over limit")
        rows += page
        if nxt is None:
            return rows, tokens
        c.eq(len(page), limit, what + " truncated page is full")
        want = w.cursor(t.dev, t.ino, OWNER, GEN, BUCKET, g.prefix, prefix, limit, page[-1][0])
        c.eq(nxt, want, what + " cursor bytes")
        tokens.append(nxt)
        cur = nxt
    return rows, tokens


@case
def list_pages_without_gaps_or_duplicates(c):
    t = c.tree()
    g = G()
    for k in KEYS:
        c.eq(cli(t, "put", g, key=k, stdin=("v" + k).encode()).code, 0, "seed " + k)
    # A sibling prefix with its own grant, and a nested file.
    c.eq(cli(t, "put", G(prefix="ab/"), key="ab/x", stdin=b"sib").code, 0, "seed sibling")
    expected = sorted(KEYS)
    for limit in (1, 2, 3, 4, 10, 100):
        rows, tokens = page_all(c, t, g, "a/", limit, "limit %d" % limit)
        c.eq([r[0] for r in rows], expected, "keys at limit %d" % limit)
        c.eq([r[1] for r in rows], [len("v" + k) for k in expected], "sizes at limit %d" % limit)
        c.ok(all(re.fullmatch(r"[\x21-\x7e]{1,64}", r[2]) for r in rows), "etags")
        if limit >= len(KEYS) + 1:
            c.eq(tokens, [], "no cursor on a short page")
    r = cli(t, "list", g, prefix="a/")
    rows, nxt = parse_page(r.out)
    c.eq((len(rows), nxt), (len(KEYS), None), "default limit is 100")
    rows, _ = page_all(c, t, g, "a/d/", 1, "nested prefix")
    c.eq([r[0] for r in rows], ["a/d/e", "a/d/f"], "nested prefix rows")
    c.eq([r[0] for r in page_all(c, t, G(prefix="ab/"), "ab/", 5, "sibling")[0]], ["ab/x"], "sibling listing")
    r = cli(t, "list", g, prefix="a/zz/")
    c.eq(r.triple(), (0, b"", b""), "empty prefix")


@case
def cursor_is_bound_to_the_whole_identity(c):
    t, other = c.tree(), c.tree()
    g = G()
    for tree in (t, other):
        for k in KEYS:
            c.eq(cli(tree, "put", g, key=k, stdin=b"v").code, 0, "seed")
    first = cli(t, "list", g, prefix="a/", limit=3)
    _, token = parse_page(first.out)
    c.ok(token is not None, "first page has a cursor")
    if token is None:
        return
    control = cli(t, "list", g, prefix="a/", limit=3, cursor=token)
    c.ok(control.code == 0, "control page")
    bad = fl("invalid-input")
    cases = [
        ("limit", g, dict(prefix="a/", limit=2)),
        ("list prefix", g, dict(prefix="a/d/", limit=3)),
        ("generation", G(gen=4), dict(prefix="a/", limit=3, gen=4)),
        ("owner", G(owner=8), dict(prefix="a/", limit=3, owner=8)),
        ("bucket", G(bucket="otherbucket"), dict(prefix="a/", limit=3, bucket="otherbucket")),
    ]
    for why, grant, kw in cases:
        r = cli(t, "list", grant, cursor=token, **kw)
        c.eq(r.triple(), (1, b"", bad), "cursor with other " + why)
    c.eq(cli(other, "list", g, prefix="a/", limit=3, cursor=token).triple(), (1, b"", bad), "other directory")
    # Only the grant prefix differs between pages.
    narrow_first = cli(t, "list", g, prefix="a/d/", limit=1)
    _, narrow = parse_page(narrow_first.out)
    c.ok(narrow is not None, "narrow cursor")
    if narrow is not None:
        c.eq(cli(t, "list", G(prefix="a/d/"), prefix="a/d/", limit=1, cursor=narrow).triple(), (1, b"", bad),
             "changed grant prefix")
        c.eq(cli(t, "list", g, prefix="a/d/", limit=1, cursor=narrow).code, 0, "same grant prefix")
    flipped = ("0" if token[0] != "0" else "1") + token[1:]
    c.eq(cli(t, "list", g, prefix="a/", limit=3, cursor=flipped).triple(), (1, b"", bad), "tampered digest")
    c.eq(cli(t, "list", g, prefix="a/", limit=3, cursor=token[:64]).triple(), (1, b"", bad), "digest only")
    c.eq(cli(t, "list", g, prefix="a/", limit=3, cursor=token + "/").triple(), (1, b"", bad), "marker with slash")
    # A correct digest does not make an out of scope marker acceptable. An in scope one only seeks.
    forged_out = w.cursor(t.dev, t.ino, OWNER, GEN, BUCKET, "a/", "a/", 3, "b/x")
    c.eq(cli(t, "list", g, prefix="a/", limit=3, cursor=forged_out).triple(), (1, b"", bad), "forged marker")
    forged_seek = w.cursor(t.dev, t.ino, OWNER, GEN, BUCKET, "a/", "a/", 3, "a/zzz")
    c.eq(cli(t, "list", g, prefix="a/", limit=3, cursor=forged_seek).triple(), (0, b"", b""), "forged seek is only a seek")
    forged_dir = w.cursor(t.dev, t.ino, OWNER, GEN, BUCKET, "a/", "a/", 3, "a/d")
    c.ok(cli(t, "list", g, prefix="a/", limit=3, cursor=forged_dir).code in (0, 1), "marker without row")
    # A cursor never reaches a non list verb.
    raw = ["get", "--dir-fd", "{D}", "--grant-fd", "{G}", "--attempt", "1", "--owner", "7",
           "--generation", "3", "--bucket", BUCKET, "--key", "a/x", "--cursor", token]
    c.eq(Host(t, "get", g, raw=raw).run().triple(), (2, b"", USAGE), "cursor on get")


@case
def grant_and_directory_faults_start_nothing(c):
    t = c.tree()
    valid = G().frame(t)
    now = time.time_ns()
    faults = [
        ("bad version", dict(grant_bytes=bytes([valid[0], valid[1], valid[2], valid[3], 2]) + valid[5:]), "protocol"),
        ("bad kind", dict(grant_bytes=valid[:5] + bytes([2]) + valid[6:]), "protocol"),
        ("truncated then EOF", dict(grant_bytes=valid[:20], close_grant=True), "protocol"),
        ("EOF before any byte", dict(grant_bytes=b"", close_grant=True), "cancelled"),
        ("closed right after grant", dict(close_grant=True), "cancelled"),
        ("control byte after grant", dict(grant_tail=b"x"), "cancelled"),
        ("frame over the grant cap", dict(grant_bytes=w.u(5000, 4)), "protocol"),
        ("frame over the wire cap", dict(grant_bytes=w.u(w.FRAME_MAX + 1, 4)), "protocol"),
        ("tiny frame", dict(grant_bytes=w.u(1, 4) + b"\x01"), "protocol"),
        ("unknown verb bit", dict(g=G(verbs_raw=0x20)), "protocol"),
        ("wrong inode", dict(g=G(ino=t.ino + 1)), "denied"),
        ("wrong device", dict(g=G(dev=(t.dev + 1) & 0xFFFFFFFF)), "denied"),
        ("expired", dict(g=G(deadline_ns=now - 10**9)), "timeout"),
        ("lifetime over ten minutes", dict(g=G(ttl=660.0)), "protocol"),
        ("deadline past int64", dict(g=G(deadline_ns=1 << 63)), "protocol"),
    ]
    for why, kw, slug in faults:
        t = c.tree()
        g = kw.pop("g", None)
        r = cli(t, "get", g, **kw)
        c.eq(r.triple(), (1, b"", fl(slug)), why)
        c.eq(snapshot(t.path), {}, why + " changed the tree")
    t = c.tree()
    os.chmod(t.path, 0o755)
    c.eq(cli(t, "get", G(), key="a/x").triple(), (1, b"", fl("denied")), "group readable directory")
    os.chmod(t.path, 0o700)
    # The channel must be a pipe or socket and the directory must be a directory.
    t = c.tree()
    gfile = os.path.join(c.root, "grant.bin")
    c.eq(cli(t, "get", G(), grant_file=gfile).triple(), (1, b"", fl("invalid-input")), "regular file channel")
    c.ok(not fd_open(200), "descriptor 200 is unexpectedly open")
    raw = ["get", "--dir-fd", "{D}", "--grant-fd", "200", "--attempt", "1", "--owner", "7",
           "--generation", "3", "--bucket", BUCKET, "--key", "a/x"]
    c.eq(Host(t, "get", raw=raw).run().triple(), (1, b"", fl("invalid-input")), "closed channel descriptor")
    plain = lift(os.open(os.path.join(c.root, "grant.bin"), os.O_RDONLY))
    c.eq(cli(t, "get", G(), dirfd=plain).triple(), (1, b"", fl("denied")), "directory descriptor is a file")
    os.close(plain)
    c.eq(snapshot(t.path), {}, "descriptor faults changed the tree")
    # Revocation then renewal: a stopped grant stays closed and a fresh generation works.
    t = c.tree()
    c.eq(cli(t, "put", G(), key="a/x", stdin=b"one", close_grant=True).triple(), (1, b"", fl("cancelled")), "revoked put")
    c.eq(snapshot(t.path), {}, "revoked put changed the tree")
    renewed = G(gen=GEN + 1)
    c.eq(cli(t, "put", renewed, key="a/x", stdin=b"two", gen=GEN + 1).code, 0, "renewed generation")
    c.eq(cli(t, "get", renewed, key="a/x").triple(), (1, b"", fl("denied")), "old request generation under the renewed grant")
    c.eq(cli(t, "get", renewed, key="a/x", gen=GEN + 1).out, b"two", "new generation reads")
    host_construction_rolls_back(c)


def host_construction_rolls_back(c):
    """Refuses each late step of a Host and checks what it had acquired."""
    fx = Fixture(c, {"mode": "hang"})
    t = c.tree()
    gfile = os.path.join(c.root, "rollback.bin")

    def refuse_launcher(dfd, gfd, argv, env):
        raise OSError(errno.EPERM, "refused launcher")

    rows = [
        ("launcher refused", Recording(), {"launcher": refuse_launcher}, 0),
        ("launch refused", Recording("popen"), {}, 0),
        ("launch refused, borrowed directory", Recording("popen"), {"dirfd": t.fd}, 0),
        ("launch refused, grant file", Recording("popen"), {"grant_file": gfile}, 0),
        ("directory refused", Recording("dup_high", 3), {}, 0),
        ("grant write refused", Recording("write"), {}, 1),
        # The third close is the grant reader's, after the launch.
        ("close after launch refused", Recording("close", 3), {}, 1),
    ]
    for what, sys_, kw, children in rows:
        refused(c, what, lambda: Host(t, "get", noko=fx.noko, sys_=sys_, **kw))
        c.eq(len(sys_.procs), children, what + ": children")
        released(c, sys_, t, what)


def prime(c, t, key="a/x", body=b"seed"):
    r = cli(t, "put", G(), key=key, stdin=body)
    c.eq(r.code, 0, "prime " + key)


@case
def hostile_nodes_fail_closed_and_outside_stays_unchanged(c):
    outside = c.outside()
    sentinel = os.path.join(outside, "sentinel.txt")
    store = lambda t: os.path.join(t.path, "store", BUCKET)

    def symlink_file(t):
        os.symlink(sentinel, os.path.join(store(t), "lnk"))

    def symlink_dir(t):
        os.symlink(outside, os.path.join(store(t), "lnkdir"))

    def intermediate_link(t):
        os.symlink(outside, os.path.join(store(t), "a", "mid"))

    def leaf_link(t):
        os.symlink("x", os.path.join(store(t), "a", "leaf"))

    def hard_link(t):
        os.link(t.obj("a/x"), os.path.join(store(t), "a", "hl"))

    def fifo(t):
        os.mkfifo(os.path.join(store(t), "a", "ff"))

    def loose_file(t):
        os.chmod(t.obj("a/x"), 0o666)

    def loose_dir(t):
        os.chmod(os.path.join(store(t), "a"), 0o777)

    def bad_name(t):
        open(os.path.join(store(t), "a", "BAD"), "wb").close()

    def bad_stage_name(t):
        open(os.path.join(store(t), "a", STAGE + "XYZ"), "wb").close()

    def stage_dir(t):
        os.mkdir(os.path.join(store(t), "a", STAGE + "0123456789abcdef"), 0o700)

    def escape_name(t):
        open(os.path.join(store(t), "a", "x y"), "wb").close()

    for fn in (symlink_file, symlink_dir, intermediate_link, leaf_link, hard_link, fifo, loose_file,
               loose_dir, bad_name, bad_stage_name, stage_dir, escape_name):
        t = c.tree()
        prime(c, t)
        fn(t)
        before = snapshot(t.path)
        for verb in ("get", "head", "list", "put", "delete"):
            r = cli(t, verb, G(), stdin=b"new" if verb == "put" else b"", key="a/x", prefix="a/")
            c.eq(r.triple(), (1, b"", fl("storage")), "%s with %s" % (verb, fn.__name__))
        c.eq(snapshot(t.path), before, "%s changed the tree" % fn.__name__)
        c.outside_intact(fn.__name__)


@case
def tree_entry_byte_and_depth_limits(c):
    def fill_entries(t, target):
        d = os.path.join(t.path, "store", BUCKET, "a")
        have = sum(len(dirs) + len(files) for _, dirs, files in os.walk(os.path.join(t.path, "store")))
        for i in range(target - have):
            open(os.path.join(d, "f%05d" % i), "wb").close()

    t = c.tree()
    prime(c, t)
    fill_entries(t, 4096)
    c.eq(cli(t, "get", G(), key="a/x").out, b"seed", "exactly 4096 entries")
    open(os.path.join(t.path, "store", BUCKET, "a", "one-more"), "wb").close()
    for verb in ("get", "head", "list", "put", "delete"):
        r = cli(t, verb, G(), stdin=b"n" if verb == "put" else b"", key="a/x", prefix="a/")
        c.eq(r.triple(), (1, b"", fl("limit")), "4097 entries %s" % verb)
    # Bytes: the cap counts regular data, including a huge file off the requested page.
    t = c.tree()
    prime(c, t)
    big = os.path.join(t.path, "store", BUCKET, "zz")
    os.mkdir(big, 0o700)
    cap = 64 << 20
    with open(os.path.join(big, "big"), "wb") as f:
        f.truncate(cap - 4)
    c.eq(cli(t, "get", G(), key="a/x").out, b"seed", "exactly 64 MiB of data")
    c.eq(cli(t, "list", G(), prefix="a/").code, 0, "oversized off page file does not break listing")
    with open(os.path.join(big, "big"), "r+b") as f:
        f.truncate(cap - 3)
    c.eq(cli(t, "get", G(), key="a/x").triple(), (1, b"", fl("limit")), "64 MiB plus one")
    # Projected growth counts the stage and the old bytes, twice the content.
    t = c.tree()
    prime(c, t)
    big = os.path.join(t.path, "store", BUCKET, "zz")
    os.mkdir(big, 0o700)
    with open(os.path.join(big, "big"), "wb") as f:
        f.truncate(62 * (1 << 20) - 4)
    one_mib = blob(1 << 20)
    r = cli(t, "put", G(), key="a/p1", stdin=one_mib)
    c.ok(r.code == 0, "put fits the projected growth: %r" % (r.triple() if len(r.out) < 200 else r.code,))
    snap = snapshot(t.path)
    r = cli(t, "put", G(), key="a/p2", stdin=one_mib)
    c.eq(r.triple(), (1, b"", fl("limit")), "put over the projected growth")
    c.eq(snapshot(t.path), snap, "refused put changed the tree")
    # Depth.
    t = c.tree()
    prime(c, t)
    chain = os.path.join(t.path, "store", BUCKET, "a")
    for _ in range(63):
        chain = os.path.join(chain, "d")
    os.makedirs(chain, mode=0o700)
    c.eq(cli(t, "get", G(), key="a/x").out, b"seed", "deepest allowed tree")
    os.mkdir(os.path.join(chain, "d"), 0o700)
    c.eq(cli(t, "get", G(), key="a/x").triple(), (1, b"", fl("limit")), "one level too deep")


@case
def file_and_directory_collisions_replace_nothing(c):
    t = c.tree()
    g = G()
    c.eq(cli(t, "put", g, key="a/x", stdin=b"file").code, 0, "seed file")
    r = cli(t, "put", g, key="a/x/y", stdin=b"leaf")
    c.eq((r.code, r.out), (1, b""), "directory over file")
    c.ok(r.err in (fl("storage"), fl("invalid-input")), "collision error %r" % (r.err,))
    c.eq(cli(t, "get", g, key="a/x").out, b"file", "file survives")
    c.ok(not os.path.exists(t.obj("a/x/y")), "no leaf under a file")
    t2 = c.tree()
    c.eq(cli(t2, "put", g, key="a/d/y", stdin=b"leaf").code, 0, "seed leaf")
    r = cli(t2, "put", g, key="a/d", stdin=b"file")
    c.eq((r.code, r.out), (1, b""), "file over directory")
    c.ok(r.err in (fl("storage"), fl("invalid-input")), "collision error %r" % (r.err,))
    c.eq(cli(t2, "get", g, key="a/d/y").out, b"leaf", "leaf survives")
    c.ok(os.path.isdir(t2.obj("a/d")), "directory survives")
    c.eq(stages(t) + stages(t2), [], "no debris after refused puts")


@case
def stage_debris_is_hidden_and_never_swept(c):
    t = c.tree()
    prime(c, t)
    debris = os.path.join(t.path, "store", BUCKET, "a", STAGE + "0123456789abcdef")
    with open(debris, "wb") as f:
        f.write(b"partial")
    before = open(debris, "rb").read()
    r = cli(t, "list", G(), prefix="a/")
    rows, nxt = parse_page(r.out)
    c.eq(([k for k, _, _ in rows], nxt), (["a/x"], None), "list excludes debris")
    c.ok(STAGE.encode() not in r.out, "debris name in list output")
    c.eq(cli(t, "get", G(), key="a/x").out, b"seed", "get with debris")
    c.eq(cli(t, "put", G(), key="a/y", stdin=b"y").code, 0, "put with debris")
    c.eq(cli(t, "delete", G(), key="a/y").code, 0, "delete with debris")
    c.ok(os.path.exists(debris) and open(debris, "rb").read() == before, "unrelated debris was touched")
    c.eq(cli(t, "get", G(), key="a/" + STAGE + "0123456789abcdef").triple(),
         (1, b"", fl("invalid-input")), "debris name is never a key")


# ---------------------------------------------------- fixture workers: timing and faults

@case
def revoke_cancel_and_expiry_after_start(c):
    for verb in w.VERBS:
        for how in ("close", "byte", "term"):
            fx, t, h = fixture_run(c, {"mode": "hang", "ignore_term": how == "close"}, verb)
            h.run_async()
            c.ok(wait_marker(fx.path("started")), "%s %s: worker never started" % (verb, how))
            t0 = time.monotonic()
            if how == "close":
                h.shut()
            elif how == "byte":
                h.revoke_byte()
            else:
                h.proc.send_signal(signal.SIGTERM)
            r = h.join(20)
            c.ok(time.monotonic() - t0 < 10, "%s %s: host did not stop" % (verb, how))
            c.eq(r.triple(), (1, b"", after_start_failure(verb, "cancelled")), "%s %s" % (verb, how))
            c.ok(fx.spawned() and pid_dead(fx.pid()), "%s %s: worker was not reaped" % (verb, how))
            c.eq(snapshot(t.path), {}, "%s %s: fixture touched the directory" % (verb, how))


@case
def grant_expiry_after_start_is_timeout(c):
    for verb in ("get", "put"):
        fx, t, h = fixture_run(c, {"mode": "hang"}, verb, G(ttl=2.0))
        t0 = time.monotonic()
        r = h.run(timeout=30)
        c.eq(r.triple(), (1, b"", after_start_failure(verb, "timeout")), "expiry " + verb)
        c.ok(time.monotonic() - t0 < 15, "expiry took too long")
        c.ok(fx.spawned() and pid_dead(fx.pid()), "expired worker was not reaped")


@case
def revocation_and_cancellation_before_start(c):
    # Revoked or expired before spawn: the sibling is never launched.
    for why, kw, slug in [("closed", dict(close_grant=True), "cancelled"),
                          ("control byte", dict(grant_tail=b"x"), "cancelled"),
                          ("expired", dict(g=G(deadline_ns=time.time_ns() - 10**9)), "timeout"),
                          ("denied owner", dict(owner=OWNER + 1), "denied"),
                          ("denied outside prefix", dict(key="ab/x"), "denied")]:
        for verb in ("get", "put", "delete"):
            fx = Fixture(c, {"mode": "hang"})
            t = c.tree()
            body = b"x" if verb == "put" else b""
            kw = dict(kw)
            kw.setdefault("key", "a/x")
            r = cli(t, verb, noko=fx.noko, stdin=body, **kw)
            c.eq(r.triple(), (1, b"", fl(slug)), "%s %s" % (verb, why))
            c.ok(not fx.spawned(), "%s %s launched the worker" % (verb, why))
    # Cancellation while the body is still being read, then no worker and no files.
    fx = Fixture(c, {"mode": "hang"})
    t = c.tree()
    h = Host(t, "put", noko=fx.noko, stdin=None, key="a/x")
    fed = threading.Event()

    def feed():
        try:
            h.proc.stdin.write(blob(200000))
            h.proc.stdin.flush()
        except OSError:
            pass
        fed.set()

    feeder = threading.Thread(target=feed, daemon=True)

    def join_feeder():
        if feeder.ident is not None:
            feeder.join(DRAIN_S)
            c.ok(not feeder.is_alive(), "the feeder is still writing")

    with releasing(h.abort, join_feeder):
        feeder.start()
        drained = fed.wait(20)
        c.ok(drained, "host never drained the body, so it never reached the read loop")
        if drained:
            h.proc.send_signal(signal.SIGTERM)
        else:
            h.proc.kill()  # releases the blocked writer
        feeder.join(DRAIN_S)
        out, err = finish_host(h.proc, None, 20)
    c.eq((h.proc.returncode, out, err), (1, b"", fl("cancelled")), "cancel during body read")
    c.ok(not fx.spawned(), "cancel during body read launched the worker")
    c.eq(snapshot(t.path), {}, "cancel during body read changed the tree")


@case
def late_success_after_revocation_is_suppressed(c):
    for verb in w.VERBS:
        cfg = {"mode": "reply", "late": 0.8, "size": "request", "data": "6869", "etag": "e1"}
        fx, t, h = fixture_run(c, cfg, verb)
        h.run_async()
        c.ok(wait_marker(fx.path("replied")), "%s: no reply sent" % verb)
        h.shut()
        r = h.join(20)
        c.eq(r.triple(), (1, b"", after_start_failure(verb, "cancelled")), "late success " + verb)
        c.ok(fx.spawned() and pid_dead(fx.pid()), "%s: worker not reaped" % verb)


@case
def worker_replies_must_bind_and_match(c):
    positives = [
        ("put", {"size": "request"}, (0, None)),
        ("get", {"data": "00ff0a6f6b"}, (0, bytes.fromhex("00ff0a6f6b"))),
        ("head", {"size": 9, "etag": "tag"}, (0, b"9\ttag\n")),
        ("delete", {}, (0, b"ok\n")),
    ]
    for verb, extra, (code, want) in positives:
        fx, t, h = fixture_run(c, dict({"mode": "reply"}, **extra), verb)
        r = h.run()
        c.ok(r.code == code and r.err == b"", "positive control %s: %r" % (verb, r.triple()))
        if want is not None:
            c.eq(r.out, want, "positive control bytes " + verb)
        else:
            c.ok(PAIR.fullmatch(r.out) is not None and r.out.startswith(b"5\t"), "put control %r" % r.out)
    bind = [("attempt", {"attempt_add": 1}), ("generation", {"gen_add": 1}), ("target", {"target": "a/y"}),
            ("verb", {"verb": "head"})]
    for verb in ("get", "put", "delete"):
        for why, mut in bind:
            fx, t, h = fixture_run(c, dict({"mode": "reply", "size": "request", "etag": "e1"}, **mut), verb)
            r = h.run()
            c.eq(r.triple(), (1, b"", after_start_failure(verb, "protocol")), "stale %s reply on %s" % (why, verb))
    content = [
        ("put wrong size", "put", {"size": 4}),
        ("put empty etag", "put", {"size": "request", "etag": ""}),
        ("put etag with space", "put", {"size": "request", "etag": "a b"}),
        ("put etag with control", "put", {"size": "request", "etag": "a\u0001b"}),
        ("put long etag", "put", {"size": "request", "etag": "e" * 65}),
        ("head empty etag", "head", {"size": 1, "etag": ""}),
        ("head etag with space", "head", {"size": 1, "etag": "a b"}),
        ("success with exit 1", "get", {"exit": 1}),
        ("success with stderr", "get", {"stderr": "noise"}),
        ("truncated reply", "get", {"truncate": 20}),
        ("trailing byte", "get", {"trailing": "00"}),
        ("garbage reply", "get", {"raw": "deadbeef"}),
        ("wrong version", "get", {"raw": "0000000b" + "02" + "04" + "00" * 9}),
        ("wrong kind", "get", {"raw": "0000000b" + "01" + "03" + "00" * 9}),
        ("huge length", "get", {"raw": "7fffffff"}),
        ("unknown status", "get", {"status": 12}),
        ("error status with exit 0", "get", {"status": 3, "exit": 0}),
        ("cleanup failed without cause", "get", {"status": 10, "cause": 0, "exit": 1}),
        ("cause on plain status", "get", {"status": 3, "cause": 9, "exit": 1}),
    ]
    for why, verb, cfg in content:
        fx, t, h = fixture_run(c, dict({"mode": "reply"}, **cfg), verb)
        r = h.run()
        c.eq(r.triple(), (1, b"", after_start_failure(verb, "protocol")), why)
    # The reply status and cause pass through only as stable slugs.
    for status in range(1, 12):
        cause = 9 if status in (10, 11) else 0
        for verb in ("get", "put"):
            fx, t, h = fixture_run(c, {"mode": "reply", "status": status, "cause": cause, "exit": 1}, verb)
            r = h.run()
            slug = w.STATUS[status]
            want = fl(slug, "storage") if cause else fl(slug)
            c.eq(r.triple(), (1, b"", want), "status %s on %s" % (slug, verb))
    # Oversized reply stream.
    fx, t, h = fixture_run(c, {"mode": "flood"}, "get")
    c.eq(h.run().triple(), (1, b"", fl("protocol")), "reply over the frame cap")


@case
def success_without_a_start_is_refused(c):
    """A worker that stops reading the body was never told to start, whatever it answers."""
    fx, t, h = fixture_run(c, {"mode": "early_success"}, "put", body=blob(1 << 19))
    r = h.run()
    c.eq(r.triple(), (1, b"", fl("protocol")), "a success before any start")
    c.ok(not os.path.exists(fx.path("start_seen")), "a start was sent")
    c.ok(fx.spawned() and pid_dead(fx.pid()), "worker not reaped")


def full_pipe(owned):
    """A pipe that takes nothing more; owned releases both ends."""
    reader, writer = owned.pipe()
    os.set_blocking(writer, False)
    for chunk in (b"\0" * 4096, b"\0"):
        try:
            while True:
                os.write(writer, chunk)
        except BlockingIOError:
            pass
    os.set_blocking(writer, True)
    return reader, writer


def read_to_end(reader, limit, wait_s):
    """(bytes, ended): at most `limit` bytes up to the end of the stream, within a
    monotonic deadline."""
    os.set_blocking(reader, False)
    end, got = time.monotonic() + wait_s, b""
    while len(got) < limit:
        left = end - time.monotonic()
        if left <= 0:
            break
        if not select.select([reader], [], [], left)[0]:
            continue
        try:
            chunk = os.read(reader, limit - len(got))
        except BlockingIOError:
            continue
        if not chunk:
            return got, True
        got += chunk
    return got, False


def delivered(reader, want, wait_s):
    """Exactly `want` and then the end of the stream."""
    return read_to_end(reader, len(want) + 1, wait_s) == (want, True)


def delivery_reader_controls(c):
    """Only the exact bytes followed by end of stream pass."""
    # name, first bytes, later bytes, a second writer stays open, passes
    for what, first, later, held, passes in [
        ("silent exit", b"", b"", False, False),
        ("no end of stream", b"hi", b"", True, False),
        ("short", b"h", b"", False, False),
        ("extra", b"hi!", b"", False, False),
        ("split", b"h", b"i", False, True),
    ]:
        owned = Owned(Sys())
        try:
            reader, writer = owned.pipe()
            if held:
                owned.dup_high(writer)
            write_all(writer, first)

            def finish():
                if later:
                    write_all(writer, later)
                owned.close(writer)

            timer = threading.Timer(0.1, finish)
            timer.start()
            try:
                c.eq(delivered(reader, b"hi", 1.0), passes, "delivery reader: " + what)
            finally:
                timer.join(DRAIN_S)
        finally:
            owned.close_all()
    for code in (0, 1):
        child = subprocess.Popen([sys.executable, "-I", "-c", "import sys; sys.exit(%d)" % code],
                                 stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        with releasing(lambda: reap(child)):
            c.ok(not delivered(child.stdout.fileno(), b"hi", 30), "silent exit %d passed" % code)
            c.eq(child.wait(timeout=30), code, "silent exit status")


def flag_seen(fd, flag, wait_s):
    end = time.monotonic() + wait_s
    while time.monotonic() < end:
        if fcntl.fcntl(fd, fcntl.F_GETFL) & flag:
            return True
        time.sleep(0.002)
    return False


def interrupted_output(c, args, stream, sig, code, what):
    """A signal while a help or usage text waits on a full caller stream: a bounded
    failure that leaves the stream's flags as they were and no child."""
    owned, proc = Owned(Sys()), None

    def end():
        if proc is not None:
            reap(proc)

    with releasing(end, owned.close_all):
        _, writer = full_pipe(owned)
        flags = fcntl.fcntl(writer, fcntl.F_GETFL)
        streams = {"stdout": subprocess.PIPE, "stderr": subprocess.PIPE, stream: writer}
        proc = subprocess.Popen([NOKO, "storage"] + args, stdin=subprocess.DEVNULL, env=host_env(),
                                close_fds=True, **streams)
        c.ok(flag_seen(writer, os.O_NONBLOCK, 8), what + ": never delivering")
        proc.send_signal(sig)
        # Well inside the delivery's own ten second bound, so the signal ended it.
        finish_host(proc, None, 5)
        c.eq(proc.returncode, code, what + ": status")
        c.eq(fcntl.fcntl(writer, fcntl.F_GETFL), flags, what + ": flags not restored")


@case
def undeliverable_results_end_in_time(c):
    """A caller that never reads costs at most the grant, or a signal."""
    delivery_reader_controls(c)
    for sig in (signal.SIGINT, signal.SIGTERM):
        name = signal.Signals(sig).name
        interrupted_output(c, ["--help"], "stdout", sig, 1, "help, " + name)
        interrupted_output(c, ["frobnicate"], "stderr", sig, 2, "usage, " + name)
    for verb, how, want in [("get", "expiry", fl("timeout")),
                            ("put", "signal", fl("unknown-mutation", "cancelled"))]:
        owned, h = Owned(Sys()), None

        def end():
            if h is not None:
                h.abort()

        with releasing(end, owned.close_all):
            _, writer = full_pipe(owned)
            flags = fcntl.fcntl(writer, fcntl.F_GETFL)
            cfg = {"mode": "reply", "size": "request", "data": "6869", "etag": "e1", "late": 0.0}
            fx, t, h = fixture_run(c, cfg, verb, G(ttl=5.0 if how == "expiry" else 60.0), stdout=writer)
            h.proc.stdin.write(h.stdin)
            h.proc.stdin.close()
            h.proc.stdin = None
            c.ok(wait_marker(fx.path("replied")), "%s: no reply sent" % verb)
            # Gone only once the host reaped it, so the host is delivering.
            c.ok(pid_dead(fx.pid()), "%s: worker not reaped" % verb)
            if how == "signal":
                c.ok(flag_seen(writer, os.O_NONBLOCK, 8), verb + ": never delivering")
                h.proc.send_signal(signal.SIGTERM)
            _, err = finish_host(h.proc, None, 30)
            c.eq((h.proc.returncode, err), (1, want), "%s stdout full, %s" % (verb, how))
            c.eq(fcntl.fcntl(writer, fcntl.F_GETFL), flags, verb + ": flags not restored")
    # The same result reaches a caller that does read: exactly, then end of stream.
    owned, h = Owned(Sys()), None

    def end():
        if h is not None:
            h.abort()

    with releasing(end, owned.close_all):
        reader, writer = owned.pipe()
        fx, t, h = fixture_run(c, {"mode": "reply", "data": "6869"}, "get", stdout=writer)
        owned.close(writer)
        _, err = finish_host(h.proc, None, 30)
        c.eq((h.proc.returncode, err), (0, b""), "clean delivery")
        c.ok(delivered(reader, b"hi", DRAIN_S), "clean delivery bytes")


@case
def worker_list_replies_are_validated_against_the_request(c):
    # The continuation token binds to the tree identity, so each run builds its own.
    ht = c.tree()
    cfg = {"mode": "reply", "entries": [["a/b", 1, "e1"], ["a/c", 22, "e2"]],
           "next": w.cursor(ht.dev, ht.ino, OWNER, GEN, BUCKET, "a/", "a/", 2, "a/c")}
    fx = Fixture(c, cfg)
    r = Host(ht, "list", noko=fx.noko, prefix="a/", limit=2).run()
    c.eq(r.triple(), (0, ("a/b\t1\te1\na/c\t22\te2\nnext\t" + cfg["next"] + "\n").encode(), b""), "positive page")

    def tree_token(tree, marker, **kw):
        return w.cursor(tree.dev, tree.ino, OWNER, GEN, BUCKET, kw.get("gp", "a/"), kw.get("lp", "a/"),
                        kw.get("limit", 2), marker)

    def run_bad(why, entries, nxt_marker, **kw):
        tree = c.tree()
        nxt = "" if nxt_marker is None else tree_token(tree, nxt_marker, **kw.get("tok", {}))
        fx = Fixture(c, {"mode": "reply", "entries": entries, "next": nxt})
        r = Host(tree, "list", noko=fx.noko, prefix="a/", limit=2).run()
        c.eq(r.triple(), (1, b"", fl("protocol")), why)

    run_bad("unordered rows", [["a/c", 1, "e"], ["a/b", 1, "e"]], None)
    run_bad("duplicate rows", [["a/b", 1, "e"], ["a/b", 1, "e"]], None)
    run_bad("row outside prefix", [["b/x", 1, "e"]], None)
    run_bad("sibling prefix row", [["ab/x", 1, "e"]], None)
    run_bad("traversal row", [["a/../b", 1, "e"]], None)
    run_bad("reserved row", [["a/" + STAGE + "0123456789abcdef", 1, "e"]], None)
    run_bad("more rows than the limit", [["a/b", 1, "e"], ["a/c", 1, "e"], ["a/d", 1, "e"]], None)
    run_bad("etag with space", [["a/b", 1, "e 1"]], None)
    run_bad("marker is not the last row", [["a/b", 1, "e"], ["a/c", 1, "e"]], "a/b")
    run_bad("marker without rows", [], "a/b")
    run_bad("marker for another limit", [["a/b", 1, "e"], ["a/c", 1, "e"]], "a/c", tok={"limit": 3})
    run_bad("marker for another prefix", [["a/b", 1, "e"], ["a/c", 1, "e"]], "a/c", tok={"gp": "a/b/"})
    # A garbage token and a request cursor that the page does not progress past.
    tree = c.tree()
    fx = Fixture(c, {"mode": "reply", "entries": [["a/b", 1, "e"]], "next": "not a token"})
    c.eq(Host(tree, "list", noko=fx.noko, prefix="a/", limit=2).run().triple(), (1, b"", fl("protocol")), "garbage token")
    tree = c.tree()
    fx = Fixture(c, {"mode": "reply", "entries": [["a/b", 1, "e"]], "next": ""})
    cur = tree_token(tree, "a/b")
    c.eq(Host(tree, "list", noko=fx.noko, prefix="a/", limit=2, cursor=cur).run().triple(), (1, b"", fl("protocol")),
         "no progress past the request cursor")


# The bound replies a worker can fall back to when it cannot encode a success, as
# (status, cause), with what the host must print for each after the start.
FALLBACKS = {
    (11, 8): (1, b"", fl("unknown-mutation", "protocol")),
    (8, 0): (1, b"", fl("protocol")),
}


def worker_fallback_replies_keep_their_uncertainty(c):
    """Only the reply itself says whether a mutation is uncertain. It passes unchanged."""
    for verb in ("put", "delete"):
        seen = {}
        for (status, cause), want in FALLBACKS.items():
            fx, t, h = fixture_run(c, {"mode": "reply", "status": status, "cause": cause, "exit": 1}, verb)
            seen[status, cause] = h.run().triple()
            what = "fallback (%d, %d) on %s" % (status, cause, verb)
            c.ok(os.path.exists(fx.path("started")), what + ": the start frame was not read")
            c.eq(seen[status, cause], want, what)
            c.ok(fx.spawned() and pid_dead(fx.pid()), what + ": worker not reaped")
        # A double that demotes only (11, 8) prints what (8, 0) prints, and must fail.
        c.ok(seen[8, 0] != FALLBACKS[11, 8], verb + ": a demoted fallback passes")


@case
def worker_failures_are_classified_and_redacted(c):
    secret = "/Users/someone/secret token=abc123\n"
    table = [
        ("known slug", {"mode": "slug", "text": "storage\n"}, "storage"),
        ("not found slug", {"mode": "slug", "text": "not-found\n"}, "not-found"),
        ("limit slug", {"mode": "slug", "text": "limit\n"}, "limit"),
        ("unknown mutation slug is not trusted", {"mode": "slug", "text": "unknown-mutation\n"}, "unavailable"),
        ("cleanup slug is not trusted", {"mode": "slug", "text": "cleanup-failed\n"}, "unavailable"),
        ("free text", {"mode": "slug", "text": secret}, "unavailable"),
        ("slug without newline", {"mode": "slug", "text": "storage"}, "unavailable"),
        ("two slugs", {"mode": "slug", "text": "storage\nstorage\n"}, "unavailable"),
        ("long stderr", {"mode": "slug", "text": "storage\n" + "x" * 500}, "unavailable"),
        ("slug with exit 0", {"mode": "slug", "text": "storage\n", "exit": 0}, "unavailable"),
        ("slug with exit 2", {"mode": "slug", "text": "storage\n", "exit": 2}, "unavailable"),
        ("silent exit", {"mode": "silent"}, "unavailable"),
        ("silent exit 0", {"mode": "silent", "exit": 0}, "unavailable"),
        ("no reply frame, exit 0", {"mode": "reply", "raw": ""}, "unavailable"),
    ]
    for why, cfg, slug in table:
        for verb in ("get", "put", "delete"):
            fx, t, h = fixture_run(c, cfg, verb)
            r = h.run()
            want = after_start_failure(verb, slug)
            c.ok(os.path.exists(fx.path("started")), "%s on %s: the start frame was not read" % (why, verb))
            c.eq(r.triple(), (1, b"", want), "%s on %s" % (why, verb))
            c.ok(b"secret" not in r.err and b"abc123" not in r.err and b"/Users" not in r.err, "leaked text: " + why)
            c.ok(fx.spawned() and pid_dead(fx.pid()), "%s on %s: worker not reaped" % (why, verb))
    # Before start a known slug is an ordinary failure. The body is larger than a pipe
    # holds, so a worker that reads nothing exits before the host can send start.
    for slug in ("storage", "not-found"):
        fx, t, h = fixture_run(c, {"mode": "early", "text": slug + "\n"}, "put", body=blob(1 << 19))
        c.eq(h.run().triple(), (1, b"", fl(slug)), "%s before start" % slug)
        c.ok(not os.path.exists(fx.path("started")) and pid_dead(fx.pid()), "%s before start: worker" % slug)
    # Forced cleanup failure and unknown mutation arrive with their primary cause.
    for verb in ("put", "delete"):
        fx, t, h = fixture_run(c, {"mode": "reply", "status": 10, "cause": 9, "exit": 1}, verb)
        c.eq(h.run().triple(), (1, b"", fl("cleanup-failed", "storage")), "cleanup failed " + verb)
        fx, t, h = fixture_run(c, {"mode": "reply", "status": 11, "cause": 5, "exit": 1}, verb)
        c.eq(h.run().triple(), (1, b"", fl("unknown-mutation", "cancelled")), "unknown mutation " + verb)
    worker_fallback_replies_keep_their_uncertainty(c)
    # A worker that ignores the stop request is killed after the grace period.
    fx, t, h = fixture_run(c, {"mode": "hang", "ignore_term": True}, "put")
    h.run_async()
    c.ok(wait_marker(fx.path("started")), "hang worker did not start")
    h.shut()
    r = h.join(20)
    c.eq(r.triple(), (1, b"", fl("unknown-mutation", "cancelled")), "stubborn worker")
    c.ok(pid_dead(fx.pid()), "stubborn worker survived")


@case
def worker_inherits_only_its_five_descriptors(c):
    # The launcher takes every number through TOP in the host, so the host's pipes to
    # the worker lie above 1024 and a surviving request writer would keep the worker
    # from seeing end of stream. The harness keeps its own limit.
    top, limit = 1100, 2048
    # The worker gives up first, then the grant ends, then the guard around the host.
    worker_s, grant_s, guard_s = 20, 45.0, 90
    for verb in ("put", "delete"):
        fx = Fixture(c, {"mode": "reply", "size": "request", "scan": limit, "deadline_s": worker_s})
        t = c.tree()
        stdin, key = request_args(verb)
        record = fx.path("filled")

        def launcher(dfd, gfd, argv, env):
            return [sys.executable, "-IB", str(HERE / "fill_exec.py"), str(dfd), str(gfd), str(top), str(limit),
                    record, json.dumps(env), *argv]

        h = None
        try:
            h = Host(t, verb, G(ttl=grant_s), noko=fx.noko, stdin=stdin, key=key, launcher=launcher)
            r = h.run(timeout=guard_s)
            c.ok(os.path.exists(record), verb + ": the launcher did not complete its setup")
            if os.path.exists(record):
                with open(record) as f:
                    filled = json.load(f)
                c.eq((filled["low"], filled["high"], filled["above"]), (3, top, True), verb + ": filled range")
            c.ok(not os.path.exists(fx.path("timeout")), verb + ": the worker gave up waiting")
            c.ok(os.path.exists(fx.path("eof")), verb + ": the request never ended")
            c.ok(os.path.exists(fx.path("started")), verb + ": the start frame was not read")
            c.eq((r.code, r.err), (0, b""), verb + " with filled descriptors")
            found = None
            if os.path.exists(fx.path("fds")):
                with open(fx.path("fds")) as f:
                    found = json.load(f)
            c.eq(found, [], verb + ": inherited descriptors")
        finally:
            if h is not None:
                h.abort()
            c.ok(fx.spawned() and fx.pid() > 0 and pid_dead(fx.pid()), verb + ": worker not reaped")
    request_writer_left_open_times_out(c)
    direct_launch_releases_what_it_takes(c)


def request_writer_left_open_times_out(c):
    """Control of the case above: the harness holds the request writer, so the worker
    must record a timeout, never the end of the request or a start."""
    fx = Fixture(c, {"mode": "reply", "deadline_s": 3})
    t = c.tree()
    # A raw grant pipe would take exactly these two numbers.
    c.ok(not fd_open(3) and not fd_open(4), "open writer: slots 3 and 4 start free")
    began = time.monotonic()
    with direct_worker(t, [fx.sibling]) as child:
        child.send(w.u(1, 4) + b"g")  # one frame stands for the grant
        child.proc.stdin.write(b"part of a request")
        child.proc.stdin.flush()
        try:
            code = child.proc.wait(timeout=60)
        except subprocess.TimeoutExpired:
            code = None
    c.eq(code, 9, "open writer: the worker's exit")
    c.ok(time.monotonic() - began >= 3, "open writer: the worker left before its deadline")
    c.ok(os.path.exists(fx.path("granted")), "open writer: the grant was not read")
    c.ok(os.path.exists(fx.path("timeout")), "open writer: no timeout was recorded")
    c.ok(not os.path.exists(fx.path("eof")), "open writer: an end of request was recorded")
    c.ok(not os.path.exists(fx.path("started")), "open writer: a start was read")
    c.ok(child.proc.returncode is not None and pid_dead(child.proc.pid), "open writer: worker not reaped")


def direct_launch_releases_what_it_takes(c):
    """Refuses each step of a direct launch in turn."""
    fx = Fixture(c, {"mode": "reply", "deadline_s": 3})
    t = c.tree()

    def launch(sys_):
        with direct_worker(t, [fx.sibling], sys_) as child:
            child.send(w.u(1, 4) + b"g")

    before = [("pipe", 1), ("dup_high", 1), ("close", 1), ("dup_high", 2), ("close", 2), ("dup_high", 3),
              ("dup_to", 1), ("dup_to", 2), ("popen", 1)]
    # The grant write, the first close of the setup and the close of the writer.
    after = [("write", 1), ("close", 3), ("close", 7)]
    for rows, children in ((before, 0), (after, 1)):
        for step, nth in rows:
            what = "launch with %s %d refused" % (step, nth)
            sys_ = Recording(step, nth)
            refused(c, what, lambda: launch(sys_))
            c.eq(len(sys_.procs), children, what + ": children")
            released(c, sys_, t, what)
    # A short write goes on and a write without progress fails.
    sent = []
    write_all(-1, b"abc", lambda fd, data: sent.append(bytes(data[:1])) or 1)
    c.eq(sent, [b"a", b"b", b"c"], "short writes")
    refused(c, "a stalled write", lambda: write_all(-1, b"abc", lambda fd, data: 0))


@case
def missing_or_unsafe_sibling_fails_without_fallback(c):
    t = c.tree()
    poison_hit = os.path.join(POISON, "hit")
    # No sibling at all, with a poisoned PATH holding one.
    fx = Fixture(c, {}, worker=False)
    for verb in ("get", "put", "delete"):
        r = cli(t, verb, noko=fx.noko, stdin=b"x" if verb == "put" else b"")
        c.eq(r.triple(), (1, b"", fl("unavailable")), "missing sibling " + verb)
    c.ok(not os.path.exists(poison_hit), "PATH sibling was used")
    # Unsafe sibling shapes: link, directory, fifo, writable, not executable.
    shapes = ["symlink", "directory", "fifo", "group-writable", "not-executable", "empty-file-ok-mode"]
    for shape in shapes:
        fx = Fixture(c, {"mode": "hang"}, worker=True)
        sib = fx.sibling
        real = fx.path("real-worker")
        os.rename(sib, real)
        if shape == "symlink":
            os.symlink(real, sib)
        elif shape == "directory":
            os.mkdir(sib, 0o700)
        elif shape == "fifo":
            os.mkfifo(sib, 0o700)
        elif shape == "group-writable":
            shutil.copy(real, sib)
            os.chmod(sib, 0o770)
        elif shape == "not-executable":
            shutil.copy(real, sib)
            os.chmod(sib, 0o600)
        else:
            open(sib, "wb").close()
            os.chmod(sib, 0o700)
        r = cli(t, "get", noko=fx.noko)
        if shape == "empty-file-ok-mode":
            # A regular executable that is not a worker: it launches and fails as a lost worker.
            c.eq(r.triple(), (1, b"", fl("unavailable")), "empty executable")
        else:
            c.eq(r.triple(), (1, b"", fl("unavailable")), "unsafe sibling " + shape)
            c.ok(not os.path.exists(fx.path("spawned")), "unsafe sibling %s was launched" % shape)
        r = cli(t, "put", noko=fx.noko, stdin=b"x")
        c.ok(r.code == 1 and r.out == b"", "unsafe sibling put " + shape)
    # A symlinked host resolves to the real directory and uses its sibling.
    fx = Fixture(c, {"mode": "reply", "data": "6f6b"})
    other = c.sub("linkdir")
    link = os.path.join(other, "noko")
    os.symlink(fx.noko, link)
    r = cli(t, "get", noko=link)
    c.eq((r.code, r.out), (0, b"ok"), "symlinked host used its real sibling")
    c.ok(fx.spawned(), "real sibling not launched through the link")
    c.ok(not os.path.exists(poison_hit), "PATH sibling was used")


@case
def cleanup_and_reaping_after_every_exit(c):
    # Success, failure and kill paths must leave no child behind and no descriptor open.
    for cfg in ({"mode": "reply", "data": ""}, {"mode": "slug", "text": "storage\n"}, {"mode": "silent"},
                {"mode": "reply", "raw": "ff"}):
        fx, t, h = fixture_run(c, cfg, "get")
        h.run()
        c.ok(fx.spawned() and pid_dead(fx.pid()), "worker survived %r" % (cfg["mode"],))
    c.ok(not os.path.exists(os.path.join(POISON, "hit")), "PATH sibling was used")


# -------------------------------------------------- the real worker, typed frames direct

def decode_out(c, r, want_status, verb, att, gen, target, what):
    try:
        rep = w.decode_reply(r.out)
    except Exception as e:  # noqa: BLE001
        c.ok(False, "%s: reply did not decode: %s (%r)" % (what, e, r.out[:80]))
        return None
    c.eq((rep["attempt"], rep["gen"], rep["verb"], rep["target"], rep["status"]),
         (att, gen, verb, target, want_status), what + " binding")
    return rep


@case
def real_worker_typed_frames_for_every_verb(c):
    t = c.tree()
    g = G()
    gb = g.frame(t)
    att = 41

    def drive(verb, name, body=b"", limit=0, cursor="", attempt=att, owner=OWNER, gen=GEN, bucket=BUCKET):
        req = w.request(attempt, owner, gen, verb, bucket, name, length=len(body), limit=limit, cursor=cursor,
                        payload=body)
        return run_worker(t, gb, req, w.start(attempt), close_chan=False), req

    r, _ = drive("put", "a/x", b"hello")
    rep = decode_out(c, r, 0, "put", att, GEN, "a/x", "put")
    c.eq((r.code, r.err), (0, b""), "put exit")
    if rep:
        c.eq(rep["size"], 5, "put size")
        c.ok(re.fullmatch(r"[\x21-\x7e]{1,64}", rep["etag"]) is not None, "put etag")
    etag = rep["etag"] if rep else None
    r, _ = drive("head", "a/x")
    rep = decode_out(c, r, 0, "head", att, GEN, "a/x", "head")
    c.eq((r.code, r.err), (0, b""), "head exit")
    if rep:
        c.eq(rep["size"], 5, "head size")
        c.ok(re.fullmatch(r"[\x21-\x7e]{1,64}", rep["etag"]) is not None, "head etag")
    del etag
    r, _ = drive("get", "a/x")
    rep = decode_out(c, r, 0, "get", att, GEN, "a/x", "get")
    c.eq((r.code, r.err), (0, b""), "get exit")
    if rep:
        c.eq(rep["data"], b"hello", "get bytes")
    c.eq(r.out, w.reply(att, GEN, "get", "a/x", data=b"hello"), "get exact reply bytes")
    r, _ = drive("list", "a/", limit=10)
    rep = decode_out(c, r, 0, "list", att, GEN, "a/", "list")
    if rep:
        c.eq(([e[0] for e in rep["entries"]], [e[1] for e in rep["entries"]], rep["nxt"]), (["a/x"], [5], ""), "list rows")
    r, _ = drive("list", "a/", limit=1, cursor="")
    c.eq(r.code, 0, "list limit one")
    r, _ = drive("delete", "a/x")
    c.eq(r.out, w.reply(att, GEN, "delete", "a/x"), "delete exact reply bytes")
    c.eq(r.code, 0, "delete exit")
    r, _ = drive("get", "a/x")
    rep = decode_out(c, r, 3, "get", att, GEN, "a/x", "get after delete")
    c.eq((r.code, r.err), (1, b"not-found\n"), "get after delete exit and slug")
    c.eq(r.out, w.reply(att, GEN, "get", "a/x", status=3), "failure reply bytes")
    # Sibling checks at the worker too.
    cases = [("owner", dict(owner=OWNER + 1), 2, b"denied\n"), ("generation", dict(gen=GEN + 1), 2, b"denied\n"),
             ("bucket", dict(bucket="otherbucket"), 2, b"denied\n")]
    for why, kw, status, slug in cases:
        r, _ = drive("get", "a/x", **kw)
        c.eq((r.code, r.err), (1, slug), "worker " + why)
        decode_out(c, r, status, "get", att, kw.get("gen", GEN), "a/x", "worker " + why)
    for name, status, slug in [("ab/x", 2, b"denied\n"), ("a/../x", 1, b"invalid-input\n"), ("a/x/", 1, b"invalid-input\n")]:
        r, _ = drive("get", name)
        c.eq((r.code, r.err), (1, slug), "worker name " + name)
    small = G(max_bytes=10).frame(t)
    req = w.request(att, OWNER, GEN, "put", BUCKET, "a/y", length=11, payload=b"x" * 11)
    r = run_worker(t, small, req, w.start(att))
    c.eq((r.code, r.err), (1, b"limit\n"), "worker put over the ceiling")
    decode_out(c, r, 4, "put", att, GEN, "a/y", "worker limit")
    c.ok(not os.path.exists(t.obj("a/y")), "worker wrote an oversized object")
    req = w.request(att, OWNER, GEN, "list", BUCKET, "a/", limit=0)
    c.eq(run_worker(t, gb, req, w.start(att)).err, b"invalid-input\n", "worker list limit zero")


@case
def real_worker_framing_start_and_authority_faults(c):
    t = c.tree()
    g = G()
    gb = g.frame(t)
    att = 5
    req = w.request(att, OWNER, GEN, "put", BUCKET, "a/x", length=3, payload=b"abc")
    st = w.start(att)
    # No effect may happen in any of these.
    faults = [
        ("trailing byte after request", dict(stdin_tail=b"x"), b"protocol\n", False),
        ("second frame after request", dict(stdin_tail=req), b"protocol\n", False),
        ("request cut short", dict(req=req[:-2]), b"protocol\n", False),
        ("request cut in the header", dict(req=req[:2]), b"cancelled\n", False),
        ("empty request stream", dict(req=b""), b"cancelled\n", False),
        ("request over the frame cap", dict(req=w.u(w.FRAME_MAX + 1, 4) + b"\x01\x02"), b"protocol\n", False),
        ("request with unknown verb", dict(req=req[:30] + b"\x09" + req[31:]), b"protocol\n", False),
        ("request with wrong version", dict(req=req[:4] + b"\x02" + req[5:]), b"protocol\n", False),
        ("start for another attempt", dict(start=w.start(att + 1)), b"protocol\n", True),
        ("start refused", dict(start=w.start(att, 0)), b"cancelled\n", True),
        ("start flag 2", dict(start=w.start(att, 2)), b"protocol\n", True),
        ("no start, channel closed", dict(start=b"", close_chan=True), b"cancelled\n", True),
        ("start then control byte", dict(chan_tail=b"x"), b"cancelled\n", True),
        ("start then end of stream", dict(close_chan=True), b"cancelled\n", True),
        ("start frame cut short", dict(start=st[:5], close_chan=True), b"protocol\n", True),
        ("start frame twice", dict(start=st + st), b"cancelled\n", True),
    ]
    for why, kw, slug, has_reply in faults:
        before = snapshot(t.path)
        r = run_worker(t, gb, kw.get("req", req), kw.get("start", st), close_chan=kw.get("close_chan", False),
                       chan_tail=kw.get("chan_tail", b""), stdin_tail=kw.get("stdin_tail", b""))
        c.eq((r.code, r.err), (1, slug), why)
        if not has_reply:
            c.eq(r.out, b"", why + " wrote a reply")
        else:
            c.ok(len(r.out) > 0, why + " wrote no failure reply")
            if r.out:
                decode_out(c, r, w.STATUS.index(slug.decode().strip()), "put", att, GEN, "a/x", why)
        c.eq(snapshot(t.path), before, why + " changed the tree")
    c.ok(not os.path.exists(t.obj("a/x")), "a faulted put left an object")
    # Arguments are not accepted.
    r = run_worker(t, gb, req, st, argv=["x"])
    c.eq((r.code, r.out), (2, b""), "worker with an argument")
    # A start that never arrives ends at the grant deadline.
    short = G(ttl=1.5).frame(t)
    t0 = time.monotonic()
    r = run_worker(t, short, req, b"", close_chan=False, timeout=30)
    c.eq((r.code, r.err), (1, b"timeout\n"), "start never sent")
    c.ok(time.monotonic() - t0 < 15, "timeout took too long")
    # Authority checks before every verb: end of stream or control data after start.
    for verb in w.VERBS:
        for tail, close in ((b"x", False), (b"", True)):
            tt = c.tree()
            prime(c, tt)
            before = snapshot(tt.path)
            name = "a/" if verb == "list" else "a/x"
            body = b"new" if verb == "put" else b""
            rq = w.request(att, OWNER, GEN, verb, BUCKET, name, length=len(body), limit=5 if verb == "list" else 0,
                           payload=body)
            r = run_worker(tt, G().frame(tt), rq, w.start(att), close_chan=close, chan_tail=tail)
            c.eq((r.code, r.err), (1, b"cancelled\n"), "revoked before effect %s" % verb)
            c.eq(snapshot(tt.path), before, "revoked %s changed the tree" % verb)
    # Grant faults at the worker. They fail before the request is read.
    for why, kw, slug in [
        ("wrong inode", dict(ino=t.ino + 1), b"denied\n"),
        ("wrong device", dict(dev=(t.dev + 1) & 0xFFFFFFFF), b"denied\n"),
        ("expired", dict(deadline_ns=time.time_ns() - 10**9), b"timeout\n"),
        ("lifetime over ten minutes", dict(ttl=660.0), b"protocol\n"),
        ("prefix without slash", dict(prefix="a"), b"invalid-input\n"),
        ("reserved prefix", dict(prefix=".soko/"), b"invalid-input\n"),
        ("invalid bucket", dict(bucket="Bad_Bucket"), b"invalid-input\n"),
        ("unknown verb bit", dict(verbs_raw=0x20), b"protocol\n"),
    ]:
        before = snapshot(t.path)
        r = run_worker(t, G(**kw).frame(t), req, st)
        c.eq((r.code, r.out, r.err), (1, b"", slug), "worker grant fault " + why)
        c.eq(snapshot(t.path), before, why + " changed the tree")
    os.chmod(t.path, 0o755)
    r = run_worker(t, gb, req, st)
    c.eq((r.code, r.err), (1, b"denied\n"), "worker with a group readable directory")
    os.chmod(t.path, 0o700)
    bad_frame = bytes(gb[:4]) + b"\x02" + gb[5:]
    c.eq(run_worker(t, bad_frame, req, st).err, b"protocol\n", "worker grant version")
    c.eq(run_worker(t, gb[:10], req, b"", close_chan=True).err, b"protocol\n", "worker grant cut short")
    c.eq(run_worker(t, b"", req, b"", close_chan=True).err, b"cancelled\n", "worker grant never sent")
    # A grant write that fails still reaps the real worker and closes each end once.
    sys_ = Recording("write")
    refused(c, "worker grant write refused", lambda: run_worker(t, gb, req, st, sys_=sys_))
    c.eq(len(sys_.procs), 1, "worker grant write refused: children")
    released(c, sys_, t, "worker grant write refused")
    c.ok(not os.path.exists(t.obj("a/x")), "grant faults left an object")


@case
def real_worker_interacts_with_hostile_tree_through_host_pair(c):
    # The same hostile node must be refused by the worker alone, without the host in front.
    t = c.tree()
    prime(c, t)
    os.symlink(c.outside(), os.path.join(t.path, "store", BUCKET, "evil"))
    before = snapshot(t.path)
    att = 3
    req = w.request(att, OWNER, GEN, "get", BUCKET, "a/x")
    r = run_worker(t, G().frame(t), req, w.start(att))
    c.eq((r.code, r.err), (1, b"storage\n"), "worker refuses a link")
    decode_out(c, r, 9, "get", att, GEN, "a/x", "worker link refusal")
    c.eq(snapshot(t.path), before, "worker changed a hostile tree")
    c.outside_intact()


# ------------------------------------------------------------------------------- main

def parse_args():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--bin-dir", default=str(REPO / ".raven" / "bin"))
    ap.add_argument("--noko")
    ap.add_argument("--worker")
    ap.add_argument("--only", default="")
    ap.add_argument("--list", action="store_true")
    ap.add_argument("--keep", action="store_true")
    return ap.parse_args()


def make_run_dir():
    r = subprocess.run([sys.executable, "-B", str(REPO / "scripts" / "odin_paths.py")], capture_output=True,
                       text=True, cwd=str(REPO))
    if r.returncode != 0:
        die("scripts/odin_paths.py failed: " + r.stderr.strip())
    root = r.stdout.strip()
    return tempfile.mkdtemp(prefix="run.", dir=root)


def main():
    global RUN_DIR, NOKO, WORKER, POISON
    args = parse_args()
    if args.list:
        for fn in CASES:
            print(fn.__name__)
        return 0
    if sys.platform != "darwin":
        die("macOS only")
    for fd in (3, 4):
        if fd_open(fd):
            die("descriptor %d is open; run with only the standard descriptors" % fd)
    noko = args.noko or os.path.join(args.bin_dir, "noko")
    worker = args.worker or os.path.join(args.bin_dir, "noko-storage")
    for p in (noko, worker):
        if not os.path.isfile(p) or not os.access(p, os.X_OK):
            die("missing executable %s (run mise run build:noko or pass --noko and --worker)" % p)
    RUN_DIR = make_run_dir()
    os.chmod(RUN_DIR, 0o700)
    failures = 0
    try:
        real = os.path.join(RUN_DIR, "real")
        os.mkdir(real, 0o700)
        NOKO, WORKER = os.path.join(real, "noko"), os.path.join(real, "noko-storage")
        shutil.copy2(noko, NOKO)
        shutil.copy2(worker, WORKER)
        os.chmod(NOKO, 0o755)
        os.chmod(WORKER, 0o755)
        # A PATH directory with a sibling that must never run.
        POISON = os.path.join(RUN_DIR, "poison")
        os.mkdir(POISON, 0o700)
        with open(os.path.join(POISON, "noko-storage"), "w") as f:
            f.write("#!/bin/sh\n: > %s\n" % shlex.quote(os.path.join(POISON, "hit")))
        os.chmod(os.path.join(POISON, "noko-storage"), 0o700)
        for fn in CASES:
            if args.only and args.only not in fn.__name__:
                continue
            c = Case(fn.__name__)
            started = time.monotonic()
            try:
                fn(c)
            except Exception:  # noqa: BLE001
                c.errors.append("exception:\n" + traceback.format_exc())
            finally:
                c.close()
            try:
                leftover = os.waitpid(-1, os.WNOHANG)
                c.errors.append("a child process was left unreaped: %r" % (leftover,))
            except ChildProcessError:
                pass
            if os.path.exists(os.path.join(POISON, "hit")):
                c.errors.append("the PATH sibling ran")
            took = time.monotonic() - started
            if c.errors:
                failures += 1
                print("FAIL %s (%.1fs)" % (c.name, took))
                for e in c.errors[:40]:
                    print("  - " + e)
                if len(c.errors) > 40:
                    print("  ... %d more" % (len(c.errors) - 40))
            else:
                print("PASS %s (%.1fs)" % (c.name, took))
            sys.stdout.flush()
    finally:
        if args.keep:
            print("kept " + RUN_DIR)
        else:
            shutil.rmtree(RUN_DIR, ignore_errors=True)
    print("%s: %d failed" % ("FAILED" if failures else "OK", failures))
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
