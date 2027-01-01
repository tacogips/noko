"""Gate for the changes of `noko gdocs` (docs/migration/noko-gdocs-write.md,
section 9).

usage: write_check.py run <driver> <noko> <dir>
       write_check.py case <driver> <noko> <dir> <name>...
       write_check.py proofs <vectors> <dir>

Python plays Google and is the authority for what was sent. Expected values are
written by hand from section 5 of the design and the Rust reference at 3c7ee38.
`proofs` compares the table of upload_next with the one of the Lean model.
The harness is the one of the read slice (check.py).
"""
from collections import Counter
import hashlib
import os
from pathlib import Path
import signal
import socket
import subprocess
import sys

import check
from check import (APIS, BEARER0, BEARER1, BEARER2, DOCS, DRIVE, LOGIN, PROCESS_LIMIT, ROOT, SHEETS, UPLOAD, bearers, credit,
                   error_of, header, reply, require, same)
from evidence import equal  # noqa: E402  (vectors hold no secret)

P = "https://www.googleapis.com/auth/"
WRITER_SCOPES = [P + "documents", P + "spreadsheets", P + "drive.file"]
SAD = "?supportsAllDrives=true"
V = "/drive/v3"
S1 = "/v4/spreadsheets/s1"
RANGE, RANGE_ENCODED = "A 1!B2:C/3?x=1&y", "A%201%21B2%3AC%2F3%3Fx%3D1%26y"
FOLDER = b'{"name":"Box","parents":["root"],"mimeType":"application/vnd.google-apps.folder"}'
OK = b'{"ok":1}'
UNKNOWN = "Google may have made the change."
NOT_CREATED = "The file was not created."
UPLOAD_TARGET = "/upload/drive/v3/files?supportsAllDrives=true&uploadType=resumable"
CHUNK = 4 * 1024 * 1024
# Named here so that no line a traceback shows holds a secret.
SESSION = "canary-session"
SESSION_PATH = "/upload/session?id=canary-session-1"

# The files that the routes name, by their placeholder.
FILES = {
    "F_DOC": b'{"title":"x"}',
    "F_SHEETS": b'{\n  "requests" : [ { "addSheet" : {} } ]\n}',
    "F_VALUES": b'{"values":[[2]]}',
    "F_DATA": b'{"data":[]}',
    "F_RANGES": b'{"ranges":["A1"]}',
    "F_FILTERS": b'{"dataFilters":[]}',
}

SHEETS_REQUESTS = FILES["F_SHEETS"]  # sent with its white space inside, trimmed outside


F1 = ["--file-id", "f1"]
CF1 = ["--confirm-file-id", "f1"]
P1 = ["--permission-id", "p1", "--confirm-permission-id", "p1"]
C1 = ["--comment-id", "c1"]
R1 = ["--reply-id", "r1", "--confirm-reply-id", "r1"]
SS = ["--spreadsheet-id", "s1"]
RAW = ["--value-input-option", "RAW"]

# (words, options, host, method, target, body): all commands but the upload.
ROUTES = [
    ("document create", ["--title", "My"], DOCS, "POST", "/v1/documents", b'{"title":"My"}'),
    ("document batch-update", ["--document-id", "d1", "--text", "Hi"], DOCS, "POST", "/v1/documents/d1:batchUpdate",
     b'{"requests":[{"insertText":{"text":"Hi","endOfSegmentLocation":{}}}]}'),
    ("spreadsheet create", ["--title", "Q"], SHEETS, "POST", "/v4/spreadsheets", b'{"properties":{"title":"Q"}}'),
    ("spreadsheet batch-update", [*SS, "--confirm-spreadsheet-id", "s1", "--input-file", "F_SHEETS"], SHEETS, "POST",
     S1 + ":batchUpdate", SHEETS_REQUESTS),
    ("sheet copy-to", [*SS, "--sheet-id", "7", "--destination-spreadsheet-id", "s2"], SHEETS, "POST",
     S1 + "/sheets/7:copyTo", b'{"destinationSpreadsheetId":"s2"}'),
    ("values append", [*SS, "--range", RANGE, "--value-input-option", "USER_ENTERED", "--values", '[["a",1]]'], SHEETS,
     "POST", f"{S1}/values/{RANGE_ENCODED}:append?valueInputOption=USER_ENTERED",
     b'{"majorDimension":"ROWS","values":[["a",1]]}'),
    ("values update", [*SS, "--range", "A1", *RAW, "--input-file", "F_VALUES"], SHEETS, "PUT",
     S1 + "/values/A1?valueInputOption=RAW", b'{"values":[[2]]}'),
    ("values clear", [*SS, "--range", "A1", "--confirm-range", "A1"], SHEETS, "POST", S1 + "/values/A1:clear", b"{}"),
    ("values batch-update", [*SS, "--input-file", "F_DATA", *RAW], SHEETS, "POST", S1 + "/values:batchUpdate",
     b'{"valueInputOption":"RAW","data":[]}'),
    ("values batch-clear", [*SS, "--input-file", "F_RANGES", "--confirm-clear"], SHEETS, "POST",
     S1 + "/values:batchClear", b'{"ranges":["A1"]}'),
    ("values batch-clear-by-data-filter", [*SS, "--input-file", "F_FILTERS", "--confirm-clear"], SHEETS, "POST",
     S1 + "/values:batchClearByDataFilter", b'{"dataFilters":[]}'),
    ("values batch-update-by-data-filter", [*SS, "--input-file", "F_DATA", *RAW], SHEETS, "POST",
     S1 + "/values:batchUpdateByDataFilter", b'{"valueInputOption":"RAW","data":[]}'),
    ("folders create", ["--name", "Box", "--parent-id", "root"], DRIVE, "POST", V + "/files" + SAD, FOLDER),
    ("files copy", [*F1, *CF1, "--name", "n", "--parent-id", "p"], DRIVE, "POST", V + "/files/f1/copy" + SAD,
     b'{"name":"n","parents":["p"]}'),
    ("files rename", [*F1, *CF1, "--name", "n"], DRIVE, "PATCH", V + "/files/f1" + SAD, b'{"name":"n"}'),
    ("files move", [*F1, *CF1, "--add-parents", "a,b", "--remove-parents", "c"], DRIVE, "PATCH",
     V + "/files/f1?addParents=a%2Cb&removeParents=c&supportsAllDrives=true", b"{}"),
    ("files trash", [*F1, *CF1], DRIVE, "PATCH", V + "/files/f1" + SAD, b'{"trashed":true}'),
    ("files untrash", [*F1, *CF1], DRIVE, "PATCH", V + "/files/f1" + SAD, b'{"trashed":false}'),
    ("files delete", [*F1, *CF1, "--acknowledge-permanent-delete"], DRIVE, "DELETE", V + "/files/f1" + SAD, b""),
    ("permissions create", [*F1, "--type", "user", "--role", "writer", "--email", "a@b.test"], DRIVE, "POST",
     V + "/files/f1/permissions" + SAD, b'{"type":"user","role":"writer","emailAddress":"a@b.test"}'),
    ("permissions update", [*F1, *P1, "--role", "reader"], DRIVE, "PATCH", V + "/files/f1/permissions/p1" + SAD,
     b'{"role":"reader"}'),
    ("permissions delete", [*F1, *P1], DRIVE, "DELETE", V + "/files/f1/permissions/p1" + SAD, b""),
    ("comments create", [*F1, "--content", "C"], DRIVE, "POST", V + "/files/f1/comments?fields=%2A",
     b'{"content":"C"}'),
    ("comments update", [*F1, *C1, "--confirm-comment-id", "c1", "--content", "C"], DRIVE, "PATCH",
     V + "/files/f1/comments/c1?fields=%2A", b'{"content":"C"}'),
    ("comments delete", [*F1, *C1, "--confirm-comment-id", "c1"], DRIVE, "DELETE", V + "/files/f1/comments/c1", b""),
    ("replies create", [*F1, *C1, "--content", "ok", "--action", "resolve"], DRIVE, "POST",
     V + "/files/f1/comments/c1/replies?fields=%2A", b'{"content":"ok","action":"resolve"}'),
    ("replies update", [*F1, *C1, *R1, "--content", "C"], DRIVE, "PATCH",
     V + "/files/f1/comments/c1/replies/r1?fields=%2A", b'{"content":"C"}'),
    ("replies delete", [*F1, *C1, *R1], DRIVE, "DELETE", V + "/files/f1/comments/c1/replies/r1", b""),
    ("revisions update", [*F1, "--revision-id", "n1", "--confirm-revision-id", "n1", "--keep-forever", "--publish"],
     DRIVE, "PATCH", V + "/files/f1/revisions/n1", b'{"keepForever":true,"published":true}'),
]


def file_args(c, args):
    """args with each placeholder of FILES replaced by the path of its file."""
    out = []
    for word in args:
        if word in FILES:
            (c.dir / word).write_bytes(FILES[word])
            word = str(c.dir / word)
        out.append(word)
    return out


def command(c, words, options):
    return file_args(c, words.split() + options)


def changes(c):
    c.put(WRITER_SCOPES)
    same(len(ROUTES), 29, "routes")
    for words, options, host, method, target, body in ROUTES:
        before = {h: len(c.servers[h].requests) for h in APIS}
        out, err = c.gdocs(*command(c, words, options))
        same((out, err), (OK + b"\n", b""), words)
        same({h: len(c.servers[h].requests) - before[h] for h in APIS}, {h: int(h == host) for h in APIS},
              words + ": the one host")
        request = c.servers[host].requests[-1]
        same((request["method"], request["path"]), (method, target), words)
        same(request["body"], body.strip(), words + ": body")
        same(header(request, "authorization"), [BEARER0], words + ": bearer")
        same(header(request, "content-type"), [] if method == "DELETE" else ["application/json"], words + ": type")
        same(header(request, "accept"), ["application/json"], words + ": accept")
    c.answer(reply(204))
    out, _ = c.gdocs(*command(c, "files delete", [*F1, *CF1, "--acknowledge-permanent-delete"]))
    same(out, b"{}\n", "an empty answer")


def guards(c):
    c.put(WRITER_SCOPES)
    confirm = "A --confirm option must repeat the value that it confirms."
    rows = [
        (["spreadsheet", "batch-update", *SS, "--confirm-spreadsheet-id", "s2", "--input-file", "F_SHEETS"], 2,
         "INVALID_ARGUMENT", confirm),
        (["values", "clear", *SS, "--range", "A1", "--confirm-range", "A2"], 2, "INVALID_ARGUMENT", confirm),
        (["files", "trash", *F1, "--confirm-file-id", "f2"], 2, "INVALID_ARGUMENT", confirm),
        (["permissions", "delete", *F1, "--permission-id", "p1", "--confirm-permission-id", "p2"], 2,
         "INVALID_ARGUMENT", confirm),
        (["comments", "delete", *F1, *C1, "--confirm-comment-id", "c2"], 2, "INVALID_ARGUMENT", confirm),
        (["replies", "delete", *F1, *C1, "--reply-id", "r1", "--confirm-reply-id", "r2"], 2, "INVALID_ARGUMENT",
         confirm),
        (["revisions", "update", *F1, "--revision-id", "n1", "--confirm-revision-id", "n2", "--publish"], 2,
         "INVALID_ARGUMENT", confirm),
        (["files", "delete", *F1, *CF1], 2, "INVALID_ARGUMENT", "Bad arguments."),
        (["values", "batch-clear", *SS, "--input-file", "F_RANGES"], 2, "INVALID_ARGUMENT", "Bad arguments."),
        (["permissions", "create", *F1, "--type", "anyone", "--role", "reader"], 2, "INVALID_ARGUMENT",
         "needs --acknowledge-broad-access"),
        (["permissions", "create", *F1, "--type", "user", "--role", "owner", "--email", "a@b.test"], 2,
         "INVALID_ARGUMENT", "Bad arguments."),
        (["files", "replace-content", *F1], 5, "COMMAND_UNAVAILABLE", "replaces the content"),
        (["files", "rename", *F1, *CF1, "--name", "n", "--expected-modified-time", "t"], 5, "COMMAND_UNAVAILABLE",
         "Nothing was changed."),
        (["permissions", "update", *F1, *P1, "--role", "reader", "--expected-role", "writer"], 5,
         "COMMAND_UNAVAILABLE", "Nothing was changed."),
    ]
    for index, (args, code, name, text) in enumerate(rows):
        args = file_args(c, args)
        ran = c.observe(*args)
        if index == 0:
            sent = [(r["method"], r["path"]) for r in c.servers[SHEETS].requests]
            credit(ran[0] == code and c.connections() == 0,
                   {"guards/wrong-confirmation/sent": lambda: ran[:2] == (0, OK + b"\n")
                    and sent == [("POST", S1 + ":batchUpdate")]}, "a wrong confirmation sends nothing")
        c.refusal(args, ran, code, name, text)
    same(c.connections(), 0, "nothing was sent")


def bodies(c):
    c.put(WRITER_SCOPES)
    source = c.dir / "input.json"
    sheets = ["spreadsheet", "batch-update", *SS, "--confirm-spreadsheet-id", "s1", "--input-file", str(source)]
    update = ["values", "update", *SS, "--range", "A1", *RAW, "--input-file", str(source)]
    text = b'{ "requests" : [ { "addSheet" : { "properties" : { "title" : "\\u00e9" } } } ] }'
    source.write_bytes(b"\n" + text + b"\n")
    c.gdocs(*sheets)
    same(c.servers[SHEETS].requests[-1]["body"], text, "the bytes of the file")

    def counted(items):
        # The object, the list and each item are values; the key is not.
        return b'{"a":[' + b",".join([b"0"] * items) + b"]}"

    source.write_bytes(counted(16_382))
    c.gdocs(*update)
    same(c.servers[SHEETS].requests[-1]["body"], counted(16_382), "at the limit")

    connections = c.connections()
    for label, args, data, name in (
            ("unknown name", sheets, b'{"requests":[{"insertText":{}}]}', "INVALID_ARGUMENT"),
            ("two names", sheets, b'{"requests":[{"addSheet":{},"addChart":{}}]}', "INVALID_ARGUMENT"),
            ("values", update, counted(16_383), "INVALID_ARGUMENT"),
            ("size", update, b'{"a":"' + b"x" * (8 * 1024 * 1024 - 7) + b'"}', "INPUT_TOO_LARGE")):
        source.write_bytes(data)
        before = len(c.servers[SHEETS].requests)
        ran = c.observe(*args)
        if label == "unknown name":
            new = c.servers[SHEETS].requests[before:]
            credit(ran[0] == 2 and not new,
                   {"bodies/unknown-name/sent": lambda: ran[0] == 0 and [r["body"] for r in new] == [data]},
                   "an unknown request name sends nothing")
        c.refusal(args, ran, 2, name)
    link = c.dir / "link.json"
    link.symlink_to(source)
    pipe = c.dir / "pipe.json"
    os.mkfifo(pipe, 0o600)
    for path in (link, c.dir / "absent.json", c.dir, pipe):
        c.fails([*update[:-1], str(path)], 2, "INVALID_ARGUMENT")
    pipe.unlink()
    same(c.connections(), connections, "nothing was sent for a refused file")


# One command of each method.
METHODS = {
    "POST": ("folders create", ["--name", "Box", "--parent-id", "root"]),
    "PUT": ("values update", ["--spreadsheet-id", "s1", "--range", "A1", "--value-input-option", "RAW", "--json-values",
                              "[[1]]"]),
    "PATCH": ("files trash", ["--file-id", "f1", "--confirm-file-id", "f1"]),
    "DELETE": ("files delete", ["--file-id", "f1", "--confirm-file-id", "f1", "--acknowledge-permanent-delete"]),
}


def outcomes(c):
    c.put(WRITER_SCOPES)
    for method, (words, options) in METHODS.items():
        args = command(c, words, options)
        unclear = [
            ("302", reply(302, headers=[("Location", f"https://{DRIVE}/drive/v3/other")])),
            ("500", reply(500, b'{"error":{}}')),
            ("503", reply(503)),
            ("cut", reply(body=OK, cut_after=3)),
            ("closed", reply(close=True)),
            ("html", reply(body=b"<!doctype html>")),
        ]
        for label, answer in unclear:
            c.answer(answer)
            sent = len(c.requests())
            ran = c.observe(*args)
            new = c.requests()[sent:]
            if (method, label) == ("POST", "503"):
                credit(len(new) == 1, {"outcomes/POST-503/requests": lambda: ran[0] == 5
                                       and [(r["method"], r["body"]) for r in new] == [("POST", FOLDER)] * 2},
                       "one request")
            if (method, label) == ("POST", "302"):
                said = ran[0] == 5 and ran[1] == b""
                credit(said and error_of(ran[2])["code"] == "OUTCOME_UNKNOWN",
                       {"outcomes/POST-302/code": lambda: said and [r["method"] for r in new] == ["POST"]
                        and error_of(ran[2])["code"] == "PROVIDER_ERROR"}, "a redirected change may be made")
            c.refusal(args, ran, 5, "OUTCOME_UNKNOWN")
            same(len(new), 1, f"{method} {label}: one request")
        arrived = c.dir / f"arrived-{method}"

        def script(request, arrived=arrived):
            arrived.touch()
            return reply(silent=True)
        c.api = script
        sent = len(c.requests())
        out, err = c.gdocs(*args, code=5, cancel_file=str(arrived))
        error = error_of(err)
        same((out, error["code"]), (b"", "OUTCOME_UNKNOWN"), method + ": cancelled")
        same(len(c.requests()) - sent, 1, method + ": one request after a cancel")

    args = command(c, *METHODS["PATCH"])
    for status, code, name in ((400, 5, "PROVIDER_ERROR"), (403, 4, "ACCESS_DENIED"), (404, 5, "NOT_FOUND"),
                               (409, 3, "STALE_REMOTE_STATE"), (412, 3, "STALE_REMOTE_STATE"),
                               (429, 5, "RATE_LIMITED")):
        c.answer(reply(status, b'{"error":{"message":"canary-detail"}}'))
        sent = len(c.requests())
        c.fails(args, code, name)
        same(len(c.requests()) - sent, 1, f"{status}: one request")

    closed = socket.socket()
    closed.bind(("127.0.0.1", 0))
    port = closed.getsockname()[1]
    closed.close()
    grants = [{"host": DRIVE, "port": port}]
    out, err = c.gdocs(*args, code=5, grants=grants)
    same((out, error_of(err)["code"]), (b"", "TRANSPORT_FAILURE"), "a closed port")

    for body in (b'{"a":"canary-access-0"}', b'{"a":"canary\\u002daccess\\u002d0"}'):
        c.answer(reply(body=body))
        c.fails(args, 2, "REDACTION_FAILURE", "Google made the change.")


def renewed(c):
    c.put(WRITER_SCOPES)
    args = command(c, *METHODS["POST"])
    drive = c.servers[DRIVE]
    c.answer(reply(401), reply(body=OK))
    same(c.gdocs(*args)[0], OK + b"\n", "after one 401")
    same([r["body"] for r in drive.requests], [FOLDER, FOLDER], "the same bytes again")
    same(bearers(drive), [[BEARER0], [BEARER1]], "the renewed token")
    same(len(c.servers[check.OAUTH].requests), 1, "one refresh")

    c.answer(reply(401))
    sent, refreshed = len(drive.requests), len(c.servers[check.OAUTH].requests)
    c.fails(args, 4, "AUTH_REQUIRED", LOGIN)
    same((len(drive.requests) - sent, len(c.servers[check.OAUTH].requests) - refreshed), (2, 1),
          "two requests and one refresh")


def switched_sign_in(c):
    """A change that is refused while another sign-in takes the account is not
    sent again with it: neither a POST nor the part of an upload."""
    c.put(WRITER_SCOPES)
    drive = c.servers[DRIVE]

    def refused(request):
        check.another_sign_in(c, WRITER_SCOPES)
        return reply(401)

    c.api = refused
    c.fails(command(c, *METHODS["POST"]), 4, "AUTH_REQUIRED", "replaced")
    same(bearers(drive), [[BEARER0]], "one POST")

    c.put(WRITER_SCOPES)
    before = len(parts(c))
    c.api = lambda request: opened() if request["method"] == "POST" else refused(request)
    c.fails(upload_args(c, os.urandom(100)), 4, "AUTH_REQUIRED", "replaced")
    sent = parts(c, before)
    same([r["method"] for _, r in sent], ["POST", "PUT"], "one part")
    same([header(r, "authorization") for _, r in sent], [[BEARER0]] * 2, "the first sign-in only")
    same(len(c.servers[check.OAUTH].requests), 0, "no refresh of the other sign-in")


def session(host, number=1):
    return f"https://{host}/upload/session?id=canary-session-{number}"


def opened(host=DRIVE, number=1):
    return reply(200, headers=[("Location", session(host, number))])


def resume(last=None, headers=()):
    given = [] if last is None else [("Range", f"bytes=0-{last}")]
    return reply(308, headers=[*given, *headers])


def upload_args(c, data, extra=()):
    path = c.dir / "up.bin"
    path.write_bytes(data)
    return ["files", "upload", "--input", str(path), "--name", "r.pdf", "--parent-id", "root", "--mime-type",
            "application/pdf", *extra]


def parts(c, start=0):
    found = []
    for host in (DRIVE, UPLOAD):
        found += [(r["time"], host, r) for r in c.servers[host].requests]
    return [(host, r) for _, host, r in sorted(found, key=lambda x: x[0])][start:]


def part_ranges(c, sent):
    return [header(r, "content-range") for _, r in sent[1:]]


def drive_upload(c, continuation, *, fresh=False, no_expiry=False, swap=False, refuse=False, rejected=0,
                 partial=False, final=None, failure=None):
    clock = check.drive_clock(c, WRITER_SCOPES, no_expiry=no_expiry, refuse=refuse)
    data = b"abc"
    result = b'{"id":"new"}'
    answers = iter([reply(401)] * rejected)

    def script(request):
        if request["method"] == "POST":
            if not fresh and not partial:
                clock.touch()
            if swap:
                check.another_sign_in(c, WRITER_SCOPES)
            return opened()
        if partial and not clock.exists():
            clock.touch()
            return resume(0)
        return next(answers, final if final is not None else reply(body=result))

    c.api = script
    args = upload_args(c, data)
    ran = c.observe(*args, clock_file=str(clock))
    metadata = b'{"mimeType":"application/pdf","name":"r.pdf","parents":["root"]}'
    trace = [("POST", UPLOAD_TARGET, BEARER0, metadata)]
    ranges = []
    if partial:
        trace.append(("PUT", SESSION_PATH, BEARER0, data))
        ranges.append("bytes 0-2/3")
    for bearer in continuation:
        if bearer is None:
            trace.append(None)
        else:
            trace.append(("PUT", SESSION_PATH, bearer, b"bc" if partial else data))
            ranges.append("bytes 1-2/3" if partial else "bytes 0-2/3")
    start, *parts_sent = check.drive_trace(c, trace)
    same(header(start, "x-upload-content-length"), ["3"], "upload length")
    same(header(start, "x-upload-content-type"), ["application/octet-stream"], "upload content type")
    same(header(start, "content-type"), ["application/json; charset=UTF-8"], "upload metadata type")
    for part, byte_range in zip(parts_sent, ranges):
        same(header(part, "content-range"), [byte_range], "upload part range")
        same(header(part, "content-type"), [], "upload part has no content type")
    check.drive_result(c, args, ran, result + b"\n", failure)


def upload_fresh(c):
    drive_upload(c, [BEARER0], fresh=True)


def upload_no_expiry(c):
    drive_upload(c, [BEARER0], no_expiry=True)


def upload_due(c):
    drive_upload(c, [None, BEARER1])


def upload_due_after_308(c):
    drive_upload(c, [None, BEARER1], partial=True)


def upload_due_replaced(c):
    drive_upload(c, [], swap=True, failure=(4, "AUTH_REQUIRED", "replaced"))


def upload_due_refused(c):
    drive_upload(c, [None], refuse=True, failure=(4, "AUTH_REQUIRED", LOGIN))


def upload_due_401(c):
    drive_upload(c, [None, BEARER1, None, BEARER2], rejected=1)


def upload_due_two_401s(c):
    drive_upload(c, [None, BEARER1, None, BEARER2], rejected=2, failure=(4, "AUTH_REQUIRED", LOGIN))


def upload(c):
    c.put(WRITER_SCOPES)
    data = os.urandom(9 * 1024 * 1024)
    total = len(data)
    c.answer(opened(), resume(CHUNK - 1), resume(2 * CHUNK - 1), reply(body=b'{"id":"new"}'))
    out, err = c.gdocs(*upload_args(c, data, ["--max-bytes", str(total)]))
    same((out, err), (b'{"id":"new"}\n', b""), "the answer")
    sent = parts(c)
    same(len(sent), 4, "start and three parts")
    start = sent[0][1]
    same((start["method"], start["path"], start["body"]),
          ("POST", UPLOAD_TARGET, b'{"mimeType":"application/pdf","name":"r.pdf","parents":["root"]}'), "start")
    same(header(start, "x-upload-content-length"), [str(total)], "length")
    same(header(start, "x-upload-content-type"), ["application/octet-stream"], "content type")
    same(header(start, "content-type"), ["application/json; charset=UTF-8"], "metadata type")
    same(part_ranges(c, sent), [[f"bytes 0-{CHUNK - 1}/{total}"], [f"bytes {CHUNK}-{2 * CHUNK - 1}/{total}"],
                                 [f"bytes {2 * CHUNK}-{total - 1}/{total}"]], "ranges")
    for host, r in sent[1:]:
        same((host, r["method"], r["path"]), (DRIVE, "PUT", SESSION_PATH), "part")
        same(header(r, "content-type"), [], "a part has no type")
        same(header(r, "authorization"), [BEARER0], "bearer")
    same(hashlib.sha256(b"".join(r["body"] for _, r in sent[1:])).hexdigest(), hashlib.sha256(data).hexdigest(),
          "the joined parts")

    for size, host in ((1, UPLOAD), (CHUNK, DRIVE)):
        before = len(parts(c))
        data = os.urandom(size)
        c.answer(opened(host), reply(body=b'{"id":"one"}'))
        same(c.gdocs(*upload_args(c, data))[0], b'{"id":"one"}\n', f"{size} bytes")
        sent = parts(c, before)
        same(len(sent), 2, "one part")
        same(sent[1][0], host, "the host of the session")
        same(header(sent[1][1], "content-range"), [f"bytes 0-{size - 1}/{size}"], "range")
        same(sent[1][1]["body"], data, "bytes")


def upload_resumed(c):
    c.put(WRITER_SCOPES)
    data = os.urandom(100)
    moved = [("Location", session(UPLOAD, 2))]
    c.answer(opened(), resume(), resume(), resume(), resume(39), resume(39, moved), reply(401), reply(body=b'{"id":"r"}'))
    out, _ = c.gdocs(*upload_args(c, data))
    same(out, b'{"id":"r"}\n', "the answer")
    sent = parts(c)
    whole, rest = "bytes 0-99/100", "bytes 40-99/100"
    same(part_ranges(c, sent), [[whole]] * 4 + [[rest]] * 3, "ranges")
    same([host for host, _ in sent[1:]], [DRIVE] * 5 + [UPLOAD] * 2, "the moved session")
    same([r["body"] for _, r in sent[1:]], [data] * 4 + [data[40:]] * 3, "bytes")
    same(header(sent[-2][1], "authorization"), [BEARER0], "before the 401")
    same(header(sent[-1][1], "authorization"), [BEARER1], "after the 401")


def upload_refused(c):
    c.put(WRITER_SCOPES)
    small = os.urandom(100)
    large = os.urandom(CHUNK + 100)
    bad_range = resume(headers=[("Range", "bytes=0-x")])
    twice = resume(headers=[("Range", "bytes=0-1"), ("Range", "bytes=0-1")])
    evil = resume(headers=[("Location", "https://evil.example/x")])
    two = resume(headers=[("Location", session(DRIVE, 2)), ("Location", session(DRIVE, 3))])
    invalid = "PROVIDER_RESPONSE_INVALID"
    rows = [
        ("fourth stall", small, [opened(), resume()], invalid, 5, NOT_CREATED),
        ("step back", small, [opened(), resume(49), resume(9)], invalid, 3, NOT_CREATED),
        ("too many", small, [opened(), resume(100)], invalid, 2, NOT_CREATED),
        ("bad range", small, [opened(), bad_range], invalid, 2, NOT_CREATED),
        ("two ranges", small, [opened(), twice], invalid, 2, NOT_CREATED),
        ("bad location", small, [opened(), evil], invalid, 2, NOT_CREATED),
        ("two locations", small, [opened(), two], invalid, 2, NOT_CREATED),
        # Either order and casing: neither range nor address is chosen.
        *[(f"ranges {a} {first}", small, [opened(), resume(headers=[(a, f"bytes=0-{first}"), (b, f"bytes=0-{second}")])],
           invalid, 2, NOT_CREATED)
          for a, b in (("Range", "range"), ("RANGE", "Range")) for first, second in ((1, 99), (99, 1))],
        *[(f"opening {a} {n}", small, [reply(200, headers=[(a, session(DRIVE, n)), (b, session(DRIVE, 5 - n))])],
           invalid, 1, NOT_CREATED)
          for a, b in (("Location", "location"), ("LOCATION", "Location")) for n in (2, 3)],
        ("no location", small, [reply(200)], invalid, 1, NOT_CREATED),
        ("plain location", small, [reply(200, headers=[("Location", f"http://{DRIVE}/x")])], invalid, 1, NOT_CREATED),
        ("early 2xx", large, [opened(), reply(body=b'{"id":"x"}')], "OUTCOME_UNKNOWN", 2, UNKNOWN),
        ("all bytes", small, [opened(), resume(99)], "OUTCOME_UNKNOWN", 2, UNKNOWN),
        ("all bytes bad location", small, [opened(), resume(99, [("Location", "https://evil.example/x")])], "OUTCOME_UNKNOWN", 2, UNKNOWN),
        ("all bytes duplicate location", small, [opened(), resume(99, [("Location", session(DRIVE, 2)), ("Location", session(DRIVE, 3))])], "OUTCOME_UNKNOWN", 2, UNKNOWN),
        ("500 at start", small, [reply(500)], "PROVIDER_ERROR", 1, NOT_CREATED),
        ("500 in part 1", large, [opened(), reply(500)], "PROVIDER_ERROR", 2, NOT_CREATED),
        ("500 in the last", small, [opened(), reply(500)], "OUTCOME_UNKNOWN", 2, UNKNOWN),
    ]
    for label, data, actions, name, requests, text in rows:
        before, steps = len(c.requests()), len(parts(c))
        c.answer(*actions)
        args = upload_args(c, data)
        ran = c.observe(*args)
        new = len(c.requests()) - before
        # The start and each part, with the range that the part states.
        sent = [(r["method"], *header(r, "content-range")) for _, r in parts(c, steps)]
        said = ran[0] == 5 and ran[1] == b""
        if label == "fourth stall":
            whole = ("PUT", f"bytes 0-{len(data) - 1}/{len(data)}")
            credit(new == requests, {"upload_refused/fourth-stall/requests": lambda:
                                     said and sent == [("POST",), *[whole] * requests]},
                   "stalls before giving up")
        if label == "early 2xx":
            first = ("PUT", f"bytes 0-{CHUNK - 1}/{len(data)}")
            credit(said, {"upload_refused/early-2xx/done": lambda: ran[:2] == (0, b'{"id":"x"}\n')
                          and sent == [("POST",), first]},
                   "a 2xx before the last part")
        if label == "500 in the last":
            credit(said and error_of(ran[2])["code"] == name,
                   {"upload_refused/last-500/code": lambda: said
                    and sent == [("POST",), ("PUT", f"bytes 0-{len(data) - 1}/{len(data)}")]
                    and error_of(ran[2])["code"] == "PROVIDER_ERROR"}, "a lost last part may be stored")
        c.refusal(args, ran, 5, name, text)
        same(new, requests, label)

    arrived = c.dir / "arrived"

    def script(request):
        if request["method"] == "POST":
            return opened()
        arrived.touch()
        return reply(silent=True)
    c.api = script
    out, err = c.gdocs(*upload_args(c, large), code=130, cancel_file=str(arrived))
    error = error_of(err)
    same((out, error["code"]), (b"", "CANCELLED"), "cancelled in part 1")
    require(NOT_CREATED in error["message"], "cancelled: message")
    check.child_case(c, "upload_due_disconnect", drive_upload, [None, BEARER1], final=reply(close=True),
                     failure=(5, "OUTCOME_UNKNOWN", UNKNOWN))
    check.child_case(c, "upload_due_503", drive_upload, [None, BEARER1], final=reply(503),
                     failure=(5, "OUTCOME_UNKNOWN", UNKNOWN))


def upload_address_echo(c):
    """A session address in the answer of an upload is never printed, whether it
    is the first one or the one it moved to."""
    c.put(WRITER_SCOPES)
    data = os.urandom(100)
    moved = [("Location", session(UPLOAD, 2))]
    for url in (session(DRIVE), session(UPLOAD, 2)):
        for written in (url, url.replace("/", "\\/")):
            as_value = b'{"id":"r","uploadUrl":"' + written.encode() + b'"}'
            as_key = b'{"' + written.encode() + b'":"r"}'
            as_cursor = b'{"nextPageToken":"' + written.encode() + b'"}'
            for body in (as_value, as_key, as_cursor):
                before = len(c.requests())
                methods = Counter(r["method"] for r in c.requests())
                c.answer(opened(), resume(39, moved), reply(body=body))
                error = c.fails(upload_args(c, data), 2, "REDACTION_FAILURE", "Google made the change.")
                require(SESSION not in error["message"], "the session address was printed")
                same(len(c.requests()) - before, 3, "no extra part")
                same(Counter(r["method"] for r in c.requests()) - methods, Counter(POST=1, PUT=2), "methods")
    c.answer(opened(), resume(39, moved), reply(body=b'{"id":"r"}'))
    out, _ = c.gdocs(*upload_args(c, data))
    same(out, b'{"id":"r"}\n', "a clean moved upload")


def upload_input(c):
    c.put(WRITER_SCOPES)
    target = c.dir / "up.bin"
    target.write_bytes(b"x")
    link = c.dir / "link"
    link.symlink_to(target)
    folder = c.dir / "folder"
    folder.mkdir()
    pipe = c.dir / "pipe"
    os.mkfifo(pipe, 0o600)
    empty = c.dir / "empty"
    empty.write_bytes(b"")
    base = ["files", "upload", "--name", "n", "--parent-id", "root", "--mime-type", "text/plain", "--input"]
    for path in (empty, c.dir / "absent", link, folder, pipe):
        c.fails([*base, str(path)], 2, "INVALID_ARGUMENT")
    pipe.unlink()
    big = c.dir / "big"
    big.write_bytes(b"x" * 11)
    c.fails([*base, str(big), "--max-bytes", "10"], 2, "INPUT_TOO_LARGE", "--max-bytes")
    same(c.connections(), 0, "nothing was sent")


def sign_in(c):
    c.put(check.ALL_SCOPES)
    for args, access in ((["document", "create", "--title", "t"], "docs:writer"),
                         (["spreadsheet", "create", "--title", "t"], "sheets:writer"),
                         (["files", "trash", *F1, *CF1], "drive:writer")):
        c.fails(args, 4, "AUTH_REQUIRED", f"{LOGIN} --service {access}")
    same(c.connections(), 0, "nothing was sent")


def shipped(c):
    home = c.dir / "home"
    home.mkdir(mode=0o700)
    data = c.dir / "up.bin"
    data.write_bytes(b"x")

    def noko(*args, code=0):
        result = subprocess.run([str(c.run.noko), "gdocs", *args], cwd=c.dir, env=c.environment(home),
                                stdin=subprocess.DEVNULL, capture_output=True, timeout=PROCESS_LIMIT)
        c.output += result.stdout + result.stderr
        same(result.returncode, code, "exit of noko gdocs")
        return result.stdout, result.stderr

    commands = [(words, command(c, words, options)) for words, options, *_ in ROUTES]
    commands.append(("files upload", ["files", "upload", "--input", str(data), "--name", "n", "--parent-id", "root",
                                      "--mime-type", "text/plain"]))
    same(len(commands), 30, "commands")
    for words, args in commands:
        out, err = noko(*args, "--dry-run")
        same((out, err), (f'{{"command":"{words}","dryRun":true}}\n'.encode(), b""), words)
    check.unread_output(c, home, ["--help"])
    check.unread_output(c, home, ["files", "trash", "--file-id", "f1", "--confirm-file-id", "f1", "--dry-run"])
    same((c.connections(), list(home.iterdir())), (0, []), "no store and no connection")
    error = error_of(noko("files", "trash", "--file-id", "f1", "--confirm-file-id", "f2", code=2)[1])
    same(error["code"], "INVALID_ARGUMENT", "a mismatch")
    same(error_of(noko("files", "replace-content", code=5)[1])["code"], "COMMAND_UNAVAILABLE", "replace-content")
    out, err = noko("files", "trash", "--file-id", "f1", "--confirm-file-id", "f1", code=4)
    error = error_of(err)
    same((out, error["code"]), (b"", "AUTH_REQUIRED"), "no sign-in")
    require(LOGIN + " --service drive:writer" in error["message"], "the command")
    same(list(home.iterdir()), [], "HOME stayed empty")


CASES = [changes, guards, bodies, outcomes, renewed, switched_sign_in, upload, upload_resumed, upload_refused, upload_input, sign_in,
         shipped, upload_address_echo, upload_fresh, upload_no_expiry, upload_due, upload_due_after_308,
         upload_due_replaced, upload_due_refused, upload_due_401, upload_due_two_401s]


def _upload_model(directory: Path) -> bytes:
    source = ROOT / "odin/connectors/googledocs/proofs/Upload.lean"
    argv = [
        sys.executable, "-B", str(ROOT / "scripts/migration/formal.py"),
        "--stdout", "--seconds", str(PROCESS_LIMIT),
        "--reason", "Preserve Google Docs write_check proofs PROCESS_LIMIT for upload vector evaluation",
        "lean", "--run", str(source),
    ]
    with subprocess.Popen(argv, cwd=directory, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as child:
        try:
            stdout, stderr = child.communicate(timeout=PROCESS_LIMIT)
        except BaseException:
            # The wrapper handles SIGTERM and reaps Lean's process group.
            child.terminate()
            child.communicate()
            raise
        result = subprocess.CompletedProcess(argv, child.returncode, stdout, stderr)
        result.check_returncode()
        return result.stdout


def proofs(vectors: str, directory: str) -> None:
    directory = Path(directory).resolve()
    directory.mkdir(parents=True, mode=0o700)
    source = ROOT / "odin/connectors/googledocs/proofs/Upload.lean"
    text = source.read_text()
    for theorem in ("done_is_whole", "again_in_order", "again_counts", "parts_bounded", "no_gap"):
        require(f"theorem {theorem}" in text, f"the theorem {theorem} is missing")
    model = _upload_model(directory)
    real = subprocess.run([str(Path(vectors).resolve())], cwd=directory, check=True, capture_output=True,
                          timeout=PROCESS_LIMIT).stdout
    want = model.splitlines()
    got = real.splitlines()
    equal(len(want), 360, "rows of the model")
    equal(len(got), 360, "rows of the program")
    for row in range(360):
        equal(got[row], want[row], f"row {row}")
    equal(real, model, "the tables")
    print("360 vectors agree")


def main():
    check.self_test()
    if sys.argv[1:2] == ["proofs"]:
        if len(sys.argv) != 4:
            sys.exit(__doc__)

        def stop(number, _frame):
            raise SystemExit(128 + number)

        signal.signal(signal.SIGTERM, stop)
        signal.signal(signal.SIGHUP, stop)
        proofs(*sys.argv[2:])
        return
    driver, noko, directory, names = check.arguments(sys.argv[1:], __doc__)
    check.report(check.run_cases(driver, noko, directory, names, CASES), len(check.select(CASES, names)))


if __name__ == "__main__":
    main()
