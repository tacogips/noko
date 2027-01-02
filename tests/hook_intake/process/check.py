#!/usr/bin/env python3
"""Real process harness for `noko hook intake --once`.

Usage:
  check.py --debug ABS_NOKO [--speed ABS_NOKO] [--fault ABS_NOKO]
           [--only SUBSTR]... [--keep-going] [--list]

Flags:
  --debug PATH   Absolute path of a pinned debug build of the noko CLI.
  --speed PATH   Absolute path of a pinned -o:speed build. Every cross-binary
                 case runs once per given binary. At least one of --debug and
                 --speed is required, except with --list.
  --fault PATH   Absolute path of a build made with -define:EVENTSTORE_FAULTS=true.
                 It enables the crash, failure and cancel injection cases. Only
                 that build reads NOKO_EVENTS_FAULT. Without it those cases are
                 skipped and the run says so.
  --only TEXT    Run only cases whose name contains TEXT. Repeatable.
  --keep-going   Continue after a failed case. The default stops at the first
                 case with a failed check, as the design asks.
  --list         Print the case names and exit.

Exit status: 0 all checks passed, 1 a check failed or the harness aborted,
2 bad usage.

Scope. Every case drives a real process. Intake runs bind the literal IPv4
loopback address, use direct sockets and have bounded waits. The store, the
registrations and all fixtures live under a private 0700 run directory made
with scripts/odin_paths.py, as tests/event_delivery does. Keys are invented.
Nothing reads user data, the network beyond 127.0.0.1, or the environment of
the caller: children get a fixed PATH and HOME, TMPDIR, TMP and TEMP point at
the private run directory. Expected values are computed here, independently of
the Odin code: HMAC-SHA256 signing, canonical payload JSON, event IDs, replay
keys, digests, sink frame bytes and the exact JSON report lines. Rows are read
back with the Python sqlite3 module in immutable mode, only while no writer
runs. Only the owned run directory is removed at exit. Every child process and
socket is tracked and released on every exit path.
"""
import argparse
import atexit
import base64
import fcntl
import hashlib
import hmac
import json
import os
import queue
import re
import select
import shutil
import signal
import socket
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
from contextlib import ExitStack, contextmanager
from pathlib import Path
sys.path.append(str(Path(__file__).resolve().parents[3] / "scripts"))
sys.path.append(str(Path(__file__).resolve().parents[2]))
import check_modes  # noqa: E402
import verdicts  # noqa: E402
import lifetime_controls  # noqa: E402

ROOT = Path(__file__).resolve().parents[3]
HOST = "127.0.0.1"
ROUTE = "POST /hooks/v1 HTTP/1.1"
SVIX = "svix-v1"
TSBODY = "timestamp-body-v1"
PROFILES = (SVIX, TSBODY)
SUCCESS = (200, 202, 204, 422)
REASON = {200: "OK", 202: "Accepted", 204: "No Content", 400: "Bad Request", 401: "Unauthorized", 403: "Forbidden",
          408: "Request Timeout", 409: "Conflict", 413: "Content Too Large", 422: "Unprocessable Content",
          429: "Too Many Requests", 503: "Service Unavailable"}
MARK = "LEAKMARK"

failures = []
checked = 0
LIVE = []
SOCKS = []
REGISTRY_LOCK = threading.Lock()
PEAKS = [0, 0]
RACE_CLIENTS = []  # Only the main thread records starts and removes joined workers.
PRIVATE = None
WORK = None
BASE_ENV = {}
counter = [0]
id_counter = [0]


class Abort(Exception):
    """Unexpected harness-level behavior. The run stops."""


def check(cond, what):
    global checked
    checked += 1
    if not cond:
        failures.append(what)
        print(f"FAIL: {what}", flush=True)
    return bool(cond)


def error_details(error):
    if isinstance(error, BaseExceptionGroup):
        return f"{error.message}: " + "; ".join(error_details(member) for member in error.exceptions)
    return repr(error)


@contextmanager
def retiring(release, *args):
    """Attempt teardown while preserving the exception already in flight."""
    try:
        yield
    except BaseException as primary:
        try:
            release(*args)
        except BaseException as secondary:
            detail = f"cleanup failed: {error_details(secondary)}"
            primary.add_note(detail)
            print(detail, file=sys.stderr, flush=True)
        raise
    else:
        release(*args)


def release_all(actions):
    errors = []
    for action in actions:
        try:
            action()
        except BaseException as error:
            errors.append(error)
    if len(errors) == 1:
        raise errors[0]
    if errors:
        raise BaseExceptionGroup("fixture teardown", errors)


def register(registry, resource, index, release):
    try:
        with REGISTRY_LOCK:
            registry.append(resource)
            PEAKS[index] = max(PEAKS[index], len(registry))
            if len(registry) > 2:
                raise Abort(f"fixture registry {index} exceeds its bound of two")
    except BaseException:
        with retiring(release, resource):
            raise
    return resource


def unregister(registry, resource):
    with REGISTRY_LOCK:
        for index, owned in enumerate(registry):
            if owned is resource:
                del registry[index]
                break


def outstanding():
    with REGISTRY_LOCK:
        return tuple(LIVE), tuple(SOCKS)


def retire_process(p):
    def stop():
        if p.poll() is None:
            p.kill()

    def reap():
        if p.returncode is None:
            p.wait(timeout=10)

    streams = [stream for stream in (p.stdin, p.stdout, p.stderr) if stream is not None]
    try:
        release_all([stop, reap, *(stream.close for stream in streams if not stream.closed)])
    finally:
        if p.returncode is not None and all(stream.closed for stream in streams):
            unregister(LIVE, p)


def spawn(*args, **kwargs):
    return register(LIVE, subprocess.Popen(*args, **kwargs), 0, retire_process)


def retire_socket(sock):
    sock.close()
    unregister(SOCKS, sock)


def track_socket(sock):
    return register(SOCKS, sock, 1, retire_socket)


def cleanup():
    if any(worker.is_alive() for worker in RACE_CLIENTS):
        raise Abort("cannot sweep fixtures with live race clients")
    processes, sockets = outstanding()
    release_all([*(lambda p=p: retire_process(p) for p in processes),
                 *(lambda s=s: retire_socket(s) for s in sockets)])
    if any(outstanding()):
        raise Abort("fixture registry still contains resources after cleanup")


def cleanup_private(path):
    cleanup()
    shutil.rmtree(path, ignore_errors=True)


def private_run_dir():
    """Private 0700 run directory under the AGENTS build path. Same scheme as tests/event_delivery."""
    user_tmp = subprocess.run(["getconf", "DARWIN_USER_TEMP_DIR"], check=True, stdout=subprocess.PIPE,
                              stdin=subprocess.DEVNULL, timeout=30).stdout.decode().strip()
    env = dict(os.environ, ODIN_BUILD_ROOT=os.path.join(os.path.realpath(user_tmp), "odin"))
    root = subprocess.run(["python3", "-B", str(ROOT / "scripts" / "odin_paths.py")], check=True, env=env, cwd=ROOT,
                          stdout=subprocess.PIPE, stdin=subprocess.DEVNULL, timeout=60).stdout.decode().strip()
    path = Path(tempfile.mkdtemp(prefix="run.", dir=root)).resolve()
    os.chmod(path, 0o700)
    atexit.register(cleanup_private, path)
    return path


def fresh(name):
    counter[0] += 1
    d = WORK / f"{counter[0]:03d}-{name}"
    d.mkdir(mode=0o700)
    os.chmod(d, 0o700)
    return d


# ---------------------------------------------------------------- independent expectations

class Lex(str):
    """A number lexeme kept exactly."""


class Obj(list):
    """Decoded object as ordered key/value pairs."""


def _no_constant(x):
    raise ValueError(x)


def enc_str(s):
    out = ['"']
    for ch in s:
        o = ord(ch)
        if ch == '"':
            out.append('\\"')
        elif ch == "\\":
            out.append("\\\\")
        elif ch == "\b":
            out.append("\\b")
        elif ch == "\f":
            out.append("\\f")
        elif ch == "\n":
            out.append("\\n")
        elif ch == "\r":
            out.append("\\r")
        elif ch == "\t":
            out.append("\\t")
        elif o < 0x20:
            out.append("\\u%04x" % o)
        else:
            out.append(ch)
    out.append('"')
    return "".join(out)


def canon(v):
    if isinstance(v, Obj):
        items = sorted(v, key=lambda kv: kv[0].encode("utf-8"))
        return "{" + ",".join(enc_str(k) + ":" + canon(x) for k, x in items) + "}"
    if isinstance(v, list):
        return "[" + ",".join(canon(x) for x in v) + "]"
    if isinstance(v, Lex):
        return str.__str__(v)
    if isinstance(v, str):
        return enc_str(v)
    if v is True:
        return "true"
    if v is False:
        return "false"
    if v is None:
        return "null"
    raise ValueError(repr(v))


def canonical_payload(text):
    v = json.loads(text, object_pairs_hook=Obj, parse_int=Lex, parse_float=Lex, parse_constant=_no_constant)
    return canon(v).encode("utf-8")


def digest_of(t, payload_text):
    return hashlib.sha256(f"{t}.".encode() + canonical_payload(payload_text)).digest()


def event_id(t, payload_text):
    return digest_of(t, payload_text).hex()


def b64(x):
    return base64.b64encode(x).decode()


def derive_key(label, n):
    out = b""
    i = 0
    while len(out) < n:
        out += hashlib.sha256(f"noko-hook-process-test-key/{label}/{i}".encode()).digest()
        i += 1
    return out[:n]


def b(v):
    return "true" if v else "false"


def reply_bytes(status):
    return f"HTTP/1.1 {status} {REASON[status]}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".encode()


def announce_text(port):
    return f'{{"ok":true,"op":"intake","listening":"{HOST}:{port}"}}\n'


def report_text(status, outcome, replied, committed, event=None, receipt=None, dead=None):
    ok = replied and status in SUCCESS
    s = (f'{{"ok":{b(ok)},"op":"intake","status":{status},"outcome":"{outcome}","replied":{b(replied)},'
         f'"committed":{b(committed)}')
    if event is not None:
        s += f',"event":"{event}","receipt":{receipt},"dead":{b(dead)}'
    return s + "}\n"


def prebind_text(slug):
    return f'{{"ok":false,"op":"intake","error":"{slug}"}}\n'


def sink_frame(token, instance, source, event, cursor, payload):
    return (f"noko-delivery 1\ntoken {token}\ninstance {instance}\nsource {source}\nevent {event}\n"
            f"cursor {cursor}\nlength {len(payload)}\n").encode() + payload


def aligned_now():
    """Integer seconds sampled early in a wall-clock second, so a prompt send is in the same second."""
    f = time.time() % 1.0
    if f > 0.25:
        time.sleep(1.0 - f + 0.02)
    return int(time.time())


# ---------------------------------------------------------------- client sockets

def read_all(s, timeout):
    end = time.monotonic() + timeout
    buf = b""
    while time.monotonic() < end:
        try:
            d = s.recv(4096)
        except OSError:
            break
        if not d:
            break
        buf += d
    return buf


def open_client(port, timeout=12.0):
    s = track_socket(socket.socket(socket.AF_INET, socket.SOCK_STREAM))
    try:
        s.settimeout(timeout)
        s.connect((HOST, port))
        s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
    except BaseException:
        with retiring(retire_socket, s):
            raise
    return s


def exchange(port, data, *, chunk=0, delay=0.0, shutdown=False, timeout=12.0):
    """Connect, send, optionally half-close, read the reply until EOF. Always closes."""
    s = open_client(port, timeout)
    with retiring(retire_socket, s):
        try:
            if chunk:
                for i in range(0, len(data), chunk):
                    s.sendall(data[i:i + chunk])
                    time.sleep(delay)
            else:
                s.sendall(data)
            if shutdown:
                s.shutdown(socket.SHUT_WR)
        except OSError:
            pass
        return read_all(s, timeout)


# ---------------------------------------------------------------- process wrappers

def cli(binary, *args, stdin=b"", timeout=60):
    p = spawn([binary, *args], env=BASE_ENV, cwd=str(WORK), stdin=subprocess.PIPE, stdout=subprocess.PIPE,
              stderr=subprocess.PIPE)
    with retiring(retire_process, p):
        try:
            out, err = p.communicate(stdin, timeout=timeout)
        except subprocess.TimeoutExpired as error:
            raise Abort(f"process {args[:3]} did not exit within {timeout}s") from error
        return p.returncode, out, err


class Intake:
    """One `noko hook intake --once` process."""

    def __init__(self, fx, binary=None, **kw):
        self.fx = fx
        self.binary = binary or fx.binary
        o = dict(store=str(fx.root), port=0, body_limit=4096, skew=300, deadline_ms=8000, key_quota=1000,
                 outcome_quota=1000, env=None, reg=None)
        o.update(kw)
        self.o = o
        self.p = None
        self.port = None
        self.pending = b""
        self.reply = b""
        self.sent = b""
        self.out = b""
        self.err = b""
        self.code = None
        self.elapsed = 0.0
        self.t0 = 0.0

    def argv(self):
        o, fx = self.o, self.fx
        return [self.binary, "hook", "intake", "--once", "--store", o["store"], "--instance", fx.instance,
                "--source", fx.source, "--scope", fx.scope, "--address", HOST, "--port", str(o["port"]),
                "--body-limit", str(o["body_limit"]), "--skew", str(o["skew"]), "--deadline-ms",
                str(o["deadline_ms"]), "--key-quota", str(o["key_quota"]), "--outcome-quota",
                str(o["outcome_quota"])]

    def _close_stdin(self):
        self.p.stdin.close()
        self.p.stdin = None

    def _read_line(self, limit=20.0):
        end = time.monotonic() + limit
        fd = self.p.stdout.fileno()
        buf = b""
        while b"\n" not in buf:
            left = end - time.monotonic()
            if left <= 0:
                raise Abort("no first output line within the bound")
            ready, _, _ = select.select([fd], [], [], left)
            if not ready:
                continue
            d = os.read(fd, 4096)
            if not d:
                break
            buf += d
        return buf

    def start(self, *, listen=True, read=True, hold_stdin=False):
        env = dict(BASE_ENV)
        env.update(self.o["env"] or {})
        self.t0 = time.monotonic()
        self.p = spawn(self.argv(), env=env, cwd=str(self.fx.dir), stdin=subprocess.PIPE,
                       stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        try:
            reg = self.o["reg"] if self.o["reg"] is not None else self.fx.reg_bytes()
            try:
                self.p.stdin.write(reg)
                self.p.stdin.flush()
            except BrokenPipeError:
                if listen:
                    raise
            if not hold_stdin:
                self._close_stdin()
            if read:
                self.pending = self._read_line()
                m = re.match(rb'\{"ok":true,"op":"intake","listening":"127\.0\.0\.1:([0-9]+)"\}\n', self.pending)
                if listen:
                    if not m:
                        raise Abort(f"expected a listening line, got {self.pending!r}")
                    self.port = int(m.group(1))
                    if not 1 <= self.port <= 65535 or (self.o["port"] and self.port != self.o["port"]):
                        raise Abort(f"bad bound port {self.port}")
        except BaseException:
            with retiring(self.close):
                raise
        return self

    def signal(self, sig):
        self.p.send_signal(sig)

    def finish(self, timeout=20.0):
        if self.p is None:
            return self
        with retiring(self.close):
            if self.p.stdin is not None:
                self._close_stdin()
            try:
                out, err = self.p.communicate(timeout=timeout)
            except subprocess.TimeoutExpired as error:
                raise Abort("intake process did not exit within the bound") from error
            self.elapsed = time.monotonic() - self.t0
            self.out = self.pending + out
            self.err = err
            self.code = self.p.returncode
        return self

    def close(self):
        if self.p is not None:
            retire_process(self.p)
            self.p = None

    def report(self):
        lines = self.out.split(b"\n")
        if len(lines) < 2:
            return {}
        try:
            return json.loads(lines[1])
        except ValueError:
            return {}


class Spec:
    def __init__(self, body, ts, id):
        self.body, self.ts, self.id = body, ts, id


class Fixture:
    """One registered source over one private store."""

    def __init__(self, binary, name, profile, *, source="hooks", scope="repo", instance="local", kind="push",
                 key_len=32, share=None, key=None):
        self.binary = binary
        self.profile = profile
        self.source, self.scope, self.instance, self.kind = source, scope, instance, kind
        if share is not None:
            self.dir, self.root = share.dir, share.root
        else:
            self.dir = fresh(name)
            self.root = self.dir / "store"
        self.name = re.sub(r"[^a-z0-9]", "", name.lower())[:20] or "x"
        self.key = key if key is not None else derive_key(f"{name}/{source}/{scope}/{profile}", key_len)
        self.tags = []

    # --- store commands
    def events(self, leaf, *extra, env=None):
        e = dict(BASE_ENV)
        e.update(env or {})
        p = subprocess.run([self.binary, "events", leaf, "--store", str(self.root), "--instance", self.instance,
                            *extra], env=e, cwd=str(self.dir), stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                           stderr=subprocess.PIPE, timeout=120)
        return p.returncode, p.stdout.decode(), p.stderr.decode()

    def init(self):
        self.root.mkdir(mode=0o700, exist_ok=True)
        os.chmod(self.root, 0o700)
        c, out, err = self.events("init")
        if c != 0:
            raise Abort(f"store init failed: {out!r} {err!r}")
        return self

    def sibling(self, source, scope, key=None, profile=None, kind=None):
        return Fixture(self.binary, f"{self.name}-{source}", profile or self.profile, source=source, scope=scope,
                       instance=self.instance, kind=kind or self.kind, share=self, key=key)

    def replay(self, eid, source=None):
        c, out, err = self.events("replay", "--source", source or self.source, "--event", eid)
        try:
            j = json.loads(out)
        except ValueError:
            j = {}
        return c, j, err

    def deliver(self, eid, cursor, token):
        c, out, err = self.events("deliver", "--source", self.source, "--event", eid, "--cursor", str(cursor),
                                  "--token", token)
        return c, (json.loads(out) if out.startswith("{") else {}), err

    def ack(self, eid, cursor, token):
        c, out, err = self.events("ack", "--source", self.source, "--event", eid, "--cursor", str(cursor),
                                  "--token", token)
        return c, (json.loads(out) if out.startswith("{") else {}), err

    def r5_receive(self, source, eid, pos, payload):
        n = f"r5-{eid}.env"
        body = payload.encode()
        data = (f"noko-event 1\ninstance {self.instance}\nsource {source}\nevent {eid}\ncursor {pos}\n"
                f"length {len(body)}\n").encode() + body
        path = self.root / "inbox" / n
        path.write_bytes(data)
        os.chmod(path, 0o600)
        return self.events("receive", "--source", source, "--event", eid, "--cursor", str(pos), "--file", n)

    def snapshot(self):
        if not self.root.exists():
            return None
        out = {}
        for p in sorted(self.root.rglob("*")):
            st = p.lstat()
            rel = str(p.relative_to(self.root))
            if p.is_file():
                out[rel] = (st.st_size, st.st_mtime_ns, hashlib.sha256(p.read_bytes()).hexdigest())
            else:
                out[rel] = ("dir", st.st_mtime_ns)
        return out

    def db_bytes(self):
        out = b""
        for n in ("events.db", "events.db-journal"):
            p = self.root / n
            if p.exists():
                out += p.read_bytes()
        return out

    def rows(self, sql, args=()):
        uri = "file:" + urllib.parse.quote(str(self.root / "events.db")) + "?mode=ro&immutable=1"
        con = sqlite3.connect(uri, uri=True)
        try:
            return con.execute(sql, args).fetchall()
        finally:
            con.close()

    # --- registration and requests
    def reg_dict(self):
        return {"instance": self.instance, "source": self.source, "scope": self.scope, "kind": self.kind,
                "profile": self.profile, "key": b64(self.key)}

    def reg_bytes(self):
        return json.dumps(self.reg_dict()).encode()

    def secrets(self, sent=b""):
        out = [self.key, b64(self.key).encode(), self.key.hex().encode(), MARK.encode()]
        for t in self.tags:
            out += [t, b64(t).encode(), t.hex().encode()]
        for m in re.finditer(rb"[A-Za-z0-9+/]{40,}={0,2}", sent):
            out.append(m.group(0))
        return out

    def new_id(self):
        id_counter[0] += 1
        return f"msg_{self.name}_{id_counter[0]}"

    def spec(self, body, ts=None, id=None):
        ts = str(int(time.time())) if ts is None else str(ts)
        if id is None and self.profile == SVIX:
            id = self.new_id()
        return Spec(body, ts, id)

    def tag(self, ts, body, id, profile=None):
        profile = profile or self.profile
        if profile == SVIX:
            msg = (id or "").encode() + b"." + ts.encode() + b"." + body
        else:
            msg = ts.encode() + b"." + body
        t = hmac.new(self.key, msg, hashlib.sha256).digest()
        self.tags.append(t)
        return t

    def sig_header(self, sp):
        return "v1," + b64(self.tag(sp.ts, sp.body, sp.id))

    def envelope(self, t, payload, *, kind=None, fetched=False, instance=None, source=None, scope=None, order=None,
                 ws="", drop=(), extra=(), t_text=None):
        pay = payload if isinstance(payload, bytes) else payload.encode("utf-8")
        w = ws.encode()
        m = {
            "instance": json.dumps(self.instance if instance is None else instance).encode(),
            "source": json.dumps(self.source if source is None else source).encode(),
            "scope": json.dumps(self.scope if scope is None else scope).encode(),
            "kind": json.dumps(self.kind if kind is None else kind).encode(),
            "t": (t_text if t_text is not None else str(t)).encode(),
            "fetched": fetched if isinstance(fetched, bytes) else (b"true" if fetched else b"false"),
            "payload": pay,
        }
        parts = [b'"' + k.encode() + b'"' + w + b":" + w + m[k] for k in (order or list(m)) if k not in drop]
        parts += [e if isinstance(e, bytes) else e.encode() for e in extra]
        return b"{" + w + (w + b"," + w).join(parts) + w + b"}"

    def default_body(self, t=1700000000, payload=None, **kw):
        return self.envelope(t, payload or f'{{"m":"{MARK}-1"}}', **kw)

    def sized_body(self, size, t=1700000000):
        base = self.envelope(t, '{"p":""}', fetched=True)
        pad = size - len(base)
        if pad < 0:
            raise Abort("size too small")
        body = self.envelope(t, '{"p":"' + "a" * pad + '"}', fetched=True)
        if len(body) != size:
            raise Abort("sized body wrong")
        return body

    def request(self, port, sp, *, line=ROUTE, host=None, ctype="application/json", clen=None, ts_text=None,
                id_text=None, sig=None, extra=(), drop=(), body=None, send_body=True, lower=False):
        sent_body = sp.body if body is None else body
        hdr = [("Host", host if host is not None else f"{HOST}:{port}"), ("Content-Type", ctype),
               ("Content-Length", clen if clen is not None else str(len(sent_body))),
               ("Hook-Timestamp", ts_text if ts_text is not None else sp.ts)]
        idv = id_text if id_text is not None else sp.id
        if idv is not None:
            hdr.append(("Hook-Id", idv))
        hdr.append(("Hook-Signature", sig if sig is not None else self.sig_header(sp)))
        dropl = {d.lower() for d in drop}
        lines = [f"{k.lower() if lower else k}: {v}" for k, v in hdr if k.lower() not in dropl]
        lines += list(extra)
        head = (line + "\r\n" + "".join(x + "\r\n" for x in lines) + "\r\n").encode("latin-1")
        return head + (sent_body if send_body else b"")

    def run(self, sp=None, *, raw=None, build_kw=None, intake_kw=None, client_kw=None, custom=None, binary=None):
        """One whole exchange with a fresh one-shot owner. Returns the finished Intake."""
        it = Intake(self, binary, **(intake_kw or {}))
        with retiring(it.close):
            it.start()
            if custom is not None:
                custom(it)
            else:
                data = raw(it.port) if raw is not None else self.request(it.port, sp, **(build_kw or {}))
                it.sent = data
                it.reply = exchange(it.port, data, **(client_kw or {}))
            return it.finish()


# ---------------------------------------------------------------- assertions

def expect(res, what, status, outcome, *, committed=False, event=None, receipt=None, dead=None, replied=None,
           strict_reply=True, fx=None):
    """Exact stdout, stderr, exit code, reply bytes and no leaked secret for one exchange."""
    if replied is None:
        replied = status != 0
    cands = outcome if isinstance(outcome, tuple) else (outcome,)
    ok = replied and status in SUCCESS
    matched = cands[0]
    good = False
    for o in cands:
        want = announce_text(res.port) + report_text(status, o, replied, committed, event, receipt, dead)
        if res.out == want.encode():
            matched, good = o, True
            break
    shown = announce_text(res.port) + report_text(status, cands[0], replied, committed, event, receipt, dead)
    check(good, f"{what}: stdout {res.out!r}, want {shown!r}")
    check(res.err == (b"" if ok else f"noko: error: {matched}\n".encode()), f"{what}: stderr {res.err!r}")
    check(res.code == (0 if ok else 1), f"{what}: exit {res.code}")
    want_reply = reply_bytes(status) if replied else b""
    if strict_reply:
        check(res.reply == want_reply, f"{what}: reply {res.reply!r}, want {want_reply!r}")
    else:
        check(res.reply in (want_reply, b""), f"{what}: reply {res.reply!r}")
    f = fx or res.fx
    leaked = [s for s in f.secrets(res.sent) if s in res.out + res.err]
    check(not leaked, f"{what}: output leaks a secret or marker")
    return res


def expect_prebind(res, what, slug):
    check(res.out == prebind_text(slug).encode(), f"{what}: stdout {res.out!r}, want {slug}")
    check(res.err == f"noko: error: {slug}\n".encode(), f"{what}: stderr {res.err!r}")
    check(res.code == 1, f"{what}: exit {res.code}")
    leaked = [s for s in res.fx.secrets() if s in res.out + res.err]
    check(not leaked, f"{what}: output leaks a secret")


def replay_ok(fx, what, eid, payload, phase, cursor, committed, source=None):
    c, j, err = fx.replay(eid, source)
    check(c == 0 and j.get("ok") is True, f"{what}: replay exit {c} {j} {err!r}")
    check(j.get("phase") == phase, f"{what}: phase {j.get('phase')}")
    check(j.get("event") == eid and j.get("cursor") == cursor and j.get("committed") == committed,
          f"{what}: identity {j}")
    check(j.get("source") == (source or fx.source) and j.get("instance") == fx.instance, f"{what}: provenance {j}")
    check(j.get("payload_hex") == payload.hex(), f"{what}: payload bytes differ")
    return j


def replay_unknown(fx, what, eid):
    c, j, err = fx.replay(eid)
    check(c == 1 and j.get("error") == "unknown_event", f"{what}: replay of unknown id {c} {j}")


# ---------------------------------------------------------------- case registry

CASES = []


def case(name, kind="bin"):
    def deco(fn):
        CASES.append((name, kind, fn))
        return fn
    return deco


# ---------------------------------------------------------------- usage, help and registrations

def valid_args(store="/nonexistent-noko-hook-test/store"):
    return ["hook", "intake", "--once", "--store", store, "--instance", "local", "--source", "hooks", "--scope",
            "repo", "--address", HOST, "--port", "0", "--body-limit", "4096", "--skew", "300", "--deadline-ms",
            "5000", "--key-quota", "10", "--outcome-quota", "10"]


def swap(args, flag, value):
    a = list(args)
    a[a.index(flag) + 1] = value
    return a


@case("usage-and-help")
def usage_and_help(binary, label):
    store = "/nonexistent-noko-hook-test/store"
    v = valid_args(store)
    bad = [
        ["hook", "intake"], ["hook", "intake", "--once"],
        [x for x in v if x != "--once"],
        v + ["--once"],
        v + ["--extra", "1"],
        v + ["--port", "1"],
        swap(v, "--address", "localhost"), swap(v, "--address", "0.0.0.0"), swap(v, "--address", "::1"),
        swap(v, "--address", "127.0.0.2"), swap(v, "--store", "relative/store"), swap(v, "--store", "/"),
        swap(v, "--instance", "bad id"), swap(v, "--source", "-x"), swap(v, "--scope", "x" * 65),
        swap(v, "--port", "65536"), swap(v, "--port", "01"), swap(v, "--port", "-1"), swap(v, "--port", "1e3"),
        swap(v, "--body-limit", "0"), swap(v, "--body-limit", "32769"), swap(v, "--skew", "301"),
        swap(v, "--skew", "-1"), swap(v, "--deadline-ms", "0"), swap(v, "--deadline-ms", "10001"),
        swap(v, "--key-quota", "0"), swap(v, "--key-quota", "1048577"), swap(v, "--outcome-quota", "0"),
        swap(v, "--outcome-quota", "1048577"), swap(v, "--store", "--instance"),
        v[:-1],
    ]
    for args in bad:
        c, out, err = cli(binary, *args, stdin=b"")
        check(c == 2 and out == b"" and err.startswith(b"noko: error: usage\n"),
              f"usage {args[:6]}...: exit {c} out {out!r} err {err!r}")
    # Bare and unknown vendor forms belong to the agent hook receipts.
    for args, want in ((["hook"], b"hook error: expected hook vendor claude, codex, cursor or gemini\n"),
                       (["hook", "bogus"], b"hook error: unknown hook vendor\n")):
        c, out, err = cli(binary, *args, stdin=b"")
        check(c == 2 and out == b"" and err == want, f"receipt usage {args}: exit {c} out {out!r} err {err!r}")
    check(not Path("/nonexistent-noko-hook-test").exists(), "usage cases create nothing")
    # Range ends are accepted by the parser (they stop later, at the registration).
    for flag, value in (("--port", "65535"), ("--body-limit", "32768"), ("--skew", "0"), ("--deadline-ms", "10000"),
                        ("--key-quota", "1048576"), ("--outcome-quota", "1")):
        c, out, err = cli(binary, *swap(v, flag, value), stdin=b"")
        check(c == 1 and out == prebind_text("bad_registration").encode(),
              f"parse accepts {flag} {value}: exit {c} out {out!r}")
    for args in (["hook", "--help"], ["hook", "-h"], ["hook", "intake", "--help"], ["hook", "intake", "-h"]):
        c, out, err = cli(binary, *args, stdin=b"")
        check(c == 0 and err == b"" and b"intake" in out, f"help {args}: exit {c} err {err!r}")
    c, out, err = cli(binary, "hook", "--help", stdin=b"")
    check(out.startswith(b"Usage: noko hook intake --once [options]\n"), f"hook help first line {out[:60]!r}")


@case("registrations-offline")
def registrations_offline(binary, label):
    fx = Fixture(binary, f"reg-{label}", SVIX).init()
    base = fx.reg_dict()
    before = fx.snapshot()

    def mod(**kw):
        d = dict(base)
        d.update(kw)
        return json.dumps(d).encode()

    def drop(k):
        d = dict(base)
        del d[k]
        return json.dumps(d).encode()

    text = fx.reg_bytes().decode()
    bad_cases = [
        ("empty", b""), ("not json", b"nope"), ("empty object", b"{}"), ("array", b"[]"),
        ("profile v2", mod(profile="svix-v2")), ("profile case", mod(profile="SVIX-V1")),
        ("key 15 bytes", mod(key=b64(derive_key("short", 15)))), ("key 65 bytes", mod(key=b64(derive_key("long", 65)))),
        ("key bad chars", mod(key="!!!!" * 8)), ("key unpadded", mod(key=b64(derive_key("pad", 17)).rstrip("="))),
        ("key urlsafe", mod(key=b64(derive_key("url", 32)).replace("+", "-").replace("/", "_") + "-")),
        ("key empty", mod(key="")),
        ("kind invalid", mod(kind="bad kind")), ("number member", text.replace('"push"', "5").encode()),
        ("unknown member", mod(extra="x")), ("duplicate member", text.replace('"kind"', '"scope": "repo", "kind"').encode()),
        ("trailing byte", fx.reg_bytes() + b"x"), ("oversized", b" " * 4097 + fx.reg_bytes()),
        ("not utf8", fx.reg_bytes().replace(b"push", b"pu\xff")),
    ] + [(f"missing {k}", drop(k)) for k in base]
    for what, reg in bad_cases:
        it = Intake(fx, binary, reg=reg)
        with retiring(it.close):
            it.start(listen=False)
            it.finish()
        expect_prebind(it, f"registration {what}", "bad_registration")
    for key, value in (("instance", "other"), ("source", "other"), ("scope", "other")):
        it = Intake(fx, binary, reg=mod(**{key: value}))
        with retiring(it.close):
            it.start(listen=False)
            it.finish()
        expect_prebind(it, f"registration {key} mismatch", "registration_mismatch")
    check(fx.snapshot() == before, "registration failures never touch the store")
    # Key length ends are valid registrations.
    for n in (16, 64):
        k = Fixture(binary, f"reg-key{n}-{label}", TSBODY, key_len=n).init()
        expect(k.run(k.spec(k.default_body(fetched=True))), f"key of {n} bytes", 204, "dropped")


@case("registration-stall-cancel")
def registration_stall_cancel(binary, label):
    fx = Fixture(binary, f"regstall-{label}", SVIX).init()
    before = fx.snapshot()
    it = Intake(fx, binary, reg=fx.reg_bytes()[:20])
    with retiring(it.close):
        it.start(listen=False, read=False, hold_stdin=True)
        time.sleep(0.4)
        check(it.p.poll() is None, "a stalled registration keeps the process waiting")
        it.signal(signal.SIGTERM)
        it.finish(timeout=10)
    expect_prebind(it, "stalled registration then SIGTERM", "cancelled")
    check(it.elapsed < 8, f"cancelled registration read stops promptly ({it.elapsed:.1f}s)")
    check(fx.snapshot() == before, "stalled registration never touches the store")


@case("bind-and-announce")
def bind_and_announce(binary, label):
    fx = Fixture(binary, f"bind-{label}", SVIX).init()
    occupant = track_socket(socket.socket(socket.AF_INET, socket.SOCK_STREAM))
    with retiring(retire_socket, occupant):
        occupant.bind((HOST, 0))
        occupant.listen(1)
        port = occupant.getsockname()[1]
        it = Intake(fx, binary, port=port)
        with retiring(it.close):
            it.start(listen=False)
            it.finish()
    expect_prebind(it, "occupied port", "bind")
    probe = track_socket(socket.socket(socket.AF_INET, socket.SOCK_STREAM))
    with retiring(retire_socket, probe):
        probe.bind((HOST, 0))
        free = probe.getsockname()[1]
    it = Intake(fx, binary, port=free)
    with retiring(it.close):
        it.start()
        check(it.port == free, f"requested port is bound ({it.port})")
        it.signal(signal.SIGTERM)
        it.finish(timeout=10)
    expect(it, "bound requested port then SIGTERM", 0, "cancelled")


# ---------------------------------------------------------------- lifecycle across processes

def equivalent_payloads():
    pa = '{"b":{"y":1,"x":[1,2]},"a":"\\u0078","n":123456789012345678901234567890}'
    pb = '{ "a" : "x" , "n" : 123456789012345678901234567890 , "b" : { "x" : [1,2] , "y" : 1 } }'
    return pa, pb


def table_checks():
    """Self-check of the independent canonicalizer against the design's own examples."""
    pa, pb = equivalent_payloads()
    t = 1700000000
    if event_id(t, pa) != event_id(t, pb):
        raise Abort("harness canonicalizer disagrees on equivalent encodings")
    if event_id(t, "[1,2]") == event_id(t, "[2,1]") or event_id(t, '{"a":1}') == event_id(t + 1, '{"a":1}'):
        raise Abort("harness canonicalizer lost array order or time")
    if canonical_payload(pa) != b'{"a":"x","b":{"x":[1,2],"y":1},"n":123456789012345678901234567890}':
        raise Abort("harness canonical form changed")


@case("lifecycle")
def lifecycle(binary, label):
    for profile in PROFILES:
        life(binary, f"{label}-{profile}", profile)


def life(binary, name, profile):
    fx = Fixture(binary, f"life-{name}", profile).init()
    t = 1700000000
    pa, pb = equivalent_payloads()
    eid = event_id(t, pa)
    body_a = fx.envelope(t, pa)
    sp_a = fx.spec(body_a)
    expect(fx.run(sp_a), f"{profile} accept", 202, "accepted", committed=True, event=eid, receipt=1, dead=False)
    j = replay_ok(fx, f"{profile} first replay", eid, pa.encode(), "pending", 1, 0)
    token = j.get("token", "")
    check(re.fullmatch(r"[0-9a-f]{32}", token) is not None and j.get("published") is False and j.get("receipt") is None,
          f"{profile}: pending row has a token, nothing published, no receipt")
    check(not (fx.root / "sink").exists() or os.listdir(fx.root / "sink") == [], f"{profile}: intake publishes nothing")
    # Exact retries in fresh processes resolve to the same receipt.
    expect(fx.run(sp_a), f"{profile} exact retry", 200, "duplicate", event=eid, receipt=1, dead=False)
    # Equivalent content with a new delivery identity is an alias of the same outcome.
    body_b = fx.envelope(t, pb, order=["payload", "fetched", "t", "kind", "scope", "source", "instance"], ws=" ")
    sp_b = fx.spec(body_b)
    expect(fx.run(sp_b), f"{profile} alias", 200, "alias", committed=True, event=eid, receipt=1, dead=False)
    expect(fx.run(sp_b), f"{profile} alias retry", 200, "duplicate", event=eid, receipt=1, dead=False)
    replay_ok(fx, f"{profile} first raw slice kept", eid, pa.encode(), "pending", 1, 0)
    if profile == SVIX:
        # A reused delivery ID with changed content conflicts, including a changed time.
        other = fx.spec(fx.envelope(t, '{"a":"other"}'), ts=sp_a.ts, id=sp_a.id)
        expect(fx.run(other), "svix changed payload under a used ID", 409, "conflict")
        other = fx.spec(fx.envelope(t + 1, pa), ts=sp_a.ts, id=sp_a.id)
        expect(fx.run(other), "svix changed time under a used ID", 409, "conflict")
        # Same ID with a fresh timestamp and signature is the same delivery.
        again = fx.spec(body_a, ts=str(int(sp_a.ts) + 1), id=sp_a.id)
        expect(fx.run(again), "svix same ID new signature", 200, "duplicate", event=eid, receipt=1, dead=False)
    # One unsettled row blocks a new event for the source.
    pc = f'{{"c":"{MARK}-3"}}'
    eid_c = event_id(t + 2, pc)
    sp_c = fx.spec(fx.envelope(t + 2, pc))
    db_before = fx.db_bytes()
    expect(fx.run(sp_c), f"{profile} second event blocked", 429, "pressure")
    check(fx.db_bytes() == db_before, f"{profile}: pressure writes nothing")
    replay_unknown(fx, f"{profile} refused event", eid_c)
    # Terminal dead letter for an unsupported kind, no body kept, same outcome on retry and alias.
    pd = f'{{"marker":"{MARK}-dead"}}'
    eid_d = event_id(t + 5, pd)
    sp_d = fx.spec(fx.envelope(t + 5, pd, kind="pull"))
    expect(fx.run(sp_d), f"{profile} dead letter", 422, "dead_letter", committed=True, event=eid_d, receipt=2, dead=True)
    check(f"{MARK}-dead".encode() not in fx.db_bytes(), f"{profile}: dead letter retains no body")
    replay_unknown(fx, f"{profile} dead letter", eid_d)
    expect(fx.run(sp_d), f"{profile} dead retry", 422, "duplicate_dead", event=eid_d, receipt=2, dead=True)
    sp_d2 = fx.spec(fx.envelope(t + 5, '{ "marker" : "' + MARK + '-dead" }', kind="pull", ws="  "))
    expect(fx.run(sp_d2), f"{profile} dead alias", 422, "alias_dead", committed=True, event=eid_d, receipt=2, dead=True)
    # A fetched record is dropped without any write.
    db_before, snap_before = fx.db_bytes(), fx.snapshot()
    expect(fx.run(fx.spec(fx.envelope(t + 9, '{"d":1}', fetched=True))), f"{profile} fetched drop", 204, "dropped")
    check(fx.snapshot() == snap_before and fx.db_bytes() == db_before, f"{profile}: drop leaves the store untouched")
    # Deliver and ack in separate processes, one sink frame, retries before and after.
    c, dj, err = fx.deliver(eid, 1, token)
    check(c == 0 and dj.get("phase") == "issued" and dj.get("published") is True, f"{profile}: deliver {dj} {err!r}")
    check(os.listdir(fx.root / "sink") == [token], f"{profile}: exactly one sink leaf")
    check((fx.root / "sink" / token).read_bytes() == sink_frame(token, "local", "hooks", eid, 1, pa.encode()),
          f"{profile}: sink frame bytes")
    expect(fx.run(sp_a), f"{profile} retry after deliver", 200, "duplicate", event=eid, receipt=1, dead=False)
    c, aj, err = fx.ack(eid, 1, token)
    check(c == 0 and aj.get("phase") == "confirmed" and aj.get("committed") == 1 and isinstance(aj.get("receipt"), int),
          f"{profile}: ack {aj} {err!r}")
    expect(fx.run(sp_a), f"{profile} retry after ack", 200, "duplicate", event=eid, receipt=1, dead=False)
    expect(fx.run(sp_b), f"{profile} alias retry after ack", 200, "duplicate", event=eid, receipt=1, dead=False)
    check(os.listdir(fx.root / "sink") == [token], f"{profile}: intake after ack publishes nothing")
    # The unsettled row is released, so the blocked event is now accepted and gets the next position.
    expect(fx.run(sp_c), f"{profile} released event", 202, "accepted", committed=True, event=eid_c, receipt=3, dead=False)
    replay_ok(fx, f"{profile} second position", eid_c, pc.encode(), "pending", 2, 1)
    # An independent source, scope and key has its own cursor and shares the intake sequence.
    fx2 = fx.sibling("hooks2", "repo2")
    p2 = '{"s":2}'
    eid_2 = event_id(t + 7, p2)
    expect(fx2.run(fx2.spec(fx2.envelope(t + 7, p2))), f"{profile} independent source", 202, "accepted", committed=True,
           event=eid_2, receipt=4, dead=False)
    replay_ok(fx2, f"{profile} independent cursor", eid_2, p2.encode(), "pending", 1, 0, source="hooks2")
    # Binding collisions and rebinding are refused.
    reuse = fx.sibling("hooks3", "repo3", key=fx.key)
    expect(reuse.run(reuse.spec(reuse.envelope(t, '{"r":1}'))), f"{profile} key reuse", 409, "conflict")
    twin = fx.sibling("hooks4", "repo")
    expect(twin.run(twin.spec(twin.envelope(t, '{"r":1}'))), f"{profile} scope and profile collision", 409, "conflict")
    rebound = Fixture(binary, f"rebound-{name}", profile, share=fx, key=derive_key(f"rebound-{name}", 32))
    expect(rebound.run(rebound.spec(rebound.envelope(t, '{"r":1}'))), f"{profile} rebinding the source", 409, "conflict")
    # Independent row inspection.
    rows = fx.rows("SELECT seq, source, kind, outcome, digest, recorded, relay_id FROM hook_intake ORDER BY seq")
    want = [(1, "hooks", "push", 0, digest_of(t, pa), t, eid), (2, "hooks", "pull", 1, digest_of(t + 5, pd), t + 5, eid_d),
            (3, "hooks", "push", 0, digest_of(t + 2, pc), t + 2, eid_c),
            (4, "hooks2", "push", 0, digest_of(t + 7, p2), t + 7, eid_2)]
    check([tuple(r) for r in rows] == want, f"{profile}: intake rows {rows}")
    if profile == SVIX:
        keys = {(r[0], r[1]) for r in fx.rows("SELECT source, replay_key FROM hook_keys")}
        check(("hooks", sp_a.id) in keys and ("hooks", sp_b.id) in keys and ("hooks", sp_d.id) in keys, f"{profile}: keys {keys}")
    else:
        keys = {(r[0], r[1]) for r in fx.rows("SELECT source, replay_key FROM hook_keys")}
        want_key = hashlib.sha256(sp_a.ts.encode() + b"." + body_a).hexdigest()
        check(("hooks", want_key) in keys, f"{profile}: replay key is the signed-encoding digest")
    check([tuple(r) for r in fx.rows("SELECT seq, reason, relay_id FROM hook_dead")] == [(2, "unsupported_kind", eid_d)],
          f"{profile}: dead rows")
    srcs = {r[0]: (r[1], r[2], r[3]) for r in fx.rows("SELECT source, scope, profile, fingerprint FROM hook_sources")}
    fp = hashlib.sha256(b"noko-hook-key-v1\x00" + fx.key).digest()
    check(srcs.get("hooks") == ("repo", 0 if profile == SVIX else 1, fp), f"{profile}: source binding {srcs.get('hooks')}")
    db = fx.db_bytes()
    check(fx.key not in db and b64(fx.key).encode() not in db and all(tg not in db and b64(tg).encode() not in db for tg in fx.tags),
          f"{profile}: store holds no key or tag")
    check(MARK.encode() in db, f"{profile}: accepted payload is stored")


@case("r5-source-collision")
def r5_collision(binary, label):
    fx = Fixture(binary, f"r5col-{label}", SVIX).init()
    c, out, err = fx.r5_receive("hooks", "e1", 1, "hello")
    check(c == 0, f"R5 receive: {out!r} {err!r}")
    expect(fx.run(fx.spec(fx.default_body())), "hook source colliding with an R5 source", 409, "conflict")
    c, j, err = fx.replay("e1")
    check(c == 0 and j.get("payload_hex") == b"hello".hex() and j.get("phase") == "pending", "R5 row untouched")
    check(fx.rows("SELECT name FROM sqlite_master WHERE name GLOB 'hook_*'") == [], "no hook table was made")


@case("quotas")
def quotas(binary, label):
    fx = Fixture(binary, f"quota-{label}", SVIX).init()
    t = 1700000000
    pa, pb = equivalent_payloads()
    eid = event_id(t, pa)
    sp_a = fx.spec(fx.envelope(t, pa))
    kw = dict(key_quota=2, outcome_quota=10)
    expect(fx.run(sp_a, intake_kw=kw), "first key", 202, "accepted", committed=True, event=eid, receipt=1, dead=False)
    alias1 = fx.spec(fx.envelope(t, pb, ws=" "))
    expect(fx.run(alias1, intake_kw=kw), "second key", 200, "alias", committed=True, event=eid, receipt=1, dead=False)
    alias2 = fx.spec(fx.envelope(t, pb, ws="  "))
    db = fx.db_bytes()
    expect(fx.run(alias2, intake_kw=kw), "key quota full", 429, "pressure")
    check(fx.db_bytes() == db, "quota refusal writes nothing")
    expect(fx.run(sp_a, intake_kw=kw), "exact retry at full quota", 200, "duplicate", event=eid, receipt=1, dead=False)
    expect(fx.run(alias1, intake_kw=kw), "alias retry at full quota", 200, "duplicate", event=eid, receipt=1, dead=False)
    expect(fx.run(alias2, intake_kw=dict(key_quota=5, outcome_quota=10)), "raised quota allows the alias", 200, "alias",
           committed=True, event=eid, receipt=1, dead=False)
    alias3 = fx.spec(fx.envelope(t, pb, ws="   "))
    expect(fx.run(alias3, intake_kw=dict(key_quota=1, outcome_quota=1)), "a smaller request never lowers the quota", 200,
           "alias", committed=True, event=eid, receipt=1, dead=False)
    check(fx.rows("SELECT key_quota, outcome_quota FROM hook_state")[0] == (5, 10), "stored quotas only grew")
    # Outcome quota, then release after ack and a raised quota.
    ox = Fixture(binary, f"quota-out-{label}", SVIX).init()
    p1, p2 = '{"o":1}', '{"o":2}'
    e1, e2 = event_id(t, p1), event_id(t + 1, p2)
    okw = dict(key_quota=100, outcome_quota=1)
    s1 = ox.spec(ox.envelope(t, p1))
    expect(ox.run(s1, intake_kw=okw), "outcome 1", 202, "accepted", committed=True, event=e1, receipt=1, dead=False)
    c, j, err = ox.replay(e1)
    token = j.get("token", "")
    check(ox.deliver(e1, 1, token)[0] == 0 and ox.ack(e1, 1, token)[0] == 0, "deliver and ack outcome 1")
    s2 = ox.spec(ox.envelope(t + 1, p2))
    expect(ox.run(s2, intake_kw=okw), "outcome quota full", 429, "pressure")
    sd = ox.spec(ox.envelope(t + 2, '{"o":3}', kind="pull"))
    expect(ox.run(sd, intake_kw=okw), "dead letter also needs an outcome slot", 429, "pressure")
    expect(ox.run(s2, intake_kw=dict(key_quota=100, outcome_quota=2)), "raised outcome quota", 202, "accepted",
           committed=True, event=e2, receipt=2, dead=False)
    replay_ok(ox, "released after ack", e2, p2.encode(), "pending", 2, 1)


# ---------------------------------------------------------------- canonical vectors

VECTORS = [
    ("reordered nested keys", '{"b":{"d":1,"c":2},"a":3}', ' { "a" : 3 , "b" : { "c" : 2 , "d" : 1 } } ', True),
    ("escaped x", '{"k":"\\u0078\\/"}', '{"k":"x/"}', True),
    ("surrogate pair", '{"k":"\\ud83d\\ude00"}', '{"k":"\U0001F600"}', True),
    ("control and delete", '{"k":"\\u0001\\u007f\\t"}', '{"k":"\\u0001\x7f\\t"}', True),
    ("adjacent big integers", '[123456789012345678901234567890,123456789012345678901234567891]',
     '[ 123456789012345678901234567890 , 123456789012345678901234567891 ]', True),
    ("exact number lexemes", '[1.50,-0,1E5,0.0e-0]', '[ 1.50 , -0 , 1E5 , 0.0e-0 ]', True),
    ("literals", '{"t":true,"f":false,"n":null}', '{"n":null,"f":false,"t":true}', True),
    ("array order matters", '[1,2,3]', '[3,2,1]', False),
    ("number lexeme matters", '[1.0]', '[1]', False),
    ("key sort by bytes", '{"\\u00e9":1,"z":2,"B":3}', '{"B":3,"z":2,"\u00e9":1}', True),
    ("empty containers", '{"a":{},"b":[]}', '{ "b" : [ ] , "a" : { } }', True),
]


@case("canonical-vectors")
def canonical_vectors(binary, label):
    t = 1700000000
    for profile in PROFILES:
        for name, first, second, same in VECTORS:
            fx = Fixture(binary, f"vec-{label}-{profile}", profile).init()
            eid = event_id(t, first)
            expect(fx.run(fx.spec(fx.envelope(t, first))), f"{profile} vector {name}", 202, "accepted", committed=True,
                   event=eid, receipt=1, dead=False)
            replay_ok(fx, f"{profile} vector {name}", eid, first.encode(), "pending", 1, 0)
            e2 = event_id(t, second)
            check((e2 == eid) == same, f"harness: vector {name} sameness")
            if same:
                expect(fx.run(fx.spec(fx.envelope(t, second, ws=" "))), f"{profile} vector {name} equivalent", 200, "alias",
                       committed=True, event=eid, receipt=1, dead=False)
            else:
                expect(fx.run(fx.spec(fx.envelope(t, second))), f"{profile} vector {name} distinct", 429, "pressure")
        # Integer extremes in t.
        for tv in (2 ** 63 - 1, -(2 ** 63), 0, -1):
            fx = Fixture(binary, f"ext-{label}-{profile}", profile).init()
            eid = event_id(tv, '{"x":1}')
            expect(fx.run(fx.spec(fx.envelope(tv, '{"x":1}'))), f"{profile} t={tv}", 202, "accepted", committed=True,
                   event=eid, receipt=1, dead=False)
            check(fx.rows("SELECT recorded FROM hook_intake")[0][0] == tv, f"{profile}: recorded time {tv}")
        # Nesting depth of the payload.
        fx = Fixture(binary, f"depth-{label}-{profile}", profile).init()
        deep_ok = "[" * 31 + "]" * 31
        expect(fx.run(fx.spec(fx.envelope(t, deep_ok))), f"{profile} depth 32", 202, "accepted", committed=True,
               event=event_id(t, deep_ok), receipt=1, dead=False)
        deep_bad = "[" * 32 + "]" * 32
        expect(fx.run(fx.spec(fx.envelope(t, deep_bad))), f"{profile} depth 33", 400, "bad_json")


# ---------------------------------------------------------------- rejected inputs

def reject_matrix(fx):
    """(name, status, outcome, builder(port)->bytes, extra) for requests that must never touch the store."""
    t = 1700000000
    body = fx.default_body(t)
    sp = fx.spec(body)
    n = len(body)
    R = lambda **kw: (lambda port: fx.request(port, sp, **kw))
    other_tag = lambda: b64(fx.tag(sp.ts, sp.body, sp.id or "msg_x", TSBODY if fx.profile == SVIX else SVIX))
    good = fx.sig_header(sp)
    good_b64 = good[3:]
    bad_b64 = b64(b"\x01" * 32)
    cases = [
        ("wrong route", 400, "bad_request", R(line="POST /hooks/v2 HTTP/1.1")),
        ("get", 400, "bad_request", R(line="GET /hooks/v1 HTTP/1.1")),
        ("query", 400, "bad_request", R(line="POST /hooks/v1?x=1 HTTP/1.1")),
        ("trailing slash", 400, "bad_request", R(line="POST /hooks/v1/ HTTP/1.1")),
        ("http 1.0", 400, "bad_request", R(line="POST /hooks/v1 HTTP/1.0")),
        ("absolute target", 400, "bad_request", lambda port: fx.request(port, sp, line=f"POST http://{HOST}:{port}/hooks/v1 HTTP/1.1")),
        ("authority port", 400, "bad_request", lambda port: fx.request(port, sp, host=f"{HOST}:{port + 1 if port < 65535 else 1}")),
        ("authority name", 400, "bad_request", lambda port: fx.request(port, sp, host=f"localhost:{port}")),
        ("authority no port", 400, "bad_request", R(host=HOST)),
        ("duplicate host", 400, "bad_request", lambda port: fx.request(port, sp, extra=[f"host: {HOST}:{port}"])),
        ("duplicate content-length", 400, "bad_request", R(extra=[f"content-length: {n}"])),
        ("content-length leading zero", 400, "bad_request", R(clen="0" + str(n))),
        ("content-length plus", 400, "bad_request", R(clen="+" + str(n))),
        ("content-length zero", 400, "bad_request", R(clen="0")),
        ("content-length hex", 400, "bad_request", R(clen="0x10")),
        ("content-length empty", 400, "bad_request", R(clen="")),
        ("content-length seven digits", 413, "too_large", R(clen="1234567", send_body=False)),
        ("content-length 2^64", 413, "too_large", R(clen="18446744073709551616", send_body=False)),
        ("content-length beyond limit", 413, "too_large", R(clen="4097", send_body=False)),
        ("transfer-encoding", 400, "bad_request", R(extra=["Transfer-Encoding: chunked"])),
        ("content-encoding", 400, "bad_request", R(extra=["content-encoding: gzip"])),
        ("expect", 400, "bad_request", R(extra=["Expect: 100-continue"])),
        ("upgrade", 400, "bad_request", R(extra=["Upgrade: websocket"])),
        ("content-type text", 400, "bad_request", R(ctype="text/plain")),
        ("content-type charset", 400, "bad_request", R(ctype="application/json; charset=utf-16")),
        ("duplicate content-type", 400, "bad_request", R(extra=["Content-Type: application/json"])),
        ("folded line", 400, "bad_request", R(extra=[" continued"])),
        ("bare LF", 400, "bad_request", lambda port: fx.request(port, sp).replace(b"\r\nHost", b"\nHost", 1)),
        ("NUL in header", 400, "bad_request", R(extra=["X-A: a\x00b"])),
        ("non-ASCII header", 400, "bad_request", R(extra=["X-A: caf\xe9"])),
        ("space in name", 400, "bad_request", R(extra=["Bad Name: x"])),
        ("missing host", 400, "bad_request", R(drop=["Host"])),
        ("missing content-type", 400, "bad_request", R(drop=["Content-Type"])),
        ("missing content-length", 400, "bad_request", R(drop=["Content-Length"])),
        ("missing timestamp", 400, "bad_timestamp", R(drop=["Hook-Timestamp"])),
        ("duplicate timestamp", 400, "bad_timestamp", R(extra=[f"hook-timestamp: {sp.ts}"])),
        ("empty timestamp", 400, "bad_timestamp", R(ts_text="")),
        ("leading zero timestamp", 400, "bad_timestamp", R(ts_text="0" + sp.ts)),
        ("plus timestamp", 400, "bad_timestamp", R(ts_text="+" + sp.ts)),
        ("negative timestamp", 400, "bad_timestamp", R(ts_text="-1")),
        ("fractional timestamp", 400, "bad_timestamp", R(ts_text=sp.ts + ".5")),
        ("overflow timestamp", 400, "bad_timestamp", R(ts_text="9223372036854775808")),
        ("long timestamp", 400, "bad_timestamp", R(ts_text="1" * 20)),
        ("missing signature", 400, "bad_signature_header", R(drop=["Hook-Signature"])),
        ("duplicate signature", 400, "bad_signature_header", R(extra=[f"hook-signature: {good}"])),
        ("empty signature", 400, "bad_signature_header", R(sig="")),
        ("signature without comma", 400, "bad_signature_header", R(sig="v1")),
        ("signature uppercase version", 400, "bad_signature_header", R(sig="V1," + good_b64)),
        ("signature bad base64", 400, "bad_signature_header", R(sig="v1," + "!" * 44)),
        ("signature unpadded", 400, "bad_signature_header", R(sig="v1," + good_b64.rstrip("="))),
        ("signature 31 byte tag", 400, "bad_signature_header", R(sig="v1," + b64(b"\x02" * 31))),
        ("signature 33 byte tag", 400, "bad_signature_header", R(sig="v1," + b64(b"\x02" * 33))),
        ("signature double space", 400, "bad_signature_header", R(sig=f"v1,{bad_b64}  v1,{good_b64}")),
        ("signature nine pairs", 400, "bad_signature_header", R(sig=" ".join(["v1," + bad_b64] * 8 + ["v1," + good_b64]))),
        ("signature long base64", 400, "bad_signature_header", R(sig="v1," + "A" * 92)),
        ("signature long version", 400, "bad_signature_header", R(sig="abcdefghi," + good_b64)),
        ("signature other version only", 401, "unauthorized", R(sig="v2," + good_b64)),
        ("signature wrong tag", 401, "unauthorized", R(sig="v1," + bad_b64)),
        ("signature other profile", 401, "unauthorized", lambda port: fx.request(port, sp, sig="v1," + other_tag())),
        ("signature other key", 401, "unauthorized", lambda port: fx.request(port, sp, sig="v1," + b64(hmac.new(derive_key("other", 32), (((sp.id or "") + ".") if fx.profile == SVIX else "").encode() + sp.ts.encode() + b"." + sp.body, hashlib.sha256).digest()))),
        ("altered whitespace with old tag", 401, "unauthorized", lambda port: fx.request(port, sp, body=body.replace(b",", b", ", 1))),
        ("appended byte with old tag", 401, "unauthorized", lambda port: fx.request(port, sp, body=body + b" ")),
        ("altered timestamp", 401, "unauthorized", R(ts_text=str(int(sp.ts) + 1))),
        ("stale old signed timestamp", 401, "stale", lambda port: fx.request(port, fx.spec(body, ts=int(time.time()) - 1000, id=sp.id))),
        ("stale timestamp zero", 401, "stale", lambda port: fx.request(port, fx.spec(body, ts=0, id=sp.id))),
        ("stale timestamp max", 401, "stale", lambda port: fx.request(port, fx.spec(body, ts=2 ** 63 - 1, id=sp.id))),
    ]
    if fx.profile == SVIX:
        cases += [
            ("missing id", 400, "missing_id", R(drop=["Hook-Id"])),
            ("id with space", 400, "bad_id", lambda port: fx.request(port, fx.spec(body, id="bad id"))),
            ("id with dot", 400, "bad_id", lambda port: fx.request(port, fx.spec(body, id="a.b"))),
            ("id too long", 400, "bad_id", lambda port: fx.request(port, fx.spec(body, id="a" * 65))),
            ("id empty", 400, "bad_id", R(id_text="")),
            ("duplicate id", 400, "bad_id", R(extra=["hook-id: other"])),
            ("altered id", 401, "unauthorized", R(id_text=sp.id + "x")),
        ]
    else:
        cases += [("forbidden id", 400, "forbidden_id", R(id_text="msg_forbidden"))]
    signed = lambda text: (lambda port: fx.request(port, fx.spec(text)))
    wrong = [("instance", dict(instance="other")), ("source", dict(source="other")), ("scope", dict(scope="other"))]
    for what, kw in wrong:
        cases.append((f"body {what} differs", 403, "forbidden", signed(fx.envelope(t, '{"m":1}', **kw))))
    env = lambda **kw: fx.envelope(t, '{"m":1}', **kw)
    bad_json = [
        ("array", b"[]"), ("empty object", b"{}"), ("truncated", env()[:-1]), ("trailing garbage", env() + b"x"),
        ("BOM", b"\xef\xbb\xbf" + env()), ("missing fetched", env(drop=["fetched"])), ("missing payload", env(drop=["payload"])),
        ("extra member", env(extra=['"extra":1'])), ("duplicate member", env(extra=['"t":2'])),
        ("fetched string", env(fetched=b'"false"')), ("fetched number", env(fetched=b"0")), ("fetched null", env(fetched=b"null")),
        ("t float", env(t_text="1.0")), ("t string", env(t_text='"1"')), ("t exponent", env(t_text="1e2")),
        ("t negative zero", env(t_text="-0")), ("t leading zero", env(t_text="01")),
        ("t overflow", env(t_text="9223372036854775808")), ("t underflow", env(t_text="-9223372036854775809")),
        ("kind invalid", env(kind="bad kind")), ("kind empty", env(kind="")), ("instance too long", env(instance="a" * 65)),
        ("payload invalid utf8", fx.envelope(t, b'{"m":"\xff"}')), ("payload lone surrogate", fx.envelope(t, '{"m":"\\ud800"}')),
        ("payload lone low surrogate", fx.envelope(t, '{"m":"\\udc00"}')), ("payload bad escape", fx.envelope(t, '{"m":"\\x"}')),
        ("payload raw control", fx.envelope(t, b'{"m":"a\x01b"}')), ("payload nested duplicate", fx.envelope(t, '{"a":{"b":1,"b":2}}')),
        ("payload top duplicate", fx.envelope(t, '{"a":1,"a":2}')), ("payload NaN", fx.envelope(t, '{"a":NaN}')),
        ("payload leading zero", fx.envelope(t, "[01]")), ("payload trailing comma", fx.envelope(t, "[1,]")),
        ("payload comment", fx.envelope(t, "[1]/*x*/")), ("payload too deep", fx.envelope(t, "[" * 40 + "]" * 40)),
        ("payload empty value", fx.envelope(t, b"")),
    ]
    for what, text in bad_json:
        cases.append((f"json {what}", 400, "bad_json", signed(text)))
    return cases


@case("rejected-inputs")
def rejected_inputs(binary, label):
    for profile in PROFILES:
        fx = Fixture(binary, f"rej-{label}-{profile}", profile).init()
        before = fx.snapshot()
        for name, status, outcome, builder in reject_matrix(fx):
            res = fx.run(raw=builder)
            expect(res, f"{profile} reject {name}", status, outcome)
        check(fx.snapshot() == before, f"{profile}: no rejected input touched the store")
        # The same inputs against a store that does not exist must not create it.
        ghost = fx.dir / "ghost"
        sp = fx.spec(fx.default_body())
        res = fx.run(sp, build_kw=dict(sig="v1," + b64(b"\x01" * 32)), intake_kw=dict(store=str(ghost / "store")))
        expect(res, f"{profile} unauthorized against a missing store", 401, "unauthorized")
        check(not ghost.exists(), f"{profile}: a missing store is never created by rejection")
        res = fx.run(sp, intake_kw=dict(store=str(ghost / "store")))
        expect(res, f"{profile} authorized against a missing store", 503, "missing_store")
        check(not ghost.exists(), f"{profile}: a missing store is never created by admission")


@case("accepted-framing-variants")
def accepted_variants(binary, label):
    for profile in PROFILES:
        fx = Fixture(binary, f"var-{label}-{profile}", profile).init()
        before = fx.snapshot()
        t = 1700000000
        variants = []

        def add(name, body, **kw):
            variants.append((name, body, kw))

        base = fx.envelope(t, '{"m":1}', fetched=True)
        add("plain", base)
        add("lowercase names", base, lower=True)
        add("content-type charset case", base, ctype="Application/JSON; Charset=UTF-8")
        add("unknown header ignored", base, extra=["X-Whatever: 1", "Accept: */*"])
        for name, body, kw in variants:
            res = fx.run(fx.spec(body), build_kw=kw)
            expect(res, f"{profile} accepted {name}", 204, "dropped")
        # Rotation and other versions.
        sp = fx.spec(base)
        tag = b64(fx.tag(sp.ts, sp.body, sp.id))
        junk = b64(b"\x03" * 32)
        for what, sig in (("old then new", f"v1,{junk} v1,{tag}"), ("new then old", f"v1,{tag} v1,{junk}"),
                          ("other version first", f"v2,{junk} v1,{tag}"), ("other version last", f"v1,{tag} v9,{junk}"),
                          ("eight pairs", " ".join(["v1," + junk] * 7 + [f"v1,{tag}"]))):
            expect(fx.run(sp, build_kw=dict(sig=sig)), f"{profile} signature {what}", 204, "dropped")
        if profile == SVIX:
            expect(fx.run(fx.spec(base, id="a" * 64)), "svix id of 64 characters", 204, "dropped")
            expect(fx.run(fx.spec(base, id="A-z_0")), "svix id with hyphen and underscore", 204, "dropped")
        # Fragmented reads, inside the head, at the blank line and inside the body.
        for chunk in (1, 7, 64):
            sp = fx.spec(base)
            res = fx.run(sp, client_kw=dict(chunk=chunk, delay=0.001 if chunk < 7 else 0.003))
            expect(res, f"{profile} fragmented by {chunk}", 204, "dropped")
        sp = fx.spec(base)

        def split(it, sp=sp):
            data = fx.request(it.port, sp)
            it.sent = data
            head_end = data.index(b"\r\n\r\n") + 4
            s = open_client(it.port)
            with retiring(retire_socket, s):
                s.sendall(data[:10])
                time.sleep(0.15)
                s.sendall(data[10:head_end - 2])
                time.sleep(0.15)
                s.sendall(data[head_end - 2:head_end])
                time.sleep(0.15)
                s.sendall(data[head_end:head_end + 5])
                time.sleep(0.15)
                s.sendall(data[head_end + 5:])
                it.reply = read_all(s, 12)
        expect(fx.run(custom=split), f"{profile} fragmented at every boundary", 204, "dropped")
        # Exact limits.
        for limit, size in ((600, 600), (32768, 32768)):
            body = fx.sized_body(size)
            res = fx.run(fx.spec(body), intake_kw=dict(body_limit=limit))
            expect(res, f"{profile} body of exactly {limit}", 204, "dropped")
            sp = fx.spec(body)
            res = fx.run(sp, build_kw=dict(clen=str(limit + 1), send_body=False), intake_kw=dict(body_limit=limit))
            expect(res, f"{profile} declared {limit + 1}", 413, "too_large")
        # Head of exactly 8192 bytes is accepted, 8193 is not.
        sp = fx.spec(base)
        pad_to = lambda total: (lambda port: pad_head(fx.request(port, sp, extra=["X-Pad: "]), total))
        expect(fx.run(raw=pad_to(8192)), f"{profile} head of 8192 bytes", 204, "dropped")
        expect(fx.run(raw=pad_to(8193), build_kw=None), f"{profile} head of 8193 bytes", 413, "too_large", strict_reply=False)
        prefix = b"POST /hooks/v1 HTTP/1.1\r\nX-Pad: "
        res = fx.run(raw=lambda port: prefix + b"a" * (8192 - len(prefix)))
        expect(res, f"{profile} unterminated head of 8192 bytes", 413, "too_large", strict_reply=False)
        check(fx.snapshot() == before, f"{profile}: drops and head limits never touch the store")


def pad_head(data, total):
    """Grow the X-Pad header value so the head is exactly `total` bytes, keeping the body."""
    end = data.index(b"\r\n\r\n") + 4
    head, body = data[:end], data[end:]
    need = total - len(head)
    if need < 0:
        raise Abort("head already too long")
    head = head.replace(b"X-Pad: ", b"X-Pad: " + b"a" * need, 1)
    return head + body


@case("surplus-truncation-and-skew")
def surplus_truncation_skew(binary, label):
    for profile in PROFILES:
        fx = Fixture(binary, f"stc-{label}-{profile}", profile).init()
        before = fx.snapshot()
        t = 1700000000
        body = fx.default_body(t)
        sp = fx.spec(body)
        # Surplus bytes and a pipelined second request are refused, nothing is admitted.
        expect(fx.run(raw=lambda port: fx.request(port, sp) + b"X"), f"{profile} surplus byte", 400, ("bad_request", "surplus"),
               strict_reply=False)
        sp2 = fx.spec(body)
        expect(fx.run(raw=lambda port: fx.request(port, sp) + fx.request(port, sp2)), f"{profile} pipelined request", 400,
               ("bad_request", "surplus"), strict_reply=False)
        # Truncated head and truncated body, then half-close.
        expect(fx.run(raw=lambda port: fx.request(port, sp)[:25], client_kw=dict(shutdown=True)), f"{profile} truncated head", 400,
               "truncated")
        expect(fx.run(raw=lambda port: fx.request(port, sp)[:-5], client_kw=dict(shutdown=True)), f"{profile} truncated body", 400,
               "truncated")
        check(fx.snapshot() == before, f"{profile}: surplus and truncation never touch the store")
        # Skew endpoints and one beyond. A fetched drop passes freshness and writes nothing.
        fbody = fx.envelope(t, '{"m":1}', fetched=True)
        for skew, offsets in ((0, (0, -1, 1)), (300, (-300, 300, -301, 301))):
            for off in offsets:
                def drive(it, off=off):
                    now = aligned_now()
                    s = fx.spec(fbody, ts=now + off)
                    data = fx.request(it.port, s)
                    it.sent = data
                    it.reply = exchange(it.port, data)
                res = fx.run(custom=drive, intake_kw=dict(skew=skew))
                if abs(off) <= skew:
                    expect(res, f"{profile} skew {skew} offset {off}", 204, "dropped")
                else:
                    expect(res, f"{profile} skew {skew} offset {off}", 401, "stale")
        check(fx.snapshot() == before, f"{profile}: skew checks never touch the store")


# ---------------------------------------------------------------- cancellation, stalls and deadlines

@case("deadline-and-stalls")
def deadline_and_stalls(binary, label):
    for profile in PROFILES:
        fx = Fixture(binary, f"dl-{label}-{profile}", profile).init()
        before = fx.snapshot()
        sp = fx.spec(fx.default_body())
        # No peer: the accept wait is inside the deadline and nothing is replied.
        it = Intake(fx, binary, deadline_ms=700)
        with retiring(it.close):
            it.start()
            it.finish(timeout=15)
        expect(it, f"{profile} no peer", 0, "timeout")
        check(0.5 <= it.elapsed < 8, f"{profile}: accept deadline took {it.elapsed:.2f}s")

        def stall(parts):
            def drive(it):
                data = fx.request(it.port, sp)
                it.sent = data
                s = open_client(it.port)
                with retiring(retire_socket, s):
                    if parts:
                        s.sendall(parts(data))
                    it.reply = read_all(s, 12)
            return drive
        head_end = lambda d: d.index(b"\r\n\r\n") + 4
        for what, parts in (("silent peer", None), ("half head", lambda d: d[:20]), ("head only", lambda d: d[:head_end(d)]),
                            ("half body", lambda d: d[:head_end(d) + 5])):
            res = fx.run(custom=stall(parts), intake_kw=dict(deadline_ms=700))
            expect(res, f"{profile} stall {what}", 408, "timeout")
            check(0.5 <= res.elapsed < 8, f"{profile} stall {what}: took {res.elapsed:.2f}s")
        check(fx.snapshot() == before, f"{profile}: stalls never touch the store")


@case("cancellation")
def cancellation(binary, label):
    for profile in PROFILES:
        fx = Fixture(binary, f"cx-{label}-{profile}", profile).init()
        before = fx.snapshot()
        sp = fx.spec(fx.default_body())
        for name, sig in (("SIGTERM", signal.SIGTERM), ("SIGINT", signal.SIGINT)):
            it = Intake(fx, binary)
            with retiring(it.close):
                it.start()
                it.signal(sig)
                it.finish(timeout=10)
            expect(it, f"{profile} idle {name}", 0, "cancelled")
            check(it.elapsed < 8, f"{profile} idle {name}: bounded shutdown {it.elapsed:.2f}s")

        def midway(it):
            data = fx.request(it.port, sp)
            it.sent = data
            s = open_client(it.port)
            with retiring(retire_socket, s):
                s.sendall(data[:30])
                time.sleep(0.3)
                it.signal(signal.SIGTERM)
                it.reply = read_all(s, 10)
        expect(fx.run(custom=midway), f"{profile} cancelled mid-request", 0, "cancelled")

        def queued(it):
            data = fx.request(it.port, sp)
            it.sent = data
            it.signal(signal.SIGSTOP)
            _, status = os.waitpid(it.p.pid, os.WUNTRACED)
            if not os.WIFSTOPPED(status):
                it.p.returncode = os.waitstatus_to_exitcode(status)
                raise Abort("owner did not stop")
            s = open_client(it.port)
            with retiring(retire_socket, s):
                s.sendall(data)
                it.signal(signal.SIGTERM)
                it.signal(signal.SIGCONT)
                it.reply = read_all(s, 10)
        res = fx.run(custom=queued)
        expect(res, f"{profile} queued request then cancel", 0, "cancelled")
        check(fx.snapshot() == before, f"{profile}: cancellation before admission never touches the store")
        expect(fx.run(sp), f"{profile} retry after cancellation", 202, "accepted", committed=True,
               event=event_id(1700000000, f'{{"m":"{MARK}-1"}}'), receipt=1, dead=False)


def fill_pipe(write_end):
    """Fill a pipe to the last byte with newlines. The file status flags belong to
    the shared open file, so they are restored before any client connects."""
    flags = fcntl.fcntl(write_end, fcntl.F_GETFL)
    fcntl.fcntl(write_end, fcntl.F_SETFL, flags | os.O_NONBLOCK)
    try:
        for block in (b"\n" * 512, b"\n"):
            try:
                while True:
                    os.write(write_end, block)
            except BlockingIOError:
                pass
    finally:
        fcntl.fcntl(write_end, fcntl.F_SETFL, flags)


def read_until(fd, what, done, limit=20.0):
    """Read a descriptor until done(buffer) or end of stream, within the limit."""
    end = time.monotonic() + limit
    buf = b""
    while not done(buf):
        left = end - time.monotonic()
        if left <= 0:
            raise Abort(f"{what}: not complete within {limit}s")
        ready, _, _ = select.select([fd], [], [], left)
        if not ready:
            continue
        d = os.read(fd, 65536)
        if not d:
            break
        buf += d
    return buf


@case("queued-peer-release")
def queued_peer_release(binary, label):
    """A client still queued is released while the report blocks on a full pipe."""
    fx = Fixture(binary, f"qp-{label}", SVIX).init()
    before = fx.snapshot()
    it = Intake(fx, binary)
    read_end, write_end = os.pipe()

    def close_writer():
        nonlocal write_end
        if write_end is not None:
            fd, write_end = write_end, None
            os.close(fd)

    with retiring(os.close, read_end), retiring(close_writer), ExitStack() as owned:
        p = spawn(it.argv(), env=dict(BASE_ENV), cwd=str(fx.dir), stdin=subprocess.PIPE,
                  stdout=write_end, stderr=subprocess.PIPE)
        owned.enter_context(retiring(retire_process, p))
        p.stdin.write(fx.reg_bytes())
        p.stdin.close()
        p.stdin = None
        announce = read_until(read_end, "announce line", lambda buf: b"\n" in buf)
        m = re.match(rb'\{"ok":true,"op":"intake","listening":"127\.0\.0\.1:([0-9]+)"\}\n', announce)
        if not m:
            raise Abort(f"expected a listening line, got {announce!r}")
        port = int(m.group(1))
        fill_pipe(write_end)
        first = open_client(port)
        owned.enter_context(retiring(retire_socket, first))
        second = open_client(port)
        owned.enter_context(retiring(retire_socket, second))
        first.sendall(b"GET / HTTP/1.1\r\n\r\n")
        check(read_all(first, 10) == reply_bytes(400), "queued peer: the first client gets the 400 reply")
        second.settimeout(5)
        try:
            data = second.recv(1)
            check(data == b"", f"queued peer: the queued client received {data!r}")
        except ConnectionResetError:
            check(True, "queued peer: released")
        except socket.timeout:
            check(False, "queued peer: a queued client waits for the reader of the report")
        check(p.poll() is None, "queued peer: the process is still blocked on its report")
        close_writer()
        out = read_until(read_end, "report", lambda buf: False)
        try:
            _, err = p.communicate(timeout=20)
        except subprocess.TimeoutExpired as error:
            raise Abort("intake process did not exit within the bound") from error
        retire_process(p)
        check(p.returncode == 1, f"queued peer: exit {p.returncode}, stderr {err!r}")
        lines = out.split(b"\n")
        last = lines[-2] if len(lines) >= 2 else b""
        try:
            report = json.loads(last)
        except ValueError:
            report = {}
        check(report.get("status") == 400 and report.get("committed") is False, f"queued peer: report {last!r}")
        check(fx.snapshot() == before, "queued peer: the store is untouched")


# ---------------------------------------------------------------- races

@case("two-owners-race")
def two_owners_race(binary, label):
    for profile in PROFILES:
        t = 1700000000
        # The same request to two owners: one accepts, the other resolves it or is busy.
        fx = Fixture(binary, f"race1-{label}-{profile}", profile).init()
        pa = f'{{"r":"{MARK}"}}'
        eid = event_id(t, pa)
        sp = fx.spec(fx.envelope(t, pa))
        outs = race(fx, [sp, sp], binary)
        stat = sorted(r.report().get("status") for r in outs)
        check(stat.count(202) == 1 and all(s in (200, 202, 503) for s in stat), f"{profile} identical race statuses {stat}")
        for r in outs:
            rep = r.report()
            if rep.get("status") == 202:
                check(rep.get("outcome") == "accepted" and rep.get("event") == eid and rep.get("receipt") == 1, f"winner {rep}")
            elif rep.get("status") == 200:
                check(rep.get("outcome") == "duplicate" and rep.get("event") == eid and rep.get("receipt") == 1, f"loser {rep}")
            else:
                check(rep.get("outcome") == "busy" and r.code == 1, f"busy loser {rep}")
        expect(fx.run(sp), f"{profile} identical race: retry resolves", 200, "duplicate", event=eid, receipt=1, dead=False)
        replay_ok(fx, f"{profile} identical race", eid, pa.encode(), "pending", 1, 0)
        check(fx.rows("SELECT count(*) FROM hook_intake")[0][0] == 1, f"{profile}: one intake row")
        # Two different events for one source: exactly one is admitted.
        fy = Fixture(binary, f"race2-{label}-{profile}", profile).init()
        p1, p2 = '{"r":1}', '{"r":2}'
        e1, e2 = event_id(t, p1), event_id(t + 1, p2)
        s1, s2 = fy.spec(fy.envelope(t, p1)), fy.spec(fy.envelope(t + 1, p2))
        outs = race(fy, [s1, s2], binary)
        stat = sorted(r.report().get("status") for r in outs)
        check(stat.count(202) <= 1 and all(s in (202, 429, 503) for s in stat), f"{profile} distinct race statuses {stat}")
        for sp_x in (s1, s2):
            res = fy.run(sp_x)
            rep = res.report()
            check(rep.get("status") in (200, 202, 429), f"{profile} distinct race retry {rep}")
        pending = [e for e in (e1, e2) if fy.replay(e)[0] == 0]
        check(len(pending) == 1, f"{profile} distinct race: exactly one event stored, saw {pending}")
        check(fy.rows("SELECT count(*) FROM events")[0][0] == 1, f"{profile} distinct race: one R5 row")


def join_clients(workers):
    deadline = time.monotonic() + 30

    def join(worker):
        try:
            worker.join(max(0, deadline - time.monotonic()))
            if worker.is_alive():
                raise Abort(f"race client {worker.name} did not finish")
        finally:
            if not worker.is_alive():
                RACE_CLIENTS.remove(worker)

    release_all([lambda worker=worker: join(worker) for worker in workers])


def race(fx, specs, binary):
    owners = [Intake(fx, binary) for _ in specs]
    errors = [None] * len(specs)
    completed = queue.Queue()
    gate = threading.Barrier(len(specs) + 1, timeout=20)

    def client(i):
        synchronized = False
        try:
            data = fx.request(owners[i].port, specs[i])
            owners[i].sent = data
            gate.wait()
            synchronized = True
            owners[i].reply = exchange(owners[i].port, data)
        except BaseException as error:
            errors[i] = error
            if not synchronized:
                gate.abort()
        finally:
            completed.put(errors[i])

    def client_errors():
        caught = [error for error in errors if error is not None]
        if caught:
            raise BaseExceptionGroup("race clients failed", caught)

    def teardown():
        release_all([gate.abort, *(owner.close for owner in owners),
                     lambda: join_clients(tuple(RACE_CLIENTS)), client_errors])

    with retiring(teardown):
        for owner in owners:
            owner.start()
        for i in range(len(specs)):
            worker = threading.Thread(target=client, args=(i,), daemon=True)
            try:
                worker.start()
            finally:
                if worker.ident is not None:
                    RACE_CLIENTS.append(worker)
        gate.wait()
        deadline = time.monotonic() + 30
        for _ in owners:
            try:
                error = completed.get(timeout=max(0, deadline - time.monotonic()))
            except queue.Empty as expired:
                raise Abort("race clients did not finish within the bound") from expired
            if error is not None:
                # Teardown stops both children before waiting for the other client.
                # It reports every client error after the joins.
                return
        join_clients(tuple(RACE_CLIENTS))
        return [owner.finish() for owner in owners]


# ---------------------------------------------------------------- injected faults (fault build only)

@case("fault-injection", kind="fault")
def fault_injection(binary, label):
    t = 1700000000
    pa = f'{{"f":"{MARK}"}}'
    eid = event_id(t, pa)

    def fresh_fx(name, profile=SVIX):
        fx = Fixture(binary, name, profile).init()
        return fx, fx.spec(fx.envelope(t, pa))

    def env(act, point):
        return dict(env={"NOKO_EVENTS_FAULT": f"{act}@{point}"})

    for point in ("hook-migrate", "hook-before", "hook-write", "hook-committed"):
        fx, sp = fresh_fx(f"crash-{point}")
        res = fx.run(sp, intake_kw=env("crash", point))
        check(res.code == 86 and res.out == announce_text(res.port).encode() and res.reply == b"",
              f"crash at {point}: exit {res.code} out {res.out!r} reply {res.reply!r}")
        if point == "hook-committed":
            expect(fx.run(sp), f"after {point}: lookup by authenticated retry", 200, "duplicate", event=eid, receipt=1, dead=False)
        else:
            expect(fx.run(sp), f"after {point}: retry", 202, "accepted", committed=True, event=eid, receipt=1, dead=False)
        replay_ok(fx, f"after crash at {point}", eid, pa.encode(), "pending", 1, 0)
        check(fx.rows("SELECT count(*) FROM hook_intake")[0][0] == 1 and fx.rows("SELECT count(*) FROM events")[0][0] == 1,
              f"crash at {point}: all or none, one row")
        check(not (fx.root / "sink").exists() or os.listdir(fx.root / "sink") == [], f"crash at {point}: nothing published")
    for point in ("hook-migrate", "hook-before", "hook-write"):
        fx, sp = fresh_fx(f"fail-{point}")
        expect(fx.run(sp, intake_kw=env("fail", point)), f"full disk at {point}", 503, "full")
        replay_unknown(fx, f"full disk at {point}", eid)
        expect(fx.run(sp), f"retry after full disk at {point}", 202, "accepted", committed=True, event=eid, receipt=1, dead=False)
    for point in ("hook-before", "hook-write"):
        fx, sp = fresh_fx(f"cancel-{point}")
        expect(fx.run(sp, intake_kw=env("cancel", point)), f"cancel at {point}", 0, "cancelled")
        replay_unknown(fx, f"cancel at {point}", eid)
        expect(fx.run(sp), f"retry after cancel at {point}", 202, "accepted", committed=True, event=eid, receipt=1, dead=False)
    fx, sp = fresh_fx("cancel-after-commit")
    expect(fx.run(sp, intake_kw=env("cancel", "hook-committed")), "cancel after commit still reports the commit", 202,
           "accepted", committed=True, event=eid, receipt=1, dead=False)
    check(fx.rows("SELECT count(*) FROM hook_intake")[0][0] == 1, "cancel after commit: one row")
    # Dead letters crash the same way and retry to the same terminal outcome.
    fx = Fixture(binary, "crash-dead", TSBODY).init()
    pd = '{"d":1}'
    ed = event_id(t, pd)
    spd = fx.spec(fx.envelope(t, pd, kind="pull"))
    res = fx.run(spd, intake_kw=env("crash", "hook-committed"))
    check(res.code == 86, "dead letter crash after commit")
    expect(fx.run(spd), "dead letter retry after crash", 422, "duplicate_dead", event=ed, receipt=1, dead=True)
    # Process loss between intake and delivery: restart, deliver, ack, retry.
    fx, sp = fresh_fx("restart-chain", TSBODY)
    check(fx.run(sp, intake_kw=env("crash", "hook-committed")).code == 86, "crash after commit")
    c, j, err = fx.replay(eid)
    token = j.get("token", "")
    check(fx.deliver(eid, 1, token)[0] == 0 and fx.ack(eid, 1, token)[0] == 0, "deliver and ack after the crash")
    expect(fx.run(sp), "retry after ack across restarts", 200, "duplicate", event=eid, receipt=1, dead=False)
    check(os.listdir(fx.root / "sink") == [token], "one sink leaf across restarts")


# ---------------------------------------------------------------- main

def begin_case():
    if any(outstanding()) or RACE_CLIENTS:
        raise Abort("fixture residue on case entry")
    with REGISTRY_LOCK:
        PEAKS[:] = [0, 0]


def end_case(name, label):
    processes, sockets = outstanding()
    with REGISTRY_LOCK:
        peaks = tuple(PEAKS)
    print(f"lifetime {name} [{label}]: peaks={peaks}, residue=({len(processes)}, {len(sockets)})", flush=True)
    if processes or sockets or RACE_CLIENTS:
        with retiring(cleanup):
            raise Abort(f"fixture residue after {name} [{label}]")


def expect_case_peaks(name):
    with REGISTRY_LOCK:
        if name == "two-owners-race" and PEAKS[0] != 2:
            raise Abort("two-owners-race did not reach two children")
        if name == "queued-peer-release" and PEAKS[1] != 2:
            raise Abort("queued-peer-release did not reach two clients")


def parse_args(argv):
    ap = argparse.ArgumentParser(prog="check.py", description="Process harness for noko hook intake --once.")
    ap.add_argument("--debug", help="absolute path of the debug noko binary")
    ap.add_argument("--speed", help="absolute path of the optimized noko binary")
    ap.add_argument("--fault", help="absolute path of the EVENTSTORE_FAULTS noko binary")
    ap.add_argument("--only", action="append", default=[], help="run cases whose name contains this text")
    ap.add_argument("--keep-going", action="store_true", help="do not stop at the first failed case")
    ap.add_argument("--list", action="store_true", help="list cases and exit")
    a = ap.parse_args(argv)
    if a.list:
        return a
    if not (a.debug or a.speed):
        ap.error("give --debug, or the optimized binary")
    for name, p in check_modes.given((("debug", a.debug or ""), ("speed", a.speed or ""), ("fault", a.fault or ""))):
        if (not os.path.isabs(p) or not os.access(p, os.X_OK) or not os.path.isfile(p)):
            ap.error(f"--{name} must be an absolute executable file")
    try:
        chosen = verdicts.substring_selection(a.only, [(name, kind) for name, kind, _ in CASES], "--only")
    except verdicts.Rejected as error:
        ap.error(str(error))
    if not any(kind != "fault" or a.fault for _, kind in chosen):
        ap.error("every selected case needs a --fault binary")
    return a


def main():
    global PRIVATE, WORK, BASE_ENV
    args = parse_args(sys.argv[1:])
    if args.list:
        for name, kind, _ in CASES:
            print(f"{name}\t{kind}")
        return 0
    table_checks()
    PRIVATE = private_run_dir()
    WORK = PRIVATE / "hook-intake-process"
    WORK.mkdir(mode=0o700)
    BASE_ENV = {"PATH": "/usr/bin:/bin", "HOME": str(PRIVATE), "TMPDIR": str(PRIVATE), "TMP": str(PRIVATE),
                "TEMP": str(PRIVATE)}
    os.environ.update(TMPDIR=str(PRIVATE), TMP=str(PRIVATE), TEMP=str(PRIVATE))
    binaries = list(check_modes.given((("debug", args.debug or ""), ("speed", args.speed or ""))))
    ran = 0
    try:
        with retiring(cleanup):
            lifetime_controls.run(sys.modules[__name__], binaries[0][1])
            ran = dispatch(args, binaries)
    except Abort as e:
        failures.append(f"ABORT: {e}")
        print(f"ABORT: {e}", flush=True)
    print(f"{ran} case runs, {checked} checks, {len(failures)} failures", flush=True)
    return 1 if failures or ran == 0 else 0


def dispatch(args, binaries):
    ran = []
    try:
        for name, kind, fn in CASES:
            if args.only and not any(o in name for o in args.only):
                continue
            if kind == "fault":
                if not args.fault:
                    print(f"SKIP {name}: no --fault binary", flush=True)
                    continue
                targets = [("fault", args.fault)]
            else:
                targets = binaries
            for label, path in targets:
                before = len(failures)
                print(f"case {name} [{label}]", flush=True)
                begin_case()
                with retiring(end_case, name, label):
                    fn(path, label)
                    expect_case_peaks(name)
                ran.append((name, kind, label))
                if len(failures) > before and not args.keep_going:
                    print(f"stopping after the first failed case: {name} [{label}]", flush=True)
                    raise StopIteration
    except StopIteration:
        pass
    except Abort as e:
        failures.append(f"ABORT: {e}")
        print(f"ABORT: {e}", flush=True)
    else:
        expected = []
        for name, kind in lifetime_controls.INVENTORY:
            if args.only and not any(part in name for part in args.only):
                continue
            if kind == "fault":
                if args.fault:
                    expected.append((name, kind, "fault"))
            else:
                expected.extend((name, kind, label) for label, _ in binaries)
        if ran != expected:
            raise Abort(f"wrong process case dispatch: {ran!r}, expected {expected!r}")
    return len(ran)


if __name__ == "__main__":
    sys.exit(main())
