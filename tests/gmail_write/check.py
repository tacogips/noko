"""Gate for the drafts and sending of `noko gmail` (docs/migration/noko-gmail-write.md,
section 11).

usage: check.py run <driver> <noko> <dir>
       check.py case <driver> <noko> <dir> <name>...

Python plays Google's token endpoint and Gmail and is the authority for what was
sent. Expected targets, bodies and outputs are written by hand from the design
and the Gmail REST reference, and every message is decoded with Python's own
email package. Secrets and the upload session start with "canary-"; none may
reach output or a file other than the credential record. Both TLS servers listen
on 127.0.0.1 only. The server, the sign-ins and the case runner are those of
tests/gmail_read.
"""
import base64
from email import message_from_bytes, policy
import fcntl
import importlib.util
import json
from pathlib import Path
import signal
import subprocess
import sys
import threading
import time

import mailbox as mailbox_cases

ROOT = Path(__file__).resolve().parents[2]
# Both gates are called check, so the other one is loaded under its own name.
_spec = importlib.util.spec_from_file_location("gmail_read_check", ROOT / "tests/gmail_read/check.py")
base = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(base)
# The other gate put tests/connector_base on the path.
from source import altered, calls, procedure_lines  # noqa: E402

require, equal, reply, json_reply, bearer = base.require, base.equal, base.reply, base.json_reply, base.bearer
credit, exited, status_line = base.credit, base.exited, base.status_line
same, bearers, seen_bearers = base.same, base.bearers, base.seen_bearers
encoded, PROCESS_LIMIT, BASE, GMAIL = base.encoded, base.PROCESS_LIMIT, base.BASE, base.GMAIL

P = "https://www.googleapis.com/auth/"
READER = P + "gmail.readonly"
DRAFTER = READER + " " + P + "gmail.compose"
SENDER = DRAFTER + " " + P + "gmail.send"
UPLOAD = "/upload/gmail/v1/users/me/"
MAX_JSON_MIME = 5 * 1024 * 1024
MAIL = {"from": "sender@example.test", "to": ["recipient@example.test"], "subject": "Hello", "text": "Text"}
ORIGINAL = (b"From: author@example.test\r\nDate: Thu, 1 Jan 1970 00:00:00 +0000\r\nSubject: Topic\r\n"
            b"Content-Type: text/plain; charset=utf-8\r\nContent-Transfer-Encoding: base64\r\n\r\nUXVvdGVkIG9yaWdpbmFs")
QUOTED = ("Text\n\n---------- Forwarded message ----------\nFrom: author@example.test\n"
          "Date: Thu, 1 Jan 1970 00:00:00 +0000\nSubject: Topic\n\n> Quoted original\n")
DRAFT = {"id": "r1", "message": {"id": "m9", "threadId": "t9", "labelIds": ["DRAFT"]}}
UPDATED = {**DRAFT, "id": "d1"}
SENT = {"id": "m9", "threadId": "t9", "labelIds": ["SENT"]}
PERMISSION_LINE = ("noko gmail: Sending needs your permission. Add --allow-send, or make a draft with: "
                   "noko gmail draft create.\n")
RATE_LINE = "noko gmail: Gmail limits the requests right now. Nothing was changed. Try again later.\n"
SENDING_LOST = ("noko gmail: The answer of Gmail was lost, so the mail may have been sent. Look in Sent before you "
                "try again.\n")
DRAFT_LOST = ("noko gmail: The answer of Gmail was lost, so the draft may have been changed. Look in Drafts before "
              "you try again.\n")
UNREAD_LINE = "noko gmail: Gmail accepted the request, but its answer could not be read. Do not repeat it.\n"
ORIGINAL_HEADERS = {"id": "m1", "threadId": "t9", "payload": {"headers": [
    {"name": "Message-Id", "value": "<new@example.test>"},
    {"name": "References", "value": "<old@example.test>"},
    {"name": "Subject", "value": "Topic"}]}}
HEADERS_TARGET = (BASE + "messages/m1?format=metadata&metadataHeaders=Message-ID&metadataHeaders=References"
                  "&metadataHeaders=Subject&fields=" + encoded("id,threadId,payload(headers)"))
RAW_TARGET = BASE + "messages/m1?format=raw&fields=" + encoded("id,raw")
SESSION = "https://gmail.googleapis.com" + UPLOAD + "messages/send?uploadType=resumable&upload_id=canary-session"
DRAFT_SESSION = "https://gmail.googleapis.com" + UPLOAD + "drafts?uploadType=resumable&upload_id=canary-draft"


class Case(base.Case):
    """A case whose commands are drafts and sends."""

    def noko(self, *args, code=0):
        return self.finish(self.start("write", args=list(args)), code)

    def mail_file(self, value=MAIL, name="mail.json"):
        path = self.dir / name
        path.write_bytes(value if isinstance(value, bytes) else json.dumps(value).encode())
        return str(path)


def header(request, name):
    values = [v for k, v in request["headers"] if k.lower() == name.lower()]
    return values[0] if len(values) == 1 else None


def unbase64url(text):
    require("=" not in text and "+" not in text and "/" not in text, "not base64url without padding")
    return base64.urlsafe_b64decode(text + "=" * (-len(text) % 4))


def raw_of(request, draft):
    """The message bytes and the other members of a JSON write."""
    equal(header(request, "content-type"), "application/json; charset=UTF-8", "content type")
    body = json.loads(request["body"])
    if draft:
        equal(sorted(body), ["message"], "draft body")
        body = body["message"]
    data = unbase64url(body.pop("raw"))
    return data, body


def parsed(data):
    return message_from_bytes(data, policy=policy.default)


def lines76(data):
    text = base64.b64encode(data).decode()
    return "".join(text[i:i + 76] + "\r\n" for i in range(0, len(text), 76))


def plain_message(text="Text", subject="Hello"):
    return ("From: sender@example.test\r\nTo: recipient@example.test\r\nSubject: " + subject + "\r\n"
            "MIME-Version: 1.0\r\nContent-Type: text/plain; charset=UTF-8\r\n"
            "Content-Transfer-Encoding: base64\r\n\r\n" + lines76(text.encode())).encode()


def sized_mail(size):
    """A mail whose message has exactly size bytes. Base64 grows in steps, so the
    subject is padded by the rest."""
    def body_length(n):
        chars = (n + 2) // 3 * 4
        return chars + 2 * ((chars + 75) // 76)

    room = size - (len(plain_message("")))
    low, high = 0, room
    while low < high:
        middle = (low + high + 1) // 2
        if body_length(middle) <= room:
            low = middle
        else:
            high = middle - 1
    subject = "Hello" + "x" * (room - body_length(low))
    mail = dict(MAIL, subject=subject, text="x" * low)
    data = plain_message(mail["text"], subject)
    equal(len(data), size, "the size of the built mail")
    return mail, data


def nothing_asked(c):
    equal((len(c.google.requests), len(c.gmail.requests)), (0, 0), "no request")


SEND_REQUEST = ("POST", BASE + "messages/send")


def sends_of(c):
    return [(r["method"], r["path"]) for r in c.gmail.requests]


def script_of(c, *replies):
    """Answers in order; the last one repeats."""
    remaining = list(replies)
    c.script = lambda request: remaining.pop(0) if len(remaining) > 1 else remaining[0]


def send_lines(c, mail):
    return [["send", "message", "--mail", mail], ["send", "reply", "--message", "m1", "--mail", mail],
            ["send", "forward", "--message", "m1", "--mail", mail], ["send", "draft", "--id", "d1"]]


# Cases.

def needs_the_flag(c):
    c.put(scopes=SENDER)
    for index, args in enumerate(send_lines(c, c.mail_file())):
        ran = c.observe(*args)
        if index == 0:
            credit(ran[0] == 3 and not c.gmail.requests,
                   {"needs_the_flag/send-message/sent": lambda: ran[0] == 5 and sends_of(c) == [SEND_REQUEST]},
                   "nothing is sent without the flag")
        equal(c.refusal(ran, "denied", 3), PERMISSION_LINE, " ".join(args[:2]))
    nothing_asked(c)


def needs_the_send_scope(c):
    mail = c.mail_file()
    signins = {"reader": READER, "drafter": DRAFTER, "modify": P + "gmail.modify", "box": "https://mail.google.com/",
               # The scope that must be named, without the role that sending needs.
               "bare": P + "gmail.send"}
    for account, scopes in signins.items():
        c.put(account, scopes=scopes)
        for args in send_lines(c, mail):
            ran = c.observe(*args, "--allow-send", "--account", account)
            if account == "modify" and args[1] == "message":
                # The first sign-in that is wide enough but lacks the scope.
                credit(ran[0] == 3 and not c.gmail.requests,
                       {"needs_the_send_scope/modify-only/sent": lambda: ran[0] == 5 and sends_of(c) == [SEND_REQUEST]},
                       "a modify-only sign-in sends nothing")
            err = c.refusal(ran, "denied", 3)
            equal(err, f'noko gmail: The Google account "{account}" has not allowed gmail:sender. Run: noko google '
                       f"auth login --account {account} --service gmail:sender\n", account)
    nothing_asked(c)


def draft_create(c):
    c.put(scopes=DRAFTER)
    binary = bytes(range(256))
    pdf = b"%PDF-1.4\x00\x01binary\r\n"
    (c.dir / "report.pdf").write_bytes(pdf)
    mail = c.mail_file(dict(MAIL, attachments=[{"filename": "from-json.bin", "contentType": "application/octet-stream",
                                           "data": base64.b64encode(binary).decode()}]))
    c.script = lambda request: json_reply(DRAFT)
    equal(c.ok("draft", "create", "--mail", mail, "--thread", "t1", "--attach", str(c.dir / "report.pdf")), DRAFT,
          "output")
    equal(len(c.gmail.requests), 1, "one request")
    request = c.gmail.requests[0]
    equal((request["method"], request["path"]), ("POST", BASE + "drafts"), "target")
    same([bearer(request)], bearers(0), "bearer")
    data, rest = raw_of(request, True)
    equal(rest, {"threadId": "t1"}, "thread")
    message = parsed(data)
    equal((str(message["From"]), str(message["To"]), str(message["Subject"])),
          ("sender@example.test", "recipient@example.test", "Hello"), "headers")
    text, first, second = message.get_payload()
    equal(text.get_payload(decode=True), b"Text", "text")
    equal((first.get_filename(), first.get_content_type(), first.get_payload(decode=True)),
          ("from-json.bin", "application/octet-stream", binary), "attachment of the mail file")
    equal((second.get_filename(), second.get_content_type(), second.get_payload(decode=True)),
          ("report.pdf", "application/pdf", pdf), "attached file")

    # The mail from standard input.
    out, err = c.finish(c.start("write", MAIL, args=["draft", "create", "--mail", "-"]))
    equal(err, "", "stderr")
    equal(json.loads(out), {"ok": True, "data": DRAFT}, "output")
    data, rest = raw_of(c.gmail.requests[-1], True)
    equal((data, rest), (plain_message(), {}), "the exact message")


def draft_change(c):
    c.put(scopes=DRAFTER)
    mail = c.mail_file()
    c.script = lambda request: json_reply(UPDATED)
    ran = c.observe("draft", "update", "--id", "d1", "--mail", mail)
    target = [(r["method"], r["path"]) for r in c.gmail.requests]
    credit(target == [("PUT", BASE + "drafts/d1")],
           {"draft_change/update/target": lambda: target == [("POST", BASE + "drafts/send")]}, "update target")
    equal(c.answered(ran), UPDATED, "update")
    request = c.gmail.requests[-1]
    equal(raw_of(request, True), (plain_message(), {}), "update body")
    c.script = lambda request: reply(204, unframed=True)
    equal(c.ok("draft", "delete", "--id", "d1"), None, "delete")
    request = c.gmail.requests[-1]
    equal((request["method"], request["path"], request["body"]), ("DELETE", BASE + "drafts/d1", b""), "delete")
    equal(len(c.gmail.requests), 2, "one request each")
    update_receipts(c, mail)


def update_receipts(c, mail):
    """Only a receipt for the draft that was named is printed, after a JSON
    write and after an upload. Nothing is written twice."""
    big, _ = sized_mail(MAX_JSON_MIME + 1)
    session = "https://gmail.googleapis.com" + UPLOAD + "drafts/d1?uploadType=resumable&upload_id=canary-update"
    nameless = {key: value for key, value in DRAFT.items() if key != "id"}
    for path, opening, target in (
            (mail, [], BASE + "drafts/d1"),
            (c.mail_file(big, "big.json"), [opened(c, session)], UPLOAD + "drafts/d1?uploadType=resumable")):
        for answer in (UPDATED, nameless, DRAFT):
            before = len(c.gmail.requests)
            script_of(c, *opening, json_reply(answer))
            ran = c.observe("draft", "update", "--id", "d1", "--mail", path)
            if answer is UPDATED:
                equal(c.answered(ran), UPDATED, "the named draft")
            else:
                equal(c.refusal(ran, "bad_response", 5), UNREAD_LINE, "line")
            new = c.gmail.requests[before:]
            equal([r["method"] for r in new], ["PUT"] * (len(opening) + 1), "no extra write")
            same(new[0]["path"], target, "target")


def draft_reads(c):
    c.put(scopes=DRAFTER)
    listed = {"drafts": [{"id": "r1", "message": {"id": "m1", "threadId": "t1"}}], "nextPageToken": "n",
              "resultSizeEstimate": 1}
    mask = "&fields=" + encoded("drafts(id,message(id,threadId)),nextPageToken,resultSizeEstimate")
    for args, target, body, want in [
        (["drafts", "list"], BASE + "drafts?maxResults=25" + mask, {}, {"drafts": []}),
        (["drafts", "list", "--first", "2", "--after", "n/1", "--q", "a b"],
         BASE + "drafts?maxResults=2&pageToken=n%2F1&q=a%20b" + mask, listed, listed),
    ]:
        c.script = lambda request, body=body: json_reply(body)
        equal(c.ok(*args), want, " ".join(args))
        equal((c.gmail.requests[-1]["method"], c.gmail.requests[-1]["path"]), ("GET", target), "target")
    target = BASE + "drafts/r1?format=metadata&fields=" + encoded(
        "id,message(id,threadId,labelIds,snippet,payload(headers))")
    full = {"id": "r1", "message": {"id": "m1", "threadId": "t1", "labelIds": ["DRAFT"], "snippet": "s", "payload": {
        "headers": [{"name": "X-Other", "value": "no"}, {"name": "Subject", "value": "S"},
                    {"name": "Bcc", "value": "b@example.test"}]}}}
    shown = {"id": "r1", "message": {"id": "m1", "threadId": "t1", "labelIds": ["DRAFT"], "snippet": "s", "payload": {
        "headers": [{"name": "Subject", "value": "S"}, {"name": "Bcc", "value": "b@example.test"}]}}}
    for body, want in [(full, shown), ({"id": "r1"}, {"id": "r1"})]:
        c.script = lambda request, body=body: json_reply(body)
        equal(c.ok("draft", "get", "--id", "r1"), want, "draft get")
        equal((c.gmail.requests[-1]["method"], c.gmail.requests[-1]["path"]), ("GET", target), "target")


def reply_and_forward(c):
    c.put(scopes=SENDER)
    mail = c.mail_file({"from": "sender@example.test", "to": ["recipient@example.test"], "text": "Text"})
    raw = {"id": "m1", "raw": base64.urlsafe_b64encode(ORIGINAL).decode()}

    def answer(request):
        if request["method"] == "GET":
            return json_reply(raw if "format=raw" in request["path"] else ORIGINAL_HEADERS)
        return json_reply(SENT if request["path"].endswith("/send") else DRAFT)

    c.script = answer
    for kind, path, want in [("draft", BASE + "drafts", DRAFT), ("send", BASE + "messages/send", SENT)]:
        flags = ["--allow-send"] if kind == "send" else []
        for verb, extra in [("reply", []), ("forward", []), ("forward", ["--as-attachment"])]:
            before = len(c.gmail.requests)
            equal(c.ok(kind, verb, "--message", "m1", "--mail", mail, *extra, *flags), want, kind + " " + verb)
            read, write = c.gmail.requests[before:]
            equal((read["method"], read["path"]), ("GET", HEADERS_TARGET if verb == "reply" else RAW_TARGET), "read")
            equal((write["method"], write["path"]), ("POST", path), "write")
            data, rest = raw_of(write, kind == "draft")
            message = parsed(data)
            if verb == "reply":
                equal(rest, {"threadId": "t9"}, "thread")
                equal((str(message["Subject"]), str(message["In-Reply-To"]), str(message["References"])),
                      ("Re: Topic", "<new@example.test>", "<old@example.test> <new@example.test>"), "reply headers")
                equal(message.get_payload(decode=True), b"Text", "text")
                continue
            equal(rest, {}, "no thread")
            equal(str(message["Subject"]), "Fwd: Topic", "subject")
            if not extra:
                equal(message.get_payload(decode=True).decode(), QUOTED, "quoted original")
            else:
                require(b'filename="forwarded.eml"\r\nContent-Transfer-Encoding: 7bit\r\n\r\n' + ORIGINAL + b"\r\n--"
                        in data, "the original is not attached as it is")


    # A refused bearer on the read of the original is renewed once; the original
    # is read again and projected from that answer.
    before, renewed = len(c.gmail.requests), len(c.google.requests)
    script_of(c, reply(401), json_reply(raw), json_reply(DRAFT))
    equal(c.ok("draft", "forward", "--message", "m1", "--mail", mail), DRAFT, "forward after a 401")
    equal([(r["method"], r["path"]) for r in c.gmail.requests[before:]],
          [("GET", RAW_TARGET), ("GET", RAW_TARGET), ("POST", BASE + "drafts")], "read again")
    equal(len(c.google.requests) - renewed, 1, "one renewal")

    # The answer is chosen by format, independently of the exact target assertion.
    for kind in ("draft", "send"):
        flags = ["--allow-send"] if kind == "send" else []
        for verb, extra in (("reply", []), ("forward", []), ("forward", ["--as-attachment"])):
            for identity in (None, "m2", 42, "bad/id"):
                source = ORIGINAL_HEADERS if verb == "reply" else raw
                body = dict(source)
                if identity is None:
                    body.pop("id")
                else:
                    body["id"] = identity
                c.script = lambda request, body=body: json_reply(body)
                before = len(c.gmail.requests)
                err = c.fails("bad_response", 5, kind, verb, "--message", "m1", "--mail", mail, *extra, *flags)
                equal(err, "", "identity diagnostics")
                requests = c.gmail.requests[before:]
                equal([(r["method"], r["path"]) for r in requests],
                      [("GET", HEADERS_TARGET if verb == "reply" else RAW_TARGET)], "identity refusal")

    nested = (b"From: author@example.test\r\nDate: Thu, 1 Jan 1970 00:00:00 +0000\r\nSubject: Topic\r\n"
              b"Content-Type: multipart/mixed; boundary=b\r\n\r\n"
              b"--b\r\nContent-Type: multipart/alternative; boundary=a\r\n"
              b"Content-Disposition: AtTaChMeNt;\r\n filename=x\r\n\r\n"
              b"--a\r\nContent-Type: text/plain\r\n\r\nPRIVATE-PART\r\n--a--\r\n")
    sibling = b"--b\r\nContent-Type: text/plain\r\n\r\nBODY\r\n--b--\r\n"
    end = b"--b--\r\n"
    for original, attachment, expected in ((nested + sibling, False, "BODY"),
                                            (nested + end, False, None),
                                            (nested.replace(b"Content-Disposition: AtTaChMeNt;\r\n filename=x\r\n", b"") + sibling, False, "PRIVATE-PART"),
                                            (nested + sibling, True, None)):
        response = {"id": "m1", "raw": base64.urlsafe_b64encode(original).decode()}
        c.script = lambda request, response=response: json_reply(response) if request["method"] == "GET" else json_reply(DRAFT)
        before = len(c.gmail.requests)
        args = ["draft", "forward", "--message", "m1", "--mail", mail] + (["--as-attachment"] if attachment else [])
        if expected is None and not attachment:
            c.fails("invalid", 2, *args)
            equal([(r["method"], r["path"]) for r in c.gmail.requests[before:]], [("GET", RAW_TARGET)], "no text, no write")
            continue
        c.ok(*args)
        read, write = c.gmail.requests[before:]
        equal((read["method"], read["path"], write["method"], write["path"]),
              ("GET", RAW_TARGET, "POST", BASE + "drafts"), "nested forward")
        data, _ = raw_of(write, True)
        message = parsed(data)
        if attachment:
            require(b'filename="forwarded.eml"\r\nContent-Transfer-Encoding: 7bit\r\n\r\n' + original + b"\r\n--" in data,
                    "the nested original is attached byte for byte")
        else:
            text = message.get_payload(decode=True).decode()
            equal(text, "Text\n\n---------- Forwarded message ----------\nFrom: author@example.test\n"
                  "Date: Thu, 1 Jan 1970 00:00:00 +0000\nSubject: Topic\n\n> " + expected + "\n", "nested quote")
            if expected == "BODY":
                require("PRIVATE-PART" not in text, "quoted attached content")


def send_plain(c):
    c.put(scopes=SENDER)
    mail = c.mail_file()
    c.script = lambda request: json_reply(SENT)
    for extra, rest in [([], {}), (["--thread", "t1"], {"threadId": "t1"})]:
        equal(c.ok("send", "message", "--mail", mail, *extra, "--allow-send"), SENT, "send message")
        request = c.gmail.requests[-1]
        equal((request["method"], request["path"]), ("POST", BASE + "messages/send"), "target")
        equal(raw_of(request, False), (plain_message(), rest), "body")
    equal(c.ok("send", "draft", "--id", "d1", "--allow-send"), SENT, "send draft")
    request = c.gmail.requests[-1]
    equal((request["method"], request["path"], request["body"]), ("POST", BASE + "drafts/send", b'{"id":"d1"}'),
          "send draft")
    # A quoted comma is part of one name and leaves as it was written.
    named = '"Doe, John" <recipient@example.test>'
    mail = c.mail_file(dict(MAIL, to=[named]), "quoted.json")
    equal(c.ok("send", "message", "--mail", mail, "--allow-send"), SENT, "quoted comma")
    expected = plain_message().replace(b"To: recipient@example.test", b"To: " + named.encode())
    equal(raw_of(c.gmail.requests[-1], False), (expected, {}), "quoted comma body")
    equal(len(c.gmail.requests), 4, "one request each")
    # An accepted send whose receipt cannot be written says not to repeat it.
    before = len(c.gmail.requests)
    ran = c.lost_stdout("write", "send", "draft", "--id", "d1", "--allow-send")
    equal(ran, (5, "noko gmail: Gmail accepted the request, but its receipt could not be written. "
                   "Do not repeat it.\n"), "a send into a closed pipe")
    equal(len(c.gmail.requests), before + 1, "sent once")
    # The colons of a domain literal name no group, in either list.
    literal = '"Doe, Jane" <j@[IPv6:2001:db8::1]>'
    for field, to, cc, lines in (("to", [literal], [], b"To: " + literal.encode()),
                                 ("cc", MAIL["to"], [literal],
                                  b"To: recipient@example.test\r\nCc: " + literal.encode())):
        mail = c.mail_file(dict(MAIL, to=to, cc=cc), f"literal-{field}.json")
        before = len(c.gmail.requests)
        equal(c.ok("send", "message", "--mail", mail, "--allow-send"), SENT, "literal in " + field)
        expected = plain_message().replace(b"To: recipient@example.test", lines)
        equal(raw_of(c.gmail.requests[-1], False), (expected, {}), "literal body in " + field)
        equal(len(c.gmail.requests), before + 1, "one request for a literal in " + field)


def drafts_never_send(c):
    c.put(scopes=SENDER)
    mail = c.mail_file()

    def answer(request):
        if request["method"] == "DELETE":
            return reply(204, unframed=True)
        if request["method"] != "GET":
            # An update, also the seeded one that sends, is answered for its draft.
            updates = request["path"] in (BASE + "drafts/d1", BASE + "drafts/send")
            return json_reply(UPDATED if updates else DRAFT)
        if "format=raw" in request["path"]:
            return json_reply({"id": "m1", "raw": base64.urlsafe_b64encode(ORIGINAL).decode()})
        if "/messages/" in request["path"]:
            return json_reply(ORIGINAL_HEADERS)
        if "/drafts/" in request["path"]:
            return json_reply(DRAFT)
        return json_reply({})

    c.script = answer
    for args in (["drafts", "list"], ["draft", "get", "--id", "r1"], ["draft", "create", "--mail", mail],
                 ["draft", "update", "--id", "d1", "--mail", mail], ["draft", "delete", "--id", "d1"],
                 ["draft", "reply", "--message", "m1", "--mail", mail],
                 ["draft", "forward", "--message", "m1", "--mail", mail]):
        c.ok(*args)
    sent = [p for p in c.paths() if p.split("?")[0].endswith("/send")]
    credit(not sent, {"drafts_never_send/update/sent": lambda: sent == [BASE + "drafts/send"]}, "a draft command sent")


def bad_mail_sends_nothing(c):
    huge = c.dir / "huge.bin"
    with open(huge, "wb") as file:
        file.truncate(25 * 1024 * 1024 + 1)
    missing = str(c.dir / "missing.json")
    folder = str(c.dir)

    def unread(path):
        return f"noko gmail: {json.dumps(path)} could not be read.\n"

    table = [
        (["--mail", c.mail_file(dict(MAIL, bcc=["x@example.test"]), "bcc.json")],
         'noko gmail: The mail field "bcc" is missing, unknown or not usable.\n'),
        (["--mail", missing], unread(missing)),
        (["--mail", folder], unread(folder)),
        (["--mail", c.mail_file(b"not json", "bad.json")], "noko gmail: The mail file is not one JSON object.\n"),
        (["--mail", c.mail_file(), "--attach", str(huge)], "noko gmail: The mail is larger than 25 MiB.\n"),
    ]
    # Each element of to and cc is one mailbox, so the limit of 500 counts what
    # would be sent.
    def refused_field(field):
        return f'noko gmail: The mail field "{field}" is missing, unknown or not usable.\n'

    one = "r@example.test"
    pair = "a@example.test, b@example.test"
    for name, field, to, cc in (("hidden-pair", "cc", [one] * 499, [pair]), ("empty-mailbox", "to", [" "], []),
                                ("over-limit", "cc", [one] * 251, [one] * 250)):
        table.append((["--mail", c.mail_file(dict(MAIL, to=to, cc=cc), name + ".json")], refused_field(field)))
    # A quoted string is no domain, and brackets neither stay open nor hide a
    # second mailbox.
    for n, bad in enumerate(('j@""', "j@[]", "j@[192.0.2.1", "j@x.test]", "j@[192.0.2.1] b@example.test",
                             "j@[192.0.2.1], b@example.test")):
        for field, to, cc in (("to", [bad], []), ("cc", [one], [bad])):
            path = c.mail_file(dict(MAIL, to=to, cc=cc), f"literal-{field}-{n}.json")
            table.append((["--mail", path], refused_field(field)))
    # Once without any credential store and once with a sign-in.
    for signed_in in (False, True):
        if signed_in:
            c.put(scopes=SENDER)
        for args, line in table:
            equal(c.fails("invalid", 2, "draft", "create", *args), line, args[-1])
            equal(c.fails("invalid", 2, "send", "message", *args, "--allow-send"), line, args[-1])
        if not signed_in:
            require(not c.store.exists(), "a credential store was made")
    nothing_asked(c)


def rejected_token(c):
    c.put(scopes=SENDER)
    c.put("work", access="canary-access-w", scopes=SENDER)
    mail = c.mail_file()
    script_of(c, json_reply({"error": {"code": 401}}, 401), json_reply(SENT))
    equal(c.ok("send", "message", "--mail", mail, "--allow-send"), SENT, "sent")
    first, second = c.gmail.requests
    equal((first["method"], first["path"], first["body"]), (second["method"], second["path"], second["body"]),
          "the same write")
    same(seen_bearers(c), bearers(0, 1), "bearers")
    equal(len(c.google.requests), 1, "one refresh")
    c.script = lambda request: reply(401)
    err = c.fails("auth", 5, "send", "message", "--mail", mail, "--allow-send", "--account", "work")
    equal(err, 'noko gmail: Gmail refused the sign-in of "work". Run: noko google auth login --account work '
               "--service gmail:sender\n", "line")
    equal(len(c.gmail.requests), 4, "two requests")


def refusals_are_certain(c):
    c.put(scopes=SENDER)
    mail = c.mail_file()
    limited = json.dumps({"error": {"errors": [{"reason": "rateLimitExceeded"}]}}).encode()
    for status, body, line in [(400, b"", ""), (403, limited, RATE_LINE), (429, b"", RATE_LINE)]:
        before = len(c.gmail.requests)
        c.script = lambda request, status=status, body=body: reply(status, body)
        equal(c.fails("http", 5, "send", "message", "--mail", mail, "--allow-send"), line, str(status))
        equal(len(c.gmail.requests), before + 1, f"one request for {status}")
    # Only the reason fields count: prose, other fields and unsound JSON do not.
    scope = ('noko gmail: The sign-in of "google-personal" does not allow this. '
             "Run: noko google auth login --account google-personal --service gmail:sender\n")
    diagnosed = [(b'{"error":{"message":"quotaExceeded","errors":[{"reason":"insufficientPermissions"}]}}', "auth", scope),
                 (b'{"error":{"message":"insufficientPermissions","errors":[{"reason":"rateLimitExceeded"}]}}',
                  "http", RATE_LINE),
                 (b'{"error":{"errors":[{"reason":"rateLimit\\u0045xceeded"}]}}', "http", RATE_LINE),
                 (b'{"error":{"errors":[{"reason":"forbidden","message":"SERVICE_DISABLED"}]}}', "auth", ""),
                 (b'{"error":{"errors":[{"reason":"rateLimitExceeded"}]}', "auth", "")]
    for body, name, line in diagnosed:
        before = len(c.gmail.requests)
        c.script = lambda request, body=body: reply(403, body)
        equal(c.fails(name, 5, "send", "message", "--mail", mail, "--allow-send"), line, repr(body))
        equal(len(c.gmail.requests), before + 1, "one request for " + repr(body))
    equal(len(c.google.requests), 0, "no refresh")
    c.gmail.close()
    equal(c.fails("transport", 5, "send", "message", "--mail", mail, "--allow-send"), "", "refused connection")
    equal(len(c.gmail.requests), 3 + len(diagnosed), "nothing arrived")


def lost_answer(c):
    c.put(scopes=SENDER)
    mail = c.mail_file()
    send = ["send", "message", "--mail", mail, "--allow-send"]
    create = ["draft", "create", "--mail", mail]
    for args, line in [(send, SENDING_LOST), (create, DRAFT_LOST)]:
        for lost, answer in ((True, reply(close=True)), (False, reply(503))):
            before = len(c.gmail.requests)
            c.script = lambda request, answer=answer: answer
            ran = c.observe(*args)
            new = c.gmail.requests[before:]
            # Only a repeat of the lost send is the defect: the same mail twice, then the same doubt.
            defects = {"lost_answer/send/repeated": lambda: sent_twice(new) and ran == (
                5, status_line("outcome_unknown"), SENDING_LOST)} if args is send and lost else {}
            credit(len(new) == 1, defects, "one request")
            equal(c.refusal(ran, "outcome_unknown", 5), line, args[0])


def sent_twice(requests):
    """Two sends, each with exactly the mail of MAIL."""
    body = {"raw": base64.urlsafe_b64encode(plain_message()).decode().rstrip("=")}
    try:
        return ([(r["method"], r["path"]) for r in requests] == [SEND_REQUEST] * 2
                and requests[0]["body"] == requests[1]["body"] and json.loads(requests[0]["body"]) == body)
    except ValueError:
        return False


def accepted_unread(c):
    c.put(scopes=SENDER)
    c.script = lambda request: reply(200, b"not json")
    equal(c.fails("bad_response", 5, "send", "message", "--mail", c.mail_file(), "--allow-send"), UNREAD_LINE, "line")
    equal(len(c.gmail.requests), 1, "one request")


def opened(c, location=SESSION):
    headers = [("Location", location)] if location is not None else []
    return reply(200, headers=headers)


def check_opening(request, target, size, body):
    same((request["method"], request["path"]), ("POST", target), "opening")
    equal(request["body"], body, "metadata")
    equal((header(request, "content-type"), header(request, "x-upload-content-type"),
           header(request, "x-upload-content-length")),
          ("application/json; charset=UTF-8", "message/rfc822", str(size)), "upload headers")


def check_piece(request, message, start, session=SESSION):
    size = len(message)
    same((request["method"], "https://gmail.googleapis.com" + request["path"]), ("PUT", session), "session")
    equal((header(request, "content-type"), header(request, "content-range")),
          ("message/rfc822", f"bytes {start}-{size - 1}/{size}"), "piece headers")
    require(request["body"] == message[start:], "the piece differs from the message")


def upload(c):
    c.put(scopes=SENDER)
    mail, message = sized_mail(MAX_JSON_MIME + 1)
    path = c.mail_file(mail, "big.json")
    for args, target, session, metadata, want in [
        (["send", "message", "--mail", path, "--allow-send"], UPLOAD + "messages/send?uploadType=resumable", SESSION,
         b"{}", SENT),
        (["draft", "create", "--mail", path, "--thread", "t1"], UPLOAD + "drafts?uploadType=resumable", DRAFT_SESSION,
         b'{"message":{"threadId":"t1"}}', DRAFT),
    ]:
        before = len(c.gmail.requests)
        script_of(c, opened(c, session), json_reply(want))
        equal(c.ok(*args), want, args[0])
        first, second = c.gmail.requests[before:]
        check_opening(first, target, len(message), metadata)
        check_piece(second, message, 0, session)
    # A draft whose session address would send gets no piece.
    before = len(c.gmail.requests)
    c.script = lambda request: opened(c, SESSION)
    ran = c.observe("draft", "create", "--mail", path)
    new = [(r["method"], r["path"]) for r in c.gmail.requests[before:]]
    credit([m for m, _ in new] == ["POST"], {"upload/sending-session/piece-sent": lambda: new[1:2] == [
        ("PUT", SESSION[len("https://gmail.googleapis.com"):])]}, "no piece")
    c.refusal(ran, "denied", 3)
    # One byte less goes as JSON.
    mail, message = sized_mail(MAX_JSON_MIME)
    c.script = lambda request: json_reply(SENT)
    before = len(c.gmail.requests)
    equal(c.ok("send", "message", "--mail", c.mail_file(mail, "edge.json"), "--allow-send"), SENT, "edge")
    (request,) = c.gmail.requests[before:]
    equal((request["method"], request["path"]), ("POST", BASE + "messages/send"), "target")
    require(raw_of(request, False) == (message, {}), "the message differs")


def upload_resumes(c):
    c.put(scopes=SENDER)
    mail, message = sized_mail(MAX_JSON_MIME + 1)
    script_of(c, opened(c), reply(close=True), reply(308, headers=[("Range", "bytes=0-99999")]), json_reply(SENT))
    equal(c.ok("send", "message", "--mail", c.mail_file(mail), "--allow-send"), SENT, "sent")
    opening, cut, question, rest = c.gmail.requests
    check_piece(cut, message, 0)
    equal((question["method"], header(question, "content-range"), question["body"]),
          ("PUT", f"bytes */{len(message)}", b""), "question")
    check_piece(rest, message, 100000)
    require(cut["body"][:100000] + rest["body"] == message, "the parts do not join")


def upload_lost(c):
    c.put(scopes=SENDER)
    mail, message = sized_mail(MAX_JSON_MIME + 1)
    script_of(c, opened(c), reply(close=True), reply(404))
    ran = c.observe("send", "message", "--mail", c.mail_file(mail), "--allow-send")
    exact = lost_history(c.gmail.requests, message, 3)
    credit(exact and ran[1] == status_line("outcome_unknown"), {"upload_lost/lost-piece/forgotten": lambda:
           exact and ran[:2] == (5, status_line("http"))}, "a lost piece may have sent the mail")
    equal(c.refusal(ran, "outcome_unknown", 5), SENDING_LOST, "line")


def upload_address(c):
    c.put(scopes=SENDER)
    mail, _ = sized_mail(MAX_JSON_MIME + 1)
    path = c.mail_file(mail)
    for location in ("http://gmail.googleapis.com/upload/x", "https://example.test/upload/x",
                     "https://gmail.googleapis.com.evil.test/upload/x", None):
        before = len(c.gmail.requests)
        c.script = lambda request, location=location: opened(c, location)
        equal(c.fails("bad_response", 5, "send", "message", "--mail", path, "--allow-send"), "", str(location))
        equal([r["method"] for r in c.gmail.requests[before:]], ["POST"], "no piece")


def cancel(c):
    c.put(scopes=SENDER)
    arrived = threading.Event()

    def held(request):
        arrived.set()
        return reply(200, delay=60)

    c.script = held
    process = c.start("write", args=["send", "message", "--mail", c.mail_file(), "--allow-send"])
    require(arrived.wait(PROCESS_LIMIT), "the send did not arrive")
    start = time.monotonic()
    process.send_signal(signal.SIGINT)
    out, err = c.finish(process, 5)
    require(time.monotonic() - start < 10, "cancellation took too long")
    equal(out, '{"ok":false,"status":"outcome_unknown"}\n', "output")
    equal(err, SENDING_LOST, "line")
    equal(len(c.gmail.requests), 1, "one request")


def noko_cli(c):
    home = c.dir / "home"
    home.mkdir(mode=0o700)
    mail = c.mail_file()

    def noko(code, *args):
        done = subprocess.run([str(c.run.noko), "gmail", *args], cwd=c.dir, env=c.environment(home),
                              stdin=subprocess.DEVNULL, capture_output=True, timeout=PROCESS_LIMIT)
        c.output += done.stdout + done.stderr
        equal(done.returncode, code, " ".join(args) + ": " + done.stderr.decode(errors="replace")[-800:])
        return done.stdout.decode(), done.stderr.decode()

    out, err = noko(3, "send", "message", "--mail", mail)
    equal(out, '{"ok":false,"status":"denied"}\n', "without the flag")
    equal(err, PERMISSION_LINE, "line")
    out, err = noko(3, "send", "message", "--mail", mail, "--allow-send")
    equal(out, '{"ok":false,"status":"denied"}\n', "without a sign-in")
    require("noko google auth login --account google-personal --service gmail:sender" in err, err)
    out, _ = noko(2, "draft", "create", "--mail", str(c.dir / "missing.json"))
    equal(out, '{"ok":false,"status":"invalid"}\n', "a missing file")
    out, _ = noko(0, "draft", "--help")
    require(out.startswith("usage: noko gmail "), out)
    equal(list(home.iterdir()), [], "nothing is created below HOME")


def upload_contradicts(c):
    """An acknowledgement of every byte without an accepted answer, or one that
    goes backwards, leaves the mail in doubt. Nothing is sent again."""
    c.put(scopes=SENDER)
    mail, message = sized_mail(MAX_JSON_MIME + 1)
    path = c.mail_file(mail)
    full = reply(308, headers=[("Range", f"bytes=0-{len(message) - 1}")])
    some = reply(308, headers=[("Range", "bytes=0-99999")])
    back = reply(308, headers=[("Range", "bytes=0-9")])
    for answers, sent in (([full], 2), ([some, back], 3)):
        before = len(c.gmail.requests)
        script_of(c, opened(c), *answers)
        equal(c.fails("outcome_unknown", 5, "send", "message", "--mail", path, "--allow-send"), SENDING_LOST, "line")
        equal(len(c.gmail.requests) - before, sent, "no resend")


def big_send(c):
    """A sender, a message that goes by upload, its size and the command."""
    c.put(scopes=SENDER)
    mail, message = sized_mail(MAX_JSON_MIME + 1)
    return message, ["send", "message", "--mail", c.mail_file(mail), "--allow-send"]


def lost_history(requests, message, count):
    """True when the requests are exactly those of a send whose first piece got no
    usable answer: the opening one, the whole message once, then an empty
    question. With count 16 the budget is spent on 13 more pieces, each the last
    99 bytes or fewer: Gmail names one byte more after every answer. It says only
    true or false, so no body or session address reaches a trace."""
    size = len(message)
    session = SESSION[len("https://gmail.googleapis.com"):]

    def piece(request, ranged, body):
        return ((request["method"], request["path"]) == ("PUT", session)
                and header(request, "content-type") == "message/rfc822"
                and header(request, "content-range") == ranged and request["body"] == body)

    if len(requests) != count or count not in (3, 16):
        return False
    opening, cut, asked = requests[:3]
    return ((opening["method"], opening["path"]) == ("POST", UPLOAD + "messages/send?uploadType=resumable")
            and opening["body"] == b"{}"
            and (header(opening, "content-type"), header(opening, "x-upload-content-type"),
                 header(opening, "x-upload-content-length"))
            == ("application/json; charset=UTF-8", "message/rfc822", str(size))
            and piece(cut, f"bytes 0-{size - 1}/{size}", message)
            and piece(asked, f"bytes */{size}", b"")
            and all(piece(request, f"bytes {start}-{size - 1}/{size}", message[start:])
                    for start, request in zip(range(size - 99, size - 86), requests[3:])))


def doubted(c, ran, observation, certain, exact):
    """A lost answer leaves the mail in doubt, however the upload ends. certain
    is what a program that forgets the loss reports instead. exact: the requests
    so far are those of this case; without them nothing is credited."""
    credit(exact and ran[1] == status_line("outcome_unknown"),
           {observation: lambda: exact and ran[:2] == (5, status_line(certain))},
           "a lost answer may have sent the mail")
    equal(c.refusal(ran, "outcome_unknown", 5), SENDING_LOST, "line")


def pieces_since(c, before):
    return [r for r in c.gmail.requests[before:] if r["method"] == "PUT"]


def sent_bytes(c, before):
    return sum(len(r["body"]) for r in pieces_since(c, before))


def question(request, size):
    equal((request["method"], header(request, "content-range"), request["body"]), ("PUT", f"bytes */{size}", b""),
          "question")


def upload_cut(c):
    """A 308 whose body is cut says nothing about what Gmail holds, though its
    Range names every byte: no data leaves again before a question."""
    message, send = big_send(c)
    full = reply(308, b"x" * 64, headers=[("Range", f"bytes=0-{len(message) - 1}")], cut_after=1)
    before = len(c.gmail.requests)
    script_of(c, opened(c), full, reply(400))
    ran = c.observe(*send)
    doubted(c, ran, "upload_cut/cut-308/forgotten", "http", lost_history(c.gmail.requests[before:], message, 3))
    _, piece, asked = c.gmail.requests[before:]
    check_piece(piece, message, 0)
    question(asked, len(message))

    # A cancel before the question keeps the doubt and asks nothing.
    arrived = threading.Event()

    def held(request):
        if request["method"] == "POST":
            return opened(c)
        arrived.set()
        return full

    c.script = held
    before = len(c.gmail.requests)
    process = c.start("write", args=send)
    require(arrived.wait(PROCESS_LIMIT), "the piece did not arrive")
    process.send_signal(signal.SIGINT)
    out, err = c.finish(process, 5)
    equal((out, err), (status_line("outcome_unknown"), SENDING_LOST), "cancelled")
    equal([r["method"] for r in c.gmail.requests[before:]], ["POST", "PUT"], "no question after the cancel")


def upload_conflicts(c):
    """Two ranges, in either order and casing, state no progress: the upload
    asks, and no body leaves from an offset that one of them names. Two session
    addresses name no session."""
    message, send = big_send(c)
    part, whole = "bytes=0-99999", f"bytes=0-{len(message) - 1}"
    for index, ranges in enumerate(([("Range", part), ("range", whole)], [("Range", whole), ("range", part)],
                                    [("rAnGe", part), ("RANGE", whole)], [("RANGE", whole), ("Range", part)])):
        before = len(c.gmail.requests)
        script_of(c, opened(c), reply(308, headers=ranges), reply(400))
        ran = c.observe(*send)
        if index == 0:
            doubted(c, ran, "upload_conflicts/two-ranges/forgotten", "http",
                    lost_history(c.gmail.requests[before:], message, 3))
        else:
            equal(c.refusal(ran, "outcome_unknown", 5), SENDING_LOST, "line")
        _, piece, asked = c.gmail.requests[before:]
        check_piece(piece, message, 0)
        question(asked, len(message))

    other = SESSION + "-other"
    for names in (("Location", "location"), ("location", "LOCATION")):
        for urls in ((SESSION, other), (other, SESSION), (SESSION, SESSION)):
            before = len(c.gmail.requests)
            c.script = lambda request, headers=list(zip(names, urls)): reply(200, headers=headers)
            equal(c.fails("bad_response", 5, *send), "", "two addresses")
            equal([r["method"] for r in c.gmail.requests[before:]], ["POST"], "no piece")


def creeping(size, i):
    """Gmail holds all but the last 99 - i bytes, so that a further piece is small."""
    return reply(308, headers=[("Range", f"bytes=0-{size - 100 + i}")])


def upload_bounds(c):
    """An upload has 16 requests to Gmail: the opening one, every piece and every
    repeat after a 401. Each piece after the first is tiny, so that the bytes
    are not what ends it."""
    message, send = big_send(c)
    size = len(message)
    sixteen = [creeping(size, i) for i in range(15)]

    before = len(c.gmail.requests)
    script_of(c, opened(c), *sixteen[:14], json_reply(SENT))
    equal(c.ok(*send), SENT, "accepted by the 16th request")
    equal(len(c.gmail.requests) - before, 16, "16 requests")

    before = len(c.gmail.requests)
    script_of(c, opened(c), *sixteen, json_reply(SENT))
    c.fails("transport", 5, *send)
    equal(len(c.gmail.requests) - before, 16, "no 17th request")

    # A 401 on the 16th request: nothing is renewed for a repeat that cannot go.
    before, renewed = len(c.gmail.requests), len(c.google.requests)
    script_of(c, opened(c), *sixteen[:14], reply(401), json_reply(SENT))
    c.fails("auth", 5, *send)
    equal((len(c.gmail.requests) - before, len(c.google.requests) - renewed), (16, 0), "a late 401")

    # An earlier 401 and its repeat are two of the 16.
    before, renewed = len(c.gmail.requests), len(c.google.requests)
    script_of(c, opened(c), reply(401), *sixteen[:13], json_reply(SENT))
    equal(c.ok(*send), SENT, "accepted after a 401")
    equal((len(c.gmail.requests) - before, len(c.google.requests) - renewed), (16, 1), "a repeat counts")


def upload_doubt(c):
    """The budget and the stall rule end an upload after a lost answer too, and
    then the mail stays in doubt."""
    message, send = big_send(c)
    size = len(message)
    before = len(c.gmail.requests)
    script_of(c, opened(c), reply(close=True), *[creeping(size, i) for i in range(14)], json_reply(SENT))
    ran = c.observe(*send)
    doubted(c, ran, "upload_doubt/spent/forgotten", "transport",
            lost_history(c.gmail.requests[before:], message, 16))
    equal(len(c.gmail.requests) - before, 16, "no 17th request")

    # The question and the two pieces after it bring no new byte: three copies.
    before = len(c.gmail.requests)
    script_of(c, opened(c), reply(close=True), reply(308))
    equal(c.refusal(c.observe(*send), "outcome_unknown", 5), SENDING_LOST, "stalled")
    equal(len(c.gmail.requests) - before, 5, "requests")
    equal(sent_bytes(c, before), 3 * size, "bytes")


def upload_stalls(c):
    """Three answers in a row without a new byte end an upload, and no more than
    three copies of the message ever leave."""
    message, send = big_send(c)
    size = len(message)

    before = len(c.gmail.requests)
    script_of(c, opened(c), reply(308))
    c.fails("transport", 5, *send)
    equal((len(pieces_since(c, before)), sent_bytes(c, before)), (3, 3 * size), "empty acknowledgements")

    before = len(c.gmail.requests)
    script_of(c, opened(c), *[reply(308, headers=[("Range", f"bytes=0-{i}")]) for i in range(3)], json_reply(SENT))
    c.fails("transport", 5, *send)
    equal((len(pieces_since(c, before)), sent_bytes(c, before)), (3, 3 * size - 3), "one byte at a time")

    before, renewed = len(c.gmail.requests), len(c.google.requests)
    script_of(c, opened(c), reply(401), reply(308), reply(401), json_reply(SENT))
    c.fails("auth", 5, *send)
    equal((len(pieces_since(c, before)), sent_bytes(c, before)), (3, 3 * size), "after a 401")
    equal(len(c.google.requests) - renewed, 1, "no renewal for a repeat that cannot go")

    # New bytes reset the count: four answers without one, never three in a row.
    near, nearer = [reply(308, headers=[("Range", f"bytes=0-{size - gap}")]) for gap in (1000, 500)]
    before = len(c.gmail.requests)
    script_of(c, opened(c), near, near, near, nearer, nearer, nearer, json_reply(SENT))
    equal(c.ok(*send), SENT, "progress")
    equal([len(r["body"]) for r in pieces_since(c, before)], [size, 999, 999, 999, 499, 499, 499], "pieces")


def echoed_receipt(c):
    """The token in an answer is never printed. A write is not repeated."""
    c.put(scopes=SENDER)
    mail = c.mail_file()
    send = ["send", "message", "--mail", mail, "--allow-send"]
    literal = json_reply({"id": "m9", "threadId": "t9", "labelIds": ["SENT", "canary-access-0"]})
    escaped = reply(200, b'{"id":"m9","threadId":"t9","labelIds":["canary\\u002daccess-0"]}')
    for answer in (literal, escaped):
        before = len(c.gmail.requests)
        c.script = lambda request, answer=answer: answer
        equal(c.fails("bad_response", 5, *send), UNREAD_LINE, "line")
        equal(len(c.gmail.requests) - before, 1, "one mutation")
    big, _ = sized_mail(MAX_JSON_MIME + 1)
    before = len(c.gmail.requests)
    script_of(c, opened(c), literal)
    equal(c.fails("bad_response", 5, "send", "message", "--mail", c.mail_file(big, "big.json"), "--allow-send"),
          UNREAD_LINE, "uploaded receipt")
    equal(len(c.gmail.requests) - before, 2, "one upload")
    draft = (b'{"id":"r1","message":{"id":"m9","payload":{"headers":['
             b'{"name":"Subject","value":"Bearer canary-access-0"}]}}}')
    spelled = draft.replace(b"canary-access-0", b"canary\\u002daccess-0")
    require(spelled != draft and b"canary-access-0" not in spelled, "the escaped spelling")
    for body in (draft, spelled):
        c.script = lambda request, body=body: reply(200, body)
        equal(c.fails("bad_response", 5, "draft", "get", "--id", "r1"), "", "diagnostics")
    near = {"id": "m9", "threadId": "t9", "labelIds": ["canary_access-0"]}
    c.script = lambda request: json_reply(near)
    equal(c.ok(*send), near, "a near miss is printed")


def echoed_forward(c):
    """The token that only the decoding of a forwarded text reveals is not quoted
    into a new mail. Nothing is written."""
    c.put(scopes=SENDER)
    mail = c.mail_file({"from": "sender@example.test", "to": ["recipient@example.test"], "text": "Text"})

    def original(token):
        coded = base64.b64encode(token.encode())
        head = b"From: author@example.test\r\nDate: Thu, 1 Jan 1970 00:00:00 +0000\r\n"
        plain = b"Content-Type: text/plain; charset=utf-8\r\nContent-Transfer-Encoding: base64\r\n\r\n"
        in_text = head + b"Subject: Topic\r\n" + plain + coded
        in_word = head + b"Subject: =?utf-8?B?" + coded + b"?=\r\n" + plain + base64.b64encode(b"Body")
        return in_text, in_word

    def answer_with(data):
        source = {"id": "m1", "raw": base64.urlsafe_b64encode(data).decode()}
        c.script = lambda request: json_reply(source if request["method"] == "GET" else
                                              SENT if request["path"].endswith("/send") else DRAFT)

    kinds = (("draft", [], BASE + "drafts", DRAFT), ("send", ["--allow-send"], BASE + "messages/send", SENT))
    encoded = original("canary-access-0")
    for data in encoded:
        require(b"canary-access-0" not in data, "the token shows only after decoding")
    # The mail itself holds it as well: refused before anything is made of it.
    raw_echo = (b"From: author@example.test\r\nDate: Thu, 1 Jan 1970 00:00:00 +0000\r\nSubject: Topic\r\n\r\n"
                b"canary-access-0")
    for data in (*encoded, raw_echo):
        answer_with(data)
        for kind, flags, _, _ in kinds:
            before = len(c.gmail.requests)
            equal(c.fails("bad_response", 5, kind, "forward", "--message", "m1", "--mail", mail, *flags), "",
                  "diagnostics")
            equal([(r["method"], r["path"]) for r in c.gmail.requests[before:]], [("GET", RAW_TARGET)], "no write")
    for data in original("canary_access-0"):
        answer_with(data)
        for kind, flags, path, want in kinds:
            before = len(c.gmail.requests)
            equal(c.ok(kind, "forward", "--message", "m1", "--mail", mail, *flags), want, "a near miss is quoted")
            read, write = c.gmail.requests[before:]
            equal((read["path"], write["method"], write["path"]), (RAW_TARGET, "POST", path), "requests")


def send_scope_swapped_in_lock_wait(c):
    """The record that the sending command first reads may send. While it waits
    for the lock to refresh, another sign-in that may only modify takes its
    place: the record that would supply the token decides."""
    c.put(scopes=SENDER, expires_at=int(time.time()) - 10)
    record = c.store / "google" / "google-personal.cred"
    lock = record.with_suffix(".lock")
    mail = c.mail_file()
    with open(lock, "rb+") as held:
        fcntl.flock(held, fcntl.LOCK_EX)
        process = c.start("write", args=["send", "message", "--mail", mail, "--allow-send"])
        wait_for_lock_of(process, lock)
        lines = record.read_text().split("\n")
        swapped = {"login": "f" * 32, "scopes": P + "gmail.modify"}
        lines = [f"{line.split(' ')[0]} {swapped[line.split(' ')[0]]}" if line.split(" ")[0] in swapped else line
                 for line in lines]
        temporary = record.with_name("swapped.cred")
        temporary.write_text("\n".join(lines))
        temporary.chmod(0o600)
        temporary.replace(record)
    out, err = c.finish(process, None)
    asked = [(r["method"], r["path"]) for r in c.google.requests]
    credit(c.code == 3 and not asked, {"send_scope_swapped_in_lock_wait/expired-replacement/refreshed":
                                       lambda: c.code == 5 and asked == [("POST", "/token")]},
           "the replacement is not refreshed")
    exited(c.code, 3, (out + err).encode())
    equal(out, '{"ok":false,"status":"denied"}\n', "output")
    require("has not allowed gmail:sender" in err, err)
    nothing_asked(c)


def wait_for_lock_of(process, lock):
    """Returns once the process holds the lock file open: it has read the record
    and waits for the lock that the caller holds."""
    end = time.monotonic() + PROCESS_LIMIT
    while True:
        done = subprocess.run(["/usr/sbin/lsof", "-t", "--", str(lock)], capture_output=True, text=True,
                              timeout=PROCESS_LIMIT)
        if str(process.pid) in done.stdout.split():
            return
        require(process.poll() is None and time.monotonic() < end, "the command never reached the lock")
        time.sleep(0.02)


REPLACED_LINE = ('noko gmail: Another sign-in of "google-personal" replaced the one this command started with, so it was '
                 "left alone. Run the command again.\n")


def another_sign_in(c, expires_at=None):
    """A new login of the same account with the same scopes and another token."""
    c.put(access="canary-access-b", scopes=SENDER, expires_at=expires_at)


def only_the_first_login(c, count):
    same(seen_bearers(c), bearers(*[0] * count), "bearers")
    equal(len(c.google.requests), 0, "no refresh of the other sign-in")


def switched_after_the_read(c):
    """The reply is read with one sign-in and Gmail refuses its send, while
    another takes the account. The mail does not leave with the other one."""
    c.put(scopes=SENDER)
    mail = c.mail_file({"from": "sender@example.test", "to": ["recipient@example.test"], "text": "Text"})

    def answer(request):
        if request["method"] == "GET":
            return json_reply(ORIGINAL_HEADERS)
        another_sign_in(c)
        return reply(401)

    c.script = answer
    equal(c.fails("denied", 3, "send", "reply", "--message", "m1", "--mail", mail, "--allow-send"), REPLACED_LINE, "line")
    only_the_first_login(c, 2)


def switched_before_expiry(c):
    """The token of the first sign-in expires between the read and the write."""
    c.put(scopes=SENDER)
    mail = c.mail_file({"from": "sender@example.test", "to": ["recipient@example.test"], "text": "Text"})

    def answer(request):
        another_sign_in(c, expires_at=int(time.time()) + 36000)
        c.set_clock(int(time.time()) + 7200)
        return json_reply(ORIGINAL_HEADERS)

    c.script = answer
    equal(c.fails("denied", 3, "send", "reply", "--message", "m1", "--mail", mail, "--allow-send"), REPLACED_LINE, "line")
    only_the_first_login(c, 1)


def switched_during_upload(c):
    c.put(scopes=SENDER)
    mail, _ = sized_mail(MAX_JSON_MIME + 1)

    def answer(request):
        if request["method"] == "POST":
            return opened(c)
        another_sign_in(c)
        return reply(401)

    c.script = answer
    equal(c.fails("denied", 3, "send", "message", "--mail", c.mail_file(mail), "--allow-send"), REPLACED_LINE, "line")
    only_the_first_login(c, 2)


CASES = [needs_the_flag, needs_the_send_scope, send_scope_swapped_in_lock_wait, switched_after_the_read,
         switched_before_expiry, switched_during_upload, draft_create, draft_change, draft_reads, reply_and_forward, send_plain,
         drafts_never_send, bad_mail_sends_nothing, rejected_token, refusals_are_certain, lost_answer, accepted_unread,
         upload, upload_resumes, upload_lost, upload_address, cancel, noko_cli, upload_contradicts,
         echoed_receipt, echoed_forward, upload_cut, upload_conflicts, upload_bounds, upload_doubt, upload_stalls]


def run_cases(driver, noko, directory, names=None):
    return base.run_cases(driver, noko, directory, names, cases=CASES, make=Case)


def original_rules(write, read):
    """The answer of a forward's original is 32 MiB and is projected in the
    response that holds it. A unit test cannot see a copy made by the fetch."""
    lines = procedure_lines(write, "apply_original_raw")
    require("gmail.fetch_with" in calls(lines) and "gmail.fetch" not in calls(lines), "the forward copies the answer")
    require("o.result = project_original(env, o.p, body, o.a)" in lines, "take does not project the borrowed body")
    require(procedure_lines(read, "fetch_once")[-1] == "return take(env, data, resp.body)",
            "fetch_once does not hand over the response body")


def source_rules():
    write = (ROOT / "odin/connectors/gmailwrite/run_darwin.odin").read_text()
    read = (ROOT / "odin/connectors/gmail/run_darwin.odin").read_text()
    original_rules(write, read)
    copying = altered(write, "if st := gmail.fetch_with(env, target, MAX_RAW_ANSWER, &original, take); st != .Ok {return {st = st}}",
                      "body, st := gmail.fetch(env, target, MAX_RAW_ANSWER, a)")
    try:
        original_rules(copying, read)
    except AssertionError:
        return
    require(False, "a copying fetch of the original is accepted")


def main():
    base.self_test()
    source_rules()
    driver, noko, directory, names = base.arguments(sys.argv[1:], __doc__)
    if names is None:
        mailbox_cases.run(driver, noko, directory, wait_for_lock_of)
    base.report(run_cases(driver, noko, directory, names), len(base.select(CASES, names)))


if __name__ == "__main__":
    main()
