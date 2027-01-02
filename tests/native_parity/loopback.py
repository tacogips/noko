"""One owned `workflow serve --once` child and one direct loopback request."""
import json
import re
import secrets
import select
import socket
import subprocess

from contract import REFUSED

URL = re.compile(rb"^http://127\.0\.0\.1:([0-9]{1,5})/graphql\n$")


def exchange(journey, tail, query, auth="good", host="good", env=None, pass_fds=()):
    """Serve once, POST one query, reap the child and return what really happened."""
    token = secrets.token_hex(32)
    other = secrets.token_hex(32)
    journey.secrets += [token, other]
    child = subprocess.Popen([str(journey.binary), *map(str, tail)], cwd=journey.work, env=env or journey.env,
                             pass_fds=pass_fds, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                             stderr=subprocess.PIPE)
    try:
        child.stdin.write(token.encode() + b"\n")
        child.stdin.close()
        child.stdin = None
        if not select.select([child.stdout], [], [], 20)[0]:
            raise AssertionError("no announcement before the timeout")
        match = URL.match(child.stdout.readline())
        if not match or not 1 <= int(match.group(1)) <= 65535:
            raise AssertionError("bad announcement")
        port = int(match.group(1))
        body = json.dumps({"query": query}).encode()
        authority = f"127.0.0.1:{port}" if host == "good" else f"localhost:{port}"
        lines = ["POST /graphql HTTP/1.1", f"Host: {authority}", "Content-Type: application/json",
                 f"Content-Length: {len(body)}"]
        if auth != "none":
            lines.append(f"Authorization: Bearer {token if auth == 'good' else other}")
        reply = b""
        with socket.create_connection(("127.0.0.1", port), timeout=20) as sock:
            sock.sendall(("\r\n".join(lines) + "\r\n\r\n").encode() + body)
            while len(reply) <= 1 << 17:
                try:
                    chunk = sock.recv(65536)
                except ConnectionResetError:
                    break
                if not chunk:
                    break
                reply += chunk
        out, err = child.communicate(timeout=30)
    finally:
        if child.poll() is None:
            child.kill()
            child.communicate(timeout=15)
    head, _, payload = reply.partition(b"\r\n\r\n")
    status = re.match(rb"HTTP/1\.1 ([0-9]{3}) ", head)
    if not status:
        raise AssertionError("no HTTP reply")
    result = dict(status=int(status.group(1)), body=payload.decode("utf-8"), exit=child.returncode,
                  stdout=out.decode("utf-8"), stderr=err.decode("utf-8"))
    for text in (result["body"], result["stdout"], result["stderr"]):
        if token in text or other in text:
            raise AssertionError("a bearer value leaked")
    journey.note(f"http {tail[1:4]}: {result!r}")
    result["json"] = json.loads(result["body"])
    return result


def streams(result):
    return dict(exit=result["exit"], stdout=result["stdout"], stderr=result["stderr"])


def clean_exit():
    return dict(exit=0, stdout="", stderr="")


def data_reply(result):
    return dict(code=result["status"], reply=result["json"], **streams(result))


def refusal(result):
    """Normalise a GraphQL error reply that carries no data."""
    document = result["json"]
    refused = (result["status"] in (200, 400) and bool(document.get("errors"))
               and document.get("data") is None)
    return dict(code=REFUSED if refused else result["status"], **streams(result))


def transport_refusals(journey, tail, query, after=None, **options):
    """Missing bearer, wrong bearer and wrong Host. `after` adds state checks."""
    for name, auth, host in (("reject missing bearer", "none", "good"), ("reject wrong bearer", "other", "good"),
                             ("reject wrong host", "good", "other")):
        check = after() if after else None
        result = exchange(journey, tail, query, auth=auth, host=host, **options)
        state = check() if check else {}
        journey.act(name,
                    dict(code=401, noData=True, **clean_exit(), **{key: True for key in state}),
                    dict(code=result["status"], noData=result["json"].get("data") is None, **streams(result), **state))
