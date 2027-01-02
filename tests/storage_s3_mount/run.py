#!/usr/bin/env python3
"""Offline acceptance through the shipped noko CLI and native ObjectFS worker."""

import argparse
import contextlib
import datetime as dt
import hashlib
import hmac
import os
from pathlib import Path
import re
import select
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
from urllib.parse import quote, unquote_to_bytes
import xml.etree.ElementTree as ET

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "storage_soko" / "local"))
import wirelib

CLI = ("storage", "s3", "serve")
RIGHTS = ("put", "get", "head", "list", "delete")
LIVE = 45
WAIT = 5
CAP = 8192
LIST = "/bkt?list-type=2&prefix=a%2F&max-keys=1"
XML_NS = {"s3": "http://s3.amazonaws.com/doc/2006-03-01/"}
ANNOUNCEMENT = re.compile(rb"http://127\.0\.0\.1:([1-9][0-9]{0,4})\n")
WORKER_LOG = ".s3-test-workers"


def check(condition, label):
    if not condition:
        raise AssertionError(label)


def say(label):
    print(label, flush=True)


def wait_for(predicate, label, seconds=WAIT):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        result = predicate()
        if result:
            return result
        time.sleep(0.01)
    raise AssertionError(label)


def read_announcement(process):
    deadline = time.monotonic() + WAIT
    stream = process.stdout.fileno()
    data = b""
    while b"\n" not in data and len(data) < 64:
        left = max(0, deadline - time.monotonic())
        readable, _, _ = select.select([stream], [], [], left)
        if not readable:
            break
        piece = os.read(stream, 64 - len(data))
        if not piece:
            break
        data += piece
    match = ANNOUNCEMENT.fullmatch(data)
    check(match is not None, "mount did not announce exactly one numeric loopback URL")
    port = int(match[1])
    check(0 < port <= 65535, "invalid port")
    return port


def aws_encode(value):
    return quote(value, safe="-_.~")


def digest(key, message):
    return hmac.digest(key, message.encode("ascii"), "sha256")


def signed_request(host, credentials, method, target, body=b"", *, stamp=None,
                   content_type=None, length=None, region="us-east-1"):
    """Independent request signer using Python's standard libraries."""
    access_id, secret = credentials
    stamp = stamp or dt.datetime.now(dt.timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    day = stamp[:8]
    path, _, query = target.partition("?")
    canonical_path = "/".join(aws_encode(unquote_to_bytes(x)) for x in path.split("/"))
    pairs = []
    if query:
        for item in query.split("&"):
            name, _, value = item.partition("=")
            pairs.append((aws_encode(unquote_to_bytes(name)), aws_encode(unquote_to_bytes(value))))
    canonical_query = "&".join(name + "=" + value for name, value in sorted(pairs))
    payload_hash = hashlib.sha256(body).hexdigest()
    fields = {"host": host, "x-amz-content-sha256": payload_hash, "x-amz-date": stamp}
    if content_type is not None:
        fields["content-type"] = content_type
    names = ";".join(sorted(fields))
    block = "".join(name + ":" + " ".join(fields[name].split()) + "\n" for name in sorted(fields))
    canonical = "\n".join((method, canonical_path, canonical_query, block, names, payload_hash))
    scope = day + "/" + region + "/s3/aws4_request"
    string_to_sign = "\n".join(("AWS4-HMAC-SHA256", stamp, scope, hashlib.sha256(canonical.encode()).hexdigest()))
    key = b"AWS4" + secret.encode()
    for part in (day, region, "s3", "aws4_request"):
        key = digest(key, part)
    fields["authorization"] = (
        f"AWS4-HMAC-SHA256 Credential={access_id}/{scope}, SignedHeaders={names}, "
        f"Signature={digest(key, string_to_sign).hex()}"
    )
    if method == "PUT" or length is not None:
        fields["content-length"] = str(len(body) if length is None else length)
    fields["connection"] = "close"
    lines = [f"{method} {target} HTTP/1.1", *(f"{k}: {v}" for k, v in fields.items()), "", ""]
    return "\r\n".join(lines).encode() + body


def worker_pids(tree):
    log = tree / WORKER_LOG
    return [int(pid) for pid in log.read_text().splitlines()] if log.exists() else []


def gone(pid):
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return True
    return False


def require_reaped(tree):
    pids = worker_pids(tree)
    check(len(pids) == len(set(pids)), "unexpected duplicate worker PID")
    check(all(gone(pid) for pid in pids), "native worker remains alive or unreaped")
    check(not (tree / ".s3-test-leaked-fd").exists(), "mount descriptor leaked to worker")
    return len(pids)


def receive(client, maximum, seconds=WAIT):
    end = time.monotonic() + seconds
    wire = bytearray()
    while len(wire) <= maximum:
        client.settimeout(max(0.001, end - time.monotonic()))
        try:
            data = client.recv(min(65536, maximum + 1 - len(wire)))
        except ConnectionResetError:
            break
        if not data:
            break
        wire.extend(data)
    check(len(wire) <= maximum, "unbounded response")
    return bytes(wire)


class Mount:
    """Owns one foreground child process and its inherited input pipes."""

    def __init__(self, binary, tree, env, *, rights=RIGHTS, cap=CAP, generation=7,
                 ttl=LIVE, signing_frame=None, grant_tail=b"", wrong_inode=False):
        self.tree = tree
        self.creds = (os.urandom(16).hex(), os.urandom(32).hex())
        self.grant = None
        self.process = None
        self.port = None
        if signing_frame is None:
            signing_frame = ("NKFS1" + "".join(self.creds) + "\n").encode()

        with contextlib.ExitStack() as fds:
            directory = os.open(tree, os.O_RDONLY | os.O_DIRECTORY)
            fds.callback(os.close, directory)
            grant_in, self.grant = os.pipe()
            fds.callback(os.close, grant_in)
            key_in, key_out = os.pipe()
            fds.callback(os.close, key_in)
            fds.callback(os.close, key_out)
            held = (directory, grant_in, key_in)
            check(all(3 <= fd <= 255 for fd in held), "fixture descriptors outside CLI range")
            try:
                st = os.fstat(directory)
                frame = wirelib.grant("bkt", "a/", rights, cap, 17, generation,
                                      st.st_dev & 0xffffffff, st.st_ino + int(wrong_inode),
                                      time.time_ns() + int(ttl * 10**9)) + grant_tail
                check(os.write(self.grant, frame) == len(frame), "short fixture grant write")
                check(os.write(key_out, signing_frame) == len(signing_frame), "short fixture signing write")
                self.process = subprocess.Popen(
                    [str(binary), *CLI, "--dir-fd", str(directory), "--grant-fd", str(grant_in),
                     "--signing-fd", str(key_in)],
                    stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                    pass_fds=held, env=env, cwd=tree.parent, preexec_fn=os.setpgrp,
                )
            except BaseException:
                self.revoke()
                raise

    def __enter__(self):
        return self

    def __exit__(self, *_):
        self.revoke()
        if self.process is not None and self.process.stdout and not self.process.stdout.closed:
            try:
                self.finish()
            finally:
                self.process.stdout.close()
                self.process.stderr.close()

    def start(self):
        self.port = read_announcement(self.process)
        self.host = f"127.0.0.1:{self.port}"
        return self

    def revoke(self):
        if self.grant is not None:
            os.close(self.grant)
            self.grant = None

    def finish(self, code=None, *, revoke=True):
        if revoke:
            self.revoke()
        try:
            out, err = self.process.communicate(timeout=WAIT)
        except subprocess.TimeoutExpired:
            # All descendants are in the test child's process group. This is
            # an emergency cleanup path and always fails the transcript.
            with contextlib.suppress(ProcessLookupError):
                os.killpg(self.process.pid, signal.SIGKILL)
            self.process.communicate(timeout=WAIT)
            raise AssertionError("mount did not exit and drain")
        actual = self.process.returncode
        if code is not None:
            check(actual == code, f"mount exited {actual}, expected {code}")
        check(not out, "unexpected mount stdout")
        check(all(secret.encode() not in out + err for secret in self.creds), "credential in diagnostic")
        if actual == 0:
            check(not err, "unexpected diagnostic on clean stop")
        return actual

    def sign(self, method, target, body=b"", **kwargs):
        return signed_request(self.host, self.creds, method, target, body, **kwargs)

    def socket(self):
        return socket.create_connection(("127.0.0.1", self.port), timeout=WAIT)

    def raw(self, request, method, want, label):
        with self.socket() as client:
            with contextlib.suppress(ConnectionResetError, BrokenPipeError):
                client.sendall(request)
                client.shutdown(socket.SHUT_WR)
            wire = receive(client, wirelib.MAX_CONTENT + 16384)
        head, sep, body = wire.partition(b"\r\n\r\n")
        lines = head.split(b"\r\n")
        match = re.fullmatch(rb"HTTP/1\.1 ([0-9]{3}) [A-Za-z ]+", lines[0])
        check(sep and match is not None, f"{label}: missing complete HTTP response")
        status = int(match[1])
        check(status == want, f"{label}: HTTP {status}, expected {want}")
        header = dict(line.decode("ascii").split(": ", 1) for line in lines[1:])
        check(header.get("Connection") == "close", f"{label}: missing connection close")
        if method == "HEAD" or want == 204:
            check(body == b"", f"{label}: unexpected response body")
        else:
            check(int(header["Content-Length"]) == len(body), f"{label}: incomplete response body")
        if want >= 400:
            check(body == b"" and header.get("Content-Length") == "0",
                  f"{label}: unredacted failure response")
        return header, body

    def request(self, method, target, want, *, body=b"", label=None, **kwargs):
        return self.raw(self.sign(method, target, body, **kwargs), method, want, label or method)


def listing(body, expected, next_page):
    def tag(root, field):
        value = root.find("s3:" + field, XML_NS)
        check(value is not None, "missing XML field " + field)
        return value.text

    root = ET.fromstring(body)
    check(root.tag == "{" + XML_NS["s3"] + "}ListBucketResult", "wrong XML root")
    check(tag(root, "Name") == "bkt" and tag(root, "Prefix") == "a/" and tag(root, "MaxKeys") == "1",
          "wrong list binding")
    rows = [(tag(row, "Key"), int(tag(row, "Size")), tag(row, "ETag"))
            for row in root.findall("s3:Contents", XML_NS)]
    check(rows == expected, "wrong ordered listing contents")
    check(tag(root, "KeyCount") == str(len(expected)), "wrong KeyCount")
    check(tag(root, "IsTruncated") == str(next_page).lower(), "wrong IsTruncated")
    token = root.find("s3:NextContinuationToken", XML_NS)
    check((token is not None) == next_page, "unexpected continuation")
    return token.text if token is not None else None


def etag(body):
    return '"' + hashlib.md5(body, usedforsecurity=False).hexdigest() + '"'


def journey(m):
    x = b"\x00\xff\x11\x80\r\n\x00" * 900
    y = b"another\x00\xff"
    for name, data in (("x", x), ("y", y)):
        fields, empty = m.request("PUT", "/bkt/a/" + name, 200, body=data,
                                  content_type="application/octet-stream", label=f"PUT {name}")
        check(fields["ETag"] == etag(data) and empty == b"", "PUT metadata")
    fields, body = m.request("HEAD", "/bkt/a/x", 200)
    check(fields["Content-Length"] == str(len(x)) and fields["ETag"] == etag(x) and body == b"", "HEAD metadata")
    fields, body = m.request("GET", "/bkt/a/x", 200)
    check(fields["Content-Length"] == str(len(x)) and body == x, "GET binary payload")
    fields, body = m.request("GET", LIST, 200, label="LIST page 1")
    check(fields["Content-Type"] == "application/xml", "LIST content type")
    token = listing(body, [("a/x", len(x), etag(x))], True)
    m.request("GET", LIST + "&continuation-token=" + aws_encode(token), 200, label="LIST page 2")
    replay = m.sign("GET", "/bkt/a/y", content_type="application/octet-stream")
    check(m.raw(replay, "GET", 200, "first signed GET")[1] == y, "GET replay control")
    return x, y, token, replay


def tier_one(binary, env, new_tree):
    tree = new_tree("shipped")
    with Mount(binary, tree, env) as m:
        m.start()
        _, y, token, replay = journey(m)
        old_credentials = m.creds
        page = m.request("GET", LIST + "&continuation-token=" + aws_encode(token), 200,
                         content_type="application/xml")[1]
        listing(page, [("a/y", len(y), etag(y))], False)
        m.request("DELETE", "/bkt/a/x", 204)
        m.request("DELETE", "/bkt/a/x", 204, content_type="application/octet-stream")
        # The earlier reads can occur in this same second. Sign fresh
        # requests so the lookup reaches the deleted object.
        for verb in ("GET", "HEAD"):
            m.request(verb, "/bkt/a/x", 404, content_type="application/octet-stream")
        m.request("PUT", "/bkt/a/empty", 200)
        check(m.request("GET", "/bkt/a/empty", 200)[1] == b"", "empty object round trip")
        m.finish(0)
    check(not (tree / "store/bkt/a/x").exists(), "deleted object still on disk")
    check((tree / "store/bkt/a/y").read_bytes() == y, "wrong durable sibling bytes")
    with Mount(binary, tree, env, generation=8) as m:
        m.start()
        m.raw(replay, "GET", 403, "old wire signature after reopen")
        packet = signed_request(m.host, old_credentials, "GET", "/bkt/a/y")
        m.raw(packet, "GET", 403, "old credential pair at the new host")
        m.request("GET", LIST + "&continuation-token=" + aws_encode(token), 400, label="old generation cursor")
        check(m.request("GET", "/bkt/a/y", 200)[1] == y, "fresh reopen did not read durable bytes")
        m.finish(0)
    say("shipped worker: signed PUT, HEAD, GET, ordered paged LIST, idempotent DELETE and fresh reopen")


def refusals(binary, env, new_tree):
    tree = new_tree("refusals")
    outside = new_tree("outside")
    sentinel = outside / "sentinel"
    sentinel.write_bytes(b"private fixture sentinel")
    rights = ("put", "get", "head", "list")
    with Mount(binary, tree, env, rights=rights) as m:
        m.start()
        x, y, token, replay = journey(m)
        parent = tree / "store/bkt/a"
        # The harness is the private launcher. There is no writer active while
        # planting or removing this deliberate preflight fault.
        (parent / "linked").symlink_to(outside, target_is_directory=True)
        n = require_reaped(tree)
        check(n == 7, "wrong native worker starts for success controls")
        offered = [
            ("GET", "/bkt/ab/x", 403, "sibling prefix"),
            ("GET", "/bad/a/x", 403, "other bucket"),
            ("GET", "/bkt/a/./x", 400, "dot"),
            ("GET", "/bkt/a/../x", 400, "dot-dot"),
            ("GET", "/bkt/a/%2E%2E/x", 400, "encoded traversal"),
            ("GET", "/bkt/a/.soko-tmp-0123456789abcdef", 400, "reserved staging name"),
            ("GET", "/bkt/a/linked/sentinel", 503, "intermediate link"),
            ("GET", LIST + "&continuation-token=" + aws_encode("!" + token[1:]), 400, "forged cursor"),
            ("GET", LIST.replace("a%2F", "a/"), 400, "raw prefix alias"),
            ("GET", LIST.replace("a%2F", "a%2f"), 400, "lowercase percent alias"),
            ("GET", LIST.replace("a%2F", "a%252F"), 400, "nested percent escape"),
            ("GET", LIST + "&prefix=a%2F", 400, "duplicate query option"),
            ("GET", LIST + "&delimiter=%2F", 400, "unsupported query option"),
            ("GET", "/bkt/a/x?X-Amz-Signature=x", 400, "presigning"),
            ("DELETE", "/bkt/a/x", 403, "denied verb"),
        ]
        for method, target, code, label in offered:
            m.request(method, target, code, label=label)
        (parent / "linked").unlink()
        m.request("PUT", "/bkt/a/excess", 413, length=CAP + 1, label="one byte over grant")
        m.raw(replay, "GET", 403, "repeated signature")
        signed = m.sign("PUT", "/bkt/a/x", b"change")
        m.raw(signed[:-1] + b"s", "PUT", 403, "altered body")
        now = dt.datetime.now(dt.timezone.utc)
        for delta in (-120, 120):
            stamp = (now + dt.timedelta(seconds=delta)).strftime("%Y%m%dT%H%M%SZ")
            m.request("GET", "/bkt/a/x", 403, stamp=stamp, label="date outside skew")
        date_pattern = rb"(?m)^x-amz-date: [^\r]+"
        changed = (now + dt.timedelta(seconds=2)).strftime("%Y%m%dT%H%M%SZ").encode()
        changed_date = re.sub(date_pattern, b"x-amz-date: " + changed, signed)
        m.raw(changed_date, "PUT", 403, "altered date")
        invalid = changed[:4] + b"13" + changed[6:]
        m.raw(re.sub(date_pattern, b"x-amz-date: " + invalid, signed), "PUT", 403, "invalid UTC date")
        typed = m.sign("PUT", "/bkt/a/x", b"change", content_type="text/plain")
        m.raw(typed.replace(b"content-type: text/plain", b"content-type: text/html"), "PUT", 403,
              "altered signed Content-Type")
        m.raw(signed.replace(b"host: 127.0.0.1:", b"host: localhost:", 1), "PUT", 403, "altered Host")
        m.raw(signed.replace(b"content-length: 6", b"content-length: 06", 1), "PUT", 400, "noncanonical length")
        m.raw(signed.replace(b"content-length: 6", b"content-length: 6\r\nContent-Length: 6", 1),
              "PUT", 400, "duplicate length")
        for field in (b"Transfer-Encoding: chunked", b"Expect: 100-continue", b"Range: bytes=0-2",
                      b"If-Match: *", b" x-folded: yes", b"X-Unsupported: x",
                      b"X-Large: " + b"x" * 16384):
            m.raw(signed.replace(b"connection: close", field + b"\r\nconnection: close", 1),
                  "PUT", 400, "unsupported or oversized header")
        m.raw(signed + m.sign("GET", "/bkt/a/y"), "PUT", 400, "pipelined request")
        m.request("GET", "/bkt/a/x", 403, region="us-west-2", label="wrong signing scope")
        unsigned = re.sub(rb"(?m)^x-amz-content-sha256: [^\r]+",
                          b"x-amz-content-sha256: UNSIGNED-PAYLOAD", signed)
        m.raw(unsigned, "PUT", 403, "unsigned payload")
        m.raw(signed.replace(b"PUT /", b"PUT http://127.0.0.1/", 1), "PUT", 400, "absolute form")
        check(require_reaped(tree) == n, "refusal created a native worker")
        check((parent / "x").read_bytes() == x and (parent / "y").read_bytes() == y, "refusal changed objects")
        check(sentinel.read_bytes() == b"private fixture sentinel", "intermediate link crossed the mount")
        m.finish(0)
    say("refusals: zero new worker starts, no inherited mount descriptors, old bytes and sentinel intact")


def handshake(binary, env, new_tree):
    tree = new_tree("handshake")
    help_result = subprocess.run([binary, *CLI, "--help"], capture_output=True,
                                 env=env, timeout=WAIT, check=True)
    check(b"--signing-fd S" in help_result.stdout and help_result.stderr == b"", "mount help")
    for argv in ((), ("--dir-fd", "3", "--grant-fd", "3", "--signing-fd", "4"),
                 ("--dir-fd", "3", "--grant-fd", "4", "--signing-fd", "256"),
                 ("--dir-fd", "3", "--grant-fd", "4", "--signing-fd", "5", "--help"),
                 ("--grant-fd", "3", "--dir-fd", "4", "--signing-fd", "5")):
        bad = subprocess.run([binary, *CLI, *argv], capture_output=True, env=env, timeout=WAIT)
        check(bad.returncode == 2 and bad.stdout == b"", "bad CLI grammar")
    for kwargs in ({"signing_frame": b"NKFS1" + b"1" * 96 + b"\nx"},
                   {"signing_frame": b"NKFS1" + b"1" * 95},
                   {"signing_frame": b"NKFS1" + b"0" * 32 + b"1" * 64 + b"\n"},
                   {"signing_frame": b"NKFS1" + b"1" * 32 + b"0" * 64 + b"\n"},
                   {"signing_frame": b"NKFS1" + b"F" * 96 + b"\n"},
                   {"grant_tail": b"x"}, {"wrong_inode": True}, {"ttl": -1}):
        with Mount(binary, tree, env, **kwargs) as m:
            # Keep the grant live so each specific handshake fault is causal.
            m.finish(1, revoke=False)
    with Mount(binary, tree, env) as active:
        active.start()
        with Mount(binary, tree, env) as contender:
            contender.finish(1, revoke=False)
        active.finish(0)
    with Mount(binary, tree, env) as first:
        first.start()
        n = require_reaped(tree)
        check(n == 0, "launch or help started a worker")
        first.finish(0)
    say("handshake: grammar and redacted launch failures, exclusive lock and clean release")


def limits(binary, env, new_tree):
    tree = new_tree("connections")
    with Mount(binary, tree, env) as m:
        m.start()
        for _ in range(64):
            m.raw(b"GET / HTTP/1.0\r\n\r\n", "GET", 400, "counted connection refusal")
        m.finish(0, revoke=False)
        check(require_reaped(tree) == 0, "connection limit started a worker")
        try:
            client = m.socket()
        except ConnectionRefusedError:
            pass
        else:
            client.close()
            raise AssertionError("connection cap did not close ingress")

    tree = new_tree("content-cap")
    with Mount(binary, tree, env, cap=wirelib.MAX_CONTENT + 10) as m:
        m.start()
        max_body = b"\x00\xff" * (wirelib.MAX_CONTENT // 2)
        m.request("PUT", "/bkt/a/max", 200, body=max_body, label="global maximum")
        check(m.request("GET", "/bkt/a/max", 200)[1] == max_body, "global maximum read")
        n = require_reaped(tree)
        m.request("PUT", "/bkt/a/excess", 413, length=wirelib.MAX_CONTENT + 1, label="one byte over global cap")
        check(require_reaped(tree) == n == 2, "global content bound started a worker")
        m.finish(0)

    for what in ("entries", "bytes"):
        tree = new_tree("tree-" + what)
        leaf = tree / "store/bkt/a"
        leaf.mkdir(parents=True)
        if what == "entries":
            for n in range(4097):
                (leaf / f"k{n}").touch()
        else:
            with (leaf / "big").open("wb") as data:
                data.truncate((64 << 20) + 1)
        with Mount(binary, tree, env) as m:
            m.start()
            m.request("GET", LIST, 413, label="worker tree " + what)
            check(require_reaped(tree) == 1, "tree limits bypassed the worker")
            m.finish(0)
    say("bounds: accepted-connection cap, exact 1 MiB, cap plus one, off-page entry and byte quotas")


def revocations(binary, env, new_tree):
    for reason in ("stall", "eof", "extra", "signal", "deadline"):
        tree = new_tree("transfer-" + reason)
        ttl = 5 if reason == "deadline" else LIVE
        with Mount(binary, tree, env, ttl=ttl) as m:
            m.start()
            with m.socket() as client:
                data = b"must not publish"
                request = m.sign("PUT", "/bkt/a/x", data)
                client.sendall(request[:-10])
                # The header and an incomplete body arrived on the active
                # connection before authority is withdrawn.
                time.sleep(0.15)
                check(worker_pids(tree) == [], reason + ": started before whole body")
                if reason == "eof":
                    m.revoke()
                elif reason == "extra":
                    os.write(m.grant, b"x")
                elif reason == "signal":
                    m.process.send_signal(signal.SIGTERM)
                seconds = 12 if reason == "stall" else 7
                check(receive(client, 1024, seconds) == b"", reason + ": late bytes")
            if reason == "stall":
                check(m.process.poll() is None, "exchange timeout retired live mount")
                m.request("GET", "/bkt/a/x", 404)
                m.finish(0)
            else:
                m.finish(0, revoke=False)
                check(require_reaped(tree) == 0, reason + ": incomplete body started a worker")
            check(not (tree / "store").exists(), reason + ": incomplete body touched store")
    say("transfer: stalled body, grant EOF, extra control byte, signal and deadline withhold effects")


def publication(binary, env, new_tree):
    for phase, cancel in (("before", "grant"), ("before", "signal"), ("after", "signal")):
        tree = new_tree(f"publication-{phase}-{cancel}")
        leaf = tree / "store/bkt/a/x"
        old = b"old\x00\xff"
        new = b"new\xff\x00" * 1200
        with Mount(binary, tree, env) as initial:
            initial.start()
            initial.request("PUT", "/bkt/a/x", 200, body=old)
            initial.finish(0)
        control = tree / (".s3-test-hold-" + phase)
        control.touch()
        with Mount(binary, tree, env, generation=8) as m:
            m.start()
            old_credentials = m.creds
            with m.socket() as client:
                client.sendall(m.sign("PUT", "/bkt/a/x", new))
                client.shutdown(socket.SHUT_WR)
                note = tree / (".s3-test-" + phase)
                pid = wait_for(lambda: int(note.read_text() or "0") if note.exists() else None,
                               "native worker did not reach " + phase)
                check(pid == worker_pids(tree)[-1] and not gone(pid), "publication observer lost worker")
                expected = old if phase == "before" else new
                check(leaf.read_bytes() == expected, "wrong side of actual overwrite publication")
                stages = sorted(leaf.parent.glob(".soko-tmp-*"))
                check(len(stages) == (1 if phase == "before" else 0), "stage state at publication barrier")
                if cancel == "grant":
                    m.revoke()
                else:
                    m.process.send_signal(signal.SIGTERM)
                check(receive(client, 1024) == b"", "published success after revocation or interrupt")
            m.finish(1, revoke=False)
            check(require_reaped(tree) == 2, "interrupted worker not reaped")
        control.unlink()
        check(leaf.read_bytes() == expected, "interruption exposed a partial overwrite")
        with Mount(binary, tree, env, generation=9) as reopened:
            reopened.start()
            packet = signed_request(reopened.host, old_credentials, "GET", "/bkt/a/x")
            reopened.raw(packet, "GET", 403, "previous mount credentials")
            check(require_reaped(tree) == 2, "previous mount credentials started a worker")
            check(reopened.request("GET", "/bkt/a/x", 200)[1] == expected, "wrong whole bytes after reopen")
            listing(reopened.request("GET", LIST, 200)[1],
                    [("a/x", len(expected), etag(expected))], False)
            reopened.finish(0)
        check(sorted(leaf.parent.glob(".soko-tmp-*")) == stages, "reopen swept or exposed staging debris")
        check(require_reaped(tree) == 4, "reopened workers not reaped")
        say(f"publication {phase}/{cancel}: reaped worker, {len(expected)} whole bytes, {len(stages)} hidden stages")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--noko", required=True, type=Path)
    parser.add_argument("--worker", required=True, type=Path)
    parser.add_argument("--observed-worker", required=True, type=Path)
    parser.add_argument("--run-dir", required=True, type=Path)
    args = parser.parse_args()
    check(sys.platform == "darwin", "this native gate requires Darwin")
    with tempfile.TemporaryDirectory(prefix="s3-mount.", dir=args.run_dir) as directory:
        root = Path(directory).resolve()
        home = root / "home"
        home.mkdir(mode=0o700)
        env = {"HOME": str(home), "TMPDIR": str(root), "TMP": str(root), "TEMP": str(root),
               "PATH": "/usr/bin:/bin", "LC_ALL": "C", "OTEL_SDK_DISABLED": "true"}

        def install(name, worker):
            base = root / name
            base.mkdir(mode=0o700)
            host = base / "noko"
            shutil.copy2(args.noko.resolve(strict=True), host)
            shutil.copy2(worker.resolve(strict=True), base / "noko-storage")
            return host

        def new_tree(name):
            tree = root / name
            tree.mkdir(mode=0o700)
            return tree

        shipped = install("shipped-bin", args.worker)
        observed = install("observed-bin", args.observed_worker)
        tier_one(shipped, env, new_tree)
        handshake(observed, env, new_tree)
        refusals(observed, env, new_tree)
        limits(observed, env, new_tree)
        revocations(observed, env, new_tree)
        publication(observed, env, new_tree)
    say("native filesystem S3 mount acceptance passed")


if __name__ == "__main__":
    main()
