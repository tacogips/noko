"""Exercise the real typed public CLI in an offline importing executable."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import pty
import re
import secrets
import shutil
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
import check_modes
import fault_controls

SANDBOX = ["/usr/bin/sandbox-exec", "-p", "(version 1) (allow default) (deny network*)"]
VET = ["-vet", "-vet-nil-deref", "-vet-uninitialized", "-vet-atomic-access"]
TOKEN = b"offline-typed-fixture"
LIMIT = 65536
OPS = re.compile(
    r"\bOps\s*\{\s*open_session\s*,\s*pt\.reserve\s*,\s*pt\.dialer\s*,"
    r"\s*pt\.unreserve\s*,\s*pt\.inspect\s*,\s*pt\.release\s*,\s*pt\.supervise\s*,?\s*\}"
)
ROWS = (
    ("openrouter", "decisions", "openrouter.ai", "/api", "/alpha/decisions", "OpenRouter_Decisions"),
    ("openrouter", "extractions", "openrouter.ai", "/api", "/alpha/extractions", "OpenRouter_Extractions"),
    ("typesafe", "decisions", "api.typesafe.ai", "/v1", "/systemone", "TypeSafe_SystemOne"),
)


def stage(work):
    """Copy only publicturns and the fixture; resolve all other imports in the checkout."""
    odin = work / "odin"
    compose = odin / "publicturns"
    compose.mkdir(parents=True)
    for package in (ROOT / "odin").iterdir():
        if package.is_dir() and package.name != "publicturns":
            (odin / package.name).symlink_to(package, target_is_directory=True)
    (work / "vendor").symlink_to(ROOT / "vendor", target_is_directory=True)
    splices = {}
    for source in (ROOT / "odin/publicturns").glob("*.odin"):
        if source.name.endswith("_test.odin"):
            continue
        dest = compose / source.name
        shutil.copyfile(source, dest)
        matches = OPS.findall(source.read_text())
        if matches:
            for match in matches:
                fault_controls.adapt(dest, match, "typed_fixture_ops()")
            splices[source.name] = len(matches)
    if splices != {"decision.odin": 1, "publicturns.odin": 1}:
        raise RuntimeError(f"publicturns Ops initializers changed; reconcile the offline splices: {splices}")
    shutil.copyfile(HERE / "templates/peer.odin", compose / "typed_fixture_peer.odin")
    consumer = work / "tests/typed_provider/consumer"
    consumer.mkdir(parents=True)
    shutil.copyfile(HERE / "consumer/main.odin", consumer / "main.odin")
    return consumer


def pack(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":")).encode()


def http_reply(body, status=200):
    if 300 <= status < 400:
        location = "Location: https://redirect.invalid/forbidden\r\n"
    else:
        location = ""
    return (f"HTTP/1.1 {status} Synthetic\r\nContent-Type: application/json\r\n"
            f"{location}Content-Length: {len(body)}\r\nConnection: close\r\n\r\n").encode() + body


def command(row, model, body, credential, revoke):
    provider, route, host, base, _, _ = row
    endpoint = "https://" + host + base
    return [
        "ai", "decide-public", "--authorize-public-decision", "--request-stdin",
        "--provider", provider, "--grant-provider", provider, "--route", route, "--grant-route", route,
        "--model", model, "--grant-model", model, "--endpoint", endpoint, "--grant-endpoint", endpoint,
        "--workspace-id", "7", "--generation", "9", "--grant-sha256", hashlib.sha256(body).hexdigest(),
        "--credential-fd", str(credential), "--grant-credential-fd", str(credential),
        "--revoke-fd", str(revoke), "--deadline-ms", "2000",
    ]


def change(flag, value):
    def edit(argv):
        argv[argv.index(flag) + 1] = value
    return edit


def remove(flag):
    return lambda argv: argv.remove(flag)


def fixture_data(row, model):
    usage = {"input_tokens": 10, "output_tokens": 5}
    if row[1] == "extractions":
        request = {"model": model, "state": "a東京😀", "fields": {
            "items": {"type": "list", "items": "text"}, "place": {"type": "text"}}}
        answers = {"items": {"type": "list", "value": ["😀", "unknown"], "spans": [[3, 4], None]},
                   "place": {"type": "text", "value": "東京", "span": [1, 3]}}
        wire = request
    else:
        request = {"model": model, "state": "context", "questions": {
            "answer": {"type": "noul", "instructions": "classify"}}}
        wire = {"model": model, "questions": {"answer": {"instructions": "classify", "type": "noul"}},
                "state": "context"}
        if row[0] == "typesafe":
            wire = {"assets": {}, **wire}
        answers = {"answer": {"type": "noul", "noul": 0.8}}
    return pack(request), pack(wire), {"answers": answers, "model": model, "usage": usage}


def invoke(binary, cases, name, row, model, *, code=0, request=None, response=None, expected=None,
           status=200, action="serve", edit=None, credential=TOKEN, revoke=None, alias=None,
           opened=0, dials=0, written=False, verified_wire=False, unread=False, input_unread=False,
           commit=None, suffix=b"", sink_failure=False, terminal=False, wire_request=None, stderr=None):
    body, wire, success = fixture_data(row, model)
    body = body if request is None else request
    response = pack(success) if response is None else response
    wire = wire if wire_request is None else wire_request
    assert not unread or credential is not None
    assert not verified_wire or written
    case = cases / name
    case.mkdir(mode=0o700)
    (case / "reply").write_bytes(http_reply(response, status) + suffix)
    (case / "request-body").write_bytes(wire)
    (case / "request-head").write_bytes(
        (f"POST {row[3]}{row[4]} HTTP/1.1\r\nHost: {row[2]}\r\nContent-Type: application/json\r\n"
         f"Content-Length: {len(wire)}\r\nConnection: close\r\nAuthorization: Bearer ").encode()
        + (credential or b"")
    )
    env = {key: str(case) for key in ("HOME", "TMPDIR", "TMP", "TEMP")}
    env["PATH"] = "/usr/bin:/bin"
    cred_r, cred_w = os.pipe()
    rev_r, rev_w = os.pipe()
    descriptors = {cred_r, cred_w, rev_r, rev_w}

    def close(fd):
        os.close(fd)
        descriptors.remove(fd)

    try:
        if credential is not None:
            assert os.write(cred_w, credential) == len(credential)
            close(cred_w)
        if revoke == "data":
            assert os.write(rev_w, b"x") == 1
        elif revoke == "hup":
            close(rev_w)
        chosen_r = cred_r if alias == "revoke" else rev_r
        if alias == "revoke":
            chosen_r = os.dup(cred_r)
            descriptors.add(chosen_r)
        argv = command(row, model, body if commit is None else commit, cred_r, chosen_r)
        if edit:
            edit(argv)
        inherited = {cred_r, chosen_r}
        stdin = subprocess.PIPE
        if terminal:
            terminal_owner, stdin = pty.openpty()
            descriptors.update((terminal_owner, stdin))
        elif input_unread or alias == "stdin":
            stdin, stdin_w = os.pipe()
            descriptors.update((stdin, stdin_w))
            if alias == "stdin":
                cred_for_argv = os.dup(stdin)
                descriptors.add(cred_for_argv)
                inherited.add(cred_for_argv)
                for flag in ("--credential-fd", "--grant-credential-fd"):
                    argv[argv.index(flag) + 1] = str(cred_for_argv)
            assert os.write(stdin_w, b"unread input") == len(b"unread input")
            close(stdin_w)
        stdout = subprocess.PIPE
        if sink_failure:
            broken_r, stdout = os.pipe()
            descriptors.update((broken_r, stdout))
            close(broken_r)
        result = subprocess.run(
            [*SANDBOX, str(binary), action, *argv],
            input=body if stdin == subprocess.PIPE else None,
            stdin=stdin if stdin != subprocess.PIPE else None,
            stdout=stdout, stderr=subprocess.PIPE, pass_fds=tuple(sorted(inherited)),
            env=env, cwd=case, timeout=8,
        )
        if unread and os.read(cred_r, len(credential) + 1) != credential:
            raise AssertionError(f"{name}: preflight consumed credential")
        if not terminal and stdin != subprocess.PIPE and os.read(stdin, 32) != b"unread input":
            raise AssertionError(f"{name}: preflight consumed stdin")
    finally:
        for fd in descriptors:
            os.close(fd)
    output = result.stdout or b""
    try:
        observed = json.loads((case / "observation.json").read_bytes())
    except (OSError, ValueError) as error:
        raise AssertionError(f"{name}: invalid transport observation after exit {result.returncode}") from error
    if result.returncode != code:
        raise AssertionError(f"{name}: exit {result.returncode}, expected {code}; transport {observed}")
    if TOKEN in output or TOKEN in result.stderr:
        raise AssertionError(f"{name}: credential escaped the exchange")
    if stderr is not None and result.stderr != stderr:
        raise AssertionError(f"{name}: wrong diagnostic")
    expected_facts = {"opens": opened, "dials": dials, "possible_write": written, "wire_ok": verified_wire}
    if dials:
        expected_facts.update(destination=row[-1], target_ok=True, reserves=1, closes=1, releases=1, drops=0)
    if verified_wire:
        expected_facts["writes"] = 2
        if observed["timeouts"] <= 0 or observed["reads"] <= 0:
            raise AssertionError(f"{name}: no bounded response read; transport {observed}")
    if action in ("missing-timeout", "reject-timeout"):
        expected_facts.update(timeouts=int(action == "reject-timeout"), writes=0, reads=0)
    if action == "unclean":
        expected_facts["supervises"] = 1
    if any(observed[key] != value for key, value in expected_facts.items()):
        raise AssertionError(f"{name}: transport observations {observed} differ from {expected_facts}")
    if code:
        if output:
            raise AssertionError(f"{name}: published on failed invocation")
    elif (result.stderr or not output.endswith(b"\n") or output.count(b"\n") != 1 or
          json.loads(output) != (success if expected is None else expected)):
        raise AssertionError(f"{name}: invalid publication")
    print(f"typed provider {name}: exit {code}", flush=True)


def cases(binary, work):
    model = secrets.token_hex(10)
    decision, extraction, system_one = ROWS
    diagnostics = {
        401: b"noko: provider unauthorized (401)\n", 402: b"insufficient credits\n",
        429: b"noko: provider rate limited (429)\n",
    }
    for row in ROWS:
        live = dict(opened=1, dials=1, written=True, verified_wire=True)
        tag = row[-1].lower()
        invoke(binary, work, tag, row, model, **live)
        for status in (201, 302, 401, 402, 429, 500, 502, 503, 524, 529):
            invoke(binary, work, f"{tag}-{status}", row, model, status=status, code=1,
                   stderr=diagnostics.get(status), **live)

    name = "help"
    for flag in ("-h", "--help"):
        result = subprocess.run([*SANDBOX, str(binary), "uninstalled", "ai", "decide-public", flag],
                                capture_output=True, cwd=work / "openrouter_decisions",
                                env={"HOME": str(work), "PATH": "/usr/bin:/bin"}, timeout=8)
        if result.returncode or result.stderr or b"--authorize-public-decision" not in result.stdout:
            raise AssertionError(f"{name}: {flag} failed")

    def preflight(name, code, edit=None, **kw):
        invoke(binary, work, name, decision, model, code=code, edit=edit,
               unread=True, input_unread=True, **kw)

    preflight("uninstalled", 1, action="uninstalled")
    preflight("loopback-sibling-rejects-public-grammar", 2,
              lambda argv: argv.__setitem__(1, "decide"))
    preflight("consent", 3, remove("--authorize-public-decision"))
    for flag in ("--grant-provider", "--grant-route", "--grant-model", "--grant-endpoint", "--grant-credential-fd"):
        if flag == "--grant-provider":
            # The grant row remains a valid row on its own.
            def grant_typesafe(argv):
                change(flag, "typesafe")(argv)
                change("--grant-endpoint", "https://api.typesafe.ai/v1")(argv)
            preflight("grant-provider", 3, grant_typesafe)
        else:
            value = {"--grant-route": "extractions", "--grant-model": model + "x",
                     "--grant-endpoint": "https://api.typesafe.ai/v1", "--grant-credential-fd": "65535"}[flag]
            preflight(flag[2:], 2 if flag == "--grant-endpoint" else 3, change(flag, value))
    for index, bad in enumerate(("http://openrouter.ai/api", "https://openrouter.ai:443/api",
                                 "https://openrouter.ai.evil.invalid/api", "https://user@openrouter.ai/api",
                                 "https://openrouter.ai/api/", "https://openrouter.ai/%61pi",
                                 "https://openrouter.ai/api?q", "https://openrouter.ai/api#f")):
        preflight(f"unsafe-base-{index}", 2, change("--endpoint", bad))

    for index, extra in enumerate((
        ["--"], ["--help"], ["-h"], ["--test-loopback"], ["--authorize-decision"],
        ["--api-key-env", "FIXTURE"], ["--api-key", "irrelevant"], ["--request-stdin=true"],
        ["--request-stdin"], ["--provider=openrouter"], ["leftover"],
    )):
        preflight(f"bad-option-{index}", 2, lambda argv: argv.extend(extra))
    for flag, value in (("--workspace-id", "0"), ("--generation", "01"),
                        ("--generation", "18446744073709551616"), ("--grant-sha256", "F" * 64),
                        ("--deadline-ms", "60001"), ("--deadline-ms", "01"), ("--credential-fd", "02"),
                        ("--credential-fd", "65536"), ("--provider", "OpenRouter")):
        preflight(f"bad-{flag[2:]}-{value[:6]}", 2, change(flag, value))
    preflight("underlying-revoke-alias", 2, alias="revoke")
    preflight("underlying-stdin-alias", 2, alias="stdin")
    invoke(binary, work, "terminal-input", decision, model, code=2, unread=True, terminal=True)
    preflight("revoked-data", 3, revoke="data")
    preflight("revoked-hup", 3, revoke="hup")

    def unsupported(argv):
        change("--provider", "typesafe")(argv)
        change("--grant-provider", "typesafe")(argv)
        change("--route", "extractions")(argv)
        change("--grant-route", "extractions")(argv)
        for flag in ("--endpoint", "--grant-endpoint"):
            change(flag, "https://api.typesafe.ai/v1")(argv)
    preflight("typesafe-extraction", 2, unsupported)

    body, _, good = fixture_data(decision, model)
    invoke(binary, work, "digest-includes-lf", decision, model, request=body + b"\n", commit=body,
           code=3, unread=True)
    invoke(binary, work, "digest-matches-lf", decision, model, request=body + b"\n",
           opened=1, dials=1, written=True, verified_wire=True)
    for name, invalid in (
        ("wrong-model", body.replace(model.encode(), (model + "x").encode())),
        ("decoded-duplicate-key", body.replace(b'"state":', b'"\\u0073tate":null,"state":')),
        ("assets", body[:-1] + b',"assets":{}}'),
        ("oversized", body + b" " * (LIMIT - len(body) + 1)),
        ("trailing-document", body + b"{}"),
        ("invalid-utf8", body + b"\xff"),
    ):
        invoke(binary, work, name, decision, model, request=invalid, code=2, unread=True)
    ext_body, _, _ = fixture_data(extraction, model)
    for bad in (b"number", b"date"):
        invoke(binary, work, f"extraction-{bad.decode()}", extraction, model,
               request=ext_body.replace(b'"items":"text"', b'"items":"' + bad + b'"'), code=2, unread=True)
    for index, invalid in enumerate((b"", b"with:colon", b"with\nnewline", b"x" * 4097)):
        invoke(binary, work, f"credential-invalid-{index}", decision, model, credential=invalid, code=1)
    invoke(binary, work, "credential-wait-timeout", decision, model, credential=None,
           edit=change("--deadline-ms", "150"), code=124)

    live = dict(opened=1, dials=1, written=True, verified_wire=True)
    for n in (LIMIT - 1, LIMIT):
        invoke(binary, work, f"input-{n}", decision, model, request=body.ljust(n, b" "), **live)
    invoke(binary, work, "credential-at-cap", decision, model, credential=b"x" * 4096, **live)
    invoke(binary, work, "trailing-http", decision, model, suffix=b"extra", code=1, **live)
    for action, code in (("cancel-read", 130), ("cancel-close", 130), ("missing-eof", 1), ("unclean", 1)):
        invoke(binary, work, action, decision, model, action=action, code=code, **live)
    invoke(binary, work, "cancel-open", decision, model, action="cancel-open", code=130, opened=1)
    for action in ("missing-timeout", "reject-timeout"):
        invoke(binary, work, action, decision, model, action=action, code=1, opened=1, dials=1,
               stderr=b"noko: invalid decision response\n")
    invoke(binary, work, "read-fails-after-write", decision, model, action="partial-write",
           code=1, opened=1, dials=1, written=True)
    invoke(binary, work, "open-fails-before-write", decision, model, action="before-dial", code=1, opened=1)
    invoke(binary, work, "closed-output", decision, model, sink_failure=True, code=1, **live)
    invoke(binary, work, "refused", decision, model, code=1, **live, stderr=b"noko: decision refused\n", response=pack({
        **good, "answers": {"answer": {"type": "refusal"}},
    }))
    # A refusal containing the synthetic credential is an invalid response.
    # The plain refusal above exercises the separate fixed diagnostic.
    invoke(binary, work, "refused-reflected", decision, model, code=1, **live,
           stderr=b"noko: invalid decision response\n", response=pack({
        **good, "answers": {"answer": {"type": "refusal", "message": TOKEN.decode()}},
    }))
    invoke(binary, work, "bad-usage", decision, model, code=1, **live,
           response=pack({**good, "usage": {"input_tokens": 2**64 - 1, "output_tokens": 1}}))
    _, _, ext = fixture_data(extraction, model)
    for name, value, spans in (
        ("reflection", ["😀", TOKEN.decode()], [[3, 4], None]),
        ("byte-offset", ["😀", "unknown"], [[7, 11], None]),
    ):
        ext["answers"]["items"].update(value=value, spans=spans)
        invoke(binary, work, name, extraction, model, response=pack(ext), code=1, **live)
    ext["answers"]["items"].update(value=["😀", TOKEN.decode()], spans=[[3, 4], None])
    invoke(binary, work, "escaped-reflection", extraction, model, code=1, **live,
           response=pack(ext).replace(TOKEN, b"\\u006f" + TOKEN[1:]))
    ext["answers"]["items"].update(value=[], spans=[])
    invoke(binary, work, "empty-extraction-list", extraction, model, response=pack(ext), expected=ext, **live)
    _, _, system = fixture_data(system_one, model)
    del system["usage"]
    invoke(binary, work, "optional-system-usage", system_one, model, response=pack(system), expected=system, **live)
    request, wire, system = fixture_data(system_one, model)
    request, wire = json.loads(request), json.loads(wire)
    request["questions"]["scale"] = {"type": "score", "instructions": "rate", "criteria": ["low", "high"]}
    wire["questions"]["scale"] = {"criteria": ["low", "high"], "instructions": "rate", "type": "score"}
    system["answers"]["scale"] = {"type": "score", "score": 0, "confidence": 0,
                                  "legend": {"0": "low", "1": "high"}, "probabilities": {"0": 1, "1": 0}}
    invoke(binary, work, "mixed-system-questions", system_one, model, request=pack(request),
           wire_request=pack(wire), response=pack(system), expected=system, **live)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--check", action="store_true", help="type-check the staged consumer and exit")
    parser.add_argument("--scratch", type=Path, default=ROOT / ".raven", help="parent directory for this run")
    args = parser.parse_args()
    if sys.platform != "darwin":
        parser.error("the production decision host requires Darwin")
    scratch = args.scratch.resolve()
    scratch.mkdir(mode=0o700, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="typed-provider.", dir=scratch) as run:
        work = Path(run)
        consumer = stage(work)
        if args.check:
            subprocess.run(["odin", "check", str(work / "odin/publicturns"), "-no-entry-point", *VET],
                           cwd=ROOT, check=True, timeout=180)
            print("offline publicturns fixture: odin check exited 0", flush=True)
            subprocess.run(["odin", "check", str(consumer), *VET], cwd=ROOT, check=True, timeout=180)
            return
        binary = work / "typed-cli"
        command = ["odin", "build", str(consumer), check_modes.tool(), *VET, f"-out:{binary}"]
        subprocess.run(command, cwd=ROOT, check=True, timeout=180)
        inputs = work / "cases"
        inputs.mkdir(mode=0o700)
        cases(binary, inputs)


if __name__ == "__main__":
    main()
