from fixture import *


def test(f):
    op = BASE + "batchProcess"
    src = "gs://input-bucket/in/out + 1.pdf"
    dst = "gs://output-bucket/results/approval/"
    dest_key = "results/approval/operation/"
    content = b"%PDF-local-fixture"
    version = "v1"
    scopes = {"buckets.get": limit(), "objects.get": limit(), "objects.list": limit(1000, 100)}
    f.login("store", "reader", scopes, {
        "input": src, "output": dst, "generation": "19", "mimeType": "application/pdf",
        "writerAccount": "writer", "readerAccount": "reader", "protectionSeconds": 600,
        "inputImmutable": True, "exclusiveOutput": True,
    }, "google-storage")
    f.login("reader", "reader", {GET_OPERATION: limit()}, target())
    f.login("writer", "writer", {op: limit()},
            target(processor="scanner", input=src, output=dst, generation="19",
                   storageAccount="store", readerAccount="reader"))
    args = argv("--processor", "scanner", "--gcs-input", src, "--input-generation", "19", "--gcs-output", dst,
                "--storage-account", "store", "--ocr-reader", "reader", "--reader-grant", GET_OPERATION,
                "--storage-grant", "buckets.get", "--storage-grant", "objects.get", "--storage-grant", "objects.list",
                "--allow-paid")
    api_path = f"/{version}/{PROCESSOR}:batchProcess"
    read_path = f"/{version}/{OPERATION}"
    list_path = "/storage/v1/b/output-bucket/o?prefix=results%2Fapproval%2F"
    object_path = "/storage/v1/b/input-bucket/o/in%2Fout%20%2B%201.pdf?ifGenerationMatch=19"
    media_path = object_path + "&alt=media"
    bucket_path = "/storage/v1/b/input-bucket"
    state = {"mode": "empty", "input": "protected", "api": "accept"}
    cat = "type.googleapis.com/google.cloud.documentai.v1."
    shard_body = compact({"shardInfo": {"shardIndex": "0", "shardCount": "1", "textOffset": "0"},
                          "text": "読める", "pages": [{"pageNumber": 1, "layout": {"confidence": 0,
                              "textAnchor": {"textSegments": [{"endIndex": "3"}]}}}]}).encode()
    key = dest_key + "out.json"
    shard_path = "/storage/v1/b/output-bucket/o/results%2Fapproval%2Foperation%2Fout.json?ifGenerationMatch=25&alt=media"
    shard = {"bucket": "output-bucket", "name": key, "generation": "25",
             "contentType": "application/json", "size": str(len(shard_body))}

    def store(request):
        assert request["method"] == "GET" and request["body"] == b""
        assert {k.lower(): v for k, v in request["headers"]}["host"] == STORAGE
        assert {k.lower(): v for k, v in request["headers"]}["authorization"] == f"Bearer {f.token('store')}"
        path = request["path"]
        if path == bucket_path:
            data = {"name": "input-bucket", "versioning": {"enabled": state["input"] == "versioned"}}
            if state["input"] != "missing_retention":
                data["retentionPolicy"] = {"isLocked": True, "retentionPeriod": "999999",
                                           "effectiveTime": "2026-01-01T00:00:00Z"}
            return answer(data)
        if path == object_path:
            if state["input"] == "precondition":
                return answer({}, 412)
            return answer({"bucket": "input-bucket", "name": "in/out + 1.pdf",
                           "generation": "20" if state["input"] == "changed" else "19",
                           "size": str(len(content)), "contentType": "application/pdf",
                           "retentionExpirationTime": "2027-01-01T00:00:00Z"})
        if path == media_path:
            return reply(200, content)
        if path in (list_path, list_path + "&pageToken=repeat"):
            mode = state["mode"]
            if mode == "empty":
                return answer({})
            if mode == "repeat":
                return answer({"nextPageToken": "repeat"})
            if mode == "sibling":
                return answer({"items": [shard | {"name": "results/approval-foreign/out.json"}]})
            if mode == "duplicate":
                return answer({"items": [shard, shard | {"name": dest_key + "two.json"}]})
            return answer({"items": [shard]})
        if path in (shard_path, shard_path.replace("out.json", "two.json")):
            if state["mode"] == "replaced":
                return answer({}, 412)
            return reply(200, shard_body)
        raise AssertionError(path)

    def ocr(request):
        if request["method"] == "POST":
            assert request["path"] == api_path
            assert {k.lower(): v for k, v in request["headers"]}["authorization"] == f"Bearer {f.token('writer')}"
            if state["api"] == "lost":
                return reply(close=True)
            return answer({"name": OPERATION})
        assert request["path"] == read_path and request["method"] == "GET"
        assert {k.lower(): v for k, v in request["headers"]}["authorization"] == f"Bearer {f.token('reader')}"
        mode = state["api"]
        if mode == "wait":
            return answer({"name": OPERATION, "done": False})
        if mode == "terminal_error":
            return answer({"name": OPERATION, "done": True, "error": {"code": 13}})
        return answer({
            "name": OPERATION + "-wrong" if mode == "wrong" else OPERATION, "done": True,
            "response": {"@type": cat + "BatchProcessResponse"},
            "metadata": {"@type": cat + "BatchProcessMetadata", "state": "SUCCEEDED",
                         "individualProcessStatuses": [{"status": {}, "inputGcsSource": src,
                             "outputGcsDestination": "gs://output-bucket/" + dest_key}]},
        })

    f.storage_action, f.api_action = store, ocr
    bad = list(args)
    del bad[-3:-1]
    assert f.command(op, "writer", *bad, "--plan", expected=(2,)) is None
    swapped = list(args)
    swapped[swapped.index("store")] = "reader"
    swapped[swapped.index("reader", swapped.index("--ocr-reader"))] = "store"
    f.command(op, "writer", *swapped, "--plan", expected=(3,))
    assert not f.api.requests and not f.storage.requests
    for problem in ("versioned", "missing_retention", "precondition", "changed"):
        state["input"] = problem
        f.command(op, "writer", *args, "--plan", expected=(1,))
        assert not f.api.requests
    state["input"] = "protected"
    state["mode"] = "normal"
    f.command(op, "writer", *args, "--plan", expected=(1,))
    state["mode"] = "empty"
    start = len(f.storage.requests)
    plan = f.command(op, "writer", *args, "--plan")
    assert plan["destination"] == dst and plan["byteCount"] == len(content)
    assert plan["protectionDeadline"] == NOW + 600
    assert [r["path"] for r in f.storage.requests[start:]] == [bucket_path, object_path, media_path, list_path]
    assert not f.api.requests
    state["input"] = "changed"
    f.command(op, "writer", *args, *confirmation(plan), expected=(1,))
    assert not f.api.requests
    state["input"] = "protected"
    accepted = f.command(op, "writer", *args, *confirmation(plan), expected=(4,))
    assert accepted == {"state": "pending", "operation": OPERATION}
    assert len(f.api.requests) == 1
    assert json.loads(f.api.requests[0]["body"]) == {
        "inputDocuments": {"gcsDocuments": {"documents": [{"gcsUri": src, "mimeType": "application/pdf"}]}},
        "documentOutputConfig": {"gcsOutputConfig": {"gcsUri": dst}},
    }
    status = ("--status", plan["id"])
    f.env["NOKO_OCR_TEST_NOW"] = str(NOW + 601)
    unchanged = len(f.api.requests), len(f.storage.requests)
    assert f.command(op, "writer", *status, expected=(4,)) == accepted
    assert unchanged == (len(f.api.requests), len(f.storage.requests))
    f.env["NOKO_OCR_TEST_NOW"] = str(NOW + 30)
    f.env["NOKO_OCR_TEST_WAIT_MS"] = "450"
    for failure in ("wait", "wrong"):
        state["api"] = failure
        assert f.command(op, "writer", *status, expected=(4,)) == accepted
    f.env.pop("NOKO_OCR_TEST_WAIT_MS")
    state["api"] = "terminal"
    for failure in ("repeat", "sibling", "replaced", "duplicate"):
        state["mode"] = failure
        start = len(f.storage.requests)
        assert f.command(op, "writer", *status, expected=(4,)) == accepted
        observed = [r["path"] for r in f.storage.requests[start:]]
        assert observed[:3] == [bucket_path, object_path, media_path]
        if failure in ("repeat", "sibling"):
            assert not any("out.json" in p for p in observed)
    # A fresh process resumes the authenticated accepted operation.
    state["mode"] = "normal"
    start = len(f.storage.requests)
    result = f.command(op, "writer", *status)
    assert result == {"text": "読める", "pages": [{"pageNumber": 1, "confidence": 0, "spans": [{"start": 0, "end": 3}]}]}
    assert [r["path"] for r in f.storage.requests[start:]] == [
        bucket_path, object_path, media_path, list_path, shard_path, list_path, bucket_path, object_path, media_path]
    assert f.command(op, "writer", *status)["state"] == "succeeded"
    f.command(op, "writer", *args, *confirmation(plan), expected=(1,))
    assert [r["method"] for r in f.api.requests].count("POST") == 1

    def renew_prefix(suffix):
        nonlocal dst, dest_key, list_path
        previous = dst
        dst = f"gs://output-bucket/results/{suffix}/"
        dest_key = f"results/{suffix}/operation/"
        list_path = f"/storage/v1/b/output-bucket/o?prefix=results%2F{suffix}%2F"
        f.login("store", "reader", scopes, {
            "input": src, "output": dst, "generation": "19", "mimeType": "application/pdf",
            "writerAccount": "writer", "readerAccount": "reader", "protectionSeconds": 600,
            "inputImmutable": True, "exclusiveOutput": True,
        }, "google-storage")
        # The replacement must publish the exact role and invalidate the old
        # prefix even while the writer still authorizes that prefix.
        profile = f.run("google", "auth", "status", "--account", "store", "--service", "google-storage:reader")
        assert profile["status"] == "ok" and profile["role"] == "google-storage:reader"
        assert profile["services"] == ["google-storage:reader"] and profile["missing"] == []
        before = len(f.api.requests), len(f.storage.requests)
        f.command(op, "writer", *args, "--plan", expected=(3,))
        assert before == (len(f.api.requests), len(f.storage.requests))
        f.login("writer", "writer", {op: limit()},
                target(processor="scanner", input=src, output=dst, generation="19",
                       storageAccount="store", readerAccount="reader"))
        return tuple(dst if operand == previous else operand for operand in args)

    args = renew_prefix("error")
    state.update(mode="empty", api="accept")
    new_plan = f.command(op, "writer", *args, "--plan")
    f.command(op, "writer", *args, *confirmation(new_plan), expected=(4,))
    state["api"] = "terminal_error"
    before = len(f.storage.requests)
    assert f.command(op, "writer", "--status", new_plan["id"], expected=(1,))["state"] == "failed"
    assert len(f.storage.requests) == before

    args = renew_prefix("lost")
    lost = f.command(op, "writer", *args, "--plan")
    state["api"] = "lost"
    assert f.command(op, "writer", *args, *confirmation(lost), expected=(5,))["state"] == "outcome_unknown"
    assert f.command(op, "writer", "--status", lost["id"], expected=(5,))["state"] == "outcome_unknown"
    f.command(op, "writer", *args, *confirmation(lost), expected=(1,))
    assert [r["method"] for r in f.api.requests].count("POST") == 3

    args = renew_prefix("revoked")
    state["api"] = "accept"
    stale = f.command(op, "writer", *args, "--plan")
    f.run("google", "auth", "refresh", "--account", "store", "--service", "google-storage:reader")
    f.command(op, "writer", *args, *confirmation(stale), expected=(3,))
    assert [r["method"] for r in f.api.requests].count("POST") == 3
    pending = f.command(op, "writer", *args, "--plan")
    f.command(op, "writer", *args, *confirmation(pending), expected=(4,))
    f.run("google", "auth", "logout", "--account", "store", "--service", "google-storage:reader")
    before = len(f.api.requests), len(f.storage.requests)
    assert f.command(op, "writer", "--status", pending["id"], expected=(4,))["state"] == "pending"
    assert before == (len(f.api.requests), len(f.storage.requests))


if __name__ == "__main__":
    main(test)
