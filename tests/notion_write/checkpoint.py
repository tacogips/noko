"""Offline checkpoint fixtures. Event pipes cut at real journal boundaries."""

import json
import os
import select
import signal
import subprocess
import threading

import check as base
from fake_notion import Fake
from mutation_reasons import refuse

KEY = "0123456789abcdef" * 2
CANARY = "checkpoint-content-private-12839"
COUNTS = [100, 100, 1]


def paragraph(text):
    return {"type": "paragraph", "paragraph": {"rich_text": [{"type": "text", "text": {"content": text}}]}}


def fixture(c, page_size=17, children=None, key=KEY):
    fake = Fake(page_size, checkpoint=True)
    target = fake.add_page(fake.root(), "Checkpoint page")
    baseline = paragraph("baseline-" + CANARY)
    fake.store(target, [baseline])
    children = children if children is not None else [paragraph(f"{CANARY}-{i}") for i in range(201)]
    arguments = {"requestId": key, "pageId": target, "children": children}
    c.canaries.update({KEY.encode(), CANARY.encode()})
    return fake, target, [baseline, *children], arguments


def command(c, server, args, *, barrier=None, ordinal=0, reached=0, release=0, account="default", extra=(), root=None):
    config = c.config({base.API: server})
    options = json.loads(config.read_text())
    options.update(checkpoint=str(root or c.dir))
    if barrier:
        options.update(barrier=barrier, ordinal=ordinal, reached=reached, release=release)
    config.write_text(json.dumps(options))
    data = args if isinstance(args, bytes) else json.dumps(args).encode()
    return [str(c.run.driver), str(config), "cli", "--account", account, *extra, "publishPage", "-"], data


def run(c, server, args, **kwargs):
    argv, data = command(c, server, args, **kwargs)
    done = c.process(argv, data)
    base.require(done.returncode != 70 and done.returncode >= 0, "driver exited abnormally")
    return base.Result(done.returncode, done.stdout, done.stderr)


def cut(c, server, args, event, ordinal, action=None, sig=signal.SIGKILL, broken_output=False):
    with base.pipes() as ends:
        observed, reached = ends.pipe()
        release, resume = ends.pipe()
        stdout = subprocess.PIPE
        if broken_output:
            reader, stdout = ends.pipe()
            ends.shut(reader)
        argv, data = command(c, server, args, barrier=event, ordinal=ordinal, reached=reached, release=release)
        with base.owned(lambda: subprocess.Popen(argv, cwd=c.dir, env=c.environment(c.dir), stdin=subprocess.PIPE,
                                                stdout=stdout, stderr=subprocess.PIPE,
                                                pass_fds=(reached, release))) as proc:
            ends.shut(reached)
            ends.shut(release)
            if broken_output:
                ends.shut(stdout)
            base.feed(proc.stdin, data, base.REAP_LIMIT)
            proc.stdin = None
            base.require(select.select([observed], [], [], base.PROCESS_LIMIT)[0], "checkpoint event timed out")
            base.equal(os.read(observed, 1), b"\1", f"checkpoint event {event} {ordinal}")
            if action:
                action()
            if sig:
                proc.send_signal(sig)
            if sig != signal.SIGKILL:
                os.write(resume, b"\1")
            out, err = proc.communicate(timeout=base.PROCESS_LIMIT)
        c.clean(out or b"", err)
        c.seen += [out or b"", err]
        if sig == signal.SIGKILL:
            base.equal((proc.returncode, out), (-signal.SIGKILL, b""), "cut before output")
            return None
        return base.Result(proc.returncode, out or b"", err)


def progress(result, page, blocks=201, calls=3):
    value = result.data["publishPage"]
    base.equal((value["pageId"], value["blocks"], value["appendRequests"]), (page, blocks, calls), "cumulative progress")
    return value


def verify(candidate, target, blocks, counts=COUNTS):
    base.equal(candidate.appends, counts, "accepted chunks")
    ids = candidate.nodes[target]["children"]
    base.equal([candidate.block_object(i)["type"] for i in ids], [b["type"] for b in blocks], "ordered types")
    base.equal([candidate.nodes[i]["body"] for i in ids], [b[b["type"]] for b in blocks], "ordered content")
    base.equal(len(set(ids)), len(ids), "distinct IDs")
    return ids


def files(c):
    for journal in (c.dir / "notion-publish").iterdir():
        base.require(journal.is_file() and journal.stat().st_mode & 0o777 == 0o600, "journal mode")
        c.clean(journal.name.encode(), journal.read_bytes())


def notion_chunk_reopen(c):
    c.put()
    normal, target, wanted, args = fixture(c)
    with c.server(script=normal) as server:
        first = run(c, server, args)
        if base.refused_with(first, "INVALID_ARGUMENT", 2) and not server.requests:
            raise AssertionError("checkpoint opt-in refused before any request")
        expected = progress(first, target)
        completed = run(c, server, {**args, "resume": True})
        base.equal(progress(completed, target), expected, "completed replay")
        base.require(base.refused_with(run(c, server, args), "INVALID_ARGUMENT", 2), "start on occupied ID")
    ids = verify(normal, target, wanted)
    base.equal(len(normal.attempts), 3, "three PATCHes including completed replay")

    recovered, target, wanted, args = fixture(c, key="2" * 32)
    resume = {**args, "resume": True}
    with c.server(script=recovered) as server:
        cut(c, server, args, "ack", 1)
        base.equal(recovered.appends, [100, 100], "cut after two accepted chunks")
        resumed = run(c, server, resume)
        base.equal(progress(resumed, target), expected, "reopened progress")
        base.equal(progress(run(c, server, resume), target), expected, "second completed replay")
    base.equal(verify(recovered, target, wanted), ids, "same IDs")
    base.equal(recovered.attempts, normal.attempts, "exact PATCH bodies by ordinal")
    files(c)


def lost_reply(request, fake):
    result = fake(request)
    if request["method"] == "PATCH" and len(fake.attempts) == 1:
        return {"close": True}
    return result


def repeated_issue(fake):
    return len(fake.attempts) == 2 and fake.attempts[0] == fake.attempts[1] and fake.appends == [100, 100]


def notion_chunk_lost_reply(c):
    c.put()
    fake, _, _, args = fixture(c)
    with c.server(script=lambda req: lost_reply(req, fake)) as server:
        result = run(c, server, args)
        base.require(base.refused_with(result, "NETWORK", 5, outcome="unknown", retryable=False), "lost first reply")
        base.equal(fake.appends, [100], "first reply lost after commit")
        result = run(c, server, {**args, "resume": True})
        refuse("checkpoint_repeated_issue",
               repeated_issue(fake),
               "reopened unresolved issue sent a second PATCH after commit")
        base.require(base.refused_with(result, "CHECKPOINT_PENDING", 1, outcome="unknown", retryable=False),
                     "reopen of issued ordinal")
        base.equal(len(fake.attempts), 1, "no repeat after lost reply")
    files(c)


def notion_chunk_cuts(c):
    c.put()
    for index, event, ordinal, count in ((1, "issue", 0, 0), (2, "response", 0, 1), (3, "ack", 2, 3),
                                          (4, "response", 1, 2), (5, "ack", 2, 3)):
        fake, target, wanted, args = fixture(c, key=f"{index:032x}")
        resume = {**args, "resume": True}
        with c.server(script=fake) as server:
            if index == 5:
                result = cut(c, server, args, event, ordinal, sig=None, broken_output=True)
                base.equal(result.code, 1, "failed output after final Ack")
            else:
                cut(c, server, args, event, ordinal)
            base.equal(fake.appends, COUNTS[:count], f"cut {event} {ordinal}")
            seen = len(server.requests)
            result = run(c, server, resume)
            if event == "ack":
                progress(result, target)
                verify(fake, target, wanted)
            else:
                outcome = "partial" if ordinal else "unknown"
                e = result.error("CHECKPOINT_PENDING", 1)
                base.equal((e["outcome"], e["retryable"]), (outcome, False), "fenced cut outcome")
                if ordinal:
                    base.equal(e["incomplete"]["blocks"], 100, "only proven progress")
                base.equal(len(server.requests), seen, "pending restart uses no network")
            base.equal(len(fake.attempts), count, "exact writes after cut and resume")
    files(c)


def notion_chunk_refusals(c):
    c.put()
    fake, target, _, valid = fixture(c)
    with c.server(script=fake) as server:
        malformed = [
            {**valid, "requestId": None}, {**valid, "requestId": "A"*32}, {**valid, "resume": False},
            {**valid, "resume": None}, {**valid, "title": None}, {**valid, "parentId": None},
            {**valid, "path": None}, {**valid, "children": []}, {**valid, "pageId": None},
            {**valid, "children": [dict(paragraph("x"), resume=True)]},
            {**valid, "children": [{"image": {"type": "file_upload", "file_upload": {"id": target}}}]},
            {**valid, "children": [{"paragraph": {"children": [paragraph("x")]}}]},
            {**valid, "children": [{"paragraph": {"rich_text": [{"type": "mention", "text": {"content": "x"}}]}}]},
            {"resume": True, "pageId": target, "children": [paragraph("x")]},
            json.dumps(valid).encode()[:-1] + b', "reque\\u0073tId": null}',
            b'{"requestId":"' + KEY.encode() + b'","pageId":"' + target.encode()
            + b'","children":[{"paragraph":{"ri\\u0063h_text":[],"rich_text":[]}}]}',
        ]
        for args in malformed:
            run(c, server, args).error("INVALID_ARGUMENT", 2)
        run(c, server, valid, extra=("--allow-files", str(c.dir))).error("INVALID_ARGUMENT", 2)
        run(c, server, {**valid, "resume": True}).error("CHECKPOINT_STORE", 1)
        run(c, server, valid, account="missing").error("AUTH_REQUIRED", 4)
        c.put("work", write=False)
        run(c, server, valid, account="work").error("WRITE_NOT_ALLOWED", 4)
        base.equal(len(server.requests), 0, "invalid starts and unknown resumes have no requests")
        base.require(not (c.dir / "notion-publish").exists(), "refusals leave no journal")
        block = {"object": "block", "paragraph": paragraph("shorthand")["paragraph"]}
        progress(run(c, server, {**valid, "children": [block]}), target, 1, 1)
        base.equal(json.loads(fake.attempts[0])["children"], [
            {**paragraph("shorthand"), "object": "block"}], "optional object and inferred type")


def missing_ack(result, fake, attempts):
    return (base.refused_with(result, "CHECKPOINT_PENDING", 1, outcome="unknown", retryable=False)
            and fake.appends == [1] and fake.attempts == attempts and len(attempts) == 1)


def notion_chunk_skipped_ack(c):
    c.put()
    fake, target, wanted, args = fixture(c, children=[paragraph(CANARY)])
    with c.server(script=fake) as server:
        cut(c, server, args, "ack", 0)
        attempts = list(fake.attempts)
        result = run(c, server, {**args, "resume": True})
        refuse("checkpoint_ack_missing", missing_ack(result, fake, attempts),
               "the synced acknowledgement event did not leave durable progress")
        progress(result, target, 1, 1)
        verify(fake, target, wanted, [1])
        base.equal(fake.attempts, attempts, "completed replay makes no new attempt")
    files(c)


def notion_chunk_byte_cuts(c):
    c.put()
    children = [
        {"type": "paragraph",
         "paragraph": {"rich_text": paragraph(str(i) * 2000)["paragraph"]["rich_text"] * 100}}
        for i in range(3)
    ]
    fake, target, wanted, args = fixture(c, page_size=1, children=children)
    with c.server(script=fake) as server:
        cut(c, server, args, "ack", 0)
        resume = {**args, "resume": True}
        edited = json.loads(json.dumps(resume))
        edited["children"][2]["paragraph"]["rich_text"][0]["text"]["content"] = "!" * 2000
        before = len(server.requests)
        run(c, server, edited).error("CHECKPOINT_STORE", 1)
        run(c, server, {**resume, "pageId": fake.root() + "f"}).error("INVALID_ARGUMENT", 2)
        run(c, server, {**resume, "pageId": fake.add_page(fake.root(), "other")}).error("CHECKPOINT_STORE", 1)
        base.equal(len(server.requests), before, "changed bindings have no requests")
        progress(run(c, server, resume), target, 3, 3)
    verify(fake, target, wanted, [1, 1, 1])
    base.require(all(200_000 < len(body) < 210_000 for body in fake.attempts), "byte-driven cuts")


def notion_chunk_receipts(c):
    c.put()
    for i, defect in enumerate(("missing", "extra", "wrong-type", "body", "alias", "children", "unknown-children", "parent")):
        fake, page, _, args = fixture(c, key=f"{i:032x}", children=[paragraph(str(k)) for k in range(101)])
        previous = []

        def script(request):
            response = fake(request)
            if request["method"] != "PATCH":
                return response
            receipt = json.loads(response["body"])
            items = receipt["results"]
            if len(fake.appends) == 1:
                previous.append(items[0]["id"])
                return response
            if defect == "missing":
                items.clear()
            elif defect == "extra":
                items.append(dict(items[0]))
            elif defect == "wrong-type":
                items[0]["type"] = "quote"
            elif defect == "body":
                items[0]["paragraph"] = paragraph("edited")["paragraph"]
            elif defect == "alias":
                items[0]["id"] = previous[0].replace("-", "").upper()
                items[0]["paragraph"] = paragraph("100")["paragraph"]
            elif defect == "children":
                items[0]["has_children"] = True
            elif defect == "unknown-children":
                items[0].pop("has_children")
            else:
                items[0]["parent"] = {"type": "page_id", "page_id": base.ID}
            return base.answer(receipt)

        with c.server(script=script) as server:
            err = run(c, server, args).error("BAD_RESPONSE", 6)
            base.equal((err["outcome"], err["retryable"], err["incomplete"]["blocks"]),
                       ("partial", False, 101), defect)
            base.equal(fake.appends, [100, 1], "malformed receipt follows two successful effects")
            n = len(server.requests)
            err = run(c, server, {**args, "resume": True}).error("CHECKPOINT_PENDING", 1)
            base.equal((err["outcome"], err["retryable"], err["incomplete"]["blocks"]),
                       ("partial", False, 100), "durable counts only")
            base.equal(len(server.requests), n, "pending makes no requests")

    fake, page, _, args = fixture(c, key="f"*32, children=[paragraph("x")])
    with c.server(script=fake) as server:
        def edit_after_reply():
            child = fake.nodes[page]["children"][-1]
            fake.nodes[child]["body"] = paragraph("conflict")["paragraph"]
        result = cut(c, server, args, "response", 0, action=edit_after_reply, sig=None)
        err = result.error("BAD_RESPONSE", 6)
        base.equal((err["outcome"], err["incomplete"]["blocks"]), ("partial", 1), "GET must verify before Ack")
        run(c, server, {**args, "resume": True}).error("CHECKPOINT_PENDING", 1)
        base.equal(len(fake.attempts), 1, "bad verified remote suffix fences the send")


def notion_chunk_remote(c):
    c.put()
    fake, page, wanted, args = fixture(c, page_size=1, children=[paragraph("one"), paragraph("two")])
    ids = fake.nodes[page]["children"]
    mode = ""

    def script(request):
        response = fake(request)
        if mode == "cursor" and request["method"] == "GET":
            body = json.loads(response["body"])
            body.update(has_more=True, next_cursor="c1")
            return base.answer(body)
        if mode == "alias" and request["method"] == "GET" and "start_cursor=c1" in request["path"]:
            body = json.loads(response["body"])
            body["results"][0]["id"] = ids[0].replace("-", "").upper()
            return base.answer(body)
        return response

    with c.server(script=script) as server:
        progress(run(c, server, args), page, 2, 1)
        resume = {**args, "resume": True}
        original = list(ids)
        extra = fake.add("paragraph", paragraph("two")["paragraph"])
        for changed in ([*ids[:2]], [ids[1], ids[0], ids[2]], [*ids, extra], [*ids[:2], extra]):
            ids[:] = changed
            run(c, server, resume).error("BAD_RESPONSE", 6)
            ids[:] = original
        node = fake.nodes[ids[1]]
        node["body"] = paragraph("edited")["paragraph"]
        run(c, server, resume).error("BAD_RESPONSE", 6)
        node["body"] = {"color": "default", "rich_text": [
            {"type": "text", "text": {"content": "o", "link": None}, "annotations": {"bold": False}},
            {"type": "text", "text": {"content": "ne"}, "plain_text": "ne", "href": None},
        ]}
        progress(run(c, server, resume), page, 2, 1)
        node["body"]["rich_text"][1]["annotations"] = {"bold": True}
        run(c, server, resume).error("BAD_RESPONSE", 6)
        node["body"] = paragraph("one")["paragraph"]
        for mode in ("alias", "cursor"):
            run(c, server, resume).error("BAD_RESPONSE", 6)
        mode = ""
        verify(fake, page, wanted, [2])
        base.equal(len(fake.attempts), 1, "remote drift never appends")


def notion_chunk_authority(c):
    c.put()
    c.put("work")
    fake, page, _, args = fixture(c, children=[paragraph("x")])
    with c.server(script=fake) as server:
        progress(run(c, server, args), page, 1, 1)
        resume = {**args, "resume": True}
        n = len(server.requests)
        run(c, server, resume, account="work").error("CHECKPOINT_STORE", 1)
        other = c.dir / "other"
        other.mkdir(mode=0o700)
        run(c, server, resume, root=other).error("CHECKPOINT_STORE", 1)
        c.put()
        run(c, server, resume).error("CHECKPOINT_STORE", 1)
        c.put(write=False)
        run(c, server, resume).error("WRITE_NOT_ALLOWED", 4)
        base.equal(len(server.requests), n, "authority mismatch rejected before GET")

    c.put()
    fake, _, _, args = fixture(c, page_size=1, children=[paragraph("x")], key="3"*32)
    target = args["pageId"]
    fake.store(target, [paragraph("another sibling")])

    def revoke(request):
        answer = fake(request)
        if request["method"] == "GET":
            base.require(c.notion("auth", "logout").code == 0, "revoke from the private fixture")
        return answer

    with c.server(script=revoke) as server:
        run(c, server, args).error("AUTH_REQUIRED", 4)
        base.equal(len(server.requests), 1, "revoked before second GET")

    c.put()
    fake, _, _, args = fixture(c, children=[paragraph("x")], key="4"*32)
    with c.server(script=fake) as server:
        result = cut(c, server, args, "issue", 0, action=c.put, sig=None)
        err = result.error("CHECKPOINT_STORE", 1)
        base.equal((err["outcome"], err["retryable"]), ("not_sent", False), "new login before PATCH")
        base.equal(base.request_lines(server)[0][0], "GET", "baseline was read with the old login")
        base.equal(len(server.requests), 1, "the replacement login made no request")


def notion_chunk_refused_cancelled(c):
    c.put()
    for status, code, exit_code in ((401, "AUTH_REQUIRED", 4), (429, "RATE_LIMITED", 5)):
        fake, _, _, args = fixture(c, children=[paragraph("x")], key=f"{status:032x}")

        def refuse_patch(request):
            if request["method"] == "PATCH":
                # Refreshing the saved login cannot authorize another attempt.
                if status == 401:
                    c.put(token=base.NEWER)
                return base.answer({"object": "error", "code": "rate_limited", "message": CANARY},
                                   status=status, headers=[("Retry-After", "1")])
            return fake(request)

        with c.server(script=refuse_patch) as server:
            result = run(c, server, args)
            err = result.error(code, exit_code)
            base.equal((err["outcome"], err["retryable"]), ("refused", False), "HTTP refusal is fenced")
            base.equal([q["method"] for q in server.requests], ["GET", "PATCH"], "no transport retry")
            base.equal(result.waits, [], "no retry delay")
    fake, _, _, args = fixture(c, children=[paragraph("x")], key="8"*32)
    with c.server(script=fake) as server:
        result = cut(c, server, args, "issue", 0, sig=signal.SIGINT)
        err = result.error("CANCELLED", 130)
        base.equal((err["outcome"], err["retryable"]), ("not_sent", False), "cancel before transport")
        base.equal([q["method"] for q in server.requests], ["GET"], "no PATCH after cancel")

    fake, _, _, args = fixture(c, children=[paragraph("x")], key="9"*32)
    reached = threading.Event()

    def hold(request):
        response = fake(request)
        if request["method"] == "PATCH":
            reached.set()
            return base.reply(silent=True)
        return response

    with c.server(script=hold) as server:
        argv, data = command(c, server, args)
        with base.owned(lambda: subprocess.Popen(argv, cwd=c.dir, env=c.environment(c.dir),
                                                stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                                stderr=subprocess.PIPE)) as proc:
            base.feed(proc.stdin, data, base.REAP_LIMIT)
            proc.stdin = None
            base.require(reached.wait(base.PROCESS_LIMIT), "PATCH reached the server")
            proc.send_signal(signal.SIGINT)
            out, err = proc.communicate(timeout=base.PROCESS_LIMIT)
        c.clean(out, err)
        c.seen += [out, err]
        result = base.Result(proc.returncode, out, err)
        error = result.error("CANCELLED", 130)
        base.equal((error["outcome"], error["retryable"]), ("unknown", False), "cancel during IO")
        run(c, server, {**args, "resume": True}).error("CHECKPOINT_PENDING", 1)
        base.equal(fake.appends, [1], "cancelled send is fenced")


def notion_chunk_storage(c):
    c.put()
    fake, page, _, args = fixture(c, children=[paragraph("x")])
    with c.server(script=fake) as server:
        # Ready after the first Ack; resume must hold the same inode throughout.
        cut(c, server, args, "ack", 0)
        resume = {**args, "resume": True}
        # A new stopped start supplies a ready prefix. The competing resume
        # runs while the first resume still owns the durable record.
        larger, _, _, new = fixture(c, key="2"*32)
        with c.server(script=larger) as racing:
            cut(c, racing, new, "ack", 0)
            later = {**new, "resume": True}

            def compete_later():
                n = len(racing.requests)
                run(c, racing, later).error("CHECKPOINT_STORE", 1)
                base.equal(len(racing.requests), n, "contender cannot send")

            cut(c, racing, later, "issue", 1, action=compete_later)
            run(c, racing, later).error("CHECKPOINT_PENDING", 1)
            base.equal(larger.appends, [100], "owner dies after durable Issue and before send")

        progress(run(c, server, resume), page, 1, 1)
        folder = c.dir / "notion-publish"
        journal = min(folder.iterdir(), key=lambda p: p.stat().st_size)
        original = journal.read_bytes()
        n = len(server.requests)
        for corrupted in (b"", original[:-1], original + b"x", original[:13] + b"\xff" + original[14:]):
            journal.write_bytes(corrupted)
            run(c, server, resume).error("CHECKPOINT_STORE", 1)
        journal.write_bytes(original)
        journal.chmod(0o644)
        run(c, server, resume).error("CHECKPOINT_STORE", 1)
        journal.chmod(0o600)
        link = folder / "second-name"
        os.link(journal, link)
        run(c, server, resume).error("CHECKPOINT_STORE", 1)
        link.unlink()
        saved = journal.with_suffix(".saved")
        journal.rename(saved)
        journal.symlink_to(saved)
        run(c, server, resume).error("CHECKPOINT_STORE", 1)
        journal.unlink()
        saved.rename(journal)
        folder.chmod(0o755)
        run(c, server, resume).error("CHECKPOINT_STORE", 1)
        folder.chmod(0o700)
        base.equal(len(server.requests), n, "bad storage rejects before a request")

    fake, _, _, args = fixture(c, children=[paragraph("x")], key="6"*32)
    with c.server(script=fake) as server:
        def replace_directory():
            folder.rename(c.dir / "moved")
            folder.mkdir(mode=0o700)
        result = cut(c, server, args, "issue", 0, action=replace_directory, sig=None)
        result.error("CHECKPOINT_STORE", 1)
        base.equal([r["method"] for r in server.requests], ["GET"], "replacement fences the held journal")


def predicate_controls():
    pending = base.Result(1, json.dumps({
        "data": None, "ok": False, "errors": [
            {"code": "CHECKPOINT_PENDING", "outcome": "unknown", "retryable": False}]}).encode(), b"")
    fake = Fake()
    for counts, attempts, want in (([1], [b"chunk"], True), ([], [b"chunk"], False),
                                  ([1], [b"chunk", b"chunk"], False), ([1], [b"other"], False)):
        fake.appends, fake.attempts = counts, attempts
        base.equal(missing_ack(pending, fake, [b"chunk"]), want, "missing Ack exact predicate")
    for counts, attempts, want in (([100, 100], [b"chunk", b"chunk"], True),
                                  ([100, 100], [b"chunk", b"other"], False),
                                  ([100], [b"chunk", b"chunk"], False),
                                  ([100, 100, 100], [b"chunk"] * 3, False)):
        fake.appends, fake.attempts = counts, attempts
        base.equal(repeated_issue(fake), want, "repeated Issue exact predicate")
