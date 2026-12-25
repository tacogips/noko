"""Real process checks for the Gmail connector.

Usage: cli_check.py NOKO DRIVER SCRATCH MODE

NOKO is the shipping noko executable. DRIVER is the fixture executable built
with GMAIL_FIXTURE. Both come from the same mode. All data is synthetic. A
loopback server on an ephemeral numeric port plays the provider and logs every
request. Stores live under SCRATCH. No real account, credential or service is
involved.
"""
import base64
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qsl, urlsplit

TOKEN = "synthetic-bearer-token"
LIMIT = 1800  # seconds for one process; deadlines under test are the product's own
PREFIX = "/gmail/v1/users/me/"
FIELDS = "id,threadId,snippet"
LIST_FIELDS = "messages(id,threadId),nextPageToken"
PROFILE_MASK = "emailAddress,messagesTotal,threadsTotal,historyId"
LABELS_MASK = "labels(id,name,type,messageListVisibility,labelListVisibility,color(textColor,backgroundColor))"
THREAD_MASK = "id,historyId,snippet,messages(id,threadId,snippet)"
THREADS_MASK = "threads(id,snippet,historyId),nextPageToken,resultSizeEstimate"
# The detail mask of a collection. It names the part fields down to the nesting
# limit of six, asks one level further only for child presence, and never selects
# inline data, headers or addresses.
PART_FIELDS = "partId,filename,mimeType,body(attachmentId,size)"
DETAIL_MASK = ("id,threadId,snippet,payload(" + PART_FIELDS + (",parts(" + PART_FIELDS) * 6
               + ",parts(partId)" + ")" * 7)
DETAIL_QUERY = (("format", "full"), ("fields", DETAIL_MASK))
ATT_QUERY = (("fields", "size,data"),)
MAX_ATTACHMENT = 15_000_000
MAX_DETAIL = 1 << 20
MAX_REQUESTS = 4096
MAX_TOTAL = 64 * 1024 * 1024

NOTE = b"Invoice  number 7\n\ndue soon"
REPORT = b"Incident report for the contract"
FIRST, SECOND, THIRD = b"first", b"second", b"third"
EXACT = b"a" * MAX_ATTACHMENT


def envelope(raw, pad=True):
    data = base64.urlsafe_b64encode(raw).decode()
    if not pad:
        data = data.rstrip("=")
    return json.dumps({"size": len(raw), "data": data}, separators=(",", ":")).encode()


EXACT_ENVELOPE = envelope(EXACT)

THREADS = {"ma": "t1", "mb": "t1", "mc": "t2",
           "na": "t3", "nb": "t3", "nc": "t4",
           "ra": "t5", "rb": "t5", "rc": "t6",
           "be1": "t7", "bs1": "t7", "ex1": "t7", "li1": "t7", "ne1": "t8", "dk1": "t9", "stall": "t-stall"}
# Pages by query and token. None ends the scan.
PAGES = {
    "x": {"": (["ma", "mb"], "p2"), "p2": (["mb", "mc"], None)},
    "cycle": {"": ([], "c1"), "c1": ([], "c2"), "c2": ([], "c1")},
    "empty": {"": ([], "e2"), "e2": ([], None)},
    "boom": {"": (["ma"], "b2"), "b2": ("500", None)},
    # Nested parts. nb repeats under na's thread and both repeat one attachment id.
    "att": {"": (["na", "nb"], "a2"), "a2": (["nb", "nc"], None)},
    # The second page fails on its last message until the provider is fixed.
    "rollback": {"": (["ra"], "r2"), "r2": (["rb", "rc"], None)},
    "badenc": {"": (["be1"], None)},
    "badsize": {"": (["bs1"], None)},
    "excess": {"": (["ex1"], None)},
    "liar": {"": (["li1"], None)},
    "exact": {"": (["ne1"], None)},
    "hang": {"": (["stall"], None)},
    "dupkey": {"": (["dk1"], None)},
}


def part(part_id, name, mime, att=None, size=0, parts=None):
    body = {"size": size}
    if att:
        body["attachmentId"] = att
    out = {"partId": part_id, "mimeType": mime, "filename": name, "body": body}
    if parts:
        out["parts"] = parts
    return out


# Message detail parts. Containers carry no file and are not attachments.
DETAILS = {
    "na": [part("1", "note.txt", "text/plain", "att-note", len(NOTE)),
           part("2", "", "multipart/mixed", parts=[part("2.1", "again.txt", "text/plain", "att-note", len(NOTE)),
                                                   part("2.2", "pic.png", "image/png", "att-png", 7)]),
           part("3", "doc.pdf", "application/pdf", "att-pdf", 100),
           part("4", "inline.bin", "application/octet-stream", None, 9)],
    "nb": [part("1", "note.txt", "text/plain", "att-note", len(NOTE)),
           part("2", "huge.txt", "text/plain", "att-huge", MAX_ATTACHMENT + 1)],
    "nc": [part("1", "report.txt", "text/plain", "att-rep", len(REPORT))],
    "ra": [part("1", "r1.txt", "text/plain", "att-r1", len(FIRST))],
    "rb": [part("1", "r2.txt", "text/plain", "att-r2", len(SECOND))],
    "rc": [part("1", "r3.txt", "text/plain", "att-r3", len(THIRD))],
    "be1": [part("1", "bad.txt", "text/plain", "att-badenc", 3)],
    "bs1": [part("1", "lie.txt", "text/plain", "att-lie", 3)],
    "ex1": [part("1", "long.txt", "text/plain", "att-excess", 3)],
    "li1": [part("1", "liar.txt", "text/plain", "att-big", 100)],
    "ne1": [part("1", "exact.txt", "text/plain", "att-exact", MAX_ATTACHMENT)],
}
DETAIL_RAW = {"dk1": b'{"id":"dk1","id":"dk1","threadId":"t9","snippet":"s"}'}
THREAD_DOCS = {
    "thread-1": {"id": "thread-1", "historyId": "9", "messages": [
        {"id": "ma", "threadId": "thread-1", "labelIds": ["X"]}, {"id": "mb", "threadId": "thread-1"}]},
    "thread-foreign": {"id": "thread-foreign", "messages": [
        {"id": "ma", "threadId": "thread-foreign"}, {"id": "mb", "threadId": "other"}]},
    "thread-repeat": {"id": "thread-repeat", "messages": [
        {"id": "ma", "threadId": "thread-repeat"}, {"id": "ma", "threadId": "thread-repeat"}]},
    "thread-wrong": {"id": "other", "messages": [{"id": "ma", "threadId": "other"}]},
}
THREAD_RAW = {"thread-dupkey": b'{"id":"thread-dupkey","id":"thread-dupkey","messages":[{"id":"ma","threadId":"thread-dupkey"}]}'}
THREADS_PAGES = {
    "": {"threads": [{"id": "t1", "snippet": "drop"}, {"id": "t2"}], "nextPageToken": "tp1"},
    "tp1": {"threads": [{"id": "t3"}]},
    "same": {"threads": [{"id": "t1"}, {"id": "t1"}]},
    "empty": {"threads": [], "nextPageToken": ""},
}


def detail_doc(ident):
    return json.dumps({"id": ident, "threadId": THREADS[ident], "snippet": "synthetic " + ident,
                       "payload": {"partId": "", "mimeType": "multipart/mixed", "filename": "", "body": {"size": 0},
                                   "parts": DETAILS[ident]}}).encode()


class Provider(ThreadingHTTPServer):
    daemon_threads = True

    def __init__(self):
        super().__init__(("127.0.0.1", 0), Handler)
        self.log = []
        self.boom_fixed = False
        self.rc_fixed = False

    @property
    def port(self):
        return self.server_address[1]


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *args):
        pass

    def reply(self, status, body=b"", headers=None):
        # The bytes a reply carries are what the durable budget must charge.
        if self.server.log:
            self.server.log[-1]["sent"] = len(body)
        self.send_response(status)
        for key, value in (headers or {}).items():
            self.send_header(key, value)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        parts = urlsplit(self.path)
        query = parse_qsl(parts.query, keep_blank_values=True)
        self.server.log.append({"method": "GET", "path": parts.path, "query": query,
                                "auth": self.headers.get("Authorization")})
        if self.headers.get("Authorization") != "Bearer " + TOKEN:
            return self.reply(401, b"{}")
        pairs = dict(query)
        if parts.path == PREFIX + "profile":
            return self.profile(pairs)
        if parts.path == PREFIX + "labels":
            return self.labels(pairs)
        if parts.path == PREFIX + "threads":
            return self.threads(pairs)
        if parts.path.startswith(PREFIX + "threads/"):
            return self.thread(parts.path[len(PREFIX + "threads/"):], pairs)
        if parts.path.startswith(PREFIX + "messages/") and "/attachments/" in parts.path:
            message, _, att = parts.path[len(PREFIX + "messages/"):].partition("/attachments/")
            return self.attachment(message, att, pairs)
        if parts.path.startswith(PREFIX + "messages/"):
            return self.message(parts.path[len(PREFIX + "messages/"):], query)
        if parts.path == PREFIX + "messages":
            return self.listing(pairs)
        self.reply(404, b"{}")

    def profile(self, pairs):
        if pairs != {"fields": PROFILE_MASK}:
            return self.reply(400, b"{}")
        self.reply(200, json.dumps({"messagesTotal": 42, "threadsTotal": 7, "emailAddress": "nobody@example.invalid",
                                    "historyId": "1"}).encode())

    def labels(self, pairs):
        if pairs != {"fields": LABELS_MASK}:
            return self.reply(400, b"{}")
        self.reply(200, json.dumps({"labels": [{"id": "INBOX", "name": "INBOX", "type": "system"},
                                               {"id": "Label_1", "name": "Work", "color": {"x": 1}}]}).encode())

    def thread(self, ident, pairs):
        if pairs != {"format": "minimal", "fields": THREAD_MASK}:
            return self.reply(400, b"{}")
        if ident == "thread-unauth":
            return self.reply(401, b"{}")
        if ident in THREAD_RAW:
            return self.reply(200, THREAD_RAW[ident])
        if ident in THREAD_DOCS:
            return self.reply(200, json.dumps(THREAD_DOCS[ident]).encode())
        self.reply(404, b"{}")

    def threads(self, pairs):
        if pairs.get("fields") != THREADS_MASK or "maxResults" not in pairs:
            return self.reply(400, b"{}")
        page = THREADS_PAGES.get(pairs.get("pageToken", ""))
        if page is None:
            return self.reply(400, b"{}")
        self.reply(200, json.dumps(page).encode())

    def attachment(self, message, att, pairs):
        if pairs != {"fields": "size,data"}:
            return self.reply(400, b"{}")
        key = (message, att)
        bodies = {("na", "att-note"): lambda: envelope(NOTE), ("nb", "att-note"): lambda: envelope(NOTE),
                  # Thirty two bytes, so the data ends in padding.
                  ("nc", "att-rep"): lambda: envelope(REPORT),
                  ("ra", "att-r1"): lambda: envelope(FIRST, pad=False),
                  ("rb", "att-r2"): lambda: envelope(SECOND),
                  ("rc", "att-r3"): lambda: envelope(THIRD) if self.server.rc_fixed else b'{"size":5,"data":"dGhp+Q"}',
                  # A character outside the base64url alphabet.
                  ("be1", "att-badenc"): lambda: b'{"size":3,"data":"YW+j"}',
                  # The envelope disagrees with the size the message detail stated.
                  ("bs1", "att-lie"): lambda: b'{"size":4,"data":"YWJj"}',
                  # More data than the stated size.
                  ("ex1", "att-excess"): lambda: b'{"size":3,"data":"YWJjZGVm"}',
                  # A body far above the envelope cap of its stated size.
                  ("li1", "att-big"): lambda: json.dumps({"size": 100, "data": "A" * 2000}).encode(),
                  ("ne1", "att-exact"): lambda: EXACT_ENVELOPE,
                  ("ne1", "att-over"): lambda: b'{"size":15000001,"data":""}'}
        if key not in bodies:
            return self.reply(404, b"{}")
        self.reply(200, bodies[key]())

    def message(self, ident, query):
        pairs = dict(query)
        if pairs.get("format") == "full":
            # A collection reads details with the one fixed mask or nothing.
            if pairs.get("fields") != DETAIL_MASK:
                return self.reply(400, b"{}")
            if ident in DETAIL_RAW:
                return self.reply(200, DETAIL_RAW[ident])
            if ident in DETAILS:
                return self.reply(200, detail_doc(ident))

        def doc(i, thread=None, extra=True):
            body = {"id": i, "threadId": thread or THREADS.get(i, "thread-1"), "snippet": "synthetic " + i}
            if extra:
                body["payload"] = {"headers": [{"name": "X", "value": "must disappear"}]}
            return json.dumps(body).encode()
        if ident == "fixture-1":
            payload = {"id": "fixture-1", "threadId": "thread-1", "snippet": "synthetic",
                       "payload": {"extra": "must disappear"}}
            return self.reply(200, json.dumps(payload).encode())
        if ident == "wrongid":
            return self.reply(200, doc("other"))
        if ident == "unauth":
            return self.reply(401, b"{}")
        if ident == "forbidden":
            return self.reply(403, b"{}")
        if ident == "redirect":
            return self.reply(302, b"", {"Location": PREFIX + "messages/fixture-1"})
        if ident == "missing":
            return self.reply(200, json.dumps({"id": "missing", "threadId": "t"}).encode())
        if ident == "gzip":
            return self.reply(200, doc("gzip"), {"Content-Encoding": "gzip"})
        if ident in ("exact", "toobig"):
            base = json.dumps({"id": ident, "threadId": "t", "snippet": "s"}).encode()
            size = 65536 if ident == "exact" else 65537
            return self.reply(200, base + b" " * (size - len(base)))
        if ident == "stall":
            self.send_response(200)
            self.send_header("Content-Length", "100")
            self.send_header("Connection", "close")
            self.end_headers()
            self.wfile.flush()
            time.sleep(8)
            return
        if ident in THREADS:
            return self.reply(200, doc(ident))
        self.reply(404, b"{}")

    def listing(self, query):
        want = PREFIX
        q = query.get("q", "")
        token = query.get("pageToken", "")
        if q not in PAGES or token not in PAGES[q] or query.get("fields") != LIST_FIELDS:
            return self.reply(400, b"{}")
        ids, nxt = PAGES[q][token]
        if ids == "500" and not self.server.boom_fixed:
            return self.reply(500, b"{}")
        if ids == "500":
            ids, nxt = ["mc"], None
        body = {}
        if ids:
            body["messages"] = [{"id": i, "threadId": THREADS[i]} for i in ids]
        if nxt:
            body["nextPageToken"] = nxt
        self.reply(200, json.dumps(body).encode())


def process(argv, env, cwd, launch=subprocess.run):
    return launch(argv, capture_output=True, text=True, timeout=LIMIT, env=env, cwd=cwd)


def ship_process(noko, args, env, cwd, launch=subprocess.run):
    return process([noko, "gmail", *args], env, cwd, launch)


def fx_process(driver, port, root, args, opts, env, cwd, launch=subprocess.run):
    return process([driver, "--port", str(port), "--store", str(root), *opts, "--", *args], env, cwd, launch)


def limits_self_test():
    """Stubs both launches: their arguments and limits, and one launch per call."""
    seen = []

    def stub(argv, **options):
        seen.append((argv, options))

    ship_process("noko", ["profile"], {"K": "v"}, "dir", launch=stub)
    fx_process("driver", 7, "root", ["labels"], ["--opt"], {"K": "v"}, "dir", launch=stub)
    options = {"capture_output": True, "text": True, "timeout": 1800, "env": {"K": "v"}, "cwd": "dir"}
    want = [(["noko", "gmail", "profile"], options),
            (["driver", "--port", "7", "--store", "root", "--opt", "--", "labels"], options)]
    if seen != want:
        raise RuntimeError(f"process launches: {seen}")


def main():
    limits_self_test()
    noko, driver, scratch, mode = sys.argv[1], sys.argv[2], Path(sys.argv[3]), sys.argv[4]
    server = Provider()
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    counter = [0]

    def store():
        counter[0] += 1
        path = scratch / f"store{counter[0]}"
        path.mkdir(mode=0o700)
        return path

    def env():
        # Authority never comes from the environment. The child sees almost none.
        return {"PATH": "/usr/bin:/bin", "TMPDIR": str(scratch), "HOME": str(scratch)}

    def ship(*args, forged=None):
        server.log.clear()
        child = dict(env(), **(forged or {}))
        done = ship_process(noko, args, child, scratch)
        return done.returncode, done.stdout, done.stderr

    def fx(root, *args, opts=()):
        server.log.clear()
        done = fx_process(driver, server.port, root, args, opts, env(), scratch)
        return done.returncode, done.stdout, done.stderr

    def expect(cond, detail):
        if not cond:
            raise AssertionError(f"[{mode}] {detail}")

    def status_of(out):
        return json.loads(out).get("status")

    def paths():
        return [(r["path"], tuple(r["query"])) for r in server.log]

    def sent():
        return sum(r.get("sent", 0) for r in server.log)

    def db_rows(root, sql):
        db = sqlite3.connect(f"file:{root}/gmail.db?mode=ro", uri=True)
        try:
            return db.execute(sql).fetchall()
        finally:
            db.close()

    def db_state(root):
        """Visible rows, attachments and the head, as a reopened database shows them."""
        return (db_rows(root, "SELECT count(*) FROM rows")[0][0], db_rows(root, "SELECT count(*) FROM attachments")[0][0],
                db_rows(root, "SELECT gen,done,cursor FROM heads")[0])

    def budget(root):
        """Durable use: requests, bytes, references, open reservation requests and bytes."""
        return db_rows(root, "SELECT requests,bytes,refs,pend_requests,pend_bytes FROM budgets")[0]

    def db_write(root, sql):
        db = sqlite3.connect(f"{root}/gmail.db")
        db.execute(sql)
        db.commit()
        db.close()

    def list_query(token, q):
        pairs = [("maxResults", "25")]
        if token:
            pairs.append(("pageToken", token))
        return (PREFIX + "messages", tuple(pairs + [("q", q), ("fields", LIST_FIELDS)]))

    def att_get(message, att):
        return (PREFIX + f"messages/{message}/attachments/{att}", ATT_QUERY)

    def detail(message):
        return (PREFIX + f"messages/{message}", DETAIL_QUERY)

    # Shipping binary with an empty private HOME. Every read asks for a sign-in,
    # a digest finds no collection and nothing is created. The third value says
    # whether stderr holds the one explaining line; parser refusals print none.
    routes = [
        (["message", "get", "--account", "acct1", "--id", "fixture-1"], 3, "denied"),
        (["messages", "list", "--account", "acct1"], 3, "denied"),
        (["collect", "--account", "acct1", "--q", "x"], 3, "denied"),
        (["resume", "--account", "acct1", "--q", "x"], 3, "denied"),
        (["digest", "--account", "acct1", "--q", "x"], 2, "invalid"),
        # The ordinary refusal of the five reads without a transport and without a context.
        (["profile", "--account", "acct1"], 3, "denied"),
        (["labels", "--account", "acct1"], 3, "denied"),
        (["thread", "get", "--account", "acct1", "--id", "thread-1"], 3, "denied"),
        (["threads", "list", "--account", "acct1", "--first", "2"], 3, "denied"),
        (["attachment", "get", "--account", "acct1", "--message", "na", "--id", "att-note"], 3, "denied"),
        # The write words belong to the shipped command (noko-gmail-write.md):
        # alone they name no command, and a send needs --allow-send.
        (["send", "--account", "acct1"], 2, "missing"),
        (["draft"], 2, "missing"),
        (["send", "draft", "--id", "d1"], 3, "denied"),
        (["message", "get", "--account", "acct1", "--id", "../other"], 2, "invalid"),
        (["message", "get", "--account", "acct1", "--id", "a?fields=all"], 2, "invalid"),
        (["attachment", "get", "--account", "acct1", "--id", "att-note"], 2, "invalid"),
        (["thread", "get", "--account", "acct1"], 2, "invalid"),
        (["profile", "--account", "acct1", "--first", "3"], 2, "invalid"),
        # Forged fixture switches are not flags of the shipping command.
        (["--port", "1", "message", "get", "--account", "acct1", "--id", "fixture-1"], 2, "missing"),
        (["message", "get", "--account", "acct1", "--id", "fixture-1", "--port", "1"], 2, "invalid"),
        (["bogus"], 2, "missing"),
        ([], 2, "missing"),
    ]
    def one_line(err):
        return err.startswith("noko gmail: ") and err.count("\n") == 1 and err.endswith("\n")

    for args, code, status in routes:
        rc, out, err = ship(*args)
        explained = status == "denied" or args[:1] == ["digest"]
        expect(rc == code and status_of(out) == status, f"shipping {args} gave {rc} {out!r} {err!r}")
        expect(one_line(err) if explained else err == "", f"shipping {args} wrote {err!r}")
        expect(TOKEN not in out + err, "shipping output leaked the token")
    # Forged environment cannot supply a transport, a token or authority.
    forged = {"GMAIL_FIXTURE": "1", "GMAIL_PORT": str(server.port), "GMAIL_TOKEN": TOKEN, "GMAIL_STORE": str(scratch)}
    for args in (["message", "get", "--account", "acct1", "--id", "fixture-1"], ["profile", "--account", "acct1"],
                 ["collect", "--account", "acct1", "--q", "x"]):
        rc, out, err = ship(*args, forged=forged)
        expect(rc == 3 and status_of(out) == "denied" and one_line(err), f"forged environment {args} gave {rc} {out!r} {err!r}")
    expect(not server.log, "shipping binary reached the provider")
    expect(not any(scratch.glob("**/*.db")), "shipping binary created a database")

    # One authenticated GET with exactly two query pairs and no extra field.
    root = store()
    rc, out, err = fx(root, "message", "get", "--account", "acct1", "--id", "fixture-1")
    expect(rc == 0 and err == "", f"message get exit {rc} {err!r}")
    expect(out == '{"ok":true,"data":{"id":"fixture-1","threadId":"thread-1","snippet":"synthetic"}}\n', f"message get output {out!r}")
    expect(len(server.log) == 1, "message get must issue one request")
    expect(server.log[0]["path"] == PREFIX + "messages/fixture-1", "message get path")
    expect(server.log[0]["query"] == [("format", "metadata"), ("fields", FIELDS)], f"query pairs {server.log[0]['query']}")
    expect(server.log[0]["auth"] == "Bearer " + TOKEN, "authorization header")
    expect("must disappear" not in out and TOKEN not in out, "output leaked unselected or secret data")

    # Failure mapping, exactly one request each.
    for ident, code, status in [("wrongid", 5, "bad_response"), ("unauth", 5, "auth"), ("forbidden", 5, "auth"),
                                ("redirect", 5, "http"), ("missing", 0, None), ("gzip", 5, "bad_response"),
                                ("toobig", 5, "limit"), ("exact", 0, None), ("stall", 5, "timeout"), ("nonesuch", 5, "http")]:
        rc, out, err = fx(root, "message", "get", "--account", "acct1", "--id", ident)
        expect(rc == code, f"{ident} exit {rc} {out!r} {err!r}")
        if status:
            expect(status_of(out) == status, f"{ident} status {out!r}")
        expect(len(server.log) == 1, f"{ident} issued {len(server.log)} requests")
        expect(TOKEN not in out + err, f"{ident} leaked the token")
        if ident == "missing":
            expect(out == '{"ok":true,"data":{"id":"missing","threadId":"t","snippet":""}}\n', f"absent snippet {out!r}")

    # Admission refusals produce zero effects.
    for name, args, opts, code, status in [
        ("denied grant", ["message", "get", "--account", "acct1", "--id", "fixture-1"], ["--deny", "message_get"], 3, "denied"),
        ("expired", ["message", "get", "--account", "acct1", "--id", "fixture-1"], ["--now", "100", "--expires", "100"], 3, "denied"),
        ("other account", ["message", "get", "--account", "acct2", "--id", "fixture-1"], [], 3, "denied"),
        ("no store write", ["collect", "--account", "acct1", "--q", "x"], ["--no-store-write"], 3, "denied"),
        ("nested read denied", ["collect", "--account", "acct1", "--q", "x"], ["--deny", "messages_list"], 3, "denied"),
        ("nested detail denied", ["collect", "--account", "acct1", "--q", "x"], ["--deny", "message_get"], 3, "denied"),
        ("denied profile", ["profile", "--account", "acct1"], ["--deny", "profile"], 3, "denied"),
        ("denied labels", ["labels", "--account", "acct1"], ["--deny", "labels"], 3, "denied"),
        ("denied thread", ["thread", "get", "--account", "acct1", "--id", "thread-1"], ["--deny", "thread_get"], 3, "denied"),
        ("denied threads", ["threads", "list", "--account", "acct1"], ["--deny", "threads_list"], 3, "denied"),
        ("denied attachment", ["attachment", "get", "--account", "acct1", "--message", "na", "--id", "att-note"],
         ["--deny", "attachment_get"], 3, "denied"),
        ("expired profile", ["profile", "--account", "acct1"], ["--now", "100", "--expires", "100"], 3, "denied"),
        ("other account labels", ["labels", "--account", "acct2"], [], 3, "denied"),
        ("other account attachment", ["attachment", "get", "--account", "acct2", "--message", "na", "--id", "att-note"], [], 3, "denied"),
        ("invalid", ["message", "get", "--account", "acct1", "--id", "../other"], [], 2, "invalid"),
        ("invalid attachment id", ["attachment", "get", "--account", "acct1", "--message", "na", "--id", "a/b"], [], 2, "invalid"),
        ("invalid thread id", ["thread", "get", "--account", "acct1", "--id", "../x"], [], 2, "invalid"),
        ("writes denied", ["send", "--account", "acct1"], [], 3, "denied"),
        ("overprivileged oauth", ["message", "get", "--account", "acct1", "--id", "fixture-1"], ["--oauth", "overprivileged"], 3, "oauth"),
        ("expired oauth", ["message", "get", "--account", "acct1", "--id", "fixture-1"], ["--oauth", "expired"], 3, "oauth"),
        ("malformed oauth", ["message", "get", "--account", "acct1", "--id", "fixture-1"], ["--oauth", "malformed"], 5, "oauth"),
    ]:
        rc, out, err = fx(root, *args, opts=opts)
        expect(rc == code and status_of(out) == status, f"{name} gave {rc} {out!r}")
        expect(not server.log, f"{name} reached the provider")
    expect(not (root / "gmail.db").exists(), "a refusal created a database")

    # The five remaining reads. Each is one authenticated GET with its fixed mask,
    # a typed payload that drops every unselected field, and no database.
    def one_get(args, path, query, code=0):
        rc, out, err = fx(root, *args)
        expect(rc == code and err == "", f"{args} gave {rc} {out[:200]!r} {err!r}")
        expect(len(server.log) == 1, f"{args} issued {len(server.log)} requests")
        expect(server.log[0]["path"] == path, f"{args} path {server.log[0]['path']}")
        expect(server.log[0]["query"] == query, f"{args} query {server.log[0]['query']}")
        expect(server.log[0]["auth"] == "Bearer " + TOKEN, f"{args} authorization header")
        expect(TOKEN not in out + err, f"{args} leaked the token")
        return out

    out = one_get(["profile", "--account", "acct1"], PREFIX + "profile", [("fields", PROFILE_MASK)])
    expect(out == '{"ok":true,"data":{"emailAddress":"nobody@example.invalid","messagesTotal":42,"threadsTotal":7,"historyId":"1"}}\n',
           f"profile output {out!r}")
    out = one_get(["labels", "--account", "acct1"], PREFIX + "labels", [("fields", LABELS_MASK)])
    expect(json.loads(out) == {"ok": True, "data": {"labels": [{"id": "INBOX", "name": "INBOX", "type": "system"},
                                                              {"id": "Label_1", "name": "Work"}]}}, f"labels output {out!r}")
    out = one_get(["thread", "get", "--account", "acct1", "--id", "thread-1"], PREFIX + "threads/thread-1",
                  [("format", "minimal"), ("fields", THREAD_MASK)])
    expect(out == '{"ok":true,"data":{"id":"thread-1","historyId":"9","messages":[{"id":"ma","threadId":"thread-1"},{"id":"mb","threadId":"thread-1"}]}}\n',
           f"thread output {out!r}")
    expect("labelIds" not in out, "thread exported an unselected field")
    out = one_get(["threads", "list", "--account", "acct1", "--first", "2", "--q", "x"], PREFIX + "threads",
                  [("maxResults", "2"), ("q", "x"), ("fields", THREADS_MASK)])
    expect(out == '{"ok":true,"data":{"threads":[{"id":"t1","snippet":"drop"},{"id":"t2"}],"nextPageToken":"tp1"}}\n',
           f"threads output {out!r}")
    out = one_get(["threads", "list", "--account", "acct1", "--first", "2", "--q", "x", "--after", "tp1"], PREFIX + "threads",
                  [("maxResults", "2"), ("pageToken", "tp1"), ("q", "x"), ("fields", THREADS_MASK)])
    expect(out == '{"ok":true,"data":{"threads":[{"id":"t3"}]}}\n', f"last threads output {out!r}")
    out = one_get(["attachment", "get", "--account", "acct1", "--message", "na", "--id", "att-note"],
                  PREFIX + "messages/na/attachments/att-note", [("fields", "size,data")])
    expect(out == '{"ok":true,"data":{"messageId":"na","id":"att-note","size":%d}}\n' % len(NOTE), f"attachment output {out!r}")
    expect(base64.urlsafe_b64encode(NOTE).decode() not in out and "Invoice" not in out, "attachment bytes were exported")
    # Padded data and a stated size that ends in padding are accepted.
    out = one_get(["attachment", "get", "--account", "acct1", "--message", "nc", "--id", "att-rep"],
                  PREFIX + "messages/nc/attachments/att-rep", [("fields", "size,data")])
    expect(json.loads(out)["data"]["size"] == len(REPORT), f"padded attachment {out!r}")
    # The exact inspection cap is accepted through the real transport and decoder.
    out = one_get(["attachment", "get", "--account", "acct1", "--message", "ne1", "--id", "att-exact"],
                  PREFIX + "messages/ne1/attachments/att-exact", [("fields", "size,data")])
    expect(json.loads(out)["data"] == {"messageId": "ne1", "id": "att-exact", "size": MAX_ATTACHMENT}, f"exact attachment {out[:200]!r}")
    # Typed failures of the five reads, one request each and no payload.
    for args, status in [(["thread", "get", "--account", "acct1", "--id", "thread-foreign"], "bad_response"),
                         (["thread", "get", "--account", "acct1", "--id", "thread-repeat"], "bad_response"),
                         (["thread", "get", "--account", "acct1", "--id", "thread-wrong"], "bad_response"),
                         (["thread", "get", "--account", "acct1", "--id", "thread-dupkey"], "bad_response"),
                         (["thread", "get", "--account", "acct1", "--id", "thread-unauth"], "auth"),
                         (["thread", "get", "--account", "acct1", "--id", "thread-none"], "http"),
                         (["threads", "list", "--account", "acct1", "--after", "same"], "bad_response"),
                         (["threads", "list", "--account", "acct1", "--after", "empty"], "bad_response"),
                         (["attachment", "get", "--account", "acct1", "--message", "be1", "--id", "att-badenc"], "bad_response"),
                         (["attachment", "get", "--account", "acct1", "--message", "ne1", "--id", "att-over"], "limit"),
                         (["attachment", "get", "--account", "acct1", "--message", "na", "--id", "att-none"], "http")]:
        rc, out, err = fx(root, *args)
        expect(rc == 5 and status_of(out) == status and err == "", f"{args} gave {rc} {out!r} {err!r}")
        expect(out == '{"ok":false,"status":"%s"}\n' % status, f"{args} wrote a payload {out!r}")
        expect(len(server.log) == 1, f"{args} issued {len(server.log)} requests")
    expect(not (root / "gmail.db").exists(), "a read route created a database")

    # List mapping.
    rc, out, err = fx(root, "messages", "list", "--account", "acct1", "--q", "x", "--first", "2", "--after", "p2")
    expect(rc == 0, f"list exit {rc} {out!r}")
    expect(server.log[0]["query"] == [("maxResults", "2"), ("pageToken", "p2"), ("q", "x"), ("fields", LIST_FIELDS)],
           f"list query {server.log[0]['query']}")
    expect(json.loads(out)["data"]["messages"] == [{"id": "mb", "threadId": "t1"}, {"id": "mc", "threadId": "t2"}], "list result")
    expect("nextPageToken" not in json.loads(out)["data"], "last page has no token")

    # Collection over two pages with a shared thread and a repeated message.
    root = store()
    rc, out, err = fx(root, "collect", "--account", "acct1", "--q", "x")
    expect(rc == 0 and json.loads(out)["data"] == {"pages": 2, "messages": 3, "complete": True}, f"collect {rc} {out!r} {err!r}")
    expect(paths().count(detail("mb")) == 1, "mb fetched more than once")
    expect(len([p for p, _ in paths() if p.startswith(PREFIX + "messages/")]) == 3, "one fetch per distinct message")
    expect(len([p for p, _ in paths() if p == PREFIX + "messages"]) == 2, "two list pages")
    # The durable budget holds exactly what was dispatched and received.
    expect(budget(root) == (len(server.log), sent(), 4, 0, 0), f"budget {budget(root)} for {len(server.log)} requests and {sent()} bytes")
    rc, digest_full, err = fx(root, "digest", "--account", "acct1", "--q", "x")
    expect(rc == 0 and not server.log, f"digest {rc} {err!r} log {server.log}")
    expected_digest = {"ok": True, "data": {"threads": 2, "messages": 3, "complete": True, "items": [
        {"id": "ma", "threadId": "t1", "snippet": "synthetic ma"},
        {"id": "mb", "threadId": "t1", "snippet": "synthetic mb"},
        {"id": "mc", "threadId": "t2", "snippet": "synthetic mc"}]}}
    expect(json.loads(digest_full) == expected_digest, f"digest {digest_full!r}")
    db = sqlite3.connect(f"file:{root}/gmail.db?mode=ro", uri=True)
    rows = db.execute("SELECT count(*) FROM rows").fetchone()[0]
    head = db.execute("SELECT gen,done,cursor FROM heads").fetchone()
    db.close()
    expect(rows == 3 and head == (2, 1, ""), f"database state {rows} {head}")
    # A completed resume issues no request. A second collect over a head is invalid.
    rc, out, err = fx(root, "resume", "--account", "acct1", "--q", "x")
    expect(rc == 0 and not server.log, f"completed resume {rc} {out!r} log {server.log}")
    rc, out, err = fx(root, "collect", "--account", "acct1", "--q", "x")
    expect(rc == 2 and not server.log, f"second collect {rc} {out!r}")
    # Another account, query or page size finds no head and issues no request.
    for args in (["resume", "--account", "acct2", "--q", "x"], ["resume", "--account", "acct1", "--q", "y"],
                 ["resume", "--account", "acct1", "--q", "x", "--first", "5"], ["digest", "--account", "acct1", "--q", "y"]):
        rc, out, err = fx(root, *args)
        expect(rc in (2, 3) and not server.log, f"{args} gave {rc} {out!r}")

    # Interruption after one committed page, then a fresh process resumes.
    root = store()
    rc, out, err = fx(root, "collect", "--account", "acct1", "--q", "x", opts=["--stop-after", "1"])
    expect(rc == 6 and status_of(out) == "cancelled", f"cancelled collect {rc} {out!r}")
    expect(len([p for p, _ in paths() if p == PREFIX + "messages"]) == 1, "cancellation dispatched another page")
    first_use = budget(root)
    expect(first_use == (len(server.log), sent(), 2, 0, 0), f"budget after the first page {first_use}")
    rc, partial, err = fx(root, "digest", "--account", "acct1", "--q", "x")
    expect(json.loads(partial)["data"]["messages"] == 2 and json.loads(partial)["data"]["complete"] is False, f"partial {partial!r}")
    rc, out, err = fx(root, "resume", "--account", "acct1", "--q", "x")
    expect(rc == 0 and json.loads(out)["data"]["pages"] == 1, f"resume {rc} {out!r}")
    expect(paths() == [(PREFIX + "messages", (("maxResults", "25"), ("pageToken", "p2"), ("q", "x"), ("fields", LIST_FIELDS))),
                       detail("mc")],
           f"resume requests {paths()}")
    # A restart does not reset the budget. It adds to what the first run spent.
    expect(budget(root)[0] == first_use[0] + 2 and budget(root)[1] == first_use[1] + sent() and budget(root)[2] == 4,
           f"budget after resume {budget(root)} from {first_use}")
    rc, digest_resumed, err = fx(root, "digest", "--account", "acct1", "--q", "x")
    expect(digest_resumed == digest_full, "resumed digest differs from the uninterrupted one")

    # Durable request and byte ceilings survive the restart. The limit refuses
    # before any request leaves.
    for name, sql in (("requests", f"UPDATE budgets SET requests={MAX_REQUESTS}"),
                      ("bytes", f"UPDATE budgets SET bytes={MAX_TOTAL}")):
        root = store()
        rc, out, err = fx(root, "collect", "--account", "acct1", "--q", "x", opts=["--stop-after", "1"])
        expect(rc == 6, f"{name} setup {rc} {out!r}")
        db_write(root, sql)
        rc, out, err = fx(root, "resume", "--account", "acct1", "--q", "x")
        expect(rc == 5 and status_of(out) == "limit" and not server.log, f"{name} ceiling {rc} {out!r} log {server.log}")
        expect(db_state(root)[2] == (1, 0, "p2"), f"{name} ceiling moved the head {db_state(root)}")
    # A reservation that a crash left open is charged in full when the next run begins.
    root = store()
    rc, out, err = fx(root, "collect", "--account", "acct1", "--q", "x", opts=["--stop-after", "1"])
    before = budget(root)
    db_write(root, "UPDATE budgets SET pend_requests=1,pend_bytes=777")
    rc, out, err = fx(root, "resume", "--account", "acct1", "--q", "x")
    expect(rc == 0, f"recovery resume {rc} {out!r}")
    after = budget(root)
    expect(after == (before[0] + 1 + len(server.log), before[1] + 777 + sent(), before[2] + 2, 0, 0),
           f"recovered budget {after} from {before} with {len(server.log)} requests and {sent()} bytes")
    # A read that fails charges its whole reservation, so a timeout cannot be replayed for free.
    root = store()
    rc, out, err = fx(root, "collect", "--account", "acct1", "--q", "hang")
    expect(rc == 5 and status_of(out) == "timeout", f"hang {rc} {out!r}")
    expect(len(server.log) == 2, f"hang issued {len(server.log)} requests")
    expect(budget(root) == (2, server.log[0]["sent"] + MAX_DETAIL, 1, 0, 0), f"hang budget {budget(root)}")
    expect(db_state(root) == (0, 0, (0, 0, "")), f"hang state {db_state(root)}")

    # Expiry between pages stops before the next request and keeps the first page.
    root = store()
    rc, out, err = fx(root, "collect", "--account", "acct1", "--q", "x", opts=["--now", "10", "--expires", "14", "--step", "1"])
    expect(rc == 3 and status_of(out) == "denied", f"expiry between pages {rc} {out!r}")
    expect(len(server.log) == 4, f"requests before expiry {len(server.log)}")
    rc, partial, err = fx(root, "digest", "--account", "acct1", "--q", "x")
    expect(json.loads(partial)["data"]["messages"] == 2, "first page lost after expiry")

    # A cursor cycle is refused and earlier pages stay.
    root = store()
    rc, out, err = fx(root, "collect", "--account", "acct1", "--q", "cycle")
    expect(rc == 5 and status_of(out) == "cycle", f"cycle {rc} {out!r}")
    db = sqlite3.connect(f"file:{root}/gmail.db?mode=ro", uri=True)
    head = db.execute("SELECT gen,done,cursor FROM heads").fetchone()
    db.close()
    expect(head == (2, 0, "c2"), f"cycle head {head}")

    # A failing second page keeps the first. A fixed provider lets resume finish.
    root = store()
    rc, out, err = fx(root, "collect", "--account", "acct1", "--q", "boom")
    expect(rc == 5 and status_of(out) == "http", f"boom {rc} {out!r}")
    server.boom_fixed = True
    rc, out, err = fx(root, "resume", "--account", "acct1", "--q", "boom")
    expect(rc == 0 and json.loads(out)["data"]["messages"] == 2, f"boom resume {rc} {out!r}")

    # Empty intermediate and terminal pages count and finish.
    root = store()
    rc, out, err = fx(root, "collect", "--account", "acct1", "--q", "empty")
    expect(rc == 0 and json.loads(out)["data"] == {"pages": 2, "messages": 0, "complete": True}, f"empty {rc} {out!r}")

    # Nested parts. Two messages of one thread repeat one attachment id, a part
    # repeats an attachment inside its message, and only the downloadable text
    # parts are fetched, each once.
    root = store()
    rc, out, err = fx(root, "collect", "--account", "acct1", "--q", "att")
    expect(rc == 0 and json.loads(out)["data"] == {"pages": 2, "messages": 3, "complete": True}, f"attachment collect {rc} {out!r} {err!r}")
    expect(paths() == [list_query("", "att"), detail("na"), att_get("na", "att-note"), detail("nb"), att_get("nb", "att-note"),
                       list_query("a2", "att"), detail("nc"), att_get("nc", "att-rep")],
           f"attachment requests {paths()}")
    expect(budget(root) == (len(server.log), sent(), 4, 0, 0), f"attachment budget {budget(root)}")
    expect(db_state(root) == (3, 7, (2, 1, "")), f"attachment state {db_state(root)}")
    note = {"filename": "note.txt", "mimeType": "text/plain", "size": len(NOTE), "status": "extracted", "category": "billing",
            "preview": "Invoice number 7 due soon"}
    expected_attachments = {"ok": True, "data": {"threads": 2, "messages": 3, "complete": True, "items": [
        {"id": "na", "threadId": "t3", "snippet": "synthetic na"},
        {"id": "nb", "threadId": "t3", "snippet": "synthetic nb"},
        {"id": "nc", "threadId": "t4", "snippet": "synthetic nc"}], "attachments": [
        dict(note, messageId="na", partId="1", attachmentId="att-note"),
        {"messageId": "na", "partId": "2.2", "attachmentId": "att-png", "filename": "pic.png", "mimeType": "image/png", "size": 7,
         "status": "metadata_only"},
        {"messageId": "na", "partId": "3", "attachmentId": "att-pdf", "filename": "doc.pdf", "mimeType": "application/pdf",
         "size": 100, "status": "skipped_missing_gemini_key"},
        {"messageId": "na", "partId": "4", "filename": "inline.bin", "mimeType": "application/octet-stream", "size": 9,
         "status": "skipped_no_download"},
        dict(note, messageId="nb", partId="1", attachmentId="att-note"),
        {"messageId": "nb", "partId": "2", "attachmentId": "att-huge", "filename": "huge.txt", "mimeType": "text/plain",
         "size": MAX_ATTACHMENT + 1, "status": "skipped_too_large"},
        {"messageId": "nc", "partId": "1", "attachmentId": "att-rep", "filename": "report.txt", "mimeType": "text/plain",
         "size": len(REPORT), "status": "extracted", "category": "contract", "preview": "Incident report for the contract"}]}}
    rc, digest_att, err = fx(root, "digest", "--account", "acct1", "--q", "att")
    expect(rc == 0 and not server.log, f"attachment digest {rc} {err!r}")
    expect(json.loads(digest_att) == expected_attachments, f"attachment digest {digest_att!r}")
    expect(base64.urlsafe_b64encode(NOTE).decode() not in digest_att and TOKEN not in digest_att, "digest exported attachment bytes")
    # A reopened process and a completed resume read the same bytes and fetch nothing.
    rc, out, err = fx(root, "resume", "--account", "acct1", "--q", "att")
    expect(rc == 0 and not server.log, f"completed attachment resume {rc} {out!r}")
    rc, again, err = fx(root, "digest", "--account", "acct1", "--q", "att")
    expect(again == digest_att, "digest bytes changed across a restart")

    # The exact inspection cap through the real transport, and a part one byte over (att, nb) was skipped above.
    root = store()
    rc, out, err = fx(root, "collect", "--account", "acct1", "--q", "exact")
    expect(rc == 0 and json.loads(out)["data"] == {"pages": 1, "messages": 1, "complete": True}, f"exact cap {rc} {out[:200]!r} {err!r}")
    expect(paths() == [list_query("", "exact"), detail("ne1"), att_get("ne1", "att-exact")], f"exact cap requests {paths()}")
    expect(sent() > MAX_ATTACHMENT and budget(root) == (3, sent(), 1, 0, 0), f"exact cap budget {budget(root)} for {sent()} bytes")
    rc, out, err = fx(root, "digest", "--account", "acct1", "--q", "exact")
    exact_att = json.loads(out)["data"]["attachments"]
    expect(len(exact_att) == 1 and exact_att[0]["size"] == MAX_ATTACHMENT and exact_att[0]["status"] == "extracted"
           and exact_att[0]["preview"] == "a" * 2000 and exact_att[0]["category"] == "text_attachment", f"exact cap digest {out[:300]!r}")

    # Invalid sizes, encodings and keys fail the whole page. Nothing of the page lands.
    for query, status, requests in [("badenc", "bad_response", 3), ("badsize", "bad_response", 3), ("excess", "bad_response", 3),
                                    ("liar", "limit", 3), ("dupkey", "bad_response", 2)]:
        root = store()
        rc, out, err = fx(root, "collect", "--account", "acct1", "--q", query)
        expect(rc == 5 and status_of(out) == status and TOKEN not in out + err, f"{query} gave {rc} {out!r}")
        expect(len(server.log) == requests, f"{query} issued {len(server.log)} requests: {paths()}")
        expect(db_state(root) == (0, 0, (0, 0, "")), f"{query} left state {db_state(root)}")
        expect(budget(root)[0] == requests and budget(root)[3:] == (0, 0), f"{query} budget {budget(root)}")

    # A failing message rolls back its whole page and only that page. A fixed
    # provider lets resume finish with the same bytes as an uninterrupted run.
    root = store()
    rc, out, err = fx(root, "collect", "--account", "acct1", "--q", "rollback")
    expect(rc == 5 and status_of(out) == "bad_response", f"rollback {rc} {out!r}")
    expect(paths() == [list_query("", "rollback"), detail("ra"), att_get("ra", "att-r1"), list_query("r2", "rollback"),
                       detail("rb"), att_get("rb", "att-r2"), detail("rc"), att_get("rc", "att-r3")], f"rollback requests {paths()}")
    failed_requests, failed_bytes = len(server.log), sent()
    expect(db_state(root) == (1, 1, (1, 0, "r2")), f"rollback state {db_state(root)}")
    expect(db_rows(root, "SELECT message FROM attachments") == [("ra",)], "an attachment of the failed page landed")
    expect(budget(root) == (failed_requests, failed_bytes, 3, 0, 0), f"rollback budget {budget(root)}")
    server.rc_fixed = True
    rc, out, err = fx(root, "resume", "--account", "acct1", "--q", "rollback")
    expect(rc == 0 and json.loads(out)["data"] == {"pages": 1, "messages": 3, "complete": True}, f"rollback resume {rc} {out!r}")
    expect(paths() == [list_query("r2", "rollback"), detail("rb"), att_get("rb", "att-r2"), detail("rc"), att_get("rc", "att-r3")],
           f"rollback resume requests {paths()}")
    expect(db_state(root) == (3, 3, (2, 1, "")), f"resumed state {db_state(root)}")
    expect(db_rows(root, "SELECT tok FROM cursors") == [("r2",)], "consumed cursors")
    expect(budget(root) == (failed_requests + 5, failed_bytes + sent(), 5, 0, 0), f"resumed budget {budget(root)}")
    rc, digest_rolled, err = fx(root, "digest", "--account", "acct1", "--q", "rollback")
    fresh = store()
    rc, out, err = fx(fresh, "collect", "--account", "acct1", "--q", "rollback")
    expect(rc == 0, f"fresh rollback collect {rc} {out!r}")
    rc, digest_fresh, err = fx(fresh, "digest", "--account", "acct1", "--q", "rollback")
    expect(digest_rolled == digest_fresh and len(json.loads(digest_fresh)["data"]["attachments"]) == 3,
           "an interrupted and a fresh collection differ")

    # A corrupt head is refused before any request.
    root = store()
    fx(root, "collect", "--account", "acct1", "--q", "x", opts=["--stop-after", "1"])
    db = sqlite3.connect(f"{root}/gmail.db")
    db.execute("UPDATE heads SET bound='tampered'")
    db.commit()
    db.close()
    rc, out, err = fx(root, "resume", "--account", "acct1", "--q", "x")
    expect(rc == 5 and status_of(out) == "storage" and not server.log, f"corrupt resume {rc} {out!r} log {server.log}")
    # A corrupt attachment row is refused too, never skipped.
    root = store()
    fx(root, "collect", "--account", "acct1", "--q", "att")
    db_write(root, "UPDATE attachments SET status='bogus' WHERE message='na'")
    rc, out, err = fx(root, "digest", "--account", "acct1", "--q", "att")
    expect(rc == 5 and status_of(out) == "storage" and not server.log, f"corrupt attachment digest {rc} {out!r}")

    server.shutdown()
    print("gmail CLI checks ok", mode)


if __name__ == "__main__":
    try:
        main()
    except AssertionError as error:
        print(error, file=sys.stderr)
        sys.exit(1)
