"""Offline typed command cases with private HOME and a new configured model."""
import copy
import hashlib
import json
import os
import secrets
import select
import signal
import socket
import subprocess


def packed(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":")).encode()


def command(binary, provider, route, port, model, body):
    base = f"http://127.0.0.1:{port}" + ("/v1" if provider == "typesafe" else "/api")
    return [str(binary), "ai", "decide", "--authorize-decision", "--request-stdin", "--test-loopback",
            "--provider", provider, "--grant-provider", provider, "--model", model, "--grant-model", model,
            "--route", route, "--grant-route", route, "--endpoint", base, "--grant-endpoint", base,
            "--workspace-id", "7", "--generation", "9", "--grant-sha256", hashlib.sha256(body).hexdigest(),
            "--deadline-ms", "2000"]


def cases(binary, work, server, reply, token, expect):
    home = work / "typed-home"
    home.mkdir(mode=0o700, exist_ok=True)
    env = {key: str(home) for key in ("HOME", "TMPDIR", "TMP", "TEMP")}
    env["PATH"] = os.environ["PATH"]
    model = secrets.token_hex(10)
    usage = {"input_tokens": 10, "output_tokens": 5, "cost": 0.2}
    noul = {"type": "noul", "noul": 0.8}
    base_req = {"model": model, "state": "context", "questions": {"answer": {"type": "noul", "instructions": "classify"}}}
    base_reply = {"model": model, "answers": {"answer": noul}, "usage": usage}
    mixed_req = copy.deepcopy(base_req)
    mixed_req["questions"].update(
        choice={"type": "choice", "instructions": "choose", "criteria": {"a": "A", "b": "B"}},
        score={"type": "score", "instructions": "score", "criteria": ["low", "high"]},
        box={"type": "box", "instructions": "find"},
    )
    mixed_reply = copy.deepcopy(base_reply)
    mixed_reply["answers"].update(
        choice={"type": "choice", "choice": "a", "confidence": 0.6, "probabilities": {"a": 0.7, "b": 0.3}},
        score={"type": "score", "score": 0.4, "confidence": 0.2, "legend": {"0": "low", "1": "high"},
               "probabilities": {"0": 0.6, "1": 0.4}},
        box={"type": "box", "box": {"top": 0.1, "bottom": 0.8, "left": 0.2, "right": 0.9}, "confidence": 0.9},
    )
    ext_request = {"model": model, "state": "a東京😀!abcdef",
                   "fields": {"place": {"type": "text"}, "items": {"type": "list", "items": "text"}}}
    ext_reply = {"model": model, "answers": {"place": {"type": "text", "value": "東京", "span": [1, 3]},
                 "items": {"type": "list", "value": ["😀", "unlocated"], "spans": [[3, 4], None]}}, "usage": usage}

    def sanitized(data):
        return data.replace(token.encode(), b"<redacted>")

    def invoke(name, provider="openrouter", route="decisions", proposal=base_req, response=base_reply,
               code=0, stderr=b"", http_status=200, edit=None, send=None, connections=1, public=None):
        sent_body = packed(proposal) if isinstance(proposal, dict) else proposal
        received = packed(response) if isinstance(response, dict) else response
        listener = server(send or (lambda h, _: reply(h, http_status, received, "application/json")))
        try:
            argv = command(binary, provider, route, listener.port, model, sent_body)
            if edit:
                edit(argv)
            result = subprocess.run(argv, input=sent_body, capture_output=True, cwd=home, env=env, timeout=8)
        finally:
            listener.close()
        ok = expect(result.returncode == code and result.stderr == stderr,
                    f"typed {name}: exit={result.returncode}, stderr={sanitized(result.stderr)!r}, expected {code} {sanitized(stderr)!r}")
        expect(listener.connections == connections and len(listener.requests) == connections,
               f"typed {name}: connections={listener.connections}, POSTs={len(listener.requests)}")
        for target, headers, request in listener.requests:
            expected_target = "/v1/systemone" if provider == "typesafe" else f"/api/alpha/{route}"
            expect(target == expected_target and headers.get("authorization") == "Bearer " + token,
                   f"typed {name}: wrong POST destination or authorization")
            expected_wire = {**proposal, "assets": {}} if provider == "typesafe" else proposal
            expect(headers.get("content-type") == "application/json" and
                   "typesafe-danger-zone-images" not in headers, f"typed {name}: wrong media or image header")
            expect(json.loads(request) == expected_wire, f"typed {name}: request changed")
        expect(token.encode() not in result.stdout + result.stderr, f"typed {name}: token reflected")
        if code:
            expect(not result.stdout, f"typed {name}: published on failure")
        elif ok:
            expect(result.stdout.count(b"\n") == 1 and result.stdout.endswith(b"\n") and
                   json.loads(result.stdout) == (response if public is None else public), f"typed {name}: invalid result")

    invoke("baseline openrouter")
    invoke("baseline typesafe", provider="typesafe", response={**base_reply, "usage": usage})
    invoke("baseline extraction", route="extractions", proposal=ext_request, response=ext_reply)
    invalid_request = b"noko: invalid decision request\n"
    invoke("typesafe box rejected", provider="typesafe", proposal=mixed_req, response=mixed_reply,
           code=2, stderr=invalid_request, connections=0)
    system_req, system_reply = copy.deepcopy(mixed_req), copy.deepcopy(mixed_reply)
    del system_req["questions"]["box"]
    del system_reply["answers"]["box"]
    invoke("mixed typesafe", provider="typesafe", proposal=system_req, response=system_reply)
    invoke("mixed openrouter", proposal={**mixed_req, "provider": {"allow_fallbacks": False}}, response=mixed_reply)
    no_usage = {key: value for key, value in base_reply.items() if key != "usage"}
    invoke("optional typesafe usage", provider="typesafe", response=no_usage)
    invoke("refusal", response={**base_reply, "answers": {"answer": {"type": "refusal", "message": token}}},
           code=1, stderr=b"refused: answer\n")
    refusal_req = copy.deepcopy(system_req)
    refusal_req["questions"]["box"] = base_req["questions"]["answer"]
    mixed_refused = copy.deepcopy(system_reply)
    mixed_refused["answers"]["score"] = {"type": "refusal"}
    mixed_refused["answers"]["box"] = {"type": "refusal"}
    invoke("mixed refusal", provider="typesafe", proposal=refusal_req, response=mixed_refused,
           code=1, stderr=b"refused: box\n")
    invalid_response = b"noko: invalid decision response\n"
    for name, response in (
        ("wrong model", {**base_reply, "model": model + "x"}),
        ("missing key", {**base_reply, "answers": {}}),
        ("extra key", {**base_reply, "answers": {"answer": noul, "another": noul}}),
        ("duplicate key", packed(base_reply).replace(b'{"answer":', b'{"answer":null,"answer":')),
        ("wrong kind", {**base_reply, "answers": {"answer": {"type": "score", "score": 0}}}),
        ("invalid probability", {**base_reply, "answers": {"answer": {"type": "noul", "noul": 2}}}),
        ("invalid count", {**base_reply, "usage": {"input_tokens": "1", "output_tokens": 2}}),
        ("overflowing usage", {**base_reply, "usage": {"input_tokens": 2**64 - 1, "output_tokens": 1}}),
        ("required usage", no_usage),
        ("invalid UTF-8", packed(base_reply) + b"\xff"),
        ("partial JSON", packed(base_reply)[:-1]),
        ("oversize", packed(base_reply) + b" " * (1024 * 1024)),
    ):
        invoke(name, response=response, code=1, stderr=invalid_response)
    for name, patch in (
        ("legend", {"legend": {"0": "wrong", "1": "high"}}),
        ("distributions", {"probabilities": {"0": 1}}),
        ("confidence", {"confidence": -1}),
    ):
        response = copy.deepcopy(system_reply)
        response["answers"]["score"].update(patch)
        invoke(name, provider="typesafe", proposal=system_req, response=response, code=1, stderr=invalid_response)
    for name, patch in (
        ("invalid span", {"spans": [[3, 5], None]}),
        ("reversed span", {"spans": [[4, 3], None]}),
        ("out of bounds", {"spans": [[3, 100], None]}),
        ("ambiguous alias", {"values": ["😀", "unlocated"]}),
        ("reflected credential", {"value": ["😀", token]}),
    ):
        response = copy.deepcopy(ext_reply)
        response["answers"]["items"].update(patch)
        invoke(name, route="extractions", proposal=ext_request, response=response, code=1, stderr=invalid_response)

    for count, kind in ((10, "score"), (11, "score"), (128, "choice"), (129, "choice")):
        keys = [str(i) for i in range(count)]
        question = {"type": kind, "instructions": "rate",
                    "criteria": keys if kind == "score" else dict(zip(keys, keys))}
        answer = {"type": kind, kind: 0 if kind == "score" else keys[0],
                  "confidence": 0, "probabilities": {key: int(key == "0") for key in keys}}
        if kind == "score":
            answer["legend"] = dict(zip(keys, keys))
        allowed = count in (10, 128)
        invoke(f"typesafe {kind} {count}", provider="typesafe",
               proposal={**base_req, "questions": {"answer": question}},
               response={**base_reply, "answers": {"answer": answer}},
               code=0 if allowed else 2, stderr=b"" if allowed else invalid_request, connections=int(allowed))
    for name, proposal in (
        ("assets", {**base_req, "assets": {}}),
        ("image state", {**base_req, "state": [{"type": "image", "id": "fixture"}]}),
        ("image instructions", {**base_req, "questions": {"answer": {"type": "noul", "instructions": []}}}),
    ):
        invoke(name, provider="typesafe", proposal=proposal, code=2, stderr=invalid_request, connections=0)
    for item in ("number", "date"):
        proposal = copy.deepcopy(ext_request)
        proposal["fields"]["items"]["items"] = item
        invoke(f"extraction {item} items", route="extractions", proposal=proposal,
               code=2, stderr=invalid_request, connections=0)
    invoke("external Miko provider", code=2, stderr=b"noko: unknown decision provider\n", connections=0,
           edit=lambda argv: [argv.__setitem__(argv.index(flag) + 1, "systemone")
                              for flag in ("--provider", "--grant-provider")])

    invoke("zero optional usage", provider="typesafe",
           response={**base_reply, "usage": {"input_tokens": 0, "output_tokens": 0, "cost": 0, "is_byok": False}})
    for name, bad_usage in (
        ("null", None), ("missing count", {"input_tokens": 0}),
        ("overflow", {"input_tokens": 2**64 - 1, "output_tokens": 1}),
        ("cost", {**usage, "cost": "0"}), ("byok", {**usage, "is_byok": 0}),
    ):
        invoke(f"typesafe {name} usage", provider="typesafe", response={**base_reply, "usage": bad_usage},
               code=1, stderr=invalid_response)
    for field, value in (("confidence", None), ("probabilities", {}), ("legend", {})):
        invoke(f"typesafe inapplicable {field}", provider="typesafe",
               response={**base_reply, "answers": {"answer": {**noul, field: value}}},
               code=1, stderr=invalid_response)
    reflected_req, reflected_reply = copy.deepcopy(system_req), copy.deepcopy(system_reply)
    reflected_req["questions"]["score"]["criteria"][0] = token
    reflected_reply["answers"]["score"]["legend"]["0"] = token
    reflected_wire = packed(reflected_reply).replace(token.encode(), b"\\u%04x" % ord(token[0]) + token[1:].encode())
    invoke("typesafe reflected legend", provider="typesafe", proposal=reflected_req, response=reflected_wire,
           code=1, stderr=invalid_response)
    reflected_req, reflected_reply = copy.deepcopy(system_req), copy.deepcopy(system_reply)
    choice = reflected_req["questions"]["choice"]["criteria"]
    choice[token] = choice.pop("a")
    answer = reflected_reply["answers"]["choice"]
    answer["choice"] = token
    answer["probabilities"][token] = answer["probabilities"].pop("a")
    invoke("typesafe reflected choice", provider="typesafe", proposal=reflected_req, response=reflected_reply,
           code=1, stderr=invalid_response)
    reflected_reply["answers"]["score"] = {"type": "refusal"}
    invoke("typesafe refusal with reflected sibling", provider="typesafe", proposal=reflected_req,
           response=reflected_reply, code=1, stderr=invalid_response)
    bad_refusal = copy.deepcopy(mixed_refused)
    bad_refusal["answers"]["choice"]["confidence"] = None
    invoke("typesafe refusal with bad sibling", provider="typesafe", proposal=refusal_req, response=bad_refusal,
           code=1, stderr=invalid_response)

    extraction_refused = copy.deepcopy(ext_reply)
    extraction_refused["answers"]["place"] = {"type": "refusal", "message": token}
    invoke("extraction refusal", route="extractions", proposal=ext_request, response=extraction_refused,
           code=1, stderr=b"refused: place\n")
    extraction_refused["answers"]["items"] = {"type": "list", "value": None, "spans": None}
    invoke("extraction refusal with null sibling", route="extractions", proposal=ext_request,
           response=extraction_refused, code=1, stderr=invalid_response)
    alias_response = copy.deepcopy(ext_reply)
    alias = alias_response["answers"]["items"]
    alias["values"] = alias.pop("value")
    invoke("extraction plural alias", route="extractions", proposal=ext_request, response=alias_response, public=ext_reply)
    empty_response = {**ext_reply, "answers": {"place": {"type": "text", "value": "", "span": [1, 1]},
                      "items": {"type": "list", "value": [], "spans": []}}}
    invoke("extraction empty values", route="extractions", proposal=ext_request, response=empty_response)
    for name, patch in (
        ("null text", {"type": "text", "value": None, "span": None}),
        ("byte interval", {"type": "text", "value": "東京", "span": [1, 7]}),
        ("unequal source", {"type": "text", "value": "京東", "span": [1, 3]}),
        ("wrong kind", {"type": "list", "value": [], "spans": []}),
    ):
        invoke(f"extraction {name}", route="extractions", proposal=ext_request,
               response={**ext_reply, "answers": {**ext_reply["answers"], "place": patch}},
               code=1, stderr=invalid_response)
    invoke("extraction malformed id", route="extractions", proposal=ext_request, response={**ext_reply, "id": 5},
           code=1, stderr=invalid_response)
    invoke("extraction dated model alias", route="extractions", proposal=ext_request,
           response={**ext_reply, "model": model + "-2026-01-01"}, code=1, stderr=invalid_response)
    for provider, route, proposal, response, key in (
        ("typesafe", "decisions", base_req, base_reply, b"answer"),
        ("openrouter", "extractions", ext_request, ext_reply, b"place"),
    ):
        args = dict(provider=provider, route=route, proposal=proposal)
        raw_typed = packed(response)
        for name, bad in (
            ("error envelope", {**response, "error": {"message": token}}),
            ("wrong model", {**response, "model": model + "x"}),
            ("missing keys", {**response, "answers": {}}),
            ("extra key", {**response, "answers": {**response["answers"], "extra": noul}}),
            ("escaped duplicate", raw_typed.replace(b'"' + key + b'":',
             b'"\\u%04x' % key[0] + key[1:] + b'":null,"' + key + b'":')),
            ("invalid UTF-8", raw_typed + b"\xff"),
            ("truncated JSON", raw_typed[:-1]),
            ("trailing JSON", raw_typed + b"true"),
            ("oversize", raw_typed + b" " * (1024 * 1024)),
        ):
            invoke(f"{provider} {name}", **args, response=bad, code=1, stderr=invalid_response)
        for status in (201, 302, 503):
            diagnostic = b"noko: provider server error\n" if status == 503 else b"noko: unexpected provider status\n"
            invoke(f"{provider} status {status}", **args, response=response, http_status=status, code=1, stderr=diagnostic)

    raw = packed(base_reply)
    head = b"HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: "
    for name, raw_reply in (
        ("truncated framing", head + str(len(raw) + 1).encode() + b"\r\n\r\n" + raw),
        ("trailing bytes", head + str(len(raw)).encode() + b"\r\n\r\n" + raw + b"x"),
        ("duplicate head", b"HTTP/1.1 100 Continue\r\n\r\n" + head + str(len(raw)).encode() + b"\r\n\r\n" + raw),
    ):
        invoke(name, code=1, stderr=invalid_response, send=lambda h, _, wire=raw_reply: h.connection.sendall(wire))
    for status, diagnostic in (
        (302, b"noko: unexpected provider status\n"),
        (401, b"noko: provider unauthorized (401)\n"),
        (402, b"insufficient credits\n"),
        (429, b"noko: provider rate limited (429)\n"),
        (503, b"noko: provider server error\n"),
    ):
        invoke(f"status {status}", response=token.encode(), http_status=status, code=1, stderr=diagnostic)

    redirect = server(lambda h, _: reply(h, 200, raw, "application/json"))
    try:
        for provider, route, proposal in (("openrouter", "decisions", base_req), ("typesafe", "decisions", base_req),
                                           ("openrouter", "extractions", ext_request)):
            invoke(f"{provider}/{route} redirect with location", provider=provider, route=route, proposal=proposal,
                   code=1, stderr=b"noko: unexpected provider status\n",
                   send=lambda h, _: reply(h, 302, b"", "application/json",
                                           (("Location", f"http://127.0.0.1:{redirect.port}/redirect"),)))
        expect(redirect.connections == 0, "typed redirect contacted a second endpoint")
    finally:
        redirect.close()

    chunked = (b"HTTP/1.1 200 OK\r\nConnection: close\r\nTransfer-Encoding: chunked\r\n\r\n"
               + b"%x\r\n" % len(raw) + raw + b"\r\n0\r\n\r\n")
    invoke("complete chunked framing", send=lambda h, _: h.connection.sendall(chunked))

    authority = b"noko: decision authority mismatch\n"
    invalid = b"noko: invalid decision arguments\n"
    for name, arg, value, code, diagnostic in (
        ("digest", "--grant-sha256", "0" * 64, 3, authority),
        ("grant service", "--grant-provider", "typesafe", 2, invalid),
        ("grant base", "--grant-endpoint", "http://127.0.0.1:1/api", 3, authority),
        ("grant route", "--grant-route", "extractions", 3, authority),
        ("workspace", "--workspace-id", "0", 2, invalid),
        ("generation", "--generation", "01", 2, invalid),
    ):
        invoke(name, code=code, stderr=diagnostic, connections=0,
               edit=lambda argv, flag=arg, replace=value: argv.__setitem__(argv.index(flag) + 1, replace))
    invoke("credential option", code=2, stderr=invalid, connections=0,
           edit=lambda argv: argv.extend(("--credential-fd", "3")))
    for name, proposal in (
        ("unknown constraint", {**base_req, "provider": {"sort": "price"}}),
        ("fallback", {**base_req, "provider": {"allow_fallbacks": True}}),
        ("request key", {**base_req, "questions": {"/": base_req["questions"]["answer"]}}),
    ):
        invoke(name, proposal=proposal, code=2, stderr=b"noko: invalid decision request\n", connections=0)

    for provider, route, proposal, response in (
        ("openrouter", "decisions", base_req, base_reply),
        ("typesafe", "decisions", base_req, base_reply),
        ("openrouter", "extractions", ext_request, ext_reply),
    ):
        stop_cases(binary, home, env, server, token, expect, model, provider, route, proposal, response, sanitized, head)


def stop_cases(binary, home, env, server, token, expect, model, provider, route, proposal, response, sanitized, head):
    raw = packed(response)
    cancel_stdin(binary, home, env, server, token, expect, model, provider, route, proposal, sanitized)
    for when, revoke, expected in (("stdin", True, 3), ("mid-body", True, 3), ("mid-body", False, 130)):
        reader, writer = os.pipe()
        child = None

        def interrupt(h, _):
            h.connection.sendall(head + str(len(raw)).encode() + b"\r\n\r\n" + raw[:8])
            if revoke:
                os.write(writer, b"x")
            else:
                os.kill(child.pid, signal.SIGTERM)

        listener = server(interrupt)
        try:
            body = packed(proposal)
            argv = command(binary, provider, route, listener.port, model, body)
            argv.extend(("--revoke-fd", str(reader)))
            with subprocess.Popen(argv, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                  cwd=home, env=env, pass_fds=(reader,)) as child:
                try:
                    if when == "stdin":
                        os.write(writer, b"x")
                        stdout, stderr = child.communicate(timeout=5)
                    else:
                        stdout, stderr = child.communicate(body, timeout=5)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.communicate()
                    raise
            expected_stderr = b"noko: decision revoked\n" if revoke else b"noko: cancelled\n"
            expect(child.returncode == expected and not stdout and stderr == expected_stderr and token.encode() not in stderr,
                   f"typed {provider}/{route} {when} stop: {child.returncode} {sanitized(stderr)!r}")
            expect(listener.connections == int(when != "stdin"), f"typed {provider}/{route} {when} stop dial count")
        finally:
            listener.close()
            os.close(reader)
            os.close(writer)


def cancel_stdin(binary, home, env, server, token, expect, model, provider, route, proposal, sanitized):
    # Writability after spawn witnesses a real stdin read after the host
    # installed its signal handler. Use a small local socket buffer to stay
    # below the request cap while keeping stdin open.
    reader, writer = socket.socketpair()
    listener = server(lambda h, _: None)
    try:
        writer.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4096)
        writer.setblocking(False)
        filled = 0
        while True:
            try:
                filled += writer.send(b" " * 1024)
            except BlockingIOError:
                break
        assert 0 < filled < 65536
        body = b" " * filled + packed(proposal)
        argv = command(binary, provider, route, listener.port, model, body)
        with subprocess.Popen(argv, stdin=reader, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                              cwd=home, env=env) as child:
            try:
                _, writable, _ = select.select([], [writer], [], 1)
                assert writable, "decision stdin never drained"
                child.send_signal(signal.SIGTERM)
                stdout, stderr = child.communicate(timeout=5)
            except (AssertionError, subprocess.TimeoutExpired):
                child.kill()
                child.communicate()
                raise
        expect(child.returncode == 130 and not stdout and stderr == b"noko: cancelled\n" and token.encode() not in stderr,
               f"typed {provider}/{route} stdin signal: {child.returncode} {sanitized(stderr)!r}")
        expect(listener.connections == 0, f"typed {provider}/{route} stdin signal dialed")
    finally:
        listener.close()
        reader.close()
        writer.close()
