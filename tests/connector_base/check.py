"""Gate for the connector base (docs/migration/noko-connector-base.md, section 9).

usage: check.py proofs <vectors> <replay> <dir>
       check.py run <driver> <noko> <dir>
       check.py case <driver> <noko> <dir> <name>...

Expected values are written by hand from the design. The TLS server on
127.0.0.1 is the authority for what was sent. Every secret starts with
"canary-" and no canary may reach output, an argument list or a file other than
a record. Nothing outside <dir> is written and nothing leaves the machine:
every name is either mapped to loopback by a grant, answered by an injected
resolver with a refused address, or is "localhost".
"""
from email.utils import formatdate
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import time

ROOT = Path(__file__).resolve().parents[2]
HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(ROOT / "tests/provider_transport/loopback_tls"))
from evidence import (arguments, collect, credit, equal, exited, hand, report, require, run_suite, same,  # noqa: E402
                      select, self_test, teardown)
from pki import Pki  # noqa: E402
from server import Server, reply  # noqa: E402
from source import altered, procedure_lines  # noqa: E402

API, OTHER, GMAIL = "api.connector.test", "other.connector.test", "gmail.googleapis.com"
BEARER = "canary-access-1"
REFRESH = "canary-refresh-1"
# Sensitive comparisons name these, so that a traceback shows no value.
BEARER_HEADER = "Bearer " + BEARER
REFRESHED_HEADER = "Bearer canary-access-2"
# The one POST that a refresh of the fixture record sends.
REFRESH_REQUEST = ("POST", "/token", ("grant_type=refresh&token=" + REFRESH).encode())
# How long the two clients of atomic_reads may wait for each other.
READS, WRITES = 2000, 200
SECRET_LIMIT = 16 * 1024  # odin/connectors/secret, MAX_BYTES
NOW = 1_000_000_000
PROCESS_LIMIT = 1800


class Run:
    def __init__(self, driver, noko, directory):
        self.driver, self.noko = Path(driver).resolve(), Path(noko).resolve()
        self.dir = Path(directory).resolve()
        self.dir.mkdir(parents=True, mode=0o700, exist_ok=False)
        self.pki = {}
        for name in (API, OTHER, GMAIL):
            home = self.dir / ("pki-" + name)
            home.mkdir(mode=0o700)
            self.pki[name] = Pki.generate(home, domain=name)
        self.roots = [str(p.ca_pem) for p in self.pki.values()]

    def server(self, host=API, script=None, leaf="good", **extra):
        return Server(*self.pki[host].leaves[leaf], script=script, **extra)


class Case:
    def __init__(self, run, name):
        self.run, self.name = run, name
        self.dir = run.dir / name
        self.dir.mkdir(mode=0o700)
        self.calls = 0
        self.processes = []  # started and not yet reaped

    def close(self):
        teardown(self.processes, [], PROCESS_LIMIT)

    def config(self, **values):
        base = {"hosts": [API, OTHER], "roots": self.run.roots, "grants": [], "now": NOW, "expect": -1}
        base.update(values)
        self.calls += 1
        path = self.dir / f"config-{self.calls}.json"
        path.write_text(json.dumps(base))
        return path

    def command(self, operation, config):
        return [str(self.run.driver), operation, str(config)]

    def environment(self):
        return {"HOME": str(self.dir), "TMPDIR": str(self.dir), "PATH": "/usr/bin:/bin"}

    def start(self, operation, secrets=None, **values):
        config = self.config(**values)
        payload = json.dumps(secrets or {"access": BEARER}).encode()  # fails before there is a child
        process = subprocess.Popen(self.command(operation, config), cwd=self.dir, env=self.environment(),
                                   stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
        return hand(self.processes, process, payload)

    def finish(self, process, code=0):
        out, err = collect(self.processes, process, PROCESS_LIMIT)
        require(b"canary" not in out + err, "a secret reached the output")
        if code is not None:
            exited(process.returncode, code, err)
        return out, err

    def drive(self, operation, secrets=None, **values):
        out, _ = self.finish(self.start(operation, secrets, **values))
        result = json.loads(out)
        for key in ("waits", "dialed", "steps", "accounts"):
            result[key] = result.get(key) or []
        return result


def grant(server, host=API, plain=False):
    return {"host": host, "port": server.port, "plain": plain}


def bearer(**values):
    return {"credential_host": API, "url": f"https://{API}/x", **values}


def wait_for(check, what, limit=60):
    end = time.monotonic() + limit
    while not check():
        require(time.monotonic() < end, "timed out waiting for " + what)
        time.sleep(0.005)


# A. Transport over real sockets.

def get_bearer(c):
    with c.run.server(script=[reply(body=b"hello")]) as api:
        r = c.drive("fetch", grants=[grant(api)], **bearer())
        equal((r["code"], r["status"], r["body"]), ("None", 200, "hello"), "GET")
        same(api.header_values("authorization"), [[BEARER_HEADER]], "bearer once")
        equal(api.header_values("host"), [[API]], "host")
        equal(api.header_values("accept-encoding"), [[]], "no accept-encoding")


def tls_refused(c):
    for label, leaf, system in (("another name", "wrong_san", False), ("expired", "expired", False),
                                ("unknown CA", "unknown_ca", False), ("system roots", "good", True)):
        with c.run.server(leaf=leaf) as api:
            r = c.drive("fetch", grants=[grant(api)], system_roots=system, **bearer())
            equal((r["code"], r["delivery"]), ("Tls_Validation", "Not_Sent"), label)
            same(api.requests, [], label + ": plaintext")


def address_refused(c):
    refused = [["127.0.0.1"], ["10.0.0.1"], ["169.254.169.254"], ["::1"], ["fe80::1"],
               ["8.8.8.8", "10.0.0.1"], ["10.0.0.1", "8.8.8.8"]]
    for addresses in refused:
        r = c.drive("fetch", resolve={API: addresses}, url=f"https://{API}/x")
        refusal = (r["code"], r["delivery"], r["dialed"])
        if addresses == ["127.0.0.1"]:
            credit(refusal == ("Address_Refused", "Not_Sent", []), {"address_refused/loopback/dialed": lambda:
                   len(r["dialed"]) == 1 and "127.0.0.1" in str(r["dialed"][0])}, "loopback is not dialed")
        equal(refusal, ("Address_Refused", "Not_Sent", []), str(addresses))
    r = c.drive("fetch", hosts=["localhost"], url="https://localhost/x")
    equal((r["code"], r["dialed"]), ("Address_Refused", []), "native localhost")
    with c.run.server(script=[reply(302, headers=[("Location", f"https://{OTHER}/y")])]) as api:
        r = c.drive("fetch", grants=[grant(api)], resolve={OTHER: ["10.0.0.1"]}, redirects=3, url=f"https://{API}/x")
        equal((r["code"], len(r["dialed"]), len(api.requests)), ("Address_Refused", 1, 1), "redirect to private")


def redirect_credential(c):
    with c.run.server(OTHER, [reply(body=b"there")]) as other:
        with c.run.server(script=[reply(302, headers=[("Location", f"https://{OTHER}/y")])]) as api:
            r = c.drive("fetch", grants=[grant(api), grant(other, OTHER)], redirects=3, **bearer())
            equal((r["code"], r["status"], r["hops"], r["body"]), ("None", 200, 1, "there"), "api to other")
            same(api.header_values("authorization"), [[BEARER_HEADER]], "api saw the bearer")
            seen = other.header_values("authorization")
            credit(seen == [[]], {"redirect_credential/other-host/bearer": lambda: seen == [["Bearer " + BEARER]]},
                   "other saw no bearer")
    with c.run.server(script=[reply(302, headers=[("Location", f"https://{OTHER}/y")]), reply()]) as api:
        with c.run.server(OTHER, [reply(302, headers=[("Location", f"https://{API}/z")])]) as other:
            r = c.drive("fetch", grants=[grant(api), grant(other, OTHER)], redirects=3, headers=[["X-Trace", "1"], ["Accept", "a/b"]], **bearer())
            equal((r["code"], r["hops"]), ("None", 2), "api, other, api")
            seen = api.header_values("authorization") + other.header_values("authorization")
            same(seen, [[BEARER_HEADER], [], []], "bearer only in the first request")
            equal(api.header_values("x-trace"), [["1"], []], "other headers stay removed")
            equal(other.header_values("accept"), [["a/b"]], "accept travels")


def redirect_refused(c):
    rows = [("http://", f"http://{API}/y", "Redirect_Refused", {}, 302),
            ("unlisted host", "https://evil.connector.test/y", "Host_Refused", {}, 302),
            ("307 with a body", f"https://{API}/y", "Redirect_Refused", {"method": "POST", "body": "b"}, 307),
            ("relative path", "y", "Redirect_Refused", {}, 302)]
    for label, location, code, extra, status in rows:
        with c.run.server(script=[reply(status, headers=[("Location", location)])]) as api:
            r = c.drive("fetch", grants=[grant(api)], redirects=3, **bearer(**extra))
            equal((r["code"], r["delivery"], len(api.requests)), (code, "Answered", 1), label)
    with c.run.server(script=[reply(302, headers=[("Location", "/y")])]) as api:
        r = c.drive("fetch", grants=[grant(api)], **bearer())
        equal((r["code"], r["status"], len(api.requests)), ("None", 302, 1), "redirects off")
    with c.run.server(script=[reply(303, headers=[("Location", "/y")]), reply()]) as api:
        r = c.drive("fetch", grants=[grant(api)], redirects=1, **bearer(method="POST", body="b"))
        equal([(q["method"], q["body"]) for q in api.requests], [("POST", b"b"), ("GET", b"")], "303 becomes GET")


def redirect_limit(c):
    with c.run.server(script=[reply(302, headers=[("Location", "/again")])]) as api:
        r = c.drive("fetch", grants=[grant(api)], redirects=3, **bearer())
        equal((r["code"], len(api.requests), r["hops"]), ("Redirect_Limit", 4, 3), "endless redirect")


def invalid_request(c):
    with c.run.server() as api:
        rows = [("authorization", bearer(headers=[["Authorization", "x"]])),
                ("cookie", bearer(headers=[["Cookie", "x"]])),
                ("host", bearer(headers=[["host", "x"]])),
                ("key header", bearer(headers=[["Idempotency-Key", "x"]])),
                ("another host's credential", bearer(credential_host=OTHER)),
                ("any host with a credential", bearer(any_host=True))]
        for label, values in rows:
            r = c.drive("fetch", grants=[grant(api)], **values)
            equal((r["code"], r["dialed"]), ("Invalid_Request", []), label)
        for label, url in (("IP literal", "https://127.0.0.1/x"), ("another port", f"https://{API}:8443/x"),
                           ("plain", f"http://{API}/x"), ("unlisted", "https://evil.connector.test/")):
            r = c.drive("fetch", hosts=[API, "127.0.0.1"], url=url)
            equal((r["code"], r["dialed"]), ("Host_Refused", []), label)
        equal(api.connections, 0, "no connection")


def cancel_time(c):
    # The clock of a cancellation starts when the request or connection has arrived, so that a
    # busy machine cannot cancel earlier than the state under test.
    def cancelled(r, what):
        require(r["elapsed_ms"] >= 300 and 0 <= r["cancel_lag_ms"] <= 700, f"{what}: {r['elapsed_ms']} ms, "
                f"{r['cancel_lag_ms']} ms after the cancellation")

    at = c.dir / "request"
    with c.run.server(script=[reply(silent=True)], arrived=at) as api:
        r = c.drive("fetch", grants=[grant(api)], cancel_ms=300, cancel_after=str(at), head_ms=10_000, **bearer())
        equal((r["code"], r["delivery"]), ("Cancelled", "Unknown"), "silent after the request")
        cancelled(r, "silent after the request")
    at = c.dir / "connection"
    with c.run.server(silent_handshake=True, arrived=at) as api:
        r = c.drive("fetch", grants=[grant(api)], cancel_ms=300, cancel_after=str(at), head_ms=10_000, **bearer())
        equal((r["code"], r["delivery"]), ("Cancelled", "Not_Sent"), "silent handshake")
        cancelled(r, "silent handshake")
    with c.run.server(script=[reply(body=b"x" * 100, trickle=0.1)]) as api:
        r = c.drive("fetch", grants=[grant(api)], total_ms=1000, **bearer())
        equal(r["code"], "Timeout", "trickle")
        require(1000 <= r["elapsed_ms"] <= 2000, f"timeout after {r['elapsed_ms']} ms")
    at = c.dir / "retry"
    with c.run.server(script=[reply(503, headers=[("Retry-After", "20")])], arrived=at) as api:
        r = c.drive("fetch", grants=[grant(api)], cancel_ms=300, cancel_after=str(at), attempts=3, **bearer())
        equal((r["code"], len(api.requests)), ("Cancelled", 1), "cancel in a retry wait")
        cancelled(r, "cancel in a retry wait")


def limits(c):
    for chunked in (False, True):
        with c.run.server(script=[reply(body=b"a" * 1025, chunked=chunked)]) as api:
            r = c.drive("fetch", grants=[grant(api)], body_limit=1024, **bearer())
            equal(r["code"], "Too_Large", f"1025 bytes chunked={chunked}")
    with c.run.server(script=[reply(body=b"a" * 1024)]) as api:
        r = c.drive("fetch", grants=[grant(api)], body_limit=1024, **bearer())
        equal((r["code"], r["body_len"]), ("None", 1024), "exactly the limit")
    with c.run.server(script=[reply(headers=[("X-Big", "a" * 70_000)])]) as api:
        r = c.drive("fetch", grants=[grant(api)], **bearer())
        require(r["code"] in ("Protocol", "Too_Large") and r["body_len"] == 0, f"huge head: {r['code']}")
    with c.run.server(script=[reply(body=b"zz", headers=[("Content-Encoding", "gzip")])]) as api:
        r = c.drive("fetch", grants=[grant(api)], **bearer())
        equal(r["code"], "Encoding", "gzip")


def download(c):
    body = os.urandom(64 * 1024 * 1024)
    target = c.dir / "big.bin"
    with c.run.server(script=[reply(body=body)]) as api:
        r = c.drive("fetch", grants=[grant(api)], download=str(target), body_limit=100 * 1024 * 1024, **bearer())
        equal((r["code"], r["status"], r["bytes"]), ("None", 200, len(body)), "64 MiB")
        equal(hashlib.sha256(target.read_bytes()).hexdigest(), hashlib.sha256(body).hexdigest(), "content")
        equal(target.stat().st_mode & 0o7777, 0o600, "mode")
        require(r["rss_growth"] < 16 * 1024 * 1024, f"resident memory grew {r['rss_growth']}")
    before = target.read_bytes()[:64]
    with c.run.server() as api:
        r = c.drive("fetch", grants=[grant(api)], download=str(target), **bearer())
        equal((r["code"], api.connections), ("File", 0), "existing target")
        equal(target.read_bytes()[:64], before, "target unchanged")
    target.unlink()
    small = b"q" * 200_000
    for label, action, code, status in (("cut at half", reply(body=small, cut_after=len(small) // 2), "Io", 200),
                                        ("not found", reply(404, b"no"), "None", 404),
                                        ("partial content", reply(206, b"pp"), "Protocol", 206)):
        with c.run.server(script=[action]) as api:
            r = c.drive("fetch", grants=[grant(api)], download=str(target), **bearer())
            equal((r["code"], r["status"]), (code, status), label)
            require(not target.exists(), label + ": target left")
            equal(sorted(p.name for p in c.dir.glob(".*part")), [], label + ": part file left")
    # A retried download starts again at zero.
    with c.run.server(script=[reply(body=small, cut_after=100_000), reply(body=b"done")]) as api:
        r = c.drive("fetch", grants=[grant(api)], download=str(target), attempts=2, record_waits=True, **bearer())
        equal((r["code"], r["bytes"], target.read_bytes()), ("None", 4, b"done"), "retried download")


def pages(c):
    for label, cursors, steps in (("three pages", {"": "a", "a": "b", "b": ""}, ["More", "More", "Done"]),
                                  ("repeated cursor", {"": "a", "a": "a"}, ["More", "Cycle"])):
        def script(request, cursors=cursors):
            return reply(body=cursors[request["path"].split("cursor=")[1]].encode())
        with c.run.server(script=script) as api:
            r = c.drive("pages", grants=[grant(api)], max_pages=10, **bearer())
            equal(r["steps"], steps, label)
    with c.run.server(script=lambda q: reply(body=(q["path"] + "x").split("cursor=")[1].encode())) as api:
        r = c.drive("pages", grants=[grant(api)], max_pages=3, **bearer())
        equal(r["steps"], ["More", "More", "Limit"], "page limit")


# B. Retry, waits recorded by the injected sleep.

def retry_table(c):
    lost = reply(close=True)
    date = formatdate(NOW + 3, usegmt=True)
    after = lambda status, value: reply(status, headers=[("Retry-After", value)])
    rows = [
        ("GET 503 503 200", [reply(503), reply(503), reply()], {"attempts": 3}, 3, [500, 1000], ("None", 200)),
        ("GET 503 x3", [reply(503)], {"attempts": 3}, 3, [500, 1000], ("None", 503)),
        ("429 Retry-After 2", [after(429, "2"), reply()], {"attempts": 3}, 2, [2000], ("None", 200)),
        ("503 with a date", [after(503, date), reply()], {"attempts": 3, "wall": NOW}, 2, [3000], ("None", 200)),
        ("429 Retry-After 120", [after(429, "120")], {"attempts": 3}, 1, [], ("Rate_Limited", 429)),
        ("POST 503 without key", [reply(503), reply()], {"attempts": 3, "method": "POST", "body": "b"}, 1, [], ("None", 503)),
        ("POST lost without key", [lost, reply()], {"attempts": 3, "method": "POST", "body": "b"}, 1, [], ("Io", 0)),
        ("POST with a key", [reply(503), reply()], {"attempts": 3, "method": "POST", "body": "b", "key": "k-1"}, 2, [500], ("None", 200)),
        ("GET 500", [reply(500), reply()], {"attempts": 3}, 1, [], ("None", 500)),
        ("GET 404", [reply(404), reply()], {"attempts": 3}, 1, [], ("None", 404)),
        ("stream then lost", [reply(body=b"x" * 100, cut_after=10), reply()], {"attempts": 3, "stream": True}, 1, [], ("Io", 200)),
    ]
    for label, script, values, requests, waits, (code, status) in rows:
        with c.run.server(script=script) as api:
            r = c.drive("fetch", grants=[grant(api)], record_waits=True, **bearer(**values))
            got = (len(api.requests), r["waits"], r["code"], r["status"])
            if label == "POST lost without key":
                # A complete 503 returns before the retry decision; only a lost response reaches it.
                wire = [(q["method"], q["path"], q["body"]) for q in api.requests]
                keys = api.header_values("idempotency-key")
                once = [("POST", "/x", b"b")]
                credit(got == (requests, waits, code, status) and wire == once and keys == [[]],
                       {"retry_table/post-lost-without-key/repeated":
                        lambda: got == (2, [500], "None", 200) and wire == once * 2 and keys == [[], []]},
                       "a lost POST is not repeated")
            equal(got, (requests, waits, code, status), label)
            if label == "429 Retry-After 120":
                equal(r["retry_after"], 120, label)
            if label == "POST lost without key":
                equal(r["delivery"], "Unknown", label)
            if label == "POST with a key":
                equal(api.header_values("idempotency-key"), [["k-1"], ["k-1"]], label)
            if label == "stream then lost":
                equal(r["stream_bytes"], 10, label)


# C. The store with real processes.

def put(c, account="work", expires=100, service="gmail", **values):
    r = c.drive("put", {"access": BEARER, "refresh": REFRESH}, root=str(c.dir / "store"), service=service,
                account=account, expires_at=expires, subject="seed", **values)
    equal(r["status_text"], "ok", "put")
    return r["generation"]


def inspect(c, account="work", service="gmail"):
    return c.drive("inspect", root=str(c.dir / "store"), service=service, account=account)


def token_reply(number, delay=0.3):
    return reply(body=json.dumps({"access_token": f"canary-access-{number}", "expires_in": 3600}).encode(), delay=delay)


def acquire_values(c, server, account="work", **values):
    return {"root": str(c.dir / "store"), "service": "gmail", "account": account,
            "token_url": f"https://{API}/token", "grants": [grant(server)], **values}


def acquire_six(c, server, **values):
    processes = [c.start("acquire", **acquire_values(c, server, **values)) for _ in range(6)]
    return [json.loads(c.finish(p)[0]) for p in processes]


def record_paths(c):
    return sorted(p.name for p in (c.dir / "store/gmail").iterdir())


def token_digest(number):
    return hashlib.sha256(f"canary-access-{number}".encode()).hexdigest()


def sent_requests(server):
    return [(r["method"], r["path"], r["body"]) for r in server.requests]


def leases(results, number, generation, label):
    """Every client holds the scripted token of that number at that generation."""
    got = [(r["status_text"], r["generation"], r["access_sha"]) for r in results]
    same(got, [("ok", generation, token_digest(number))] * len(results), label)


def single_refresh(c):
    put(c)
    with c.run.server(script=[token_reply(2), token_reply(3)]) as tokens:
        results = acquire_six(c, tokens)
        sent = sent_requests(tokens)
        credit(len(sent) == 1, {"single_refresh/six-clients/refreshed-again": lambda:
               len(sent) > 1 and set(sent) == {REFRESH_REQUEST}}, "one token request")
        same(sent, [REFRESH_REQUEST], "refresh request")
        leases(results, 2, 2, "six leases")
        results = acquire_six(c, tokens, rejected=2)
        equal(len(tokens.requests), 2, "one request for a rejected generation")
        same(sent_requests(tokens), [REFRESH_REQUEST] * 2, "request after a rejection")
        leases(results, 3, 3, "leases after a rejection")
    put(c, "killed")
    with c.run.server(script=[reply(silent=True), token_reply(4, 0)]) as tokens:
        holder = c.start("acquire", **acquire_values(c, tokens, "killed"))
        wait_for(lambda: tokens.requests, "the holder's request")
        waiter = c.start("acquire", **acquire_values(c, tokens, "killed"))
        time.sleep(0.3)
        holder.kill()
        c.finish(holder, None)
        result = json.loads(c.finish(waiter)[0])
        equal(len(tokens.requests), 2, "holder killed")
        same(sent_requests(tokens), [REFRESH_REQUEST] * 2, "requests of holder and waiter")
        leases([result], 4, 2, "lease of the waiter")
        equal([n for n in record_paths(c) if n.endswith(".tmp")], [], "leftover temporary file")
    put(c, "gone")
    with c.run.server(script=[reply(400, b'{"error":"invalid_grant"}', delay=0.3)]) as tokens:
        results = acquire_six(c, tokens, account="gone")
        equal((len(tokens.requests), {r["status_text"] for r in results}), (1, {"login required"}), "invalid_grant")


def cancelled_atomically(driver_text):
    """The cancellation callback of an acquisition reads the flag, which the
    watcher thread writes, with an atomic load."""
    body = procedure_lines(driver_text, "acquisition")
    reads = [line for line in body if "cancel.flag" in line]
    return len(reads) == 1 and "sync.atomic_load(&cancel.flag)" in reads[0]


def atomic_control():
    text = (HERE / "driver/main.odin").read_text()
    require(cancelled_atomically(text), "the acquisition callback reads the cancellation flag plainly")
    plain = altered(text, "return sync.atomic_load(&cancel.flag) != 0", "return cancel.flag != 0")
    require(not cancelled_atomically(plain), "accepted a plain read of the cancellation flag")


def lock_wait(c):
    atomic_control()
    put(c)
    with c.run.server(script=[token_reply(2, 3)]) as tokens:
        holder = c.start("acquire", **acquire_values(c, tokens))
        wait_for(lambda: tokens.requests, "the holder's request")
        busy = c.drive("acquire", **acquire_values(c, tokens, wait_ms=300))
        equal(busy["status_text"], "busy", "slower than the wait")
        cancelled = c.drive("acquire", **acquire_values(c, tokens, cancel_ms=200))
        equal(cancelled["status_text"], "cancelled", "cancel while waiting")
        require(0 <= cancelled["cancel_lag_ms"] < 500, f"cancel took {cancelled['cancel_lag_ms']} ms")
        equal(json.loads(c.finish(holder)[0])["status_text"], "ok", "holder")
        equal(len(tokens.requests), 1, "one request")


def files_holding(directory, needle):
    return [p for p in directory.rglob("*") if p.is_file() and needle in p.read_bytes()]


def revoke(c):
    put(c)

    def script(request):
        if request["path"] == "/revoke":
            return reply()
        return token_reply(2, 1.5)

    with c.run.server(script=script) as tokens:
        url = f"https://{API}/revoke"
        holder = c.start("acquire", **acquire_values(c, tokens))
        wait_for(lambda: tokens.requests, "the refresh request")
        r = c.drive("revoke", **acquire_values(c, tokens, revoke_url=url))
        equal(r["status_text"], "ok", "revoke")
        c.finish(holder)
        state = inspect(c)["state"]
        credit(state == "Revoked", {"revoke/during-refresh/overwritten": lambda:
               state == "Active" and files_holding(c.dir / "store", b"canary") != []}, "state after revoke")
        equal(files_holding(c.dir / "store", b"canary"), [], "token bytes after revoke")
        equal(c.drive("acquire", **acquire_values(c, tokens))["status_text"], "revoked", "acquire after revoke")
    put(c, "failing")
    with c.run.server(script=[reply(500)]) as tokens:
        r = c.drive("revoke", **acquire_values(c, tokens, "failing", revoke_url=f"https://{API}/revoke"))
        equal((r["status_text"], len(tokens.requests)), ("remote revoke failed", 1), "remote failure")
        equal(files_holding(c.dir / "store", b"canary"), [], "token bytes gone")


def refused_grants(c):
    """A supplied field that cannot become a secret refuses the whole put."""
    store = c.dir / "store"
    for field in ("access", "refresh", "client_private"):
        supplied = {"access": BEARER, "refresh": REFRESH, "client_private": "canary-client"}
        supplied[field] = "canary-" + "x" * SECRET_LIMIT
        out, err = c.finish(c.start("put", supplied, root=str(store), service="gmail", account="refused",
                                    expires_at=100, subject="seed"), 2)
        require(out == b"" and err.startswith(b"driver:"), field + ": refused grant")
        require(not (store / "gmail/refused.cred").exists(), field + ": stored")


def accounts(c):
    refused_grants(c)
    put(c, "work")
    put(c, "home")
    store = str(c.dir / "store")
    equal(c.drive("list", root=store, service="gmail")["accounts"], ["home", "work"], "both listed")
    equal(put(c, "home"), 2, "independent generations")
    equal(c.drive("delete", root=store, service="gmail", account="home")["status_text"], "ok", "delete")
    equal(c.drive("list", root=store, service="gmail")["accounts"], ["work"], "other kept")
    equal(inspect(c, "work")["generation"], 1, "work unchanged")
    equal(inspect(c, "home")["status_text"], "absent", "deleted")
    r = c.drive("put", {"access": BEARER}, root=store, service="gmail", account="work", expires_at=1, subject="seed", expect=7)
    equal((r["status_text"], r["generation"]), ("conflict", 1), "expected generation")


def checked_reads(read):
    """Every observation is one whole record: the seed, or the put that made its
    generation. The first one was made inside the rendezvous, between the writes."""
    equal((read["status_text"], read["reads"], read["met"]), ("ok", READS, True), "2000 complete reads")
    seen = read.get("observed") or []
    for row in seen:
        generation = row["generation"]
        require(1 <= generation <= WRITES + 1, "generation of a read")
        subject, expires = ("seed", 100) if generation == 1 else (f"subject-{generation - 2}", 1)
        equal((row["state"], row["subject"], row["expires_at"]), ("Active", subject, expires), "a read of one record")
    generations = [row["generation"] for row in seen]
    equal(generations, sorted(generations), "generations never go back")
    equal(generations[:1], [WRITES // 2 + 1], "the read between the writes")


def checked_refusal(code, out, err):
    """A read with other scopes ends the reader without a result."""
    equal((code, out), (2, b""), "other scopes: refused")
    require(b"driver: a read with other scopes" in err.split(b"\n"), "other scopes: diagnostic")


def atomic_reads(c):
    put(c)
    store = str(c.dir / "store")
    values = {"root": store, "service": "gmail", "account": "work", "expires_at": 1,
              "rendezvous": str(c.dir / "rendezvous")}
    writer = c.start("spin_put", {"access": BEARER, "refresh": REFRESH}, count=WRITES, **values)
    reader = c.start("spin_inspect", count=READS, **values)
    # Both are collected before either is judged.
    ended = [(process, c.finish(process, None)) for process in (writer, reader)]
    for process, (_, err) in ended:
        exited(process.returncode, 0, err)
    wrote, read = (json.loads(out) for _, (out, _) in ended)
    equal((wrote["status_text"], wrote["generation"], wrote["met"]), ("ok", WRITES + 1, True), "200 puts")
    checked_reads(read)
    equal(inspect(c)["generation"], WRITES + 1, "final generation")
    # The second read equals the first but for its scopes, which the reader
    # judges before it drops a repeated record.
    process = c.start("spin_inspect", count=READS, wrong_scope_read=2, **values)
    out, err = c.finish(process, None)
    checked_refusal(process.returncode, out, err)


def unsafe_store(c):
    put(c)
    store, record = c.dir / "store", c.dir / "store/gmail/work.cred"
    original = record.read_bytes()

    def refused(label):
        equal(inspect(c)["status_text"], "unsafe file or directory", label + ": read")
        r = c.drive("put", {"access": BEARER}, root=str(store), service="gmail", account="work", expires_at=1, subject="seed")
        equal(r["status_text"], "unsafe file or directory", label + ": write")
        same(record.read_bytes(), original, label + ": unchanged")

    record.chmod(0o644)
    refused("mode 0644")
    equal(record.stat().st_mode & 0o7777, 0o644, "not repaired")
    record.chmod(0o600)
    (store / "gmail").chmod(0o755)
    refused("directory 0755")
    (store / "gmail").chmod(0o700)
    second = c.dir / "second"
    os.link(record, second)
    refused("hard link")
    second.unlink()
    moved = c.dir / "moved"
    record.rename(moved)
    record.symlink_to(moved)
    refused("symbolic link")
    record.unlink()
    moved.rename(record)
    subprocess.run(["/bin/chmod", "+a", "everyone allow read", str(record)], check=True, timeout=PROCESS_LIMIT)
    refused("extended ACL")
    subprocess.run(["/bin/chmod", "-N", str(record)], check=True, timeout=PROCESS_LIMIT)
    equal(inspect(c)["status_text"], "ok", "restored")


def bad_records(c):
    put(c)
    record = c.dir / "store/gmail/work.cred"
    original = record.read_bytes()
    for label, data, status in (("version 3", original.replace(b"noko-credential 2", b"noko-credential 3"), "record from a newer version"),
                                ("truncated", original[:-10], "corrupt record"),
                                ("another account", original.replace(b"account work", b"account home"), "corrupt record")):
        record.write_bytes(data)
        equal(inspect(c)["status_text"], status, label)
        r = c.drive("put", {"access": BEARER}, root=str(c.dir / "store"), service="gmail", account="work", expires_at=1, subject="seed")
        equal(r["status_text"], status, label + ": put")
        same(record.read_bytes(), data, label + ": unchanged")
    record.write_bytes(original)
    before = record_paths(c)
    for name in ("Work", "../x", ""):
        equal(inspect(c, name)["status_text"], "invalid", repr(name))
        r = c.drive("put", {"access": BEARER}, root=str(c.dir / "store"), service="gmail", account=name, expires_at=1, subject="seed")
        equal(r["status_text"], "invalid", repr(name) + ": put")
    equal(record_paths(c), before, "nothing created")


# D. Secrets.

def secrets(c):
    # Nothing is formatted unless there is a secret that formatting could show.
    for label, access in (("empty", ""), ("too long", "canary-" + "x" * SECRET_LIMIT)):
        out, err = c.finish(c.start("format", {"access": access}), 2)
        require(out == b"" and err.startswith(b"driver:"), label + ": formatted without a secret")
    out, err = c.finish(c.start("format", {"access": BEARER}))
    require(b"api.connector.test" in out and b"api.connector.test" in err, "formatted output missing")
    put(c, expires=NOW + 3600)
    process = c.start("crash", root=str(c.dir / "store"), service="gmail", account="work", hosts=[API])
    out, err = c.finish(process, None)
    require(process.returncode != 0 and b"deliberate assertion" in err, "the crash did not happen")
    holding = [p for p in c.dir.rglob("*") if p.is_file() and b"canary" in p.read_bytes() and p.suffix != ".cred"]
    equal(holding, [], "a secret in a file other than a record")


# E. Gmail as the consumer.

def gmail_consumer(c):
    put(c, expires=NOW + 3600)
    body = b'{"messagesTotal":3,"threadsTotal":2}'
    values = {"root": str(c.dir / "store"), "service": "gmail", "account": "work", "hosts": [API],
              "token_url": f"https://{API}/token"}

    def run(api, mail, code=0):
        process = c.start("gmail", grants=[grant(mail, GMAIL), grant(api)], **values)
        out, _ = c.finish(process, code)
        return json.loads(out)

    with c.run.server(script=[token_reply(2, 0)]) as tokens:
        with c.run.server(GMAIL, [reply(body=body)]) as mail:
            equal(run(tokens, mail), {"ok": True, "data": {"messagesTotal": 3, "threadsTotal": 2}}, "profile")
            equal(len(mail.requests), 1, "one request")
            require(mail.requests[0]["path"].startswith("/gmail/v1/users/me/profile"), mail.requests[0]["path"])
            equal(mail.header_values("host"), [[GMAIL]], "host")
            same(mail.header_values("authorization"), [[BEARER_HEADER]], "bearer")
            equal(len(tokens.requests), 0, "no refresh yet")
        put(c, expires=NOW - 1)
        with c.run.server(GMAIL, [reply(body=body)]) as mail:
            run(tokens, mail)
            equal(len(tokens.requests), 1, "token request first")
            require(tokens.requests[0]["time"] < mail.requests[0]["time"], "refresh before the read")
            same(mail.header_values("authorization"), [[REFRESHED_HEADER]], "new bearer")
        with c.run.server(GMAIL, [reply(body=body)], leaf="wrong_san") as mail:
            equal(run(tokens, mail, 5), {"ok": False, "status": "transport"}, "wrong certificate")
            same(mail.requests, [], "plaintext")


def noko_gmail_denied(c):
    result = subprocess.run([str(c.run.noko), "gmail", "profile", "--account", "work"], cwd=c.dir, env=c.environment(),
                            stdin=subprocess.DEVNULL, capture_output=True, timeout=PROCESS_LIMIT)
    equal((result.returncode, json.loads(result.stdout)), (3, {"ok": False, "status": "denied"}), "shipped route")


CASES = [get_bearer, tls_refused, address_refused, redirect_credential, redirect_refused, redirect_limit,
         invalid_request, cancel_time, limits, download, pages, retry_table, single_refresh, lock_wait, revoke,
         accounts, atomic_reads, unsafe_store, bad_records, secrets, gmail_consumer, noko_gmail_denied]


def run_cases(driver, noko, directory, names=None):
    """Runs the chosen cases; returns {name: Failure} of the failed ones."""
    def setup():
        run = Run(driver, noko, directory)
        return lambda name: Case(run, name)
    return run_suite(CASES, names, setup)


# Source rules.

def source_rules():
    connectors = ROOT / "odin/connectors"
    for path in sorted(list((ROOT / "odin/cmd").rglob("*.odin")) + list(connectors.rglob("*.odin"))):
        if path.name.endswith("_test.odin") or path.is_relative_to(connectors / "transport"):
            continue
        text = path.read_text()
        if path == connectors / "gmail/run_darwin.odin":
            start = text.index("when FIXTURE {")
            depth, end = 0, start
            for end in range(start, len(text)):
                depth += {"{": 1, "}": -1}.get(text[end], 0)
                if depth == 0 and text[end] == "}":
                    break
            text = text[:start] + text[end + 1:]
        require(re.search(r"\bTest_(Setup|Grant)\b", text) is None, f"{path.relative_to(ROOT)} names a test setup")
    for package in ("transport", "auth"):
        for path in sorted((connectors / package).glob("*.odin")):
            if path.name.endswith("_test.odin"):
                continue
            text = path.read_text()
            for pattern in (r"get_?env", r"lookup_env", r"core:os", r"process_(exec|start)", r"posix\.(fork|exec\w*|posix_spawn|system)",
                            r"core:log", r"\blog\.", r"fmt\.e?print"):
                require(re.search(pattern, text) is None, f"{path.name}: {pattern}")
            if package == "transport":
                for found in re.findall(r"\btls\.\w+|\bcert_store\.\w+|\btls_\w+\(", text):
                    require(found in ("cert_store.Store", "tls_wrap("), f"{path.name} uses {found}")
    names = sorted(p.name for p in (connectors / "registry").glob("*.odin"))
    for name in names:
        require(name in ("registry.odin", "registry_test.odin") or re.fullmatch(r"family_[a-z0-9_]+\.odin", name),
                "unexpected registry file " + name)


def proofs(vectors, replay, directory):
    directory = Path(directory)
    directory.mkdir(parents=True, mode=0o700)
    source_rules()
    lean = ROOT / "odin/connectors/transport/proofs/Hop.lean"
    text = lean.read_text()
    code = "\n".join(line.split("--")[0] for line in text.splitlines())
    code = re.sub(r"/-.*?-/", "", code, flags=re.S)
    for banned in ("sorry", "admit", "axiom", "native_decide", "unsafe", "partial"):
        require(re.search(r"\b" + banned + r"\b", code) is None, "proof uses " + banned)
    for theorem in ("credential_only_home", "credential_never_returns", "wait_bounded", "requests_bounded"):
        require("theorem " + theorem in text, "missing theorem " + theorem)
    model = subprocess.run(["lean", "--run", str(lean)], capture_output=True, check=True, timeout=PROCESS_LIMIT).stdout
    real = subprocess.run([vectors], capture_output=True, check=True, timeout=PROCESS_LIMIT).stdout
    (directory / "lean.txt").write_bytes(model)
    (directory / "odin.txt").write_bytes(real)
    equal(real.count(b"\n"), 652, "rows")
    require(model == real, "the Lean and Odin decision tables differ")
    print("tables equal: 652 rows", flush=True)

    refresh = ROOT / "odin/connectors/auth/refresh.qnt"
    witnesses = ["reuse_run", "rejected_run", "revoke_during_wait_run", "crash_run", "forced_run", "login_after_revoke_run"]
    subprocess.run(["quint", "test", str(refresh), "--match", "_run$", "--backend", "rust", "--seed=12345",
                    "--out-itf", str(directory / "{test}.itf.json")], check=True, timeout=PROCESS_LIMIT, cwd=directory)
    subprocess.run(["quint", "run", str(refresh), "--invariant=safe", "--max-samples=2000", "--max-steps=30",
                    "--seed=12345", "--backend", "rust", "--verbosity=1"], check=True, timeout=PROCESS_LIMIT, cwd=directory)
    for seed in range(20):
        subprocess.run(["quint", "run", str(refresh), "--max-samples=1", "--max-steps=30", f"--seed={seed + 1}",
                        "--backend", "rust", "--mbt", "--verbosity=1", "--out-itf", str(directory / f"seed-{seed}.itf.json")],
                       check=True, timeout=PROCESS_LIMIT, cwd=directory)
    traces = sorted(str(p) for p in directory.glob("*.itf.json"))
    equal(len(traces), len(witnesses) + 20, "traces")
    for name in witnesses:
        require((directory / f"{name}.itf.json").stat().st_size > 0, "missing witness " + name)
    scratch = directory / "replay-store"
    scratch.mkdir(mode=0o700)
    subprocess.run([replay, str(scratch), *traces], check=True, timeout=PROCESS_LIMIT)


def main():
    self_test()
    if sys.argv[1:2] == ["proofs"]:
        if len(sys.argv) != 5:
            sys.exit(__doc__)
        proofs(*sys.argv[2:])
        return
    driver, noko, directory, names = arguments(sys.argv[1:], __doc__)
    report(run_cases(driver, noko, directory, names), len(select(CASES, names)))


if __name__ == "__main__":
    main()
