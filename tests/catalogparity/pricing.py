#!/usr/bin/env python3
"""Offline pricing lookup against the shipped CLI and the separate TLS consumer.

    pricing.py WORK NOKO TIMING_NOKO TLS_CLIENT

TIMING_NOKO uses MODELFETCH_TIME_DIVISOR=20. WORK must not exist. Commands run
under Seatbelt with only the named fixture listener eligible for outbound TCP.
"""

from __future__ import annotations

from dataclasses import dataclass
from email.utils import formatdate
import hashlib
import json
from pathlib import Path
import socket
import signal
import subprocess
import sys
import threading
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "model_discovery"))
from check import Home, Server, check, data_list, private_dir, render, reply
from tls_check import Server as TlsServer, pki

MODEL = 'fixture/pricing@"v1"'
OTHER = "fixture/other"
PRIMARY = "fixture-primary"
SECONDARY = "fixture-secondary"
PROFILE = "pricing"
ACTOR = "fixture"
REQUEST_LIMIT = 20
API = "openrouter-models-api"
SANDBOX = "/usr/bin/sandbox-exec"

# Probe the actual enforcement using two bound local listeners. No attempt is
# made to resolve a real public name or connect to a public address.
PROBE = """
import socket, sys
for port in sys.argv[1:]:
    try:
        with socket.create_connection(('127.0.0.1', int(port)), timeout=2):
            pass
    except OSError:
        print('denied')
    else:
        print('allowed')
"""


def sandbox(port=0):
    profile = ('(version 1) (allow default) (deny network*) (deny process-fork) '
               '(deny mach-lookup (global-name "com.apple.mDNSResponder")) '
               '(deny mach-lookup (global-name "com.apple.mDNSResponderHelper")) '
               '(deny mach-lookup (global-name "com.apple.networkd"))')
    if port:
        profile += f' (allow network-outbound (remote tcp "localhost:{port}"))'
    return [SANDBOX, "-p", profile]


def isolation(home):
    check(Path(SANDBOX).is_file(), "Seatbelt is required for pricing fixtures")
    with socket.socket() as allowed, socket.socket() as denied:
        for listener in (allowed, denied):
            listener.bind(("127.0.0.1", 0))
            listener.listen()
        port, trap = (s.getsockname()[1] for s in (allowed, denied))
        result = subprocess.run([*sandbox(port), sys.executable, "-I", "-c", PROBE, str(port), str(trap)],
                                env=home.env(), capture_output=True, timeout=REQUEST_LIMIT)
        check(result.returncode == 0 and result.stdout == b"allowed\ndenied\n",
              f"fixture egress isolation unavailable: {result.stderr!r}")


def fixture_body(prices=None, **metadata):
    row = {"id": MODEL}
    if prices is not None:
        row["pricing"] = prices
    return json.dumps({"data": [row, {"id": OTHER}], **metadata}, ensure_ascii=False).encode()


def shape(amount):
    rate = {"known": amount is not None, "currency": "USD", "unit": "token"}
    if amount is not None:
        rate["amount"] = amount
    return rate


def outcome(done, code, reason=None):
    check(done.returncode == code, f"wanted exit {code}: exit={done.returncode}, {done.stderr!r}")
    if code:
        check(done.stdout == b"", f"partial output: {done.stdout!r}")
    if reason is not None:
        check(reason.encode() in done.stderr, f"missing reason {reason!r}: {done.stderr!r}")
    return done.stdout


def store_image(root):
    image = {}
    for path in sorted(root.rglob("*")):
        info = path.stat()
        image[path.relative_to(root)] = (info.st_ino, info.st_mode, info.st_mtime_ns,
                                         path.read_bytes() if path.is_file() else None)
    return image


@dataclass
class Journey:
    binary: str
    home: Home
    root: Path
    port: int
    trap: int

    @property
    def profile(self):
        return ("--profile-dir", str(self.root), "--profile", PROFILE, "--actor", ACTOR)

    def command(self, program, *args, permitted=None):
        port = self.port if permitted is None else permitted
        return [*sandbox(port), program, *args]

    def env(self):
        proxy = f"http://127.0.0.1:{self.trap}"
        return self.home.env({"HTTP_PROXY": proxy, "HTTPS_PROXY": proxy, "ALL_PROXY": proxy,
                              "http_proxy": proxy, "https_proxy": proxy, "all_proxy": proxy,
                              "FIXTURE_PRICING_KEY": "invented-canary-key",
                              "TMP": str(self.home.path), "TEMP": str(self.home.path)})

    def call(self, *args, program=None, permitted=None):
        return subprocess.run(self.command(program or self.binary, *args, permitted=permitted),
                              env=self.env(), stdin=subprocess.DEVNULL, capture_output=True,
                              timeout=REQUEST_LIMIT, cwd=self.home.path)

    def setup(self):
        outcome(self.call("config", "init", "--profile-dir", str(self.root), "--profile", PROFILE), 0)
        for revision, instance, models in ((0, PRIMARY, (MODEL, OTHER)), (1, SECONDARY, (OTHER,))):
            outcome(self.call("provider", "add", *self.profile, "--id", instance,
                              "--driver", "openrouter", "--api-key-env", "FIXTURE_PRICING_KEY",
                              "--expected-revision", str(revision),
                              *(word for model in models for word in ("--custom-model", model))), 0)

    def args(self, provider=PRIMARY, model=MODEL, *, grant_provider=None, grant_model=None,
             with_port=True, route="openrouter", source=API):
        return ["model", "refresh", "pricing", "--route", route, "--source", source,
                "--provider", provider, "--model", model, "--grant-provider", grant_provider or provider,
                "--grant-model", grant_model or model, *self.profile,
                *(("--test-loopback", str(self.port)) if with_port else ())]

    def list(self):
        return outcome(self.call("model", "list", *self.profile, "--output", "json"), 0)

    def state(self):
        return self.home.state(), store_image(self.home.path), store_image(self.root)


def no_effect(j, server, args, code, reason=None):
    choices = j.list()
    before, connections, requests = j.state(), server.connections, len(server.requests)
    outcome(j.call(*args), code, reason)
    check(j.list() == choices and j.state() == before and server.connections == connections
          and len(server.requests) == requests,
          f"local refusal dispatched or wrote state: {reason}")


def request_is_keyless(request, host):
    check(request["line"] == "GET /api/v1/models HTTP/1.1" and request["body"] == b"",
          "pricing did not send one bare GET")
    headers = request["headers"]
    check(headers.get("host") == host, f"unexpected host {headers}")
    check(set(headers) <= {"host", "accept", "user-agent", "accept-encoding", "cache-control", "connection"},
          f"unexpected request headers {headers}")
    check("canary" not in str(headers) and "loopback-fixture-token" not in str(headers), "credential sent")


def quote(j, server, tls_client, response_body, input_rate, output_rate):
    before = j.state()
    requests = len(server.requests)
    now = int(time.time())
    wire = outcome(j.call(*j.args()), 0)
    check(len(wire) <= 4096 and wire.count(b"\n") == 1, "quote exceeds its one-object wire bound")
    q = json.loads(wire)
    observed = q.pop("observedAt")
    check(type(observed) is int and now <= observed <= int(time.time()), "bad observation time")
    for direction, amount in (("input", input_rate), ("output", output_rate)):
        got = q.pop(direction)
        if amount is None:
            check(got == shape(None), f"missing {direction} rate became a reported rate: {got!r}")
        else:
            check(got == shape(amount), f"wrong {direction} decimal: {got!r}")
    check(q == {"instance": PRIMARY, "model": MODEL, "source": "test-loopback",
                "driver": "openrouter", "route": "openrouter", "providerRevision": 2, "configRevision": 1,
                "responseSha256": hashlib.sha256(response_body).hexdigest()}, f"wrong quote {q}")
    check(j.state() == before and len(server.requests) == requests + 1, "quote wrote state or fetched twice")
    request_is_keyless(server.requests[-1], f"127.0.0.1:{j.port}")
    plan = outcome(j.call("plan", q["model"], program=tls_client, permitted=0), 0)
    check(json.loads(plan)["model"] == MODEL, "Miko planned a different model")


def wire_cases(j, server, script, tls_client):
    maximum = "999999999999999999.123456789012345678"
    tiny = "0.000000000000000001"
    for rates, prices in (({"prompt": tiny, "completion": maximum}, (tiny, maximum)),
                          ({"prompt": "0"}, ("0", None)), ({"completion": "0.000"}, (None, "0.000")),
                          (None, (None, None)), ({"prompt": "2.3400", "completion": "1.0000",
                                                  "currency": "USD", "unit": "token"}, ("2.3400", "1.0000"))):
        body = fixture_body(rates)
        script["reply"] = reply(body)
        quote(j, server, tls_client, body, *prices)

    model_id = json.dumps(MODEL).encode()
    good = fixture_body({"prompt": "0.1"})
    bad_prices = (None, 0, False, "", "+1", "-0", "01", ".1", "1.", "1e0", " 1", "1 ",
                  "1000000000000000000", "0.0000000000000000001")
    cases = [(reply(fixture_body({"prompt": price})), "malformed") for price in bad_prices]
    cases += [
        (reply(b'{"data":[{"id":' + model_id + b',"pricing":null}]}'), "malformed"),
        (reply(b'{"data":[{"id":' + model_id + b',"pricing":{"prompt":"1","\\u0070rompt":"2"}}]}'), "malformed"),
        (reply(b'{"data":[{"id":' + model_id + b',"extra":{"a":1,"\\u0061":2}}]}'), "malformed"),
        (reply(fixture_body({"completion": "1", "currency": "EUR"})), "malformed"),
        (reply(fixture_body({"completion": "1", "denominator": "million tokens"})), "malformed"),
        (reply(fixture_body({"completion": "1"}, currency="EUR")), "malformed"),
        (reply(data_list(MODEL, MODEL)), "malformed"),
        (reply(fixture_body(has_more=True)), "partial"),
        (reply(fixture_body(links={"next": "cursor"})), "partial"),
        (reply(data_list(OTHER)), "pricing_unavailable"),
        (reply(data_list(MODEL, *(f"fixture/{i}" for i in range(1024)))), "too_many"),
        (reply(good + b"{}"), "malformed"),
        (reply(good[:-1]), "malformed"),
        (reply(good[:-1] + b',"x":"\xff"}'), "malformed"),
        (reply(good[:-1] + b',"x":' + b"[" * 34 + b"0" + b"]" * 34 + b"}"), "malformed"),
        (reply(good, extra="Age: 1\r\n"), "pricing_stale"),
        (reply(good, extra="Age: 0\r\nAge: 0\r\n"), "pricing_stale"),
        (reply(good, extra="Age: invalid\r\n"), "pricing_stale"),
        (reply(good, extra="Expires: Sun, 06 Nov 1994 08:49:37 GMT\r\n"), "pricing_stale"),
        (reply(good, extra=f"Date: {formatdate(time.time()-60, usegmt=True)}\r\nCache-Control: max-age=5\r\n"), "pricing_stale"),
        (reply(good, extra="Cache-Control: max-age=5, max-age=7\r\n"), "pricing_stale"),
        (reply(good, extra="Content-Encoding: gzip\r\n"), "malformed"),
        (reply(good, kind="text/plain"), "content_type"),
        (reply(good, status="302 Found", extra=f"Location: http://127.0.0.1:{j.trap}/redirect\r\n"), "redirect"),
        (reply(good, status="503 Service Unavailable"), "status"),
        (reply(good[:5], length=len(good)), "truncated"),
        (reply(b"", length=4 * 1024 * 1024 + 1), "too_large"),
        (lambda _conn, _request: None, "truncated"),
    ]
    choices, image = j.list(), j.state()
    for answer, reason in cases:
        script["reply"] = answer
        before = len(server.requests)
        outcome(j.call(*j.args()), 1, reason)
        check(len(server.requests) == before + 1, f"wrong request count {reason}")
        request_is_keyless(server.requests[-1], f"127.0.0.1:{j.port}")
        check(j.list() == choices and j.state() == image, f"failure changed offline choices or store: {reason}")


def barrier(j, server, script, change):
    held, release = threading.Event(), threading.Event()

    def answer(conn, request):
        held.set()
        if not release.wait(REQUEST_LIMIT):
            raise RuntimeError("barrier was not released")
        reply(fixture_body({"prompt": "0"}))(conn, request)

    script["reply"] = answer
    count = len(server.requests)
    with subprocess.Popen(j.command(j.binary, *j.args()), env=j.env(), cwd=j.home.path,
                          stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
        try:
            check(held.wait(REQUEST_LIMIT), "no request reached the quote barrier")
            change()
        finally:
            release.set()
            try:
                out, err = child.communicate(timeout=REQUEST_LIMIT)
            except subprocess.TimeoutExpired:
                child.kill()
                child.communicate()
                raise
    outcome(subprocess.CompletedProcess(child.args, child.returncode, out, err), 1, "pricing_stale")
    check(len(server.requests) == count + 1, "stale quote retried")


def cancelled(j, timing, server, script):
    held, release = threading.Event(), threading.Event()

    def hold(_conn, _request):
        held.set()
        if not release.wait(REQUEST_LIMIT):
            raise RuntimeError("cancellation wait did not release")

    script["reply"] = hold
    before, count = j.state(), len(server.requests)
    argv = j.command(timing, *j.args())
    with subprocess.Popen(argv, env=j.env(), cwd=j.home.path, stdin=subprocess.DEVNULL,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
        try:
            check(held.wait(REQUEST_LIMIT), "cancellation did not reach a live request")
            child.send_signal(signal.SIGTERM)
            out, err = child.communicate(timeout=REQUEST_LIMIT)
        finally:
            release.set()
            if child.poll() is None:
                child.kill()
                child.communicate()
    outcome(subprocess.CompletedProcess(argv, child.returncode, out, err), 1, "cancelled")
    check(j.state() == before and len(server.requests) == count + 1, "cancelled quote wrote state or retried")


def journey(work, binary, timing, tls_client):
    home = Home(work)
    isolation(home)
    script = {"reply": reply(data_list(MODEL, OTHER))}
    server = Server(lambda conn, req: script["reply"](conn, req), records=64)
    trap = Server(reply(b"{}"))
    try:
        j = Journey(binary, home, private_dir(work / "profile"), server.port, trap.port)
        j.setup()
        outcome(j.call("model", "refresh", "pricing", "--help", permitted=0), 0)
        outcome(j.call("model", "refresh", "pricing", "--route", "openrouter", permitted=0), 2)
        before = int(time.time())
        outcome(j.call("model", "refresh", "--route", "openrouter", "--source", API,
                       "--test-loopback", str(j.port)), 0)
        check(len(server.requests) == 1, "ordinary refresh request count")
        request_is_keyless(server.requests[0], f"127.0.0.1:{j.port}")
        observed = int(next(line[8:] for line in home.file.read_text().splitlines() if line.startswith("fetched=")))
        check(before <= observed <= int(time.time()), "ordinary refresh timestamp")
        listing = {"source": "test-loopback", "fetched": observed, "models": [MODEL, OTHER]}
        check(home.file.read_bytes() == render(1, {"openrouter": listing}), "ordinary refresh bytes")
        choices = json.loads(j.list())["models"]
        openrouter = {row["id"]: row["sources"] for row in choices if row["backend"] == "open-router"}
        check(openrouter == {MODEL: ["Reported", "Custom"], OTHER: ["Reported", "Custom"]} and
              len(server.requests) == 1, f"wrong offline list {choices}")

        no_effect(j, server, j.args(provider=SECONDARY), 1, "pricing_denied")
        no_effect(j, server, j.args(provider="openrouter"), 1, "pricing_denied")
        no_effect(j, server, j.args(grant_model=OTHER), 1, "pricing_denied")
        no_effect(j, server, j.args(grant_provider=SECONDARY), 1, "pricing_denied")
        no_effect(j, server, j.args(route="openai"), 1, "no_confirmed_source")
        no_effect(j, server, j.args(source="test-loopback"), 2, "usage")
        no_effect(j, server, j.args(with_port=False), 1, "same mode")
        for port in ("", "-1", "+8", "0001", "0", "65536", "123456"):
            no_effect(j, server, [*j.args(with_port=False), "--test-loopback", port], 2, "usage")
        for extra in (("--test-loopback", "12345"), ("--provider", PRIMARY), ("--url", "http://127.0.0.1"),
                      ("--credential-fd", "3"), ("--api-key", "synthetic"), ("--authorize-launch", "yes")):
            no_effect(j, server, [*j.args(), *extra], 2, "usage")
        for grant in ("--grant-provider", "--grant-model"):
            args = j.args()
            index = args.index(grant)
            no_effect(j, server, args[:index] + args[index+2:], 2, "usage")
        actorless = j.args()
        actorless[actorless.index("--actor")+1] = "absent"
        no_effect(j, server, actorless, 1, "pricing_denied")

        # This is a separate synthetic HOME, so the fixture listing remains untouched.
        public_home = Home(work)
        public_home.write(render(1, {"openrouter": {**listing, "source": API}}))
        public = Journey(binary, public_home, j.root, j.port, j.trap)
        no_effect(public, server, public.args(), 1, "same mode")
        no_effect(public, server, public.args(with_port=False), 1, "pricing_source_units_unconfirmed")

        journal = j.root / PROFILE / "providers.db-journal"
        journal.write_bytes(b"synthetic rollback marker")
        journal.chmod(0o600)
        before, count = j.state(), server.connections
        try:
            outcome(j.call(*j.args()), 1, "busy")
            check(j.state() == before and server.connections == count, "pricing touched a pending rollback")
        finally:
            journal.unlink()

        wire_cases(j, server, script, tls_client)
        with socket.socket() as closed:
            closed.bind(("127.0.0.1", 0))
            # A bound socket can silently drop the SYN on Darwin. Close an
            # actual listener to exercise a refused connection, not a timeout.
            closed.listen()
            dead_port = closed.getsockname()[1]
        no_connection = j.args(with_port=False) + ["--test-loopback", str(dead_port)]
        outcome(j.call(*no_connection, permitted=dead_port), 1, "connect")
        before = j.state()

        release = threading.Event()
        def stall(_conn, _request):
            release.wait(REQUEST_LIMIT)
        script["reply"] = stall
        count = len(server.requests)
        try:
            outcome(j.call(*j.args(), program=timing), 1, "timeout")
        finally:
            release.set()
        check(len(server.requests) == count + 1 and before == j.state(), "timeout retried or wrote state")

        def trickle(conn, _request):
            conn.sendall(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 300\r\n\r\n")
            for _ in range(24):
                conn.sendall(b" ")
                time.sleep(0.2)
        script["reply"] = trickle
        count = len(server.requests)
        elapsed = time.monotonic()
        outcome(j.call(*j.args(), program=timing), 1, "timeout")
        check(time.monotonic() - elapsed < 5 and len(server.requests) == count + 1 and j.state() == before,
              "trickle escaped total deadline, retried or wrote state")

        cancelled(j, timing, server, script)
        barrier(j, server, script, lambda: home.write(render(2, {"openrouter": {**listing, "source": API}})))
        home.write(render(1, {"openrouter": listing}))
        detached = work / "removed-profile"
        barrier(j, server, script, lambda: (j.root / PROFILE).rename(detached))
        detached.rename(j.root / PROFILE)
        barrier(j, server, script,
                lambda: outcome(j.call("provider", "update", PRIMARY, *j.profile, "--custom-model", MODEL,
                                       "--expected-revision", "2"), 0))

        outcome(j.call("model", "default", "set", "--route", "openrouter", MODEL), 0)
        check(home.file.read_bytes() == render(2, {"openrouter": {**listing, "user": MODEL}}), "default set bytes")
        profile_file = j.root / PROFILE / "provider-observations"
        profile_file.write_text(f"{ACTOR} {PRIMARY} openrouter unavailable\n")
        profile_file.chmod(0o600)
        outcome(j.call("provider", "refresh", PRIMARY, *j.profile, "--expected-revision", "3"), 0)
        no_effect(j, server, j.args(), 1, "pricing_unavailable")
    finally:
        try:
            server.close()
        finally:
            trap.close()
    check(trap.connections == 0, "redirect or environment proxy was contacted")
    check(server.connections == len(server.requests), "unexpected connection without the exact GET")
    print(f"pricing CLI: {len(server.requests)} exact requests, zero proxy/redirect requests")


def tls(work, binary):
    class Peer(TlsServer):
        def exchange(self, conn, deadline):
            from check import read_request

            def capture(data):
                self.read += len(data)
                return self.read <= 65536

            req = read_request(conn, capture, self.remaining(deadline))
            if isinstance(req, str):
                return
            request_is_keyless(req, "openrouter.ai")
            body = fixture_body({"prompt": "0.00001", "completion": "0.002000"})
            conn.settimeout(self.remaining(deadline))
            reply(body)(conn, req)
            self.replies += 1

    home = Home(work)
    ca = pki.Pki.generate(private_dir(work / "pki"), domain="openrouter.ai")
    for leaf, trust, want in (("good", str(ca.ca_pem), "ok"), ("wrong_san", str(ca.ca_pem), "tls"),
                              ("expired", str(ca.ca_pem), "tls"), ("unknown_ca", str(ca.ca_pem), "tls"),
                              ("good", "-", "tls")):
        listener = Peer(*ca.leaves[leaf])
        try:
            result = subprocess.run([*sandbox(listener.port), binary, str(listener.port), trust, MODEL],
                                    env=home.env(), capture_output=True, timeout=REQUEST_LIMIT, cwd=home.path)
        finally:
            listener.close()
        expected = b"ok 1\n0.00001 0.002000\n" if want == "ok" else b"tls 1\n"
        check(result.returncode == 0 and result.stdout == expected, f"TLS quote {leaf}: {result.stdout!r} {result.stderr!r}")
        check(listener.connections == 1 and listener.replies == int(want == "ok") and
              bool(listener.read) == (want == "ok"), f"TLS quote {leaf} request escaped validation")
    print("pricing TLS: fixed public target, validated fixture CA, zero HTTP on four refused handshakes")


def main():
    if len(sys.argv) != 5:
        raise SystemExit(__doc__)
    work, binary, timing, tls_client = [Path(arg).resolve() for arg in sys.argv[1:]]
    work.mkdir(mode=0o700)
    journey(private_dir(work / "cli"), str(binary), str(timing), str(tls_client))
    tls(private_dir(work / "tls"), str(tls_client))


if __name__ == "__main__":
    main()
