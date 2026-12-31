import base64
from fixture import *


def test(f):
    operation = BASE + "process"
    raw = b"%PDF-1.5\x00\xfffixture"
    path = private_file(f.root / "input.pdf", raw)
    f.login("writer", "writer", {operation: limit()}, target(processor="scanner", file=str(path), mimeType="application/pdf"))
    f.login("reader", "reader", {BASE + "list": limit(100, 5)}, target())
    operands = argv("--processor", "scanner", "--file", str(path), "--mime-type", "application/pdf",
                    "--allow-input-read", "--body", '{"skipHumanReview":true}')
    f.command(operation, "writer", *operands, "--plan", expected=(2,))
    f.command(operation, "reader", *operands, "--allow-paid", "--plan", expected=(3,))
    f.command(operation, "writer", *operands, "--file", str(path), "--allow-paid", "--plan", expected=(2,))
    f.command(operation, "writer", *operands[:-2], "--body", '{"rawDocument":null}', "--allow-paid", "--plan", expected=(2,))
    allowed = (*operands, "--allow-paid")
    plan = f.command(operation, "writer", *allowed, "--plan")
    assert plan["byteCount"] == len(raw) and plan["price"] == "unknown"
    assert f.api.requests == []
    # Replacing the leaf with identical bytes still invalidates the preview.
    replacement = private_file(f.root / "replacement", raw)
    os.replace(replacement, path)
    f.command(operation, "writer", *allowed, *confirmation(plan), expected=(1,))
    assert f.api.requests == []
    plan = f.command(operation, "writer", *allowed, "--plan")
    f.api_action = lambda req: answer({"document": {"text": "a寿🍣b", "pages": [
        {"pageNumber": 1, "layout": {"textAnchor": {"textSegments": [{"endIndex": "2"}]}}},
        {"pageNumber": 2, "layout": {"confidence": 0, "textAnchor": {
            "textSegments": [{"startIndex": "2", "endIndex": "4"}]}}},
    ]}})
    other = [f.binary, "connector", FAMILY, operation, "--account", "writer", "--grant", operation,
             *allowed, *confirmation(plan)]
    with subprocess.Popen(other, env=f.env, cwd=f.root, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as a:
        with subprocess.Popen(other, env=f.env, cwd=f.root, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as b:
            outcomes = [f.output(p, (0, 1)) for p in (a, b)]
    result = next(x for x in outcomes if x is not None)
    assert result == {"text": "a寿🍣b", "pages": [
        {"pageNumber": 1, "spans": [{"start": 0, "end": 2}]},
        {"pageNumber": 2, "confidence": 0, "spans": [{"start": 2, "end": 4}]},
    ]}
    assert len(f.api.requests) == 1
    sent = f.api.requests[0]
    assert (sent["method"], sent["path"]) == ("POST", f"/v1/{PROCESSOR}:process")
    body = json.loads(sent["body"])
    assert set(body) == {"skipHumanReview", "rawDocument"} and body["skipHumanReview"] is True
    assert base64.b64decode(body["rawDocument"]["content"], validate=True) == raw
    assert body["rawDocument"]["mimeType"] == "application/pdf"
    assert f.command(operation, "writer", "--status", plan["id"]) == {"state": "succeeded"}
    receipt = f.app / "document-ocr-intents" / (plan["id"] + ".terminal")
    private_file(receipt, b"corrupt")
    assert f.command(operation, "writer", "--status", plan["id"], expected=(5,)) == {"state": "outcome_unknown"}
    assert len(f.api.requests) == 1

    with path.open("r+b") as stream:
        stream.truncate(10 * 1024 * 1024)
    assert f.command(operation, "writer", *allowed, "--plan")["byteCount"] == 10 * 1024 * 1024
    with path.open("r+b") as stream:
        stream.truncate(10 * 1024 * 1024 + 1)
    f.command(operation, "writer", *allowed, "--plan", expected=(2,))
    assert len(f.api.requests) == 1


if __name__ == "__main__":
    main(test)
