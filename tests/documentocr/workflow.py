"""Offline saved OCR journeys through catalog, CLI, worker and durable resume."""

import base64
from concurrent.futures import ThreadPoolExecutor
import signal
from threading import Event

from fixture import *

sys.path.insert(0, str(ROOT / "odin/catalog"))
from fixture_fds import fd_env, fixture_fds

PROCESS = BASE + "process"
VERSION_PROCESS = BASE + "processorVersions.process"
DELETE = BASE + "dataset.batchDeleteDocuments"
READ_RIGHT = ("--ocr-reader", "reader", "--reader-grant", GET_OPERATION)
STORAGE_RIGHT = ("--storage-account", "storage", "--storage-grant", "objects.list",
                 "--storage-grant", "buckets.get", "--storage-grant", "objects.get")
DOCUMENT = {"text": "a寿🍣b", "pages": [
    {"pageNumber": 1, "layout": {"textAnchor": {"textSegments": [{"endIndex": "2"}]}}},
    {"pageNumber": 2, "layout": {"confidence": 0, "textAnchor": {
        "textSegments": [{"startIndex": "2", "endIndex": "4"}]}}},
]}
RESULT = {"text": "a寿🍣b", "pages": [
    {"pageNumber": 1, "spans": [{"start": 0, "end": 2}]},
    {"pageNumber": 2, "confidence": 0, "spans": [{"start": 2, "end": 4}]},
]}


class Saved:
    def __init__(self, f):
        self.f = f
        for name in ("config", "store", "project", "runs"):
            (f.root / name).mkdir(mode=0o700)
        self.call("workflow", "catalog", "init", catalog=True, raw=True)

    def call(self, *args, catalog=False, expected=0, raw=False, env=None):
        with self.spawn(*args, catalog=catalog, env=env) as child:
            return self.output(child, expected, raw=raw)

    def spawn(self, *args, catalog=False, env=None):
        with ExitStack() as stack:
            vars = dict(self.f.env)
            vars.update({key: str(self.f.root) for key in ("TMPDIR", "TMP", "TEMP")})
            vars.update(env or {})
            fds = stack.enter_context(fixture_fds(self.f.root)) if catalog else ()
            if fds:
                fd_env(vars, fds)
            return subprocess.Popen([self.f.binary, *args], env=vars, cwd=self.f.root,
                                    stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                                    stderr=subprocess.PIPE, pass_fds=fds)

    def output(self, child, expected, *, raw=False):
        try:
            out, err = child.communicate(timeout=25)
        except subprocess.TimeoutExpired:
            child.kill()
            child.communicate()
            raise
        codes = expected if isinstance(expected, tuple) else (expected,)
        assert child.returncode in codes, (child.args, child.returncode, out, err)
        for mark in (b"canary-", b"Y2FuYXJ5", b"%63%61%6E%61%72%79"):
            assert mark not in out and mark not in err, (child.args, out, err)
        if raw:
            return out
        return json.loads(out.splitlines()[0]) if out else None

    def register(self, name, native, *, expected=0, replace=False, step="effect"):
        source = compact({
            "format": "noko-plan-2", "id": name, "entryStepId": "start",
            "nodes": [{"id": "start", "kind": "literal", "text": "ready"},
                      {"id": "target", "kind": "native", "native": native}],
            "steps": [{"id": "start", "nodeId": "start"}, {"id": step, "nodeId": "target"}],
            "transitions": [{"fromStepId": "start", "target": {"kind": "local", "toStepId": step}}],
        }).encode() + b"\n"
        path = private_file(self.f.root / "project" / (name + ".json"), source)
        result = self.call("workflow", "register", path.name, "--output", "json",
                           *(("--overwrite",) if replace else ()), catalog=True, expected=expected, raw=expected != 0)
        if expected != 0:
            return None
        assert result["id"] == name
        snapshot = self.call("workflow", "catalog", "show", name, catalog=True)["snapshot"]
        assert self.call("workflow", "catalog", "export", name, catalog=True, raw=True) == source
        return snapshot

    def preview(self, op, account, snapshot, *rights, step="effect", expected=0, alias=False):
        name = "documentai." + op if alias else op
        return self.call("connector", FAMILY, name, "--account", account, "--grant", op, "--plan",
                         "--snapshot", snapshot, "--step", step, *rights, catalog=True, expected=expected)

    def workflow(self, verb, rid, *rights, snapshot=None, expected=0, env=None):
        return self.call(*self.workflow_args(verb, rid, rights, snapshot), expected=expected,
                         catalog=snapshot is not None, env=env)

    def workflow_args(self, verb, rid, rights, snapshot=None):
        selection = ("--catalog-snapshot", snapshot) if snapshot else ()
        return ("workflow", verb, "--store", str(self.f.root / "runs"), "--run-id", str(rid), *selection, *rights)

    def results(self, rid):
        folder = self.f.root / "runs" / f"h-{rid:016x}"
        found = []
        for path in folder.glob("r-*"):
            data = path.read_bytes()
            assert path.stat().st_mode & 0o777 == 0o600
            assert b"canary-" not in data and b"Y2FuYXJ5" not in data
            if data.startswith(b"{") or data.startswith(b"["):
                found.append(json.loads(data))
        return found

    def record(self, plan, suffix):
        return self.f.app / "document-ocr-intents" / (plan["id"] + suffix)


def node(op, account, version="v1", **fields):
    return {"op": FAMILY + "." + op, "account": account, "version": version,
            "project": "demo", "location": "us", **fields}


def grant(native, plan=None, *secondary):
    right = ("--authorize-launch", "--connector-grant", native["op"] + "@" + native["account"])
    if native["version"] != "v1":
        right += ("--connector-version", native["version"])
    if plan:
        right += ("--connector-apply", plan["id"], "--connector-confirm", plan["confirm"])
    return right + secondary


def assert_process(req, raw, op=PROCESS, version="v1"):
    selected = "/processorVersions/stable" if op == VERSION_PROCESS else ""
    assert (req["method"], req["path"]) == ("POST", f"/{version}/{PROCESSOR}{selected}:process")
    body = json.loads(req["body"])
    assert set(body) == {"skipHumanReview", "rawDocument"} and body["skipHumanReview"] is True
    assert body["rawDocument"]["mimeType"] == "application/pdf"
    assert base64.b64decode(body["rawDocument"]["content"], validate=True) == raw


def processing(f, saved):
    raw = b"%PDF-workflow-fixture\x00\xff"
    path = private_file(f.root / "workflow.pdf", raw)
    native = node(PROCESS, "writer", processor="scanner", file=str(path), mimeType="application/pdf",
                  allowInputRead=True, allowPaid=True, body='{"skipHumanReview":true}')
    writer_policy = target(processor="scanner", file=str(path), mimeType="application/pdf")
    f.login("writer", "writer", {PROCESS: limit()}, writer_policy)
    peer = len(f.oauth.requests)
    paid = ("--allow-paid",)
    direct = argv("--processor", "scanner", "--file", str(path), "--mime-type", "application/pdf",
                  "--body", native["body"], "--allow-input-read", *paid)
    for field, value in (("body", ""), ("body", '{"rawDocument":{}}'), ("file", "relative.pdf"),
                         ("allowInputRead", False), ("allowPaid", "true"), ("mimeType", "")):
        saved.register("invalid-ocr", native | {field: value}, expected=1)
    snapshot = saved.register("document-ocr", native)
    saved.preview(PROCESS, "writer", snapshot, *paid, step="start", expected=3)
    saved.preview(PROCESS, "writer", snapshot, expected=2)
    saved.preview(PROCESS, "writer", snapshot, *paid, "--file", str(path), expected=2)
    saved.preview(PROCESS, "writer", snapshot, *paid, "--snapshot", snapshot, expected=2)
    saved.preview(PROCESS, "wrong", snapshot, *paid, expected=3)
    denied = saved.register("other-file", native | {"file": str(f.root / "other.pdf")})
    saved.preview(PROCESS, "writer", denied, *paid, expected=3)
    plan = saved.preview(PROCESS, "writer", snapshot, *paid, alias=True)
    assert plan["byteCount"] == len(raw) and plan["price"] == "unknown"
    assert plan["target"] == f"/v1/{PROCESSOR}:process"
    assert f.command(PROCESS, "writer", *direct, *confirmation(plan), expected=(3,)) is None
    standalone = f.command(PROCESS, "writer", *direct, "--plan")
    saved.workflow("run", 1, *grant(native, standalone, *paid), snapshot=snapshot, expected=1)
    saved.workflow("run", 1, *grant(native, plan), snapshot=snapshot, expected=(1, 2))
    saved.workflow("run", 1, *grant(native, plan, *paid, "--connector-version", "v1beta3"),
                   snapshot=snapshot, expected=1)
    wrong = plan | {"confirm": ("1" if plan["confirm"][0] == "0" else "0") + plan["confirm"][1:]}
    saved.workflow("run", 1, *grant(native, wrong, *paid), snapshot=snapshot, expected=1)
    other = saved.register("other-step", native, step="other")
    saved.workflow("run", 1, *grant(native, plan, *paid), snapshot=other, expected=1)
    for extra in (("--ocr-reader", "reader", "--reader-grant", GET_OPERATION), ("--allow-paid",)):
        saved.workflow("run", 1, *grant(native, plan, *paid, *extra), snapshot=snapshot, expected=(1, 2))
    assert len(f.oauth.requests) == peer and f.api.requests == [] and f.storage.requests == []

    # The pathname and bytes still match, but the approved inode is gone.
    os.replace(private_file(f.root / "replacement.pdf", raw), path)
    saved.workflow("run", 2, *grant(native, plan, *paid), snapshot=snapshot, expected=1)
    assert f.api.requests == [] and not saved.record(plan, ".consumed").exists()
    plan = saved.preview(PROCESS, "writer", snapshot, *paid)
    rights = grant(native, plan, *paid)
    f.api_action = lambda req: answer({"document": DOCUMENT})
    saved.workflow("run", 3, *rights, snapshot=snapshot, expected=42,
                   env={"RH_CRASH_POINT": "after_receipt_commit:1"})
    assert f.api.requests == []
    replaced = saved.register("document-ocr", native | {"processor": "other"}, replace=True)
    assert replaced != snapshot
    saved.preview(PROCESS, "writer", snapshot, *paid, expected=3)
    saved.workflow("resume", 3, expected=1)
    resumed = saved.workflow("resume", 3, *rights)
    assert resumed["snapshot"] == snapshot and resumed["terminal"]["cause"] == "succeeded"
    assert len(f.api.requests) == 1
    assert_process(f.api.requests[0], raw)
    assert saved.results(3) == [RESULT]
    assert f.command(PROCESS, "writer", "--status", plan["id"]) == {"state": "succeeded"}
    saved.workflow("resume", 3, *rights)
    saved.workflow("resume", 3, expected=1)
    assert saved.results(3) == [RESULT] and len(f.api.requests) == 1

    # Each interruption gets its own approval. Only a committed host result
    # may survive as the run result even when family status reports success.
    snapshot = saved.register("cuts", native)
    for rid, cut, family_state, sends in (
        (4, {"NOKO_OCR_TEST_CUT": "after_claim"}, "outcome_unknown", 0),
        (5, {}, "outcome_unknown", 1),
        (6, {"RH_CRASH_POINT": "after_result_sync"}, "succeeded", 1),
        (7, {"RH_CRASH_POINT": "after_receipt_commit:2"}, "succeeded", 1),
    ):
        approval = saved.preview(PROCESS, "writer", snapshot, *paid)
        rights = grant(native, approval, *paid)
        before = len(f.api.requests)
        f.api_action = (lambda req: reply(close=True)) if rid == 5 else (lambda req: answer({"document": DOCUMENT}))
        expected = -signal.SIGKILL if rid == 4 else 1 if rid == 5 else 42
        saved.workflow("run", rid, *rights, snapshot=snapshot, expected=expected, env=cut)
        assert saved.record(approval, ".consumed").stat().st_mode & 0o777 == 0o600
        assert saved.record(approval, ".terminal").exists() == (family_state == "succeeded")
        count = len(f.api.requests)
        assert count == before + sends
        if sends:
            assert_process(f.api.requests[-1], raw)
        status = f.command(PROCESS, "writer", "--status", approval["id"],
                           expected=(0,) if family_state == "succeeded" else (5,))
        assert status == {"state": family_state}
        saved.workflow("resume", rid, *rights, expected=0 if rid == 7 else 1)
        assert len(f.api.requests) == count
        if rid == 7:
            assert saved.results(rid) == [RESULT]
        else:
            assert saved.workflow("status", rid)["terminal"]["cause"] == "ambiguous"

    plan = saved.preview(PROCESS, "writer", snapshot, *paid)
    rights = grant(native, plan, *paid)
    begin = len(f.api.requests)
    for rid in (8, 9):
        saved.workflow("run", rid, *rights, snapshot=snapshot, expected=42,
                       env={"RH_CRASH_POINT": "after_receipt_commit:1"})
    assert len(f.api.requests) == begin
    with ThreadPoolExecutor(max_workers=2) as pool:
        futures = [pool.submit(saved.workflow, "resume", rid, *rights, expected=(0, 1))
                   for rid in (8, 9)]
        for future in futures:
            future.result()
    assert len(f.api.requests) == begin + 1
    assert sum(saved.results(rid).count(RESULT) for rid in (8, 9)) == 1
    claim = saved.record(plan, ".consumed")
    private_file(claim, b"corrupt")
    assert f.command(PROCESS, "writer", "--status", plan["id"], expected=(5,)) == {"state": "outcome_unknown"}
    for rid in (8, 9):
        saved.workflow("resume", rid, *rights, expected=1)
    assert len(f.api.requests) == begin + 1

    # A complete, valid response may exceed the private host result ceiling.
    # The family success receipt must remain available in that case.
    for rid, total in ((12, 65536), (13, 65537)):
        approval = saved.preview(PROCESS, "writer", snapshot, *paid)
        rights = grant(native, approval, *paid)
        expected = {"text": "", "pages": [{"pageNumber": 1, "spans": []}]}
        expected["text"] = "x" * (total - len(compact(expected)) - 1)
        doc = {"text": expected["text"], "pages": [{"pageNumber": 1, "layout": {}}]}
        f.api_action = lambda req: answer({"document": doc})
        saved.workflow("run", rid, *rights, snapshot=snapshot, expected=0 if rid == 12 else 1)
        assert saved.results(rid).count(expected) == (1 if rid == 12 else 0)
        assert f.command(PROCESS, "writer", "--status", approval["id"]) == {"state": "succeeded"}
        saved.workflow("resume", rid, *rights, expected=0 if rid == 12 else 1)
    assert len(f.api.requests) == begin + 3

    approval = saved.preview(PROCESS, "writer", snapshot, *paid)
    rights = grant(native, approval, *paid)
    arrived, release = Event(), Event()

    def blocked(req):
        arrived.set()
        release.wait(20)
        return answer({"document": DOCUMENT})

    f.api_action = blocked
    with saved.spawn(*saved.workflow_args("run", 14, rights, snapshot), catalog=True) as child:
        try:
            assert arrived.wait(12), "worker never reached the peer"
            child.send_signal(signal.SIGINT)
            saved.output(child, (1, 130))
        finally:
            release.set()
            if child.poll() is None:
                child.kill()
                child.communicate()
    assert len(f.api.requests) == begin + 4
    assert saved.record(approval, ".consumed").exists()
    assert not saved.record(approval, ".terminal").exists()
    assert f.command(PROCESS, "writer", "--status", approval["id"], expected=(5,)) == {"state": "outcome_unknown"}
    saved.workflow("resume", 14, *rights, expected=(1, 130))

    for rid, fault in ((15, "claim_close"), (16, "claim_sync")):
        approval = saved.preview(PROCESS, "writer", snapshot, *paid)
        rights = grant(native, approval, *paid)
        saved.workflow("run", rid, *rights, snapshot=snapshot, expected=1,
                       env={"NOKO_OCR_TEST_CUT": fault})
        assert saved.record(approval, ".consumed").exists()
        assert f.command(PROCESS, "writer", "--status", approval["id"], expected=(5,)) == {"state": "outcome_unknown"}
        saved.workflow("resume", rid, *rights, expected=1)
    assert len(f.api.requests) == begin + 4

    expired = saved.preview(PROCESS, "writer", snapshot, *paid)
    for stamp in (NOW - 1, NOW + 300):
        saved.workflow("run", 10, *grant(native, expired, *paid), snapshot=snapshot, expected=1,
                       env={"NOKO_OCR_TEST_NOW": str(stamp)})
    f.login("writer", "writer", {PROCESS: limit()}, writer_policy)
    saved.workflow("run", 10, *grant(native, expired, *paid), snapshot=snapshot, expected=1)
    assert len(f.api.requests) == begin + 4

    versioned = native | {"op": FAMILY + "." + VERSION_PROCESS, "version": "v1beta3",
                          "processorVersion": "stable"}
    f.login("writer", "writer", {VERSION_PROCESS: limit()},
            writer_policy | {"api": "v1beta3", "processorVersion": "stable"})
    snapshot = saved.register("version-process", versioned)
    saved.preview(VERSION_PROCESS, "writer", snapshot, *paid, expected=3)
    approval = saved.preview(VERSION_PROCESS, "writer", snapshot, "--version", "v1beta3", *paid)
    f.api_action = lambda req: answer({"document": DOCUMENT})
    saved.workflow("run", 11, *grant(versioned, approval, *paid), snapshot=snapshot)
    assert_process(f.api.requests[-1], raw, VERSION_PROCESS, "v1beta3")
    assert saved.results(11) == [RESULT]


def reads(f, saved):
    listing, dataset = BASE + "list", BASE + "dataset.listDocuments"
    f.login("list", "reader", {listing: limit(100, 5), GET_OPERATION: limit()}, target())
    f.login("dataset", "reader", {dataset: limit(100, 5)}, target("v1beta3", processor="scanner"))
    processors = {"processors": [{"name": PROCESSOR}]}
    cases = [
        ("saved-processors", node(listing, "list", allPages=True, pageLimit="2", pageSize="3"),
         "GET", f"/v1/{PROJECT}/processors?pageSize=3", b"", processors, [processors]),
        ("saved-dataset", node(dataset, "dataset", "v1beta3", processor="scanner", pageSize="4",
                               body='{"filter":"state=LABELED","pageToken":"token"}'),
         "POST", f"/v1beta3/{PROCESSOR}/dataset:listDocuments",
         {"filter": "state=LABELED", "pageSize": 4, "pageToken": "token"}, {}, {}),
        ("saved-operation", node(GET_OPERATION, "list", operationId="job1"),
         "GET", f"/v1/{OPERATION}", b"", {"name": OPERATION}, {"name": OPERATION, "state": "pending"}),
    ]
    saved.register("cursor-conflict", cases[1][1] | {"pageToken": "other"}, expected=1)
    saved.register("numeric-page-limit", cases[0][1] | {"pageLimit": 2}, expected=1)
    saved.register("page-bound", cases[0][1] | {"pageLimit": "10001"}, expected=1)
    saved.register("page-bound-ok", cases[0][1] | {"pageLimit": "10000"})
    for rid, (name, native, method, path, payload, response, projected) in enumerate(cases, 20):
        snapshot = saved.register(name, native)
        rights = grant(native)
        count = len(f.api.requests)
        saved.workflow("run", rid, *rights, "--allow-paid", snapshot=snapshot, expected=(1, 2))
        if native["version"] == "v1beta3":
            oauth = len(f.oauth.requests)
            storage = len(f.storage.requests)
            v1 = grant(native | {"version": "v1"})
            saved.workflow("run", rid, *v1, snapshot=snapshot, expected=2)
            saved.workflow("run", rid, *v1, "--connector-version", "v1", snapshot=snapshot, expected=2)
            saved.workflow("run", rid, *grant(native | {"op": native["op"].lower()}),
                           snapshot=snapshot, expected=2)
            saved.workflow("run", rid, *grant(native | {"account": "list"}), snapshot=snapshot, expected=1)
            assert (len(f.api.requests), len(f.oauth.requests), len(f.storage.requests)) == (count, oauth, storage)
        f.api_action = lambda req: answer(response)
        run = saved.workflow("run", rid, *rights, snapshot=snapshot)
        assert run["terminal"]["cause"] == "succeeded"
        req = f.api.requests[-1]
        assert (req["method"], req["path"]) == (method, path)
        assert (json.loads(req["body"]) if method == "POST" else req["body"]) == payload
        assert saved.results(rid) == [projected]
        saved.workflow("resume", rid, *rights)
        assert len(f.api.requests) == count + 1

    native = node(GET_OPERATION, "list", operationId="job1")
    snapshot = saved.register("foreign-operation", native)
    f.api_action = lambda req: answer({"name": OPERATION + "-other"})
    saved.workflow("run", 23, *grant(native), snapshot=snapshot, expected=1)
    assert f.api.requests[-1]["path"] == f"/v1/{OPERATION}"
    assert not any("name" in r for r in saved.results(23))

    paged = node(dataset, "dataset", "v1beta3", processor="scanner", allPages=True, pageLimit="2",
                 body='{"pageSize":2,"filter":"state=LABELED","returnTotalSize":true}')
    snapshot = saved.register("saved-dataset-pages", paged)
    rights = grant(paged)
    body = {"pageSize": 2, "filter": "state=LABELED", "returnTotalSize": True}
    pages = [{"nextPageToken": "second"}, {"totalSize": 0}]

    def dataset_page(req):
        requested = json.loads(req["body"])
        if requested == body:
            return answer(pages[0])
        assert requested == body | {"pageToken": "second"}, requested
        return answer(pages[1])

    f.api_action = dataset_page
    count = len(f.api.requests)
    saved.workflow("run", 24, *rights, snapshot=snapshot)
    calls = f.api.requests[count:]
    assert [(req["method"], req["path"]) for req in calls] == [
        ("POST", f"/v1beta3/{PROCESSOR}/dataset:listDocuments")] * 2
    assert [json.loads(req["body"]) for req in calls] == [body, body | {"pageToken": "second"}]
    assert saved.results(24) == [pages]
    saved.workflow("resume", 24, *rights)
    assert saved.results(24) == [pages] and len(f.api.requests) == count + 2


def deletion(f, saved):
    one = {"unmanagedDocId": {"docId": "a"}, "revisionRef": {"revisionId": "9"}}
    two = {"unmanagedDocId": {"docId": "b"}, "revisionRef": {"revisionId": "2"}}
    f.login("deleter", "deleter", {DELETE: limit(100)},
            target("v1beta3", processor="scanner", readerAccount="reader"))
    reader_policy = target("v1beta3")
    f.login("reader", "reader", {GET_OPERATION: limit()}, reader_policy)
    native = node(DELETE, "deleter", "v1beta3", processor="scanner", readerAccount="reader",
                  documents=compact([two, one]))
    snapshot = saved.register("saved-delete", native)
    saved.register("duplicate-doc", native | {"documents": compact([one, one])}, expected=1)
    saved.register("delete-bound", native | {"documents": compact([
        one | {"unmanagedDocId": {"docId": str(i)}} for i in range(101)])}, expected=1)
    saved.register("delete-bound-ok", native | {"documents": compact([
        one | {"unmanagedDocId": {"docId": str(i)}} for i in range(100)])})
    version = ("--version", "v1beta3")
    before = len(f.api.requests)
    saved.preview(DELETE, "deleter", snapshot, *READ_RIGHT, expected=2)
    saved.preview(DELETE, "deleter", snapshot, *version, expected=3)
    plan = saved.preview(DELETE, "deleter", snapshot, *version, *READ_RIGHT)
    rights = grant(native, plan, *READ_RIGHT)
    saved.workflow("run", 30, *grant(native, plan), snapshot=snapshot, expected=(1, 2))
    f.run("google", "auth", "logout", "--account", "reader", "--service", FAMILY + ":reader")
    saved.workflow("run", 30, *rights, snapshot=snapshot, expected=1)
    assert len(f.api.requests) == before
    f.login("reader", "reader", {GET_OPERATION: limit()}, reader_policy)
    plan = saved.preview(DELETE, "deleter", snapshot, *version, *READ_RIGHT)
    rights = grant(native, plan, *READ_RIGHT)
    f.api_action = lambda req: answer({"name": OPERATION})
    saved.workflow("run", 30, *rights, snapshot=snapshot, expected=1)
    assert len(f.api.requests) == before + 1
    sent = f.api.requests[-1]
    assert (sent["method"], sent["path"]) == ("POST", f"/v1beta3/{PROCESSOR}/dataset:batchDeleteDocuments")
    assert json.loads(sent["body"]) == {"datasetDocuments": {"individualDocumentIds": {"documentIds": [one, two]}}}
    assert saved.record(plan, ".pending").exists() and not saved.record(plan, ".terminal").exists()
    assert saved.workflow("status", 30)["terminal"]["cause"] == "ambiguous"
    saved.workflow("resume", 30, *rights, expected=1)
    assert len(f.api.requests) == before + 1

    def terminal(name):
        types = "type.googleapis.com/google.cloud.documentai.v1beta3."
        return answer({"name": name, "done": True,
                       "response": {"@type": types + "BatchDeleteDocumentsResponse"},
                       "metadata": {"@type": types + "BatchDeleteDocumentsMetadata",
                                    "individualBatchDeleteStatuses": [{"documentId": d, "status": {}}
                                                                      for d in (one, two)]}})

    f.api_action = lambda req: terminal(OPERATION + "-foreign")
    assert f.command(DELETE, "deleter", *version, "--status", plan["id"], expected=(4,)) == {
        "state": "pending", "operation": OPERATION}
    f.api_action = lambda req: terminal(OPERATION)
    assert f.command(DELETE, "deleter", *version, "--status", plan["id"]) == {
        "state": "succeeded", "operation": OPERATION}
    saved.workflow("resume", 30, *rights, expected=1)
    assert [r["method"] for r in f.api.requests[before:]] == ["POST", "GET", "GET"]
    assert [r["path"] for r in f.api.requests[before+1:]] == [f"/v1beta3/{OPERATION}"] * 2
    assert not any("text" in r for r in saved.results(30))


def batch(f, saved):
    src = "gs://input-bucket/in/report.pdf"
    raw = b"%PDF-protected-workflow"
    for rid, op, suffix in ((40, BASE + "batchProcess", ":batchProcess"),
                            (41, BASE + "processorVersions.batchProcess", "/processorVersions/stable:batchProcess")):
        dest = f"gs://output-bucket/ocr/{rid}/"
        extra = {"processorVersion": "stable"} if rid == 41 else {}
        native = node(op, "batch-writer", processor="scanner", allowPaid=True, gcsInput=src,
                      gcsOutput=dest, inputGeneration="19", storageAccount="storage", readerAccount="reader", **extra)
        storage_limits = {"buckets.get": limit(), "objects.get": limit(), "objects.list": limit(1000, 100)}
        storage_targets = {
            "input": src, "output": dest, "generation": "19", "mimeType": "application/pdf",
            "writerAccount": "batch-writer", "readerAccount": "reader", "protectionSeconds": 600,
            "inputImmutable": True, "exclusiveOutput": True,
        }
        f.login("storage", "reader", storage_limits, storage_targets, "google-storage")
        f.login("reader", "reader", {GET_OPERATION: limit()}, target())
        f.login("batch-writer", "writer", {op: limit()}, target(processor="scanner", input=src, output=dest,
                generation="19", storageAccount="storage", readerAccount="reader", **extra))
        listing = f"/storage/v1/b/output-bucket/o?prefix=ocr%2F{rid}%2F"
        bucket = "/storage/v1/b/input-bucket"
        obj = bucket + "/o/in%2Freport.pdf?ifGenerationMatch=19"
        protected = {
            bucket: answer({"name": "input-bucket", "versioning": {"enabled": False}, "retentionPolicy": {
                "isLocked": True, "retentionPeriod": "999999", "effectiveTime": "2026-01-01T00:00:00Z"}}),
            obj: answer({"bucket": "input-bucket", "name": "in/report.pdf", "generation": "19",
                         "size": str(len(raw)), "contentType": "application/pdf",
                         "retentionExpirationTime": "2027-01-01T00:00:00Z"}),
            obj + "&alt=media": reply(200, raw),
            listing: answer({}),
        }
        def storage_response(req):
            headers = {key.lower(): val for key, val in req["headers"]}
            assert headers["host"] == STORAGE and headers["authorization"] == f"Bearer {f.token('storage')}"
            return protected[req["path"]]

        f.storage_action = storage_response
        f.api_action = lambda req: answer({"name": OPERATION})
        head = len(f.api.requests)
        full = ("--allow-paid", *READ_RIGHT, *STORAGE_RIGHT)
        # The direct batch contract accepts the same unordered grant set and
        # preflights in protocol order. Its approval cannot launch a saved step.
        direct = argv("--processor", "scanner", "--gcs-input", src, "--gcs-output", dest, "--input-generation", "19",
                      *(("--processor-version", "stable") if extra else ()), *full)
        before_direct = len(f.storage.requests)
        standalone = f.command(op, "batch-writer", *direct, "--plan")
        assert standalone["byteCount"] == len(raw) and standalone["protectionDeadline"] == NOW + 600
        assert [r["path"] for r in f.storage.requests[before_direct:]] == list(protected)
        snapshot = saved.register(f"batch-{rid}", native)
        storage_head, oauth_head = len(f.storage.requests), len(f.oauth.requests)
        saved.preview(op, "batch-writer", snapshot, *full[:-2], expected=3)
        saved.preview(op, "batch-writer", snapshot, *full, "--storage-grant", "buckets.get", expected=2)
        saved.preview(op, "batch-writer", snapshot, *full[:-1], "objects.delete", expected=2)
        saved.preview(op, "batch-writer", snapshot, "--allow-paid", *READ_RIGHT,
                      "--storage-account", "reader", *STORAGE_RIGHT[2:], expected=3)
        saved.workflow("run", rid, *grant(native, standalone, *full), snapshot=snapshot, expected=1)
        assert (len(f.api.requests), len(f.storage.requests), len(f.oauth.requests)) == (head, storage_head, oauth_head)
        plan = saved.preview(op, "batch-writer", snapshot, *full)
        assert plan["destination"] == dest and plan["protectionDeadline"] == NOW + 600
        assert plan["byteCount"] == standalone["byteCount"] and plan["contentDigest"] == standalone["contentDigest"]
        assert [r["path"] for r in f.storage.requests[storage_head:]] == list(protected)
        denied_count = len(f.storage.requests)
        saved.workflow("run", rid, *grant(native, plan, *full[:-2]), snapshot=snapshot, expected=(1, 2))
        other = saved.register(f"batch-other-{rid}", native, step="other")
        saved.workflow("run", rid, *grant(native, plan, *full), snapshot=other, expected=1)
        saved.workflow("run", rid, *grant(native, plan | {"confirm": standalone["confirm"]}, *full),
                       snapshot=snapshot, expected=1)
        f.command(op, "batch-writer", *direct, *confirmation(plan), expected=(3,))
        assert (len(f.api.requests), len(f.storage.requests), len(f.oauth.requests)) == (head, denied_count, oauth_head)
        assert not saved.record(plan, ".consumed").exists()

        # An identical Storage policy under a new login cannot apply the old
        # preview. Re-preview with the replacement and retain the same request.
        f.login("storage", "reader", storage_limits, storage_targets, "google-storage")
        oauth_head = len(f.oauth.requests)
        saved.workflow("run", rid, *grant(native, plan, *full), snapshot=snapshot, expected=1)
        assert (len(f.api.requests), len(f.storage.requests), len(f.oauth.requests)) == (head, denied_count, oauth_head)
        assert not saved.record(plan, ".consumed").exists()
        plan = saved.preview(op, "batch-writer", snapshot, *full)
        assert [r["path"] for r in f.storage.requests[denied_count:]] == list(protected)
        denied_count = len(f.storage.requests)
        rights = grant(native, plan, *full)
        saved.workflow("run", rid, *rights, snapshot=snapshot, expected=1)
        assert [r["path"] for r in f.storage.requests[denied_count:]] == [*protected, listing]
        assert all(r["method"] == "GET" and not r["body"] for r in f.storage.requests[storage_head:])
        sent = f.api.requests[head:]
        assert len(sent) == 1 and (sent[0]["method"], sent[0]["path"]) == ("POST", f"/v1/{PROCESSOR}{suffix}")
        headers = {key.lower(): val for key, val in sent[0]["headers"]}
        assert headers["host"] == API and headers["authorization"] == f"Bearer {f.token('batch-writer')}"
        assert json.loads(sent[0]["body"]) == {
            "inputDocuments": {"gcsDocuments": {"documents": [{"gcsUri": src, "mimeType": "application/pdf"}]}},
            "documentOutputConfig": {"gcsOutputConfig": {"gcsUri": dest}},
        }
        assert saved.record(plan, ".pending").exists()
        assert saved.workflow("status", rid)["terminal"]["cause"] == "ambiguous"
        saved.workflow("resume", rid, *rights, expected=1)
        reordered = ("--allow-paid", *READ_RIGHT, *STORAGE_RIGHT[:2], *STORAGE_RIGHT[4:], *STORAGE_RIGHT[2:4])
        saved.workflow("resume", rid, *grant(native, plan, *reordered), expected=1)
        assert len(f.api.requests) == head + 1 and len(f.storage.requests) == denied_count + 5
        assert not saved.results(rid)

    # Replace the Storage login while the first exact storage read is held.
    # The old preview must stop before the second read and publish no plan.
    entered, release = Event(), Event()

    def held_bucket(req):
        assert req["path"] == bucket
        entered.set()
        release.wait(20)
        return storage_response(req)

    f.storage_action = held_bucket
    start = len(f.storage.requests)
    head = len(f.api.requests)
    plans = set((f.app / "document-ocr-intents").glob("*.plan"))
    args = ("connector", FAMILY, op, "--account", "batch-writer", "--grant", op, "--plan",
            "--snapshot", snapshot, "--step", "effect", *full)
    with saved.spawn(*args, catalog=True) as child:
        try:
            assert entered.wait(8), "saved batch preflight did not reach the bucket"
            f.login("storage", "reader", storage_limits, storage_targets, "google-storage")
            release.set()
            assert saved.output(child, 1) is None
        finally:
            release.set()
            if child.poll() is None:
                child.kill()
                child.communicate()
    assert [r["path"] for r in f.storage.requests[start:]] == [bucket]
    assert len(f.api.requests) == head
    assert set((f.app / "document-ocr-intents").glob("*.plan")) == plans


def test(f):
    saved = Saved(f)
    operations = saved.call("connector", FAMILY, "--help", "--operations", raw=True).decode().splitlines()
    prefix = f"noko.connector.{FAMILY}."
    ids = [line.split()[0].removeprefix(prefix) for line in operations if line.startswith("  noko.")]
    assert ids == [BASE + "list", BASE + "dataset.listDocuments", GET_OPERATION, PROCESS, VERSION_PROCESS,
                   BASE + "batchProcess", BASE + "processorVersions.batchProcess", DELETE]
    operation = saved.call("connector", FAMILY, PROCESS, "--help", "--operation", raw=True)
    assert (prefix + PROCESS).encode() in operation
    assert ("--grant " + PROCESS).encode() in operation
    assert not f.api.requests and not f.oauth.requests and not f.storage.requests
    processing(f, saved)
    reads(f, saved)
    deletion(f, saved)
    batch(f, saved)
    for path in (f.app / "document-ocr-intents").iterdir():
        data = path.read_bytes()
        assert b"canary-" not in data and b"Y2FuYXJ5" not in data
        assert b"%PDF" not in data and RESULT["text"].encode() not in data


if __name__ == "__main__":
    main(test)
