#!/usr/bin/env python3
"""Process level acceptance of `noko service discover` and `noko service serve --once`.

    python -B tests/service_manifest/process_check.py DEBUG_BIN SPEED_BIN

Every BINARY is a freshly built `noko` (the checked and the optimized build). The
expectation is written here, apart from odin/servicemanifest and odin/serviceapi,
from docs/migration/noko-service-manifest.md and the fixtures of the Odin tests. A
small independent model of the framed source content, the SHA-256 source and row
digests and the catalog revision predicts every external row, origin digest and the
revision byte for byte, so the pins of each fixture are computed here and not read
back from the binary. The digests of the two shipped connector origins are the only
values taken from a binary. They must be 64 hex digits, equal in every run, and the
connector row digests are recomputed from them.

What runs, always against the real executables and real private fixtures:

* argv: exact usage text and exit 2 before anything opens, binds or reads stdin;
* fixed built-in discovery without a root, independent of cwd and environment;
* a package parent and a local parent sharing one child: exact CLI bytes for the
  profiles inspect and reader, narrowed and widened scopes, exact IDs and
  executable-only, and the served GraphQL answer to the same request, compared with
  the CLI rows, the independent model, visible and executable ID lists, the
  revision and the reasons;
* edits: a same-size change of the shared child, of an entrypoint, a contract, an
  edge, an origin and a grant. Stale pins refuse, repinned material changes exactly
  the digests the model predicts and a running server keeps its snapshot;
* a private root refusal, links, hard links, special files, loose modes, malformed
  index, host pins and manifests, unsafe paths, conflicts, reserved and duplicate
  names and one-over budgets with exact boundaries that still pass;
* the channel: bearer, Host and Origin admission, duplicate headers, framing,
  query shapes, variables, overrides, a forged principal, a body at and one over its
  bound, a disconnect, a stalled request and the five second lifetime;
* the documentcli parser agrees with the advertised argument bounds;
* nothing is launched or written: an entrypoint that would leave a marker never
  does, every fixture tree is byte, identity, mode and time identical afterwards,
  the working, HOME and TMPDIR directories stay empty and no stream or reply holds
  a path, a token, a sentinel or entrypoint text.

Only 127.0.0.1 sockets that the launched host bound are used. Every child has a
bounded wait and is killed and reaped on every path. Standard library only.
"""
from __future__ import annotations

import atexit
import hashlib
import json
import os
import re
import select
import shutil
import socket
import stat
import struct
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass, field

# ---------------------------------------------------------------- bookkeeping
FAILURES = []
CHECKED = [0]
STREAMS = []   # every stdout, stderr and raw reply, scanned for leaks at the end
TOKENS = []    # every launch token handed to a host
CHILDREN = []
RUN = ""
CWD = ""
ENV = {}
MARKER = ""
SENTINEL = "SYNTHETIC-SERVICE-SECRET-71c2"
SEEN = {}      # label -> value, must agree across binaries

TIMEOUT = 30           # one shot command
ANNOUNCE_TIMEOUT = 15  # served host announcement
EXCHANGE_TIMEOUT = 15  # served host exit after the request
LIFETIME_SECONDS = 5.0  # the request lifetime of the host
LIFETIME_SLACK = 5.0

# Limits of the specification.
MAX_DOC = 64 * 1024
MAX_TOTAL = 4 * 1024 * 1024
MAX_BODY = 16 * 1024
MAX_SOURCES = 32
MAX_EDGES = 64
MAX_DEPTH = 8
MAX_OPERATIONS = 128
BUILTINS = 2
MAX_LIST = 64
SCOPE_ORDER = ["discover", "read"]
SCOPE_BITS = {"discover": 1, "read": 2}
CEILING = {"inspect": ["discover"], "reader": ["discover", "read"]}
RESERVED_WORDS = ["document", "service", "workflow", "session"]

DISCOVER_USAGE = ("usage: noko service discover [--root DIR] --profile inspect|reader "
                  "[--scope discover|read ...] [--id ID] [--executable-only]\n")
SERVE_USAGE = "usage: noko service serve --once --root DIR --profile inspect|reader\n"


def check(cond, what):
    CHECKED[0] += 1
    if not cond:
        FAILURES.append(what)
        print(f"FAIL {what}", flush=True)
    return bool(cond)


def same_across(label, value):
    if label in SEEN:
        check(SEEN[label] == value, f"{label}: output differs between binaries")
    else:
        SEEN[label] = value


# ---------------------------------------------------------------- processes
class Child:
    """One bounded child. close() kills and reaps on every path."""

    def __init__(self, binary, args, stdin_bytes=None, keep_stdin=False):
        self.buf = b""
        self.proc = subprocess.Popen([str(binary), *map(str, args)], stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=subprocess.PIPE, env=ENV, cwd=CWD)
        CHILDREN.append(self)
        try:
            if stdin_bytes:
                self.proc.stdin.write(stdin_bytes)
                self.proc.stdin.flush()
        except (BrokenPipeError, OSError):
            pass
        if not keep_stdin:
            try:
                self.proc.stdin.close()
            except OSError:
                pass

    def readline(self, timeout):
        end = time.monotonic() + timeout
        fd = self.proc.stdout.fileno()
        while b"\n" not in self.buf:
            left = end - time.monotonic()
            if left <= 0:
                break
            ready = select.select([fd], [], [], left)[0]
            if not ready:
                break
            chunk = os.read(fd, 4096)
            if not chunk:
                break
            self.buf += chunk
        i = self.buf.find(b"\n")
        if i < 0:
            line, self.buf = self.buf, b""
        else:
            line, self.buf = self.buf[:i + 1], self.buf[i + 1:]
        return line.decode("utf-8", "replace")

    def wait(self, timeout):
        try:
            return self.proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait()
            return None

    def finish(self, timeout):
        code = self.wait(timeout)
        out = self.buf + self.proc.stdout.read()
        err = self.proc.stderr.read()
        self.buf = b""
        self.close()
        return code, out.decode("utf-8", "replace"), err.decode("utf-8", "replace")

    def close(self):
        p = self.proc
        if p.poll() is None:
            p.kill()
        try:
            p.wait(timeout=10)
        except subprocess.TimeoutExpired:
            pass
        for f in (p.stdin, p.stdout, p.stderr):
            try:
                if f:
                    f.close()
            except OSError:
                pass


def reap_all():
    for c in CHILDREN:
        c.close()


atexit.register(reap_all)


def cli(binary, args, stdin=b"", timeout=TIMEOUT, env=None, record=True):
    try:
        p = subprocess.run([str(binary), *map(str, args)], input=stdin, capture_output=True, env=env or ENV, cwd=CWD,
                           timeout=timeout)
    except subprocess.TimeoutExpired:
        check(False, f"timeout after {timeout}s: {list(args)[:6]}")
        return None, "", ""
    out, err = p.stdout.decode("utf-8", "replace"), p.stderr.decode("utf-8", "replace")
    if record:
        STREAMS.append(out + err)
    return p.returncode, out, err


def usage_exit(binary, args, want_err, what):
    """argv that must exit 2 with exactly `want_err` before reading stdin or touching anything."""
    c = Child(binary, args, keep_stdin=True)  # stdin stays open: reading it would hang
    try:
        code = c.wait(10)
        out = c.buf + c.proc.stdout.read()
        err = c.proc.stderr.read().decode("utf-8", "replace")
    finally:
        c.close()
    STREAMS.append(out.decode("utf-8", "replace") + err)
    check(code == 2, f"{what}: exit {code}, wanted 2")
    check(out == b"", f"{what}: usage printed on stdout")
    check(err == want_err, f"{what}: stderr {err!r}")


# ---------------------------------------------------------------- filesystem
def write_file(path, data, mode=0o600):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, mode)
    try:
        view = memoryview(data)
        while view:
            n = os.write(fd, view)
            view = view[n:]
    finally:
        os.close(fd)
    os.chmod(path, mode)


def make_dir(path, mode=0o700):
    os.makedirs(path, exist_ok=True)
    os.chmod(path, mode)


def tree(root):
    """Names, identities, modes, sizes, times and bytes of root and everything below it, links not followed."""
    seen = {}
    st = os.lstat(root)
    seen["."] = ("dir", st.st_ino, st.st_mode & 0o7777, st.st_mtime_ns)
    for base, dirs, files in os.walk(root):
        for name in sorted(dirs + files):
            path = os.path.join(base, name)
            st = os.lstat(path)
            rel = os.path.relpath(path, root)
            if os.path.islink(path):
                seen[rel] = ("link", os.readlink(path))
            elif os.path.isdir(path):
                seen[rel] = ("dir", st.st_ino, st.st_mode & 0o7777, st.st_mtime_ns)
            elif stat.S_ISREG(st.st_mode):
                with open(path, "rb") as f:
                    digest = hashlib.sha256(f.read()).hexdigest()
                seen[rel] = ("file", st.st_ino, st.st_mode & 0o7777, st.st_size, st.st_mtime_ns, digest)
            else:
                seen[rel] = ("special", st.st_mode)
    return seen


# ---------------------------------------------------------------- digest model
def u64(n):
    return struct.pack("<Q", int(n))


def hs(x):
    b = x.encode() if isinstance(x, str) else bytes(x)
    return u64(len(b)) + b


def hex_of(d):
    return d.hex()


def hargs(args):
    out = u64(len(args))
    for a in args:
        out += hs(a["name"]) + u64(a["kind"]) + u64(a["required"]) + u64(a["repeatable"]) + u64(a["min"]) + u64(a["max"])
        out += u64(len(a["choices"])) + b"".join(hs(c) for c in a["choices"])
    return out


def scope_bits(scopes):
    return sum(SCOPE_BITS[s] for s in scopes)


def row_digest(rid, version, kind, origin, origin_digest, required, inp, outp, args):
    h = hs("service-row-v1") + hs(rid) + u64(version) + hs(kind) + u64(origin) + origin_digest
    h += u64(scope_bits(required)) + hs(inp) + hs(outp) + hargs(args)
    return hashlib.sha256(h).digest()


def major(version):
    n = 0
    for ch in version:
        if not ch.isdigit():
            break
        n = n * 10 + int(ch)
    return n


# ---------------------------------------------------------------- fixture model
@dataclass
class Op:
    kind: str = "action"
    name: str = "x"
    entry: str = "bin/x"
    scopes: tuple = ("read",)
    aliases: tuple = ()
    args: tuple = ()
    workflows: tuple = ()
    timeout: object = None
    flags: object = None  # None no table, [] one empty table, else (name, takes_value, repeatable or None)
    input: str = ""
    output: str = ""

    def __post_init__(self):
        slug = self.name.replace("-", "_")
        self.input = self.input or f"{slug}_request"
        self.output = self.output or f"{slug}_result"


@dataclass
class Src:
    key: str
    kind: str
    id: str
    version: str
    children: list = field(default_factory=list)
    ops: list = field(default_factory=list)

    @property
    def dir(self):
        return self.key


def toml_text(s):
    lines = [f'id = "{s.id}"', f'version = "{s.version}"', ""]
    for op in s.ops:
        lines.append("[[actions]]" if op.kind == "action" else "[[commands]]")
        lines.append(f'name = "{op.name}"')
        if op.aliases:
            lines.append("aliases = [" + ", ".join(f'"{a}"' for a in op.aliases) + "]")
        lines.append(f'entrypoint = "{op.entry}"')
        if op.args:
            lines.append("args = [" + ", ".join(f'"{a}"' for a in op.args) + "]")
        if op.workflows:
            lines.append("workflows = [" + ", ".join(f'"{a}"' for a in op.workflows) + "]")
        lines.append("scopes = [" + ", ".join(f'"{a}"' for a in op.scopes) + "]")
        if op.timeout is not None:
            lines.append(f"timeout_seconds = {op.timeout}")
        if op.flags is not None:
            if not op.flags:
                lines.append("[[commands.flags]]")
            for name, takes, rep in op.flags:
                lines += ["[[commands.flags]]", f'name = "{name}"', f"takes_value = {'true' if takes else 'false'}"]
                if rep is not None:
                    lines.append(f"repeatable = {'true' if rep else 'false'}")
        lines.append("")
    return "\n".join(lines)


def flag_args(op):
    return [{"name": n, "kind": 1 if takes else 0, "required": 0, "repeatable": 1 if rep else 0, "min": 0, "max": 0,
             "choices": []} for n, takes, rep in (op.flags or [])]


def default_script(key, path):
    return f"#!/bin/sh\n# {SENTINEL} {key}/{path}\n: > {MARKER}\n# rev A\n".encode()


class Fx:
    def __init__(self, sources, package_root="pkg", local_root="local"):
        self.sources = sources
        self.package_root = package_root
        self.local_root = local_root
        self.entry_data = {}     # (key, path) -> bytes
        self.manifest_raw = {}   # key -> bytes
        self.contracts = {}      # key -> [(kind, name, input, output)]
        self.pins_mode = "auto"  # or "zero" when the graph cannot be digested

    def get(self, key):
        for s in self.sources:
            if s.key == key:
                return s
        raise ValueError(f"no source {key}")

    def manifest(self, s):
        return self.manifest_raw.get(s.key) or toml_text(s).encode()

    def entries(self, s):
        seen, out = set(), []
        for op in s.ops:
            if op.entry in seen:
                continue
            seen.add(op.entry)
            out.append((op.entry, self.entry_data.get((s.key, op.entry)) or default_script(s.key, op.entry)))
        return out

    def content(self, s):
        m = self.manifest(s)
        ents = self.entries(s)
        c = u64(1) + hs(m) + u64(len(ents))
        for path, data in ents:
            c += hs(path) + hs(data)
        return c

    def total_bytes(self):
        return sum(len(self.content(s)) for s in self.sources)

    def digest(self, key, memo=None, stack=()):
        memo = {} if memo is None else memo
        if key in memo:
            return memo[key]
        if key in stack:
            raise ValueError("cycle")
        s = self.get(key)
        kids = [(c, self.digest(c, memo, stack + (key,))) for c in s.children]
        h = hs("service-source-v1") + u64(0 if s.kind == "package" else 1) + hs(s.id) + hs(s.version) + hs(self.content(s))
        h += u64(len(s.ops))
        for op in s.ops:
            h += u64(0 if op.kind == "action" else 1) + hs(op.name) + hs(op.input) + hs(op.output)
            h += u64(scope_bits(op.scopes)) + u64(len(op.aliases)) + b"".join(hs(a) for a in op.aliases)
            h += hargs(flag_args(op))
        h += u64(len(kids)) + b"".join(hs(k) + d for k, d in kids)
        memo[key] = hashlib.sha256(h).digest()
        return memo[key]

    def digests(self):
        memo = {}
        for s in self.sources:
            self.digest(s.key, memo)
        return memo

    def index_dict(self):
        srcs = []
        for s in self.sources:
            d = {"key": s.key, "kind": s.kind, "dir": s.dir, "id": s.id, "version": s.version}
            if s.children:
                d["children"] = list(s.children)
            ctr = self.contracts[s.key] if s.key in self.contracts else [(o.kind, o.name, o.input, o.output) for o in s.ops]
            if ctr:
                d["operations"] = [{"kind": k, "name": n, "input": i, "output": o} for k, n, i, o in ctr]
            srcs.append(d)
        return {"version": 1, "package_root": self.package_root, "local_root": self.local_root, "sources": srcs}

    def pins_dict(self):
        dg = None if self.pins_mode == "zero" else self.digests()
        out = []
        for s in self.sources:
            e = {"key": s.key, "kind": s.kind, "dir": s.dir}
            if s.kind == "package":
                e.update({"id": s.id, "version": s.version, "digest": "0" * 64 if dg is None else hex_of(dg[s.key])})
            out.append(e)
        return {"version": 1, "sources": out}

    def render(self, root):
        make_dir(root)
        for s in self.sources:
            make_dir(os.path.join(root, s.dir))
            write_file(os.path.join(root, s.dir, "noko-plugin.toml"), self.manifest(s))
            for path, data in self.entries(s):
                full = os.path.join(root, s.dir, path)
                make_dir(os.path.dirname(full))
                write_file(full, data, 0o700)
        write_file(os.path.join(root, "index.json"), compact(self.index_dict()).encode())
        write_file(os.path.join(root, "host-pins.json"), compact(self.pins_dict()).encode())
        return root


def compact(obj):
    return json.dumps(obj, separators=(",", ":"))


def base_fx():
    shared = Src("shared", "package", "shared", "2.0.1", [], [
        Op("command", "list", "bin/list", ("read",), args=("--fixed", "--token=" + SENTINEL), timeout=120,
           flags=[("verbose", False, True)]),
        Op("command", "tail", "bin/tail", ("read",), flags=[]),
    ])
    pkg = Src("pkg", "package", "acme", "1.2.0", ["shared"],
              [Op("action", "fetch", "bin/fetch", ("read",), aliases=("get",))])
    local = Src("local", "local", "localdev", "0.1.0", ["shared"],
                [Op("action", "note", "bin/note", ("discover",))])
    return Fx([pkg, local, shared])


# ---------------------------------------------------------------- expected rows
FILE_MAX = 10        # documentcli admits 1 to 10 names, no flag raises the batch length
INPUT_KIB = 250000   # 256_000_000 / 1024
OUTPUT_KIB = 7812    # 8_000_000 / 1024


def a_json(name, typ, required=False, repeatable=False, lo=None, hi=None, choices=None):
    d = {"name": name, "type": typ, "required": required, "repeatable": repeatable}
    if lo is not None:
        d["min"], d["max"] = lo, hi
    if choices:
        d["choices"] = choices
    return d


def a_model(j):
    kind = {"flag": 0, "text": 1, "number": 2}[j["type"]]
    return {"name": j["name"], "kind": kind, "required": int(j["required"]), "repeatable": int(j["repeatable"]),
            "min": j.get("min", 0), "max": j.get("max", 0), "choices": j.get("choices", [])}


def builtin_args(convert):
    args = [a_json("authorize-read", "flag", True), a_json("directory", "text", True),
            a_json("file", "text", True, True, 1, FILE_MAX), a_json("policy", "text", choices=["stop", "continue"]),
            a_json("max-input-kib", "number", lo=1, hi=INPUT_KIB)]
    if convert:
        args.append(a_json("max-output-kib", "number", lo=1, hi=OUTPUT_KIB))
    args.append(a_json("output", "text", choices=["json"]))
    return args


def builtin_rows(origin_digests):
    """The two shipped rows in ID order, the row digest recomputed from the supplied origin digest."""
    rows = []
    for rid, inp, outp, convert in (("noko.document.convert", "convert_request", "markdown", True),
                                    ("noko.document.detect", "detect_request", "classification", False)):
        od = origin_digests[rid]
        args = builtin_args(convert)
        d = row_digest(rid, 1, "connector", 0, bytes.fromhex(od), ["read"], inp, outp, [a_model(a) for a in args])
        rows.append({"id": rid, "version": 1, "kind": "connector", "origin": "builtin", "originDigest": od,
                     "digest": hex_of(d), "requiredScopes": ["read"], "input": inp, "output": outp,
                     "availability": "executable", "reason": "", "arguments": args})
    return rows


def external_rows(fx, dg):
    rows = []
    for s in fx.sources:
        for op in s.ops:
            args = flag_args(op)
            required = [x for x in SCOPE_ORDER if x in op.scopes]
            rid = f"{s.id}/{op.kind}/{op.name}"
            d = row_digest(rid, major(s.version), op.kind, 1, dg[s.key], required, op.input, op.output, args)
            rows.append({"id": rid, "version": major(s.version), "kind": op.kind, "origin": "external",
                         "originDigest": hex_of(dg[s.key]), "digest": hex_of(d), "requiredScopes": required,
                         "input": op.input, "output": op.output, "availability": "declared",
                         "reason": "external_handler_missing",
                         "arguments": [a_json(a["name"], "text" if a["kind"] == 1 else "flag", False, bool(a["repeatable"]))
                                       for a in args]})
    return rows


def all_rows(fx, bro):
    dg = fx.digests()
    return sorted(builtin_rows(bro) + external_rows(fx, dg), key=lambda r: r["id"].encode()), dg


def revision(fx, rows, dg):
    h = hs("service-catalog-v1") + u64(0) + hs(fx.package_root) + dg[fx.package_root] + hs(fx.local_root) + dg[fx.local_root]
    h += u64(len(rows)) + b"".join(bytes.fromhex(r["digest"]) for r in rows)
    return hex_of(hashlib.sha256(h).digest())


def expect(fx, bro, profile, scopes=None, id_=None, exec_only=False):
    """(document, None) or (None, refusal code) as the specification states them."""
    ceiling = CEILING[profile]
    if scopes is not None:
        if any(s not in ceiling for s in scopes):
            return None, "scope_not_granted"
        eff = [s for s in SCOPE_ORDER if s in scopes]
    else:
        eff = list(ceiling)
    rows, dg = all_rows(fx, bro)
    if id_ is not None:
        hit = [r for r in rows if r["id"] == id_]
        if not hit:
            return None, "unknown_id"
        r = hit[0]
        if any(s not in eff for s in r["requiredScopes"]):
            return None, "denied"
        if exec_only and r["availability"] != "executable":
            return None, "unknown_id"
        sel = [r]
    else:
        sel = [r for r in rows if all(s in eff for s in r["requiredScopes"])
               and (not exec_only or r["availability"] == "executable")]
    return {"revision": revision(fx, rows, dg), "profile": profile, "scopes": eff, "rows": sel}, None


def wire(doc):
    return compact(doc) + "\n"


# ---------------------------------------------------------------- CLI helpers
def disc_args(root, profile, scopes=None, id_=None, exec_only=False):
    a = ["service", "discover"]
    if root is not None:
        a += ["--root", root]
    a += ["--profile", profile]
    for s in scopes or []:
        a += ["--scope", s]
    if id_ is not None:
        a += ["--id", id_]
    if exec_only:
        a.append("--executable-only")
    return a


def serve_args(root, profile):
    return ["service", "serve", "--once", "--root", root, "--profile", profile]


def refused(code):
    return f"noko: refused: {code}\n"


def expect_refusal(binary, args, code, what, stdin=b""):
    rc, out, err = cli(binary, args, stdin=stdin)
    check(rc == 1 and out == "" and err == refused(code), f"{what}: wanted refusal {code!r}, got rc={rc} out={out[:60]!r} err={err!r}")


def new_token():
    t = hashlib.sha256(os.urandom(32)).hexdigest()
    TOKENS.append(t)
    return t


# ---------------------------------------------------------------- served host
class Server:
    def __init__(self, binary, root, profile, token=None, stdin_bytes=None, announce=ANNOUNCE_TIMEOUT):
        self.token = token or new_token()
        data = stdin_bytes if stdin_bytes is not None else self.token.encode() + b"\n"
        self.child = Child(binary, serve_args(root, profile), stdin_bytes=data)
        self.line = self.child.readline(announce)
        m = re.fullmatch(r"http://127\.0\.0\.1:([0-9]{1,5})/graphql\n", self.line)
        self.port = int(m.group(1)) if m else None

    def headers(self, body):
        return [("Host", f"127.0.0.1:{self.port}"), ("Content-Type", "application/json"),
                ("Content-Length", str(len(body))), ("Authorization", f"Bearer {self.token}")]

    def raw(self, data, timeout=10, read=True):
        s = socket.create_connection(("127.0.0.1", self.port), timeout=timeout)
        try:
            try:
                s.sendall(data)
            except OSError:
                pass
            if not read:
                return None
            chunks = []
            while True:
                try:
                    chunk = s.recv(65536)
                except (socket.timeout, ConnectionResetError):
                    break
                if not chunk:
                    break
                chunks.append(chunk)
            return b"".join(chunks)
        finally:
            s.close()

    def send(self, body, headers=None, line="POST /graphql HTTP/1.1"):
        body = body if isinstance(body, bytes) else body.encode()
        hs_ = headers if headers is not None else self.headers(body)
        return self.raw(request_bytes(line, hs_, body))

    def finish(self, timeout=EXCHANGE_TIMEOUT):
        code, out, err = self.child.finish(timeout)
        STREAMS.append(self.line + out + err)
        return code, out, err

    def close(self):
        self.child.close()


def request_bytes(line, headers, body):
    return (line + "\r\n" + "".join(f"{k}: {v}\r\n" for k, v in headers) + "\r\n").encode() + body


def parse_reply(raw):
    head, _, body = (raw or b"").partition(b"\r\n\r\n")
    m = re.match(rb"HTTP/1\.[01] (\d{3}) ", head)
    return (int(m.group(1)) if m else None), body.decode("utf-8", "replace")


class Exchange:
    pass


def exchange(binary, root, profile, send, what, token=None):
    """Start a host, let send(server) talk to it, reap it and check that it is gone."""
    x = Exchange()
    x.status, x.body, x.code, x.out, x.err, x.srv = None, "", None, "", "", None
    srv = Server(binary, root, profile, token=token)
    x.srv = srv
    try:
        if not check(srv.port is not None, f"{what}: no announced URL, got {srv.line!r}"):
            srv.finish(5)
            return x
        raw = send(srv)
        x.status, x.body = parse_reply(raw)
        STREAMS.append((raw or b"").decode("utf-8", "replace"))
        x.code, x.out, x.err = srv.finish()
    finally:
        srv.close()
    gone = False
    try:
        socket.create_connection(("127.0.0.1", srv.port), timeout=2).close()
    except OSError:
        gone = True
    check(x.code is not None, f"{what}: the one shot host never exited")
    check(gone, f"{what}: the listener is still open after exit")
    check(x.out == "" and x.err == "", f"{what}: stdout {x.out!r} stderr {x.err!r} after the announcement")
    return x


FIELDS = ("revision profile scopes rows { id version kind origin originDigest digest requiredScopes input output "
          "availability reason arguments { name type required repeatable min max choices } }")


def gdoc(scopes=None, id_=None, exec_only=False, fields=FIELDS):
    parts = []
    if scopes is not None:
        parts.append("scopes: [" + ", ".join(scopes) + "]")
    if id_ is not None:
        parts.append("id: " + json.dumps(id_))
    if exec_only:
        parts.append("executableOnly: true")
    arg = "(" + ", ".join(parts) + ")" if parts else ""
    return "{ serviceManifest" + arg + " { " + fields + " } }"


def gbody(doc, **extra):
    return json.dumps({"query": doc, **extra})


def norm_gql(m):
    """The GraphQL object in the shape of the CLI rows: absent bounds and choices are null and empty there."""
    rows = []
    for r in m["rows"]:
        r = dict(r)
        args = []
        for a in r["arguments"]:
            args.append({k: v for k, v in a.items() if not (k in ("min", "max") and v is None) and not (k == "choices" and v == [])})
        r["arguments"] = args
        rows.append(r)
    return {"revision": m["revision"], "profile": m["profile"], "scopes": m["scopes"], "rows": rows}


def data_of(body):
    try:
        obj = json.loads(body)
    except ValueError:
        return None
    if isinstance(obj, dict) and isinstance(obj.get("data"), dict):
        return obj["data"]
    return None


def no_data(body):
    return '"data":{' not in body and '"rows"' not in body and '"serviceManifest":{' not in body


# ---------------------------------------------------------------- suites: argv
def argv_suite(binary):
    bad = [
        ([], DISCOVER_USAGE + SERVE_USAGE),
        (["bogus"], DISCOVER_USAGE + SERVE_USAGE),
        (["list"], DISCOVER_USAGE + SERVE_USAGE),
        (["discover"], DISCOVER_USAGE + SERVE_USAGE),
        (["discover", "--profile", "admin"], DISCOVER_USAGE + SERVE_USAGE),
        (["discover", "--profile", "Reader"], DISCOVER_USAGE + SERVE_USAGE),
        (["discover", "--profile"], DISCOVER_USAGE + SERVE_USAGE),
        (["discover", "--profile", ""], DISCOVER_USAGE + SERVE_USAGE),
        (["discover", "--profile", "reader", "--profile", "reader"], DISCOVER_USAGE + SERVE_USAGE),
        (["discover", "--profile", "reader", "--profile", "inspect"], DISCOVER_USAGE + SERVE_USAGE),
        (["discover", "--profile", "reader", "--scope", "write"], DISCOVER_USAGE + SERVE_USAGE),
        (["discover", "--profile", "reader", "--scope", "read", "--scope", "read"], DISCOVER_USAGE + SERVE_USAGE),
        (["discover", "--profile", "reader", "--scope", "--id"], DISCOVER_USAGE + SERVE_USAGE),
        (["discover", "--profile", "reader", "--id"], DISCOVER_USAGE + SERVE_USAGE),
        (["discover", "--profile", "reader", "--id", ""], DISCOVER_USAGE + SERVE_USAGE),
        (["discover", "--profile", "reader", "--id", "a", "--id", "b"], DISCOVER_USAGE + SERVE_USAGE),
        (["discover", "--profile", "reader", "--executable-only", "--executable-only"], DISCOVER_USAGE + SERVE_USAGE),
        (["discover", "--profile", "reader", "extra"], DISCOVER_USAGE + SERVE_USAGE),
        (["discover", "--profile", "reader", "--unknown"], DISCOVER_USAGE + SERVE_USAGE),
        (["discover", "--profile", "reader", "--root", "relative"], DISCOVER_USAGE + SERVE_USAGE),
        (["discover", "--profile", "reader", "--root", "/"], DISCOVER_USAGE + SERVE_USAGE),
        (["discover", "--profile", "reader", "--root", "/a/../b"], DISCOVER_USAGE + SERVE_USAGE),
        (["discover", "--profile", "reader", "--root", "/a/./b"], DISCOVER_USAGE + SERVE_USAGE),
        (["discover", "--profile", "reader", "--root", "/a//b"], DISCOVER_USAGE + SERVE_USAGE),
        (["discover", "--profile", "reader", "--root", "/a/b/"], DISCOVER_USAGE + SERVE_USAGE),
        (["discover", "--profile", "reader", "--root", "/a", "--root", "/b"], DISCOVER_USAGE + SERVE_USAGE),
        # argument errors precede every file access, so an absent root never reaches the refusal.
        (["discover", "--root", "/nonexistent-service-root", "--profile", "reader", "--scope", "write"], DISCOVER_USAGE + SERVE_USAGE),
        (["discover", "--root", "/nonexistent-service-root", "--profile", "nobody"], DISCOVER_USAGE + SERVE_USAGE),
    ]
    for argv, want in bad:
        usage_exit(binary, ["service", *argv], want, f"service {argv}")
    root = "/nonexistent-service-root"
    serve_bad = [
        ["serve"],
        ["serve", "--once"],
        ["serve", "--root", root, "--profile", "reader"],
        ["serve", "--once", "--profile", "reader"],
        ["serve", "--once", "--root", root],
        ["serve", "--once", "--once", "--root", root, "--profile", "reader"],
        ["serve", "--once", "--root", root, "--root", root, "--profile", "reader"],
        ["serve", "--once", "--root", root, "--profile", "reader", "--profile", "reader"],
        ["serve", "--once", "--root", "relative", "--profile", "reader"],
        ["serve", "--once", "--root", "/", "--profile", "reader"],
        ["serve", "--once", "--root", "", "--profile", "reader"],
        ["serve", "--once", "--root", "--profile", "reader"],
        ["serve", "--once", "--root", root, "--profile", "admin"],
        ["serve", "--once", "--root", root, "--profile", "--once"],
        ["serve", "--once", "--root", root, "--profile", "reader", "--scope", "read"],
        ["serve", "--once", "--root", root, "--profile", "reader", "--id", "x"],
        ["serve", "--once", "--root", root, "--profile", "reader", "extra"],
        ["serve", "--once", "--root", root, "--profile", "reader", "--port", "1"],
        ["serve", "--help"],
    ]
    for argv in serve_bad:
        usage_exit(binary, ["service", *argv], SERVE_USAGE, f"service {argv}")
    # The spelling of a root with a dot component, an empty component or a trailing slash is malformed argv too.
    for odd in ("/a/../b", "/a/./b", "/a//b", "/a/b/"):
        usage_exit(binary, ["service", "serve", "--once", "--root", odd, "--profile", "reader"], SERVE_USAGE,
                   f"serve root spelling {odd!r}")
    # A document verb is never shadowed and a service typo never reaches the agent router.
    rc, out, err = cli(binary, ["service", "bogus"])
    check(rc == 2 and out == "", "service bogus is a usage error")


# ---------------------------------------------------------------- suites: built-in discovery
def learn_origins(binary, doc):
    out = {}
    for r in doc["rows"]:
        if r["id"].startswith("noko.document."):
            out[r["id"]] = r["originDigest"]
    return out


def builtin_suite(binary, work):
    """Fixed discovery with no root: only the two shipped connectors and a stable revision."""
    rc, out, err = cli(binary, disc_args(None, "reader"))
    ok = check(rc == 0, f"{binary}: built-in discovery without a root exits {rc}, stderr {err!r}")
    if not ok:
        return None
    doc = json.loads(out)
    origins = learn_origins(binary, doc)
    for rid, od in origins.items():
        check(re.fullmatch(r"[0-9a-f]{64}", od) is not None, f"{rid}: origin digest shape")
    check(sorted(origins) == ["noko.document.convert", "noko.document.detect"], "built-in IDs are exactly convert and detect")
    rows = builtin_rows(origins)
    check(doc["rows"] == rows, "built-in rows differ from the independent expectation")
    check(out == wire({"revision": doc["revision"], "profile": "reader", "scopes": ["discover", "read"], "rows": rows}),
          "built-in discovery bytes or key order differ from the independent expectation")
    check(doc["scopes"] == ["discover", "read"] and doc["profile"] == "reader", "built-in effective scopes and profile")
    check(re.fullmatch(r"[0-9a-f]{64}", doc["revision"]) is not None, "built-in revision shape")
    check(err == "", "built-in discovery wrote to stderr")
    rc2, out2, _ = cli(binary, disc_args(None, "reader"))
    check(out2 == out, "built-in discovery is not stable across runs")
    # The built-in catalog is fixed: cwd, HOME and hostile environment variables change nothing.
    other = os.path.join(work, "other-cwd")
    make_dir(other)
    env = {"PATH": "", "HOME": other, "NOKO_CATALOG_CONFIG": "/nonexistent", "NOKO_SERVICE_ROOT": "/nonexistent"}
    p = subprocess.run([str(binary), *disc_args(None, "reader")], capture_output=True, env=env, cwd=other, timeout=TIMEOUT)
    check(p.returncode == 0 and p.stdout.decode() == out, "built-in discovery depends on cwd or environment")
    # Narrowing, widening and exact IDs of the fixed catalog.
    rc, o, _ = cli(binary, disc_args(None, "inspect"))
    check(rc == 0 and json.loads(o)["rows"] == [] and json.loads(o)["scopes"] == ["discover"], "inspect sees no built-in row")
    rc, o, _ = cli(binary, disc_args(None, "reader", ["discover"]))
    check(rc == 0 and json.loads(o)["rows"] == [], "narrowed to discover hides the read rows")
    expect_refusal(binary, disc_args(None, "inspect", ["read"]), "scope_not_granted", "widening scope")
    expect_refusal(binary, disc_args(None, "inspect", id_="noko.document.detect"), "denied", "denied exact ID")
    expect_refusal(binary, disc_args(None, "reader", id_="noko.document.nope"), "unknown_id", "unknown ID")
    rc, o, _ = cli(binary, disc_args(None, "reader", id_="noko.document.detect", exec_only=True))
    check(rc == 0 and [r["id"] for r in json.loads(o)["rows"]] == ["noko.document.detect"], "exact executable ID")
    return origins


# ---------------------------------------------------------------- suites: parity
PARITY = [
    ("reader", None, None, False),
    ("reader", ["discover"], None, False),
    ("reader", ["read"], None, False),
    ("reader", ["discover", "read"], None, False),
    ("reader", None, "acme/action/fetch", False),
    ("reader", None, "localdev/action/note", False),
    ("reader", None, "noko.document.detect", True),
    ("reader", None, "shared/command/list", True),
    ("reader", None, "shared/command/tail", False),
    ("reader", None, "nobody/command/missing", False),
    ("reader", None, None, True),
    ("reader", ["read"], None, True),
    ("inspect", None, None, False),
    ("inspect", None, "localdev/action/note", False),
    ("inspect", None, "acme/action/fetch", False),
    ("inspect", ["read"], None, False),
    ("inspect", ["discover"], None, False),
    ("inspect", None, None, True),
]


def parity_suite(binary, fx, root, bro, tag):
    for profile, scopes, id_, exec_only in PARITY:
        label = f"{tag} {profile} scopes={scopes} id={id_} exec={exec_only}"
        want, code = expect(fx, bro, profile, scopes, id_, exec_only)
        rc, out, err = cli(binary, disc_args(root, profile, scopes, id_, exec_only))
        if want is None:
            check(rc == 1 and out == "" and err == refused(code), f"{label}: CLI wanted refusal {code}, got rc={rc} err={err!r}")
        else:
            check(rc == 0 and err == "", f"{label}: CLI exit {rc} stderr {err!r}")
            check(out == wire(want), f"{label}: CLI bytes differ from the independent expectation")
            same_across("cli " + label, out)
            ids = [r["id"] for r in want["rows"]]
            exe = [r["id"] for r in want["rows"] if r["availability"] == "executable"]
            if rc == 0:
                got = json.loads(out)
                check([r["id"] for r in got["rows"]] == ids, f"{label}: visible IDs")
                check([r["id"] for r in got["rows"] if r["availability"] == "executable"] == exe, f"{label}: executable IDs")
        x = exchange(binary, root, profile, lambda s: s.send(gbody(gdoc(scopes, id_, exec_only))), f"{label}: serve")
        if want is None:
            check(x.status in (200, 400) and no_data(x.body) and '"errors"' in x.body,
                  f"{label}: GraphQL must refuse {code} with errors and no data, got {x.status} {x.body[:120]!r}")
            check(x.code == (0 if x.status == 200 else 1), f"{label}: serve exit {x.code} for status {x.status}")
            continue
        data = data_of(x.body)
        if not check(x.status == 200 and data is not None and "serviceManifest" in data, f"{label}: GraphQL {x.status} {x.body[:200]!r}"):
            continue
        check(x.code == 0, f"{label}: serve exit {x.code}")
        got = norm_gql(data["serviceManifest"])
        check(compact(got) == compact(want), f"{label}: GraphQL differs from the expectation")
        check(rc == 0 and compact(got) == compact(json.loads(out)), f"{label}: GraphQL differs from the CLI")
        same_across("gql " + label, compact(got))
        check(x.body.strip() == compact({"data": {"serviceManifest": data["serviceManifest"]}}),
              f"{label}: GraphQL body is not the plain data object")


def selection_suite(binary, fx, root, bro):
    """Partial selections and literal forms the specification maps to the same Discover input."""
    want, _ = expect(fx, bro, "reader")
    cases = [
        ("revision", "{ serviceManifest { revision } }", {"revision": want["revision"]}),
        ("profile scopes", "{ serviceManifest { profile scopes } }", {"profile": "reader", "scopes": ["discover", "read"]}),
        ("null args", "{ serviceManifest(id: null, scopes: null, executableOnly: null) { revision } }", {"revision": want["revision"]}),
        ("false executable", "{ serviceManifest(executableOnly: false) { revision } }", {"revision": want["revision"]}),
        ("named operation", "query Discover { serviceManifest { revision } }", {"revision": want["revision"]}),
    ]
    for label, doc, expected in cases:
        x = exchange(binary, root, "reader", lambda s, d=doc: s.send(gbody(d)), f"selection {label}")
        data = data_of(x.body)
        check(x.status == 200 and data == {"serviceManifest": expected}, f"selection {label}: {x.status} {x.body[:160]!r}")
    # Variables reach the same checks as literals.
    q = "query($s: [ServiceScope!]) { serviceManifest(scopes: $s) { scopes } }"
    x = exchange(binary, root, "reader", lambda s: s.send(gbody(q, variables={"s": ["read"]})), "variable scopes")
    check(x.status == 200 and data_of(x.body) == {"serviceManifest": {"scopes": ["read"]}}, f"variable scopes: {x.body[:160]!r}")
    q = "query($i: String) { serviceManifest(id: $i) { rows { id } } }"
    x = exchange(binary, root, "reader", lambda s: s.send(gbody(q, variables={"i": "noko.document.detect"})), "variable id")
    check(x.status == 200 and data_of(x.body) == {"serviceManifest": {"rows": [{"id": "noko.document.detect"}]}}, f"variable id: {x.body[:160]!r}")
    for label, variables in (("number for a string", {"i": 5}), ("list for a string", {"i": ["a"]}), ("object for a string", {"i": {"a": 1}})):
        x = exchange(binary, root, "reader", lambda s, v=variables: s.send(gbody(q, variables=v)), f"bad variable {label}")
        check(no_data(x.body) and x.status in (200, 400) and x.code == (0 if x.status == 200 else 1), f"bad variable {label}: {x.status} {x.body[:160]!r}")
    q = "query($s: [ServiceScope!]) { serviceManifest(scopes: $s) { scopes } }"
    for label, variables in (("unknown scope", {"s": ["write"]}), ("repeated scope", {"s": ["read", "read"]}), ("empty list", {"s": []}), ("number", {"s": 5})):
        x = exchange(binary, root, "reader", lambda s, v=variables: s.send(gbody(q, variables=v)), f"bad scope variable {label}")
        check(no_data(x.body), f"bad scope variable {label}: data returned {x.body[:160]!r}")


# ---------------------------------------------------------------- suites: channel
def channel_suite(binary, root, tag):
    Q = "{ serviceManifest { revision profile scopes } }"
    QB = gbody(Q)  # the JSON request body carrying Q
    # A good request: exactly one announcement line, a 200 and exit 0.
    x = exchange(binary, root, "reader", lambda s: s.send(QB), f"{tag} good")
    d = data_of(x.body)
    check(x.status == 200 and d and d["serviceManifest"]["profile"] == "reader" and d["serviceManifest"]["scopes"] == ["discover", "read"],
          f"{tag} good: {x.status} {x.body[:160]!r}")
    check(x.code == 0, f"{tag} good: exit {x.code}")
    check(re.fullmatch(r"http://127\.0\.0\.1:[0-9]{1,5}/graphql\n", x.srv.line) is not None, f"{tag}: announcement {x.srv.line!r}")
    # The exact bound Origin is allowed, as is its absence.
    x = exchange(binary, root, "reader", lambda s: s.send(QB, s.headers(QB.encode()) + [("Origin", f"http://127.0.0.1:{s.port}")]), f"{tag} origin")
    check(x.status == 200 and data_of(x.body) is not None and x.code == 0, f"{tag} exact Origin: {x.status}")
    x = exchange(binary, root, "reader", lambda s: s.send(QB, s.headers(QB.encode()) + [("X-Profile", "reader"), ("X-Scopes", "read")]), f"{tag} extra")
    check(x.status == 200, f"{tag} unknown headers are inert")
    # Authentication, Host and Origin admission and header framing. status, exit 1 and no data.
    def swap(headers, name, value):
        return [(k, value if k.lower() == name.lower() else v) for k, v in headers]

    def drop(headers, name):
        return [(k, v) for k, v in headers if k.lower() != name.lower()]

    cases = [
        ("no authorization", lambda s, h: drop(h, "Authorization"), 401),
        ("wrong token", lambda s, h: swap(h, "Authorization", "Bearer " + ("0" if s.token[0] != "0" else "1") + s.token[1:]), 401),
        ("short token", lambda s, h: swap(h, "Authorization", "Bearer " + s.token[:-1]), 401),
        ("long token", lambda s, h: swap(h, "Authorization", "Bearer " + s.token + "0"), 401),
        ("token without scheme", lambda s, h: swap(h, "Authorization", s.token), 401),
        ("lowercase scheme", lambda s, h: swap(h, "Authorization", "bearer " + s.token), 401),
        ("basic scheme", lambda s, h: swap(h, "Authorization", "Basic " + s.token), 401),
        ("duplicate authorization", lambda s, h: h + [("Authorization", f"Bearer {s.token}")], 401),
        ("duplicate authorization other case", lambda s, h: h + [("authorization", f"Bearer {s.token}")], 401),
        ("host localhost", lambda s, h: swap(h, "Host", f"localhost:{s.port}"), 401),
        ("host without port", lambda s, h: swap(h, "Host", "127.0.0.1"), 401),
        ("host other port", lambda s, h: swap(h, "Host", f"127.0.0.1:{s.port % 60000 + 1}"), 401),
        ("host ipv6", lambda s, h: swap(h, "Host", f"[::1]:{s.port}"), 401),
        ("host foreign", lambda s, h: swap(h, "Host", "evil.example"), 401),
        ("duplicate host", lambda s, h: h + [("Host", f"127.0.0.1:{s.port}")], 400),
        ("foreign origin", lambda s, h: h + [("Origin", "http://evil.example")], 401),
        ("null origin", lambda s, h: h + [("Origin", "null")], 401),
        ("localhost origin", lambda s, h: h + [("Origin", f"http://localhost:{s.port}")], 401),
        ("https origin", lambda s, h: h + [("Origin", f"https://127.0.0.1:{s.port}")], 401),
        ("origin with slash", lambda s, h: h + [("Origin", f"http://127.0.0.1:{s.port}/")], 401),
        ("other port origin", lambda s, h: h + [("Origin", f"http://127.0.0.1:{s.port % 60000 + 1}")], 401),
        ("empty origin", lambda s, h: h + [("Origin", "")], 401),
        ("duplicate origin", lambda s, h: h + [("Origin", f"http://127.0.0.1:{s.port}")] * 2, 401),
        ("no content type", lambda s, h: drop(h, "Content-Type"), 415),
        ("text content type", lambda s, h: swap(h, "Content-Type", "text/plain"), 415),
        ("chunked", lambda s, h: h + [("Transfer-Encoding", "chunked")], 400),
        ("expect", lambda s, h: h + [("Expect", "100-continue")], 400),
        ("duplicate length", lambda s, h: h + [("Content-Length", h[2][1])], 400),
        ("bad length", lambda s, h: swap(h, "Content-Length", "1x"), 400),
        ("no length", lambda s, h: drop(h, "Content-Length"), 400),
    ]
    for label, mutate, status in cases:
        def send(s, m=mutate):
            return s.send(QB, m(s, s.headers(QB.encode())))
        x = exchange(binary, root, "reader", send, f"{tag} {label}")
        check(x.status == status, f"{tag} {label}: status {x.status}, wanted {status}")
        check(x.code == 1, f"{tag} {label}: exit {x.code}, wanted 1")
        check(no_data(x.body) and "reader" not in x.body, f"{tag} {label}: the refusal carries data {x.body[:120]!r}")
    # Duplicate channel headers are refused before the body is decoded.
    x = exchange(binary, root, "reader", lambda s: s.send("not json", s.headers(b"not json") + [("Authorization", f"Bearer {s.token}")]), f"{tag} duplicate then garbage")
    check(x.status == 401 and x.code == 1, f"{tag} duplicate before decoding: {x.status}")
    # Request line.
    for label, line, status in (("wrong path", "POST /other HTTP/1.1", 404), ("slash path", "POST / HTTP/1.1", 404),
                                ("trailing slash", "POST /graphql/ HTTP/1.1", 404), ("get", "GET /graphql HTTP/1.1", 405),
                                ("put", "PUT /graphql HTTP/1.1", 405), ("delete", "DELETE /graphql HTTP/1.1", 405)):
        x = exchange(binary, root, "reader", lambda s, ln=line: s.send(QB, line=ln), f"{tag} {label}")
        check(x.status == status and x.code == 1 and no_data(x.body), f"{tag} {label}: {x.status} exit {x.code}")
    # Body bounds: exactly 16 KiB is read, one over is refused with 413 and no data.
    def padded(n):
        body = ('{"query":"{ serviceManifest { revision } }"' + " " * 4096).encode()
        body = body.ljust(n - 1, b" ") + b"}"
        assert len(body) == n
        return body
    x = exchange(binary, root, "reader", lambda s: s.send(padded(MAX_BODY)), f"{tag} body at bound")
    check(x.status == 200 and data_of(x.body) is not None, f"{tag} body of {MAX_BODY} bytes: {x.status} {x.body[:120]!r}")
    x = exchange(binary, root, "reader", lambda s: s.send(padded(MAX_BODY + 1)), f"{tag} body one over")
    check(x.status == 413 and x.code == 1 and no_data(x.body), f"{tag} body of {MAX_BODY + 1} bytes: {x.status}")
    # Envelope shapes and overrides.
    envelopes = [
        ("batch", "[" + gbody(Q) + "]", {400}),
        ("empty object", "{}", {400}),
        ("empty body", "", {400}),
        ("not json", "not json", {400}),
        ("missing query", '{"variables":{}}', {400}),
        ("number query", '{"query":5}', {400}),
        ("null query", '{"query":null}', {400}),
        ("duplicate query", '{"query":"{ serviceManifest { revision } }","query":"{ serviceManifest { profile } }"}', {400}),
        ("truncated", '{"query":"{ serviceManifest { revision } }"', {400}),
        ("trailing bytes", gbody(Q) + "x", {400}),
    ]
    for label, body, statuses in envelopes:
        x = exchange(binary, root, "reader", lambda s, b=body: s.send(b), f"{tag} envelope {label}")
        check(x.status in statuses and no_data(x.body) and x.code == 1, f"{tag} envelope {label}: {x.status} {x.body[:100]!r}")
    docs = [
        ("mutation", "mutation { serviceManifest { revision } }"),
        ("subscription", "subscription { serviceManifest { revision } }"),
        ("alias", "{ a: serviceManifest { revision } }"),
        ("field alias", "{ serviceManifest { r: revision } }"),
        ("fragment spread", "{ serviceManifest { ...F } } fragment F on ServiceManifest { revision }"),
        ("inline fragment", "{ serviceManifest { ... on ServiceManifest { revision } } }"),
        ("directive", "{ serviceManifest @include(if: true) { revision } }"),
        ("field directive", "{ serviceManifest { revision @skip(if: false) } }"),
        ("duplicate selection", "{ serviceManifest { revision revision } }"),
        ("duplicate root", "{ serviceManifest { revision } serviceManifest { profile } }"),
        ("second root", "{ serviceManifest { revision } other { x } }"),
        ("two operations", "query A { serviceManifest { revision } } query B { serviceManifest { profile } }"),
        ("introspection", "{ __schema { types { name } } }"),
        ("unknown field", "{ serviceManifest { revision nonsense } }"),
        ("no selection", "{ serviceManifest }"),
        ("scalar selection", "{ serviceManifest { revision { x } } }"),
        ("profile override", '{ serviceManifest(profile: "reader") { revision } }'),
        ("path override", '{ serviceManifest(path: "/") { revision } }'),
        ("root override", '{ serviceManifest(root: "/") { revision } }'),
        ("grant override", "{ serviceManifest(grants: [read]) { revision } }"),
        ("principal override", '{ serviceManifest(principal: "admin") { revision } }'),
        ("origin override", '{ serviceManifest(origin: "x") { revision } }'),
        ("pin override", '{ serviceManifest(pin: "x") { revision } }'),
        ("unknown scope", "{ serviceManifest(scopes: [write]) { revision } }"),
        ("empty scopes", "{ serviceManifest(scopes: []) { revision } }"),
        ("repeated scope", "{ serviceManifest(scopes: [read, read]) { revision } }"),
        ("empty id", '{ serviceManifest(id: "") { revision } }'),
        ("long id", '{ serviceManifest(id: "' + "a" * 257 + '") { revision } }'),
        ("number id", "{ serviceManifest(id: 5) { revision } }"),
        ("string flag", '{ serviceManifest(executableOnly: "true") { revision } }'),
        ("int flag", "{ serviceManifest(executableOnly: 1) { revision } }"),
        ("unclosed", "{ serviceManifest { revision }"),
        ("unknown id", '{ serviceManifest(id: "nobody/command/missing") { revision } }'),
    ]
    for label, doc in docs:
        x = exchange(binary, root, "reader", lambda s, d=doc: s.send(gbody(d)), f"{tag} document {label}")
        check(x.status in (200, 400) and no_data(x.body) and '"errors"' in x.body, f"{tag} document {label}: {x.status} {x.body[:120]!r}")
        check(x.code == (0 if x.status == 200 else 1), f"{tag} document {label}: exit {x.code} for status {x.status}")
    # The principal and the profile are never read from a request.
    x = exchange(binary, root, "inspect", lambda s: s.send(gbody("{ serviceManifest { profile scopes rows { id } } }", principal="admin", profile="reader", scopes=["read"])), f"{tag} forged body")
    d = data_of(x.body)
    check(d is None or (d["serviceManifest"]["profile"] == "inspect" and d["serviceManifest"]["scopes"] == ["discover"]
                        and [r["id"] for r in d["serviceManifest"]["rows"]] == ["localdev/action/note"]), f"{tag} forged envelope escalated: {x.body[:200]!r}")
    x = exchange(binary, root, "inspect", lambda s: s.send(gbody("{ serviceManifest { rows { id } } }"), s.headers(gbody("{ serviceManifest { rows { id } } }").encode()) + [("X-Profile", "reader"), ("X-Scopes", "read"), ("X-Principal", "admin")]), f"{tag} forged headers")
    check(x.status == 200 and data_of(x.body) == {"serviceManifest": {"rows": [{"id": "localdev/action/note"}]}}, f"{tag} forged headers escalated: {x.body[:200]!r}")
    # Hidden rows stay hidden and are not selectable on an inspect channel.
    for id_ in ("acme/action/fetch", "noko.document.detect", "shared/command/list"):
        x = exchange(binary, root, "inspect", lambda s, i=id_: s.send(gbody(gdoc(None, i))), f"{tag} inspect id {id_}")
        check(no_data(x.body) and '"errors"' in x.body, f"{tag} inspect selects {id_}: {x.body[:120]!r}")
    # Token framing on stdin: exactly 64 lowercase hex and one LF, then EOF.
    good = new_token()
    framings = [
        ("empty", b""), ("only LF", b"\n"), ("63 chars", good[:63].encode() + b"\n"), ("65 chars", (good + "0").encode() + b"\n"),
        ("no LF", good.encode()), ("CRLF", good.encode() + b"\r\n"), ("two LF", good.encode() + b"\n\n"),
        ("uppercase", ("A" * 64).encode() + b"\n"), ("non hex", ("g" * 64).encode() + b"\n"),
        ("trailing bytes", good.encode() + b"\nx"), ("leading space", b" " + good.encode() + b"\n"),
    ]
    for label, data in framings:
        expect_refusal(binary, serve_args(root, "reader"), "secret", f"{tag} stdin {label}", stdin=data)


def lifetime_suite(binary, root, tag):
    # A disconnect before any byte ends the host with exit 1 and releases the port.
    srv = Server(binary, root, "reader")
    try:
        if check(srv.port is not None, f"{tag} disconnect: no announcement {srv.line!r}"):
            socket.create_connection(("127.0.0.1", srv.port), timeout=5).close()
            code, out, err = srv.finish(EXCHANGE_TIMEOUT)
            check(code == 1 and out == "" and err == "", f"{tag} disconnect: exit {code} out {out!r} err {err!r}")
            try:
                socket.create_connection(("127.0.0.1", srv.port), timeout=2).close()
                check(False, f"{tag} disconnect: the listener is still open")
            except OSError:
                pass
    finally:
        srv.close()
    # A stalled request ends within the lifetime plus its backstop.
    srv = Server(binary, root, "reader")
    try:
        if check(srv.port is not None, f"{tag} stall: no announcement"):
            s = socket.create_connection(("127.0.0.1", srv.port), timeout=5)
            try:
                s.sendall(b"POST /graphql HTTP/1.1\r\nHost: 127.0.0.1:" + str(srv.port).encode() + b"\r\n")
                t0 = time.monotonic()
                code, out, err = srv.finish(LIFETIME_SECONDS + LIFETIME_SLACK + 5)
                took = time.monotonic() - t0
            finally:
                s.close()
            check(code in (1, 124), f"{tag} stall: exit {code}")
            check(took <= LIFETIME_SECONDS + LIFETIME_SLACK, f"{tag} stall: lasted {took:.1f}s")
    finally:
        srv.close()
    # No connection at all: the five second lifetime ends the host with 124.
    srv = Server(binary, root, "reader")
    try:
        if check(srv.port is not None, f"{tag} idle: no announcement"):
            t0 = time.monotonic()
            code, out, err = srv.finish(LIFETIME_SECONDS + LIFETIME_SLACK + 5)
            took = time.monotonic() - t0
            check(code == 124, f"{tag} idle: exit {code}, wanted 124")
            check(LIFETIME_SECONDS - 1 <= took <= LIFETIME_SECONDS + LIFETIME_SLACK, f"{tag} idle: lived {took:.1f}s")
            check(out == "", f"{tag} idle: stdout {out!r}")
    finally:
        srv.close()


# ---------------------------------------------------------------- suites: edits
def edit_same_size(path, old, new):
    with open(path, "rb") as f:
        data = f.read()
    assert old in data and len(old) == len(new)
    with open(path, "r+b") as f:  # in place: same file, same size, same mode
        f.write(data.replace(old, new, 1))


def reader_doc(binary, root):
    rc, out, err = cli(binary, disc_args(root, "reader"))
    return rc, out, err


def edit_suite(binary, work, bro, tag):
    """Select, edit, recheck. The model predicts exactly which digests move."""
    def fresh(name, mutate=None):
        fx = base_fx()
        if mutate:
            mutate(fx)
        return fx, fx.render(os.path.join(work, f"{tag}-{name}"))

    base, root = fresh("base")
    before = expect(base, bro, "reader")[0]
    rc, out, _ = reader_doc(binary, root)
    check(rc == 0 and out == wire(before), f"{tag} edit base differs")
    # 1. Same size change of the shared child with the old pins: refused as pin mismatch.
    edit_same_size(os.path.join(root, "shared", "bin", "list"), b"# rev A", b"# rev B")
    expect_refusal(binary, disc_args(root, "reader"), "compile", f"{tag} stale pin after a same size child edit")
    expect_refusal(binary, serve_args(root, "reader"), "compile", f"{tag} serve on a stale pin", stdin=new_token().encode() + b"\n")
    # The same bytes repinned from the model move the shared digest, both parents and the revision.
    fx2, root2 = fresh("child", lambda f: f.entry_data.__setitem__(("shared", "bin/list"), default_script("shared", "bin/list").replace(b"rev A", b"rev B")))
    after = expect(fx2, bro, "reader")[0]
    rc, out, _ = reader_doc(binary, root2)
    check(rc == 0 and out == wire(after), f"{tag} repinned child edit differs from the model")
    check(after["revision"] != before["revision"], f"{tag} revision did not move for a child edit")
    moved = {r["id"] for r, o in zip(after["rows"], before["rows"]) if r["originDigest"] != o["originDigest"] or r["digest"] != o["digest"]}
    check(moved == {"acme/action/fetch", "localdev/action/note", "shared/command/list", "shared/command/tail"},
          f"{tag} a shared child edit must move both parents and the child, moved {sorted(moved)}")
    check([r for r in after["rows"] if r["id"].startswith("noko.")] == [r for r in before["rows"] if r["id"].startswith("noko.")],
          f"{tag} a source edit moved a shipped row")
    # 2. Only the local entrypoint, same size. The local source carries no pin.
    fx3, root3 = fresh("entry", lambda f: f.entry_data.__setitem__(("local", "bin/note"), default_script("local", "bin/note").replace(b"rev A", b"rev B")))
    after = expect(fx3, bro, "reader")[0]
    rc, out, _ = reader_doc(binary, root3)
    check(rc == 0 and out == wire(after) and after["revision"] != before["revision"], f"{tag} local entrypoint edit")
    moved = {r["id"] for r, o in zip(after["rows"], before["rows"]) if r["digest"] != o["digest"]}
    check(moved == {"localdev/action/note"}, f"{tag} a local entrypoint edit moved {sorted(moved)}")
    # 3. Contract. Unpinned it is refused, repinned it changes the row.
    def contract(f):
        f.get("shared").ops[0].output = "list_result_v2"
    fx4, root4 = fresh("contract", contract)
    after = expect(fx4, bro, "reader")[0]
    rc, out, _ = reader_doc(binary, root4)
    check(rc == 0 and out == wire(after), f"{tag} contract edit")
    pins = os.path.join(root4, "host-pins.json")
    with open(os.path.join(root, "host-pins.json"), "rb") as f:
        write_file(pins, f.read())
    expect_refusal(binary, disc_args(root4, "reader"), "compile", f"{tag} contract edit with the old pins")
    # 4. Edge: the local parent stops sharing the child.
    fx5, root5 = fresh("edge", lambda f: f.get("local").children.clear())
    after = expect(fx5, bro, "reader")[0]
    rc, out, _ = reader_doc(binary, root5)
    check(rc == 0 and out == wire(after) and after["revision"] != before["revision"], f"{tag} edge edit")
    # 5. Origin: the local identity changes the qualified ID.
    fx6, root6 = fresh("origin", lambda f: setattr(f.get("local"), "id", "localdev2"))
    after = expect(fx6, bro, "reader")[0]
    rc, out, _ = reader_doc(binary, root6)
    check(rc == 0 and out == wire(after) and "localdev2/action/note" in out and "localdev/action/note" not in out, f"{tag} origin edit")
    # 6. Grants: the local action now needs read, so an inspect channel loses it.
    fx7, root7 = fresh("grant", lambda f: setattr(f.get("local").ops[0], "scopes", ("read",)))
    for profile in ("inspect", "reader"):
        after, _ = expect(fx7, bro, profile)
        rc, out, _ = cli(binary, disc_args(root7, profile))
        check(rc == 0 and out == wire(after), f"{tag} grant edit {profile}")
    check(expect(fx7, bro, "inspect")[0]["rows"] == [], f"{tag} the model must hide the changed row")
    expect_refusal(binary, disc_args(root7, "inspect", id_="localdev/action/note"), "denied", f"{tag} grant edit direct selection")
    # 7. A running host answers from its snapshot and never reopens the edited name.
    fx8, root8 = fresh("snapshot")
    want = expect(fx8, bro, "reader")[0]
    def edit_then_ask(s):
        edit_same_size(os.path.join(root8, "shared", "bin", "list"), b"# rev A", b"# rev B")
        return s.send(gbody(gdoc()))
    x = exchange(binary, root8, "reader", edit_then_ask, f"{tag} edit under a running host")
    d = data_of(x.body)
    check(x.status == 200 and d and compact(norm_gql(d["serviceManifest"])) == compact(want), f"{tag} the running host did not keep its snapshot")
    expect_refusal(binary, disc_args(root8, "reader"), "compile", f"{tag} discovery after the edit under a host")


# ---------------------------------------------------------------- suites: source cases
@dataclass
class Case:
    name: str
    code: object                   # None for a positive case, else the refusal code
    fx: object = None              # callable returning an Fx, default base_fx
    post: object = None            # callable(root) applied after rendering
    expect_doc: bool = True        # positive cases compare the whole document


def idx_edit(fn):
    def post(root):
        p = os.path.join(root, "index.json")
        d = json.load(open(p))
        fn(d)
        write_file(p, compact(d).encode())
    return post


def pins_edit(fn):
    def post(root):
        p = os.path.join(root, "host-pins.json")
        d = json.load(open(p))
        fn(d)
        write_file(p, compact(d).encode())
    return post


def put(rel, data, mode=0o600):
    def post(root):
        write_file(os.path.join(root, rel), data, mode)
    return post


def rewrite_file(rel, fn):
    def post(root):
        p = os.path.join(root, rel)
        with open(p, "rb") as f:
            data = f.read()
        write_file(p, fn(data))
    return post


def append_file(rel, extra):
    return rewrite_file(rel, lambda d: d + extra)


def pad_file(rel, size):
    return rewrite_file(rel, lambda d: d.ljust(size, b" "))


def prepend_after_header(rel, extra):
    """Put `extra` right after the id and version lines of a manifest."""
    return rewrite_file(rel, lambda d: d.replace(b'version = "2.0.1"\n', b'version = "2.0.1"\n' + extra, 1))


def seq(*posts):
    def post(root):
        for p in posts:
            p(root)
    return post


def shared_manifest_edit(old, new, count=1):
    def post(root):
        p = os.path.join(root, "shared", "noko-plugin.toml")
        text = open(p).read()
        assert old in text, f"fixture text {old!r} missing"
        write_file(p, text.replace(old, new, count).encode())
    return post


def mutate_fx(fn):
    def make():
        fx = base_fx()
        fn(fx)
        return fx
    return make


def pad_to(data, n, filler=b"#"):
    k = n - len(data)
    assert k >= 2
    return data + filler + b"p" * (k - 2) + b"\n"


def many_sources(children, local_kids, extra_edges):
    pkg = Src("pkg", "package", "acme", "1.2.0", [f"c{i:02d}" for i in range(1, children + 1)])
    local = Src("local", "local", "localdev", "0.1.0", [f"c{i:02d}" for i in range(1, local_kids + 1)])
    cs = [Src(f"c{i:02d}", "package", f"c{i:02d}", "1.0.0") for i in range(1, children + 1)]
    for i in range(extra_edges):
        cs[0].children.append(f"c{i + 2:02d}")
    return Fx([pkg, local, *cs])


def chain(m):
    pkg = Src("pkg", "package", "acme", "1.2.0", ["c1"])
    local = Src("local", "local", "localdev", "0.1.0", ["c1"])
    cs = [Src(f"c{i}", "package", f"c{i}", "1.0.0", [f"c{i + 1}"] if i < m else []) for i in range(1, m + 1)]
    return Fx([pkg, local, *cs])


def ops_fx(total):
    """A catalog with `total` external operations: the fetch and note actions plus the rest in the shared child."""
    fx = base_fx()
    fx.get("shared").ops = [Op("action", f"op-{i:03d}", "bin/list", ("read",)) for i in range(total - 2)]
    return fx


def flags_fx(n):
    fx = base_fx()
    fx.get("shared").ops[0].flags = [(f"f{i:02d}", i % 2 == 0, None) for i in range(n)]
    return fx


def aliases_fx(n):
    fx = base_fx()
    fx.get("shared").ops[0].aliases = tuple(f"a{i:02d}" for i in range(n))
    return fx


def args_fx(n):
    fx = base_fx()
    fx.get("shared").ops[0].args = tuple(f"--a{i}" for i in range(n))
    return fx


def big_fx(extra):
    fx = base_fx()
    fx.entry_data[("shared", "bin/list")] = b"\0"
    fixed = fx.total_bytes() - 1
    fx.entry_data[("shared", "bin/list")] = b"z" * (MAX_TOTAL - fixed + extra)
    return fx


def decorated(fx):
    s = fx.get("shared")
    text = toml_text(s).replace('scopes = ["read"]', 'scopes = ["read"]   # grants').replace("\n", "\r\n")
    fx.manifest_raw["shared"] = b"# decorated\r\n" + text.encode()


def padded_manifest(fx):
    fx.manifest_raw["shared"] = pad_to(toml_text(fx.get("shared")).encode(), MAX_DOC)


def over_manifest(fx):
    fx.manifest_raw["shared"] = pad_to(toml_text(fx.get("shared")).encode(), MAX_DOC + 1)


def zero_pins(fn):
    def make():
        fx = base_fx()
        fn(fx)
        fx.pins_mode = "zero"
        return fx
    return make


def source_cases():
    B = toml_text(base_fx().get("shared"))
    cs = []

    def add(name, code, fx=None, post=None, expect_doc=True):
        cs.append(Case(name, code, fx, post, expect_doc))

    def toml(name, old, new, count=1):
        assert old in B, f"fixture text {old!r} missing"
        add("toml " + name, "source", post=shared_manifest_edit(old, new, count))

    # positive boundaries and spellings
    add("positive decorated manifest", None, mutate_fx(decorated))
    add("positive cross kind same name", None, mutate_fx(lambda f: f.get("local").ops.append(Op("command", "fetch", "bin/fetch2", ("discover",)))))
    add("positive manifest of exactly 64 KiB", None, mutate_fx(padded_manifest))
    add("positive index of exactly 64 KiB", None, post=pad_file("index.json", MAX_DOC))
    add("positive 32 sources", None, lambda: many_sources(MAX_SOURCES - 2, 3, 0))
    add("positive 64 edges", None, lambda: many_sources(30, 30, 4))
    add("positive depth 8", None, lambda: chain(MAX_DEPTH))
    add("positive 126 operations", None, lambda: ops_fx(MAX_OPERATIONS - BUILTINS))
    add("positive 64 flags", None, lambda: flags_fx(MAX_LIST))
    add("positive 64 aliases", None, lambda: aliases_fx(MAX_LIST))
    add("positive 64 argv entries", None, lambda: args_fx(MAX_LIST))
    add("positive exactly 4 MiB", None, lambda: big_fx(0))
    # one over every bound
    add("one over manifest", "source", mutate_fx(over_manifest))
    add("one over index", "source", post=pad_file("index.json", MAX_DOC + 1))
    add("one over pins", "source", post=pad_file("host-pins.json", MAX_DOC + 1))
    add("one over 32 sources", "source", lambda: many_sources(MAX_SOURCES - 1, 3, 0))
    add("one over 64 edges", "source", lambda: many_sources(30, 30, 5))
    add("one over depth 8", "compile", lambda: chain(MAX_DEPTH + 1))
    add("one over 126 operations", "source", lambda: ops_fx(MAX_OPERATIONS - BUILTINS + 1))
    add("one over 64 flags", "source", lambda: flags_fx(MAX_LIST + 1))
    add("one over 64 aliases", "source", lambda: aliases_fx(MAX_LIST + 1))
    add("one over 64 argv entries", "source", lambda: args_fx(MAX_LIST + 1))
    add("one over 64 children", "source", post=idx_edit(lambda d: d["sources"][0].update(children=["shared"] * (MAX_LIST + 1))))
    add("one over 4 MiB", "source", lambda: big_fx(1))
    # strict manifest subset
    toml("unsupported section", B, B + '\n[package]\nname = "x"\n')
    toml("unsupported array section", B, B + '\n[[hooks]]\nname = "x"\n')
    toml("unsupported nested table", B, B + "\n[commands.env]\n")
    toml("unknown op key", "timeout_seconds = 120", "timeout_seconds = 120\nretries = 3")
    toml("unknown flag key", "takes_value = false", 'takes_value = false\ndescription = "x"')
    toml("dotted key", "timeout_seconds = 120", "timeout.seconds = 120")
    toml("inline table", "timeout_seconds = 120", 'env = { a = "b" }')
    toml("multi line array", 'scopes = ["read"]', 'scopes = [\n"read"]')
    toml("missing id", 'id = "shared"\n', "")
    toml("missing version", 'version = "2.0.1"\n', "")
    toml("duplicate id", 'id = "shared"\n', 'id = "shared"\nid = "shared"\n')
    for bad in ("2.0", "02.0.1", "2.0.1-", "v2.0.1", "2.0.1+", "2.0.1-01", "2.0.1 ", "2.0.1.1", "2.0.-1", "x.y.z"):
        toml(f"version {bad!r}", 'version = "2.0.1"', f'version = "{bad}"')
    toml("integer version", 'version = "2.0.1"', "version = 2")
    for bad in ("../bin/list", "/bin/list", "bin//list", "bin/./list", "bin\\list", "bin/li st", "", "bin/missing", "bin/../bin/list"):
        toml(f"entrypoint {bad!r}", 'entrypoint = "bin/list"', f'entrypoint = "{bad}"')
    toml("flag without takes_value", "takes_value = false\n", "")
    toml("flag takes_value string", "takes_value = false", 'takes_value = "false"')
    toml("flag repeatable string", "repeatable = true", 'repeatable = "true"')
    toml("flag repeatable integer", "repeatable = true", "repeatable = 1")
    toml("flag uppercase name", 'name = "verbose"', 'name = "Verbose"')
    toml("flag duplicate key", 'name = "verbose"', 'name = "verbose"\nname = "verbose"')
    toml("duplicate flag names", "repeatable = true\n", 'repeatable = true\n[[commands.flags]]\nname = "verbose"\ntakes_value = true\n')
    toml("mixed empty and named tables", "repeatable = true\n", "repeatable = true\n[[commands.flags]]\n")
    toml("empty table before a named table", "[[commands.flags]]\nname = \"verbose\"", "[[commands.flags]]\n[[commands.flags]]\nname = \"verbose\"")
    toml("two empty flag tables", B, B + "[[commands.flags]]\n")  # the tail command already ends in one empty table
    add("toml flag table under an action", "source", post=append_file("pkg/noko-plugin.toml", b'[[commands.flags]]\nname = "x"\ntakes_value = false\n'))
    add("toml flag table before any command", "source", post=prepend_after_header("shared/noko-plugin.toml", b"[[commands.flags]]\n"))
    toml("duplicate op name", B, B + '\n[[commands]]\nname = "list"\nentrypoint = "bin/list"\nscopes = ["read"]\n')
    toml("alias equals another name", 'name = "list"', 'name = "list"\naliases = ["tail"]')
    toml("alias equals its own name", 'name = "list"', 'name = "list"\naliases = ["list"]')
    toml("duplicate alias", 'name = "list"', 'name = "list"\naliases = ["x1", "x1"]')
    toml("uppercase alias", 'name = "list"', 'name = "list"\naliases = ["Up"]')
    toml("uppercase name", 'name = "list"', 'name = "List"')
    toml("dotted name", 'name = "list"', 'name = "li.st"')
    toml("empty scopes", 'scopes = ["read"]', "scopes = []")
    toml("unknown scope", 'scopes = ["read"]', 'scopes = ["write"]')
    toml("repeated scope", 'scopes = ["read"]', 'scopes = ["read", "read"]')
    toml("scopes as string", 'scopes = ["read"]', 'scopes = "read"')
    toml("missing scopes", 'scopes = ["read"]\n', "")
    toml("missing entrypoint key", 'entrypoint = "bin/list"\n', "")
    toml("missing name", 'name = "list"\n', "", 1)
    for bad in ("0", "86401", '"120"', "-1", "1.5", "01", "1e3", "true"):
        toml(f"timeout {bad}", "timeout_seconds = 120", f"timeout_seconds = {bad}")
    toml("args as string", 'args = ["--fixed", "--token=' + SENTINEL + '"]', 'args = "--fixed"')
    toml("args element not a string", '"--fixed"', "1")
    toml("argv entry over 512 bytes", '"--fixed"', '"' + "a" * 513 + '"')
    toml("workflow duplicate", 'name = "list"', 'name = "list"\nworkflows = ["wf", "wf"]')
    toml("workflow invalid", 'name = "list"', 'name = "list"\nworkflows = ["Bad Name"]')
    for reserved in ("detect", "convert", "session", "kaiba-x", "topic", "events", "worker"):
        toml(f"workflow reserved {reserved}", 'name = "list"', f'name = "list"\nworkflows = ["{reserved}"]')
    add("workflow duplicated across parents", "source", mutate_fx(lambda f: (setattr(f.get("shared").ops[0], "workflows", ("wf",)), setattr(f.get("pkg").ops[0], "workflows", ("wf",)))))
    add("workflow duplicated in one source", "source", mutate_fx(lambda f: (setattr(f.get("shared").ops[0], "workflows", ("wf",)), setattr(f.get("shared").ops[1], "workflows", ("wf",)))))
    add("toml NUL byte", "source", post=append_file("shared/noko-plugin.toml", b"# x\0y\n"))
    add("toml escape byte", "source", post=append_file("shared/noko-plugin.toml", b"# x\x1by\n"))
    add("toml DEL byte", "source", post=append_file("shared/noko-plugin.toml", b"# x\x7fy\n"))
    add("toml non ASCII value", "source", post=rewrite_file("shared/noko-plugin.toml", lambda d: d.replace(b'"--fixed"', "\"--fïxed\"".encode())))
    add("toml empty file", "source", post=put("shared/noko-plugin.toml", b""))
    add("toml missing file", "source", post=lambda r: os.unlink(os.path.join(r, "shared", "noko-plugin.toml")))
    add("manifest identity differs from index id", "source", post=idx_edit(lambda d: d["sources"][2].update(id="other")))
    add("manifest identity differs from index version", "source", post=idx_edit(lambda d: d["sources"][2].update(version="2.0.2")))
    # contracts keyed by kind and name
    add("missing contract", "source", post=idx_edit(lambda d: d["sources"][2]["operations"].pop()))
    add("surplus contract", "source", post=idx_edit(lambda d: d["sources"][2]["operations"].append({"kind": "command", "name": "extra", "input": "a", "output": "b"})))
    add("contract kind swapped", "source", post=idx_edit(lambda d: d["sources"][2]["operations"][0].update(kind="action")))
    add("duplicate contract", "source", post=idx_edit(lambda d: d["sources"][2]["operations"].append(dict(d["sources"][2]["operations"][0]))))
    add("contract without output", "source", post=idx_edit(lambda d: d["sources"][2]["operations"][0].pop("output")))
    add("contract unknown key", "source", post=idx_edit(lambda d: d["sources"][2]["operations"][0].update(default="x")))
    add("contract unknown kind", "source", post=idx_edit(lambda d: d["sources"][2]["operations"][0].update(kind="hook")))
    add("contract type id with space", "source", post=idx_edit(lambda d: d["sources"][2]["operations"][0].update(input="a b")))
    add("contract empty type id", "source", post=idx_edit(lambda d: d["sources"][2]["operations"][0].update(input="")))
    add("contract implicit default", "source", post=idx_edit(lambda d: d["sources"][2].pop("operations")))
    # strict index
    add("index duplicate key", "source", post=put("index.json", b'{"version":1,"version":1,"package_root":"pkg","local_root":"local","sources":[]}'))
    add("index unknown top key", "source", post=idx_edit(lambda d: d.update(extra=1)))
    add("index unknown source key", "source", post=idx_edit(lambda d: d["sources"][0].update(extra="x")))
    add("index nested unknown key", "source", post=idx_edit(lambda d: d["sources"][0].update(operations=[{"kind": "action", "name": "fetch", "input": "a", "output": "b", "x": 1}])))
    add("index version 2", "source", post=idx_edit(lambda d: d.update(version=2)))
    add("index version string", "source", post=idx_edit(lambda d: d.update(version="1")))
    add("index missing sources", "source", post=idx_edit(lambda d: d.pop("sources")))
    add("index missing root", "source", post=idx_edit(lambda d: d.pop("local_root")))
    add("index invalid root name", "source", post=idx_edit(lambda d: d.update(package_root="Pkg")))
    add("index duplicate keys", "source", post=idx_edit(lambda d: d["sources"].append(dict(d["sources"][0]))))
    add("index unknown kind", "source", post=idx_edit(lambda d: d["sources"][0].update(kind="remote")))
    add("index invalid id", "source", post=idx_edit(lambda d: d["sources"][0].update(id="Acme")))
    add("index slash in id", "source", post=idx_edit(lambda d: d["sources"][0].update(id="a/b")))
    add("index invalid version", "source", post=idx_edit(lambda d: d["sources"][0].update(version="1.2")))
    for bad in ("../pkg", "/pkg", "pkg/../pkg", "pkg//x", "pkg\\x", ".", ".."):
        add(f"index unsafe dir {bad!r}", "source", post=idx_edit(lambda d, b=bad: d["sources"][0].update(dir=b)))
    add("index dir names the index", "source", post=idx_edit(lambda d: d["sources"][0].update(dir="index.json")))
    add("index alias of one directory", "source", post=seq(idx_edit(lambda d: d["sources"][1].update(dir="pkg")), pins_edit(lambda d: d["sources"][1].update(dir="pkg"))))
    add("index directories differing by case", "source", post=seq(idx_edit(lambda d: d["sources"][1].update(dir="PKG")), pins_edit(lambda d: d["sources"][1].update(dir="PKG"))))
    for label, raw in (("float", b'{"version":1.0,"package_root":"pkg","local_root":"local","sources":[]}'),
                       ("escape", b'{"version":1,"package_root":"p\\u006bg","local_root":"local","sources":[]}'),
                       ("negative", b'{"version":-1,"package_root":"pkg","local_root":"local","sources":[]}'),
                       ("boolean", b'{"version":true,"package_root":"pkg","local_root":"local","sources":[]}'),
                       ("null", b'{"version":null,"package_root":"pkg","local_root":"local","sources":[]}'),
                       ("trailing junk", b'{"version":1,"package_root":"pkg","local_root":"local","sources":[]}x'),
                       ("trailing comma", b'{"version":1,"package_root":"pkg","local_root":"local","sources":[],}'),
                       ("truncated", b'{"version":1,"package_root":"pkg"'),
                       ("empty", b""),
                       ("array", b"[]"),
                       ("BOM", b'\xef\xbb\xbf{"version":1,"package_root":"pkg","local_root":"local","sources":[]}'),
                       ("too deep", b'{"version":1,"package_root":"pkg","local_root":"local","sources":' + b"[" * 9 + b"]" * 9 + b"}"),
                       ("non ASCII", '{"version":1,"package_root":"pég","local_root":"local","sources":[]}'.encode())):
        add(f"index {label}", "source", post=put("index.json", raw))
    add("index missing", "source", post=lambda r: os.unlink(os.path.join(r, "index.json")))
    # host pin map
    add("pins missing", "source", post=lambda r: os.unlink(os.path.join(r, "host-pins.json")))
    add("pins empty", "source", post=put("host-pins.json", b""))
    add("pins unknown key", "source", post=pins_edit(lambda d: d.update(extra=1)))
    add("pins unknown entry key", "source", post=pins_edit(lambda d: d["sources"][0].update(extra="x")))
    add("pins version 2", "source", post=pins_edit(lambda d: d.update(version=2)))
    add("pins duplicate key", "source", post=pins_edit(lambda d: d["sources"].append(dict(d["sources"][0]))))
    add("pins missing a source", "source", post=pins_edit(lambda d: d["sources"].pop(2)))
    add("pins entry without source", "source", post=pins_edit(lambda d: d["sources"].append({"key": "ghost", "kind": "local", "dir": "ghost"})))
    add("pins foreign directory", "source", post=pins_edit(lambda d: d["sources"][0].update(dir="elsewhere")))
    add("pins foreign kind", "source", post=pins_edit(lambda d: d["sources"][0].update(kind="local")))
    add("pins substituted kind", "source", post=pins_edit(lambda d: d["sources"][1].update(kind="package", id="localdev", version="0.1.0", digest="0" * 64)))
    add("pins local entry with a digest", "source", post=pins_edit(lambda d: d["sources"][1].update(digest="0" * 64)))
    add("pins local entry with an id", "source", post=pins_edit(lambda d: d["sources"][1].update(id="localdev")))
    add("pins package without digest", "source", post=pins_edit(lambda d: d["sources"][0].pop("digest")))
    add("pins package without id", "source", post=pins_edit(lambda d: d["sources"][0].pop("id")))
    add("pins package without version", "source", post=pins_edit(lambda d: d["sources"][0].pop("version")))
    add("pins uppercase digest", "source", post=pins_edit(lambda d: d["sources"][0].update(digest=d["sources"][0]["digest"].upper() if any(c.isalpha() for c in d["sources"][0]["digest"]) else "A" * 64)))
    add("pins short digest", "source", post=pins_edit(lambda d: d["sources"][0].update(digest=d["sources"][0]["digest"][:-1])))
    add("pins non hex digest", "source", post=pins_edit(lambda d: d["sources"][0].update(digest="g" * 64)))
    add("pins bad version", "source", post=pins_edit(lambda d: d["sources"][0].update(version="1.2")))
    add("pins wrong package digest", "compile", post=pins_edit(lambda d: d["sources"][0].update(digest=("0" if d["sources"][0]["digest"][0] != "0" else "1") + d["sources"][0]["digest"][1:])))
    add("pins wrong shared digest", "compile", post=pins_edit(lambda d: d["sources"][2].update(digest=d["sources"][2]["digest"][:-1] + ("0" if d["sources"][2]["digest"][-1] != "0" else "1"))))
    add("pins wrong version", "compile", post=pins_edit(lambda d: d["sources"][2].update(version="2.0.2")))
    add("pins wrong id", "compile", post=pins_edit(lambda d: d["sources"][2].update(id="shared2")))
    add("pins swapped between packages", "compile", post=pins_edit(lambda d: d["sources"][0].update(digest=d["sources"][2]["digest"])))
    # graph
    add("graph cycle", "compile", zero_pins(lambda f: f.get("shared").children.append("pkg")))
    add("graph self edge", "compile", zero_pins(lambda f: f.get("shared").children.append("shared")))
    add("graph missing edge", "compile", zero_pins(lambda f: f.get("shared").children.append("ghost")))
    add("graph unreachable source", "compile", zero_pins(lambda f: f.sources.append(Src("orphan", "package", "orphan", "1.0.0"))))
    add("graph package parent with a local child", "compile", zero_pins(lambda f: f.get("pkg").children.append("local")))
    add("graph local source as package root", "compile", zero_pins(lambda f: setattr(f, "package_root", "local")))
    add("graph package source as local root", "compile", zero_pins(lambda f: setattr(f, "local_root", "pkg")))
    add("graph absent root", "compile", zero_pins(lambda f: setattr(f, "local_root", "ghost")))
    # names and conflicts
    def set_name(key, i, name):
        return mutate_fx(lambda f: setattr(f.get(key).ops[i], "name", name))
    for reserved in ("detect", "convert", "service", "workflow", "document", "session", "kaiba-sync", "topic", "events", "worker"):
        add(f"reserved name {reserved}", "compile", set_name("shared", 0, reserved))
        add(f"reserved alias {reserved}", "compile", mutate_fx(lambda f, r=reserved: setattr(f.get("pkg").ops[0], "aliases", (r,))))
    add("duplicate short name across parents", "compile", mutate_fx(lambda f: setattr(f.get("local").ops[0], "name", "fetch")))
    add("duplicate short name with a shared child", "compile", mutate_fx(lambda f: f.get("pkg").ops.append(Op("command", "list", "bin/l", ("read",)))))
    add("duplicate alias across parents", "compile", mutate_fx(lambda f: (setattr(f.get("local").ops[0], "aliases", ("get",)))))
    add("alias equals a name in another parent", "compile", mutate_fx(lambda f: setattr(f.get("local").ops[0], "aliases", ("fetch",))))
    # filesystem
    def chmod(rel, mode):
        return lambda r: os.chmod(os.path.join(r, rel), mode)
    for mode in (0o660, 0o666, 0o602, 0o620):
        add(f"manifest mode {mode:o}", "source", post=chmod("shared/noko-plugin.toml", mode))
        add(f"entrypoint mode {mode:o}", "source", post=chmod("shared/bin/list", mode))
        add(f"source directory mode {mode | 0o100:o}", "source", post=chmod("shared", mode | 0o100))
        add(f"entrypoint directory mode {mode | 0o100:o}", "source", post=chmod("shared/bin", mode | 0o100))
    add("index mode 666", "source", post=chmod("index.json", 0o666))
    add("pins mode 660", "source", post=chmod("host-pins.json", 0o660))

    def replace_with(rel, make):
        def post(r):
            p = os.path.join(r, rel)
            if os.path.isdir(p) and not os.path.islink(p):
                os.rmdir(p)
            else:
                os.unlink(p)
            make(r, p)
        return post
    add("entrypoint symlink", "source", post=replace_with("shared/bin/list", lambda r, p: os.symlink("tail", p)))
    add("entrypoint symlink outside", "source", post=replace_with("shared/bin/list", lambda r, p: os.symlink("/etc/hosts", p)))
    add("manifest symlink", "source", post=replace_with("pkg/noko-plugin.toml", lambda r, p: os.symlink("../shared/noko-plugin.toml", p)))
    add("index symlink", "source", post=replace_with("index.json", lambda r, p: os.symlink("host-pins.json", p)))
    add("source directory symlink", "source", post=lambda r: (os.rename(os.path.join(r, "shared"), os.path.join(r, "shared.real")), os.symlink("shared.real", os.path.join(r, "shared"))))
    add("entrypoint hard link", "source", post=lambda r: os.link(os.path.join(r, "shared/bin/list"), os.path.join(r, "linked")))
    add("manifest hard link", "source", post=lambda r: os.link(os.path.join(r, "pkg/noko-plugin.toml"), os.path.join(r, "linked")))
    add("entrypoint fifo", "source", post=replace_with("shared/bin/list", lambda r, p: os.mkfifo(p, 0o600)))
    add("entrypoint directory", "source", post=replace_with("shared/bin/list", lambda r, p: os.mkdir(p, 0o700)))
    add("manifest directory", "source", post=replace_with("pkg/noko-plugin.toml", lambda r, p: os.mkdir(p, 0o700)))
    add("entrypoint missing", "source", post=lambda r: os.unlink(os.path.join(r, "shared/bin/list")))
    add("source directory missing", "source", post=lambda r: shutil.rmtree(os.path.join(r, "pkg")))
    return [c for c in cs if c is not None]


def run_source_cases(binaries, work, bro):
    make_dir(work)
    cases = source_cases()
    names = [c.name for c in cases]
    check(len(set(names)) == len(names), "case names are not unique")
    prepared = []
    for i, c in enumerate(cases):
        fx = (c.fx or base_fx)()
        root = os.path.join(work, f"case-{i:03d}")
        try:
            fx.render(root)
            if c.post:
                c.post(root)
        except Exception as e:  # a broken fixture is a test defect, not a product result
            check(False, f"case {c.name}: the fixture could not be built: {e!r}")
            continue
        prepared.append((c, fx, root, tree(root)))
    for binary in binaries:
        for c, fx, root, before in prepared:
            what = f"{os.path.basename(str(binary))} {c.name}"
            if c.code is None:
                want, _ = expect(fx, bro, "reader")
                rc, out, err = cli(binary, disc_args(root, "reader"))
                check(rc == 0 and err == "", f"{what}: exit {rc} stderr {err!r}")
                check(out == wire(want), f"{what}: output differs from the independent model")
                if rc == 0:
                    check(len(json.loads(out)["rows"]) == len(want["rows"]), f"{what}: row count")
            else:
                expect_refusal(binary, disc_args(root, "reader"), c.code, what)
                expect_refusal(binary, serve_args(root, "reader"), c.code, what + " (serve)", stdin=new_token().encode() + b"\n")
            check(tree(root) == before, f"{what}: the fixture changed")
    return prepared


# ---------------------------------------------------------------- suites: private root
def root_suite(binary, work, fx):
    base = os.path.join(work, "root-base")
    fx.render(base)
    token = new_token().encode() + b"\n"
    for mode in (0o770, 0o777, 0o720, 0o702, 0o722):
        d = os.path.join(work, f"root-mode-{mode:o}")
        fx.render(d)
        os.chmod(d, mode)
        expect_refusal(binary, disc_args(d, "reader"), "root", f"root mode {mode:o}")
        expect_refusal(binary, serve_args(d, "reader"), "root", f"root mode {mode:o} (serve)", stdin=token)
        os.chmod(d, 0o700)
    expect_refusal(binary, disc_args(os.path.join(work, "no-such-root"), "reader"), "root", "absent root")
    expect_refusal(binary, serve_args(os.path.join(work, "no-such-root"), "reader"), "root", "absent root (serve)", stdin=token)
    link = os.path.join(work, "root-link")
    os.symlink(base, link)
    expect_refusal(binary, disc_args(link, "reader"), "root", "root symlink")
    expect_refusal(binary, serve_args(link, "reader"), "root", "root symlink (serve)", stdin=token)
    parent = os.path.join(work, "root-link-parent")
    os.symlink(work, parent)
    expect_refusal(binary, disc_args(os.path.join(parent, "root-base"), "reader"), "root", "symlinked parent component")
    plain = os.path.join(work, "root-file")
    write_file(plain, b"x")
    expect_refusal(binary, disc_args(plain, "reader"), "root", "root is a file")
    expect_refusal(binary, disc_args(os.path.join(plain, "x"), "reader"), "root", "below a file")
    # A refused root never binds: stdout stays empty even though a token is supplied.
    rc, out, err = cli(binary, serve_args(os.path.join(work, "no-such-root"), "reader"), stdin=token)
    check(out == "", "a refused root announced a listener")
    # The accepted root still works, and refusals left it unchanged.
    rc, out, _ = cli(binary, disc_args(base, "reader"))
    check(rc == 0, "the private root was refused after the refusal checks")


# ---------------------------------------------------------------- suites: documentcli
def document_suite(binary, work, rows):
    """Advertised bounds and choices must agree with the real documentcli parser. At the bound the parser
    admits the request and the host fails later on the absent root with exit 1, one over it refuses with 2."""
    absent = os.path.join(work, "absent-documents")
    for r in rows:
        verb = r["id"].rsplit(".", 1)[1]
        by = {a["name"]: a for a in r["arguments"]}
        base = ["document", verb, "--authorize-read", "--directory", absent, "--file", "a.txt"]

        def run(*extra, drop_auth=False, argv=None):
            args = list(argv if argv is not None else base)
            if drop_auth:
                args.remove("--authorize-read")
            rc, out, err = cli(binary, args + list(extra))
            return rc
        plain = run()
        check(plain == 1, f"{verb}: a request within every bound must reach the host, exit {plain}")
        check(run(drop_auth=True) == 2, f"{verb}: without authorize-read the parser must refuse")
        check(run("--authorize-read") == 2, f"{verb}: a repeated authorize-read is refused")
        check(run("--policy", "stop") == 1 and run("--policy", "continue") == 1, f"{verb}: policy choices are accepted")
        check(run("--policy", "other") == 2 and run("--policy", "") == 2, f"{verb}: other policy values are refused")
        check(run("--output", "json") == 1 and run("--output", "text") == 2, f"{verb}: output choice")
        check(run(argv=["document", verb, "--authorize-read", "--file", "a.txt"]) == 2, f"{verb}: directory is required")
        check(run(argv=["document", verb, "--authorize-read", "--directory", absent]) == 2, f"{verb}: file is required")
        check(run(argv=["document", verb, "--authorize-read", "--directory", absent, "--directory", absent, "--file", "a.txt"]) == 2, f"{verb}: repeated directory")
        check(run(argv=["document", verb, "--authorize-read", "--directory", "relative", "--file", "a.txt"]) == 2, f"{verb}: relative directory")
        check(run("--file", "a.txt") == 2, f"{verb}: a repeated file name is refused")
        spec = by["file"]
        check(spec["repeatable"] and spec["required"] and spec["min"] == 1, f"{verb}: file contract")
        files = lambda n: [x for i in range(n) for x in ("--file", f"f{i:02d}.txt")]
        prefix = ["document", verb, "--authorize-read", "--directory", absent]
        check(run(argv=prefix + files(spec["max"])) == 1, f"{verb}: {spec['max']} files are admitted")
        check(run(argv=prefix + files(spec["max"] + 1)) == 2, f"{verb}: {spec['max'] + 1} files are refused")
        for opt in ("max-input-kib", "max-output-kib"):
            if opt not in by:
                check(opt == "max-output-kib" and verb == "detect", f"{verb}: the contract lacks {opt}")
                continue
            lo, hi = by[opt]["min"], by[opt]["max"]
            check(run(f"--{opt}", str(lo)) == 1, f"{verb}: {opt} {lo} is admitted")
            check(run(f"--{opt}", str(hi)) == 1, f"{verb}: {opt} {hi} is admitted")
            check(run(f"--{opt}", str(hi + 1)) == 2, f"{verb}: {opt} {hi + 1} is refused")
            check(run(f"--{opt}", str(lo - 1)) == 2, f"{verb}: {opt} {lo - 1} is refused")
            check(run(f"--{opt}", "x") == 2 and run(f"--{opt}", "-1") == 2, f"{verb}: {opt} non numbers are refused")


# ---------------------------------------------------------------- driver
def setup():
    global RUN, CWD, ENV, MARKER
    base = os.environ.get("TMPDIR", "")
    if not base or not os.path.isabs(base) or not os.path.isdir(base):
        sys.exit("TMPDIR must name an absolute directory for the private fixtures")
    os.umask(0o077)
    RUN = tempfile.mkdtemp(prefix="svc-process.", dir=os.path.realpath(base))  # the root opener refuses links
    os.chmod(RUN, 0o700)
    CWD = os.path.join(RUN, "cwd")
    home = os.path.join(RUN, "home")
    tmp = os.path.join(RUN, "tmp")
    marker_dir = os.path.join(RUN, "marker")
    for d in (CWD, home, tmp, marker_dir):
        make_dir(d)
    MARKER = os.path.join(marker_dir, "executed")
    ENV = {"PATH": "/usr/bin:/bin", "HOME": home, "TMPDIR": tmp, "TMP": tmp, "TEMP": tmp}


def scan_streams():
    secrets = [RUN, SENTINEL, MARKER, "#!/bin/sh", "--fixed", "bin/list", "bin/fetch", "bin/note", "bin/tail"]
    secrets += TOKENS
    for text in STREAMS:
        for secret in secrets:
            if secret in text:
                check(False, f"a reply or stream carries {secret[:32]!r}")
                break
        else:
            CHECKED[0] += 1


def verify_untouched(base_trees):
    for path, before in base_trees:
        check(tree(path) == before, f"{os.path.basename(path)}: the fixture changed")
    check(not os.path.exists(MARKER), "an entrypoint was executed")
    for d in (CWD, ENV["HOME"], ENV["TMPDIR"]):
        check(os.listdir(d) == [], f"{os.path.basename(d)} is not empty: {os.listdir(d)[:5]}")


def main():
    binaries = [os.path.abspath(p) for p in sys.argv[1:]]
    if len(binaries) < 1:
        sys.exit("usage: process_check.py DEBUG_BIN SPEED_BIN")
    for b in binaries:
        if not os.access(b, os.X_OK):
            sys.exit(f"missing executable {b}")
    setup()
    keep = False
    try:
        work = os.path.join(RUN, "fixtures")
        make_dir(work)
        fx = base_fx()
        root = fx.render(os.path.join(work, "main"))
        big = ops_fx(MAX_OPERATIONS - BUILTINS)
        big_root = big.render(os.path.join(work, "ops126"))
        trees = [(root, tree(root)), (big_root, tree(big_root))]

        # The shipped origin digests come from the first binary and must hold for every other run.
        bro = None
        first_doc = None
        for i, binary in enumerate(binaries):
            origins = builtin_suite(binary, work)
            if origins is not None and bro is None:
                bro = origins
            rc, out, err = cli(binary, disc_args(root, "reader"))
            if rc == 0 and first_doc is None:
                first_doc = json.loads(out)
            if bro is None and rc == 0:
                bro = learn_origins(binary, json.loads(out))
        if not check(bro is not None, "no shipped origin digests could be learned from any binary"):
            return
        check(learn_origins(binaries[0], first_doc or {"rows": []}) == bro, "shipped origin digests differ between discovery with and without a root")

        for i, binary in enumerate(binaries):
            tag = f"{os.path.basename(binary)}-{i}"
            print(f"== {tag}", flush=True)
            bwork = os.path.join(work, f"run-{i}")  # one scratch tree per binary, so no fixture is reused
            make_dir(bwork)
            argv_suite(binary)
            parity_suite(binary, fx, root, bro, tag)
            selection_suite(binary, fx, root, bro)
            big_want, _ = expect(big, bro, "reader")
            rc, out, err = cli(binary, disc_args(big_root, "reader"))
            check(rc == 0 and out == wire(big_want) and len(big_want["rows"]) == MAX_OPERATIONS, f"{tag}: 128 operation catalog")
            x = exchange(binary, big_root, "reader", lambda s: s.send(gbody(gdoc())), f"{tag}: 128 operation catalog served")
            d = data_of(x.body)
            check(x.status == 200 and d and compact(norm_gql(d["serviceManifest"])) == compact(big_want),
                  f"{tag}: the served 128 operation catalog differs, status {x.status}")
            channel_suite(binary, root, tag)
            edit_suite(binary, bwork, bro, tag)
            root_suite(binary, bwork, fx)
            document_suite(binary, bwork, [r for r in expect(fx, bro, "reader")[0]["rows"] if r["id"].startswith("noko.document.")])
            lifetime_suite(binary, root, tag)
        prepared = run_source_cases(binaries, os.path.join(work, "cases"), bro)
        trees += [(r, t) for _, _, r, t in prepared]
        verify_untouched(trees)
        scan_streams()
        floor = 400 * len(binaries)
        check(CHECKED[0] >= floor, f"only {CHECKED[0]} checks ran, expected at least {floor}")
    finally:
        reap_all()
        keep = bool(FAILURES)
        print(f"{CHECKED[0]} checks, {len(FAILURES)} failures" + (f", scratch {RUN}" if keep else ""), flush=True)
        if not keep:
            shutil.rmtree(RUN, ignore_errors=True)
    if FAILURES:
        sys.exit(1)


if __name__ == "__main__":
    main()
