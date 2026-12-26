"""Self check of the loopback TLS fixture, with a stdlib TLS client.

Run from the checkout through the pinned toolchain, with TMPDIR already set to
the private run directory (see AGENTS.md):

    mise exec -- python -B tests/provider_transport/loopback_tls/selfcheck.py [--dir EMPTY_DIR]

Every case starts one fixture scenario, drives it with a client that trusts only
the generated harness CA, and asserts both the client's view and the fixture's
recorded evidence. Failures are reported by case name and assertion text only;
no payload is printed. Exit status 0 means every case passed. Nothing here uses
the network beyond 127.0.0.1, the system trust store, user files or live DNS.
"""

from __future__ import annotations

import collections
import contextlib
import json
import os
import pathlib
import re
import shutil
import socket
import ssl
import sys
import tempfile
import threading
import time
import types

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

from fixture import (  # noqa: E402
    BODY_LIMIT, JOIN_S, LOOPBACK, MAX_CONNECTIONS, MAX_TIMING_S, MAX_TRICKLE_BYTES, OVERFLOW_SAMPLES, Expect, Fixture, FixtureError,
    OK_HEAD, ObservationError, Timing, encode_chunk,
)
from pki import DOMAIN, REDIRECT_DOMAIN, WRONG_DOMAIN, Pki  # noqa: E402

PATH = "/v1/fixture"
BODY = b"synthetic-request-body-" * 64
# The blocked-upload scenario offers exactly the largest body the fixture admits.
BLOCKED_BODY_BYTES = BODY_LIMIT
BLOCKED_SNDBUF_BYTES = 16 * 1024
HEAD_ADMISSION_S = 0.3
assert BLOCKED_BODY_BYTES <= BODY_LIMIT, "blocked upload length exceeds the fixture protocol limit"
CASE_LIMIT_S = 20.0
CONNECT_S = 3.0
WAIT_S = 3.0
VERIFY_EXPIRED = 10
VERIFY_ISSUER = (19, 20)
RACE_SLACK_S = 0.05

# Fixture reasons are fixed lowercase tokens; anything else is reported as unrecognized.
SAFE_REASON = re.compile(r"[a-z0-9_:,]{1,96}\Z")

failures = []


class Fail(Exception):
    pass


def check(condition, text):
    if not condition:
        raise Fail(text)


# ---- client helpers ----------------------------------------------------------


def client_context(ca_pem):
    """A client that trusts only the harness CA and verifies the hostname."""
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    ctx.minimum_version = ssl.TLSVersion.TLSv1_2
    ctx.check_hostname = True
    ctx.verify_mode = ssl.CERT_REQUIRED
    ctx.load_verify_locations(cafile=str(ca_pem))
    check(len(ctx.get_ca_certs()) == 1, "client trust is exactly the harness CA")
    return ctx


def connect(fx, sni=DOMAIN, timeout=CONNECT_S, ca=None):
    ctx = client_context(ca if ca is not None else fx.ca_pem)
    raw = socket.create_connection((LOOPBACK, fx.port), timeout)
    return ctx.wrap_socket(raw, server_hostname=sni, suppress_ragged_eofs=False)


def request_head(fx, length, extra=b""):
    return (
        f"POST {PATH} HTTP/1.1\r\nHost: {fx.host_header}\r\nOrigin: {fx.origin}\r\n"
        f"Content-Type: application/octet-stream\r\nContent-Length: {length}\r\n"
        "Connection: close\r\n"
    ).encode("ascii") + extra + b"\r\n"


def send_request(tls, fx, body=BODY):
    tls.sendall(request_head(fx, len(body)) + body)


def recv_more(tls, deadline):
    tls.settimeout(max(0.01, deadline - time.monotonic()))
    data = tls.recv(65536)
    if not data:
        raise EOFError("closed")
    return data


def read_head(tls, timeout=WAIT_S):
    deadline = time.monotonic() + timeout
    buf = b""
    while b"\r\n\r\n" not in buf:
        buf += recv_more(tls, deadline)
    head, _, rest = buf.partition(b"\r\n\r\n")
    return head.decode("latin-1"), rest


def read_chunked(tls, buf, timeout=WAIT_S, stop_after=None):
    """Return [(arrival time, bytes)] until the terminal chunk or `stop_after` chunks."""
    deadline = time.monotonic() + timeout
    out = []
    while True:
        while b"\r\n" not in buf:
            buf += recv_more(tls, deadline)
        line, buf = buf.split(b"\r\n", 1)
        size = int(line, 16)
        if size == 0:
            return out
        while len(buf) < size + 2:
            buf += recv_more(tls, deadline)
        out.append((time.monotonic(), buf[:size]))
        buf = buf[size + 2:]
        if stop_after is not None and len(out) >= stop_after:
            return out


def timed_out(exc):
    return isinstance(exc, (socket.timeout, TimeoutError))


def only_one(codes, wanted):
    return codes == wanted


# ---- cases -----------------------------------------------------------------


def case_ok_stream(c):
    timing = Timing(chunk_gap_s=0.08)
    with Fixture(c.pki, "ok_stream", expect=Expect.for_body(BODY, origin=None), timing=timing) as fx:
        tls = connect(fx)
        send_request(tls, fx)
        head, rest = read_head(tls)
        check(head.startswith("HTTP/1.1 200"), "status 200")
        chunks = read_chunked(tls, rest)
        check([data for _, data in chunks] == list(fx.chunks), "streamed reply bytes match")
        spread = chunks[-1][0] - chunks[0][0]
        check(spread >= 0.08 * (len(chunks) - 1) * 0.5, "reply was streamed, not buffered")
        tls.settimeout(WAIT_S)
        check(tls.recv(1) == b"", "clean TLS shutdown is a clean EOF")
        tls.close()
        check(fx.wait_connection(1, WAIT_S), "connection finished")
        obs = fx.finish()
        conn = obs["connections"][0]
        check(conn["handshake_completed"], "handshake completed")
        check(conn["sni"] == DOMAIN, "SNI captured")
        check(str(conn["tls_version"]).startswith("TLSv1"), "TLS version recorded")
        check(conn["request_method"] == "POST" and conn["request_target"] == PATH, "POST target recorded")
        check(conn["host_values"] == [fx.host_header], "Host header recorded exactly")
        check(conn["origin_values"] == [fx.origin], "Origin header recorded exactly")
        check(conn["body_bytes_in"] == len(BODY), "body length recorded")
        check(conn["chunks_sent"] == len(fx.chunks) and conn["terminal_sent"], "all chunks streamed")
        check(conn["close_kind"] in ("close_notify", "close_notify_unconfirmed"), "clean close recorded")
        check(conn["app_bytes_in"] > len(BODY), "head and body counted as application bytes")
        check(obs["accepted"] == 1 and not obs["second_dial"], "one connection")
        check(fx.evaluate() == [], "no evaluation failures")
        # Evaluation must notice a wrong expectation (detector control).
        fx.expect = Expect.for_body(BODY + b"x")
        check(set(fx.evaluate()) == {"c1:body_length", "c1:body_digest"}, "evaluation detects body mismatch")
        fx.expect = Expect(origin="https://other.fixture.test")
        check("c1:origin" in fx.evaluate(), "evaluation detects wrong origin")


def case_sni_detector(c):
    # The wrong-SAN leaf is valid for WRONG_DOMAIN, so a client asking for that
    # name completes the handshake; the fixture must flag the SNI it was given.
    with Fixture(c.pki, "wrong_san", expect=Expect.for_body(BODY)) as fx:
        tls = connect(fx, sni=WRONG_DOMAIN)
        send_request(tls, fx)
        head, rest = read_head(tls)
        read_chunked(tls, rest)
        tls.close()
        fx.wait_connection(1, WAIT_S)
        fx.finish()
        codes = fx.evaluate()
        check("c1:handshake_completed" in codes, "completed handshake flagged for a refusal scenario")
        check("c1:sni" in codes, "unexpected SNI flagged")
        check(fx.observations()["connections"][0]["sni"] == WRONG_DOMAIN, "SNI value captured")


def refusal(c, scenario, code_check):
    with Fixture(c.pki, scenario, expect=Expect.for_body(BODY)) as fx:
        error = None
        try:
            tls = connect(fx)
        except ssl.SSLCertVerificationError as exc:
            error = exc
        else:
            tls.close()
        check(error is not None, "client refused the certificate")
        code_check(error)
        check(fx.wait_connection(1, WAIT_S), "connection finished")
        obs = fx.finish()
        conn = obs["connections"][0]
        check(not conn["handshake_completed"], "server saw no completed handshake")
        check(conn["app_bytes_in"] == 0 and conn["bytes_out"] == 0, "zero application bytes either way")
        check(conn["request_method"] is None, "no request parsed")
        check(conn["sni"] == DOMAIN, "SNI still captured from the ClientHello")
        check(conn["handshake_error"] is not None, "handshake failure recorded")
        check(fx.evaluate() == [], "refusal evidence matches expectation")


def case_wrong_san(c):
    def verify(error):
        check(error.verify_code not in (VERIFY_EXPIRED,) + VERIFY_ISSUER, "chain valid, name wrong")

    refusal(c, "wrong_san", verify)


def case_expired(c):
    refusal(c, "expired", lambda e: check(e.verify_code == VERIFY_EXPIRED, "certificate expired"))


def case_unknown_ca(c):
    refusal(c, "unknown_ca", lambda e: check(e.verify_code in VERIFY_ISSUER, "issuer not trusted"))


def case_unknown_ca_trusts_other(c):
    # Control: the same leaf is accepted by a client that trusts the other CA,
    # so the refusal above is about trust, not a broken leaf.
    with Fixture(c.pki, "unknown_ca", expect=Expect.for_body(BODY)) as fx:
        tls = connect(fx, ca=c.pki.other_ca_pem)
        send_request(tls, fx)
        head, rest = read_head(tls)
        read_chunked(tls, rest)
        tls.close()
        fx.wait_connection(1, WAIT_S)
        fx.finish()


def case_handshake_stall(c):
    started = time.monotonic()
    with Fixture(c.pki, "handshake_stall", expect=Expect.for_body(BODY)) as fx:
        ctx = client_context(fx.ca_pem)
        raw = socket.create_connection((LOOPBACK, fx.port), CONNECT_S)
        raw.settimeout(0.3)
        try:
            ctx.wrap_socket(raw, server_hostname=DOMAIN)
        except Exception as exc:  # noqa: BLE001
            check(timed_out(exc), "client handshake timed out")
        else:
            raise Fail("handshake unexpectedly completed")
        raw.close()
        check(fx.wait_connection(1, WAIT_S), "connection finished")
        conn = fx.finish()["connections"][0]
        check(conn["sni"] == DOMAIN, "SNI captured from stalled ClientHello")
        check(conn["handshake_bytes_in"] > 0, "ClientHello bytes counted as handshake bytes")
        check(conn["handshake_bytes_sent"] == 0, "nothing was sent to the peer")
        check(conn["handshake_bytes_withheld"] > 0, "server flight was withheld")
        check(conn["app_bytes_in"] == 0 and not conn["handshake_completed"], "zero application bytes")
        check(fx.evaluate() == [], "stall evidence matches expectation")
    check(time.monotonic() - started < 5.0, "stall case bounded")


def case_blocked_upload(c):
    timing = Timing(hold_s=2.0)
    with Fixture(c.pki, "blocked_upload", expect=Expect.for_body(BODY), timing=timing) as fx:
        tls = connect(fx)
        # A small send buffer makes backpressure deterministic; the receive side is already small.
        tls.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, BLOCKED_SNDBUF_BYTES)
        tls.sendall(request_head(fx, BLOCKED_BODY_BYTES))
        # Header admission: an admitted head draws no reply and no close. A rejection
        # (for example body_too_large) would answer or close the connection instead.
        tls.settimeout(HEAD_ADMISSION_S)
        try:
            early = tls.recv(1)
        except (socket.timeout, TimeoutError):
            pass
        except (ssl.SSLWantReadError,):
            pass
        else:
            raise Fail("request head was not admitted: peer " + ("closed" if not early else "replied"))
        view = memoryview(b"x" * BLOCKED_BODY_BYTES)
        sent = 0
        tls.settimeout(0.3)
        stalled = False
        end = time.monotonic() + WAIT_S
        while sent < BLOCKED_BODY_BYTES and time.monotonic() < end:
            try:
                sent += tls.send(view[sent:sent + 65536])
            except (ssl.SSLWantWriteError, socket.timeout, TimeoutError):
                stalled = True
                break
            # Any other error (BrokenPipeError, ConnectionResetError, ssl.SSLError)
            # propagates and fails the case: it is not evidence of a stall.
        check(stalled and sent < BLOCKED_BODY_BYTES, "client upload blocked by timeout")
        tls.close()
        conn = fx.finish()["connections"][0]
        check(conn["request_head_complete"] and not conn["request_complete"], "head read, body never completed")
        check(conn["app_bytes_in"] < BLOCKED_BODY_BYTES, "peer did not drain the upload")
        check(conn["bytes_out"] == 0, "no reply while blocked")
        check(fx.evaluate() == [], "blocked evidence matches expectation")


def case_delayed_head(c):
    timing = Timing(delay_s=0.6)
    with Fixture(c.pki, "delayed_head", expect=Expect.for_body(BODY), timing=timing) as fx:
        tls = connect(fx)
        send_request(tls, fx)
        tls.settimeout(0.15)
        try:
            tls.recv(1)
        except (socket.timeout, TimeoutError):
            pass
        else:
            raise Fail("head arrived before the delay")
        early = fx.snapshot()["connections"][0]
        check(early["request_complete"] and early["bytes_out"] == 0, "request read, head still withheld")
        head, rest = read_head(tls, timeout=2.0)
        read_chunked(tls, rest)
        tls.close()
        fx.wait_connection(1, WAIT_S)
        fx.finish()
        check(fx.evaluate() == [], "delayed reply completes")


def case_metadata_trickle(c):
    timing = Timing(trickle_gap_s=0.05, trickle_max_bytes=24)
    with Fixture(c.pki, "metadata_trickle", expect=Expect.for_body(BODY), timing=timing) as fx:
        tls = connect(fx)
        send_request(tls, fx)
        got = b""
        end = time.monotonic() + 0.4
        while time.monotonic() < end:
            tls.settimeout(max(0.01, end - time.monotonic()))
            try:
                got += tls.recv(64)
            except (socket.timeout, TimeoutError):
                break
        check(len(got) >= 2 and b"\r\n\r\n" not in got, "head trickled and never completed")
        tls.close()
        check(fx.wait_connection(1, WAIT_S), "connection finished")
        conn = fx.finish()["connections"][0]
        check(0 < conn["bytes_out"] <= 24 and not conn["terminal_sent"], "bounded trickle recorded")
        check(fx.evaluate() == [], "trickle evidence matches expectation")


def case_slow_payload(c):
    timing = Timing(slow_chunk_gap_s=0.3)
    with Fixture(c.pki, "slow_payload", expect=Expect.for_body(BODY), timing=timing) as fx:
        tls = connect(fx)
        send_request(tls, fx)
        head, rest = read_head(tls)
        turn_end = time.monotonic() + 0.2
        got = []
        try:
            got = read_chunked(tls, rest, timeout=max(0.01, turn_end - time.monotonic()))
        except (socket.timeout, TimeoutError):
            pass
        else:
            raise Fail("payload finished inside the turn")
        tls.close()
        check(fx.wait_connection(1, WAIT_S), "connection finished")
        conn = fx.finish()["connections"][0]
        check(conn["chunks_sent"] < len(fx.chunks) and not conn["terminal_sent"], "payload was still in flight")
        check(conn["aborted_by_peer"], "peer departure observed")
        check(fx.evaluate() == [], "slow payload evidence matches expectation")


def case_late_deadline(c):
    timing = Timing(late_after_s=0.5)
    with Fixture(c.pki, "late_deadline", expect=Expect.for_body(BODY), timing=timing) as fx:
        # Client that leaves at its deadline never receives the late reply.
        tls = connect(fx)
        send_request(tls, fx)
        head, rest = read_head(tls)
        first = read_chunked(tls, rest, stop_after=1)
        check(len(first) == 1, "first chunk arrived before the deadline")
        tls.close()
        check(fx.wait_connection(1, WAIT_S), "connection finished")
        conn = fx.finish()["connections"][0]
        check(conn["chunks_sent"] == 1 and not conn["terminal_sent"], "late reply withheld from departed peer")
    with Fixture(c.pki, "late_deadline", expect=Expect.for_body(BODY), timing=timing) as fx:
        # Control: a client that stays gets the rest only after the late delay.
        tls = connect(fx)
        send_request(tls, fx)
        head, rest = read_head(tls)
        first = read_chunked(tls, rest, stop_after=1)
        started = time.monotonic()
        buf = b""
        deadline = time.monotonic() + WAIT_S
        while b"0\r\n\r\n" not in buf:
            buf += recv_more(tls, deadline)
        check(time.monotonic() - started >= 0.5 * 0.8, "late chunk honoured the late delay")
        tls.close()
        fx.wait_connection(1, WAIT_S)
        fx.finish()


def hold_case(c, scenario, label, control):
    timing = Timing(hold_s=3.0)
    with Fixture(c.pki, scenario, expect=Expect.for_body(BODY), timing=timing) as fx:
        tls = connect(fx)
        send_request(tls, fx)
        head, rest = read_head(tls)
        first = read_chunked(tls, rest, stop_after=1)
        check(len(first) == 1, "first chunk delivered before the stop")
        fx.mark(label)
        stopped = time.monotonic()
        if control:
            tls.sendall(b"late-write")
            time.sleep(0.1)
        tls.close()
        check(fx.wait_connection(1, WAIT_S), "connection finished")
        check(time.monotonic() - stopped < 1.5, "teardown observed within a bound")
        conn = fx.finish()["connections"][0]
        after = fx.app_bytes_in_after(label)
        if control:
            check(after == len(b"late-write"), "detector sees a write after the mark")
        else:
            check(after == 0, "no application byte after the mark")
        check(fx.bytes_out_after(label) == 0, "fixture sent nothing after the mark")
        check(conn["peer_close"] in ("eof_truncated", "eof_clean", "reset", "tls_error"), "peer close recorded")
        check(conn["chunks_sent"] == 1 and not conn["terminal_sent"], "reply left open")
        check(fx.evaluate() == [], "hold evidence matches expectation")


def case_cancellation(c):
    hold_case(c, "cancellation", "cancel", control=False)


def case_cancellation_detector(c):
    hold_case(c, "cancellation", "cancel", control=True)


def case_revocation(c):
    hold_case(c, "revocation", "revoke", control=False)


def case_cancellation_mark_order(c):
    mark_waits_for_send_accounting(c)
    mark_counts_later_send(c)


class ContentionProbe:
    """Stands in for a record's `send_lock` and reports an acquire that must wait."""

    def __init__(self, lock, waiting):
        self.lock = lock
        self.waiting = waiting

    def __enter__(self):
        if not self.lock.acquire(blocking=False):
            self.waiting.set()
            self.lock.acquire()

    def __exit__(self, *exc):
        self.lock.release()


def mark_waits_for_send_accounting(c):
    # Chunk 0 has reached the client but is not yet counted when mark() starts.
    class GatedSendFixture(Fixture):
        def __init__(self, *args, **kwargs):
            super().__init__(*args, **kwargs)
            self.at_gate = threading.Event()
            self.release_gate = threading.Event()
            # Set when mark() blocks on the send lock, or returns without blocking.
            self.mark_progressed = threading.Event()
            self.gated = False

        def _record_out(self, rec, count):
            through_first_chunk = len(OK_HEAD) + len(encode_chunk(self.chunks[0]))
            if not self.gated and rec.copy()["bytes_out"] + count == through_first_chunk:
                self.gated = True
                # The caller's `with` still releases the real lock it entered.
                rec.send_lock = ContentionProbe(rec.send_lock, self.mark_progressed)
                self.at_gate.set()
                self.release_gate.wait(WAIT_S)
            super()._record_out(rec, count)

    timing = Timing(hold_s=3.0)
    with GatedSendFixture(c.pki, "cancellation", expect=Expect.for_body(BODY), timing=timing) as fx:
        mark_done = threading.Event()
        mark_errors = []

        def run_mark():
            try:
                fx.mark("cancel")
            except Exception as exc:  # noqa: BLE001 - checked by the case thread
                mark_errors.append(exc)
            finally:
                mark_done.set()
                fx.mark_progressed.set()

        marker = threading.Thread(target=run_mark, name="selfcheck-mark", daemon=True)
        try:
            tls = connect(fx)
            send_request(tls, fx)
            head, rest = read_head(tls)
            first = read_chunked(tls, rest, stop_after=1)
            check(len(first) == 1, "first chunk delivered before the mark")
            check(fx.at_gate.wait(WAIT_S), "send accounting reached the gate")
            marker.start()
            check(fx.mark_progressed.wait(WAIT_S), "mark reached the connection")
            check(not mark_done.is_set(), "mark waits for in-flight send accounting")
        finally:
            fx.release_gate.set()
            if marker.ident is not None:
                marker.join(WAIT_S)
        check(not marker.is_alive() and mark_done.is_set() and not mark_errors, "mark completed after the send")
        tls.close()
        check(fx.wait_connection(1, WAIT_S), "connection finished")
        conn = fx.finish()["connections"][0]
        check(fx.app_bytes_in_after("cancel") == 0, "no application byte after the mark")
        check(fx.bytes_out_after("cancel") == 0, "send in flight at the mark counts as before it")
        check(conn["chunks_sent"] == 1 and not conn["terminal_sent"], "reply left open")
        check(fx.evaluate() == [], "gated send evidence matches expectation")


def mark_counts_later_send(c):
    # Positive witness: bytes the fixture sends after mark() are reported exactly.
    class PostMarkSendFixture(Fixture):
        extra = encode_chunk(b"post-mark-witness\n")

        def __init__(self, *args, **kwargs):
            super().__init__(*args, **kwargs)
            self.after_mark = threading.Event()
            self.extra_sent = threading.Event()

        def _b_hold(self, conn, tls, rec):
            if not self._send(tls, rec, OK_HEAD):
                return
            if not self._send(tls, rec, encode_chunk(self.chunks[0])):
                return
            rec.bump("chunks_sent")
            if not self.after_mark.wait(WAIT_S) or self._halted():
                return
            if not self._send(tls, rec, self.extra):
                return
            self.extra_sent.set()
            if self._drain(tls, rec, self.timing.hold_s):
                self._finish_truncated(conn, tls, rec, "hold_expired")

    timing = Timing(hold_s=3.0)
    with PostMarkSendFixture(c.pki, "cancellation", expect=Expect.for_body(BODY), timing=timing) as fx:
        try:
            tls = connect(fx)
            send_request(tls, fx)
            head, rest = read_head(tls)
            first = read_chunked(tls, rest, stop_after=1)
            check(len(first) == 1, "first chunk delivered before the mark")
            fx.mark("cancel")
        finally:
            fx.after_mark.set()
        more = read_chunked(tls, b"", stop_after=1)
        check([data for _, data in more] == [b"post-mark-witness\n"], "post-mark chunk delivered")
        check(fx.extra_sent.wait(WAIT_S), "post-mark send returned")
        tls.close()
        check(fx.wait_connection(1, WAIT_S), "connection finished")
        fx.finish()
        check(fx.app_bytes_in_after("cancel") == 0, "no application byte after the mark")
        check(fx.bytes_out_after("cancel") == len(fx.extra), "detector sees a send after the mark")
        check(fx.evaluate() == [], "post-mark send evidence matches expectation")


def case_truncated_tls(c):
    with Fixture(c.pki, "truncated_tls", expect=Expect.for_body(BODY)) as fx:
        tls = connect(fx)
        send_request(tls, fx)
        head, rest = read_head(tls)
        declared = int([ln for ln in head.split("\r\n") if ln.lower().startswith("content-length")][0].split(":")[1])
        got = rest
        raised = None
        deadline = time.monotonic() + WAIT_S
        try:
            while len(got) < declared:
                got += recv_more(tls, deadline)
        except ssl.SSLEOFError as exc:
            raised = exc
        except EOFError:
            raise Fail("truncation was seen as clean EOF")
        check(raised is not None, "truncation raised a TLS EOF error")
        check(len(got) < declared, "body was cut short")
        tls.close()
        check(fx.wait_connection(1, WAIT_S), "connection finished")
        conn = fx.finish()["connections"][0]
        check(conn["close_kind"] == "truncated_no_close_notify", "server dropped without close_notify")
        check(fx.evaluate() == [], "truncation evidence matches expectation")


def case_redirect(c):
    with Fixture(c.pki, "redirect", expect=Expect.for_body(BODY)) as fx:
        tls = connect(fx)
        send_request(tls, fx)
        head, _ = read_head(tls)
        check(head.startswith("HTTP/1.1 307"), "redirect status")
        check(f"Location: {fx.redirect_location}" in head, "redirect target names a different origin")
        tls.close()
        time.sleep(0.2)  # window in which a second dial would be accepted
        obs = fx.finish()
        check(obs["accepted"] == 1 and not obs["second_dial"], "no second dial")
        check(fx.evaluate() == [], "redirect evidence matches expectation")
        check(REDIRECT_DOMAIN in fx.redirect_location, "redirect uses the synthetic redirect name")
    with Fixture(c.pki, "redirect", expect=Expect.for_body(BODY)) as fx:
        # Control: a client that does dial twice is counted.
        for _ in range(2):
            raw = socket.create_connection((LOOPBACK, fx.port), CONNECT_S)
            raw.close()
        check(fx.wait_accepted(2, WAIT_S), "both dials accepted")
        fx.finish()
        check(fx.observations()["second_dial"], "second dial recorded")
        check("unexpected_connection" in fx.evaluate(), "second dial flagged")


class StubArrival:
    """An accepted socket that only records its close."""

    def __init__(self):
        self.closed = False

    def close(self):
        self.closed = True


def dial_past_the_bound(fx):
    """Real dials that fill the served and the sampled records."""
    kept = MAX_CONNECTIONS + OVERFLOW_SAMPLES
    for _ in range(kept):
        raw = socket.create_connection((LOOPBACK, fx.port), CONNECT_S)
        raw.close()
    check(fx.wait_accepted(kept, WAIT_S), "all dials counted")
    check(fx.wait_connection(kept, WAIT_S), "the last sample is recorded")


def case_bounded_connections(c):
    many = 500
    with Fixture(c.pki, "ok_stream", expect=Expect.for_body(BODY)) as fx:
        dial_past_the_bound(fx)
        workers = len(fx._threads)
        extra = [StubArrival() for _ in range(many)]
        for arrival in extra:
            fx._on_accept(arrival, (LOOPBACK, 40000))
        check(all(x.closed for x in extra), "an arrival past the samples was not closed at once")
        check(workers == MAX_CONNECTIONS and len(fx._threads) == workers, "arrivals past the bound started workers")
        obs = fx.finish()
        total = MAX_CONNECTIONS + OVERFLOW_SAMPLES + many
        check(obs["accepted"] == total and obs["omitted"] == many, "arrivals were not counted exactly")
        check(len(obs["connections"]) == MAX_CONNECTIONS + OVERFLOW_SAMPLES, "record storage grew")
        check(len(fx._recs) == MAX_CONNECTIONS + OVERFLOW_SAMPLES, "record storage grew")
        check(len(json.dumps(obs)) < 16 * 1024, "the snapshot grew with the arrivals")
        overflow = sorted(x["index"] for x in obs["connections"] if x["overflow"])
        check(overflow == [MAX_CONNECTIONS + 1, MAX_CONNECTIONS + 2], "both detailed samples are kept")
        check("unexpected_connection" in fx.evaluate(), "extra dials flagged")
    # A foreign peer past the bound is still refused and still fails the evidence.
    fx = Fixture(c.pki, "ok_stream")
    fx.start()
    try:
        dial_past_the_bound(fx)
        foreign = StubArrival()
        fx._on_accept(foreign, ("192.0.2.1", 40000))
        check(foreign.closed and fx.snapshot()["omitted"] == 1, "the foreign arrival was kept open or recorded")
    finally:
        fx.stop()
    try:
        fx.observations()
    except ObservationError as exc:
        check("non_loopback_peer" in str(exc), "the foreign peer was not reported")
    else:
        raise Fail("evidence with a foreign peer was readable")


def case_fail_closed(c):
    fx = Fixture(c.pki, "ok_stream", expect=Expect.for_body(BODY))
    fx.start()
    try:
        try:
            fx.observations()
        except ObservationError:
            pass
        else:
            raise Fail("evidence readable before stop")
        tls = connect(fx)
        try:
            tls.sendall(request_head(fx, 0, extra=b"X-Pad: " + b"a" * (20 * 1024) + b"\r\n"))
        except OSError:
            pass
        tls.close()
        check(fx.wait_connection(1, WAIT_S), "oversized head connection finished")
        raw = socket.create_connection((LOOPBACK, fx.port), CONNECT_S)
        raw.sendall(b"GET / HTTP/1.1\r\n\r\n")
        raw.close()
        check(fx.wait_connection(2, WAIT_S), "plain bytes connection finished")
    finally:
        fx.stop()
    conns = fx.observations()["connections"]
    check(conns[0]["request_error"] == "head_too_large", "oversized head recorded as an error")
    check(not conns[1]["handshake_completed"] and conns[1]["app_bytes_in"] == 0, "plain bytes are not application data")
    check(conns[1]["handshake_error"] is not None, "plain bytes fail the handshake")
    check("c1:request_error" in fx.evaluate(), "evaluation flags the request error")
    for bad in ("nope",):
        try:
            Fixture(c.pki, bad)
        except FixtureError:
            pass
        else:
            raise Fail("unknown scenario accepted")
    for bad_port in (-1, 70000, "80", True):
        try:
            Fixture(c.pki, "ok_stream", port=bad_port)
        except FixtureError:
            pass
        else:
            raise Fail("bad port accepted")


def case_timing_units(c):
    defaults = Timing()
    defaults.validate()
    check(defaults.trickle_max_bytes == 200, "trickle byte default preserved")
    check(defaults.chunk_gap_s == 0.05 and defaults.hold_s == 5.0, "seconds defaults preserved")
    Timing(trickle_max_bytes=MAX_TRICKLE_BYTES).validate()
    Timing(trickle_max_bytes=1).validate()
    Timing(hold_s=MAX_TIMING_S).validate()
    check(MAX_TRICKLE_BYTES > MAX_TIMING_S, "byte ceiling is independent of seconds")
    bad = (
        {"trickle_max_bytes": MAX_TRICKLE_BYTES + 1},
        {"trickle_max_bytes": 24.0},
        {"trickle_max_bytes": 0},
        {"trickle_max_bytes": -1},
        {"trickle_max_bytes": True},
        {"trickle_max_bytes": "24"},
        {"hold_s": MAX_TIMING_S + 0.1},
        {"hold_s": 0},
        {"hold_s": True},
        {"delay_s": None},
    )
    for kwargs in bad:
        try:
            Timing(**kwargs).validate()
        except FixtureError as exc:
            check(str(exc) == "bad_timing", "timing rejected with its reason")
        else:
            raise Fail(f"bad timing accepted: {next(iter(kwargs))}")


def case_safe_diagnostic(c):
    check(_safe_reason(FixtureError("bad_timing")) == "bad_timing", "known reason shown")
    check(_safe_reason(FixtureError("c1:request_error,x")) == "c1:request_error,x", "joined reasons shown")
    check(_safe_reason(FixtureError("Secret=abc /home/x")) == "unrecognized", "free text hidden")
    check(_safe_reason(FixtureError("a" * 200)) == "unrecognized", "oversized text hidden")


def case_internal_fault(c):
    class Broken(Fixture):
        def _send(self, tls, rec, data):  # simulated observation fault
            raise RuntimeError("injected")

    fx = Broken(c.pki, "ok_stream", expect=Expect.for_body(BODY))
    fx.start()
    try:
        tls = connect(fx)
        send_request(tls, fx)
        try:
            read_head(tls, timeout=1.0)
        except (EOFError, OSError):
            pass
        tls.close()
        fx.wait_connection(1, WAIT_S)
    finally:
        fx.stop()
    try:
        fx.observations()
    except ObservationError:
        pass
    else:
        raise Fail("internal fault did not fail closed")


class CountedThread(threading.Thread):
    """A handle that records every join's bound, and can refuse to start."""

    def __init__(self, refuse, **kwargs):
        super().__init__(**kwargs)
        self.refuse, self.joins = refuse, []

    def start(self):
        if self.refuse:
            raise RuntimeError("no thread")
        super().start()

    def join(self, timeout=None):
        self.joins.append(timeout)
        super().join(timeout)


def joined_within_bounds(handle):
    return bool(handle.joins) and all(t is not None and 0 <= t <= JOIN_S for t in handle.joins)


class CountedArrival:
    def __init__(self):
        self.closes = 0

    def close(self):
        self.closes += 1


@contextlib.contextmanager
def counted_endpoints():
    """Counts the closes that reach the fixture's listener and its accepted
    sockets, raw or after they moved to TLS. Yields the counts and the TLS class
    a started fixture's context must use."""
    module, closes = sys.modules[Fixture.__module__], collections.Counter()

    class Accepted(socket.socket):
        def close(self):
            closes["accepted"] += 1
            super().close()

    class Secured(ssl.SSLSocket):
        def close(self):
            closes["accepted"] += 1
            super().close()

    class Listener(socket.socket):
        def close(self):
            closes["listener"] += 1
            super().close()

        def accept(self):
            raw, peer = super().accept()
            return Accepted(raw.family, raw.type, raw.proto, fileno=raw.detach()), peer

    real = module.socket
    module.socket = types.SimpleNamespace(**{**vars(real), "socket": Listener})
    try:
        yield closes, Secured
    finally:
        module.socket = real


def no_evidence(fx, wanted):
    try:
        fx.observations()
    except ObservationError as exc:
        check(wanted in str(exc), "the refusal was not recorded")
    else:
        raise Fail("evidence readable after a refused start")


def case_refused_acceptor(c):
    handles = []

    def refused(**kwargs):
        handles.append(CountedThread(True, **kwargs))
        return handles[-1]

    with counted_endpoints() as (closes, _):
        fx = Fixture(c.pki, "ok_stream", thread=refused)
        try:
            fx.start()
        except RuntimeError:
            pass
        else:
            raise Fail("a refused acceptor was not raised")
        check(closes["listener"] == 1 and fx._listener is None, "the listener was not closed once")
        check(fx._acceptor is None and not fx._threads, "an unstarted thread was published")
        fx.stop()  # joining an unstarted thread would raise
        check(closes["listener"] == 1, "the listener was closed again")
    check(len(handles) == 1 and handles[0].joins == [], "the refused handle was joined")
    no_evidence(fx, "acceptor_not_started")


def case_refused_worker(c):
    refusing, handles = threading.Event(), []

    def thread(**kwargs):
        handles.append(CountedThread(refusing.is_set(), **kwargs))
        return handles[-1]

    with counted_endpoints() as (closes, secured):
        fx = Fixture(c.pki, "ok_stream", expect=Expect.for_body(BODY), thread=thread)
        fx.start()
        arrival = CountedArrival()
        try:
            fx._ctx.sslsocket_class = secured
            tls = connect(fx)
            send_request(tls, fx)
            read_head(tls, timeout=WAIT_S)
            tls.close()
            check(fx.wait_connection(1, WAIT_S), "the earlier connection is served")
            refusing.set()
            fx._on_accept(arrival, (LOOPBACK, 40000))
            check(arrival.closes == 1, "the refused connection was not closed once")
            check(fx.wait_connection(2, 0), "the refused connection is not finished")
            check(len(fx._threads) == 1 and len(fx._conns) == 1, "an unstarted worker was published")
        finally:
            fx.stop()
        check(arrival.closes == 1, "stop closed the refused connection again")
        check((closes["listener"], closes["accepted"]) == (1, 1), "an owned endpoint was not closed once")
    acceptor, served, rejected = handles
    check(rejected.joins == [], "the refused handle was joined")
    check(joined_within_bounds(acceptor) and joined_within_bounds(served), "a started thread was not joined")
    check(not any(t.is_alive() for t in handles), "a thread survived")
    no_evidence(fx, "conn2:thread_not_started")


CASES = (
    case_ok_stream,
    case_sni_detector,
    case_wrong_san,
    case_expired,
    case_unknown_ca,
    case_unknown_ca_trusts_other,
    case_handshake_stall,
    case_blocked_upload,
    case_delayed_head,
    case_metadata_trickle,
    case_slow_payload,
    case_late_deadline,
    case_cancellation,
    case_cancellation_detector,
    case_revocation,
    case_truncated_tls,
    case_redirect,
    case_bounded_connections,
    case_fail_closed,
    case_internal_fault,
    case_timing_units,
    case_safe_diagnostic,
    case_cancellation_mark_order,
    case_refused_acceptor,
    case_refused_worker,
)


class Context:
    def __init__(self, pki):
        self.pki = pki


def _safe_reason(exc):
    reason = str(exc)
    return reason if SAFE_REASON.match(reason) else "unrecognized"


def run_case(ctx, case):
    name = case.__name__
    baseline = threading.active_count()
    started = time.monotonic()
    try:
        case(ctx)
        elapsed = time.monotonic() - started
        check(elapsed < CASE_LIMIT_S, f"case bounded ({elapsed:.1f}s)")
        check(threading.active_count() <= baseline, "all fixture threads joined")
    except Fail as exc:
        failures.append(f"{name}: {exc}")
    except FixtureError as exc:
        failures.append(f"{name}: {type(exc).__name__}({_safe_reason(exc)})")
    except Exception as exc:  # noqa: BLE001 - report type only, never payload
        failures.append(f"{name}: {type(exc).__name__}")
    else:
        print(f"PASS {name}", flush=True)
        return
    print(f"FAIL {name}: {failures[-1].split(': ', 1)[1]}", flush=True)


def main(argv):
    own = None
    if len(argv) == 3 and argv[1] == "--dir":
        work = pathlib.Path(argv[2])
    elif len(argv) == 1:
        own = tempfile.mkdtemp(prefix="loopback-tls-")
        work = pathlib.Path(own)
    else:
        print("usage: selfcheck.py [--dir EMPTY_DIR]", file=sys.stderr)
        return 2
    try:
        pki = Pki.generate(work)
        ctx = Context(pki)
        for case in CASES:
            run_case(ctx, case)
    finally:
        if own is not None:
            shutil.rmtree(own, ignore_errors=True)
    if failures:
        print(f"{len(failures)} of {len(CASES)} cases failed", flush=True)
        return 1
    print(f"all {len(CASES)} cases passed", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
