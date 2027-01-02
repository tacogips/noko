"""Offline execution through the shared Office worker and Darwin stores.

Pass an owned scratch parent with ACL-free canonical ancestry. On Darwin,
an owned 0700 directory directly under /private/tmp meets that layout.
"""
from concurrent.futures import ThreadPoolExecutor
from contextlib import ExitStack
from hashlib import sha256
from itertools import count
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import time

ROOT = Path(__file__).resolve().parents[3]
sys.path.extend(str(ROOT / p) for p in ("tests/connector_base", "tests/provider_transport/loopback_tls"))
from pki import Pki
from server import Server, reply

DOCS = "docs.googleapis.com"
SHEETS = "sheets.googleapis.com"
DRIVE = "www.googleapis.com"
OAUTH = "oauth2.googleapis.com"
PREFIX = "https://www.googleapis.com/auth/"
SCOPES = {
    "docs.document_create": "documents",
    "docs.document_update": "documents",
    "sheets.spreadsheet_filter": "spreadsheets.readonly",
    "drive.files_list": "drive.readonly",
    "drive.files_download": "drive.readonly",
    "drive.files_upload": "drive.file",
}


def exact(actual, expected, check="fixture result or wire bytes"):
    if actual != expected:
        raise AssertionError(f"unexpected {check}")


def write_private(path, data):
    with os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "wb") as file:
        os.fchmod(file.fileno(), 0o600)
        file.write(data)
    exact(stat.S_IMODE(path.stat().st_mode), 0o600, "private fixture file mode")


def wire(request):
    return request["method"], request["path"], request["body"]


class Fixture:
    def __init__(self, driver, root, pki, stack):
        self.driver, self.root = driver, root
        self.next = count()
        self.servers = {
            h: stack.enter_context(Server(*cert.leaves["good"], script=[reply(418)]))
            for h, cert in pki.items()
        }
        self.roots = [str(cert.ca_pem) for cert in pki.values()]
        self.peers = [{"host": host, "port": server.port} for host, server in self.servers.items()]

    def case(self, name, operation, **options):
        app = self.root / name
        app.mkdir(mode=0o700)
        config = dict(app=str(app), account="fixture-office", operation=operation, roots=self.roots,
                      peers=self.peers, serial=1, scope=PREFIX + SCOPES[operation],
                      expires=int(time.time()) + 3600, **options)
        self.call(config, "put")
        return config

    def call(self, config, action, **options):
        path = self.root / f"config-{next(self.next)}.json"
        write_private(path, json.dumps(dict(config, action=action) | options).encode())
        run = subprocess.run([self.driver, str(path)], cwd=self.root,
                             env={"HOME": str(self.root), "TMPDIR": str(self.root), "PATH": "/usr/bin:/bin"},
                             capture_output=True, timeout=25, check=False)
        exact(run.returncode, 0)
        exact(run.stderr, b"")
        if b"canary-" in run.stdout:
            raise AssertionError("private transport data appeared in the output")
        return run.stdout

    def plan(self, config):
        preview, binding = self.call(config, "plan").splitlines()
        reviewed = json.loads(preview)
        return dict(apply=reviewed["apply"], confirm=reviewed["confirm"], binding=binding.decode()), reviewed

    def bind(self, config):
        return dict(binding=self.call(config, "bind").strip().decode())

    def answer(self, host, handler):
        server = self.servers[host]
        server.requests.clear()
        server.connections = 0
        server.script = handler if callable(handler) else lambda _: handler
        return server

    def trace(self, host, expected):
        exact([wire(r) for r in self.servers[host].requests], expected)


def approvals(f):
    config = f.case("race", "docs.document_create")
    docs = f.answer(DOCS, reply(body=b'{"documentId":"new_doc"}'))
    approval, preview = f.plan(config)
    expected_body = b'{"title":"Fixture"}'
    exact((preview["role"], preview["method"], preview["bodySha256"]),
          ("writer", "POST", sha256(expected_body).hexdigest()))
    exact(docs.connections, 0)
    exact(f.call(config, "status", **approval), b"Ready\n")
    exact(f.call(config, "run", **(approval | {"confirm": "0" * 64})), b"Admission_Denied\n")
    exact(docs.connections, 0)
    with ThreadPoolExecutor(max_workers=2) as jobs:
        one = jobs.submit(f.call, config, "run", **approval)
        two = jobs.submit(f.call, config, "run", **(approval | {"serial": 2}))
        exact(sorted((one.result(), two.result())),
              [b"Admission_Denied\n", b'Ok\n{"documentId":"new_doc"}\n'])
    f.trace(DOCS, [("POST", "/v1/documents", expected_body)])
    exact(f.call(config, "status", **approval), b"Applied\n")
    exact(f.call(config, "reopen", **approval, clock=preview["expires"]), b"Verified\n")
    exact(f.call(config, "run", **approval), b"Admission_Denied\n")
    f.trace(DOCS, [("POST", "/v1/documents", expected_body)])
    folder = Path(config["app"]) / "productivity-reviews"
    exact((folder / (approval["apply"] + ".body-v1")).exists(), False)
    receipt = folder / (approval["apply"] + ".receipt-v1")
    corrupt = bytearray(receipt.read_bytes())
    corrupt[-1] ^= 1
    receipt.write_bytes(corrupt)
    exact(f.call(config, "status", **approval), b"Unknown\n")
    exact(f.call(config, "run", **approval), b"Admission_Denied\n")
    exact(len(docs.requests), 1)


def expiry_and_login(f):
    docs = f.answer(DOCS, reply())
    for mode in ("expiry", "rollback", "login"):
        config = f.case(mode, "docs.document_create")
        approval, preview = f.plan(config)
        value = approval.copy()
        expected = b"Unavailable\n"
        if mode == "expiry":
            value["clock"] = preview["expires"]
            expected = b"Expired\n"
        elif mode == "rollback":
            value["clock"] = preview["expires"] - 301
        else:
            f.call(config, "put")
        exact(f.call(config, "status", **value), expected)
        exact(f.call(config, "run", **value), b"Admission_Denied\n")
    exact(docs.connections, 0)


def input_identity(f):
    config = f.case("input", "docs.document_update")
    path = Path(config["app"]) / "batch.json"
    docs = f.answer(DOCS, reply(body=b'{"documentId":"doc_A"}'))
    malformed = b'{"requests":[{"insertText":{"text":"a","te\\u0078t":"b"}}]}'
    write_private(path, malformed)
    config.update(input=str(path), input_digest=sha256(malformed).hexdigest())
    result = f.call(config, "plan")
    if result == b"Admission_Denied\n":
        raise AssertionError("fixture input custody failed before JSON validation; check scratch ancestry")
    exact(result, b"Invalid_Argument\n", "escaped duplicate input status")
    original = b'{"requests":[{"insertText":{"text":"Fixture","endOfSegmentLocation":{}}}]}'
    path.write_bytes(original)
    config["input_digest"] = sha256(original).hexdigest()
    approval, _ = f.plan(config)
    alternate = path.with_name("same-bytes")
    write_private(alternate, original)
    alternate.replace(path)
    exact(f.call(config, "run", **approval), b"Admission_Denied\n")
    alternate.hardlink_to(path)
    exact(f.call(config, "plan"), b"Admission_Denied\n")
    alternate.unlink()
    alternate.symlink_to(path.name)
    exact(f.call(config, "plan", input=str(alternate)), b"Admission_Denied\n")
    exact(docs.connections, 0)
    current, _ = f.plan(config)
    exact(f.call(config, "run", **current), b'Ok\n{"documentId":"doc_A"}\n')
    f.trace(DOCS, [("POST", "/v1/documents/doc_A:batchUpdate", original)])


def input_custody(f):
    config = f.case("input-custody", "docs.document_update")
    parent = Path(config["app"]) / "inputs"
    parent.mkdir(mode=0o700)
    path = parent / "batch.json"
    alternate = parent / "renamed.json"
    body = b'{"requests":[{"insertText":{"text":"Custody","endOfSegmentLocation":{}}}]}'
    write_private(path, body)
    config.update(input=str(path), input_digest=sha256(body).hexdigest())
    docs = f.answer(DOCS, reply(body=b'{"documentId":"doc_A"}'))

    for mode in (0o660, 0o602):
        path.chmod(mode)
        exact(f.call(config, "plan"), b"Admission_Denied\n", f"input mode {mode:o} status")
    path.chmod(0o600)
    parent.chmod(0o770)
    exact(f.call(config, "plan"), b"Admission_Denied\n", "group-writable input parent status")
    parent.chmod(0o700)
    subprocess.run(["/bin/chmod", "+a", "everyone allow search", str(parent)], check=True)
    try:
        exact(f.call(config, "plan"), b"Admission_Denied\n", "input parent ACL status")
    finally:
        subprocess.run(["/bin/chmod", "-N", str(parent)], check=True)

    exact(f.call(config, "plan", read_grant=str(alternate)), b"Admission_Denied\n", "wrong read grant status")
    exact(f.call(config, "plan", input_digest="0" * 64), b"Admission_Denied\n", "wrong input digest status")
    exact(f.call(config, "plan", input_digest="A" * 64), b"Invalid_Argument\n", "invalid digest grammar status")
    exact(f.call(config, "plan", input=f"{parent}/./batch.json"), b"Invalid_Argument\n", "dot component status")

    approval, preview = f.plan(config)
    exact(preview["bodySha256"], config["input_digest"], "reviewed input digest")
    original_inode = path.stat().st_ino
    path.rename(alternate)
    exact(alternate.stat().st_ino, original_inode, "renamed input inode")
    exact(f.call(config, "run", **approval, opened_input=str(alternate)),
          b"Admission_Denied\n", "dispatch with a differently named input handle")
    exact(docs.connections, 0)
    exact(f.call(config, "status", **approval), b"Ready\n", "unconsumed approval status")
    alternate.rename(path)
    exact(f.call(config, "run", **approval), b'Ok\n{"documentId":"doc_A"}\n')
    f.trace(DOCS, [("POST", "/v1/documents/doc_A:batchUpdate", body)])


def read_and_scope(f):
    config = f.case("sheet-filter", "sheets.spreadsheet_filter")
    body = b'{"dataFilters":[{"a1Range":"A1"}]}\n'
    path = Path(config["app"]) / "filter.json"
    write_private(path, body)
    config.update(input=str(path), input_digest=sha256(body).hexdigest())
    sheets = f.answer(SHEETS, reply(body=b'{"spreadsheetId":"sheet_A"}'))
    binding = f.bind(config)
    exact(f.call(config, "run", **binding), b'Ok\n{"spreadsheetId":"sheet_A"}\n')
    f.trace(SHEETS, [("POST", "/v4/spreadsheets/sheet_A:getByDataFilter", body)])
    f.call(config, "put", scope=PREFIX + "spreadsheets")
    exact(f.call(config, "run", **binding), b"Refused\n")
    exact(sheets.connections, 1)


def paging(f):
    config = f.case("paging", "drive.files_list")
    root = "/drive/v3/files?pageToken="
    drive = f.answer(DRIVE, lambda req: reply(body=(
        b'{"nextPageToken":"one","files":[{"id":"a"}]}' if req["path"] == root + "seed"
        else b'{"nextPageToken":"two","files":[{"id":"b"}]}')))
    binding = f.bind(config)
    exact(f.call(config, "run", **binding),
          b'Ok\n{"nextPageToken":"two","pages":[{"nextPageToken":"one","files":[{"id":"a"}]},'
          b'{"nextPageToken":"two","files":[{"id":"b"}]}]}\n')
    f.trace(DRIVE, [("GET", root + "seed", b""), ("GET", root + "one", b"")])
    f.answer(DRIVE, reply(body=b'{"nextPageToken":"seed","files":[]}'))
    exact(f.call(config, "run", **binding), b"Response_Invalid\n")
    exact(len(drive.requests), 1)


def sink(f):
    data = b"\x00\xfeend\r\n"
    for mode in ("exclusive", "overwrite", "unsynced"):
        config = f.case(mode, "drive.files_download")
        parent = Path(config["app"]) / "outputs"
        parent.mkdir(mode=0o700)
        output = parent / "saved.bin"
        config.update(output=str(output), replace=(mode == "overwrite"))
        if mode == "overwrite":
            write_private(output, b"original")
        drive = f.answer(DRIVE, reply(body=data))
        if mode == "exclusive":
            parent.chmod(0o750)
            exact(f.call(config, "bind"), b"Admission_Denied\n", "non-private sink parent status")
            exact(drive.connections, 0)
            parent.chmod(0o700)
        binding = f.bind(config)
        result = f.call(config, "run", **binding, unsynced=(mode == "unsynced"))
        exact(result, b"Outcome_Unknown\n" if mode == "unsynced" else b'Ok\n{"bytes":7}\n')
        exact(output.read_bytes(), data)
        f.trace(DRIVE, [("GET", "/drive/v3/files/file_A?supportsAllDrives=true&alt=media", b"")])
        if not config["replace"]:
            exact(f.call(config, "run", **binding, serial=2), b"Output_Exists\n")
            exact(len(drive.requests), 1)
        output.unlink()
        if config["replace"]:
            write_private(output, b"new existing target")
        exact(f.call(config, "run", **binding, serial=3), b"Admission_Denied\n")
        exact(len(drive.requests), 1)
        exact(list(output.parent.glob("*.part")), [])


def overwrite_swap(f):
    config = f.case("overwrite-swap", "drive.files_download")
    app = Path(config["app"])
    output, swap = app / "target", app / "replacement"
    write_private(output, b"old")
    write_private(swap, b"unexpected replacement")
    config.update(output=str(output), replace=True)
    drive = f.answer(DRIVE, reply(body=b"downloaded"))
    binding = f.bind(config)
    exact(f.call(config, "run", **binding, swap=str(swap)), b"Output_Failed\n")
    exact(output.read_bytes(), b"unexpected replacement")
    exact(len(drive.requests), 1)
    exact(list(app.glob("*.part")), [])


def upload(f):
    data = b"s" * (4 * 1024 * 1024) + b"last"
    config = f.case("upload", "drive.files_upload")
    source = Path(config["app"]) / "data.bin"
    write_private(source, data)
    config.update(input=str(source), input_digest=sha256(data).hexdigest())
    session = "/upload/session-test"
    def handle(req):
        if req["method"] == "POST":
            return reply(headers=[("Location", f"https://{DRIVE}{session}")])
        if len(req["body"]) == 4 * 1024 * 1024:
            return reply(308, headers=[("Range", "bytes=0-4194303")])
        return reply(body=b'{"id":"uploaded"}')
    drive = f.answer(DRIVE, handle)
    approval, _ = f.plan(config)
    exact(f.call(config, "run", **approval), b'Ok\n{"id":"uploaded"}\n')
    exact([wire(r) for r in drive.requests[1:]], [("PUT", session, data[:-4]), ("PUT", session, b"last")])
    exact(drive.header_values("content-range"), [[], ["bytes 0-4194303/4194308"], ["bytes 4194304-4194307/4194308"]])
    exact(wire(drive.requests[0]), ("POST", "/upload/drive/v3/files?supportsAllDrives=true&uploadType=resumable",
                                    b'{"mimeType":"application/octet-stream","name":"fixture.bin","parents":["parent_A"]}'))
    exact(f.call(config, "status", **approval), b"Applied\n")


def irreversible_failures(f):
    for name, answer, expected in (
        ("lost", reply(close=True), b"Unknown\n"),
        ("unread", reply(body=b"not an office JSON reply"), b"Accepted_Unread\n"),
    ):
        docs = f.answer(DOCS, answer)
        config = f.case(name, "docs.document_create")
        approval, _ = f.plan(config)
        exact(f.call(config, "run", **approval), b"Outcome_Unknown\n")
        exact(f.call(config, "status", **approval), expected)
        exact(f.call(config, "run", **approval), b"Admission_Denied\n")
        exact(len(docs.requests), 1)


def refresh_scope(f):
    config = f.case("refresh-scope", "docs.document_create")
    docs = f.answer(DOCS, reply(401, body=b'{}'))
    oauth = f.answer(OAUTH, reply(body=json.dumps({
        "access_token": "canary-unapproved-credential", "expires_in": 3600,
        "scope": PREFIX + "drive.file",
    }).encode()))
    approval, _ = f.plan(config)
    exact(f.call(config, "run", **approval), b"Sign_In\n")
    exact(len(docs.requests), 1)
    exact(len(oauth.requests), 1)
    exact(f.call(config, "status", **approval), b"Rejected\n")


def main(driver, private_parent):
    root = Path(tempfile.mkdtemp(prefix="office-shared-", dir=Path(private_parent).resolve()))
    driver = str(Path(driver).resolve())
    pki = {}
    for host in (DOCS, SHEETS, DRIVE, OAUTH):
        folder = root / ("pki-" + host)
        folder.mkdir(mode=0o700)
        pki[host] = Pki.generate(folder, domain=host)
    with ExitStack() as stack:
        fixture = Fixture(driver, root, pki, stack)
        for test in (approvals, expiry_and_login, input_identity, input_custody,
                     read_and_scope, paging, sink, overwrite_swap, upload, irreversible_failures):
            test(fixture)
            print(test.__name__, "passed", flush=True)
        exact(fixture.servers[OAUTH].connections, 0)
        refresh_scope(fixture)
        print("refresh_scope passed", flush=True)


if __name__ == "__main__":
    if len(sys.argv) != 3:
        raise SystemExit("usage: check.py DRIVER PRIVATE_PARENT")
    main(*sys.argv[1:])
