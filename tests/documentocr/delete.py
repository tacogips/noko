from fixture import *


def test(f):
    op = BASE + "dataset.batchDeleteDocuments"
    project = target("v1beta3", processor="scanner", readerAccount="reader")
    f.login("deleter", "deleter", {op: limit(100)}, project)
    f.login("reader", "reader", {GET_OPERATION: limit()}, target("v1beta3"))
    f.login("other-reader", "reader", {GET_OPERATION: limit()}, target("v1beta3"))
    f.login("writer", "writer", {BASE + "batchProcess": limit()},
            target("v1beta3", processor="scanner", input="gs://input-bucket/in/report.pdf",
                   output="gs://output-bucket/results/run/", generation="19", storageAccount="store",
                   readerAccount="reader"))
    version = ("--version", "v1beta3")
    base = (*version, *argv("--processor", "scanner", "--ocr-reader", "reader", "--reader-grant", GET_OPERATION))
    one = {"unmanagedDocId": {"docId": "a"}, "revisionRef": {"revisionId": "9"}}
    two = {"unmanagedDocId": {"docId": "b"}, "revisionRef": {"revisionId": "2"}}
    # The CLI requires distinct aliases before checking a credential's role.
    f.command(op, "reader", *base, "--documents", compact([one]), "--plan", expected=(2,))
    for account in ("other-reader", "writer"):
        f.command(op, account, *base, "--documents", compact([one]), "--plan", expected=(3,))
    operands = (*version, *argv("--processor", "scanner"), "--documents", compact([one]), "--plan")
    f.command(op, "deleter", *operands, expected=(3,))
    f.command(op, "deleter", *operands, "--ocr-reader", "reader", expected=(2,))
    f.command(op, "deleter", *operands, "--ocr-reader", "other-reader", "--reader-grant", GET_OPERATION,
              expected=(3,))
    assert not f.api.requests and not f.storage.requests
    for arr in ([], [one, one], [{"unmanagedDocId": {"docId": "../other"}, "revisionRef": {"revisionId": "9"}}]):
        f.command(op, "deleter", *base, "--documents", compact(arr), "--plan", expected=(2,))
    plan = f.command(op, "deleter", *base, "--documents", compact([two, one]), "--plan")
    assert plan["count"] == 2
    for arr in ([one], [one, two, {"unmanagedDocId": {"docId": "c"}, "revisionRef": {"revisionId": "2"}}]):
        f.command(op, "deleter", *base, "--documents", compact(arr), *confirmation(plan), expected=(1,))
    assert not f.api.requests
    f.api_action = lambda request: answer({"name": OPERATION})
    assert f.command(op, "deleter", *base, "--documents", compact([one, two]), *confirmation(plan),
                     expected=(4,)) == {"state": "pending", "operation": OPERATION}
    assert len(f.api.requests) == 1
    sent = f.api.requests[0]
    assert sent["path"] == f"/v1beta3/{PROCESSOR}/dataset:batchDeleteDocuments" and sent["method"] == "POST"
    payload = json.loads(sent["body"])
    assert payload == {"datasetDocuments": {"individualDocumentIds": {"documentIds": [one, two]}}}
    assert f.api.header_values("Authorization") == [[f"Bearer {f.token('deleter')}"]]
    base_type = "type.googleapis.com/google.cloud.documentai.v1beta3."
    def terminal(docs):
        return answer({"name": OPERATION, "done": True,
                       "response": {"@type": base_type + "BatchDeleteDocumentsResponse"},
                       "metadata": {"@type": base_type + "BatchDeleteDocumentsMetadata",
                                    "individualBatchDeleteStatuses": [{"documentId": d, "status": {}} for d in docs]}})
    f.api_action = lambda request: terminal([one])
    assert f.command(op, "deleter", *version, "--status", plan["id"], expected=(4,))["state"] == "pending"
    f.api_action = lambda request: terminal([two, one])
    assert f.command(op, "deleter", *version, "--status", plan["id"])["state"] == "succeeded"
    assert f.command(op, "deleter", *version, "--status", plan["id"])["state"] == "succeeded"
    assert [r["method"] for r in f.api.requests] == ["POST", "GET", "GET"]
    assert [r["path"] for r in f.api.requests[1:]] == [f"/v1beta3/{OPERATION}"] * 2
    assert f.api.header_values("Authorization")[1:] == [[f"Bearer {f.token('reader')}"]] * 2
    assert not f.storage.requests


if __name__ == "__main__":
    main(test)
