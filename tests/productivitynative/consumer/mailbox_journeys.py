"""Run all high-level mailbox changes through the saved CLI and TLS peer."""
import base64
from copy import deepcopy
from functools import partial
import hashlib
import importlib.util
import json

from harness import BASE, GMAIL, REPO, SCOPES, native, reply, response

spec = importlib.util.spec_from_file_location("direct_mailbox_oracle", REPO / "tests/gmail_write/mailbox.py")
oracle = importlib.util.module_from_spec(spec)
spec.loader.exec_module(oracle)

THREADS = " ".join(SCOPES + x for x in ("gmail.readonly", "gmail.modify", "gmail.insert"))
FULL = "https://mail.google.com/"
RAW = b"From: a@example.invalid\r\nTo: b@example.invalid\r\nSubject: Fixture\r\n\r\nOne\r\n"


def mailbox(j, row, wire):
    direct_op, args, allowance, target = row
    method, path, body, identifier, changed = wire
    op = "gmail." + direct_op.replace("-", "_")
    operands = {key.removeprefix("--"): value for key, value in zip(args[::2], args[1::2], strict=True)}
    original = oracle.snapshot(trashed=changed if direct_op.startswith("untrash") else ())
    expected = oracle.expected_snapshot(direct_op, original, oracle.PRIMARY, changed)
    state = deepcopy(original)
    j.seed("box", FULL if allowance == "delete" else THREADS)
    j.seed("weak", SCOPES + "gmail.readonly")
    token = j.register("mailbox", native(op, "box", **operands))
    wrong = j.register("mailbox-weak", native(op, "weak", **operands))
    rights = ("--allow-" + allowance, "--connector-target", target)
    traffic = j.traffic()
    j.review(op, "box", token, rights[0], "--connector-target", "wrong-target", status=None)
    j.review(op, "weak", wrong, *rights, status=None)
    approved = j.review(op, "box", token, *rights)
    j.run(90, op + "@box", *approved, token=token, status=None)
    j.run(91, op + "@box", *approved, rights[0], "--connector-target", "wrong-target", token=token, status=None)
    j.no_traffic_since(traffic)
    assert state == original

    def effect(request):
        if (request["method"], request["path"]) != (method, BASE + path):
            return reply(400)
        oracle.apply_wire(state, oracle.PRIMARY, {
            "method": request["method"], "url": "https://" + GMAIL + request["path"], "body": request["body"],
        })
        return reply(204) if identifier is None else response({"id": identifier, "discard": "private field"})

    j.peers[GMAIL].script = effect
    j.run(1, op + "@box", *rights, *approved, token=token)
    result = j.reopen(1, op + "@box", *rights, *approved)
    request, = j.peers[GMAIL].requests
    j.wire(GMAIL, traffic, [(method, BASE + path, request["body"])])
    if body is None:
        assert request["body"] == b""
    else:
        assert json.loads(request["body"]) == body
        assert [v for k, v in request["headers"] if k.lower() == "content-type"] == ["application/json"]
    assert state == expected
    assert json.loads(result) == {"ok": True, "data": None if identifier is None else {"id": identifier}}


def ingest(j, operation):
    j.seed("box", FULL)
    j.seed("threads", THREADS)
    op = "gmail." + operation + "_message"
    raw = base64.urlsafe_b64encode(RAW).rstrip(b"=")
    operands = {"rawSha256": hashlib.sha256(RAW).hexdigest(), "labelIds": ["Label_A", "Label_B"],
                "threadId": "T", "internalDateSource": "dateHeader", "deleted": False}
    if operation == "import":
        operands.update(neverMarkSpam=False, processForCalendar=True)
    token = j.register("ingest", native(op, "box", **operands))
    wrong = j.register("ingest-weak", native(op, "threads", **operands))
    traffic = j.traffic()
    right = "--allow-" + operation
    j.review(op, "box", token, "--allow-delete", "--raw", "-", data=raw, status=None)
    j.review(op, "threads", wrong, right, "--raw", "-", data=raw, status=None)
    approved = j.review(op, "box", token, right, "--raw", "-", data=raw)
    j.run(91, op + "@box", *approved, token=token, status=None)
    j.no_traffic_since(traffic)
    j.peers[GMAIL].script = [response({"id": "Mnew", "threadId": "T", "labelIds": ["Label_A", "Label_B"]})]
    j.run(1, op + "@box", right, *approved, token=token)
    result = j.reopen(1, op + "@box", right, *approved)
    target = BASE + "messages/" + operation + "?internalDateSource=dateHeader"
    if operation == "import":
        target += "&neverMarkSpam=false&processForCalendar=true"
    target += "&deleted=false"
    body = b'{"labelIds":["Label_A","Label_B"],"raw":"' + raw + b'","threadId":"T"}'
    j.wire(GMAIL, traffic, [("POST", target, body)])
    assert json.loads(result)["data"]["id"] == "Mnew"


def cases():
    for row, wire in zip(oracle.ROWS, oracle.WIRES, strict=True):
        yield row[0], partial(mailbox, row=row, wire=wire)
    for op in ("import", "insert"):
        yield op, partial(ingest, operation=op)
