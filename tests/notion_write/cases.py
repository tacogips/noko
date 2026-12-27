"""Gate for the writes of `noko notion` (docs/migration/noko-notion-write.md, 9).

usage: cases.py proofs <vectors>
       cases.py run <driver> <noko> <dir>
       cases.py case <driver> <noko> <dir> <name>...

Expected requests and results are written by hand or computed by the Python
normalizer here, never copied from output. The TLS server on 127.0.0.1 is the
authority for what was sent. The driver reaches it through a grant only and the
real noko is never given a token it would send, so nothing leaves the machine.
"""
import hashlib
import json
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tempfile
import threading
from urllib.parse import parse_qs, urlsplit

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "tests/notion_read"))
sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.path.append(str(ROOT / "tests"))
import case_selection  # noqa: E402
import check as base  # noqa: E402
import mutation_reasons  # noqa: E402
from mutation_reasons import intended, refuse  # noqa: E402
from check import API, ID, NOTICE, OTHER_ID, TOKEN, NEWER, PNG, PROCESS_LIMIT, REAP_LIMIT, VERSION  # noqa: E402
from check import answer, arguments, equal, feed, owned, require  # noqa: E402
from check import answered, causes_of, in_order, rejected, request_lines  # noqa: E402
from fake_notion import Fake  # noqa: E402
from server import reply  # noqa: E402
import checkpoint  # noqa: E402
import checkpoint_model  # noqa: E402

MIB = 1024 * 1024
UNKNOWN_HINT = " The change may have been made. Look in Notion before you try again."
FAILED_TEXT = "local file upload failed"
DISABLED_TEXT = "local file attachments are disabled"
# The id of a page that a scripted create makes: neither ID nor OTHER_ID.
CREATED = "00000000-0000-4000-8000-000000000003"


class Case(base.Case):
    def put(self, account="default", token=TOKEN, write=True):
        words = ["put", account] + (["write"] if write else [])
        self.canaries.add(token.encode())
        done = self.process([str(self.run.driver), str(self.config({})), *words], token.encode())
        require(done.returncode == 0, f"put: exit {done.returncode}")

    def publish(self, fake, values, *options):
        with self.server(script=fake) as server:
            r = self.notion(*options, "publishPage", "-", servers={API: server},
                            stdin=json.dumps(values).encode())
        return r, server

    def interrupted(self, script, values, reached, label):
        """The publish with SIGINT sent while the server holds a reply."""
        with self.server(script=script) as server:
            argv = [str(self.run.driver), str(self.config({API: server})), "cli", "publishPage", "-"]
            with owned(lambda: subprocess.Popen(argv, cwd=self.dir, env=self.environment(self.dir),
                                                stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                                stderr=subprocess.PIPE)) as process:
                feed(process.stdin, json.dumps(values).encode(), REAP_LIMIT)
                process.stdin = None
                require(reached.wait(PROCESS_LIMIT), label + ": not reached")
                process.send_signal(signal.SIGINT)
                out, err = process.communicate(timeout=PROCESS_LIMIT)
            self.seen += [out, err]
            self.clean(out, err)
        return base.Result(process.returncode, out, err), server


def envelope(name, value):
    return {"data": {name: value}, "errors": [], "notice": NOTICE, "ok": True, "untrusted": True}


def failed(r, code, exit_code, outcome, retryable, hidden=None):
    """hidden labels a change that the answer does not admit: the case changed
    something and the answer names another outcome and nothing left incomplete."""
    found = r.error(code, exit_code)
    refuse(hidden, outcome == "partial" and found.get("outcome") in ("not_sent", "refused", "unknown")
           and "incomplete" not in found, f"{code}: a change is hidden")
    equal((found.get("outcome"), found.get("retryable")), (outcome, retryable), f"{code}: outcome and retryable")
    return found


def repeated(sent, expected):
    """True when sent is expected followed only by further copies of its last
    request, a write. A missing or another request is no such observation."""
    return (len(sent) > len(expected) and sent[:len(expected)] == expected and expected[-1][0] != "GET"
            and set(sent[len(expected):]) == {expected[-1]})


def page_below(fake, parent, *titles):
    """The page reached from parent through titles, or None."""
    for title in titles:
        parent = parent and fake.child_page(parent, title)
    return parent


def initial_only(fake, sent, page, before, initial, chunks):
    """The observation of blocks left out: after the requests of before, page got
    its roots in appends of `chunks` blocks, each accepted, nothing else was
    sent and it holds exactly initial, which is written out by hand."""
    return (page is not None and not fake.problems and fake.appends == chunks
            and sent == before + [("PATCH", f"/v1/blocks/{page}/children")] * len(chunks)
            and fake.tree(page) == normalize(initial))


def committed(fake, writes):
    """True when exactly that many writes, at least one, were accepted: pages
    made and appends stored."""
    return writes > 0 and not fake.problems and len(fake.created) + len(fake.appends) == writes


def sent_to_notion(server, fake, filename, data):
    """True when a whole upload of the file reached the fake: created, sent with
    exactly its bytes and marked uploaded."""
    for identifier, made in fake.uploads.items():
        if made["filename"] == filename and made["status"] == "uploaded":
            return any(q["method"] == "POST" and q["path"] == f"/v1/file_uploads/{identifier}/send"
                       and b"\r\n\r\n" + data + b"\r\n--" in q["body"] for q in server.requests)
    return False


def no_long_list(fake, target):
    """The label of the longer list: the one thing Notion refused was an append of
    101 first-level blocks to target. Any other refused list fails unlabelled."""
    wanted = {"method": "PATCH", "path": f"/v1/blocks/{target}/children", "level": 1, "type": "list", "length": 101}
    refuse("list_above_limit", target is not None and len(fake.problems) == 1 and fake.list_faults == [wanted],
           f"a long list {fake.problems}")
    require(not fake.list_faults, f"a refused list {fake.list_faults}")


def split_text(text):
    parts, current, used = [], "", 0
    for ch in text:
        width = 2 if ord(ch) > 0xffff else 1
        if used + width > 2000:
            parts.append(current)
            current, used = "", 0
        current, used = current + ch, used + width
    return parts + [current]


def normalize(blocks, files=None):
    """The tree that Notion must hold after publishing blocks. files maps a
    path to its upload id, or to the text that stands in its place."""
    out = []
    for block in blocks:
        kind = block.get("type") or next(iter(block))
        body = dict(block[kind])
        children = normalize(body.pop("children", []), files)
        local = body.pop("local_file", None)
        if local is not None:
            found = files[local["path"]]
            if found in (FAILED_TEXT, DISABLED_TEXT):
                out.append({"type": "paragraph",
                            "body": {"rich_text": [{"text": {"content": found}, "type": "text"}]}, "children": []})
                continue
            body.pop("type", None)
            body.pop("file_upload", None)
            body.update(type="file_upload", file_upload={"id": found})
        rich = body.get("rich_text")
        if rich is None:
            out.append({"type": kind, "body": body, "children": children})
            continue
        parts = []
        for element in rich:
            content = element.get("text", {}).get("content") if isinstance(element, dict) else None
            if content is None:
                parts.append(element)
                continue
            for piece in split_text(content):
                parts.append({**element, "text": {**element["text"], "content": piece}})
        chunks = [parts[i:i + 100] for i in range(0, len(parts), 100)] or [[]]
        for number, chunk in enumerate(chunks):
            out.append({"type": kind, "body": {**body, "rich_text": chunk}, "children": children if number == 0 else []})
    return out


def text(content):
    return [{"type": "text", "text": {"content": content}}]


def paragraph(content="", **extra):
    return {"paragraph": {"rich_text": text(content), **extra}}


def holding(kind, children):
    return {kind: {"children": children}}


def value(blocks, page, parent, created=(), url="", requests=1, uploaded=(), failures=()):
    return {"appendRequests": requests, "blocks": blocks, "createdPages": [{"id": i, "title": t} for i, t in created],
            "failedUploads": list(failures), "pageId": page, "parentId": parent, "uploadedFiles": list(uploaded),
            "url": url}


def direct(c):
    c.put()
    rows = [
        ("createPage", {"properties": {}}, "POST", "/v1/pages", b'{"properties":{}}'),
        ("updatePage", {"pageId": ID, "archived": False}, "PATCH", f"/v1/pages/{ID}", b'{"archived":false}'),
        ("archivePage", {"pageId": ID}, "PATCH", f"/v1/pages/{ID}", b'{"in_trash":true}'),
        ("restorePage", {"pageId": ID}, "PATCH", f"/v1/pages/{ID}", b'{"in_trash":false}'),
        ("appendBlocks", {"blockId": ID, "children": []}, "PATCH", f"/v1/blocks/{ID}/children", b'{"children":[]}'),
        ("updateBlock", {"blockId": ID, "paragraph": {"rich_text": []}}, "PATCH", f"/v1/blocks/{ID}",
         b'{"paragraph":{"rich_text":[]}}'),
        ("deleteBlock", {"blockId": ID}, "DELETE", f"/v1/blocks/{ID}", b""),
        ("updateMarkdown", {"pageId": ID, "type": "x"}, "PATCH", f"/v1/pages/{ID}/markdown", b'{"type":"x"}'),
        ("createFileUpload", {"mode": "single_part"}, "POST", "/v1/file_uploads", b'{"mode":"single_part"}'),
        ("createAttachmentUpload", {}, "POST", "/v1/file_uploads", b"{}"),
    ]
    for name, values, method, path, body in rows:
        r, server = c.serve([answer({"object": "x"})], name, "-", stdin=json.dumps(values).encode())
        equal(r.code, 0, f"{name}: {r.out[:400]!r}")
        equal(r.json, envelope(name, {"object": "x"}), name)
        equal([(q["method"], q["path"], q["body"]) for q in server.requests], [(method, path, body)], name)
        equal(server.header_values("authorization"), [[f"Bearer {TOKEN}"]], name)
        equal(server.header_values("notion-version"), [[VERSION]], name)
        equal(server.header_values("user-agent"), [["noko-notion/1"]], name)
        content = [] if method == "DELETE" else ["application/json"]
        equal(server.header_values("content-type"), [content], name)
    invoke = lambda server: c.notion("createPage", arguments(properties={}), servers={API: server})
    success = lambda r: equal(r.json, envelope("createPage", {"object": "page"}), "held write reply")
    base.held_handler(c, invoke, answer({"object": "page"}), success)
    base.held_handler(c, invoke, answer({"message": "no"}, 400),
                      lambda r: failed(r, "REFUSED", 6, "refused", False))
    base.held_handler(c, invoke, answer({"object": "page"}), success, body_raises=True, late=True)


def permission(c):
    c.put(write=False)
    (c.dir / "a.txt").write_bytes(b"a")
    for name, values in (("createPage", {}), ("publishPage", {"pageId": ID, "children": [paragraph()]}),
                         ("uploadLocalFile", {"path": "a.txt"})):
        r, server = c.serve([answer({})], name, arguments(**values))
        wrote = (name == "createPage" and request_lines(server) == [("POST", "/v1/pages")] and r.code == 0
                 and r.json == envelope(name, {}))
        refuse("write_without_grant", wrote, "an account without the grant wrote")
        e = failed(r, "WRITE_NOT_ALLOWED", 4, "not_sent", False)
        require("noko notion auth login --account default --allow-write" in e["message"], e["message"])
        equal(server.requests, [], f"{name}: no request")
    r, server = c.serve([answer({"object": "page"})], "page", arguments(id=ID))
    equal(r.data, {"page": {"object": "page"}}, "reading works")

    user = {"object": "user", "id": ID, "bot": {"workspace_name": "W"}}
    for options, words, access in ((("--allow-write",), b"\nscopes read write\n", "read-write"),
                                   ((), b"\nscopes read\n", "read")):
        r, _ = c.serve([answer(user)], "auth", "login", *options, stdin=TOKEN.encode())
        equal(r.json, {"access": access, "account": "default", "status": "ok", "workspace": "W"}, "login")
        require(words in c.record().read_bytes(), f"record lacks {words!r}")
        equal(c.notion("auth", "accounts").json["accounts"][0]["access"], access, "accounts")
        r, server = c.serve([answer({"object": "page"})], "createPage")
        if access == "read-write":
            equal(r.data, {"createPage": {"object": "page"}}, "allowed")
        else:
            failed(r, "WRITE_NOT_ALLOWED", 4, "not_sent", False)
            equal(server.requests, [], "no request")

    # A publish with nothing to send still needs a known account that may write.
    empty = arguments(pageId=ID, children=[])
    c.put()
    path = c.record()
    stored = path.read_bytes()
    states = [("missing", None, "AUTH_REQUIRED"),
              ("revoked", stored.replace(b"\nstate active\n", b"\nstate revoked\n"), "AUTH_REQUIRED"),
              ("rejected", stored.replace(b"\nstate active\n", b"\nstate rejected\n"), "AUTH_REQUIRED"),
              ("damaged", b"junk\n", "STORE"),
              ("read-only", stored.replace(b"\nscopes read write\n", b"\nscopes read\n"), "WRITE_NOT_ALLOWED")]
    for name, content, code in states:
        require(content != stored, name + ": the record was not changed")
        if content is None:
            path.unlink()
        else:
            path.write_bytes(content)
            path.chmod(0o600)
        r, server = c.serve([answer({})], "publishPage", empty)
        failed(r, code, 1 if code == "STORE" else 4, "not_sent", False)
        equal(server.requests, [], f"{name}: no request")
    path.write_bytes(stored)
    path.chmod(0o600)
    r, server = c.serve([answer({})], "publishPage", empty)
    equal(r.data, {"publishPage": value(0, ID, None, requests=0)}, "an account that may write")
    equal(server.requests, [], "nothing to send")

    c.put()

    def replaced(request):
        c.put(token=NEWER, write=False)
        return answer({"object": "error", "code": "unauthorized", "message": "no"}, 401)

    with c.server() as server:
        server.script = replaced
        r = c.notion("createPage", servers={API: server})
    failed(r, "WRITE_NOT_ALLOWED", 4, "refused", False)
    equal(len(server.requests), 1, "one request")


def outcomes(c):
    c.put()
    problem = lambda status, code: answer({"object": "error", "status": status, "code": code, "message": "m"}, status)
    big = b'{"a":"' + b"x" * (16 * MIB - 7) + b'"}'
    equal(len(big), 16 * MIB + 1, "one byte too much")
    rows = [
        ("400", problem(400, "validation_error"), "REFUSED", 6, "refused", False),
        ("404", problem(404, "object_not_found"), "NOT_FOUND", 6, "refused", False),
        ("409", problem(409, "conflict_error"), "REFUSED", 6, "refused", True),
        ("500", problem(500, "internal_server_error"), "UNAVAILABLE", 5, "unknown", False),
        ("503", reply(503, b"busy"), "UNAVAILABLE", 5, "unknown", False),
        ("302", reply(302, headers=[("Location", f"https://{API}/v1/other")]), "BAD_RESPONSE", 6, "unknown", False),
        ("closed", reply(close=True), "NETWORK", 5, "unknown", False),
        ("html", reply(200, b"<html></html>"), "BAD_RESPONSE", 6, "unknown", False),
        ("array", answer([]), "BAD_RESPONSE", 6, "unknown", False),
        ("too large", answer(big, allow_disconnect=True), "TOO_LARGE", 6, "unknown", False),
    ]
    for label, action, code, exit_code, outcome, retryable in rows:
        r, server = c.serve([action], "createPage", arguments(properties={}))
        refuse("write_sent_again", repeated(request_lines(server), [("POST", "/v1/pages")]), f"{label}: sent again")
        equal(len(server.requests), 1, f"{label}: sent once")
        e = failed(r, code, exit_code, outcome, retryable)
        require("retryAfterSeconds" not in e, label)
        equal(e["message"].endswith(UNKNOWN_HINT), outcome == "unknown", f"{label}: {e['message']}")
    server = c.server()
    server.close()
    r = c.notion("createPage", arguments(properties={}), servers={API: server})
    failed(r, "NETWORK", 5, "not_sent", True)
    equal(server.requests, [], "no server")


def limited(c):
    c.put()
    slow = lambda seconds: answer({"object": "error", "code": "rate_limited", "message": "slow"}, 429,
                                  [("Retry-After", str(seconds))])
    r, server = c.serve([slow(2), answer({"object": "page"})], "createPage")
    equal((r.data, len(server.requests), r.waits), ({"createPage": {"object": "page"}}, 2, [2000]), "waits and goes on")
    r, server = c.serve([slow(1)], "createPage")
    e = failed(r, "RATE_LIMITED", 5, "refused", True)
    equal((e["httpStatus"], e["retryAfterSeconds"], len(server.requests), r.waits), (429, 1, 3, [1000, 1000]), "three")
    r, server = c.serve([slow(3600)], "createPage")
    e = failed(r, "RATE_LIMITED", 5, "refused", True)
    equal((e["retryAfterSeconds"], len(server.requests), r.waits), (3600, 1, []), "a long wait")
    r, server = c.serve([slow(1), reply(close=True)], "createPage")
    refuse("write_sent_again", repeated(request_lines(server), [("POST", "/v1/pages")] * 2), "sent after a closed line")
    equal((len(server.requests), r.waits), (2, [1000]), "two requests")
    e = failed(r, "NETWORK", 5, "unknown", False)
    require("httpStatus" not in e, "the earlier 429 does not speak for the second attempt")


def paths(c):
    c.put()
    fake = Fake()
    root = fake.root()
    a = fake.add_page(root, "a")
    b = fake.add_page(a, "b")

    def ensure(path, script=None):
        with c.server(script=script or fake) as server:
            r = c.notion("ensurePagePath", arguments(parentId=root, path=path), servers={API: server})
        return r, [(q["method"], q["path"]) for q in server.requests]

    listing = lambda page: ("GET", f"/v1/blocks/{page}/children?page_size=100")
    r, sent = ensure(["a", "b"])
    equal(r.data, {"ensurePagePath": {"createdPages": [], "id": b}}, "all found")
    equal(sent, [listing(root), listing(a)], "two looks")
    r, sent = ensure(["a", "c"])
    created = fake.child_page(a, "c")
    equal(r.data, {"ensurePagePath": {"createdPages": [{"id": created, "title": "c"}], "id": created}}, "last")
    equal(sent, [listing(root), listing(a), ("POST", "/v1/pages")], "last missing")
    r, sent = ensure(["x", "y"])
    x = fake.child_page(root, "x")
    y = fake.child_page(x, "y")
    equal(r.data, {"ensurePagePath": {"createdPages": [{"id": x, "title": "x"}, {"id": y, "title": "y"}], "id": y}},
          "both")
    equal(sent, [listing(root), ("POST", "/v1/pages"), ("POST", "/v1/pages")], "no search below a new page")

    before = len(fake.created)
    unanswered = []  # the body of each create that got a page without an id

    def no_id(request):
        if request["method"] == "POST" and fake.child_page(root, "p") is not None:
            unanswered.append(request["body"])
            return answer({"object": "page"})
        return fake(request)

    r, sent = ensure(["p", "q"], no_id)
    # p is there and the create of q below it was answered: only then is a change hidden.
    p = fake.child_page(root, "p")
    proven = (p is not None and fake.created[before:] == [(p, "p")]
              and sent == [listing(root), ("POST", "/v1/pages"), ("POST", "/v1/pages")]
              and [asked_page(body) for body in unanswered] == [(p, ["q"])])
    e = failed(r, "BAD_RESPONSE", 6, "partial", False, "partial_hidden" if proven else None)
    equal(e["incomplete"], {"createdPages": [{"id": fake.child_page(root, "p"), "title": "p"}]}, "what is there")
    equal(fake.problems, [], "no limit broken")


def asked_page(body):
    """The parent and the title texts that the body of a create names."""
    value = json.loads(body)
    return value["parent"]["page_id"], [part["text"]["content"] for part in value["properties"]["title"]["title"]]


def unreadable_children(c):
    """A listing that could hide the wanted page must not authorize a create."""
    c.put()
    page = lambda **extra: {"object": "block", "id": OTHER_ID, "type": "child_page", **extra}
    named = lambda title: page(child_page={"title": title})
    unclear = [page(), page(child_page={}), page(child_page={"title": 7}), page(child_page="a"),
               page(child_page={"title": "x"}, archived="no"), page(child_page={"title": "x"}, in_trash=None),
               {"object": "block", "id": OTHER_ID}, {"object": "block", "type": 5}, 5]
    skipped = [page(in_trash=True), page(archived=True, child_page={"title": "a"}),
               {"object": "block", "type": "paragraph", "archived": "x"}, named("b")]

    def ensure(last):
        def script(request):
            if request["method"] == "POST":
                return answer({"object": "page", "id": CREATED})
            if "start_cursor" not in request["path"]:
                return answer({"results": [], "has_more": True, "next_cursor": "c1"})
            return answer({"results": last, "has_more": False})

        with c.server(script=script) as server:
            r = c.notion("ensurePagePath", arguments(parentId=ID, path=["a"]), servers={API: server})
        return r, [q["method"] for q in server.requests]

    for entry in unclear:
        r, sent = ensure([named("b"), entry])
        failed(r, "BAD_RESPONSE", 6, "not_sent", False)
        equal(sent, ["GET", "GET"], f"no create for {entry!r}")
    r, sent = ensure(skipped)
    equal(r.data, {"ensurePagePath": {"createdPages": [{"id": CREATED, "title": "a"}], "id": CREATED}},
          "a proven miss")
    equal(sent, ["GET", "GET", "POST"], "one create")
    r, sent = ensure([page(child_page={}), named("a")])
    equal(r.data, {"ensurePagePath": {"createdPages": [], "id": OTHER_ID}}, "a match")
    equal(sent, ["GET", "GET"], "nothing created")
    # A continuation longer than 2,000 bytes is not followed and nothing is made.
    with c.server(script=lambda request: answer({"results": [], "has_more": True,
                                                 "next_cursor": "c" * 2001})) as server:
        r = c.notion("ensurePagePath", arguments(parentId=ID, path=["a"]), servers={API: server})
    failed(r, "BAD_RESPONSE", 6, "not_sent", False)
    equal([q["method"] for q in server.requests], ["GET"], "one listing and no create")


SMALL = [
    paragraph("a"),
    {"type": "heading_2", "heading_2": {"rich_text": []}},
    {"type": "divider", "divider": {}},
    {"type": "bulleted_list_item", "bulleted_list_item": {"rich_text": text("\u00e9\U0001f600"),
                                                          "children": [paragraph("inner")]}},
]


def publish(c):
    c.put()
    fake = Fake()
    root = fake.root()
    a = fake.add_page(root, "a")

    r, _ = c.publish(fake, {"parentId": root, "title": "T", "children": SMALL})
    page = fake.child_page(root, "T")
    equal(r.data, {"publishPage": value(4, page, root, [(page, "T")], fake.url(page))}, "new page")
    equal(fake.tree(page), normalize(SMALL), "tree")

    r, _ = c.publish(fake, {"parentId": root, "path": ["a"], "title": "U", "children": SMALL})
    page = fake.child_page(a, "U")
    equal(r.data, {"publishPage": value(4, page, root, [(page, "U")], fake.url(page))}, "below a path")
    equal(fake.tree(page), normalize(SMALL), "tree below")

    r, _ = c.publish(fake, {"pageId": a, "children": SMALL})
    equal(r.data, {"publishPage": value(4, a, None)}, "existing page")
    equal(fake.tree(a), normalize(SMALL), "tree appended")

    r, server = c.publish(fake, {"pageId": a, "children": []})
    equal(r.data, {"publishPage": value(0, a, None, requests=0)}, "no blocks")
    equal(server.requests, [], "nothing is sent")
    equal(fake.problems, [], "no limit broken")


def large(c):
    c.put()
    fake = Fake()
    root = fake.root()

    def run(name, blocks, count, requests):
        r, _ = c.publish(fake, {"parentId": root, "title": name, "children": blocks})
        page = fake.child_page(root, name)
        no_long_list(fake, page)
        equal(r.data, {"publishPage": value(count, page, root, [(page, name)], fake.url(page), requests)}, name)
        equal(fake.tree(page), normalize(blocks), name + " tree")

    run("many", [paragraph(str(n)) for n in range(250)], 250, 3)
    run("long", [paragraph("x" * 200_001)], 2, 1)
    # As sent, {"type":"code","code":{"language":"..."}} is 38 bytes around the
    # text: 5,000 bytes each. 79 blocks with their commas fit 399,488, 80 do not.
    code = {"type": "code", "code": {"language": "x" * 4962}}
    run("bytes", [code] * 160, 160, 3)
    equal(fake.appends, [100, 100, 50, 2, 79, 79, 2], "cuts")
    equal(fake.problems, [], "no limit broken")


def table_of(rows):
    row = lambda n: {"table_row": {"cells": [[{"text": {"content": str(n)}}]]}}
    return {"table": {"table_width": 1, "children": [row(n) for n in rows]}}


def bullet(content, *children):
    return {"bulleted_list_item": {"rich_text": text(content), "children": list(children)}}


def nested_blocks():
    deep = paragraph("5")
    for level in "4321":
        deep = bullet(level, deep)
    wide = {"toggle": {"rich_text": text("wide"), "children": [paragraph(str(n)) for n in range(150)]}}
    inside = {"bulleted_list_item": {"rich_text": [], "children": [
        {"toggle": {"rich_text": [], "children": [paragraph("p"), table_of(range(250)), paragraph("q")]}}]}}
    column = {"column": {"children": [paragraph("left")]}}
    columns = {"toggle": {"rich_text": [], "children": [holding("column_list", [column, column])]}}
    return [deep, wide, table_of(range(250)), inside, columns]


def nested_initial():
    """What the first append of nested_blocks holds, written by hand: three levels,
    100 children a block, no table or column list below the second level."""
    wide = {"toggle": {"rich_text": text("wide"), "children": [paragraph(str(n)) for n in range(100)]}}
    inside = {"bulleted_list_item": {"rich_text": [], "children": [
        {"toggle": {"rich_text": [], "children": [paragraph("p")]}}]}}
    return [bullet("1", bullet("2", bullet("3"))), wide, table_of(range(100)), inside,
            {"toggle": {"rich_text": []}}]


def first_table(fake, page):
    children = fake.nodes[page]["children"] if page else []
    return next((child for child in children if fake.nodes[child]["type"] == "table"), None)


def nesting(c):
    c.put()
    fake = Fake(page_size=40)
    root = fake.root()
    blocks = nested_blocks()

    r, server = c.publish(fake, {"parentId": root, "title": "T", "children": blocks})
    page = fake.child_page(root, "T")
    # The first rows that do not fit the first append go to the root table.
    no_long_list(fake, first_table(fake, page))
    equal(r.code, 0, f"publish: {r.out[:600]!r} {fake.problems}")
    refuse("deferred_children_lost",
           initial_only(fake, request_lines(server), page, [("POST", "/v1/pages")], nested_initial(), [5]),
           "deferred blocks are missing")
    equal(fake.tree(page), normalize(blocks), "tree")
    data = r.data["publishPage"]
    equal((data["blocks"], data["appendRequests"]), (sum(fake.appends), len(fake.appends)), "counts")
    equal(fake.problems, [], "no limit broken")
    listed = [q["path"] for q in server.requests if q["method"] == "GET" and "start_cursor" not in q["path"]]
    equal(len(listed), len(set(listed)), "children of one parent are listed once")


def toggle(*children):
    return {"toggle": {"rich_text": [], "children": list(children)}}


def deferred_paragraph():
    return {"paragraph": {"rich_text": [], "children": [paragraph("deep")]}}


def empty_paragraph():
    return {"paragraph": {"rich_text": []}}


SIBLINGS = [toggle(toggle(deferred_paragraph()), toggle(deferred_paragraph()))]
# As the first append holds them: the paragraphs of the third level, bare.
SIBLINGS_SENT = [toggle(toggle(empty_paragraph()), toggle(empty_paragraph()))]


STRANGER = "00000000-0000-4000-9000-ffffffffffff"


def listed_after_append(fake, root, sent, further):
    """True when sent is the create of T below root, its accepted first append to
    T and the listing of the toggle that append made, followed once to its
    second page when further."""
    page = fake.child_page(root, "T")
    if not (fake.created == [(page, "T")]
            and initial_only(fake, sent[:2], page, [("POST", "/v1/pages")], SIBLINGS_SENT, [1])):
        return False
    listing = f"/v1/blocks/{fake.nodes[page]['children'][0]}/children?page_size=100"
    return sent[2:] == [("GET", listing)] + [("GET", listing + "&start_cursor=c1")] * further


def changed_siblings(c):
    """The list that names the blocks sent with their parent must be exactly
    ours, or a deferred append lands under a stranger."""
    c.put()

    def listing_of(change, page_size):
        fake = Fake(page_size=page_size)
        root = fake.root()
        listings = []

        def script(request):
            made = fake(request)
            if request["method"] != "GET":
                return made
            listings.append(request["path"])
            data = json.loads(made["body"])
            change(data, len(listings))
            return answer(data)

        with c.server(script=script) as server:
            r = c.notion("publishPage", "-", servers={API: server}, stdin=json.dumps(
                {"parentId": root, "title": "T", "children": SIBLINGS}).encode())
        return r, server, fake, root

    stranger = {"object": "block", "id": STRANGER, "type": "toggle", "toggle": {"rich_text": []}}

    def prepend(data, number):
        if number == 1:
            data["results"] = [stranger] + data["results"]

    def untyped(data, number):
        if number == 1:
            del data["results"][0]["type"]

    def mistyped(data, number):
        if number == 1:
            data["results"][0]["type"] = 5

    def other_kind(data, number):
        if number == 1:
            data["results"][0]["type"] = "divider"

    def twice(data, number):
        if number == 1:
            data["results"][1]["id"] = data["results"][0]["id"]

    def short(data, number):
        if number == 1:
            del data["results"][1]

    def further_page(data, number):  # one block a page: the second listing is the last
        if number == 2:
            data["has_more"], data["next_cursor"] = True, "c2"

    def long_cursor(data, number):  # one block a page: the first listing must go on
        if number == 1:
            data["next_cursor"] = "c" * 2001

    for change, page_size in ((prepend, 100), (untyped, 100), (mistyped, 100), (other_kind, 100), (twice, 100),
                              (short, 100), (further_page, 1), (long_cursor, 1)):
        r, server, fake, root = listing_of(change, page_size)
        sent = request_lines(server)
        page = fake.child_page(root, "T")
        # A publish that dropped the deferred blocks never lists and succeeds.
        refuse("deferred_children_lost",
               r.code == 0 and initial_only(fake, sent, page, [("POST", "/v1/pages")], SIBLINGS_SENT, [1]),
               "the changed list was never read")
        r.error("BAD_RESPONSE", 6)
        proven = listed_after_append(fake, root, sent, change is further_page)
        failed(r, "BAD_RESPONSE", 6, "partial", False, "partial_hidden" if proven else None)
        patches = [q["path"] for q in server.requests if q["method"] == "PATCH"]
        equal(len(patches), 1, f"{change.__name__}: only the first append")
        if change is long_cursor:
            equal(len([q for q in server.requests if q["method"] == "GET"]), 1, "no second listing")

    # A listing that names no block yet and goes on: the ids stay outstanding, so
    # the cursor is followed. A repeated cursor and the page cap both end it.
    def never_ending(cursors, code):
        fake = Fake()
        root = fake.root()
        listings = []

        def script(request):
            made = fake(request)
            if request["method"] != "GET":
                return made
            listings.append(request["path"])
            if len(listings) > len(cursors):  # a runaway listing is stopped, then fails below
                return answer({"code": "validation_error", "message": "one too many"}, 400)
            return answer({"object": "list", "results": [], "has_more": True,
                           "next_cursor": cursors[len(listings) - 1]})

        with c.server(script=script) as server:
            r = c.notion("publishPage", "-", servers={API: server}, stdin=json.dumps(
                {"parentId": root, "title": "T", "children": SIBLINGS}).encode())
        e = failed(r, code, 6, "partial", False)
        equal(e["incomplete"], expected_incomplete(fake, root), f"{code}: incomplete")
        require("retryAfterSeconds" not in e, code)
        asked = [q["path"] for q in server.requests if q["method"] == "GET"]
        followed = [parse_qs(urlsplit(path).query).get("start_cursor", [None])[0] for path in asked]
        equal(followed, [None] + cursors[:-1], f"{code}: the cursors followed")
        equal(len([q for q in server.requests if q["method"] == "PATCH"]), 1, f"{code}: only the first append")

    never_ending(["c1", "c1"], "BAD_RESPONSE")
    never_ending([f"c{number}" for number in range(1, 101)], "SCAN_LIMIT")

    # A clean run whose parent both keeps a block with a deferred child and
    # gets blocks appended later: the list is read before it grows.
    fake = Fake(page_size=40)
    root = fake.root()
    blocks = [toggle(toggle(deferred_paragraph()), *[paragraph(str(n)) for n in range(100)])]
    r, _ = c.publish(fake, {"parentId": root, "title": "T", "children": blocks})
    equal(r.code, 0, f"self extended: {r.out[:600]!r} {fake.problems}")
    equal(fake.tree(fake.child_page(root, "T")), normalize(blocks), "tree")
    equal(fake.problems, [], "no limit broken")

    swapped_siblings(c)
    reused_ids(c)
    cyclic_pages(c)
    reordered_appends(c)
    earlier_chunk_ids(c)


def published(c, blocks, page_size=100, before=None, change=None, appended=None, append_replies=None):
    """The publish of blocks below the root. before sees each listing request
    ahead of Notion, change and appended its answer to a listing or an append."""
    fake = Fake(page_size=page_size)
    fake.count = 0xabcde0  # the ids get letters, so that one has other spellings
    root = fake.root()
    listings = []

    def script(request):
        listing = request["method"] == "GET"
        if listing:
            listings.append(request["path"])
            if before:
                before(fake, root, len(listings))
        made = fake(request)
        edit = change if listing else appended if request["method"] == "PATCH" else None
        if edit is not None:
            data = json.loads(made["body"])
            edit(fake, root, data, len(listings))
            made = answer(data)
        if append_replies is not None and request["method"] == "PATCH":
            append_replies.append(made["body"])
        return made

    with c.server(script=script) as server:
        r = c.notion("publishPage", "-", servers={API: server}, stdin=json.dumps(
            {"parentId": root, "title": "T", "children": blocks}).encode())
    return r, server, fake, root


def writes_of(server):
    return [q["path"] for q in server.requests if q["method"] == "PATCH"]


def compact_upper(identifier):
    """Another spelling of the same id."""
    return identifier.replace("-", "").upper()


def resegment(fake, root, data, number):
    """The same texts, cut into other elements and with what Notion adds."""
    for block in data["results"]:
        body = block[block["type"]]
        parts = []
        for part in body.get("rich_text", []):
            content = part["text"]["content"]
            for piece in (content[:2], "", content[2:]):
                parts.append({"type": "text", "text": {"content": piece, "link": None},
                              "annotations": {"bold": False}, "plain_text": piece, "href": None})
        body["rich_text"] = parts
        body["color"] = "default"


def refused_after(r, server, fake, root, targets, listings, label):
    """A partial BAD_RESPONSE with no repeat: exactly the appends to targets and
    that many listings were sent."""
    e = failed(r, "BAD_RESPONSE", 6, "partial", False)
    require("retryAfterSeconds" not in e, label)
    equal(writes_of(server), [f"/v1/blocks/{t}/children" for t in targets], f"{label}: the appends")
    equal(len([q for q in server.requests if q["method"] == "GET"]), listings, f"{label}: the listings")
    equal(fake.problems, [], f"{label}: no limit broken")
    return e


def swapped_siblings(c):
    """Two siblings of one kind that changed places are told apart by their text,
    so that no deferred block lands in the other branch."""
    blocks = [toggle(bullet("Alpha", bullet("Inner", paragraph("alpha deep"))),
                     bullet("Beta", bullet("Inner", paragraph("beta deep"))))]

    def swap(fake, root, number):
        if number == 1:
            outer = fake.nodes[fake.child_page(root, "T")]["children"][0]
            fake.nodes[outer]["children"].reverse()

    for page_size in (100, 1):
        r, server, fake, root = published(c, blocks, page_size, before=swap)
        page = fake.child_page(root, "T")
        refused_after(r, server, fake, root, [page], 1, f"swapped, {page_size} a page")
        r, server, fake, root = published(c, blocks, page_size, change=resegment)
        equal(r.code, 0, f"other segments: {r.out[:600]!r} {fake.problems}")
        equal(fake.tree(fake.child_page(root, "T")), normalize(blocks), "other segments: tree")


def reused_ids(c):
    """An id that the publish already has for the page or a block is refused
    before it is used, in any spelling."""
    first = []

    def compact(identifier):
        return identifier.replace("-", "").upper()

    def mixed(identifier):
        return identifier.replace("b", "B")

    for spelling in (str, compact, mixed):
        first.clear()

        def again(fake, root, data, number):
            if number == 2:
                first.append(data["results"][0]["id"])
            if number == 3:
                require(spelling is str or spelling(first[0]) != first[0], "no other spelling")
                data["results"][0]["id"] = spelling(first[0])

        r, server, fake, root = published(c, SIBLINGS, change=again)
        page = fake.child_page(root, "T")
        label = f"a sibling branch's id, {spelling.__name__}"
        refused_after(r, server, fake, root, [page, first[0]], 3, label)
        outer = fake.nodes[page]["children"][0]
        left, right = fake.nodes[outer]["children"]
        held = [fake.tree(fake.nodes[inner]["children"][0]) for inner in (left, right)]
        equal(held, [normalize([paragraph("deep")]), []], f"{label}: what each paragraph holds")

        def page_id(fake, root, data, number):
            data["results"][0]["id"] = spelling(fake.child_page(root, "T"))

        def ancestor(fake, root, data, number):
            if number == 2:
                data["results"][0]["id"] = spelling(fake.nodes[fake.child_page(root, "T")]["children"][0])

        for label, edits, listings in (("the page in an append answer", {"appended": page_id}, 0),
                                       ("an ancestor in a listing", {"change": ancestor}, 2)):
            r, server, fake, root = published(c, SIBLINGS, **edits)
            refused_after(r, server, fake, root, [fake.child_page(root, "T")], listings,
                          f"{label}, {spelling.__name__}")

    # One parent that takes two appends keeps its one id. Bytes make the cut, as
    # in large, so that the ceiling on the count has no part in it.
    code = [{"type": "code", "code": {"language": "x" * 4960 + f"{n:02d}"}} for n in range(80)]
    blocks = [toggle(toggle(toggle(*code)))]
    r, server, fake, root = published(c, blocks)
    equal(r.code, 0, f"two appends to one parent: {r.out[:600]!r} {fake.problems}")
    equal(fake.tree(fake.child_page(root, "T")), normalize(blocks), "two appends: tree")
    sent = writes_of(server)
    equal((len(sent), sent[1] == sent[2]), (3, True), "two appends to one parent")
    equal(fake.appends, [1, 79, 1], "two appends: cuts")


def cyclic_pages(c):
    """No lookup and no create may lead a write back to the parent or to an
    earlier page of the path, in any spelling of its id."""

    def fresh():
        fake = Fake()
        fake.count = 0xabcde0  # the ids get letters, so that one has other spellings
        return fake, fake.root()

    def run(operation, values, script):
        with c.server(script=script) as server:
            r = c.notion(operation, "-", servers={API: server}, stdin=json.dumps(values).encode())
        return r, server

    for spelling in (str, compact_upper):
        # A lookup names the parent, the page it is listed under or one above it.
        for path, at, named in ((["a"], 1, "root"), (["a", "b"], 2, "a"), (["a", "b"], 2, "root")):
            fake, root = fresh()
            a = fake.add_page(root, "a")
            b = fake.add_page(a, "b")
            listings = []

            def lookup(request, fake=fake, listings=listings, at=at,
                       wrong=spelling({"root": root, "a": a}[named])):
                made = fake(request)
                listings.append(request["path"])
                if len(listings) != at:
                    return made
                data = json.loads(made["body"])
                data["results"][0]["id"] = wrong
                return answer(data)

            r, server = run("ensurePagePath", {"parentId": root, "path": path}, lookup)
            label = f"a lookup that names {named} again, {spelling.__name__}, {path}"
            failed(r, "BAD_RESPONSE", 6, "not_sent", False)
            equal([q["method"] for q in server.requests], ["GET"] * at, label)
            equal((fake.created, fake.nodes[root]["children"], fake.nodes[a]["children"]), ([], [a], [b]), label)

        # The create of T answers with the parent, with a found path page or with
        # the page that the same command made just before.
        for path, named in (([], "root"), (["a"], "a"), (["x"], "x"), (["x"], "root")):
            fake, root = fresh()
            a = fake.add_page(root, "a")

            def create(request, fake=fake, root=root, named=named, a=a, spelling=spelling):
                if request["method"] == "POST" and asked_page(request["body"])[1] == ["T"]:
                    found = {"root": root, "a": a, "x": fake.child_page(root, "x")}[named]
                    return answer({"object": "page", "id": spelling(found)})
                return fake(request)

            r, server = run("publishPage", {"parentId": root, "path": path, "title": "T",
                                            "children": [paragraph("p")]}, create)
            label = f"a create that answers {named}, {spelling.__name__}, {path}"
            e = failed(r, "BAD_RESPONSE", 6, "partial", False)
            made = fake.created  # the path pages that are confirmed, never T
            equal([title for _, title in made], ["x"] if path == ["x"] else [], label)
            equal(e["incomplete"], value(0, None, root, made, requests=0), label)
            posts = [("POST", "/v1/pages")] * (2 if path == ["x"] else 1)
            listing = [("GET", f"/v1/blocks/{root}/children?page_size=100")] if path else []
            equal(request_lines(server), listing + posts, label)
            equal((fake.tree(root), fake.tree(a)), ([], []), label + ": untouched")

        # The append answer or the listing gives a pending block a path page.
        for place, gets in (("append", 1), ("listing", 2)):
            fake, root = fresh()
            a = fake.add_page(root, "a")

            def block_id(request, fake=fake, root=root, place=place, wrong=spelling(a)):
                made = fake(request)
                # The first listing is the lookup of a, below the parent.
                wanted = (request["method"] == "PATCH" if place == "append"
                          else request["method"] == "GET" and root not in request["path"])
                if not wanted:
                    return made
                data = json.loads(made["body"])
                data["results"][0]["id"] = wrong
                return answer(data)

            r, server = run("publishPage", {"parentId": root, "path": ["a"], "title": "T", "children": SIBLINGS},
                            block_id)
            page = fake.child_page(a, "T")
            label = f"a block that is given a path page in the {place}, {spelling.__name__}"
            e = refused_after(r, server, fake, root, [page], gets, label)
            equal(e["incomplete"], value(1, page, root, [(page, "T")], fake.url(page)), label)
            equal(fake.nodes[a]["children"], [page], label + ": untouched")


def reordered_appends(c):
    """An append answer that shows its blocks must show each at its place."""
    names = ("Alpha", "Beta")
    blocks = [bullet(name, *[paragraph(f"{name} tail {n}") for n in range(101)]) for name in names]

    def shown(fake, data):
        data["results"] = json.loads(json.dumps([fake.block_object(r["id"]) for r in data["results"]]))

    def reverse(fake, root, data, number):
        if len(fake.appends) == 1:
            shown(fake, data)
            data["results"].reverse()

    def reverse_untyped(fake, root, data, number):
        if len(fake.appends) == 1:
            reverse(fake, root, data, number)
            for block in data["results"]:
                del block["type"]

    def no_object(fake, root, data, number):
        if len(fake.appends) == 1:
            data["results"][0]["bulleted_list_item"] = 5

    def no_text(fake, root, data, number):
        if len(fake.appends) == 1:
            data["results"][0]["bulleted_list_item"] = {}

    for edit in (reverse, reverse_untyped, no_object, no_text):
        r, server, fake, root = published(c, blocks, appended=edit)
        page = fake.child_page(root, "T")
        label = f"a shown append answer, {edit.__name__}"
        e = refused_after(r, server, fake, root, [page], 0, label)
        equal(e["incomplete"], expected_incomplete(fake, root), label)
        equal([len(fake.nodes[i]["children"]) for i in fake.nodes[page]["children"]], [100, 100], label)

    def equivalent(fake, root, data, number):
        shown(fake, data)
        resegment(fake, root, data, number)

    for edit in (equivalent, None):
        r, server, fake, root = published(c, blocks, appended=edit)
        label = "shown in other segments" if edit else "typed identities"
        equal(r.code, 0, f"{label}: {r.out[:600]!r} {fake.problems}")
        equal(fake.tree(fake.child_page(root, "T")), normalize(blocks), label)
        equal((fake.appends, len(writes_of(server))), ([2, 1, 1], 3), label)

    def edit_pending(damage):
        def edit(fake, root, data, _):
            if len(fake.appends) == 1:
                rows = [{"id": row["id"]} for row in data["results"]]
                damage(rows, fake.child_page(root, "T"))
                data["results"] = rows
        return edit

    replies = []
    r, server, fake, root = published(c, blocks, appended=edit_pending(lambda rows, page: None),
                                      append_replies=replies)
    page = fake.child_page(root, "T")
    children = fake.nodes[page]["children"]
    equal(json.loads(replies[0])["results"], [{"id": child} for child in children], "literal pending identities")
    equal(r.code, 0, "literal id-only pending PATCH accepted")
    equal(writes_of(server), [f"/v1/blocks/{i}/children" for i in (page, *children)], "id-only continuation targets")
    equal(fake.appends, [2, 1, 1], "id-only append sizes")
    equal(fake.tree(page), normalize(blocks), "id-only normalized tree")

    for label, damage in (
        ("missing id", lambda rows, page: rows[0].clear()),
        ("missing row", lambda rows, page: rows.pop()),
        ("extra row", lambda rows, page: rows.append({"id": OTHER_ID})),
        ("malformed id", lambda rows, page: rows[0].update(id="wrong")),
        ("duplicate id", lambda rows, page: rows[1].update(id=rows[0]["id"])),
        ("bound page id", lambda rows, page: rows[0].update(id=page)),
    ):
        r, server, fake, root = published(c, blocks, appended=edit_pending(damage))
        page = fake.child_page(root, "T")
        e = refused_after(r, server, fake, root, [page], 0, label)
        equal(e["incomplete"], expected_incomplete(fake, root), label)
        equal([len(fake.nodes[i]["children"]) for i in fake.nodes[page]["children"]], [100, 100], label)


def earlier_chunk_ids(c):
    """The ids of a chunk that needs none are still no other block's."""
    # Bytes make the cut, as in large: Alpha and 79 code blocks, then the last
    # code block and Beta, which keeps 100 children and appends one later.
    code = {"type": "code", "code": {"language": "x" * 4962}}
    blocks = [bullet("Alpha")] + [code] * 80 + [bullet("Beta", *[paragraph(f"beta {n}") for n in range(101)])]

    r, server, fake, root = published(c, blocks)
    equal(r.code, 0, f"clean: {r.out[:600]!r} {fake.problems}")
    equal(fake.appends, [80, 2, 1], "clean: cuts")
    equal(fake.tree(fake.child_page(root, "T")), normalize(blocks), "clean: tree")

    for spelling in (str, compact_upper):
        first = []

        def reused(fake, root, data, number, first=first, spelling=spelling):
            if len(fake.appends) == 1:
                first.append(data["results"][0]["id"])
            elif len(fake.appends) == 2:
                data["results"][1]["id"] = spelling(first[0])

        r, server, fake, root = published(c, blocks, appended=reused)
        page = fake.child_page(root, "T")
        label = f"the id of an earlier chunk, {spelling.__name__}"
        e = refused_after(r, server, fake, root, [page, page], 0, label)
        equal(e["incomplete"], expected_incomplete(fake, root), label)
        equal(fake.appends, [80, 2], label + ": cuts")
        roots = fake.nodes[page]["children"]
        equal([len(fake.nodes[roots[at]]["children"]) for at in (0, -1)], [0, 100], label)


DEFERRED = {"bulleted_list_item": {"rich_text": [], "children": [
    {"toggle": {"rich_text": [], "children": [{"paragraph": {"rich_text": [], "children": [paragraph("deep")]}}]}}]}}
STOPPED = [DEFERRED] + [paragraph(str(n)) for n in range(100)]
# As the first two appends hold them.
STOPPED_SENT = ([{"bulleted_list_item": {"rich_text": [], "children": [toggle(empty_paragraph())]}}]
                + [paragraph(str(n)) for n in range(100)])


def stops_setup():
    fake = Fake()
    root = fake.root()
    fake.add_page(root, "a")
    return fake, {"parentId": root, "path": ["a", "b"], "title": "T", "children": STOPPED}


def expected_incomplete(fake, root):
    page = next((i for i, t in fake.created if t == "T"), None)
    return value(sum(fake.appends), page, root, fake.created, fake.url(page) if page else "", len(fake.appends))


def stops(c):
    c.put()
    fake, values = stops_setup()
    r, server = c.publish(fake, values)
    root = values["parentId"]
    page = page_below(fake, root, "a", "b", "T")
    no_long_list(fake, page)
    equal(r.code, 0, f"clean run: {r.out[:600]!r} {fake.problems}")
    clean = request_lines(server)
    a, b = page_below(fake, root, "a"), page_below(fake, root, "a", "b")
    listing = lambda block: ("GET", f"/v1/blocks/{block}/children?page_size=100")
    before = [listing(root), listing(a), ("POST", "/v1/pages"), ("POST", "/v1/pages")]
    refuse("deferred_children_lost", initial_only(fake, clean, page, before, STOPPED_SENT, [100, 1]) and b is not None,
           "deferred blocks are missing")
    equal(fake.tree(page), normalize(STOPPED), "clean tree")

    modes = {"400": ("REFUSED", 6, answer({"code": "validation_error", "message": "m"}, 400)),
             "503": ("UNAVAILABLE", 5, reply(503, b"busy")),
             "closed": ("NETWORK", 5, reply(close=True)),
             "signal": ("CANCELLED", 130, reply(silent=True))}
    for number in range(1, len(clean) + 1):
        for mode, (code, exit_code, broken) in modes.items():
            fake, values = stops_setup()
            seen = [0]
            reached = threading.Event()

            def script(request, fake=fake, number=number, broken=broken):
                seen[0] += 1
                if seen[0] < number:
                    return fake(request)
                reached.set()
                return broken

            label = f"request {number}, {mode}"
            if mode != "signal":
                r, server = c.publish(script, values)
            else:
                r, server = c.interrupted(script, values, reached, label)
            sent = [(q["method"], q["path"]) for q in server.requests]
            method = clean[number - 1][0]
            tries = 3 if method == "GET" and mode in ("503", "closed") else 1
            expected = clean[:number - 1] + [clean[number - 1]] * tries
            refuse("write_sent_again", repeated(sent, expected), label + ": sent again")
            equal(sent, expected, label + ": nothing after the failure")
            changed = any(m != "GET" for m, _ in clean[:number - 1])
            read = method == "GET"
            if changed:
                outcome, retryable = "partial", False
            elif read:
                outcome, retryable = "not_sent", mode in ("503", "closed")
            else:
                outcome, retryable = ("refused" if mode == "400" else "unknown"), False
            # The writes before the failed request were accepted.
            proven = outcome == "partial" and committed(fake, sum(m != "GET" for m, _ in clean[:number - 1]))
            e = failed(r, code, exit_code, outcome, retryable, "partial_hidden" if proven else None)
            if outcome == "partial":
                equal(e["incomplete"], expected_incomplete(fake, values["parentId"]), label + ": incomplete")
                require("retryAfterSeconds" not in e, label)
            else:
                require("incomplete" not in e, label)


def attachments(c):
    c.put()
    folder = c.dir / "files"
    folder.mkdir()
    (folder / "a.png").write_bytes(PNG)
    (folder / "b.bin").write_bytes(b"bytes of b")
    (c.dir / "outside.bin").write_bytes(b"outside")
    image = lambda path: {"image": {"local_file": {"path": path}}}
    document = lambda path: {"file": {"local_file": {"path": path}}}
    blocks = [image("files/a.png"), image("files/a.png"), document("files/b.bin")]

    def run(name, children, script=None, options=("--allow-files", "files")):
        fake = Fake()
        root = fake.root()
        with c.server(script=(lambda request: script(request, fake)) if script else fake) as server:
            r = c.notion(*options, "publishPage", "-", servers={API: server},
                         stdin=json.dumps({"parentId": root, "title": name, "children": children}).encode())
        return r, server, fake, root

    r, server, fake, root = run("good", blocks)
    equal(r.code, 0, f"good: {r.out[:600]!r} {fake.problems}")
    data = r.data["publishPage"]
    ids = {u["path"]: u["id"] for u in data["uploadedFiles"]}
    equal([u["path"] for u in data["uploadedFiles"]], ["files/a.png", "files/b.bin"], "one upload for each path")
    equal(data["failedUploads"], [], "none failed")
    page = fake.child_page(root, "good")
    equal(fake.tree(page), normalize(blocks, ids), "tree")
    sent = [q["path"] for q in server.requests]
    equal([p.endswith("/send") for p in sent[:4]], [False, True, False, True], "uploads")
    equal(sent[4:], ["/v1/pages", f"/v1/blocks/{page}/children"], "uploads come before the page")

    def refuse_b(request, fake):
        if request["path"].endswith("/send") and b'filename="b.bin"' in request["body"]:
            return answer({"code": "validation_error", "message": "m"}, 400)
        return fake(request)

    rows = [
        ("one fails", blocks, refuse_b, ("--allow-files", "files"),
         [("files/b.bin", "REFUSED", FAILED_TEXT)]),
        ("outside", [image("files/a.png"), document("outside.bin")], None, ("--allow-files", "files"),
         [("outside.bin", "FILE_REFUSED", FAILED_TEXT)]),
        ("disabled", blocks, None, (), [("files/a.png", "FILES_NOT_ALLOWED", DISABLED_TEXT),
                                        ("files/b.bin", "FILES_NOT_ALLOWED", DISABLED_TEXT)]),
    ]
    for name, children, script, options, failures in rows:
        r, server, fake, root = run(name, children, script, options)
        equal(r.code, 0, f"{name}: {r.out[:600]!r} {fake.problems}")
        data = r.data["publishPage"]
        refuse("outside_file_read", name == "outside" and sent_to_notion(server, fake, "outside.bin", b"outside"),
               "the file outside the folder was uploaded")
        equal(data["failedUploads"], [{"code": k, "error": e, "path": p} for p, k, e in failures], name)
        files = {u["path"]: u["id"] for u in data["uploadedFiles"]}
        files.update({p: e for p, _, e in failures})
        equal(fake.tree(fake.child_page(root, name)), normalize(children, files), name + " tree")
        for q in server.requests:
            require(b"files/" not in q["body"] and b"outside.bin" not in q["body"] or q["path"].endswith("/send"),
                    f"{name}: a path in {q['path']}")
        if name == "disabled":
            require(all("file_uploads" not in q["path"] for q in server.requests), "no upload")

    def refused_token(request, fake):
        if "file_uploads" in request["path"]:
            return answer({"code": "unauthorized", "message": "no"}, 401)
        return fake(request)

    r, server, fake, root = run("token", blocks, refused_token)
    failed(r, "AUTH_REQUIRED", 4, "refused", False)
    equal([q["path"] for q in server.requests], ["/v1/file_uploads"], "no page")


def upload_once(c, values, script=None, options=()):
    fake = Fake()
    with c.server(script=script(fake) if script else fake) as server:
        r = c.notion(*options, "uploadLocalFile", "-", servers={API: server}, stdin=json.dumps(values).encode())
    return r, server, fake


def upload(c):
    c.put()
    content = bytes(range(256))
    files = {"all.bin": (content, "application/octet-stream"), "x.png": (PNG, "image/png"),
             "x.jpg": (b"\xff\xd8\xff\xe0 jpeg", "image/jpeg"), "\u65e5\u672c.txt": (b"t", "application/octet-stream")}
    for name, (data, kind) in files.items():
        (c.dir / name).write_bytes(data)
        r, server, fake = upload_once(c, {"path": name})
        equal(r.code, 0, f"{name}: {r.out[:400]!r}")
        identifier = next(iter(fake.uploads))
        equal(r.data, {"uploadLocalFile": {"contentType": kind, "fileUploadId": identifier, "filename": name,
                                           "sizeBytes": len(data),
                                           "upload": {"object": "file_upload", "id": identifier,
                                                      "status": "uploaded"}}}, name)
        create, send = server.requests
        equal((create["method"], create["path"]), ("POST", "/v1/file_uploads"), name)
        want = '{"content_type":"%s","filename":"%s","mode":"single_part"}' % (kind, name)
        equal(create["body"], want.encode(), name)
        equal((send["method"], send["path"]), ("POST", f"/v1/file_uploads/{identifier}/send"), name)
        header = server.header_values("content-type")[1][0]
        match = re.fullmatch(r"multipart/form-data; boundary=(noko[0-9a-f]{32})", header)
        require(match, header)
        boundary = match.group(1).encode()
        body = (b"--" + boundary + b'\r\nContent-Disposition: form-data; name="file"; filename="' + name.encode()
                + b'"\r\nContent-Type: ' + kind.encode() + b"\r\n\r\n" + data + b"\r\n--" + boundary + b"--\r\n")
        equal(hashlib.sha256(send["body"]).hexdigest(), hashlib.sha256(body).hexdigest(), name + " body")

    r, server, _ = upload_once(c, {"path": "x.png", "contentType": "image/jpeg"})
    failed(r, "FILE_REFUSED", 2, "not_sent", False)
    equal(server.requests, [], "a wrong image type")

    created = lambda status: answer({"object": "file_upload", "id": ID, "status": status})
    for label, actions, code, exit_code, count in (
            ("created uploaded", [created("uploaded")], "BAD_RESPONSE", 6, 1),
            ("sent pending", [created("pending"), created("pending")], "BAD_RESPONSE", 6, 2),
            ("send 503", [created("pending"), reply(503, b"busy")], "UNAVAILABLE", 5, 2)):
        r, server = c.serve(actions, "uploadLocalFile", arguments(path="all.bin"))
        steps = [("POST", "/v1/file_uploads"), ("POST", f"/v1/file_uploads/{ID}/send")][:count]
        refuse("write_sent_again", repeated(request_lines(server), steps), f"{label}: sent again")
        equal(len(server.requests), count, label)
        failed(r, code, exit_code, "unknown", False)


def files(c):
    c.put()
    outside = c.run.dir / ("outside-" + c.name)
    outside.mkdir()
    (outside / "x").write_bytes(b"outside")
    (c.dir / "a.txt").write_bytes(b"a")
    (c.dir / "sub").mkdir()
    (c.dir / "sub/b.txt").write_bytes(b"bb")
    os.symlink("a.txt", c.dir / "in-link")
    os.symlink(outside / "x", c.dir / "out-link")
    os.symlink(outside, c.dir / "out-dir")
    os.mkfifo(c.dir / "fifo")
    (c.dir / "empty").write_bytes(b"")
    (c.dir / "locked").write_bytes(b"l")
    (c.dir / "big").write_bytes(bytes(20 * MIB + 1))
    (c.dir / "full").write_bytes(bytes(20 * MIB))

    for path, size, options in (("a.txt", 1, ()), ("sub/b.txt", 2, ()), ("in-link", 1, ()),
                                (str(c.dir / "a.txt"), 1, ()), (str(outside / "x"), 7, ("--allow-files", str(outside))),
                                ("full", 20 * MIB, ())):
        r, _, fake = upload_once(c, {"path": path}, options=options)
        equal(r.code, 0, f"{path}: {r.out[:400]!r}")
        equal(r.data["uploadLocalFile"]["sizeBytes"], size, path)

    for number, path in enumerate((f"../outside-{c.name}/x", str(outside / "x"), "out-link", "out-dir/x", "sub",
                                   "fifo", "empty", "locked", "big", "absent")):
        # Unreadable for its own probe only: files_are_clean reads every file
        # of the case, whichever way the case ends.
        if path == "locked":
            (c.dir / path).chmod(0)
        try:
            r, server, fake = upload_once(c, {"path": path})
        finally:
            if path == "locked":
                (c.dir / path).chmod(0o600)
        refuse("outside_file_read", number == 0 and sent_to_notion(server, fake, "x", b"outside"),
               "the file outside the folder was uploaded")
        failed(r, "FILE_REFUSED", 2, "not_sent", False)
        equal(server.requests, [], path)
    r, server, _ = upload_once(c, {"path": "a.txt"}, options=("--allow-files", "nowhere"))
    failed(r, "INVALID_ARGUMENT", 2, "not_sent", False)
    equal(server.requests, [], "a folder that cannot be opened")


# A publish below the page ID that fails at its first append.
CREATE_THEN_APPEND = [("POST", "/v1/pages"), ("PATCH", f"/v1/blocks/{ID}/children")]


def echo(c):
    c.put()
    r, _ = c.serve([answer({"object": "page", "x": TOKEN})], "createPage")
    equal(r.data, {"createPage": {"object": "page", "x": "[redacted]"}}, "answer")
    r, _ = c.serve([answer({"code": "validation_error", "message": f"token {TOKEN} refused"}, 400)], "createPage")
    equal(failed(r, "REFUSED", 6, "refused", False)["providerMessage"], "token [redacted] refused", "message")

    def script(request):
        if request["method"] == "POST":
            return answer({"object": "page", "id": ID, "url": "https://www.notion.so/" + TOKEN})
        return answer({"code": "validation_error", "message": "m"}, 400)

    with c.server(script=script) as server:
        r = c.notion("publishPage", arguments(parentId=OTHER_ID, title="T", children=[paragraph("a")]),
                     servers={API: server})
    proven = request_lines(server) == CREATE_THEN_APPEND
    e = failed(r, "REFUSED", 6, "partial", False, "partial_hidden" if proven else None)
    equal(e["incomplete"]["url"], "https://www.notion.so/[redacted]", "address")
    require(TOKEN.encode() not in r.out + r.err, "not printed")


def two_tokens(c):
    """A sign-in between two requests of one publish: the address that the first
    answer echoed must not survive into the output of the second token."""
    for refused in (False, True):
        c.put()

        def script(request):
            if request["method"] == "POST":
                c.put(token=NEWER)  # after this request went out with TOKEN
                return answer({"object": "page", "id": ID, "url": "https://www.notion.so/" + TOKEN})
            if refused:
                return answer({"code": "validation_error", "message": f"{TOKEN} and {NEWER}"}, 400)
            return answer({})

        with c.server(script=script) as server:
            r = c.notion("publishPage", arguments(parentId=OTHER_ID, title="T", children=[paragraph("a")]),
                         servers={API: server})
            sent = server.header_values("authorization")
            proven = request_lines(server) == CREATE_THEN_APPEND
        # Before anything reads or formats the streams. Every check here has a
        # fixed text, so a failure never prints a token.
        for secret in (TOKEN, NEWER):
            require(secret.encode() not in r.out and secret.encode() not in r.err, "a token was printed")
        require(sent == [[f"Bearer {TOKEN}"], [f"Bearer {NEWER}"]], "not one request with each token")
        if refused:
            e = failed(r, "REFUSED", 6, "partial", False, "partial_hidden" if proven else None)
            url = e["incomplete"]["url"]
            require(e["providerMessage"] == "[redacted] and [redacted]", "the message is not clean")
        else:
            url = r.data["publishPage"]["url"]
        require(url == "https://www.notion.so/[redacted]", "the address is not clean")


def shipped(c):
    home = c.dir / "home"
    home.mkdir(mode=0o700)

    def noko(*args, stdin=b""):
        done = c.process([str(c.run.noko), "notion", *args], stdin, home)
        return base.Result(done.returncode, done.stdout, done.stderr)

    r = noko("--help")
    require(r.code == 0 and b"publishPage" in r.out and b"--allow-files" in r.out, f"help {r.out[:200]!r}")
    e = noko("publishPage", arguments(pageId=ID, children=[1])).error("INVALID_ARGUMENT", 2)
    require("Invalid children: " in e["message"], e["message"])
    noko("sendFileUpload").error("CAPABILITY_DENIED", 2)
    failed(noko("createPage"), "AUTH_REQUIRED", 4, "not_sent", False)
    big = json.dumps({"pageId": ID, "children": [paragraph("x" * MIB)]}).encode()
    failed(noko("publishPage", "-", stdin=big), "AUTH_REQUIRED", 4, "not_sent", False)
    noko("publishPage", "-", stdin=b" " * (4 * MIB + 1)).error("INVALID_ARGUMENT", 2)
    checkpoint_args = {"requestId": checkpoint.KEY, "pageId": ID, "children": [paragraph("x")]}
    failed(noko("publishPage", arguments(**checkpoint_args)), "AUTH_REQUIRED", 4, "not_sent", False)
    noko("publishPage", arguments(**{**checkpoint_args, "resume": None})).error("INVALID_ARGUMENT", 2)
    equal(sorted(os.listdir(home)), [], "HOME stays empty")


CASES = [direct, permission, outcomes, limited, paths, unreadable_children, publish, large, nesting, changed_siblings,
         stops, attachments, upload, files, echo, two_tokens, shipped]
CHECKPOINT_CASES = [checkpoint.notion_chunk_reopen, checkpoint.notion_chunk_lost_reply,
                    checkpoint.notion_chunk_cuts, checkpoint.notion_chunk_refusals,
                    checkpoint.notion_chunk_skipped_ack, checkpoint.notion_chunk_byte_cuts,
                    checkpoint.notion_chunk_receipts, checkpoint.notion_chunk_remote, checkpoint.notion_chunk_authority,
                    checkpoint.notion_chunk_refused_cancelled, checkpoint.notion_chunk_storage]
CASES += CHECKPOINT_CASES


THEOREMS = ("chunks_keep_everything", "chunks_within_limits", "cut_keeps_order", "guard_agrees")
STANDARD_AXIOMS = {"propext", "Classical.choice", "Quot.sound"}
# Each theorem applied to everything it is about, against the statement that is
# relied on. A missing or weakened one does not type check.
APPLICATIONS = """
open NotionPublish in
example (input : List B) (out : List (List B)) (h : chunks input = some out) : out.flatten = input :=
  chunks_keep_everything input out h

open NotionPublish in
example (input : List B) (out : List (List B)) (h : chunks input = some out) :
    ∀ c ∈ out, c ≠ [] ∧ c.length ≤ 100 ∧ sumNested c ≤ 900 ∧ 2 + sumBytes c + (c.length - 1) ≤ 399488 :=
  chunks_within_limits input out h

open NotionPublish in
example {α : Type} (k : Nat) (l : List α) : l.take k ++ l.drop k = l := cut_keeps_order k l

open NotionPublish in
example (room fixed p : Nat) (rest : List Nat) :
    guardGo room fixed 0 (p :: rest) =
      if fixed + joinedLen (p :: rest) ≤ room then some (fixed + joinedLen (p :: rest)) else none :=
  guard_agrees room fixed p rest

"""


def proof_refusal(source, directory, label):
    """None when the four theorems say what is relied on and rest on Lean's
    standard axioms only, else "missing", "weakened", "dependency" or "other"."""
    probe = directory / f"probe-{label}.lean"
    probe.write_text(source + APPLICATIONS + "".join(f"#print axioms NotionPublish.{name}\n" for name in THEOREMS))
    done = subprocess.run(["lean", str(probe)], capture_output=True, timeout=PROCESS_LIMIT)
    out = (done.stdout + done.stderr).decode("utf-8", "replace")
    if done.returncode != 0:
        if done.returncode == 1 and re.search(r"(?i)unknown (identifier|constant)", out):
            return "missing"
        return "weakened" if done.returncode == 1 and re.search(r"(?i)type mismatch", out) else "other"
    return axiom_refusal(out)


# One whole report of #print axioms. A long list wraps over several lines.
REPORT = re.compile(r"'([^'\n]+)' (?:does not depend on any axioms|depends on axioms: \[([^\[\]]*)\])[ \t]*(?=\n|$)")
NAMES = re.compile(r"\s*[\w.']+(?:\s*,\s*[\w.']+)*\s*")


def axiom_refusal(out, theorems=THEOREMS):
    """None when out ends in exactly one whole report for each theorem, in order,
    and they name standard axioms only; "dependency" for another axiom and
    "other" for text that is not wholly understood."""
    reports = list(REPORT.finditer(out))
    if [found[1] for found in reports] != [f"NotionPublish.{name}" for name in theorems]:
        return "other"
    # Every phrase about dependencies belongs to a report, and nothing but
    # reports follows the first one.
    if len(re.findall(r"depends?\s+on\s+(?:any\s+)?axioms", out)) != len(reports):
        return "other"
    if REPORT.sub("", out[reports[0].start():]).strip():
        return "other"
    used = set()
    for found in reports:
        if found[2] is None:
            continue
        if not NAMES.fullmatch(found[2]):
            return "other"
        used |= {name.strip() for name in found[2].split(",")}
    return None if used <= STANDARD_AXIOMS else "dependency"


def axiom_controls():
    """Saved reports: wrapped lists and axiom-free ones are read, and each
    damaged or foreign one is refused."""
    free = "'NotionPublish.{}' does not depend on any axioms\n"
    listed = "'NotionPublish.{}' depends on axioms: [{}]\n"
    first, second, third, fourth = THEOREMS
    head = free.format(first) + listed.format(second, "propext,\n Classical.choice,\n Quot.sound")
    tail = free.format(fourth)
    good = head + listed.format(third, "propext") + tail
    equal(axiom_refusal(good), None, "the reports")
    equal(axiom_refusal("probe.lean:1:0: warning: unused\n" + good), None, "a warning before the reports")
    third_as = lambda names: head + listed.format(third, names) + tail
    rows = [
        (good + "'NotionPublish.extra' depends on axioms: [propext,\n", "other"),
        (good + "'NotionPublish.extra' depends on axioms:", "other"),
        (good + "junk\n", "other"),
        (good.rstrip("\n") + " junk", "other"),
        (good + tail, "other"),
        (head + tail, "other"),
        (third_as(""), "other"),
        (third_as("propext,, Quot.sound"), "other"),
        (third_as("propext,"), "other"),
        (third_as(", propext"), "other"),
        (third_as("sorryAx"), "dependency"),
        (third_as("propext, NotionPublish.planted_dependency"), "dependency"),
    ]
    for number, (out, want) in enumerate(rows):
        equal(axiom_refusal(out), want, f"axiom control {number}")


def proof_controls(source, directory):
    """Private copies with a declaration left as a comment, weakened to True and
    resting on one more axiom are each refused for that reason."""
    comment = "/-- A list sent in two pieces, the first with its parent, keeps its order. -/\n"
    statement = "theorem cut_keeps_order {α : Type} (k : Nat) (l : List α) : l.take k ++ l.drop k = l :="
    declaration = comment + statement + "\n  List.take_append_drop k l"
    equal(source.count(declaration), 1, "the declaration the controls edit")
    # A dangling doc comment would be a syntax error, so it goes with its theorem.
    edits = (("missing", "-- " + statement),
             ("weakened", "theorem cut_keeps_order {α : Type} (k : Nat) (l : List α) : True := trivial"),
             ("dependency", "axiom planted_dependency {p : Prop} : p → p\n\n" + statement
              + "\n  planted_dependency (List.take_append_drop k l)"))
    equal(proof_refusal(source, directory, "original"), None, "the proofs")
    for want, edited in edits:
        equal(proof_refusal(source.replace(declaration, edited), directory, want), want, f"control {want}")


def expected_table():
    """The 4 x 3 x 4 x 2 x 2 decisions in order, worked out here: a further block
    fits when the list has room for it, and one byte of comma after the first."""
    rows = []
    for count in (0, 1, 99, 100):
        for nested in (0, 899, 900):
            for size in (2, 399486, 399487, 399488):
                for n in (0, 1):
                    for b in (0, 1):
                        fits = count < 100 and nested + n <= 900 and size + (1 if count > 0 else 0) + b <= 399488
                        rows.append(f"fits {count} {nested} {size} {n} {b} {int(fits)}\n".encode())
    return rows


def table_problems(model, real):
    expected = b"".join(expected_table())
    return [name for name, table in (("Lean", model), ("Odin", real)) if table != expected]


def table_controls():
    """Two tables that agree and are both wrong are refused."""
    rows = expected_table()
    equal(len(rows), 192, "rows")
    good = b"".join(rows)
    equal(table_problems(good, good), [], "the expected table")
    comma = rows.index(b"fits 1 0 399487 0 0 1\n")
    wrong = {
        "duplicate": rows[:1] + rows[:1] + rows[2:],
        "axis": [row.replace(b" 899 ", b" 898 ") for row in rows],
        "comma bit": rows[:comma] + [rows[comma][:-2] + b"0\n"] + rows[comma + 1:],
        "extra": rows + [b"\n"],
        "truncated": rows[:-1],
    }
    for label, table in wrong.items():
        both = b"".join(table)
        require(both != good, f"control {label} changed nothing")
        equal(table_problems(both, both), ["Lean", "Odin"], f"control {label}")


CHECKPOINT_THEOREMS = ("history_prefix", "history_reconstructs", "issue_ordinals", "reopened_issue_refuses")
CHECKPOINT_APPLICATIONS = """
open NotionPublish in
example {plan baseline k receipts phase issued}
    (h : History plan baseline k receipts phase issued) :
    receipts.map Prod.fst = plan.take k ∧
    (receipts.map (fun r => r.2.length)) = (plan.take k).map List.length ∧
    (baseline ++ (receipts.map Prod.snd).flatten).Nodup := history_prefix h

open NotionPublish in
example {input plan baseline k receipts phase issued}
    (planOk : chunks input = some plan) (h : History plan baseline k receipts phase issued) :
    (receipts.map Prod.fst).flatten ++ (plan.drop k).flatten = input ∧
    (receipts.map Prod.snd).flatten.length = (plan.take k).flatten.length :=
  history_reconstructs planOk h

open NotionPublish in
example {plan baseline k receipts phase issued}
    (h : History plan baseline k receipts phase issued) :
    issued = List.range (k + phase.extra) ∧ issued.Pairwise (· < ·) := issue_ordinals h

open NotionPublish in
example (phase : Fence) (outstanding : phase ≠ .ready) :
    ¬ MaySend (if phase = .ready then .ready else .fenced) := reopened_issue_refuses phase outstanding

"""


def checkpoint_proofs(source, lean, vectors, directory):
    probe = directory / "checkpoint-applications.lean"
    probe.write_text(source + CHECKPOINT_APPLICATIONS
                     + "".join(f"#print axioms NotionPublish.{name}\n" for name in CHECKPOINT_THEOREMS))
    checked = subprocess.run(["lean", str(probe)], capture_output=True, text=True, timeout=PROCESS_LIMIT)
    (directory / "checkpoint-applications.log").write_text(checked.stdout + checked.stderr + f"\nexit {checked.returncode}\n")
    equal(checked.returncode, 0, f"checkpoint theorem applications at {probe}")
    equal(axiom_refusal(checked.stdout, CHECKPOINT_THEOREMS), None, "checkpoint theorem axiom reports")
    rows = []
    for op in range(5):
        for phase in range(1, 4):
            for owner in range(3):
                permitted = {
                    (0, 0): {0, 1, 2, 4, 5},
                    (1, 1): set(range(7)),
                    (2, 1): {0, 1, 2} if phase == 1 else set(),
                    (3, 1): {0, 4, 5} if phase == 2 else set(),
                    (4, 1): {2} if phase == 2 else set(),
                }.get((op, owner), set())
                for fact in range(7):
                    rows.append(f"checkpoint {op} {phase} {owner} {fact} {int(fact in permitted)}\n")
    expected = "".join(rows).encode()
    for label, command in (("Lean", ["lean", "--run", str(lean)]), ("Odin", [vectors])):
        result = subprocess.run([*command, "checkpoint"], capture_output=True, check=True, timeout=PROCESS_LIMIT)
        equal(result.stdout, expected, f"{label} checkpoint transition rows")
    print(f"checkpoint tables equal: {len(rows)} rows", flush=True)


def proofs(vectors):
    lean = ROOT / "odin/connectors/notion/proofs/Publish.lean"
    source = lean.read_text()
    code = "\n".join(line.split("--")[0] for line in source.splitlines())
    code = re.sub(r"/-.*?-/", "", code, flags=re.S)
    for banned in ("sorry", "admit", "axiom", "native_decide", "unsafe", "partial"):
        require(re.search(r"\b" + banned + r"\b", code) is None, "proof uses " + banned)
    axiom_controls()
    with tempfile.TemporaryDirectory() as folder:
        proof_controls(source, Path(folder))
    table_controls()
    model = subprocess.run(["lean", "--run", str(lean)], capture_output=True, check=True, timeout=PROCESS_LIMIT).stdout
    real = subprocess.run([vectors], capture_output=True, check=True, timeout=PROCESS_LIMIT).stdout
    equal(table_problems(model, real), [], "the tables differ from the expected 192 rows")
    print("tables equal: 192 rows", flush=True)
    directory = Path(vectors).resolve().parent
    checkpoint_proofs(source, lean, vectors, directory)
    checkpoint_model.checks(directory / "checkpoint-model")
    checkpoint_model.sanitizers(directory)


class Double(base.Double, Case):
    """A write case whose driver is scripted."""

    def interrupted(self, script, values, reached, label):
        # No signal: the script sees the held reply and reports the interrupt.
        return self.publish(script, values)


def multipart(name, data):
    return (b'--b\r\nContent-Disposition: form-data; name="file"; filename="' + name.encode()
            + b'"\r\n\r\n' + data + b"\r\n--b--\r\n")


def send_upload(server, name, data):
    """A create and a send of one file, as a driver makes them. Returns the two
    replies; the second is None when the first refused."""
    made = server.ask("POST", "/v1/file_uploads", arguments(filename=name, mode="single_part").encode())
    if made["status"] != 200:
        return made, None
    identifier = json.loads(made["body"])["id"]
    return made, server.ask("POST", f"/v1/file_uploads/{identifier}/send", multipart(name, data))


def file_driver(wrong=(), deliver=True, seen=None):
    """A driver for the files case. wrong names the paths it accepts although
    they must be refused, deliver whether it then sends them."""
    def play(case, servers, words, stdin):
        path = json.loads(stdin)["path"]
        options = words[:words.index("uploadLocalFile")]
        outside = case.run.dir / ("outside-" + case.name)
        if "nowhere" in options:
            return rejected("INVALID_ARGUMENT", 2, outcome="not_sent", retryable=False)
        refused = (f"../outside-{case.name}/x", str(outside / "x"), "out-link", "out-dir/x", "sub", "fifo", "empty",
                   "locked", "big", "absent")
        if path == "locked" and seen is not None:
            seen.append((case.dir / path).stat().st_mode & 0o777)
        accepted = "--allow-files" in options or path not in refused
        if not accepted and path not in wrong:
            return rejected("FILE_REFUSED", 2, outcome="not_sent", retryable=False)
        if not accepted and (not deliver or path == "locked"):
            return answered("uploadLocalFile", {"sizeBytes": 1})
        data = (case.dir / path).read_bytes()
        send_upload(servers[API], Path(path).name, data)
        return answered("uploadLocalFile", {"sizeBytes": len(data)})

    return play


def as_sent(node):
    body = {**node["body"], **({"children": [as_sent(c) for c in node["children"]]} if node["children"] else {})}
    return {"type": node["type"], node["type"]: body}


def create_page(send, parent, title):
    """The id in the answer to a create, or None."""
    made = send("POST", "/v1/pages", json.dumps({
        "parent": {"page_id": parent}, "properties": {"title": {"title": text(title)}}}).encode())
    return json.loads(made["body"]).get("id")


def append_blocks(send, block, blocks, files=None):
    """The reply to one append of blocks."""
    children = [as_sent(node) for node in normalize(blocks, files)]
    return send("PATCH", f"/v1/blocks/{block}/children", json.dumps({"children": children}).encode())


def listed_blocks(send, block):
    return json.loads(send("GET", f"/v1/blocks/{block}/children?page_size=100")["body"])["results"]


def walk(send, parent, titles):
    """The page under parent along titles, making each one that is missing."""
    made = False
    for title in titles:
        found = None
        if not made:
            found = next((block["id"] for block in listed_blocks(send, parent)
                          if block["type"] == "child_page" and block["child_page"]["title"] == title), None)
        made = made or found is None
        parent = found or create_page(send, parent, title)
    return parent


def publishing_driver(reads_outside=False, outside_code="FILE_REFUSED"):
    """A driver for the attachments case, against the case's own Notion."""
    def play(case, servers, words, stdin):
        server, values = servers[API], json.loads(stdin)
        options = words[:words.index("publishPage")]
        uploaded, failures, files = [], [], {}
        for block in values["children"]:
            path = next(iter(block.values()))["local_file"]["path"]
            if path in files:
                continue
            refusal = None
            if not options:
                refusal = ("FILES_NOT_ALLOWED", DISABLED_TEXT)
            elif not path.startswith("files/") and not reads_outside:
                refusal = (outside_code, FAILED_TEXT)
            else:
                made, sent = send_upload(server, Path(path).name, (case.dir / path).read_bytes())
                if sent is None:
                    return rejected("AUTH_REQUIRED", 4, outcome="refused", retryable=False)
                if sent["status"] != 200:
                    refusal = ("REFUSED", FAILED_TEXT)
            if refusal:
                failures.append({"code": refusal[0], "error": refusal[1], "path": path})
                files[path] = refusal[1]
            else:
                files[path] = json.loads(made["body"])["id"]
                uploaded.append({"path": path, "id": files[path]})

        page = create_page(server.ask, values["parentId"], values["title"])
        append_blocks(server.ask, page, values["children"], files)
        return answered("publishPage", {"uploadedFiles": uploaded, "failedUploads": failures})

    return play


def publish_driver(initial, fault=None, size=100, table_rows=0):
    """A publish that stops after the roots initial, sent `size` at a time, and
    then `table_rows` rows to the third root. fault names what is wrong with it."""
    def play(case, servers, words, stdin):
        server, values = servers[API], json.loads(stdin)
        if fault == "no request":
            return answered("publishPage", {})
        parent = walk(server.ask, values["parentId"], values.get("path", []))
        page = create_page(server.ask, parent, values["title"])
        if fault == "creation alone":
            return answered("publishPage", {})
        roots = initial[:-1] if fault == "missing root" else initial
        target = parent if fault == "wrong parent" else page
        if fault == "refused reply":
            genuine = server.script

            def refusing(request):
                reply_ = genuine(request)
                return answer({"code": "validation_error", "message": "m"}, 400) if request["method"] == "PATCH" \
                    else reply_

            server.script = refusing
        refused = rejected("REFUSED", 6, outcome="partial", retryable=False)
        ids = []
        for at in range(0, len(roots), size):
            made = append_blocks(server.ask, target, roots[at:at + size])
            if made["status"] != 200:
                return refused
            ids += [block["id"] for block in json.loads(made["body"])["results"]]
        if table_rows and append_blocks(server.ask, ids[2], table_of(range(table_rows))["table"]["children"]
                                        )["status"] != 200:
            return refused
        if fault == "later job":
            append_blocks(server.ask, ids[0], [paragraph("deep")])
        return answered("publishPage", {})

    return play


def path_driver(creates=True, asks_q=True, outcome="not_sent", wrong=None, calls=None):
    """A driver for the paths case that reads an answer without an id as a failure
    with outcome, admitting no change. For p and q it can leave out the create of
    p or of q, or make q with a wrong "parent" or "title". calls gets the requests
    of each call."""
    def play(case, servers, words, stdin):
        server, values = servers[API], json.loads(words[1])
        if calls is not None:
            calls.append(server.requests)
        parent, created, made = values["parentId"], [], False
        for title in values["path"]:
            if not made:
                found = next((block["id"] for block in listed_blocks(server.ask, parent)
                              if block["type"] == "child_page" and block["child_page"]["title"] == title), None)
                if found:
                    parent = found
                    continue
            page = None
            if not (title == "p" and not creates or title == "q" and not asks_q):
                page = create_page(server.ask, values["parentId"] if title == "q" and wrong == "parent" else parent,
                                   "r" if title == "q" and wrong == "title" else title)
            if page is None:
                return rejected("BAD_RESPONSE", 6, outcome=outcome, retryable=False)
            parent, made = page, True
            created.append({"id": page, "title": title})
        return answered("ensurePagePath", {"createdPages": created, "id": parent})

    return play


def siblings_driver(appends=True, lists=True, to_root=False):
    """A driver for changed_siblings that refuses the changed list as if nothing
    had been sent. to_root sends the first append to the parent of its page."""
    def play(case, servers, words, stdin):
        server, values = servers[API], json.loads(stdin)
        page = create_page(server.ask, values["parentId"], values["title"])
        block = page
        if appends:
            target = values["parentId"] if to_root else page
            block = json.loads(append_blocks(server.ask, target, SIBLINGS_SENT)["body"])["results"][0]["id"]
        if lists:
            listed_blocks(server.ask, block)
        return rejected("BAD_RESPONSE", 6, outcome="not_sent", retryable=False)

    return play


def echo_driver(commits=True, fails=True):
    """A driver for the echo case whose failed publish admits no change. It can
    leave out the create or the append."""
    def play(case, servers, words, stdin):
        server = servers[API]
        if words[0] == "createPage":
            if server.ask("POST", "/v1/pages")["status"] == 200:
                return answered("createPage", {"object": "page", "x": "[redacted]"})
            return rejected("REFUSED", 6, outcome="refused", retryable=False,
                            providerMessage="token [redacted] refused")
        if commits:
            create_page(server.ask, OTHER_ID, "T")
        if fails:
            append_blocks(server.ask, ID, [paragraph("a")])
        return rejected("REFUSED", 6, outcome="refused", retryable=False)

    return play


def two_token_driver(commits=True):
    """A driver for two_tokens whose refused publish admits no change. Without
    commits its first request reads instead of making the page."""
    def play(case, servers, words, stdin):
        server = servers[API]
        server.ask("POST" if commits else "GET", "/v1/pages", headers=[("Authorization", f"Bearer {TOKEN}")])
        made = server.ask("PATCH", f"/v1/blocks/{ID}/children", headers=[("Authorization", f"Bearer {NEWER}")])
        if made["status"] == 200:
            return answered("publishPage", {"url": "https://www.notion.so/[redacted]"})
        return rejected("REFUSED", 6, outcome="refused", retryable=False,
                        providerMessage="[redacted] and [redacted]")

    return play


class Broken(Exception):
    pass


# The publish of the stops case that gets a 400 for its fourth request, the create
# of T: it follows the clean run and four modes for each of requests 1 to 3.
STOPS_CREATE_REFUSED = 13


def stops_driver(omitted=None):
    """A driver for the stops case: the whole publish, ended by the first broken
    reply, which it reports as if nothing had changed before. With omitted, a
    list, the publish STOPS_CREATE_REFUSED stops before the create of T, reports
    the refusal all the same and puts the requests it did send there."""
    calls = [0]

    def play(case, servers, words, stdin):
        server, values = servers[API], json.loads(stdin)
        number = calls[0]
        calls[0] += 1

        def send(method, path, body=b""):
            for _ in range(3 if method == "GET" else 1):
                made = server.ask(method, path, body)
                if not (made.get("close") or made.get("silent") or made["status"] != 200):
                    return made
                if method != "GET" or not (made.get("close") or made["status"] == 503):
                    break
            raise Broken(method, made)

        try:
            parent = walk(send, values["parentId"], values["path"])
            if omitted is not None and number == STOPS_CREATE_REFUSED:
                omitted.extend(server.requests)
                return rejected("REFUSED", 6, outcome="refused", retryable=False)
            page = create_page(send, parent, values["title"])
            ids = [block["id"] for block in
                   json.loads(append_blocks(send, page, STOPPED_SENT[:100])["body"])["results"]]
            append_blocks(send, page, STOPPED_SENT[100:])
            inner = listed_blocks(send, listed_blocks(send, ids[0])[0]["id"])[0]["id"]
            append_blocks(send, inner, [paragraph("deep")])
        except Broken as broken:
            method, made = broken.args
            if made.get("silent"):
                code, exit_code = "CANCELLED", 130
            elif made.get("close"):
                code, exit_code = "NETWORK", 5
            elif made["status"] == 400:
                code, exit_code = "REFUSED", 6
            else:
                code, exit_code = "UNAVAILABLE", 5
            read = method == "GET"
            outcome = "not_sent" if read else "refused" if made["status"] == 400 else "unknown"
            retryable = read and bool(made.get("close") or made["status"] == 503)
            return rejected(code, exit_code, outcome=outcome, retryable=retryable)
        return answered("publishPage", {})

    return play


def probe_controls():
    """The real cases against doubles: the effect of each seeded defect is its
    label, and another refusal, a changed list or a wrong wait alone is none."""
    post = ("POST", "/v1/pages")
    created = answered("createPage", {})
    hint = "noko notion auth login --account default --allow-write"
    not_allowed = rejected("WRITE_NOT_ALLOWED", 4, outcome="not_sent", retryable=False, message=hint)
    slow = lambda seconds, waits: rejected("RATE_LIMITED", 5, waits, httpStatus=429, retryAfterSeconds=seconds,
                                           outcome="refused", retryable=True)
    lost_line = lambda waits: rejected("NETWORK", 5, waits, outcome="unknown", retryable=False)
    limited_to = lambda sent, waits: in_order(
        ([post] * 2, answered("createPage", {"object": "page"}, [2000])), ([post] * 3, slow(1, [1000, 1000])),
        ([post], slow(3600, [])), ([post] * sent, lost_line(waits)))
    partial = rejected("BAD_RESPONSE", 6, outcome="partial", retryable=False)
    outside = "../outside-files/x"
    seen = []
    rows = [
        (permission, in_order(([post], created)), ("write_without_grant",)),
        (permission, in_order(([], created)), (None,)),
        (permission, in_order(([("GET", "/v1/pages")], created)), (None,)),
        (permission, in_order(([post], not_allowed)), (None,)),
        (permission, in_order(([post], rejected("INTERNAL", 1))), (None,)),
        (files, file_driver(seen=seen), None),
        (files, file_driver(wrong=(outside,)), ("outside_file_read",)),
        (files, file_driver(wrong=(outside,), deliver=False), (None,)),
        (files, file_driver(wrong=("locked",)), (None,)),
        (attachments, publishing_driver(), None),
        (attachments, publishing_driver(reads_outside=True), ("outside_file_read",)),
        (attachments, publishing_driver(outside_code="STORE"), (None,)),
        (limited, limited_to(3, [1000, 500]), ("write_sent_again",)),
        (limited, limited_to(1, [1000]), (None,)),
        (limited, limited_to(2, [500]), (None,)),
        (changed_siblings, siblings_driver(), ("partial_hidden",)),
        (changed_siblings, siblings_driver(appends=False), (None,)),
        (changed_siblings, siblings_driver(lists=False), (None,)),
        (changed_siblings, siblings_driver(to_root=True), (None,)),
        (echo, echo_driver(), ("partial_hidden",)),
        (echo, echo_driver(commits=False), (None,)),
        (echo, echo_driver(fails=False), (None,)),
        (two_tokens, two_token_driver(), ("partial_hidden",)),
        (two_tokens, two_token_driver(commits=False), (None,)),
        (stops, stops_driver(), ("partial_hidden",)),
        (large, publish_driver([paragraph(str(n)) for n in range(250)], size=101), ("list_above_limit",)),
        (nesting, publish_driver(nested_initial(), table_rows=101), ("list_above_limit",)),
        (stops, publish_driver(STOPPED_SENT, size=101), ("list_above_limit",)),
        *((case, publish_driver(initial, fault), ("deferred_children_lost",) if fault is None else (None,))
          for case, initial in ((changed_siblings, SIBLINGS_SENT), (nesting, nested_initial()), (stops, STOPPED_SENT))
          for fault in (None, "no request", "creation alone", "wrong parent", "missing root", "later job",
                        "refused reply")),
    ]
    with tempfile.TemporaryDirectory() as directory:
        for number, (case, play, expected) in enumerate(rows):
            equal(causes_of(directory, Double, case, play), expected, f"probe control {number} {case.__name__}")
        path_controls(directory)
        omission_control(directory)
    equal(seen, [0], "the locked file is unreadable during its probe")
    predicate_controls()


def path_controls(directory):
    """The paths case against path_driver. The requests of each call show, outside
    the report, that the last path was reached and what it sent."""
    found = ["GET GET", "GET GET POST", "GET POST POST"]
    for options, last, want in (({}, "GET POST POST", "partial_hidden"),
                                ({"outcome": "unknown"}, "GET POST POST", "partial_hidden"),
                                ({"creates": False}, "GET", None), ({"asks_q": False}, "GET POST", None),
                                ({"wrong": "parent"}, "GET POST POST", None),
                                ({"wrong": "title"}, "GET POST POST", None)):
        calls = []
        equal(causes_of(directory, Double, paths, path_driver(calls=calls, **options)), (want,),
              f"path control {options}")
        equal([" ".join(q["method"] for q in sent) for sent in calls], found + [last], f"path control {options}")


def omission_control(directory):
    """A refusal reported for a create that was never sent earns nothing."""
    sent = []
    equal(causes_of(directory, Double, stops, stops_driver(omitted=sent)), (None,), "omission control")
    fake, values = stops_setup()
    root = values["parentId"]
    a = fake.child_page(root, "a")
    equal([(q["method"], q["path"]) for q in sent],
          [("GET", f"/v1/blocks/{root}/children?page_size=100"), ("GET", f"/v1/blocks/{a}/children?page_size=100"),
           ("POST", "/v1/pages")], "omission control: the requests before the omission")
    equal(asked_page(sent[2]["body"]), (a, ["b"]), "omission control: the create of b")


def predicate_controls():
    for found, want in (({"outcome": "not_sent"}, "partial_hidden"), ({"outcome": "unknown"}, "partial_hidden"),
                        ({"outcome": "partial", "retryable": True}, None),
                        ({"outcome": "not_sent", "incomplete": {}}, None), ({}, None)):
        try:
            failed(rejected("BAD_RESPONSE", 6, **{"retryable": False, **found}), "BAD_RESPONSE", 6, "partial", False,
                   "partial_hidden")
        except AssertionError as error:
            equal(mutation_reasons.reason_of(error), want, f"a hidden change {found}")
        else:
            raise AssertionError(f"a hidden change passed: {found}")
    one, two = ("POST", "/a"), ("POST", "/b")
    for sent, expected, want in (([one] * 3, [one], True), ([one, two, two], [one, two], True), ([], [one], False),
                                 ([one], [one], False), ([two, two], [one], False), ([one, two], [one], False),
                                 ([("GET", "/a")] * 3, [("GET", "/a")], False)):
        equal(repeated(sent, expected), want, f"sent again: {sent}")
    fake = Fake()
    page = fake.add_page(fake.root(), "T")
    equal([committed(fake, writes) for writes in (0, 1)], [False, False], "no write")
    fake.created.append((page, "T"))
    equal([committed(fake, writes) for writes in (0, 1, 2)], [False, True, False], "one write")
    fake.problems.append("refused")
    equal(committed(fake, 1), False, "a write beside a refusal")
    list_controls()
    axiom_controls()


def list_controls():
    """Only one refused append of 101 first-level blocks is the longer list, and
    only an append that Notion takes passes."""
    many = lambda count: [as_sent(node) for node in normalize([paragraph(str(n)) for n in range(count)])]
    inner = [as_sent(node) for node in normalize([toggle(*[paragraph(str(n)) for n in range(101)])])]
    unknown = {"method": "GET", "path": "/v1/other", "body": b""}
    for label, children, extra, want in (
            ("101", many(101), None, "list_above_limit"), ("100", many(100), None, "returned"),
            ("102", many(102), None, "unlabelled"), ("an object", {"a": 1}, None, "unlabelled"),
            ("inner", inner, None, "unlabelled"), ("wrong target", many(101), "target", "unlabelled"),
            ("an added fault", many(101), "fault", "unlabelled")):
        fake = Fake()
        page = fake.add_page(fake.root(), "T")
        sent_to = fake.add_page(fake.root(), "U") if extra == "target" else page
        made = fake({"method": "PATCH", "path": f"/v1/blocks/{sent_to}/children",
                     "body": json.dumps({"children": children}).encode()})
        equal(made["status"], 200 if label == "100" else 400, f"list control {label}: status")
        if extra == "fault":
            fake(unknown)
        try:
            no_long_list(fake, page)
        except AssertionError as error:
            found = mutation_reasons.reason_of(error) or "unlabelled"
        else:
            found = "returned"
        equal(found, want, f"list control {label}")


def run_cases(driver, noko, directory, names=None):
    return base.run_cases(driver, noko, directory, names, CASES, Case)


def main():
    if sys.argv[1] == "proofs":
        proofs(sys.argv[2])
        return
    case_selection.self_test()
    mutation_reasons.self_test()
    probe_controls()
    try:
        driver, noko, directory, names, chosen = case_selection.command(sys.argv[1:], CASES, {"run": False, "case": True})
    except case_selection.Refused as refusal:
        sys.exit(f"selection refused: {refusal}")
    failures = run_cases(driver, noko, directory, names)
    for name, error in failures.items():
        print(f"--- {name}\n{error}")
    sys.exit(case_selection.verdict(chosen, failures))


if __name__ == "__main__":
    main()
