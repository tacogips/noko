#!/usr/bin/env python3
"""Real `noko ai run --http` against a synthetic loopback server, debug and speed builds.

usage: check.py WORK_DIR NOKO_BINARY [NOKO_BINARY ...]

Every case starts its own loopback server on an ephemeral port. The server
records each connection and request. Nothing here uses a provider, a real
credential, the public network or a user workspace.
"""
import base64
import json
import re
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
TOKEN = re.search(r'LOOPBACK_TOKEN\s*::\s*"([^"]+)"', (ROOT / "odin/httpturns/policy.odin").read_text()).group(1)
FAILURES = []

# provider -> (base path, request target for model M, auth header name)
PROVIDERS = {
    "openai": ("/v1", "/v1/responses", "authorization"),
    "anthropic": ("/v1", "/v1/messages", "x-api-key"),
    "gemini": ("/v1beta", "/v1beta/models/M:streamGenerateContent?alt=sse", "x-goog-api-key"),
    "openrouter": ("/api/v1", "/api/v1/chat/completions", "authorization"),
    "cursor-api": ("/v0", "/v0/agents", "authorization"),
}
PROMPTS = ['plain prompt', 'quote " back\\slash\nline é ☃']


def fail(message):
    FAILURES.append(message)
    print("FAIL:", message, file=sys.stderr, flush=True)


def expect(cond, message):
    if not cond:
        fail(message)
    return cond


def sse(*frames, done=False):
    out = b""
    for kind, data in frames:
        head = f"event: {kind}\n".encode() if kind else b""
        out += head + b"data: " + json.dumps(data).encode() + b"\n\n"
    return out


def stream(provider, text, stop="end", usage=True, tool=False):
    """A complete valid body for the provider."""
    if provider == "openai":
        frames = [("response.output_text.delta", {"type": "response.output_text.delta", "delta": text})]
        u = {"input_tokens": 3, "output_tokens": 2} if usage else None
        done = {"type": "response.completed", "response": {"status": "completed"}}
        if u:
            done["response"]["usage"] = u
        return sse(*frames, ("response.completed", done))
    if provider == "anthropic":
        reason = "tool_use" if tool else "end_turn"
        frames = [("content_block_delta", {"type": "content_block_delta", "delta": {"type": "text_delta", "text": text}}),
                  ("message_delta", {"type": "message_delta", "delta": {"stop_reason": reason},
                                     **({"usage": {"input_tokens": 3, "output_tokens": 2}} if usage else {})}),
                  ("message_stop", {"type": "message_stop"})]
        return sse(*frames)
    if provider == "gemini":
        chunk = {"candidates": [{"content": {"parts": [{"text": text}]}, "finishReason": "STOP"}]}
        if usage:
            chunk["usageMetadata"] = {"promptTokenCount": 3, "candidatesTokenCount": 2}
        return sse((None, chunk))
    if provider == "openrouter":
        reason = "tool_calls" if tool else "stop"
        chunk = {"choices": [{"delta": {"content": text}, "finish_reason": reason}]}
        frames = [(None, chunk)]
        if usage:
            frames.append((None, {"choices": [], "usage": {"prompt_tokens": 3, "completion_tokens": 2, "cost": 0.5}}))
        return sse(*frames) + b"data: [DONE]\n\n"
    return json.dumps({"id": "bc-1", "result": text}).encode()


def request_handler(outer, handler, *, count_in_setup=True):
    class H(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def setup(self):
            if count_in_setup:
                outer.connections += 1
            super().setup()

        def do_POST(self):
            n = int(self.headers.get("content-length", "0"))
            body = self.rfile.read(n)
            outer.requests.append((self.path, {k.lower(): v for k, v in self.headers.items()}, body))
            try:
                handler(self, outer)
            except (BrokenPipeError, ConnectionResetError):
                pass

        def log_message(self, *args):
            pass

    return H


class Server:
    def __init__(self, handler):
        self.requests, self.connections = [], 0
        H = request_handler(self, handler)
        self.httpd = ThreadingHTTPServer(("127.0.0.1", 0), H)
        self.port = self.httpd.server_address[1]
        threading.Thread(target=self.httpd.serve_forever, daemon=True).start()

    def close(self):
        self.httpd.shutdown()
        self.httpd.server_close()


def reply(h, code, body, ctype="text/event-stream", extra=()):
    h.send_response(code)
    h.send_header("Content-Type", ctype)
    h.send_header("Content-Length", str(len(body)))
    h.send_header("Connection", "close")
    for k, v in extra:
        h.send_header(k, v)
    h.end_headers()
    h.wfile.write(body)
    h.wfile.flush()


def chunked_head(h):
    """A 200 stream head with chunked framing. The client refuses close-delimited bodies."""
    h.send_response(200)
    h.send_header("Content-Type", "text/event-stream")
    h.send_header("Transfer-Encoding", "chunked")
    h.end_headers()
    h.wfile.flush()


def chunk(h, data):
    h.wfile.write(b"%x\r\n" % len(data) + data + b"\r\n")
    h.wfile.flush()


def strings_of(node):
    """Every decoded JSON string value, so escapes and non-ASCII compare exactly."""
    if isinstance(node, str):
        return {node}
    found = set()
    if isinstance(node, dict):
        for value in node.values():
            found |= strings_of(value)
    elif isinstance(node, list):
        for value in node:
            found |= strings_of(value)
    return found


def ctype_of(provider):
    return "application/json" if provider == "cursor-api" else "text/event-stream"


def noko(binary, provider, port, *, prompt, model="m-1", usage=False, deadline=None, stdin=False, extra=(), pass_fds=()):
    base = f"http://127.0.0.1:{port}{PROVIDERS[provider][0]}"
    args = [str(binary), "ai", "run", "--authorize-launch", "--http", provider, "--grant-provider", provider,
            "--model", model, "--grant-model", model, "--endpoint", base, "--grant-endpoint", base, "--test-loopback"]
    if usage:
        args.append("--usage")
    if deadline:
        args += ["--deadline-ms", str(deadline)]
    args += list(extra)
    args += ["--prompt-stdin"] if stdin else ["--", prompt]
    return subprocess.run(args, input=prompt.encode() if stdin else b"", stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                          timeout=60, pass_fds=pass_fds)


def success_cases(binary, label):
    for provider, (_, target, auth) in PROVIDERS.items():
        for stdin in (False, True):
            for prompt in PROMPTS:
                for usage in (False, True):
                    srv = Server(lambda h, s, p=provider: reply(h, 200, stream(p, "ANSWER"), ctype_of(p)))
                    try:
                        done = noko(binary, provider, srv.port, prompt=prompt, usage=usage, stdin=stdin)
                    finally:
                        srv.close()
                    tag = f"{label} {provider} stdin={stdin} usage={usage}"
                    expect(done.returncode == 0, f"{tag}: exit {done.returncode} stderr {done.stderr[-300:]!r}")
                    expect(done.stdout == b"ANSWER\n", f"{tag}: stdout {done.stdout!r}")
                    expect(srv.connections == 1 and len(srv.requests) == 1, f"{tag}: {srv.connections} connections")
                    if not srv.requests:
                        continue
                    path, headers, body = srv.requests[0]
                    expect(path == target.replace("M", "m-1") if provider == "gemini" else path == target, f"{tag}: target {path}")
                    expect(headers.get("host") == f"127.0.0.1:{srv.port}", f"{tag}: host {headers.get('host')}")
                    value = headers.get(auth, "")
                    if provider == "cursor-api":
                        expect(value.startswith("Basic ") and base64.b64decode(value[6:]).decode().startswith(TOKEN),
                               f"{tag}: basic auth")
                    elif auth == "authorization":
                        expect(value == f"Bearer {TOKEN}", f"{tag}: bearer")
                    else:
                        expect(value == TOKEN, f"{tag}: key header")
                    if provider == "anthropic":
                        expect(bool(headers.get("anthropic-version")), f"{tag}: anthropic-version")
                    expect(any(prompt in s for s in strings_of(json.loads(body))), f"{tag}: prompt not in body")
                    expect(b"m-1" in body or provider == "gemini", f"{tag}: model not in body")
                    err = done.stderr.decode(errors="replace")
                    expect("noko http status provider=" + provider in err, f"{tag}: missing status line")
                    expect(("usage" in err.replace("noko http status", "")) == usage, f"{tag}: usage line presence")
                    if usage:
                        counts = "input=? output=?" if provider == "cursor-api" else "input=3 output=2"
                        cost = "0.500000000" if provider == "openrouter" else "?"
                        line = (f"noko: {provider} usage serial=1 {counts} cached=? total=? reasoning=? "
                                f"window=? cost_usd={cost}")
                        expect(line in err.splitlines(), f"{tag}: usage line {err[-300:]!r}")
                    for secret in (TOKEN, base64.b64encode(TOKEN.encode()).decode()):
                        expect(secret not in err and secret.encode() not in done.stdout, f"{tag}: secret in output")


def tool_cases(binary, label):
    for provider in ("anthropic", "openrouter"):
        srv = Server(lambda h, s, p=provider: reply(h, 200, stream(p, "T", tool=True)))
        done = noko(binary, provider, srv.port, prompt="x")
        srv.close()
        expect(done.returncode == 3 and done.stdout == b"", f"{label} {provider} tool stop: exit {done.returncode}")
        ctrl = Server(lambda h, s, p=provider: reply(h, 200, stream(p, "T")))
        ok = noko(binary, provider, ctrl.port, prompt="x")
        ctrl.close()
        expect(ok.returncode == 0, f"{label} {provider} control: exit {ok.returncode}")


def refusal_cases(binary, label):
    # redirect, 429 and disconnect: exactly one connection and never exit 0
    def redirect(h, s):
        reply(h, 302, b"", extra=(("Location", "http://127.0.0.1:9/x"),))

    def limited(h, s):
        reply(h, 429, b'{"error":"slow"}', "application/json")

    def drop(h, s):
        h.connection.close()

    for name, handler in (("redirect", redirect), ("429", limited), ("disconnect", drop)):
        srv = Server(handler)
        done = noko(binary, "openai", srv.port, prompt="x")
        time.sleep(0.2)
        srv.close()
        expect(done.returncode not in (0, 124), f"{label} {name}: exit {done.returncode}")
        expect(srv.connections == 1 and len(srv.requests) <= 1, f"{label} {name}: {srv.connections} connections")
        expect(done.stdout == b"", f"{label} {name}: stdout {done.stdout!r}")
    # stalls: a head that never comes and an idle body both end at the deadline
    for name, handler in (("head-stall", lambda h, s: time.sleep(5)),
                          ("idle-stall", lambda h, s: (chunked_head(h), time.sleep(5)))):
        srv = Server(handler)
        started = time.time()
        done = noko(binary, "openai", srv.port, prompt="x", deadline=800)
        srv.close()
        expect(done.returncode == 124, f"{label} {name}: exit {done.returncode}")
        expect(time.time() - started < 4, f"{label} {name}: too slow")
        expect(srv.connections == 1, f"{label} {name}: {srv.connections} connections")
        expect(b"unknown_outcome=true" in done.stderr, f"{label} {name}: unknown outcome not reported")
    # revocation mid-stream: exit 3, one connection, uncertainty kept
    import os
    rd, wr = os.pipe()
    os.set_inheritable(rd, True)

    def slow(h, s):
        chunked_head(h)
        chunk(h, sse(("response.output_text.delta", {"type": "response.output_text.delta", "delta": "p"})))
        os.write(wr, b"x")
        time.sleep(5)

    srv = Server(slow)
    done = noko(binary, "openai", srv.port, prompt="x", deadline=20000, extra=("--revoke-fd", str(rd)), pass_fds=(rd,))
    srv.close()
    os.close(rd)
    os.close(wr)
    expect(done.returncode == 3, f"{label} revoke: exit {done.returncode}")
    expect(b"unknown_outcome=true" in done.stderr and srv.connections == 1, f"{label} revoke: facts")
    expect(done.stdout == b"", f"{label} revoke: stdout {done.stdout!r}")
    # denied endpoints are never contacted
    srv = Server(lambda h, s: reply(h, 200, stream("openai", "A")))
    for case, extra in (("model", ["--grant-model", "other"]), ("endpoint", ["--grant-endpoint", "http://127.0.0.1:1/v1"]),
                        ("provider", ["--grant-provider", "anthropic"])):
        base = f"http://127.0.0.1:{srv.port}/v1"
        args = [str(binary), "ai", "run", "--authorize-launch", "--http", "openai", "--grant-provider", "openai", "--model", "m-1",
                "--grant-model", "m-1", "--endpoint", base, "--grant-endpoint", base, "--test-loopback", "--", "x"]
        key = extra[0]
        args[args.index(key) + 1] = extra[1]
        done = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=30)
        expect(done.returncode in (2, 3), f"{label} denied {case}: exit {done.returncode}")
    # a public base is blocked before any connection, with exit 3
    args = [str(binary), "ai", "run", "--authorize-launch", "--http", "openai", "--grant-provider", "openai", "--model", "m-1",
            "--grant-model", "m-1", "--endpoint", "https://api.openai.com/v1", "--grant-endpoint", "https://api.openai.com/v1",
            "--credential-fd", "3", "--", "x"]
    done = subprocess.run(args, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=30, pass_fds=())
    expect(done.returncode in (2, 3), f"{label} public base: exit {done.returncode}")
    expect(srv.connections == 0, f"{label} denied cases reached the server")
    srv.close()


def help_cases(binary, label):
    done = subprocess.run([str(binary), "ai", "run", "--help"], stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=30)
    text = done.stdout.decode()
    expect(done.returncode == 0 and "--http PROVIDER" in text, f"{label} help lacks the HTTP route")
    # the old local routes stay documented
    for old in ("--claude PATH", "--codex PATH", "--protocol PROFILE"):
        expect(old in text, f"{label} help lost {old}")
    # an HTTP option without --http is refused as usage
    done = subprocess.run([str(binary), "ai", "run", "--authorize-launch", "--grant-provider", "openai", "--", "x"],
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=30)
    expect(done.returncode == 2, f"{label} bare HTTP option: exit {done.returncode}")


def main():
    # The HTTP model and provider transport gates import the shared fixtures
    # by file path. Only the standalone Turn gate runs the decision cases.
    import decision_cases

    work = Path(sys.argv[1])
    work.mkdir(parents=True, exist_ok=True)
    for binary in sys.argv[2:]:
        label = Path(binary).parent.name
        (work / label).mkdir(exist_ok=True)
        help_cases(binary, label)
        success_cases(binary, label)
        tool_cases(binary, label)
        refusal_cases(binary, label)
        decision_cases.cases(binary, work / label, Server, reply, TOKEN, expect)
    if FAILURES:
        raise SystemExit(f"{len(FAILURES)} HTTP turn CLI checks failed")
    print(f"HTTP turn CLI checks passed for {len(sys.argv) - 2} builds")


if __name__ == "__main__":
    main()
