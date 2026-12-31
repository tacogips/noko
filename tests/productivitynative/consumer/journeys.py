"""Production CLI journeys against isolated Google peers."""
import argparse
import base64
from concurrent.futures import ThreadPoolExecutor
from email import message_from_bytes, policy
import hashlib
import json
from pathlib import Path
from threading import Barrier
from urllib.parse import quote

from harness import (BASE, DOCS, DRIVE, GMAIL, SCOPES, SHEETS, Journey, compact,
                     generate_pki, native, reply, response, write_private)

Q = "in:inbox"
MAIL = b'{"from":"a@example.invalid","to":["b@example.invalid"],"subject":"Test","text":"one"}'
CALENDAR_WRITER = " ".join(SCOPES + x for x in ("calendar.events", "calendar.calendarlist.readonly", "calendar.freebusy"))
CALENDAR_READER = CALENDAR_WRITER.replace("calendar.events ", "calendar.events.readonly ")
SENDER = " ".join(SCOPES + x for x in ("gmail.readonly", "gmail.compose", "gmail.send"))


def docs(j):
    j.seed("dr", SCOPES + "documents.readonly")
    operation = native("docs.document_get", "dr", **{"document-id": "D1"})
    traffic = j.traffic()

    def native_entry(plan):
        # Reproduce the source that reached the catalog and failed graph admission.
        return compact(plan | {"entryStepId": "use", "nodes": plan["nodes"][1:],
                               "steps": plan["steps"][1:], "transitions": []})

    j.register("native-entry", operation, encode=native_entry, status=1, stderr=b"Invalid_Input\n")
    token = j.register("read-doc", operation)
    j.no_traffic_since(traffic)
    body = b'{\n "documentId": "D1", "title": "Fixture"\n}'
    j.peers[DOCS].script = [reply(body=body + b"\n\n")]
    traffic = j.traffic()
    for rid, grant in ((91, ""), (92, "sheets.spreadsheet_get@dr"), (93, "docs.document_get@other")):
        j.run(rid, grant, token=token, status=None)
    for name, arm in (
        ("wrong-version", native("docs.document_get", "dr", **{"document-id": "D1"}) | {"version": 2}),
        ("wrong-product", native("sheets.document_get", "dr", **{"document-id": "D1"})),
        ("wrong-shape", native("docs.document_get", "dr", **{"document-id": "D1"}) | {"document-id": "D1"}),
        ("historical-alias", native("google-docs-gateway-read.document_get", "dr", **{"document-id": "D1"})),
    ):
        j.register(name, arm, status=1)
    j.register("decoded-duplicate", operation, status=1,
               encode=lambda plan: compact(plan).replace(b'"document-id":"D1"',
                   b'"document-id":"D1","document-\\u0069d":"D1"'))
    j.no_traffic_since(traffic)
    direct = j.cli("gdocs", "document", "get", "--account", "dr", "--document-id", "D1")
    expected = [("GET", "/v1/documents/D1", b"")]
    j.wire(DOCS, traffic, expected)
    assert direct == body + b"\n"
    traffic = j.traffic()
    j.run(11, "docs.document_get@dr", token=token)
    j.wire(DOCS, traffic, expected)
    assert j.reopen(11, "docs.document_get@dr") == direct


def sheets(j):
    j.seed("sw", SCOPES + "spreadsheets")
    j.seed("wrong-product", SCOPES + "documents")
    operands = {"spreadsheet-id": "S", "range": "Tab!A1", "value-input-option": "RAW", "values": "[[7]]"}
    token = j.register("update-sheet", native("sheets.values_update", "sw", **operands))
    foreign = j.register("wrong-scope", native("sheets.values_update", "wrong-product", **operands))
    grid = {"Tab!A1": 1, "Tab!A2": 2, "Other!A1": 3}
    expected_wire = ("PUT", "/v4/spreadsheets/S/values/Tab%21A1?valueInputOption=RAW",
                     b'{"majorDimension":"ROWS","values":[[7]]}')
    answer = {"spreadsheetId": "S", "updatedRange": "Tab!A1", "updatedCells": 1}

    def update(request):
        method, path, body = expected_wire
        if (request["method"], request["path"], request["body"]) != (method, path, body):
            return reply(400)
        grid["Tab!A1"] = json.loads(request["body"])["values"][0][0]
        return response(answer)

    j.peers[SHEETS].script = update
    traffic = j.traffic()
    op = "sheets.values_update"
    j.review(op, "sw", token, step="target", status=None)
    j.review(op, "sw", token, step="start", status=3)
    j.review(op, "wrong-product", foreign, status=None)
    stale = j.review(op, "sw", token)
    j.seed("sw", SCOPES + "spreadsheets")  # same alias and scopes, new login
    j.run(91, op + "@sw", *stale, token=token, status=None)
    approval = j.review(op, "sw", token)
    j.run(92, op + "@sw", *approval[:-1], "8" * 64, token=token, status=None)
    j.run(93, op + "@sw", token=token, status=None)
    j.no_traffic_since(traffic)
    assert grid == {"Tab!A1": 1, "Tab!A2": 2, "Other!A1": 3}
    j.run(12, op + "@sw", *approval, token=token)
    assert j.reopen(12, op + "@sw", *approval) == compact(answer) + b"\n"
    j.run(94, op + "@sw", *approval, token=token, status=None)
    j.wire(SHEETS, traffic, [expected_wire])
    assert grid == {"Tab!A1": 7, "Tab!A2": 2, "Other!A1": 3}


def sheet_file_reopen(j):
    op, account = "sheets.values_batch_update", "sw"
    j.seed(account, SCOPES + "spreadsheets")
    j.seed("other", SCOPES + "spreadsheets")
    source = j.home / "values.json"
    body = b'{"valueInputOption":"RAW","data":[{"range":"A1","values":[[8]]}]}'
    write_private(source, body)
    token = j.register("file-sheet", native(op, account, **{
        "spreadsheet-id": "S", "input-file": str(source), "inputSha256": hashlib.sha256(body).hexdigest(),
    }))
    right = ("--connector-read-grant", source)
    approval = j.review(op, account, token, *right)

    def status(owner, expected=0):
        return j.cli("connector", "sheets", "values_batch_update", "--account", owner,
                     "--grant", "values_batch_update", "--status", approval[1], status=expected)

    traffic = j.traffic()
    assert json.loads(status(account))["state"] == "ready"
    status("other", expected=3)
    # Preserve bytes and substitute the identity. The prior review cannot launch.
    original = source.with_name("original.json")
    source.rename(original)
    write_private(source, body)
    j.run(91, op + "@" + account, *right, *approval, token=token, status=None)
    assert json.loads(status(account))["state"] == "ready"
    j.no_traffic_since(traffic)
    original.replace(source)

    answer = {"spreadsheetId": "S", "totalUpdatedCells": 1}
    j.peers[SHEETS].script = [response(answer)]
    j.run(1, op + "@" + account, *right, *approval, token=token)
    receipt = json.loads(status(account))
    assert receipt["state"] == "applied" and receipt["resource"] == "S" and receipt["count"] == 1
    source.unlink()
    expected = compact(answer) + b"\n"
    assert j.reopen(1, op + "@" + account, *right, *approval) == expected
    j.run(92, op + "@" + account, *right, *approval, token=token, status=None)
    j.seed(account, SCOPES + "spreadsheets")
    status(account, expected=3)
    j.run(1, op + "@" + account, *right, *approval, status=None)
    assert list(j.results(1).values()) == [expected]
    j.wire(SHEETS, traffic, [("POST", "/v4/spreadsheets/S/values:batchUpdate", body)])


def drive(j):
    j.seed("vr", SCOPES + "drive.readonly")
    output = j.home / "out.pdf"
    token = j.register("export-drive", native("drive.files_export", "vr", **{
        "file-id": "F", "mime-type": "application/pdf", "output": str(output),
    }))
    data = b"%PDF-1.7\x00\xff\n"
    j.peers[DRIVE].script = [reply(body=data, headers=[("Content-Type", "application/pdf")])]
    grant, right = "drive.files_export@vr", ("--connector-create-grant", output)
    traffic = j.traffic()
    j.run(91, grant, token=token, status=None)
    j.run(92, grant, "--connector-create-grant", j.home / "other.pdf", token=token, status=None)
    write_private(output, b"keep this file")
    j.run(93, grant, *right, token=token, status=None)
    assert output.read_bytes() == b"keep this file"
    j.no_traffic_since(traffic)
    output.unlink()
    direct_path = j.home / "direct.pdf"
    direct = j.cli("gdocs", "files", "export", "--account", "vr", "--file-id", "F",
                   "--mime-type", "application/pdf", "--output", direct_path)
    wire = [("GET", "/drive/v3/files/F/export?mimeType=application%2Fpdf", b"")]
    j.wire(DRIVE, traffic, wire)
    assert direct_path.read_bytes() == data and json.loads(direct) == {"bytes": len(data)}
    traffic = j.traffic()
    j.run(13, grant, *right, token=token)
    assert output.read_bytes() == data
    assert output.stat().st_mode & 0o777 == 0o600
    assert j.reopen(13, grant, *right) == direct
    output.unlink()
    assert j.reopen(13, grant, *right) == direct
    assert not output.exists()
    j.wire(DRIVE, traffic, wire)


def calendar(j):
    j.seed("cr", CALENDAR_READER)
    j.seed("cw", CALENDAR_WRITER)
    busy = [{"start": "2026-01-01T10:00:00Z", "end": "2026-01-01T11:00:00Z"}]
    body = {"timeMin": "2026-01-01T00:00:00Z", "timeMax": "2026-01-02T00:00:00Z", "items": [{"id": "primary"}]}
    op = "calendar.free_busy"
    read = j.register("busy-calendar", native(op, "cr", body=compact(body).decode()))
    j.peers[DRIVE].script = [response({"calendars": {"primary": {"busy": busy}}})]
    wire = [("POST", "/calendar/v3/freeBusy", compact(dict(sorted(body.items()))))]
    traffic = j.traffic()
    direct = j.cli("calendar", "--account", "cr", "graphql", "{ freeBusy }",
                   compact({"input": body}).decode())
    j.wire(DRIVE, traffic, wire)
    traffic = j.traffic()
    j.run(14, op + "@cr", token=read)
    assert j.reopen(14, op + "@cr") == direct
    assert json.loads(direct)["calendars"]["primary"]["busy"] == busy
    j.wire(DRIVE, traffic, wire)

    op = "calendar.update"
    patch = native(op, "cw", calendar="primary", id="E_20260101", body='{"summary":"Planning"}')
    snap = j.register("update-calendar", patch)
    wrong_role = j.register("reader-calendar", patch | {"account": "cr"})
    events = {"E_20260101": "Before", "E_20260102": "Other occurrence", "E": "Series"}
    method, path, payload = "PATCH", "/calendar/v3/calendars/primary/events/E_20260101", b'{"summary":"Planning"}'

    def update(request):
        if (request["method"], request["path"], request["body"]) != (method, path, payload):
            return reply(400)
        key = request["path"].rsplit("/", 1)[1]
        events[key] = json.loads(request["body"])["summary"]
        return response({"summary": events[key], "id": key})

    j.peers[DRIVE].script = update
    traffic = j.traffic()
    j.review(op, "cr", wrong_role, status=None)
    approval = j.review(op, "cw", snap)
    j.run(91, "calendar.raw_write@cw", *approval, token=snap, status=None)
    j.no_traffic_since(traffic)
    j.run(15, op + "@cw", *approval, token=snap)
    assert j.reopen(15, op + "@cw", *approval) == b'{"id":"E_20260101","summary":"Planning"}\n'
    j.wire(DRIVE, traffic, [(method, path, payload)])
    assert events == {"E_20260101": "Planning", "E_20260102": "Other occurrence", "E": "Series"}


def collect_digest(j):
    j.seed("mr", SCOPES + "gmail.readonly")
    collect = j.register("collect-inbox", {"op": "gmail.collect", "account": "mr", "q": Q, "first": 2})
    digest = j.register("digest-inbox", native("gmail.digest", "mr", q=Q, first=2))
    wrong = j.register("digest-wrong-first", native("gmail.digest", "mr", q=Q, first=3))
    traffic = j.traffic()
    j.run(91, "gmail.digest@mr", token=digest, status=None)
    assert not list(j.home.rglob("gmail.db"))
    j.no_traffic_since(traffic)

    def fields(raw):
        return "fields=" + quote(raw, safe="")

    def listing(page=""):
        return BASE + "messages?maxResults=2" + page + "&q=in%3Ainbox&" + fields("messages(id,threadId),nextPageToken")

    part = "partId,filename,mimeType,body(attachmentId,size)"
    mask = "id,threadId,snippet,payload(" + part + (",parts(" + part) * 6 + ",parts(partId)" + ")" * 7

    def detail(mid):
        return BASE + f"messages/{mid}?format=full&" + fields(mask)

    def references(*ids):
        return [{"id": mid, "threadId": "T" + mid} for mid in ids]

    first, second, third = (references(mid)[0] | {"snippet": "Fixture " + mid}
                            for mid in ("M1", "M2", "M3"))
    profile = BASE + "profile?" + fields("emailAddress,messagesTotal,threadsTotal,historyId")
    turns = [
        (profile, {"emailAddress": "reader@example.invalid", "historyId": "9", "messagesTotal": 3, "threadsTotal": 3}),
        (listing(), {"messages": references("M1", "M2"), "nextPageToken": "next"}),
        (detail("M1"), first), (detail("M2"), second),
        (listing("&pageToken=next"), {"messages": references("M2", "M3")}),
        (detail("M3"), third),
    ]
    j.peers[GMAIL].script = [response(obj) for _, obj in turns]
    j.run(16, "gmail.collect@mr", token=collect)
    assert json.loads(j.reopen(16, "gmail.collect@mr")) == {
        "ok": True, "data": {"pages": 2, "messages": 3, "complete": True}}
    j.wire(GMAIL, traffic, [("GET", path, b"") for path, _ in turns])
    traffic = j.traffic()
    j.run(92, "gmail.digest@mr", token=digest, status=None)
    j.run(93, "gmail.digest@mr", "--connector-store-read", token=wrong, status=None)
    j.run(17, "gmail.digest@mr", "--connector-store-read", token=digest)
    assert json.loads(j.reopen(17, "gmail.digest@mr", "--connector-store-read")) == {
        "ok": True, "data": {"threads": 3, "messages": 3, "complete": True,
                              "items": [first, second, third]}}
    j.seed("mr", SCOPES + "gmail.readonly")
    j.run(94, "gmail.digest@mr", "--connector-store-read", token=digest, status=None)
    j.no_traffic_since(traffic)


def send(j):
    j.seed("ms", SENDER)
    op = "gmail.send_message"
    sha = hashlib.sha256(MAIL).hexdigest()
    token = j.register("send-mail", native(op, "ms", mailSha256=sha))
    j.register("bare-send", native("gmail.send", "ms", mailSha256=sha), status=1)
    account = "ms"
    traffic = j.traffic()
    j.review(op, account, token, "--mail", "-", data=MAIL, status=None)
    j.review(op, account, token, "--allow-send", "--mail", "-", data=MAIL + b"\n", status=None)
    approval = j.review(op, account, token, "--allow-send", "--mail", "-", data=MAIL)
    j.run(91, op + "@ms", *approval, token=token, status=None)
    j.run(92, "gmail.draft_create@ms", "--allow-send", *approval, token=token, status=None)
    j.no_traffic_since(traffic)
    j.peers[GMAIL].script = [response({"id": "sent-1", "threadId": "T", "labelIds": ["SENT"]})]
    j.run(18, op + "@ms", "--allow-send", *approval, token=token)
    assert json.loads(j.reopen(18, op + "@ms", "--allow-send", *approval))["data"]["id"] == "sent-1"
    j.run(93, op + "@ms", "--allow-send", *approval, token=token, status=None)
    request, = j.peers[GMAIL].requests
    j.wire(GMAIL, traffic, [("POST", BASE + "messages/send", request["body"])])
    sent = json.loads(request["body"])
    assert set(sent) == {"raw"}
    encoded = sent["raw"].encode()
    message = message_from_bytes(base64.urlsafe_b64decode(encoded + b"=" * (-len(encoded) % 4)), policy=policy.default)
    assert (message["From"], message["To"], message["Subject"]) == ("a@example.invalid", "b@example.invalid", "Test")
    assert message.get_body().get_content().strip() == "one"
    assert not message["Bcc"]



def sheet_claim_race(j):
    op = "sheets.values_update"
    j.seed("sw", SCOPES + "spreadsheets")
    token = j.register("race-sheet", native(op, "sw", **{
        "spreadsheet-id": "S", "range": "A1", "value-input-option": "RAW", "values": "[[7]]",
    }))
    approval = j.review(op, "sw", token)
    answer = {"spreadsheetId": "S", "updatedCells": 1}
    j.peers[SHEETS].script = [response(answer)]
    traffic = j.traffic()
    start = Barrier(2, timeout=15)

    def launch(rid):
        start.wait()
        j.run(rid, op + "@sw", *approval, token=token, status=(0, 1))

    with ThreadPoolExecutor(max_workers=2) as workers:
        list(workers.map(launch, (1, 2)))
    committed = compact(answer) + b"\n"
    completed = [rid for rid in (1, 2) if committed in j.results(rid).values()]
    winner, = completed
    assert j.reopen(winner, op + "@sw", *approval) == committed
    # Both contenders may complete TLS before the foreground claim. Only the
    # winner may write an authenticated HTTP request.
    peer = j.peers[SHEETS]
    after = j.traffic()
    assert all(after[host] == before for host, before in traffic.items() if host != SHEETS)
    assert 1 <= peer.connections - traffic[SHEETS][0] <= 2
    requests = peer.requests[traffic[SHEETS][1]:]
    assert [(r["method"], r["path"], r["body"]) for r in requests] == [
        ("PUT", "/v4/spreadsheets/S/values/A1?valueInputOption=RAW", b'{"majorDimension":"ROWS","values":[[7]]}'),
    ]



def lost_calendar_reply(j):
    op = "calendar.update"
    j.seed("cw", CALENDAR_WRITER)
    token = j.register("lost-calendar", native(op, "cw", calendar="primary", id="E", body='{"summary":"Planning"}'))
    approval = j.review(op, "cw", token)
    seen = []

    def accepted(request):
        seen.append(json.loads(request["body"])["summary"])
        return reply(close=True)

    j.peers[DRIVE].script = accepted
    traffic = j.traffic()
    j.run(1, op + "@cw", *approval, token=token, status=1)
    assert j.status(1)["terminal"]["cause"] == "ambiguous"
    assert not j.results(1)
    j.run(1, op + "@cw", *approval, status=1)
    j.run(2, op + "@cw", *approval, token=token, status=None)
    assert seen == ["Planning"]
    j.wire(DRIVE, traffic, [("PATCH", "/calendar/v3/calendars/primary/events/E", b'{"summary":"Planning"}')])



def sheet_publication_cuts(j):
    op = "sheets.values_update"
    j.seed("sw", SCOPES + "spreadsheets")
    token = j.register("cut-sheet", native(op, "sw", **{
        "spreadsheet-id": "S", "range": "A1", "value-input-option": "RAW", "values": "[[7]]",
    }))
    answer = {"spreadsheetId": "S", "updatedCells": 1}
    wire = ("PUT", "/v4/spreadsheets/S/values/A1?valueInputOption=RAW", b'{"majorDimension":"ROWS","values":[[7]]}')
    j.peers[SHEETS].script = [response(answer)]
    traffic = j.traffic()

    uncertain = j.review(op, "sw", token)
    j.run(1, op + "@sw", *uncertain, token=token, status=42, extra_env={"RH_CRASH_POINT": "after_result_sync"})
    j.run(1, op + "@sw", *uncertain, status=1)
    assert j.status(1)["terminal"]["cause"] == "ambiguous"
    j.run(91, op + "@sw", *uncertain, token=token, status=None)
    j.wire(SHEETS, traffic, [wire])

    settled = j.review(op, "sw", token)
    # The native result is the second completed receipt, after the literal entry.
    j.run(2, op + "@sw", *settled, token=token, status=42, extra_env={"RH_CRASH_POINT": "after_receipt_commit:2"})
    assert j.status(2)["terminal"]["cause"] == "succeeded"
    assert j.reopen(2, op + "@sw", *settled) == compact(answer) + b"\n"
    j.wire(SHEETS, traffic, [wire, wire])


def gmail_projection(j):
    op = "gmail.message_get"
    j.seed("mr", SCOPES + "gmail.readonly")
    token = j.register("gmail-projection", native(op, "mr", id="M"))
    projected = {"id": "M", "threadId": "T", "snippet": "Fixture"}
    j.peers[GMAIL].script = [response(projected | {"payload": {"body": {"data": "private"}}})]
    target = BASE + "messages/M?format=metadata&fields=id%2CthreadId%2Csnippet"
    traffic = j.traffic()
    j.run(1, op + "@mr", token=token)
    assert json.loads(j.reopen(1, op + "@mr")) == {"ok": True, "data": projected}
    j.wire(GMAIL, traffic, [("GET", target, b"")])
    traffic = j.traffic()
    j.peers[GMAIL].script = [response(projected | {"id": "Different"})]
    j.run(2, op + "@mr", token=token, status=1)
    assert not any(b'"ok":true' in result for result in j.results(2).values())
    j.wire(GMAIL, traffic, [("GET", target, b"")])


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("binary", type=Path)
    parser.add_argument("root", type=Path)
    args = parser.parse_args()
    root = args.root.resolve()
    root.mkdir(mode=0o700)
    pki = root / "pki"
    generate_pki(pki)
    from mailbox_journeys import cases as mailbox_cases

    cases = [(case.__name__, case) for case in (
        docs, sheets, sheet_file_reopen, drive, calendar, collect_digest, send, sheet_claim_race,
        lost_calendar_reply, sheet_publication_cuts, gmail_projection,
    )]
    cases.extend(mailbox_cases())
    for name, case in cases:
        with Journey(args.binary.resolve(), root / name, pki) as journey:
            case(journey)
        print(f"{name}: passed")


if __name__ == "__main__":
    main()
