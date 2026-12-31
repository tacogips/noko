"""Saved Docs end-to-end journeys through Noko, the catalog and loopback TLS.

Usage: python3 -B tests/productivitynative/docs/workflow.py NOKO GDOCS_DRIVER PRIVATE_DIR
NOKO must be built with NOKO_DOCS_FIXTURE=true and RUNHOST_DRIVER=true.
GDOCS_DRIVER is the existing tests/google_docs/driver binary.
"""

from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
import hashlib
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
from threading import Barrier
import urllib.parse
import time

ROOT = Path(__file__).resolve().parents[3]
sys.path[:0] = [
    str(ROOT / "odin/catalog"),
    str(ROOT / "tests/connector_base"),
    str(ROOT / "tests/provider_transport/loopback_tls"),
]
from fixture_fds import fd_env, fixture_fds
from pki import Pki
from server import Server, reply

API = "docs.googleapis.com"
OAUTH = "oauth2.googleapis.com"
SCOPE = "https://www.googleapis.com/auth/documents"
NOW = int(time.time())
CHANGE_ID = "created-doc"
CHANGE_RESULT = b'{"documentId":"created-doc"}'
DOC_RESULT = b'{ "documentId": "D1", "title": "Planning", "tabs": [] }'
PRIVATE_TEXT = "private-text-should-stay-out-of-review"
SECRETS = {
    "access": "fixture-secret-access",
    "refresh": "fixture-secret-refresh",
    "client_private": "fixture-secret-client",
}
SUGGESTIONS = (
    "DEFAULT_FOR_CURRENT_ACCESS",
    "SUGGESTIONS_INLINE",
    "PREVIEW_SUGGESTIONS_ACCEPTED",
    "PREVIEW_WITHOUT_SUGGESTIONS",
)
BATCH_NAMES = (
    "addDocumentTab", "createFooter", "createFootnote", "createHeader", "createNamedRange",
    "createParagraphBullets", "deleteContentRange", "deleteFooter", "deleteHeader", "deleteNamedRange",
    "deleteParagraphBullets", "deletePositionedObject", "deleteTab", "deleteTableColumn", "deleteTableRow",
    "insertDate", "insertInlineImage", "insertPageBreak", "insertPerson", "insertRichLink",
    "insertSectionBreak", "insertTable", "insertTableColumn", "insertTableRow", "insertText",
    "mergeTableCells", "pinTableHeaderRows", "replaceAllText", "replaceImage", "replaceNamedRangeContent",
    "unmergeTableCells", "updateDocumentStyle", "updateDocumentTabProperties", "updateNamedStyle",
    "updateParagraphStyle", "updateSectionStyle", "updateTableCellStyle", "updateTableColumnProperties",
    "updateTableRowStyle", "updateTextStyle",
)


def encoded(value):
    return json.dumps(value, ensure_ascii=False, separators=(",", ":")).encode()


def digest(data):
    return hashlib.sha256(data).hexdigest()


def private(path, data):
    path.write_bytes(data)
    path.chmod(0o600)
    return path


def check_credentials(data):
    for token in (*SECRETS.values(), "fixture-secret-renewed"):
        assert token.encode() not in data, "credential escaped its surface"


def check_private(data):
    check_credentials(data)
    assert PRIVATE_TEXT.encode() not in data, "private document text escaped its surface"


def selection(operation, account, **operands):
    return {"op": "docs." + operation, "version": 1, "account": account, "operands": operands}


def rights(operation, account, approval=None, path=None):
    tail = ["--authorize-launch", "--connector-grant", f"docs.{operation}@{account}"]
    if approval:
        tail += ["--connector-apply", approval["apply"], "--connector-confirm", approval["confirm"]]
    if path is not None:
        tail += ["--connector-read-grant", path]
    return tail


def header(request, name):
    return [v for k, v in request["headers"] if k.lower() == name]


class Journey:
    def __init__(self, binary, driver, home, stack):
        self.binary, self.driver, self.home = binary, driver, home
        for part in ("config", "store", "project", "runs", ".noko", ".noko/nokoapp", "docs-tls", "oauth-tls",
                     "inputs"):
            (home / part).mkdir(mode=0o700)
        api_pki = Pki.generate(home / "docs-tls", domain=API)
        token_pki = Pki.generate(home / "oauth-tls", domain=OAUTH)
        self.api_action = lambda request: reply(body=DOC_RESULT if request["method"] == "GET" else CHANGE_RESULT)
        self.token_action = lambda _: reply(body=encoded({"access_token": "fixture-secret-renewed", "expires_in": 3600}))
        self.api = stack.enter_context(Server(*api_pki.leaves["good"], script=lambda r: self.api_action(r)))
        self.token = stack.enter_context(Server(*token_pki.leaves["good"], script=lambda r: self.token_action(r)))
        ca = private(home / "fixture-ca.pem", api_pki.ca_pem.read_bytes() + token_pki.ca_pem.read_bytes())
        self.env = {
            "HOME": str(home), "PATH": "/usr/bin:/bin", "LC_ALL": "C",
            "TMPDIR": str(home), "TMP": str(home), "TEMP": str(home),
            "NOKO_DOCS_FIXTURE_HOME": str(home), "NOKO_DOCS_FIXTURE_NOW": str(NOW),
            "NOKO_DOCS_FIXTURE_API_PORT": str(self.api.port), "NOKO_DOCS_FIXTURE_OAUTH_PORT": str(self.token.port),
            "NOKO_DOCS_FIXTURE_CA": str(ca),
        }
        self.driver_config = {
            "root": str(home / ".noko/nokoapp/credentials"),
            "roots": [str(api_pki.ca_pem), str(token_pki.ca_pem)],
            "grants": [{"host": API, "port": self.api.port}, {"host": OAUTH, "port": self.token.port}],
        }
        self.driver_count = 0
        self.call("workflow", "catalog", "init", catalog=True)

    def _invoke(self, args, *, catalog, env=None):
        with ExitStack() as stack:
            fds = stack.enter_context(fixture_fds(self.home)) if catalog else ()
            values = self.env | (env or {})
            if fds:
                fd_env(values, fds)
            return subprocess.run(
                [self.binary, *map(str, args)], env=values, cwd=self.home, pass_fds=fds, timeout=45,
                stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            )

    def call(self, *args, catalog=False, expected=0, env=None, stderr=None):
        run = self._invoke(args, catalog=catalog, env=env)
        check_private(run.stdout + run.stderr)
        if stderr is not None:
            assert run.stderr == stderr, (args, run.stderr)
        if expected == "denied":
            assert run.returncode > 0, (args, run.returncode, run.stdout, run.stderr)
        elif expected == "observe":
            assert run.returncode >= 0, (args, run.returncode, run.stderr)
            return run
        else:
            assert run.returncode == expected, (args, run.returncode, run.stdout, run.stderr)
        return run.stdout

    def expect_source_export(self, name, source, *, snapshot=None):
        # An authorized export returns the entire registered source, including inline Docs operands.
        coord = (snapshot,) if snapshot is not None else ()
        run = self._invoke(("workflow", "catalog", "export", name, *coord), catalog=True)
        check_credentials(run.stdout + run.stderr)
        check_private(run.stderr)
        assert run.returncode == 0, (name, run.returncode)
        assert run.stderr == b"", "source export produced diagnostics"
        assert run.stdout == source, "source export differs from the registered bytes"

    def driver_call(self, mode, *, secrets=None, **opts):
        self.driver_count += 1
        config = private(self.home / f"driver-{self.driver_count}.json", encoded(self.driver_config | opts))
        run = subprocess.run([self.driver, mode, config], cwd=self.home, env=self.env,
                             input=encoded(secrets) if secrets else b"", capture_output=True, timeout=40)
        check_private(run.stdout + run.stderr)
        assert run.returncode == 0, (mode, run.returncode, run.stdout, run.stderr)
        return run.stdout

    def login(self, account, scope, expires=NOW + 3600):
        self.driver_call("put", secrets=SECRETS, account=account, scopes=scope, expires_at=expires)

    def register(self, name, native, *, step="effect", replace=False, expected=0, raw=None, stderr=None):
        source = encoded({
            "format": "noko-plan-2", "id": name, "entryStepId": "start",
            "nodes": [{"id": "seed", "kind": "literal", "text": "start"},
                      {"id": "doc", "kind": "native", "native": native}],
            "steps": [{"id": "start", "nodeId": "seed"}, {"id": step, "nodeId": "doc"}],
            "transitions": [{"fromStepId": "start", "target": {"kind": "local", "toStepId": step}}],
        }) + b"\n"
        if raw is not None:
            source = raw(source)
        path = private(self.home / "project" / (name + ".json"), source)
        result = self.call("workflow", "register", path.name, "--output", "json",
                           *(("--overwrite",) if replace else ()), catalog=True, expected=expected, stderr=stderr)
        if expected != 0:
            if stderr is not None:
                assert result == b""
            return None
        registration = json.loads(result)
        assert registration["id"] == name and registration["digest"] == digest(source)
        shown = json.loads(self.call("workflow", "catalog", "show", name, catalog=True))
        assert shown["graph"] == {"entry": 0, "max_issues": 256, "node_steps": [1, 1],
                                 "step_node": [0, 1], "edges": [[0, 1]]}
        self.expect_source_export(name, source)
        return shown["snapshot"]

    def preview(self, snapshot, op, *, account="writer", path=None, step="effect", extra=(), expected=0):
        args = ("--connector-read-grant", path) if path is not None else ()
        out = self.call("connector", "docs", op, "--account", account, "--grant", op,
                        "--plan", "--snapshot", snapshot, "--step", step, *args, *extra,
                        expected=expected, catalog=True)
        if expected == 0:
            info = json.loads(out)
            assert info["operation"] == "docs." + op and info["role"] == "docs:writer"
            assert info["account"] == account and info["expiresAt"] - info["issuedAt"] == 300
            assert len(info["apply"]) == 32 and len(info["confirm"]) == 64
            return info

    def status(self, op, approval, *, account="writer", expected=0):
        out = self.call("connector", "docs", op, "--account", account, "--grant", op,
                        "--status", approval["apply"], expected=expected)
        return json.loads(out) if expected == 0 else None

    def run(self, rid, grant, *, snapshot=None, verb="run", expected=0, env=None):
        coord = ("--catalog-snapshot", snapshot) if snapshot is not None else ()
        return self.call("workflow", verb, "--store", self.home / "runs", "--run-id", rid,
                         *coord, *grant, expected=expected, env=env, catalog=bool(coord))

    def results(self, rid):
        result = []
        for path in (self.home / "runs" / f"h-{rid:016x}").glob("r-*"):
            assert stat.S_IMODE(path.stat().st_mode) == 0o600
            data = path.read_bytes()
            check_private(data)
            result.append(data)
        return result

    def count(self):
        return len(self.api.requests), len(self.token.requests)

    def wire(self, before, method, target, body, token=SECRETS["access"]):
        request, = self.api.requests[before:]
        assert (request["method"], request["path"], request["body"]) == (method, target, body)
        assert header(request, "host") == [API]
        assert header(request, "authorization") == ["Bearer " + token]
        assert header(request, "accept") == ["application/json"]
        assert header(request, "content-type") == (["application/json"] if method == "POST" else [])


def reads(j):
    op = "document_get"
    grant = rights(op, "reader")
    assert b"document_update" in j.call("connector", "docs", "--help", "--operations")
    operation = selection(op, "reader", **{"document-id": "D1"})

    def native_entry(source):
        plan = json.loads(source)
        plan["entryStepId"] = "effect"
        plan["nodes"] = plan["nodes"][1:]
        plan["steps"] = plan["steps"][1:]
        plan["transitions"] = []
        return encoded(plan) + b"\n"

    before = j.count()
    j.register("read-1", operation, expected=1, raw=native_entry, stderr=b"Invalid_Input\n")
    assert j.call("workflow", "catalog", "show", "read-1", catalog=True, expected=1, stderr=b"Missing\n") == b""
    assert j.count() == before
    for rid, extra in enumerate([(None, None), *[(tabs, mode) for tabs in ("true", "false") for mode in SUGGESTIONS]], 1):
        tabs, mode = extra
        fields = {"document-id": "D1"}
        query = ""
        direct = ["document", "get", "--account", "reader", "--document-id", "D1"]
        if tabs is not None:
            fields |= {"include-tabs-content": tabs, "suggestions-view-mode": mode}
            query = f"?includeTabsContent={tabs}&suggestionsViewMode={mode}"
            direct += ["--include-tabs-content", tabs, "--suggestions-view-mode", mode]
        snapshot = j.register(f"read-{rid}", selection(op, "reader", **fields))
        through_direct = j.driver_call("run", args=direct)
        assert through_direct == DOC_RESULT + b"\n"
        before, oauth = j.count()
        j.run(rid, grant, snapshot=snapshot)
        j.wire(before, "GET", "/v1/documents/D1" + query, b"")
        assert j.results(rid) == [through_direct] and j.count() == (before + 1, oauth)
        j.run(rid, grant, verb="resume")
        j.run(rid, [], verb="resume", expected="denied")
        assert j.results(rid) == [through_direct] and j.count() == (before + 1, oauth)

    before = j.count()
    source = selection(op, "reader", **{"document-id": "D1"})
    for change in (
        {"version": "1"}, {"version": 2}, {"version": 1.0}, {"account": "reader@other"},
        {"op": "docs.Document_get"}, {"op": "googledocs.document_get"}, {"grant": "document_get"},
        {"operands": {"document-id": "relative/id"}}, {"operands": {"document-id": "a" * 1025}},
        {"operands": {"document-id": "D1", "include-tabs-content": True}},
        {"operands": {"document-id": "D1", "include-tabs-content": "TRUE"}},
        {"operands": {"document-id": "D1", "suggestions-view-mode": "INLINE"}},
        {"operands": {"document-id": "D1", "account": "other"}},
        {"operands": {"document-id": "D1", "dry-run": True}}, {"operands": {"document-id": "${doc}"}},
    ):
        j.register("bad-read", source | change, expected="denied")
    j.register("duplicate", source, expected="denied", raw=lambda data: data.replace(
        b'"document-id":"D1"', b'"document-id":"D1","document-\\u0069d":"D2"'))
    snapshot = j.register("read-negative", source)
    for rid, wrong in enumerate((
        rights(op, "writer"), [*grant, "--connector-read-grant", j.home / "inputs" / "unknown"],
        [*grant, "--connector-apply", "d" * 32], [*grant, "--connector-grant", "docs.document_get@reader"],
        ["--authorize-launch", "--connector-grant", "docs.document_get@reader@writer"],
    ), 20):
        j.run(rid, wrong, snapshot=snapshot, expected="denied")
    for rid, account in enumerate(("writer", "mixed", "cross"), 25):
        other = j.register(f"scope-{rid}", source | {"account": account})
        j.run(rid, rights(op, account), snapshot=other, expected="denied")
    assert j.count() == before


def source_confidentiality(j):
    name, op = "private-source", "document_update"
    before = j.count()
    snapshot = j.register(name, selection(op, "writer", **{"document-id": "D1", "text": PRIVATE_TEXT}))
    source_path = j.home / "project" / (name + ".json")
    source = source_path.read_bytes()
    assert json.loads(source)["nodes"][1]["native"]["operands"]["text"] == PRIVATE_TEXT
    source_path.unlink()
    j.expect_source_export(name, source, snapshot=snapshot)

    assert j.call("workflow", "catalog", "inspect", name, snapshot, catalog=True,
                  stderr=b"") == b"nodes=2 steps=2 edges=1 entry=0\n"
    approval = j.preview(snapshot, op)
    assert approval["requests"] == ["insertText"]
    assert j.status(op, approval)["state"] == "ready"
    assert j.call("connector", "docs", op, "--account", "writer", "--grant", op,
                  "--plan", "--snapshot", snapshot, "--step", "start", catalog=True,
                  expected=3, stderr=b"noko: connector: snapshot step refused\n") == b""

    # Keep the ID and sequence while changing the catalog authority in the token.
    foreign = ("2" if snapshot[0] == "1" else "1") + snapshot[1:]
    assert j.call("workflow", "catalog", "export", name, foreign, catalog=True,
                  expected=1, stderr=b"Invalid_Input\n") == b""
    # An explicit store alone cannot authorize access to the registered bytes.
    assert j.call("workflow", "catalog", "export", name, snapshot,
                  env={"NOKO_CATALOG_STORE": str(j.home / "store")},
                  expected=1, stderr=b"") == b""
    assert j.count() == before


def changes(j):
    create, update = "document_create", "document_update"
    create_json = b'{"title": "Document from JSON"}'
    batch = encoded({"requests": [{name: {}} for name in reversed(BATCH_NAMES)]})
    insert = encoded({"requests": [{"insertText": {"text": PRIVATE_TEXT, "endOfSegmentLocation": {}}}]})
    create_file = private(j.home / "inputs" / "create.json", create_json)
    update_file = private(j.home / "inputs" / "batch.json", batch)
    routes = [
        (create, {"title": "Planning"}, None, encoded({"title": "Planning"})),
        (create, {"json": create_json.decode()}, None, create_json),
        (create, {"json-file": str(create_file), "inputSha256": digest(create_json)}, create_file, create_json),
        (update, {"document-id": "D1", "text": PRIVATE_TEXT}, None, insert),
        (update, {"document-id": "D1", "json": batch.decode()}, None, batch),
        (update, {"document-id": "D1", "json-file": str(update_file), "inputSha256": digest(batch)}, update_file, batch),
    ]
    for rid, (op, fields, path, body) in enumerate(routes, 40):
        name = f"change-{rid}"
        native = selection(op, "writer", **fields)
        snapshot = j.register(name, native)
        before, oauth = j.count()
        approval = j.preview(snapshot, op, path=path)
        assert j.count() == (before, oauth)
        assert approval["bodyBytes"] == len(body) and approval["bodySha256"] == digest(body)
        if body == batch:
            assert approval["requests"] == list(reversed(BATCH_NAMES))
        assert j.status(op, approval)["state"] == "ready"
        grant = rights(op, "writer", approval, path)
        j.run(rid, grant, snapshot=snapshot)
        j.wire(before, "POST", "/v1/documents" if op == create else "/v1/documents/D1:batchUpdate", body)
        assert j.results(rid) == [CHANGE_RESULT + b"\n"]
        status = j.status(op, approval)
        assert status["state"] == "applied" and status["count"] == 1
        if op == create:
            assert status["documentId"] == CHANGE_ID
        # After replacing the head, only the original binding and result can reopen.
        assert j.register(name, native, step="replacement", replace=True) != snapshot
        j.run(rid, [], verb="resume", expected="denied")
        j.run(rid, grant, verb="resume", env={"NOKO_DOCS_FIXTURE_NOW": str(NOW + 300)})
        assert j.count() == (before + 1, oauth) and j.results(rid) == [CHANGE_RESULT + b"\n"]


def denied_writes(j):
    op = "document_update"
    body = b'{"requests":[{"insertText":{"text":"fixture","endOfSegmentLocation":{}}}]}'
    path = private(j.home / "inputs" / "update.json", body)
    native = selection(op, "writer", **{"document-id": "D1", "json-file": str(path), "inputSha256": digest(body)})
    snapshot = j.register("authority", native)
    before, oauth = j.count()
    for right, step, account, extra in (
        (None, "effect", "writer", ()), (path, "doc", "writer", ()), (path, "start", "writer", ()),
        (path, "effect", "reader", ()),
        (path, "effect", "writer", ("--connector-read-grant", path)),
        (path, "effect", "writer", ("--json-file", path)), (path, "effect", "writer", ("--step", "effect")),
    ):
        j.preview(snapshot, op, path=right, step=step, account=account, extra=extra, expected="denied")
    for fields in (
        {"document-id": "D1", "json-file": str(path)},
        {"document-id": "D1", "text": "x", "inputSha256": digest(body)},
        {"document-id": "D1", "text": "x", "json": "{}"},
        {"document-id": "D1", "json-file": str(path), "inputSha256": "A" * 64},
        {"document-id": "D1", "json-file": str(path.parent) + "/../update.json", "inputSha256": digest(body)},
    ):
        j.register("bad-write", native | {"operands": fields}, expected="denied")
    for i, bad_batch in enumerate((
        '{"requests":[{"madeUp":{}}]}', '{"requests":[{"insertText":{},"deleteTab":{}}]}',
        '{"requests":[{"insertText":{},"insertText":{}}]}', '{"requests":[],"requests":[]}',
        '{"re\\u0071uests":[{"insertText":{}}]}', '{"requests":[null]}', '{"requests":[', '[]',
    )):
        bad = j.register(f"bad-body-{i}", selection(op, "writer", **{"document-id": "D1", "json": bad_batch}))
        j.preview(bad, op, expected="denied")
    approval = j.preview(snapshot, op, path=path)
    grant = rights(op, "writer", approval, path)
    for rid, wrong in enumerate((
        rights(op, "writer", approval), rights(op, "writer", approval | {"confirm": "0" * 64}, path),
        [*grant, "--connector-create-grant", path], [*grant, "--allow-send"],
        rights("document_create", "writer", approval, path),
    ), 60):
        j.run(rid, wrong, snapshot=snapshot, expected="denied")
    for rid, clock in ((66, NOW - 1), (67, NOW + 300)):
        j.run(rid, grant, snapshot=snapshot, expected="denied", env={"NOKO_DOCS_FIXTURE_NOW": str(clock)})
    other = j.register("different-preview", native)
    j.run(68, grant, snapshot=other, expected="denied")

    path.write_bytes(body + b" ")
    j.run(69, grant, snapshot=snapshot, expected="denied")
    path.write_bytes(body)
    held = path.with_suffix(".held")
    path.rename(held)
    try:
        private(path, body)
        j.run(70, grant, snapshot=snapshot, expected="denied")
        path.unlink()
        path.symlink_to(held.name)
        j.run(71, grant, snapshot=snapshot, expected="denied")
        path.unlink()
        os.link(held, path)
        j.run(72, grant, snapshot=snapshot, expected="denied")
    finally:
        # rename(2) is a no-op when both names already point at the same
        # inode. Drop the test link before restoring the approved file.
        path.unlink(missing_ok=True)
        os.replace(held, path)
    assert path.stat().st_nlink == 1 and not held.exists()
    assert j.count() == (before, oauth)
    j.status(op, approval, account="reader", expected="denied")
    j.status("document_create", approval, expected="denied")
    j.run(73, grant, snapshot=snapshot)
    j.wire(before, "POST", "/v1/documents/D1:batchUpdate", body)
    j.login("writer", SCOPE)
    j.run(73, grant, verb="resume", expected="denied")
    j.status(op, approval, expected="denied")
    assert j.count() == (before + 1, oauth)


def interruption(j):
    op = "document_create"
    snapshot = j.register("crash-doc", selection(op, "writer", title="Crash test"))
    body = b'{"title":"Crash test"}'
    for rid, cut, sent, state in (
        (80, "before-claim", 0, "ready"),
        (82, "after-claim", 0, "unknown"),
        (84, "before-receipt", 1, "unknown"),
        (86, "after-receipt", 1, "applied"),
    ):
        approval = j.preview(snapshot, op)
        grant = rights(op, "writer", approval)
        before, oauth = j.count()
        j.run(rid, grant, snapshot=snapshot, expected=42, env={"NOKO_DOCS_FIXTURE_CUT": cut})
        assert j.status(op, approval)["state"] == state and j.count() == (before + sent, oauth)
        j.run(rid, grant, verb="resume", expected="observe")
        assert j.count() == (before + sent, oauth) and not j.results(rid)
        if cut == "before-claim":
            j.run(rid + 1, grant, snapshot=snapshot)
            j.wire(before, "POST", "/v1/documents", body)
        else:
            j.run(rid + 1, grant, snapshot=snapshot, expected="denied")
            assert j.count() == (before + sent, oauth)

    approval = j.preview(snapshot, op)
    grant = rights(op, "writer", approval)
    before, oauth = j.count()
    barrier = Barrier(2, timeout=5)

    def compete(rid):
        barrier.wait()
        j.run(rid, grant, snapshot=snapshot, expected="observe")
        return j.results(rid)

    with ThreadPoolExecutor(2) as workers:
        results = list(workers.map(compete, (88, 89)))
    assert sorted(results) == [[], [CHANGE_RESULT + b"\n"]]
    assert j.status(op, approval)["state"] == "applied" and j.count() == (before + 1, oauth)
    j.wire(before, "POST", "/v1/documents", body)

    # The literal completes first and does not sync a result blob.
    for rid, cut in ((102, "after_result_sync:1"), (103, "after_receipt_commit:2")):
        approval = j.preview(snapshot, op)
        grant = rights(op, "writer", approval)
        before, oauth = j.count()
        j.run(rid, grant, snapshot=snapshot, expected=42, env={"RH_CRASH_POINT": cut})
        j.wire(before, "POST", "/v1/documents", body)
        assert j.status(op, approval)["state"] == "applied"
        staged = json.loads(j.run(rid, [], verb="status"))
        literal, *effect = staged["receipts"]
        assert literal["key"][1] == "0" and literal["disposition"] == "success"
        assert literal["output"] == {"size": "5", "hash": digest(b"start")}
        if cut == "after_result_sync:1":
            assert not effect
            assert staged["terminal"] is None
            j.run(rid, grant, verb="resume", expected="observe")
            recovered = json.loads(j.run(rid, [], verb="status"))
            assert recovered["terminal"]["cause"] == "ambiguous"
            assert recovered["terminal"]["sink"] is None
        else:
            receipt, = effect
            expected = {"size": str(len(CHANGE_RESULT) + 1), "hash": digest(CHANGE_RESULT + b"\n")}
            assert receipt["key"][1] == "1" and receipt["disposition"] == "success"
            assert receipt["output"] == staged["terminal"]["sink"] == expected
            assert staged["terminal"]["cause"] == "succeeded"
            j.run(rid, [], verb="resume", expected="denied")
            resumed = json.loads(j.run(rid, grant, verb="resume").splitlines()[0])
            assert resumed["terminal"] == staged["terminal"] and resumed["receipts"] == staged["receipts"]
            assert j.results(rid) == [CHANGE_RESULT + b"\n"]
        assert j.count() == (before + 1, oauth)


def read_result_bounds(j):
    # The connector adds a newline to the JSON body before enforcing the saved result limit.
    empty = b'{"documentId":"D1","padding":""}'
    padding = b"x" * (65_535 - len(empty))
    exact = empty[:-2] + padding + b'"}'
    oversized = empty[:-2] + padding + b'y"}'
    assert len(exact + b"\n") == 65_536
    assert len(oversized + b"\n") == 65_537
    read = "document_get"
    grant = rights(read, "reader")
    target = "/v1/documents/D1"
    snapshot = j.register("result-doc", selection(read, "reader", **{"document-id": "D1"}))

    j.api_action = lambda _: reply(body=exact)
    before, oauth = j.count()
    j.run(98, grant, snapshot=snapshot)
    j.wire(before, "GET", target, b"")
    assert j.count() == (before + 1, oauth)
    assert j.results(98) == [exact + b"\n"]

    # The direct path confirms that the same provider reply is usable JSON and
    # yields all 65,537 bytes before the saved workflow's publication check.
    j.api_action = lambda _: reply(body=oversized)
    before, oauth = j.count()
    direct = j.driver_call("run", args=["document", "get", "--account", "reader", "--document-id", "D1"])
    assert direct == oversized + b"\n"
    j.wire(before, "GET", target, b"")
    assert j.count() == (before + 1, oauth)

    before, oauth = j.count()
    failed = j.run(99, grant, snapshot=snapshot, expected="observe")
    j.wire(before, "GET", target, b"")
    assert j.count() == (before + 1, oauth)
    # Runhost can store failure evidence under r-*. Require its exact bytes so
    # any provider payload, prefix or extra blob still fails this check.
    marker = b'{"reason":"service_workflow_failed"}'
    assert j.results(99) == [marker]
    assert failed.returncode == 1 and b"x" * 32 not in failed.stdout + failed.stderr
    status = json.loads(j.run(99, [], verb="status"))
    literal, effect = status["receipts"]
    assert literal["key"][1] == "0" and literal["disposition"] == "success"
    assert effect["key"][1] == "1" and effect["disposition"] == "failure"
    assert effect["failure"] == "failed" and effect["output"] is None
    assert status["terminal"]["cause"] == "failed" and status["terminal"]["sink"] is None
    reported = json.loads(failed.stdout)
    assert reported["receipts"] == status["receipts"] and reported["terminal"] == status["terminal"]

    j.api_action = lambda _: reply(body=DOC_RESULT)
    resumed = j.run(99, grant, verb="resume", expected="observe")
    assert resumed.returncode == 1 and b"x" * 32 not in resumed.stdout + resumed.stderr
    reopened = json.loads(resumed.stdout)
    assert reopened["receipts"] == status["receipts"] and reopened["terminal"] == status["terminal"]
    assert j.results(99) == [marker] and j.count() == (before + 1, oauth)

    j.run(104, grant, snapshot=snapshot)
    j.wire(before + 1, "GET", target, b"")
    assert j.results(104) == [DOC_RESULT + b"\n"] and j.count() == (before + 2, oauth)


def failure_and_renewal(j):
    op = "document_create"
    snapshot = j.register("faults-doc", selection(op, "writer", title="Change"))
    body = b'{"title":"Change"}'
    for rid, answer, state in (
        (90, reply(close=True), "unknown"),
        (92, reply(status=503, body=b'{"error":{}}'), "unknown"),
        (94, reply(body=b"invalid JSON"), "accepted_unread"),
        (96, reply(body=b'{"padding":"' + b"x" * (65_536 - len(b'{"padding":""}')) + b'"}'), "accepted_unread"),
    ):
        j.api_action = lambda _, response=answer: response
        approval = j.preview(snapshot, op)
        grant = rights(op, "writer", approval)
        before, oauth = j.count()
        j.run(rid, grant, snapshot=snapshot, expected="observe")
        j.wire(before, "POST", "/v1/documents", body)
        assert not j.results(rid)
        assert j.status(op, approval)["state"] == state
        j.run(rid, grant, verb="resume", expected="observe")
        j.run(rid + 1, grant, snapshot=snapshot, expected="denied")
        assert j.count() == (before + 1, oauth)

    read_result_bounds(j)

    # One definitive 401 permits a bound renewal with byte-identical submission.
    before, oauth = j.count()
    j.api_action = lambda r: reply(status=401, body=b'{"error":{}}') if header(
        r, "authorization") == ["Bearer " + SECRETS["access"]] else reply(body=CHANGE_RESULT)
    approval = j.preview(snapshot, op)
    grant = rights(op, "writer", approval)
    j.run(100, grant, snapshot=snapshot)
    assert j.status(op, approval)["state"] == "applied"
    assert j.count() == (before + 2, oauth + 1)
    assert [(r["path"], r["body"], header(r, "authorization")) for r in j.api.requests[before:]] == [
        ("/v1/documents", body, ["Bearer " + SECRETS["access"]]),
        ("/v1/documents", body, ["Bearer fixture-secret-renewed"]),
    ]
    assert urllib.parse.parse_qs(j.token.requests[-1]["body"].decode())["grant_type"] == ["refresh_token"]
    j.run(100, grant, verb="resume")
    assert j.count() == (before + 2, oauth + 1)

    # A refresh returning a substituted scope cannot send a Docs request.
    j.login("wrong-renewal", SCOPE, expires=NOW)
    denied = j.register("bad-refresh", selection(op, "wrong-renewal", title="Change"))
    approval = j.preview(denied, op, account="wrong-renewal")
    j.token_action = lambda _: reply(body=encoded(
        {"access_token": "fixture-secret-renewed", "expires_in": 3600, "scope": SCOPE + ".readonly"}))
    before, oauth = j.count()
    rejected_grant = rights(op, "wrong-renewal", approval)
    failed = j.run(101, rejected_grant, snapshot=denied, expected="observe")
    # A definitive denial writes one failure marker, never a Docs result.
    only_failure = [b'{"reason":"service_workflow_failed"}']
    assert failed.returncode == 1 and j.results(101) == only_failure
    assert j.count() == (before, oauth + 1)
    status = json.loads(j.run(101, [], verb="status"))
    effect = status["receipts"][-1]
    assert effect["disposition"] == "failure" and effect["failure"] == "failed"
    assert effect["output"] is None and status["terminal"]["sink"] is None
    assert status["terminal"]["cause"] == "failed"
    resumed = j.run(101, rejected_grant, verb="resume", expected="observe")
    assert resumed.returncode == 1 and json.loads(resumed.stdout)["receipts"] == status["receipts"]
    assert j.results(101) == only_failure and j.count() == (before, oauth + 1)


def main(binary, driver, directory):
    binary, driver = Path(binary).resolve(strict=True), Path(driver).resolve(strict=True)
    # Refuse a shipped binary before creating any credentials.
    assert b"NOKO_DOCS_FIXTURE_OAUTH_PORT" in binary.read_bytes(), "offline fixture binary required"
    home = Path(directory).resolve(strict=True)
    assert home.is_dir() and not list(home.iterdir()) and stat.S_IMODE(home.stat().st_mode) == 0o700
    with ExitStack() as stack:
        j = Journey(binary, driver, home, stack)
        j.login("reader", SCOPE + ".readonly")
        j.login("writer", SCOPE)
        j.login("mixed", SCOPE + " " + SCOPE + ".readonly")
        j.login("cross", "https://www.googleapis.com/auth/spreadsheets.readonly")
        reads(j)
        source_confidentiality(j)
        changes(j)
        denied_writes(j)
        interruption(j)
        failure_and_renewal(j)


if __name__ == "__main__":
    main(*sys.argv[1:])
