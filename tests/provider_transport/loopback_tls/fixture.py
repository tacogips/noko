"""Isolated loopback TLS peer for the provider transport tests.

Contract and invocation: see README.md in this directory. Everything here is
synthetic. The peer binds the literal 127.0.0.1 only, serves one named scenario
from a generated throwaway PKI (pki.py), records evidence about each accepted
connection and never prints or stores request payload (only length, SHA-256
and a few synthetic header values). No name resolution, no outbound network,
no trust store access, no user files.

Bounded work: at most MAX_CONNECTIONS served connections and OVERFLOW_SAMPLES
records of refused ones, hard limits on head
and body size, every wait sliced at POLL_S and checked against the stop flag
and the fixture lifetime, and every thread joined (then force-closed and joined
again) by `stop()`. Observation problems fail closed: they are recorded and make
`observations()` / `finish()` raise `ObservationError`.
"""

from __future__ import annotations

import argparse
import dataclasses
import hashlib
import json
import os
import pathlib
import re
import select
import socket
import ssl
import sys
import threading
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from pki import DOMAIN, REDIRECT_DOMAIN, Pki, PkiError  # noqa: E402

LOOPBACK = "127.0.0.1"
POLL_S = 0.02
BACKLOG = 8
MAX_CONNECTIONS = 4
OVERFLOW_SAMPLES = 2  # refused arrivals that keep a record, the rest are only counted
HEAD_LIMIT = 16 * 1024
BODY_LIMIT = 4 * 1024 * 1024
RECV_BYTES = 64 * 1024
LISTEN_RCVBUF = 8 * 1024  # small, so blocked_upload backs up quickly
DEFAULT_LIFETIME_S = 30.0
MAX_LIFETIME_S = 120.0
HANDSHAKE_LIMIT_S = 5.0
REQUEST_LIMIT_S = 10.0
SEND_LIMIT_S = 5.0
CLOSE_NOTIFY_WAIT_S = 0.2
JOIN_S = 2.0
FORCE_JOIN_S = 1.0
MAX_TIMING_S = 30.0
MAX_TRICKLE_BYTES = 4096
MAX_REPLY_CHUNKS = 16
MAX_CHUNK_BYTES = 4096
TRUNCATED_EXTRA_BYTES = 1024
MARK_LABEL = re.compile(r"[a-z0-9_]{1,32}\Z")
REASON_SHAPE = re.compile(r"[A-Z0-9_]{1,64}\Z")

OK_HEAD = (
    b"HTTP/1.1 200 OK\r\n"
    b"Content-Type: text/plain\r\n"
    b"Transfer-Encoding: chunked\r\n"
    b"Connection: close\r\n\r\n"
)
TRICKLE_PREFIX = b"HTTP/1.1 200 OK\r\nX-Trickle: "
TERMINAL_CHUNK = b"0\r\n\r\n"
DEFAULT_REPLY = tuple(b"synthetic-chunk-%d\n" % n for n in (1, 2, 3))


class FixtureError(Exception):
    """Misuse or an unrecoverable fixture fault."""


class ObservationError(FixtureError):
    """Evidence is missing or untrustworthy; the run must be treated as failed."""


class _Halt(Exception):
    """The fixture was stopped or ran out of lifetime."""


# name -> (leaf certificate, behaviour)
SCENARIOS = {
    "ok_stream": ("good", "stream"),
    "wrong_san": ("wrong_san", "stream"),
    "expired": ("expired", "stream"),
    "unknown_ca": ("unknown_ca", "stream"),
    "handshake_stall": ("good", "stall"),
    "blocked_upload": ("good", "blocked"),
    "delayed_head": ("good", "delayed"),
    "metadata_trickle": ("good", "trickle"),
    "slow_payload": ("good", "slow"),
    "late_deadline": ("good", "late"),
    "revocation": ("good", "hold"),
    "cancellation": ("good", "hold"),
    "redirect": ("good", "redirect"),
    "truncated_tls": ("good", "truncate"),
}
# Scenarios whose client must refuse the peer: no handshake, zero app bytes.
REFUSED_SCENARIOS = frozenset(("wrong_san", "expired", "unknown_ca", "handshake_stall"))
# Scenarios where the request body is deliberately never read in full.
HEAD_ONLY_SCENARIOS = frozenset(("blocked_upload",))


@dataclasses.dataclass
class Timing:
    chunk_gap_s: float = 0.05
    slow_chunk_gap_s: float = 0.3
    delay_s: float = 0.5
    trickle_gap_s: float = 0.05
    trickle_max_bytes: int = 200
    late_after_s: float = 0.6
    hold_s: float = 5.0
    stall_s: float = 5.0

    def validate(self):
        for field in dataclasses.fields(self):
            value = getattr(self, field.name)
            if field.name == "trickle_max_bytes":
                # A byte count, not seconds: integer only, with its own ceiling.
                if isinstance(value, bool) or not isinstance(value, int):
                    raise FixtureError("bad_timing")
                if not 0 < value <= MAX_TRICKLE_BYTES:
                    raise FixtureError("bad_timing")
                continue
            if isinstance(value, bool) or not isinstance(value, (int, float)):
                raise FixtureError("bad_timing")
            if not 0 < value <= MAX_TIMING_S:
                raise FixtureError("bad_timing")


@dataclasses.dataclass
class Expect:
    """What the caller under test is expected to have sent. Never holds payload."""

    sni: str = DOMAIN
    method: str = "POST"
    path: str = "/v1/fixture"
    host: object = None  # exact Host header; default "<sni>:<port>"
    origin: object = None  # exact Origin header when set; None means not checked
    body_sha256: object = None
    body_len: object = None
    max_connections: int = 1

    @classmethod
    def for_body(cls, body, **kwargs):
        return cls(body_sha256=hashlib.sha256(body).hexdigest(), body_len=len(body), **kwargs)


def _reason(exc):
    value = getattr(exc, "reason", None)
    if isinstance(value, str) and REASON_SHAPE.match(value):
        return value
    return "OTHER"


class _Rec:
    """Evidence about one accepted connection. Written only through methods.

    Lock order: `send_lock`, then `lock`, of the same record only. `lock` is a
    leaf, and `Fixture._lock` is never held together with either of them.
    """

    def __init__(self, index):
        self.lock = threading.Lock()
        self.done = threading.Event()
        # Held across one TLS send and its byte count, so a mark cannot fall between.
        self.send_lock = threading.Lock()
        self.d = {
            "index": index,
            "accepted_ns": None,
            "overflow": False,
            "sni": None,
            "alpn": None,
            "tls_version": None,
            "handshake_completed": False,
            "handshake_error": None,
            "handshake_reason": None,
            "handshake_ns": None,
            "handshake_bytes_in": 0,
            "handshake_bytes_withheld": 0,
            "handshake_bytes_sent": 0,
            "sni_denied": False,
            "request_head_complete": False,
            "request_complete": False,
            "request_error": None,
            "request_method": None,
            "request_target": None,
            "request_version": None,
            "host_values": [],
            "origin_values": [],
            "header_count": 0,
            "content_length": None,
            "head_bytes": 0,
            "app_bytes_in": 0,
            "body_bytes_in": 0,
            "body_sha256": None,
            "app_bytes_after_request": 0,
            "first_app_ns": None,
            "bytes_out": 0,
            "chunks_sent": 0,
            "terminal_sent": False,
            "redirect_sent": False,
            "close_kind": None,
            "peer_close": None,
            "peer_close_ns": None,
            "aborted_by_peer": False,
            "write_error": None,
            "internal_error": None,
            "done_ns": None,
        }

    def set(self, **values):
        with self.lock:
            self.d.update(values)

    def bump(self, key, amount=1):
        with self.lock:
            self.d[key] += amount

    def add_in(self, count, after_request):
        now = time.monotonic_ns()
        with self.lock:
            if self.d["first_app_ns"] is None:
                self.d["first_app_ns"] = now
            self.d["app_bytes_in"] += count
            if after_request:
                self.d["app_bytes_after_request"] += count

    def add_extra(self, count):
        with self.lock:
            self.d["app_bytes_after_request"] += count

    def add_out(self, count):
        with self.lock:
            self.d["bytes_out"] += count

    def copy(self):
        with self.lock:
            out = dict(self.d)
            out["host_values"] = list(self.d["host_values"])
            out["origin_values"] = list(self.d["origin_values"])
            return out


class _Conn:
    """Tracks one socket so it is closed exactly once, or killed on leak."""

    def __init__(self, sock):
        self.sock = sock
        self.lock = threading.Lock()
        self.closed = False

    def replace(self, sock):
        with self.lock:
            self.sock = sock

    def close(self):
        with self.lock:
            if self.closed:
                return
            self.closed = True
            sock = self.sock
        try:
            sock.close()
        except OSError:
            pass

    def kill(self):
        with self.lock:
            sock = self.sock
        try:
            socket.socket.shutdown(sock, socket.SHUT_RDWR)
        except OSError:
            pass


def encode_chunk(data):
    return b"%x\r\n" % len(data) + data + b"\r\n"


def evaluate_connection(d, expect, scenario, port):
    """Return failure codes (never payload) for one connection record."""
    codes = []
    if d["sni"] != expect.sni:
        codes.append("sni")
    if scenario in REFUSED_SCENARIOS:
        if d["handshake_completed"]:
            codes.append("handshake_completed")
        if d["app_bytes_in"]:
            codes.append("app_bytes")
        return codes
    if not d["handshake_completed"]:
        codes.append("handshake_incomplete")
        return codes
    if d["request_error"]:
        codes.append("request_error")
    if not d["request_head_complete"]:
        codes.append("head_incomplete")
        return codes
    if d["request_method"] != expect.method:
        codes.append("method")
    if d["request_target"] != expect.path:
        codes.append("path")
    wanted_host = expect.host if expect.host is not None else f"{expect.sni}:{port}"
    if d["host_values"] != [wanted_host]:
        codes.append("host")
    if expect.origin is not None and d["origin_values"] != [expect.origin]:
        codes.append("origin")
    if scenario in HEAD_ONLY_SCENARIOS:
        if d["request_complete"]:
            codes.append("body_complete_unexpected")
        return codes
    if not d["request_complete"]:
        codes.append("body_incomplete")
        return codes
    if expect.body_len is not None and d["body_bytes_in"] != expect.body_len:
        codes.append("body_length")
    if expect.body_sha256 is not None and d["body_sha256"] != expect.body_sha256:
        codes.append("body_digest")
    return codes


class Fixture:
    """One scenario served on 127.0.0.1. Use as a context manager or start/stop."""

    def __init__(self, pki, scenario, *, port=0, expect=None, timing=None, reply_chunks=None, lifetime_s=DEFAULT_LIFETIME_S, deny_sni=None, thread=threading.Thread):
        if scenario not in SCENARIOS:
            raise FixtureError("unknown_scenario")
        if isinstance(port, bool) or not isinstance(port, int) or not 0 <= port <= 65535:
            raise FixtureError("bad_port")
        if isinstance(lifetime_s, bool) or not isinstance(lifetime_s, (int, float)) or not 0 < lifetime_s <= MAX_LIFETIME_S:
            raise FixtureError("bad_lifetime")
        if deny_sni is not None and (not isinstance(deny_sni, str) or not 1 <= len(deny_sni) <= 253):
            raise FixtureError("bad_deny_sni")
        self.scenario = scenario
        self.deny_sni = deny_sni
        self._new_thread = thread  # replaced by the self check
        self.pki = pki
        self.expect = expect if expect is not None else Expect()
        self.timing = timing if timing is not None else Timing()
        self.timing.validate()
        chunks = tuple(reply_chunks) if reply_chunks is not None else DEFAULT_REPLY
        if not 1 <= len(chunks) <= MAX_REPLY_CHUNKS:
            raise FixtureError("bad_reply_chunks")
        for chunk in chunks:
            if not isinstance(chunk, bytes) or not 1 <= len(chunk) <= MAX_CHUNK_BYTES:
                raise FixtureError("bad_reply_chunks")
        if SCENARIOS[scenario][1] == "late" and len(chunks) < 2:
            raise FixtureError("bad_reply_chunks")
        self.chunks = chunks
        self._requested_port = port
        self._lifetime_s = float(lifetime_s)
        self._lock = threading.Lock()
        self._stop = threading.Event()
        self._local = threading.local()
        self._recs = []
        self._conns = []
        self._threads = []
        self._marks = {}
        self._mark_baselines = {}  # label -> {connection index: (app_bytes_in, bytes_out)}
        self._errors = []
        self._accepted = 0
        self._omitted = 0
        self._listener = None
        self._acceptor = None
        self._ctx = None
        self._deadline = None
        self._started = False
        self._final = False
        self.port = None

    # ---- public surface -------------------------------------------------

    @property
    def address(self):
        return (LOOPBACK, self.port)

    @property
    def domain(self):
        return self.pki.domain

    @property
    def host_header(self):
        return f"{self.pki.domain}:{self.port}"

    @property
    def origin(self):
        return f"https://{self.pki.domain}:{self.port}"

    @property
    def redirect_location(self):
        return f"https://{REDIRECT_DOMAIN}:{self.port}/redirected"

    @property
    def ca_pem(self):
        """The only trust anchor a client under test may be given."""
        return self.pki.ca_pem

    def start(self):
        if self._started:
            raise FixtureError("already_started")
        self._started = True
        leaf, _ = SCENARIOS[self.scenario]
        cert, key = self.pki.leaves[leaf]
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.minimum_version = ssl.TLSVersion.TLSv1_2
        ctx.load_cert_chain(str(cert), str(key))
        ctx.set_alpn_protocols(["http/1.1"])
        ctx.sni_callback = self._sni_callback
        self._ctx = ctx
        listener = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        try:
            listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            if SCENARIOS[self.scenario][1] == "blocked":
                listener.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, LISTEN_RCVBUF)
            listener.bind((LOOPBACK, self._requested_port))
            listener.listen(BACKLOG)
            listener.settimeout(POLL_S)
            host, port = listener.getsockname()
            if host != LOOPBACK:
                raise FixtureError("not_loopback")
        except BaseException:
            listener.close()
            raise
        self._listener = listener
        self.port = port
        self._deadline = time.monotonic() + self._lifetime_s
        try:
            acceptor = self._new_thread(target=self._accept_loop, name="fixture-accept", daemon=True)
            acceptor.start()
        except BaseException:
            self._listener = None
            listener.close()
            self._record_error("acceptor_not_started")
            raise
        self._acceptor = acceptor  # only a started thread is ever joined
        return self

    def __enter__(self):
        return self.start()

    def __exit__(self, exc_type, exc, tb):
        self.stop()
        if exc_type is None and self._errors:
            raise ObservationError(",".join(self._errors))
        return False

    def mark(self, label):
        """Record an external event (cancel, revoke) for after-mark queries.

        After-mark queries count from the byte totals taken here, not from
        timestamps. A connection without a baseline counts from zero.
        """
        if not isinstance(label, str) or not MARK_LABEL.match(label):
            raise FixtureError("bad_mark_label")
        with self._lock:
            if label in self._marks:
                raise FixtureError("duplicate_mark")
            recs = list(self._recs)
        baselines = {rec.d["index"]: self._snapshot_rec(rec) for rec in recs}
        when_ns = time.monotonic_ns()
        with self._lock:
            if label in self._marks:
                raise FixtureError("duplicate_mark")
            self._marks[label] = when_ns
            self._mark_baselines[label] = baselines

    def wait_accepted(self, count, timeout):
        end = time.monotonic() + timeout
        while time.monotonic() < end:
            with self._lock:
                if self._accepted >= count:
                    return True
            time.sleep(0.01)
        return False

    def wait_connection(self, index, timeout):
        """True once connection `index` (1-based) exists and its worker is done."""
        end = time.monotonic() + timeout
        while True:
            rec = self._rec(index)
            if rec is not None:
                return rec.done.wait(max(0.0, end - time.monotonic()))
            if time.monotonic() >= end:
                return False
            time.sleep(0.01)

    def snapshot(self):
        """Live view. Not final: use `finish()` for evidence a verdict may rely on."""
        with self._lock:
            recs = list(self._recs)
            accepted, omitted = self._accepted, self._omitted
            marks = dict(self._marks)
        return self._build(recs, accepted, omitted, marks, final=False)

    def stop(self):
        """Stop, join every thread, close everything. Idempotent."""
        if not self._started:
            raise FixtureError("not_started")
        self._stop.set()
        end = time.monotonic() + JOIN_S
        if self._acceptor is not None:
            self._acceptor.join(max(0.0, end - time.monotonic()))
            if self._acceptor.is_alive():
                self._record_error("acceptor_not_joined")
        if self._listener is not None:
            try:
                self._listener.close()
            except OSError:
                pass
            self._listener = None
        with self._lock:
            threads = list(self._threads)
            conns = list(self._conns)
        for thread in threads:
            thread.join(max(0.0, end - time.monotonic()))
        stuck = [t for t in threads if t.is_alive()]
        if stuck:
            for conn in conns:
                conn.kill()
            force_end = time.monotonic() + FORCE_JOIN_S
            for thread in stuck:
                thread.join(max(0.0, force_end - time.monotonic()))
            if any(t.is_alive() for t in stuck):
                self._record_error("thread_leak")
            else:
                self._record_error("thread_forced")
        for conn in conns:
            conn.close()
        self._final = True

    def observations(self):
        """Final evidence. Raises ObservationError if not final or untrustworthy."""
        if not self._final:
            raise ObservationError("not_final")
        with self._lock:
            recs = list(self._recs)
            accepted, omitted = self._accepted, self._omitted
            marks = dict(self._marks)
            errors = list(self._errors)
        if errors:
            raise ObservationError(",".join(errors))
        return self._build(recs, accepted, omitted, marks, final=True)

    def finish(self):
        self.stop()
        return self.observations()

    def evaluate(self):
        """Failure codes for the final evidence against `expect`; empty is a pass."""
        obs = self.observations()
        codes = []
        if obs["accepted"] > self.expect.max_connections:
            codes.append("unexpected_connection")
        for conn in obs["connections"]:
            if conn["overflow"]:
                continue
            for code in evaluate_connection(conn, self.expect, self.scenario, self.port):
                codes.append(f"c{conn['index']}:{code}")
        return codes

    def app_bytes_in_after(self, label, index=1):
        """Application bytes the peer received after `mark(label)` on a connection."""
        return self._after(label, index, 0, "app_bytes_in")

    def bytes_out_after(self, label, index=1):
        """Application bytes this fixture sent after `mark(label)` on a connection."""
        return self._after(label, index, 1, "bytes_out")

    # ---- internals -------------------------------------------------------

    def _snapshot_rec(self, rec):
        """(app_bytes_in, bytes_out), taken between sends on this connection."""
        with rec.send_lock:
            with rec.lock:
                return (rec.d["app_bytes_in"], rec.d["bytes_out"])

    def _after(self, label, index, pos, total_key):
        with self._lock:
            baselines = self._mark_baselines.get(label)
        rec = self._rec(index)
        if baselines is None or rec is None:
            raise ObservationError("unknown_mark_or_connection")
        baseline = baselines.get(index, (0, 0))[pos]
        with rec.lock:
            return rec.d[total_key] - baseline

    def _rec(self, index):
        with self._lock:
            for rec in self._recs:
                if rec.d["index"] == index:
                    return rec
        return None

    def _build(self, recs, accepted, omitted, marks, final):
        return {
            "scenario": self.scenario,
            "final": final,
            "address": [LOOPBACK, self.port],
            "accepted": accepted,
            "second_dial": accepted > 1,
            "omitted": omitted,
            "marks": marks,
            "errors": list(self._errors),
            "connections": [rec.copy() for rec in recs],
        }

    def _record_error(self, text):
        with self._lock:
            if text not in self._errors:
                self._errors.append(text)

    def _halted(self):
        return self._stop.is_set() or time.monotonic() >= self._deadline

    def _until(self, seconds):
        return min(time.monotonic() + seconds, self._deadline)

    def _sni_callback(self, _obj, server_name, _ctx):
        rec = getattr(self._local, "rec", None)
        name = None if server_name is None else str(server_name)[:255]
        if rec is not None:
            rec.set(sni=name)
        if self.deny_sni is not None and name == self.deny_sni:
            if rec is not None:
                rec.set(sni_denied=True)
            return ssl.ALERT_DESCRIPTION_UNRECOGNIZED_NAME
        return None

    # ---- accept and per connection flow ------------------------------------

    def _accept_loop(self):
        try:
            while not self._halted():
                try:
                    raw, peer = self._listener.accept()
                except (socket.timeout, TimeoutError):
                    continue
                except OSError:
                    break
                self._on_accept(raw, peer)
        except Exception as exc:  # fail closed
            self._record_error(f"acceptor:{type(exc).__name__}")

    def _on_accept(self, raw, peer):
        with self._lock:
            self._accepted += 1
            index = self._accepted
            kept = index <= MAX_CONNECTIONS + OVERFLOW_SAMPLES
            if not kept:
                self._omitted += 1
        rec = None
        if kept:  # storage and snapshots stay constant however many dial
            rec = _Rec(index)
            rec.set(accepted_ns=time.monotonic_ns())
            with self._lock:
                self._recs.append(rec)
        foreign = peer[0] != LOOPBACK
        if foreign:
            self._record_error("non_loopback_peer")
        if foreign or index > MAX_CONNECTIONS:
            raw.close()
            if rec is not None:
                if foreign:
                    rec.set(internal_error="non_loopback_peer")
                else:
                    rec.set(overflow=True, close_kind="refused_overflow")
                rec.done.set()
            return
        conn = _Conn(raw)
        try:
            thread = self._new_thread(target=self._worker, args=(conn, raw, rec), name=f"fixture-conn-{index}", daemon=True)
            # Started and published under one lock: stop() sees joinable threads only.
            with self._lock:
                thread.start()
                self._conns.append(conn)
                self._threads.append(thread)
        except Exception as exc:  # fail closed
            conn.close()
            self._record_error(f"conn{index}:thread_not_started")
            rec.set(internal_error=type(exc).__name__, close_kind="dropped", done_ns=time.monotonic_ns())
            rec.done.set()

    def _worker(self, conn, raw, rec):
        self._local.rec = rec
        try:
            self._flow(conn, raw, rec)
        except _Halt:
            rec.set(close_kind=rec.copy()["close_kind"] or "fixture_stopped")
        except Exception as exc:  # fail closed
            rec.set(internal_error=type(exc).__name__)
            self._record_error(f"conn{rec.d['index']}:{type(exc).__name__}")
        finally:
            conn.close()
            if rec.copy()["close_kind"] is None:
                rec.set(close_kind="dropped")
            rec.set(done_ns=time.monotonic_ns())
            rec.done.set()

    def _flow(self, conn, raw, rec):
        behaviour = SCENARIOS[self.scenario][1]
        if behaviour == "stall":
            self._stall(raw, rec)
            return
        try:
            tls = self._ctx.wrap_socket(raw, server_side=True, do_handshake_on_connect=False, suppress_ragged_eofs=False)
        except (ssl.SSLError, OSError) as exc:
            rec.set(handshake_error=type(exc).__name__, handshake_reason=_reason(exc))
            return
        conn.replace(tls)
        if not self._handshake(tls, rec):
            return
        if not self._read_request(tls, rec, head_only=behaviour == "blocked"):
            return
        getattr(self, f"_b_{behaviour}")(conn, tls, rec)

    def _handshake(self, tls, rec):
        deadline = self._until(HANDSHAKE_LIMIT_S)
        tls.settimeout(POLL_S)
        while True:
            if self._halted():
                raise _Halt()
            if time.monotonic() >= deadline:
                rec.set(handshake_error="Timeout")
                return False
            try:
                tls.do_handshake()
                break
            except (ssl.SSLWantReadError, ssl.SSLWantWriteError, socket.timeout, TimeoutError):
                continue
            except ssl.SSLError as exc:
                rec.set(handshake_error=type(exc).__name__, handshake_reason=_reason(exc))
                return False
            except OSError as exc:
                rec.set(handshake_error=type(exc).__name__)
                return False
        rec.set(
            handshake_completed=True,
            handshake_ns=time.monotonic_ns(),
            tls_version=tls.version(),
            alpn=tls.selected_alpn_protocol(),
        )
        return True

    def _stall(self, raw, rec):
        """Read the ClientHello into a memory TLS engine and never answer.

        The outgoing records the engine produces are counted and discarded, so
        zero bytes reach the peer and no application data can ever be read.
        """
        incoming = ssl.MemoryBIO()
        outgoing = ssl.MemoryBIO()
        engine = self._ctx.wrap_bio(incoming, outgoing, server_side=True)
        deadline = self._until(self.timing.stall_s)
        raw.settimeout(POLL_S)
        while True:
            if self._halted():
                raise _Halt()
            if time.monotonic() >= deadline:
                rec.set(close_kind="stall_expired")
                return
            try:
                data = raw.recv(RECV_BYTES)
            except (socket.timeout, TimeoutError):
                continue
            except OSError:
                self._note_peer(rec, "reset")
                return
            if not data:
                self._note_peer(rec, "eof_clean")
                return
            rec.bump("handshake_bytes_in", len(data))
            incoming.write(data)
            try:
                engine.do_handshake()
            except ssl.SSLWantReadError:
                pass
            except ssl.SSLError as exc:
                rec.set(handshake_error=type(exc).__name__, handshake_reason=_reason(exc))
                return
            withheld = outgoing.read()
            if withheld:
                rec.bump("handshake_bytes_withheld", len(withheld))

    # ---- reading ---------------------------------------------------------

    def _read_some(self, tls):
        try:
            data = tls.recv(RECV_BYTES)
        except (ssl.SSLWantReadError, ssl.SSLWantWriteError, socket.timeout, TimeoutError):
            return b"", "idle"
        except ssl.SSLEOFError:
            return b"", "eof_truncated"
        except ConnectionError:
            return b"", "reset"
        except ssl.SSLError:
            return b"", "tls_error"
        except OSError:
            return b"", "reset"
        if not data:
            return b"", "eof_clean"
        return data, "data"

    @staticmethod
    def _note_peer(rec, status):
        rec.set(peer_close=status, peer_close_ns=time.monotonic_ns(), aborted_by_peer=True)

    def _parse_head(self, rec, head):
        lines = head.split(b"\r\n")
        parts = lines[0].decode("latin-1").split(" ")
        error = None
        if len(parts) != 3:
            error = "bad_request_line"
        else:
            rec.set(request_method=parts[0], request_target=parts[1], request_version=parts[2])
        hosts, origins = [], []
        length = None
        for line in lines[1:]:
            name, sep, value = line.partition(b":")
            if not sep or not name or name != name.strip():
                error = error or "bad_header"
                continue
            key = name.decode("latin-1").lower()
            text = value.decode("latin-1").strip()
            if key == "host":
                hosts.append(text)
            elif key == "origin":
                origins.append(text)
            elif key == "content-length":
                if length is not None:
                    error = error or "dup_content_length"
                elif re.fullmatch(r"[0-9]{1,12}", text):
                    length = int(text)
                else:
                    error = error or "bad_content_length"
            elif key == "transfer-encoding":
                error = error or "unsupported_request_framing"
        if length is not None and length > BODY_LIMIT:
            error = error or "body_too_large"
        rec.set(host_values=hosts, origin_values=origins, header_count=len(lines) - 1, content_length=length)
        return error

    def _read_request(self, tls, rec, head_only):
        deadline = self._until(REQUEST_LIMIT_S)
        digest = hashlib.sha256()
        buf = b""
        body_in = 0
        need = None
        complete = False
        try:
            while not complete:
                if self._halted():
                    raise _Halt()
                if time.monotonic() >= deadline:
                    rec.set(request_error="timeout")
                    return False
                data, status = self._read_some(tls)
                if status == "idle":
                    continue
                if status != "data":
                    self._note_peer(rec, status)
                    rec.set(request_error=f"peer_{status}")
                    return False
                rec.add_in(len(data), after_request=False)
                if need is None:
                    buf += data
                    end = buf.find(b"\r\n\r\n")
                    if end < 0:
                        if len(buf) > HEAD_LIMIT:
                            rec.set(request_error="head_too_large")
                            return False
                        continue
                    if end + 4 > HEAD_LIMIT:
                        rec.set(request_error="head_too_large")
                        return False
                    error = self._parse_head(rec, buf[:end])
                    rec.set(request_head_complete=True, head_bytes=end + 4)
                    if error:
                        rec.set(request_error=error)
                        return False
                    need = rec.copy()["content_length"] or 0
                    data = buf[end + 4:]
                    if head_only:
                        digest.update(data)
                        body_in += len(data)
                        return True
                take = data[: need - body_in]
                digest.update(take)
                body_in += len(take)
                if len(data) > len(take):
                    rec.add_extra(len(data) - len(take))
                complete = body_in >= need
            rec.set(request_complete=True)
            return True
        finally:
            rec.set(body_bytes_in=body_in, body_sha256=digest.hexdigest())

    def _drain(self, tls, rec, seconds):
        """Wait while still reading (so late client writes stay visible)."""
        until = self._until(seconds)
        while time.monotonic() < until:
            if self._halted():
                raise _Halt()
            data, status = self._read_some(tls)
            if status == "idle":
                continue
            if status == "data":
                rec.add_in(len(data), after_request=True)
                continue
            self._note_peer(rec, status)
            return False
        return True

    def _idle(self, seconds):
        """Wait without reading, so the peer's upload backs up."""
        until = self._until(seconds)
        while time.monotonic() < until:
            if self._halted():
                raise _Halt()
            self._stop.wait(POLL_S)

    # ---- writing ---------------------------------------------------------

    def _send(self, tls, rec, data):
        view = memoryview(data)
        sent = 0
        deadline = self._until(SEND_LIMIT_S)
        while sent < len(view):
            if self._halted():
                raise _Halt()
            if time.monotonic() >= deadline:
                rec.set(write_error="Timeout")
                return False
            # Bounded: the socket timeout is POLL_S, set during the handshake.
            with rec.send_lock:
                try:
                    count = tls.send(view[sent:])
                except (ssl.SSLWantReadError, ssl.SSLWantWriteError, socket.timeout, TimeoutError):
                    continue
                except (ssl.SSLError, OSError) as exc:
                    rec.set(write_error=type(exc).__name__)
                    self._note_peer(rec, "reset")
                    return False
                sent += count
                self._record_out(rec, count)
        return True

    def _record_out(self, rec, count):
        """Count sent bytes; the caller holds `rec.send_lock`."""
        rec.add_out(count)

    def _finish_clean(self, conn, tls, rec):
        tls.settimeout(CLOSE_NOTIFY_WAIT_S)
        try:
            tls.unwrap()
            rec.set(close_kind="close_notify")
        except (ssl.SSLError, OSError):
            rec.set(close_kind="close_notify_unconfirmed")

    def _finish_truncated(self, conn, tls, rec, kind="truncated_no_close_notify"):
        # SSLSocket.shutdown drops the TLS engine without a close_notify alert.
        try:
            tls.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass
        rec.set(close_kind=kind)

    # ---- scenario behaviours -----------------------------------------------

    def _stream(self, conn, tls, rec, waits, finish=True):
        if not self._send(tls, rec, OK_HEAD):
            return
        for wait, chunk in zip(waits, self.chunks):
            if wait and not self._drain(tls, rec, wait):
                return
            if not self._send(tls, rec, encode_chunk(chunk)):
                return
            rec.bump("chunks_sent")
        if not self._send(tls, rec, TERMINAL_CHUNK):
            return
        rec.set(terminal_sent=True)
        if finish:
            self._finish_clean(conn, tls, rec)

    def _gap_waits(self, gap):
        return [0.0] + [gap] * (len(self.chunks) - 1)

    def _b_stream(self, conn, tls, rec):
        self._stream(conn, tls, rec, self._gap_waits(self.timing.chunk_gap_s))

    def _b_slow(self, conn, tls, rec):
        self._stream(conn, tls, rec, self._gap_waits(self.timing.slow_chunk_gap_s))

    def _b_delayed(self, conn, tls, rec):
        if not self._drain(tls, rec, self.timing.delay_s):
            return
        self._stream(conn, tls, rec, self._gap_waits(self.timing.chunk_gap_s))

    def _b_late(self, conn, tls, rec):
        waits = [0.0, self.timing.late_after_s] + [0.0] * (len(self.chunks) - 2)
        self._stream(conn, tls, rec, waits)

    def _b_trickle(self, conn, tls, rec):
        # Never completes the response head: no blank line is ever sent.
        payload = (TRICKLE_PREFIX + b"a" * self.timing.trickle_max_bytes)[: int(self.timing.trickle_max_bytes)]
        for index in range(len(payload)):
            if not self._send(tls, rec, payload[index:index + 1]):
                return
            if not self._drain(tls, rec, self.timing.trickle_gap_s):
                return
        self._finish_truncated(conn, tls, rec, "trickle_ended_incomplete")

    def _b_hold(self, conn, tls, rec):
        if not self._send(tls, rec, OK_HEAD):
            return
        if not self._send(tls, rec, encode_chunk(self.chunks[0])):
            return
        rec.bump("chunks_sent")
        if self._drain(tls, rec, self.timing.hold_s):
            self._finish_truncated(conn, tls, rec, "hold_expired")

    def _b_blocked(self, conn, tls, rec):
        self._idle(self.timing.hold_s)
        self._finish_truncated(conn, tls, rec, "hold_expired")

    def _b_redirect(self, conn, tls, rec):
        head = (
            "HTTP/1.1 307 Temporary Redirect\r\n"
            f"Location: {self.redirect_location}\r\n"
            "Content-Length: 0\r\n"
            "Connection: close\r\n\r\n"
        ).encode("ascii")
        if not self._send(tls, rec, head):
            return
        rec.set(redirect_sent=True)
        self._finish_clean(conn, tls, rec)

    def _b_truncate(self, conn, tls, rec):
        declared = sum(len(c) for c in self.chunks) + TRUNCATED_EXTRA_BYTES
        head = f"HTTP/1.1 200 OK\r\nContent-Length: {declared}\r\nConnection: close\r\n\r\n".encode("ascii")
        if not self._send(tls, rec, head + self.chunks[0]):
            return
        self._finish_truncated(conn, tls, rec)


# ---- command line: the interface a sibling harness uses ---------------------


def _emit(obj):
    print(json.dumps(obj, sort_keys=True), flush=True)


def _read_commands(fixture, lifetime_end):
    """Handle `mark LABEL` / `stop` lines on stdin; EOF or lifetime ends the run."""
    pending = b""
    while time.monotonic() < lifetime_end:
        ready, _, _ = select.select([0], [], [], POLL_S)
        if not ready:
            continue
        chunk = os.read(0, 4096)
        if not chunk:
            return
        pending += chunk
        if len(pending) > 4096:
            raise FixtureError("command_too_long")
        while b"\n" in pending:
            line, pending = pending.split(b"\n", 1)
            words = line.decode("ascii", "replace").split()
            if words == ["stop"]:
                return
            if len(words) == 2 and words[0] == "mark":
                fixture.mark(words[1])
                continue
            raise FixtureError("bad_command")


def _serve(args):
    parent = pathlib.Path(args.dir)
    pki = Pki.open(args.pki_dir) if args.pki_dir else Pki.generate(parent)
    expect = Expect(
        path=args.path,
        host=args.host,
        origin=args.origin,
        body_sha256=args.body_sha256,
        body_len=args.body_len,
        max_connections=args.max_connections,
    )
    fixture = Fixture(pki, args.scenario, port=args.port, expect=expect, lifetime_s=args.lifetime)
    out_path = pathlib.Path(args.out) if args.out else parent / "observations.json"
    status = 0
    with_error = None
    try:
        fixture.start()
        _emit({
            "event": "ready",
            "scenario": args.scenario,
            "address": LOOPBACK,
            "port": fixture.port,
            "domain": fixture.domain,
            "host": fixture.host_header,
            "origin": fixture.origin,
            "redirect_location": fixture.redirect_location,
            "ca": str(fixture.ca_pem),
        })
        _read_commands(fixture, time.monotonic() + args.lifetime)
    except FixtureError as exc:
        with_error = str(exc)
        status = 3
    finally:
        if fixture._started:
            fixture.stop()
    failures = []
    try:
        failures = fixture.evaluate() if fixture._started else []
        obs = fixture.observations()
    except ObservationError as exc:
        with_error = with_error or str(exc)
        status = 3
        obs = fixture._build(list(fixture._recs), fixture._accepted, fixture._omitted, dict(fixture._marks), final=True)
    descriptor = os.open(str(out_path), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(descriptor, "w") as handle:
        json.dump(obs, handle, sort_keys=True, indent=1)
    _emit({
        "event": "done",
        "accepted": obs["accepted"],
        "failures": failures,
        "error": with_error,
        "observations": str(out_path),
    })
    return status


def _make_pki(args):
    pki = Pki.generate(args.dir)
    _emit({
        "event": "pki",
        "ca": str(pki.ca_pem),
        "other_ca": str(pki.other_ca_pem),
        "domain": pki.domain,
        "pki_dir": str(pki.root),
    })
    return 0


def main(argv=None):
    parser = argparse.ArgumentParser(description="Loopback TLS fixture (synthetic data only)")
    sub = parser.add_subparsers(dest="command", required=True)
    make = sub.add_parser("pki", help="generate the throwaway PKI under <dir>/pki")
    make.add_argument("--dir", required=True)
    serve = sub.add_parser("serve", help="serve one scenario on 127.0.0.1")
    serve.add_argument("--dir", required=True, help="existing private directory")
    serve.add_argument("--pki-dir", help="reuse a PKI made by the pki command")
    serve.add_argument("--scenario", required=True, choices=sorted(SCENARIOS))
    serve.add_argument("--port", type=int, default=0)
    serve.add_argument("--lifetime", type=float, default=DEFAULT_LIFETIME_S)
    serve.add_argument("--path", default="/v1/fixture")
    serve.add_argument("--host", default=None)
    serve.add_argument("--origin", default=None)
    serve.add_argument("--body-sha256", default=None)
    serve.add_argument("--body-len", type=int, default=None)
    serve.add_argument("--max-connections", type=int, default=1)
    serve.add_argument("--out", default=None)
    args = parser.parse_args(argv)
    try:
        return _make_pki(args) if args.command == "pki" else _serve(args)
    except (FixtureError, PkiError) as exc:
        print(json.dumps({"event": "error", "error": str(exc)}), file=sys.stderr, flush=True)
        return 2


if __name__ == "__main__":
    sys.exit(main())
